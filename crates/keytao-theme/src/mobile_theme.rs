//! Resolved mobile appearance. Layout and geometry remain in `keyboard.yaml`.
//!
//! Colors use the same RGBA objects as the desktop resolved JSON. Adapters can
//! render this object directly; no color derivation belongs in adapters. The
//! test-only `resolve_mobile_key_style` is the reference for the per-key style
//! rules that the native adapters implement.

use std::sync::OnceLock;

use serde_json::{json, Map, Value};

use crate::{
    mix_color, parse_color, with_alpha, FontWeight, ResolvedImeTheme, RgbaColor, DEFAULT_THEME_YAML,
};

/// Command types that inherit `mobile.keyboard.keyTypes.function` instead of
/// `character`. Emitted on every resolved theme as `mobile.keyboard.functionCommands`
/// so iOS, Android, and the Flutter preview share one source of truth.
pub const FUNCTION_KEY_COMMANDS: &[&str] = &[
    "mode",
    "keyboardMode",
    "space",
    "enter",
    "backspace",
    "reset",
    "keyboardPicker",
    "nextInputMethod",
];

pub fn is_function_key_command(command: &str) -> bool {
    FUNCTION_KEY_COMMANDS.contains(&command)
}

/// Resolve validated, variant-merged source `mobile` overrides into appearance.
///
/// `is_dark` is the effective source appearance, not a background-luminance
/// guess. `keyStates.selected.softBackground` is a resolved-only color for
/// function/accent keys; an explicit selected background overrides both forms.
pub fn resolve_mobile_theme(pc: &ResolvedImeTheme, overrides: &Value, is_dark: bool) -> Value {
    resolve_mobile_theme_for_platform(pc, overrides, is_dark, cfg!(target_os = "ios"))
}

pub(crate) fn resolve_mobile_theme_for_platform(
    pc: &ResolvedImeTheme,
    overrides: &Value,
    is_dark: bool,
    ios: bool,
) -> Value {
    static DEFAULTS: OnceLock<(Value, Value)> = OnceLock::new();
    let (light_default, dark_default) = DEFAULTS.get_or_init(|| {
        let raw: Value =
            serde_yaml::from_str(DEFAULT_THEME_YAML).expect("the bundled theme must be valid YAML");
        let mut light = raw["mobile"].clone();
        let mut dark = light.clone();
        merge(&mut dark, &raw["dark"]["mobile"]);
        normalize_colors(&mut light);
        normalize_colors(&mut dark);
        (light, dark)
    });
    let mut mobile = if is_dark {
        dark_default.clone()
    } else {
        light_default.clone()
    };

    let mut overrides = overrides.clone();
    normalize_colors(&mut overrides);
    fn inject_gradient_average(layer: &mut Value) {
        if layer.get("background").is_none() {
            if let Some(average) = layer.get("backgroundGradient").and_then(gradient_average) {
                layer["background"] = color(average);
            }
        }
    }
    if let Some(keyboard) = overrides.get_mut("keyboard") {
        inject_gradient_average(keyboard);
        if let Some(key) = keyboard.get_mut("key") {
            inject_gradient_average(key);
        }
        for group in ["keyTypes", "keyClasses", "keyStates"] {
            if let Some(layers) = keyboard.get_mut(group).and_then(Value::as_object_mut) {
                layers.values_mut().for_each(inject_gradient_average);
            }
        }
        if let Some(bubble) = keyboard.get_mut("bubble") {
            inject_gradient_average(bubble);
        }
    }

    let accent = pc
        .ui
        .accent_color
        .unwrap_or(pc.candidate.selected_label_color);
    let base_backdrop = if is_dark {
        RgbaColor {
            red: 17,
            green: 18,
            blue: 20,
            alpha: 255,
        }
    } else {
        RgbaColor {
            red: 255,
            green: 255,
            blue: 255,
            alpha: 255,
        }
    };
    let keyboard_background = with_alpha(
        mix_color(pc.panel.background, accent, 0.07),
        pc.panel.background.alpha,
    );
    let override_keyboard_bg = overrides
        .pointer("/keyboard/background")
        .and_then(rgba_value);
    let flipped_background = override_keyboard_bg.filter(|&bg| {
        let ov_light = relative_luminance(composite_over(bg, base_backdrop)) >= 0.45;
        let pc_light = relative_luminance(composite_over(pc.panel.background, base_backdrop)) >= 0.45;
        ov_light != pc_light
    });
    let accent_surface = |amount: f32, background: Option<RgbaColor>| {
        let surface_base = background.unwrap_or(pc.panel.background);
        if ios {
            // UIKit kept both blends unrounded until the final resolved color.
            with_alpha(
                mix_color(surface_base, accent, 0.07 + 0.93 * amount),
                (255.0_f32
                    * if is_dark {
                        (0.66 + 0.36 * amount).min(0.82)
                    } else {
                        (0.44 + 0.72 * amount).min(0.66)
                    })
                .round() as u8,
            )
        } else {
            with_alpha(
                mix_color(background.unwrap_or(keyboard_background), accent, amount),
                surface_base.alpha,
            )
        }
    };
    let soft_background = accent_surface(0.22, flipped_background);
    let mut soft_key = json!({
        "background": color(soft_background),
        "pressedBackground": color(with_alpha(
            mix_color(soft_background, pc.candidate.pressed_background, 0.72),
            soft_background.alpha,
        )),
        "borderColor": color(with_alpha(accent, if is_dark { 107 } else { 153 })),
        "borderWidth": 1,
    });
    for field in ["pressedBackground", "borderColor", "borderWidth"] {
        if overrides["keyboard"]["key"].get(field).is_some() {
            soft_key.as_object_mut().unwrap().remove(field);
        }
    }

    mobile["isDark"] = json!(is_dark);
    mobile["keyboard"]["background"] = color(keyboard_background);
    if ios {
        mobile["keyboard"]["key"]["background"] =
            color(parse_color(if is_dark { "#1C222A61" } else { "#FFFFFF94" }).unwrap());
        if is_dark {
            mobile["keyboard"]["key"]["borderColor"] = color(parse_color("#FFFFFF17").unwrap());
        }
    }
    if pc.candidate.background.alpha > 0 {
        mobile["keyboard"]["key"]["background"] = color(if ios {
            with_alpha(pc.candidate.background, if is_dark { 87 } else { 133 })
        } else {
            pc.candidate.background
        });
    }
    for (field, value) in [
        ("foreground", color(pc.candidate.foreground)),
        ("hintForeground", color(pc.candidate.comment_color)),
        ("pressedBackground", color(pc.candidate.pressed_background)),
        ("pressedForeground", color(pc.candidate.pressed_foreground)),
        (
            "cornerRadius",
            json!(pc.candidate.corner_radius * 10.0 / 9.0),
        ),
        (
            "fontWeight",
            json!(match pc.font.weight {
                FontWeight::SemiBold => FontWeight::Regular,
                weight => weight,
            }),
        ),
    ] {
        mobile["keyboard"]["key"][field] = value;
    }
    mobile["keyboard"]["functionCommands"] = json!(FUNCTION_KEY_COMMANDS);
    mobile["keyboard"]["keyTypes"] = json!({
        "character": {}, "function": soft_key,
        "space": {}, "enter": {}, "backspace": {}, "shift": {}
    });
    mobile["keyboard"]["keyClasses"] = json!({
        "accent": soft_key,
    });
    if overrides.pointer("/keyboard/key/foreground").is_none() {
        mobile["keyboard"]["keyClasses"]["accent"]["foreground"] =
            color(pc.candidate.selected_foreground);
    }
    mobile["keyboard"]["keyStates"] = json!({
        "selected": {"background": color(pc.candidate.selected_background),
            "softBackground": color(pc.candidate.selected_background),
            "pressedBackground": color(with_alpha(
                mix_color(pc.candidate.selected_background, pc.candidate.pressed_background, 0.52),
                pc.candidate.selected_background.alpha,
            )),
            "foreground": color(pc.candidate.selected_foreground)}
    });
    if overrides
        .pointer("/keyboard/key/pressedBackground")
        .is_some()
    {
        mobile["keyboard"]["keyStates"]["selected"]
            .as_object_mut()
            .unwrap()
            .remove("pressedBackground");
    }
    mobile["keyboard"]["toolbar"]["foreground"] = color(pc.candidate.foreground);
    mobile["keyboard"]["toolbar"]["selectedForeground"] = color(pc.candidate.selected_foreground);
    for (field, value) in [
        (
            "activeBackground",
            color(accent_surface(0.13, flipped_background)),
        ),
        (
            "selectedBackground",
            color(accent_surface(0.18, flipped_background)),
        ),
        (
            "pressedBackground",
            color(accent_surface(0.24, flipped_background)),
        ),
        (
            "activeBorderColor",
            color(with_alpha(accent, if is_dark { 107 } else { 153 })),
        ),
    ] {
        mobile["keyboard"]["toolbar"][field] = value;
    }
    for (field, value) in [
        ("foreground", pc.candidate.foreground),
        ("selectedForeground", pc.candidate.selected_foreground),
        ("selectedBackground", pc.candidate.selected_background),
        ("commentColor", pc.candidate.comment_color),
        ("selectedCommentColor", pc.candidate.selected_comment_color),
        ("labelColor", pc.candidate.label_color),
        ("selectedLabelColor", pc.candidate.selected_label_color),
        ("itemBackground", pc.candidate.background),
        (
            "borderColor",
            with_alpha(accent, if is_dark { 62 } else { 89 }),
        ),
        ("selectedBorderColor", pc.candidate.selected_border_color),
        (
            "preeditForeground",
            if ios {
                pc.candidate.label_color
            } else {
                pc.candidate.foreground
            },
        ),
    ] {
        mobile["candidateBar"][field] = color(value);
    }
    for (field, value) in [
        ("borderWidth", 1.0),
        ("selectedBorderWidth", pc.candidate.border_width.max(1.0)),
        ("cornerRadius", pc.candidate.corner_radius * 8.0 / 9.0),
        ("paddingX", pc.candidate.padding_x.clamp(7.0, 9.0)),
        ("inlineGap", pc.candidate.inline_gap.clamp(2.0, 4.0)),
    ] {
        mobile["candidateBar"][field] = json!(value);
    }
    if let Some(indicator) = pc.candidate.selected_indicator_color {
        mobile["candidateBar"]["selectedIndicatorColor"] = color(indicator);
    }
    if !pc.candidate.selected_background_gradient.is_empty()
        && overrides["candidateBar"].get("selectedBackground").is_none()
    {
        mobile["candidateBar"]["selectedBackgroundGradient"] =
            json!(pc.candidate.selected_background_gradient);
        if let Some(angle) = pc.candidate.selected_background_gradient_angle {
            mobile["candidateBar"]["selectedBackgroundGradientAngle"] = json!(angle);
        }
    }

    merge(&mut mobile, &overrides);
    let keyboard_overrides = &overrides["keyboard"];
    if mobile.pointer("/keyboard/key/pressEffectColor").is_none()
        && std::iter::once(&keyboard_overrides["key"])
            .chain(
                ["keyTypes", "keyClasses"]
                    .into_iter()
                    .filter_map(|group| keyboard_overrides[group].as_object())
                    .flat_map(Map::values),
            )
            .filter_map(Value::as_object)
            .flat_map(Map::keys)
            .any(|field| {
                matches!(
                    field.as_str(),
                    "pressEffect" | "pressOverlay" | "pressNeighbors" | "pressDuration"
                )
            })
    {
        mobile["keyboard"]["key"]["pressEffectColor"] = color(accent);
    }
    let comment_position = overrides
        .pointer("/candidateBar/commentPosition")
        .and_then(|position| serde_json::from_value(position.clone()).ok())
        .unwrap_or(pc.candidate.comment_position);
    mobile["candidateBar"]["commentPosition"] = json!(comment_position);
    for (target, inherited) in [
        ("/keyboard/pageBackground", "/keyboard/background"),
        (
            "/keyboard/key/swipeHintForeground",
            "/keyboard/key/hintForeground",
        ),
        (
            "/keyboard/floating/borderColor",
            "/keyboard/key/borderColor",
        ),
        ("/candidateBar/expandedBackground", "/keyboard/background"),
        (
            "/keyboard/toolbar/buttonBackground",
            "/keyboard/key/background",
        ),
        (
            "/keyboard/toolbar/buttonBorderColor",
            "/keyboard/key/borderColor",
        ),
        (
            "/keyboard/toolbar/buttonBorderWidth",
            "/keyboard/key/borderWidth",
        ),
        (
            "/keyboard/toolbar/buttonCornerRadius",
            "/keyboard/key/cornerRadius",
        ),
    ] {
        if overrides.pointer(target).is_none() {
            let inherited = mobile.pointer(inherited).unwrap().clone();
            let (parent, field) = target.rsplit_once('/').unwrap();
            mobile.pointer_mut(parent).unwrap()[field] = inherited;
        }
    }
    if ios && overrides.pointer("/candidateBar/itemBackground").is_none() {
        mobile["candidateBar"]["itemBackground"] = mobile["keyboard"]["key"]["background"].clone();
    }
    if let Some(background) = overrides.pointer("/keyboard/keyStates/selected/background") {
        mobile["keyboard"]["keyStates"]["selected"]["softBackground"] = background.clone();
    }
    let mut shift_on = Map::new();
    overlay_colors(&mut shift_on, &mobile["keyboard"]["keyClasses"]["accent"]);
    shift_on.insert(
        "background".into(),
        mobile["keyboard"]["key"]["background"].clone(),
    );
    shift_on.insert(
        "borderColor".into(),
        color(pc.candidate.selected_border_color),
    );
    overlay_colors(
        &mut shift_on,
        &overrides["keyboard"]["keyStates"]["shiftOn"],
    );
    if let Some(angle) = overrides.pointer("/keyboard/keyStates/shiftOn/backgroundGradientAngle") {
        shift_on.insert("backgroundGradientAngle".into(), angle.clone());
    }
    mobile["keyboard"]["keyStates"]["shiftOn"] = Value::Object(shift_on);
    pin_key_fills(&mut mobile["keyboard"], &overrides);
    if mobile["keyboard"]["bubble"].is_object() {
        let key = &mobile["keyboard"]["key"];
        let defaults = json!({
            "background": key["pressedBackground"], "foreground": key["pressedForeground"],
            "borderColor": color(with_alpha(accent, 0)), "cornerRadius": key["cornerRadius"],
            "shadowLayers": [], "gap": 0, "fontSize": 28,
        });
        let own = mobile["keyboard"]["bubble"].take();
        mobile["keyboard"]["bubble"] = defaults;
        merge(&mut mobile["keyboard"]["bubble"], &own);
    }
    ensure_derived_mobile_contrast(
        &mut mobile,
        &overrides,
        pc,
        accent,
        base_backdrop,
        flipped_background.map(|_| accent_surface(0.22, None)),
    );
    resolve_keyboard_texture(&mut mobile["keyboard"], base_backdrop);
    let radius = mobile["keyboard"]["bubble"]["cornerRadius"].as_f64();
    sanitize_numbers(&mut mobile);
    if let Some(radius) = radius {
        mobile["keyboard"]["bubble"]["cornerRadius"] = json!(radius.clamp(0.0, MAX_BUBBLE_RADIUS));
    }
    mobile
}

/// D1: across layers the most specific `background` or `backgroundGradient`
/// wins, so solid layers above a key gradient carry `[]`. Idempotent.
fn pin_key_fills(keyboard: &mut Value, overrides: &Value) {
    let has_stops = |layer: &Value| {
        layer["backgroundGradient"]
            .as_array()
            .is_some_and(|stops| !stops.is_empty())
    };
    if !std::iter::once(&keyboard["key"])
        .chain(
            ["keyTypes", "keyClasses"]
                .into_iter()
                .filter_map(|group| keyboard[group].as_object())
                .flat_map(Map::values),
        )
        .any(has_stops)
    {
        return;
    }
    // shiftOn shows `key.background` by default, so it takes the key fill too.
    let own_fill = overrides.pointer("/keyboard/keyStates/shiftOn/backgroundGradient").cloned();
    let shift_on_fill = overrides
        .pointer("/keyboard/keyStates/shiftOn/background")
        .is_none()
        .then(|| keyboard["key"].get("backgroundGradient").cloned())
        .flatten();
    keyboard["keyStates"]["shiftOn"]["backgroundGradient"] =
        own_fill.or(shift_on_fill).unwrap_or_else(|| json!([]));
    for group in ["keyTypes", "keyClasses", "keyStates", "keyRows", "keyIds"] {
        for layer in keyboard
            .get_mut(group)
            .and_then(Value::as_object_mut)
            .into_iter()
            .flat_map(|layers| layers.values_mut())
        {
            if layer.get("background").is_some() && layer.get("backgroundGradient").is_none() {
                layer["backgroundGradient"] = json!([]);
            }
        }
    }
}

/// D14–D16: an absent or `none` texture emits none of its fields. Otherwise fill
/// scale 1 and an ink of #000 or #FFF at 0x1F by keyboard luminance, then cap alpha.
fn resolve_keyboard_texture(keyboard: &mut Value, backdrop: RgbaColor) {
    const FIELDS: [&str; 3] = [
        "backgroundTexture",
        "backgroundTextureColor",
        "backgroundTextureScale",
    ];
    let background = rgba_value(&keyboard["background"]).unwrap_or(backdrop);
    let Some(keyboard) = keyboard.as_object_mut() else {
        return;
    };
    if !matches!(
        keyboard.get(FIELDS[0]).and_then(Value::as_str),
        Some("grain" | "dots" | "grid" | "scanlines")
    ) {
        for field in FIELDS {
            keyboard.remove(field);
        }
        return;
    }
    let ink = if relative_luminance(composite_over(background, backdrop)) >= 0.45 {
        0
    } else {
        255
    };
    let mut texture = keyboard
        .get(FIELDS[1])
        .and_then(rgba_value)
        .unwrap_or(RgbaColor {
            red: ink,
            green: ink,
            blue: ink,
            alpha: 0x1F,
        });
    texture.alpha = texture.alpha.min(0x80);
    keyboard.insert(FIELDS[1].into(), color(texture));
    let scale = keyboard
        .get(FIELDS[2])
        .and_then(Value::as_f64)
        .unwrap_or(1.0);
    keyboard.insert(FIELDS[2].into(), json!(scale));
}

pub(crate) fn rgba_value(value: &Value) -> Option<RgbaColor> {
    let object = value.as_object()?;
    Some(RgbaColor {
        red: object.get("red")?.as_u64()?.min(255) as u8,
        green: object.get("green")?.as_u64()?.min(255) as u8,
        blue: object.get("blue")?.as_u64()?.min(255) as u8,
        alpha: object.get("alpha")?.as_u64()?.min(255) as u8,
    })
}

fn gradient_average(value: &Value) -> Option<RgbaColor> {
    let stops = value.as_array()?;
    if !matches!(stops.len(), 2 | 3) {
        return None;
    }
    let stops = stops.iter().map(rgba_value).collect::<Option<Vec<_>>>()?;
    let mean = |channel: fn(&RgbaColor) -> u8| {
        let sum: u16 = stops.iter().map(|stop| u16::from(channel(stop))).sum();
        (f32::from(sum) / stops.len() as f32).round() as u8
    };
    Some(RgbaColor {
        red: mean(|stop| stop.red),
        green: mean(|stop| stop.green),
        blue: mean(|stop| stop.blue),
        alpha: mean(|stop| stop.alpha),
    })
}

pub(crate) fn composite_over(fg: RgbaColor, bg: RgbaColor) -> RgbaColor {
    let a = fg.alpha as f32 / 255.0;
    let inv = 1.0 - a;
    RgbaColor {
        red: (fg.red as f32 * a + bg.red as f32 * inv).round().clamp(0.0, 255.0) as u8,
        green: (fg.green as f32 * a + bg.green as f32 * inv).round().clamp(0.0, 255.0) as u8,
        blue: (fg.blue as f32 * a + bg.blue as f32 * inv).round().clamp(0.0, 255.0) as u8,
        alpha: 255,
    }
}

pub(crate) fn relative_luminance(c: RgbaColor) -> f32 {
    fn channel(v: u8) -> f32 {
        let s = v as f32 / 255.0;
        if s <= 0.04045 {
            s / 12.92
        } else {
            ((s + 0.055) / 1.055).powf(2.4)
        }
    }
    0.2126 * channel(c.red) + 0.7152 * channel(c.green) + 0.0722 * channel(c.blue)
}

fn contrast_ratio(a: RgbaColor, b: RgbaColor) -> f32 {
    let la = relative_luminance(a);
    let lb = relative_luminance(b);
    let (hi, lo) = if la >= lb { (la, lb) } else { (lb, la) };
    (hi + 0.05) / (lo + 0.05)
}

fn best_readable_foreground(bg: RgbaColor) -> RgbaColor {
    let dark_ink = RgbaColor {
        red: 20,
        green: 22,
        blue: 26,
        alpha: 255,
    };
    let light_ink = RgbaColor {
        red: 255,
        green: 255,
        blue: 255,
        alpha: 255,
    };
    if contrast_ratio(light_ink, bg) >= contrast_ratio(dark_ink, bg) {
        light_ink
    } else {
        dark_ink
    }
}

/// Guard derived (non-overridden) accent key and toolbar colors against contrast
/// collapse when PC candidate selection polarity differs from soft mobile tints.
fn ensure_derived_mobile_contrast(
    mobile: &mut Value,
    overrides: &Value,
    pc: &ResolvedImeTheme,
    accent: RgbaColor,
    base_backdrop: RgbaColor,
    unflipped_soft_background: Option<RgbaColor>,
) {
    let Some(kb_bg_raw) = rgba_value(&mobile["keyboard"]["background"]) else {
        return;
    };
    let kb_bg = composite_over(kb_bg_raw, base_backdrop);

    // Preserve inherited foregrounds when a flipped soft surface loses contrast.
    if let (Some(fallback), Some(fg)) = (
        unflipped_soft_background,
        rgba_value(&mobile["keyboard"]["key"]["foreground"]),
    ) {
        let readable = |bg| {
            let bg = composite_over(bg, kb_bg);
            contrast_ratio(composite_over(fg, bg), bg) >= 4.5
        };
        for (group, name) in [("keyTypes", "function")] {
            let source = &overrides["keyboard"][group][name];
            if source.get("background").is_some() || source.get("foreground").is_some() {
                continue;
            }
            let style = &mut mobile["keyboard"][group][name];
            if rgba_value(&style["background"]).is_some_and(|bg| !readable(bg)) {
                let replacement = [
                    fallback,
                    with_alpha(fallback, 255),
                    parse_color("#FFFFFF").unwrap(),
                    parse_color("#000000").unwrap(),
                ]
                .into_iter()
                .find(|&bg| readable(bg));
                if let Some(bg) = replacement {
                    style["background"] = color(bg);
                }
            }
        }
    }

    // A gradient face guards its inherited foreground against the stop average
    // (D6). An authored `background` that differs from it stays the theme's call.
    if let (None, Some(fg)) = (
        overrides.pointer("/keyboard/key/foreground"),
        rgba_value(&mobile["keyboard"]["key"]["foreground"]),
    ) {
        for (group, name) in [("keyTypes", "function")] {
            let source = &overrides["keyboard"][group][name];
            let Some(average) = gradient_average(&source["backgroundGradient"]) else {
                continue;
            };
            if source.get("foreground").is_some()
                || rgba_value(&source["background"]) != Some(average)
            {
                continue;
            }
            let bg = composite_over(average, kb_bg);
            if contrast_ratio(composite_over(fg, bg), bg) < 4.5 {
                mobile["keyboard"][group][name]["foreground"] = color(best_readable_foreground(bg));
            }
        }
    }

    // 1. Accent key class foreground (only when neither key foreground nor accent foreground was overridden).
    if overrides.pointer("/keyboard/keyClasses/accent/foreground").is_none()
        && overrides.pointer("/keyboard/key/foreground").is_none()
    {
        if let (Some(acc_bg_raw), Some(acc_fg_raw)) = (
            rgba_value(&mobile["keyboard"]["keyClasses"]["accent"]["background"]),
            rgba_value(&mobile["keyboard"]["keyClasses"]["accent"]["foreground"]),
        ) {
            let acc_bg = composite_over(acc_bg_raw, kb_bg);
            let acc_fg = composite_over(acc_fg_raw, acc_bg);
            if contrast_ratio(acc_fg, acc_bg) < 4.5 {
                let key_fg = rgba_value(&mobile["keyboard"]["key"]["foreground"])
                    .map(|c| composite_over(c, acc_bg));
                let replacement = key_fg
                    .filter(|c| contrast_ratio(*c, acc_bg) >= 4.5)
                    .unwrap_or_else(|| best_readable_foreground(acc_bg));
                mobile["keyboard"]["keyClasses"]["accent"]["foreground"] = color(replacement);
            }
        }
    }

    let tb_bg = rgba_value(&mobile["keyboard"]["toolbar"]["background"])
        .map(|c| composite_over(c, kb_bg))
        .unwrap_or(kb_bg);

    // 2. Toolbar selectedBackground / selectedForeground.
    if let (Some(sel_bg_raw), Some(sel_fg_raw)) = (
        rgba_value(&mobile["keyboard"]["toolbar"]["selectedBackground"]),
        rgba_value(&mobile["keyboard"]["toolbar"]["selectedForeground"]),
    ) {
        let sel_bg = composite_over(sel_bg_raw, tb_bg);
        let sel_fg = composite_over(sel_fg_raw, sel_bg);
        if contrast_ratio(sel_fg, sel_bg) < 4.5 {
            let mut fixed = false;
            if overrides.pointer("/keyboard/toolbar/selectedBackground").is_none() {
                let candidate_sel_bg = composite_over(pc.candidate.selected_background, tb_bg);
                if contrast_ratio(composite_over(sel_fg_raw, candidate_sel_bg), candidate_sel_bg) >= 4.5 {
                    mobile["keyboard"]["toolbar"]["selectedBackground"] =
                        color(pc.candidate.selected_background);
                    fixed = true;
                }
            }
            if !fixed && overrides.pointer("/keyboard/toolbar/selectedForeground").is_none() {
                let tb_fg = rgba_value(&mobile["keyboard"]["toolbar"]["foreground"])
                    .map(|c| composite_over(c, sel_bg));
                let replacement = tb_fg
                    .filter(|c| contrast_ratio(*c, sel_bg) >= 4.5)
                    .unwrap_or_else(|| best_readable_foreground(sel_bg));
                mobile["keyboard"]["toolbar"]["selectedForeground"] = color(replacement);
            }
        }
    }

    // 3. Toolbar activeBackground.
    if overrides.pointer("/keyboard/toolbar/activeBackground").is_none() {
        if let (Some(act_bg_raw), Some(tb_fg_raw)) = (
            rgba_value(&mobile["keyboard"]["toolbar"]["activeBackground"]),
            rgba_value(&mobile["keyboard"]["toolbar"]["foreground"]),
        ) {
            let act_bg = composite_over(act_bg_raw, tb_bg);
            let tb_fg = composite_over(tb_fg_raw, act_bg);
            if contrast_ratio(tb_fg, act_bg) < 4.5 {
                let alpha = rgba_value(&mobile["keyboard"]["toolbar"]["buttonBackground"])
                    .map(|c| c.alpha.max(200))
                    .unwrap_or(230);
                let soft = with_alpha(mix_color(tb_bg, accent, 0.14), alpha);
                let eff = composite_over(soft, tb_bg);
                if contrast_ratio(composite_over(tb_fg_raw, eff), eff) >= 4.5 {
                    mobile["keyboard"]["toolbar"]["activeBackground"] = color(soft);
                } else {
                    mobile["keyboard"]["toolbar"]["activeBackground"] =
                        mobile["keyboard"]["toolbar"]["buttonBackground"].clone();
                }
            }
        }
    }

    // 4. Toolbar pressedBackground (renders with selectedForeground on all platforms).
    if overrides.pointer("/keyboard/toolbar/pressedBackground").is_none() {
        if let (Some(prs_bg_raw), Some(sel_fg_raw), Some(sel_bg_raw)) = (
            rgba_value(&mobile["keyboard"]["toolbar"]["pressedBackground"]),
            rgba_value(&mobile["keyboard"]["toolbar"]["selectedForeground"]),
            rgba_value(&mobile["keyboard"]["toolbar"]["selectedBackground"]),
        ) {
            let prs_bg = composite_over(prs_bg_raw, tb_bg);
            if contrast_ratio(composite_over(sel_fg_raw, prs_bg), prs_bg) < 4.5 {
                let black = RgbaColor { red: 0, green: 0, blue: 0, alpha: 255 };
                let white = RgbaColor { red: 255, green: 255, blue: 255, alpha: 255 };
                let darkened = with_alpha(mix_color(sel_bg_raw, black, 0.14), sel_bg_raw.alpha);
                let lightened = with_alpha(mix_color(sel_bg_raw, white, 0.14), sel_bg_raw.alpha);
                let eff_dark = composite_over(darkened, tb_bg);
                let eff_light = composite_over(lightened, tb_bg);
                let chosen = if contrast_ratio(composite_over(sel_fg_raw, eff_dark), eff_dark) >= 4.5 {
                    darkened
                } else if contrast_ratio(composite_over(sel_fg_raw, eff_light), eff_light) >= 4.5 {
                    lightened
                } else {
                    sel_bg_raw
                };
                mobile["keyboard"]["toolbar"]["pressedBackground"] = color(chosen);
            }
        }
    }
}

/// Resolve `key -> keyTypes -> keyClasses -> keyStates` for the current mode.
///
/// Function subtypes inherit `function`; shift inherits `character`.
/// States only override colors, and `shiftOn` only applies to a shift action.
pub(crate) fn resolve_mobile_key_style(
    mobile: &Value,
    key: &crate::mobile_layout::MobileKey,
    ascii_mode: bool,
    selected: bool,
    shift_on: bool,
) -> Value {
    resolve_mobile_key_style_at(mobile, key, None, ascii_mode, selected, shift_on)
}

/// [`resolve_mobile_key_style`] plus the color-only selectors: `keyRows.<row>`
/// after the base key type (non-shift character keys whose value is one a-z or
/// 0-9 character) and `keyIds.<value>` after the classes. `row` is the authored
/// row on the letters layer, else None.
pub(crate) fn resolve_mobile_key_style_at(
    mobile: &Value,
    key: &crate::mobile_layout::MobileKey,
    row: Option<usize>,
    ascii_mode: bool,
    selected: bool,
    shift_on: bool,
) -> Value {
    let keyboard = &mobile["keyboard"];
    let command = effective_command_type(key, ascii_mode);
    let function = is_function_key_command(command);
    let value = if ascii_mode {
        key.ascii_value.as_deref()
    } else {
        None
    }
    .or(key.value.as_deref())
    .unwrap_or(&key.label);
    let mut style = keyboard["key"].clone();
    merge(
        &mut style,
        &keyboard["keyTypes"][if function { "function" } else { "character" }],
    );
    // D11: rows tint the keyIds domain only, so ，。 and arrows keep their look.
    let id_key = matches!(value.as_bytes(), [b'a'..=b'z' | b'0'..=b'9']);
    if let Some(row) = row.filter(|_| id_key && !function && command != "shift") {
        merge_colors(&mut style, &keyboard["keyRows"][row.to_string().as_str()]);
    }
    if matches!(command, "space" | "enter" | "backspace" | "shift") {
        merge(&mut style, &keyboard["keyTypes"][command]);
    }
    let accent = key.style.as_deref() == Some("accent");
    if accent {
        merge(&mut style, &keyboard["keyClasses"]["accent"]);
    }
    merge_colors(&mut style, &keyboard["keyIds"][value]);
    if selected {
        let mut state = Map::new();
        overlay_colors(&mut state, &keyboard["keyStates"]["selected"]);
        if function || accent {
            if let Some(background) = keyboard["keyStates"]["selected"].get("softBackground") {
                state.insert("background".into(), background.clone());
            }
        }
        if let Some(angle) = keyboard["keyStates"]["selected"].get("backgroundGradientAngle") {
            state.insert("backgroundGradientAngle".into(), angle.clone());
        }
        merge(&mut style, &Value::Object(state));
    }
    if shift_on && command == "shift" {
        let mut state = Map::new();
        overlay_colors(&mut state, &keyboard["keyStates"]["shiftOn"]);
        if let Some(angle) = keyboard["keyStates"]["shiftOn"].get("backgroundGradientAngle") {
            state.insert("backgroundGradientAngle".into(), angle.clone());
        }
        merge(&mut style, &Value::Object(state));
    }
    style
}

fn merge_colors(style: &mut Value, source: &Value) {
    let mut colors = Map::new();
    overlay_colors(&mut colors, source);
    merge(style, &Value::Object(colors));
}

/// A bubble of the largest size may be round.
pub(crate) const MAX_BUBBLE_RADIUS: f64 = 48.0;

/// Shared source-validation and final-resolution ranges for mobile appearance.
pub(crate) fn sanitize_mobile_number(field: &str, value: f64) -> Option<f64> {
    let (min, max) = match field {
        "backgroundGradientAngle" | "selectedBackgroundGradientAngle" => (0.0, 360.0),
        "keyInsetX" | "keyInsetY" => (0.0, 4.0),
        // Of the bubble. A negative gap lets it overlap its key.
        "width" | "height" => (0.0, 96.0),
        "gap" => (-12.0, 16.0),
        "fontSize" => (16.0, 48.0),
        "backgroundOpacity" => (0.0, 1.0),
        "borderWidth" | "buttonBorderWidth" => (0.0, 2.0),
        "selectedBorderWidth" => (0.0, 3.0),
        "cornerRadius" | "buttonCornerRadius" => (0.0, 24.0),
        "paddingX" => (0.0, 28.0),
        "inlineGap" => (0.0, 18.0),
        "shadowOffsetY" => (0.0, 4.0),
        "shadowOffsetX" | "highlightOffsetX" | "highlightOffsetY" => (-4.0, 4.0),
        "shadowBlur" | "highlightBlur" => (0.0, 8.0),
        "pressDuration" => (0.0, 200.0),
        "keyPressDuration" => (0.0, 250.0),
        "panelTransitionDuration" => (0.0, 500.0),
        "tabSwitchDuration" => (0.0, 400.0),
        "popupEnterDuration" => (0.0, 350.0),
        "backgroundTextureScale" => (0.5, 2.0),
        "fontScale" | "hintFontScale" => (0.8, 1.3),
        "commentFontSize" | "labelFontSize" => (9.0, 24.0),
        _ => return None,
    };
    value.is_finite().then(|| value.clamp(min, max))
}

fn effective_command_type(key: &crate::mobile_layout::MobileKey, ascii_mode: bool) -> &str {
    crate::mobile_layout::effective_tap_command_type(key, ascii_mode)
}

fn color(value: RgbaColor) -> Value {
    json!(value)
}

/// Keep stored, inherited color values intact. Apply the multiplier only to renderer output.
pub(crate) fn apply_background_opacity(mobile: &mut Value) {
    let opacity = mobile["keyboard"]["backgroundOpacity"]
        .as_f64()
        .unwrap_or(1.0)
        .clamp(0.0, 1.0);
    if opacity == 1.0 {
        return;
    }
    fn scale_alpha(value: &mut Value, opacity: f64) {
        if let Some(alpha) = value.get_mut("alpha") {
            if let Some(byte) = alpha.as_u64() {
                *alpha = json!((byte as f64 * opacity).round() as u8);
            }
        }
    }
    fn scale(value: &mut Value, opacity: f64) {
        if let Some(fields) = value.as_object_mut() {
            for (field, value) in fields {
                if field == "background"
                    || field.ends_with("Background")
                    || field == "backgroundTextureColor"
                {
                    scale_alpha(value, opacity);
                } else if is_gradient_field(field) {
                    for stop in value.as_array_mut().into_iter().flatten() {
                        scale_alpha(stop, opacity);
                    }
                } else if value.is_object() {
                    scale(value, opacity);
                }
            }
        }
    }
    scale(mobile, opacity);
}

fn is_color_field(field: &str) -> bool {
    matches!(
        field,
        "background"
            | "pageBackground"
            | "foreground"
            | "hintForeground"
            | "pressedBackground"
            | "pressedForeground"
            | "borderColor"
            | "shadowColor"
            | "pressedShadowColor"
            | "highlightColor"
            | "pressEffectColor"
            | "swipeHintForeground"
            | "selectedForeground"
            | "selectedBackground"
            | "itemBackground"
            | "selectedBorderColor"
            | "selectedIndicatorColor"
            | "labelColor"
            | "selectedLabelColor"
            | "selectedCommentColor"
            | "buttonBackground"
            | "buttonBorderColor"
            | "activeBackground"
            | "activeBorderColor"
            | "commentColor"
            | "preeditForeground"
            | "preeditBackground"
            | "expandedBackground"
            | "backgroundTextureColor"
            | "separatorColor"
    )
}

fn is_gradient_field(field: &str) -> bool {
    matches!(field, "backgroundGradient" | "selectedBackgroundGradient")
}

fn overlay_colors(target: &mut Map<String, Value>, source: &Value) {
    if let Some(source) = source.as_object() {
        for (field, value) in source {
            if is_color_field(field) || field == "backgroundGradient" {
                target.insert(field.clone(), value.clone());
            }
        }
    }
}

fn merge(target: &mut Value, source: &Value) {
    if let Some(source) = source.as_object() {
        if !target.is_object() {
            *target = json!({});
        }
        for (field, value) in source {
            if value.is_object() {
                merge(&mut target[field], value);
            } else {
                target[field] = value.clone();
            }
        }
    }
}

fn normalize_colors(value: &mut Value) {
    fn normalize_color(value: &mut Value) {
        if let Some(parsed) = value.as_str().and_then(parse_color) {
            *value = color(parsed);
        }
    }
    if let Some(object) = value.as_object_mut() {
        for (field, value) in object {
            if is_color_field(field) {
                normalize_color(value);
            } else if is_gradient_field(field) {
                if let Some(stops) = value.as_array_mut() {
                    stops.iter_mut().for_each(normalize_color);
                }
            } else if field == "shadowLayers" {
                let layers = value.as_array_mut().into_iter().flatten();
                layers.filter_map(|layer| layer.get_mut("color")).for_each(normalize_color);
            } else {
                normalize_colors(value);
            }
        }
    }
}

fn sanitize_numbers(value: &mut Value) {
    if let Some(object) = value.as_object_mut() {
        for (field, value) in object {
            if let Some(number) = value
                .as_f64()
                .and_then(|number| sanitize_mobile_number(field, number))
            {
                *value = json!(number);
            } else {
                sanitize_numbers(value);
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::source::{parse_theme_source_json, resolve_theme_source};
    use crate::{resolve_compiled_theme_yaml, EffectiveColorScheme};

    fn gradient_source(keyboard: Value) -> Value {
        json!({
            "version": 3,
            "meta": {"id": "test.gradient", "name": "Gradient"},
            "mobile": {"keyboard": keyboard}
        })
    }

    #[test]
    fn gradient_validation_accepts_only_supported_color_lists() {
        for (stops, accepted) in [
            (json!([]), true),
            (json!(["#000", "transparent"]), true),
            (json!(["#000", "#123456", "#FEDCBA98"]), true),
            (json!(["#000"]), false),
            (json!(["#000", "#123", "#456", "#789"]), false),
            (json!(["#000", "bad"]), false),
        ] {
            let source = parse_theme_source_json(
                &gradient_source(json!({"backgroundGradient": stops})).to_string(),
            )
            .unwrap();
            let theme = resolve_theme_source(&source, EffectiveColorScheme::Light);
            let gradient = theme.mobile.pointer("/keyboard/backgroundGradient");
            assert_eq!(gradient.is_some(), accepted, "{stops}");
            if let Some(gradient) = gradient {
                let gradient = gradient.as_array().unwrap();
                assert_eq!(gradient.len(), stops.as_array().unwrap().len());
                assert!(gradient.iter().all(|stop| rgba_value(stop).is_some()));
                let system_dark = resolve_theme_source(&source, EffectiveColorScheme::Dark);
                assert_eq!(system_dark.mobile["isDark"], gradient.is_empty());
            } else {
                assert_eq!(
                    source.report.dropped,
                    ["mobile.keyboard.backgroundGradient"]
                );
            }
        }
    }

    #[test]
    fn gradient_injects_average_only_without_an_explicit_background() {
        for (background, expected) in [(None, "#303C4860"), (Some("#12345678"), "#12345678")] {
            let mut keyboard = json!({"backgroundGradient": ["#000C1840", "#303C4860", "#606C7880"]});
            if let Some(background) = background {
                keyboard["background"] = json!(background);
            }
            let source =
                parse_theme_source_json(&gradient_source(keyboard).to_string()).unwrap();
            let theme = resolve_theme_source(&source, EffectiveColorScheme::Light);
            let expected = color(parse_color(expected).unwrap());
            for path in [
                "/keyboard/background",
                "/keyboard/pageBackground",
                "/candidateBar/expandedBackground",
            ] {
                assert_eq!(theme.mobile.pointer(path), Some(&expected), "{path}");
            }
        }
    }

    #[test]
    fn gradient_flipped_keyboard_keeps_inherited_key_foregrounds_readable() {
        let mut source = gradient_source(json!({"backgroundGradient": ["#181818", "#282828"]}));
        source["meta"]["appearance"] = json!("light");
        source["common"]["accentColor"] = json!("#3264D0");
        source["pc"]["candidate"]["foreground"] = json!("#6F6F6F");
        let source = parse_theme_source_json(&source.to_string()).unwrap();
        let theme = resolve_theme_source(&source, EffectiveColorScheme::Light);
        let keyboard = &theme.mobile["keyboard"];
        let keyboard_bg = composite_over(
            rgba_value(&keyboard["background"]).unwrap(),
            parse_color("#FFFFFF").unwrap(),
        );
        for (group, name) in [("keyTypes", "function")] {
            let key = &keyboard[group][name];
            assert!(
                key.get("foreground").is_none(),
                "{name} must inherit foreground"
            );
            let bg = composite_over(rgba_value(&key["background"]).unwrap(), keyboard_bg);
            let fg = composite_over(rgba_value(&keyboard["key"]["foreground"]).unwrap(), bg);
            let ratio = contrast_ratio(fg, bg);
            assert!(ratio >= 4.5, "{name} contrast {ratio:.2} < 4.5");
        }
        assert_eq!(keyboard_bg, parse_color("#202020").unwrap());
    }

    #[test]
    fn gradient_variant_and_opacity_survive_compilation() {
        let mut source = gradient_source(json!({
            "backgroundGradient": ["#102030FF", "#40506080"],
            "backgroundOpacity": 0.5
        }));
        source["dark"]["mobile"]["keyboard"]["backgroundGradient"] = json!([]);
        let source = parse_theme_source_json(&source.to_string()).unwrap();
        let compiled = crate::source::compile_theme(&source, "").unwrap();
        for (scheme, expected) in [
            (
                EffectiveColorScheme::Light,
                json!([
                    {"red": 16, "green": 32, "blue": 48, "alpha": 128},
                    {"red": 64, "green": 80, "blue": 96, "alpha": 64}
                ]),
            ),
            (EffectiveColorScheme::Dark, json!([])),
        ] {
            let theme = crate::resolve_compiled_theme_yaml(&compiled, scheme);
            let resolved: Value =
                serde_json::from_str(&crate::resolved_theme_json(&theme).unwrap()).unwrap();
            let keyboard = &resolved["mobile"]["keyboard"];
            assert_eq!(keyboard["backgroundGradient"], expected);
            // Omission preserves the renderer default of 180 degrees.
            assert!(keyboard.get("backgroundGradientAngle").is_none());
        }
    }

    #[test]
    fn glow_fields_resolve_and_pressed_color_overlays_key_state() {
        let source = parse_theme_source_json(
            &gradient_source(json!({
                "key": {"shadowBlur": 12, "pressedShadowColor": "#00EEFF88"},
                "keyTypes": {"function": {"shadowBlur": -1}},
                "keyStates": {"selected": {"pressedShadowColor": "#10203040"}}
            }))
            .to_string(),
        )
        .unwrap();
        let theme = resolve_theme_source(&source, EffectiveColorScheme::Light);
        let keyboard = &theme.mobile["keyboard"];
        assert_eq!(keyboard["key"]["shadowBlur"], 8.0);
        assert_eq!(keyboard["keyTypes"]["function"]["shadowBlur"], 0.0);
        assert_eq!(
            keyboard["key"]["pressedShadowColor"],
            json!({"red": 0, "green": 238, "blue": 255, "alpha": 136})
        );
        let selected =
            resolve_mobile_key_style(&theme.mobile, &key(json!({"label":"a"})), false, true, false);
        assert_eq!(
            selected["pressedShadowColor"],
            json!({"red": 16, "green": 32, "blue": 48, "alpha": 64})
        );
    }

    /// A damaged or hand-edited file. Not every input method catches a panic.
    #[test]
    fn odd_shadow_layers_in_a_compiled_theme_do_not_panic() {
        for layers in ["['#1C306838']", "[1, [2], null, {}]", "[{color: [], offsetY: x}]", "x"] {
            let mobile = format!("{{keyboard: {{bubble: {{shadowLayers: {layers}}}}}}}");
            let yaml = format!("themeHash: x\nmobile: {mobile}\ndark: {{mobile: {mobile}}}\n");
            for scheme in [EffectiveColorScheme::Light, EffectiveColorScheme::Dark] {
                let theme = resolve_compiled_theme_yaml(&yaml, scheme);
                assert!(theme.mobile["keyboard"]["bubble"]["background"].is_object(), "{layers}");
            }
        }
    }

    fn press_fx_source(keyboard: Value) -> Value {
        json!({
            "version": 3,
            "meta": {"id": "test.press-fx", "name": "Press effects", "appearance": "both"},
            "mobile": {"keyboard": keyboard}
        })
    }

    #[test]
    fn press_fx_enum_fields_validate() {
        for (field, accepted, cross_list) in [
            (
                "pressEffect",
                "none sink scale bounce jelly lift glow flash ripple outline labelPop colorCycle shine swing",
                "confetti",
            ),
            (
                "pressOverlay",
                "none ring sparkle confetti stars bubble wave ink charFly firework snow petals hearts coins lanterns bolt pixels",
                "sink",
            ),
            ("pressNeighbors", "none avoid shrink domino shake lightWave rainbowWave", "ring"),
        ] {
            for value in accepted.split_whitespace() {
                let source = press_fx_source(json!({"key": {field: value}}));
                let source = parse_theme_source_json(&source.to_string()).unwrap();
                let theme = resolve_theme_source(&source, EffectiveColorScheme::Light);
                assert_eq!(theme.mobile["keyboard"]["key"][field], value, "{field}");
                assert!(source.report.unknown.is_empty());
                assert!(source.report.dropped.is_empty());
            }
            for value in [json!(cross_list), json!("Scale"), json!(""), json!(3)] {
                let source = press_fx_source(json!({"key": {field: value}}));
                let source = parse_theme_source_json(&source.to_string()).unwrap();
                assert_eq!(
                    source.report.dropped,
                    [format!("mobile.keyboard.key.{field}")]
                );
                assert!(source.value()["mobile"]["keyboard"]["key"]
                    .get(field)
                    .is_none());
            }
        }
    }

    #[test]
    fn press_fx_layers_per_key_type() {
        let mut source = press_fx_source(json!({
            "key": {"pressEffect": "scale", "pressOverlay": "sparkle"},
            "keyTypes": {
                "function": {"pressOverlay": "none"},
                "enter": {"pressOverlay": "confetti", "pressDuration": 150},
                "backspace": {"pressNeighbors": "shake"}
            },
            "keyClasses": {"accent": {"pressEffect": "bounce"}}
        }));
        source["dark"]["mobile"]["keyboard"]["key"]["pressOverlay"] = json!("none");
        let source = parse_theme_source_json(&source.to_string()).unwrap();
        let light = resolve_theme_source(&source, EffectiveColorScheme::Light);
        let letter = style(&light.mobile, "input");
        assert_eq!(letter["pressEffect"], "scale");
        assert_eq!(letter["pressOverlay"], "sparkle");
        assert!(letter.get("pressNeighbors").is_none());
        let enter = style(&light.mobile, "enter");
        assert_eq!(enter["pressEffect"], "scale");
        assert_eq!(enter["pressOverlay"], "confetti");
        assert_eq!(enter["pressDuration"], 150.0);
        assert_eq!(style(&light.mobile, "space")["pressOverlay"], "none");
        let backspace = style(&light.mobile, "backspace");
        assert_eq!(backspace["pressOverlay"], "none");
        assert_eq!(backspace["pressNeighbors"], "shake");
        assert_eq!(style(&light.mobile, "shift")["pressOverlay"], "sparkle");
        let accent = key(json!({"label": "a", "style": "accent"}));
        assert_eq!(
            resolve_mobile_key_style(&light.mobile, &accent, false, false, false)["pressEffect"],
            "bounce"
        );
        let dark = resolve_theme_source(&source, EffectiveColorScheme::Dark);
        assert_eq!(style(&dark.mobile, "input")["pressOverlay"], "none");
    }

    #[test]
    fn press_fx_states_change_colors_only() {
        let source = press_fx_source(json!({
            "key": {"pressEffect": "scale", "pressOverlay": "sparkle"},
            "keyStates": {
                "selected": {"pressEffect": "jelly", "pressEffectColor": "#F0F"},
                "shiftOn": {"pressOverlay": "ring"}
            }
        }));
        let source = parse_theme_source_json(&source.to_string()).unwrap();
        assert_eq!(
            source.report.unknown,
            [
                "mobile.keyboard.keyStates.selected.pressEffect",
                "mobile.keyboard.keyStates.shiftOn.pressOverlay"
            ]
        );
        let theme = resolve_theme_source(&source, EffectiveColorScheme::Light);
        let selected = resolve_mobile_key_style(
            &theme.mobile,
            &key(json!({"label": "a"})),
            false,
            true,
            false,
        );
        assert_eq!(selected["pressEffect"], "scale");
        assert_eq!(
            selected["pressEffectColor"],
            json!({"red": 255, "green": 0, "blue": 255, "alpha": 255})
        );
        let shift = key(json!({"label": "↑", "action": {"type": "shift"}}));
        assert_eq!(
            resolve_mobile_key_style(&theme.mobile, &shift, false, false, true)["pressOverlay"],
            "sparkle"
        );
    }

    #[test]
    fn press_effect_color_is_a_color_field() {
        let source = press_fx_source(json!({
            "backgroundOpacity": 0.5,
            "key": {"pressEffectColor": "#FF00FF88"},
            "keyClasses": {"accent": {"pressEffectColor": "#123456"}}
        }));
        let source = parse_theme_source_json(&source.to_string()).unwrap();
        let theme = resolve_theme_source(&source, EffectiveColorScheme::Light);
        let expected = json!({"red": 255, "green": 0, "blue": 255, "alpha": 0x88});
        assert_eq!(
            theme.mobile["keyboard"]["key"]["pressEffectColor"],
            expected
        );
        let resolved: Value =
            serde_json::from_str(&crate::resolved_theme_json(&theme).unwrap()).unwrap();
        assert_eq!(
            resolved["mobile"]["keyboard"]["key"]["pressEffectColor"],
            expected
        );
        assert_eq!(
            theme.mobile["keyboard"]["keyStates"]["shiftOn"]["pressEffectColor"],
            json!({"red": 18, "green": 52, "blue": 86, "alpha": 255})
        );
    }

    #[test]
    fn highlight_color_resolves_to_rgba_in_key_and_states() {
        let source = press_fx_source(json!({
            "key": {"highlightColor": "#FFFFFFCC"},
            "keyStates": {"selected": {"highlightColor": "#123456"}}
        }));
        let source = parse_theme_source_json(&source.to_string()).unwrap();
        assert!(source.report.unknown.is_empty(), "{:?}", source.report);
        let theme = resolve_theme_source(&source, EffectiveColorScheme::Light);
        let key = json!({"red": 255, "green": 255, "blue": 255, "alpha": 0xCC});
        assert_eq!(theme.mobile["keyboard"]["key"]["highlightColor"], key);
        let style = |selected| {
            resolve_mobile_key_style(
                &theme.mobile,
                &self::key(json!({"label": "a"})),
                false,
                selected,
                false,
            )["highlightColor"]
                .clone()
        };
        assert_eq!(style(false), key);
        assert_eq!(
            style(true),
            json!({"red": 18, "green": 52, "blue": 86, "alpha": 255})
        );
    }

    #[test]
    fn shadow_stack_numbers_clamp_through_the_source() {
        let source = press_fx_source(json!({
            "key": {
                "shadowOffsetX": 5, "shadowOffsetY": -1,
                "highlightOffsetY": -9, "highlightBlur": 9
            },
            "keyTypes": {"function": {"highlightOffsetX": -2.5}}
        }));
        let source = parse_theme_source_json(&source.to_string()).unwrap();
        let report = &source.report;
        assert!(
            report.unknown.is_empty() && report.dropped.is_empty(),
            "{report:?}"
        );
        for field in [
            "shadowOffsetX",
            "shadowOffsetY",
            "highlightOffsetY",
            "highlightBlur",
        ] {
            assert!(report
                .clamped
                .contains(&format!("mobile.keyboard.key.{field}")));
        }
        let keyboard =
            &resolve_theme_source(&source, EffectiveColorScheme::Light).mobile["keyboard"];
        assert_eq!(keyboard["key"]["shadowOffsetX"], 4.0);
        assert_eq!(keyboard["key"]["shadowOffsetY"], 0.0);
        assert_eq!(keyboard["key"]["highlightOffsetY"], -4.0);
        assert_eq!(keyboard["key"]["highlightBlur"], 8.0);
        assert_eq!(keyboard["keyTypes"]["function"]["highlightOffsetX"], -2.5);
    }

    #[test]
    fn press_fx_default_color_only_when_opted_in() {
        for keyboard in [
            json!({"key": {"pressOverlay": "ring"}}),
            json!({"keyTypes": {"enter": {"pressOverlay": "ring"}}}),
            json!({"keyClasses": {"accent": {"pressOverlay": "ring"}}}),
        ] {
            let mut source = press_fx_source(keyboard);
            source["common"]["accentColor"] = json!("#123456");
            source["dark"]["common"]["accentColor"] = json!("#ABCDEF");
            let source = parse_theme_source_json(&source.to_string()).unwrap();
            for (scheme, expected) in [
                (
                    EffectiveColorScheme::Light,
                    json!({"red": 18, "green": 52, "blue": 86, "alpha": 255}),
                ),
                (
                    EffectiveColorScheme::Dark,
                    json!({"red": 171, "green": 205, "blue": 239, "alpha": 255}),
                ),
            ] {
                let theme = resolve_theme_source(&source, scheme);
                assert_eq!(
                    theme.mobile["keyboard"]["key"]["pressEffectColor"],
                    expected
                );
            }
        }

        fn assert_no_press_fx(value: &Value) {
            if let Some(fields) = value.as_object() {
                for (field, value) in fields {
                    assert!(
                        ![
                            "pressEffect",
                            "pressOverlay",
                            "pressNeighbors",
                            "pressDuration",
                            "pressEffectColor"
                        ]
                        .contains(&field.as_str()),
                        "unexpected field {field}"
                    );
                    assert_no_press_fx(value);
                }
            } else if let Some(values) = value.as_array() {
                values.iter().for_each(assert_no_press_fx);
            }
        }
        for keyboard in [
            json!({}),
            json!({"key": {"pressedBackground": "#123", "pressedShadowColor": "#456"}}),
        ] {
            let source = parse_theme_source_json(&press_fx_source(keyboard).to_string()).unwrap();
            for scheme in [EffectiveColorScheme::Light, EffectiveColorScheme::Dark] {
                assert_no_press_fx(&resolve_theme_source(&source, scheme).mobile);
            }
        }
    }

    #[test]
    fn press_fx_survive_compilation() {
        let mut source = press_fx_source(json!({"key": {
            "pressEffect": "scale", "pressOverlay": "wave", "pressNeighbors": "avoid",
            "pressDuration": 170, "pressEffectColor": "#FEDCBA90"
        }}));
        source["dark"]["mobile"]["keyboard"]["key"] = json!({
            "pressEffect": "lift", "pressOverlay": "ring", "pressNeighbors": "shrink",
            "pressDuration": 130, "pressEffectColor": "#01234567"
        });
        let source = parse_theme_source_json(&source.to_string()).unwrap();
        let compiled = crate::source::compile_theme(&source, "").unwrap();
        for (scheme, body, overlay, neighbors, duration, rgba) in [
            (
                EffectiveColorScheme::Light,
                "scale",
                "wave",
                "avoid",
                170.0,
                json!({"red": 254, "green": 220, "blue": 186, "alpha": 144}),
            ),
            (
                EffectiveColorScheme::Dark,
                "lift",
                "ring",
                "shrink",
                130.0,
                json!({"red": 1, "green": 35, "blue": 69, "alpha": 103}),
            ),
        ] {
            let theme = crate::resolve_compiled_theme_yaml(&compiled, scheme);
            let key = &theme.mobile["keyboard"]["key"];
            assert_eq!(key["pressEffect"], body);
            assert_eq!(key["pressOverlay"], overlay);
            assert_eq!(key["pressNeighbors"], neighbors);
            assert_eq!(key["pressDuration"], duration);
            assert_eq!(key["pressEffectColor"], rgba);
        }
    }

    #[test]
    fn key_gradient_lengths_validate_per_layer_and_variant() {
        for (stops, accepted) in [
            (json!([]), true),
            (json!(["#000", "#FFFFFF80"]), true),
            (json!(["#000", "#123456", "#FEDCBA98"]), true),
            (json!(["#000"]), false),
            (json!(["#000", "#123", "#456", "#789"]), false),
        ] {
            let mut source = press_fx_source(json!({
                "key": {"backgroundGradient": stops},
                "keyTypes": {"function": {"backgroundGradient": stops}}
            }));
            source["dark"]["mobile"]["keyboard"]["key"]["backgroundGradient"] = stops.clone();
            let source = parse_theme_source_json(&source.to_string()).unwrap();
            assert!(source.report.unknown.is_empty(), "{:?}", source.report);
            let mut dropped = source.report.dropped.clone();
            dropped.sort();
            let expected_dropped: &[&str] = if accepted {
                &[]
            } else {
                &[
                    "dark.mobile.keyboard.key.backgroundGradient",
                    "mobile.keyboard.key.backgroundGradient",
                    "mobile.keyboard.keyTypes.function.backgroundGradient",
                ]
            };
            assert_eq!(dropped, expected_dropped, "{stops}");
            for scheme in [EffectiveColorScheme::Light, EffectiveColorScheme::Dark] {
                let keyboard = &resolve_theme_source(&source, scheme).mobile["keyboard"];
                for layer in [&keyboard["key"], &keyboard["keyTypes"]["function"]] {
                    let gradient = layer.get("backgroundGradient").and_then(Value::as_array);
                    if accepted {
                        let gradient = gradient.unwrap_or_else(|| panic!("{stops} {scheme:?}"));
                        assert_eq!(gradient.len(), stops.as_array().unwrap().len());
                        assert!(gradient.iter().all(|stop| rgba_value(stop).is_some()));
                    } else {
                        assert!(gradient.is_none(), "{stops} {scheme:?}");
                    }
                }
            }
        }
    }

    #[test]
    fn key_gradient_injects_average_only_without_an_explicit_background() {
        for (background, expected) in [(None, "#303C4860"), (Some("#12345678"), "#12345678")] {
            let mut layer = json!({"backgroundGradient": ["#000C1840", "#303C4860", "#606C7880"]});
            if let Some(background) = background {
                layer["background"] = json!(background);
            }
            let source = parse_theme_source_json(
                &gradient_source(json!({
                    "key": layer,
                    "keyTypes": {"function": layer},
                    "keyClasses": {"accent": layer}
                }))
                .to_string(),
            )
            .unwrap();
            let theme = resolve_theme_source(&source, EffectiveColorScheme::Light);
            let expected = color(parse_color(expected).unwrap());
            for path in [
                "/keyboard/key/background",
                "/keyboard/toolbar/buttonBackground",
                "/keyboard/keyTypes/function/background",
                "/keyboard/keyClasses/accent/background",
            ] {
                assert_eq!(theme.mobile.pointer(path), Some(&expected), "{path}");
            }
        }
    }

    #[test]
    fn key_gradient_yields_to_more_specific_solid_fills() {
        let rgba = |stops: &Value| {
            Some(Value::Array(
                stops
                    .as_array()
                    .unwrap()
                    .iter()
                    .map(|stop| color(parse_color(stop.as_str().unwrap()).unwrap()))
                    .collect(),
            ))
        };
        let key_stops = json!(["#FFFFFF", "#D0D8E8"]);
        let function_stops = json!(["#7D96C8", "#4B6088", "#26324D"]);
        let resolve = |keyboard: Value| {
            let source = parse_theme_source_json(&press_fx_source(keyboard).to_string()).unwrap();
            resolve_theme_source(&source, EffectiveColorScheme::Light).mobile
        };
        let fill = |mobile: &Value, spec: Value, selected: bool, shift_on: bool| {
            resolve_mobile_key_style(mobile, &key(spec), false, selected, shift_on)
                .get("backgroundGradient")
                .cloned()
        };
        let letter = json!({"label": "a"});
        let shift = json!({"label": "↑", "action": {"type": "shift"}});
        let command = |name: &str| json!({"label": "a", "action": {"type": name}});
        let pinned = Some(json!([]));

        let mobile = resolve(json!({"key": {"backgroundGradient": key_stops}}));
        let key_fill = rgba(&key_stops);
        assert_eq!(fill(&mobile, letter.clone(), false, false), key_fill);
        assert_eq!(fill(&mobile, command("space"), false, false), pinned);
        assert_eq!(fill(&mobile, command("enter"), false, false), pinned);
        assert_eq!(fill(&mobile, letter.clone(), true, false), pinned);
        let accent = json!({"label": "a", "style": "accent"});
        assert_eq!(fill(&mobile, accent, false, false), pinned);
        assert_eq!(fill(&mobile, json!({"label": "，"}), false, false), key_fill);
        assert_eq!(fill(&mobile, shift.clone(), false, false), key_fill);
        assert_eq!(fill(&mobile, shift.clone(), false, true), key_fill);

        // A function gradient alone still yields to the accent class and selection.
        let mobile = resolve(json!({
            "keyTypes": {"function": {"backgroundGradient": function_stops}},
            "keyStates": {"shiftOn": {"background": "#123456"}}
        }));
        let function_fill = rgba(&function_stops);
        assert_eq!(fill(&mobile, command("space"), false, false), function_fill);
        assert_eq!(fill(&mobile, command("space"), true, false), pinned);
        let accent_enter = json!({"label": "a", "style": "accent", "action": {"type": "enter"}});
        assert_eq!(fill(&mobile, accent_enter, false, false), pinned);
        assert_eq!(fill(&mobile, letter, false, false), None);
        assert_eq!(fill(&mobile, shift.clone(), false, true), pinned);

        // An authored shiftOn background also beats an accent gradient.
        let mobile = resolve(json!({
            "keyClasses": {"accent": {"backgroundGradient": function_stops}},
            "keyStates": {"shiftOn": {"background": "#123456"}}
        }));
        assert_eq!(fill(&mobile, shift, false, true), pinned);

        for keyboard in [
            json!({}),
            json!({"backgroundGradient": ["#000", "#FFF"], "key": {"background": "#123"}}),
            json!({"key": {"backgroundGradient": []}}),
        ] {
            for scheme in [EffectiveColorScheme::Light, EffectiveColorScheme::Dark] {
                let source =
                    parse_theme_source_json(&press_fx_source(keyboard.clone()).to_string())
                        .unwrap();
                let mobile = resolve_theme_source(&source, scheme).mobile;
                for group in ["keyTypes", "keyClasses", "keyStates"] {
                    for (name, layer) in mobile["keyboard"][group].as_object().unwrap() {
                        assert!(
                            layer.get("backgroundGradient").is_none(),
                            "{keyboard} {group}.{name}"
                        );
                    }
                }
            }
        }
    }

    #[test]
    fn background_opacity_scales_key_and_keyboard_stops_once() {
        let source = parse_theme_source_json(
            &gradient_source(json!({
                "backgroundOpacity": 0.5,
                "backgroundGradient": ["#10203080", "#405060FF"],
                "key": {"backgroundGradient": ["#FFFFFFFF", "#00000080"]}
            }))
            .to_string(),
        )
        .unwrap();
        let theme = resolve_theme_source(&source, EffectiveColorScheme::Light);
        let resolved: Value =
            serde_json::from_str(&crate::resolved_theme_json(&theme).unwrap()).unwrap();
        let keyboard = &resolved["mobile"]["keyboard"];
        let alphas = |stops: &Value| {
            stops.as_array().map(|stops| {
                stops
                    .iter()
                    .map(|stop| stop["alpha"].as_u64().unwrap())
                    .collect::<Vec<_>>()
            })
        };
        assert_eq!(alphas(&keyboard["backgroundGradient"]), Some(vec![64, 128]));
        assert_eq!(
            alphas(&keyboard["key"]["backgroundGradient"]),
            Some(vec![128, 64])
        );
        assert_eq!(
            alphas(&keyboard["keyStates"]["shiftOn"]["backgroundGradient"]),
            Some(vec![128, 64])
        );
    }

    #[test]
    fn key_gradients_survive_compilation_unchanged() {
        let mut source = press_fx_source(json!({
            "backgroundOpacity": 0.5,
            "key": {"backgroundGradient": ["#FFFFFF", "#D0D8E8"]},
            "keyTypes": {
                "function": {"backgroundGradient": ["#7D96C8", "#4B6088", "#26324D"]},
                "space": {"backgroundGradient": ["#FFC98F", "#8FC3FF"], "backgroundGradientAngle": 45}
            },
            "keyStates": {"shiftOn": {"background": "#123456"}}
        }));
        source["dark"]["mobile"]["keyboard"]["key"]["backgroundGradient"] = json!([]);
        let source = parse_theme_source_json(&source.to_string()).unwrap();
        let compiled = crate::source::compile_theme(&source, "").unwrap();
        let mobile = |theme: &crate::ResolvedImeTheme| {
            serde_json::from_str::<Value>(&crate::resolved_theme_json(theme).unwrap()).unwrap()
                ["mobile"]
                .clone()
        };
        for scheme in [EffectiveColorScheme::Light, EffectiveColorScheme::Dark] {
            assert_eq!(
                mobile(&crate::resolve_compiled_theme_yaml(&compiled, scheme)),
                mobile(&resolve_theme_source(&source, scheme)),
                "{scheme:?}"
            );
        }
    }

    #[test]
    fn dark_function_gradient_keeps_light_theme_labels_readable() {
        let mut source = gradient_source(json!({
            "keyTypes": {"function": {"backgroundGradient": ["#2A3442", "#10151C"]}}
        }));
        source["meta"]["appearance"] = json!("light");
        let source = parse_theme_source_json(&source.to_string()).unwrap();
        let theme = resolve_theme_source(&source, EffectiveColorScheme::Light);
        let keyboard = &theme.mobile["keyboard"];
        assert_eq!(
            keyboard["keyTypes"]["function"]["backgroundGradient"]
                .as_array()
                .map(Vec::len),
            Some(2)
        );
        let keyboard_bg = composite_over(
            rgba_value(&keyboard["background"]).unwrap(),
            parse_color("#FFFFFF").unwrap(),
        );
        for (group, name) in [("keyTypes", "function")] {
            let layer = &keyboard[group][name];
            let bg = composite_over(rgba_value(&layer["background"]).unwrap(), keyboard_bg);
            let fg = layer
                .get("foreground")
                .unwrap_or(&keyboard["key"]["foreground"]);
            let ratio = contrast_ratio(composite_over(rgba_value(fg).unwrap(), bg), bg);
            assert!(ratio >= 4.5, "{name} contrast {ratio:.2} < 4.5");
        }
    }

    fn texture_source(keyboard: Value) -> crate::source::ThemeSource {
        parse_theme_source_json(
            &json!({
                "version": 3,
                "meta": {"id": "test.texture", "name": "Texture", "appearance": "both"},
                "mobile": {"keyboard": keyboard}
            })
            .to_string(),
        )
        .unwrap()
    }

    #[test]
    fn texture_fields_validate_and_clamp() {
        for pattern in ["none", "grain", "dots", "grid", "scanlines"] {
            let source = texture_source(json!({"backgroundTexture": pattern}));
            assert!(source.report.unknown.is_empty(), "{pattern}");
            assert!(source.report.dropped.is_empty(), "{pattern}");
            assert_eq!(
                source.value()["mobile"]["keyboard"]["backgroundTexture"],
                pattern
            );
            let theme = resolve_theme_source(&source, EffectiveColorScheme::Light);
            let resolved = theme.mobile["keyboard"].get("backgroundTexture");
            if pattern == "none" {
                assert!(resolved.is_none());
            } else {
                assert_eq!(resolved, Some(&json!(pattern)));
            }
        }
        for value in [json!("fibre"), json!("hatch"), json!("Grain"), json!(3)] {
            let source = texture_source(json!({"backgroundTexture": value}));
            assert_eq!(
                source.report.dropped,
                ["mobile.keyboard.backgroundTexture"],
                "{value}"
            );
            assert!(source.value()["mobile"]["keyboard"]
                .get("backgroundTexture")
                .is_none());
        }
        for (scale, expected, clamped) in [(0.1, 0.5, true), (9.0, 2.0, true), (1.5, 1.5, false)] {
            let source = texture_source(json!({
                "backgroundTexture": "dots",
                "backgroundTextureScale": scale,
                "backgroundTextureColor": "#11223344"
            }));
            assert!(source.report.dropped.is_empty());
            assert!(source.report.unknown.is_empty());
            assert_eq!(
                source.report.clamped,
                if clamped {
                    vec!["mobile.keyboard.backgroundTextureScale".to_string()]
                } else {
                    vec![]
                }
            );
            let theme = resolve_theme_source(&source, EffectiveColorScheme::Light);
            let keyboard = &theme.mobile["keyboard"];
            assert_eq!(keyboard["backgroundTextureScale"], expected);
            assert_eq!(
                keyboard["backgroundTextureColor"],
                json!({"red": 17, "green": 34, "blue": 51, "alpha": 68})
            );
        }
    }

    #[test]
    fn texture_resolution_defaults_variants_and_alpha_cap() {
        const FIELDS: [&str; 3] = [
            "backgroundTexture",
            "backgroundTextureColor",
            "backgroundTextureScale",
        ];
        fn renderer_keyboard(theme: &crate::ResolvedImeTheme) -> Value {
            let resolved: Value =
                serde_json::from_str(&crate::resolved_theme_json(theme).unwrap()).unwrap();
            resolved["mobile"]["keyboard"].clone()
        }
        let rgba = |hex: &str| color(parse_color(hex).unwrap());

        // Absent texture emits nothing, even when the other two fields are set.
        for keyboard in [
            json!({}),
            json!({"backgroundTextureColor": "#FF0000", "backgroundTextureScale": 2}),
            json!({"backgroundTexture": "none", "backgroundTextureColor": "#FF0000"}),
        ] {
            let source = texture_source(keyboard.clone());
            for scheme in [EffectiveColorScheme::Light, EffectiveColorScheme::Dark] {
                let theme = resolve_theme_source(&source, scheme);
                for field in FIELDS {
                    assert!(
                        theme.mobile["keyboard"].get(field).is_none(),
                        "{keyboard} {field}"
                    );
                }
            }
        }

        // A dark-only `none` removes the texture in dark only, also after compilation.
        let source = json!({
            "version": 3,
            "meta": {"id": "test.texture", "name": "Texture", "appearance": "both"},
            "mobile": {"keyboard": {"backgroundTexture": "grain"}},
            "dark": {"mobile": {"keyboard": {"backgroundTexture": "none"}}}
        });
        let parsed = parse_theme_source_json(&source.to_string()).unwrap();
        let compiled = crate::source::compile_theme(&parsed, "").unwrap();
        for (scheme, present) in [
            (EffectiveColorScheme::Light, true),
            (EffectiveColorScheme::Dark, false),
        ] {
            for theme in [
                resolve_theme_source(&parsed, scheme),
                crate::resolve_compiled_theme_yaml(&compiled, scheme),
            ] {
                let keyboard = renderer_keyboard(&theme);
                for field in FIELDS {
                    assert_eq!(keyboard.get(field).is_some(), present, "{scheme:?} {field}");
                }
                if present {
                    assert_eq!(keyboard["backgroundTexture"], "grain");
                    // Default scale is 1 and the default colour is black on a light keyboard.
                    assert_eq!(keyboard["backgroundTextureScale"], 1.0);
                    assert_eq!(keyboard["backgroundTextureColor"], rgba("#0000001F"));
                }
            }
        }

        // The default colour follows the keyboard background, including a gradient average.
        let light_dark_gradient = texture_source(json!({
            "backgroundTexture": "grid",
            "backgroundGradient": ["#181818", "#282828"]
        }));
        let light_pale = texture_source(json!({
            "backgroundTexture": "grid",
            "background": "#F0F0F0"
        }));
        let plain = texture_source(json!({"backgroundTexture": "scanlines"}));
        for (source, scheme, expected) in [
            (&plain, EffectiveColorScheme::Light, "#0000001F"),
            (&plain, EffectiveColorScheme::Dark, "#FFFFFF1F"),
            (
                &light_dark_gradient,
                EffectiveColorScheme::Light,
                "#FFFFFF1F",
            ),
            (&light_pale, EffectiveColorScheme::Light, "#0000001F"),
            (&light_pale, EffectiveColorScheme::Dark, "#0000001F"),
        ] {
            let theme = resolve_theme_source(source, scheme);
            assert_eq!(theme.mobile["isDark"], scheme == EffectiveColorScheme::Dark);
            let keyboard = renderer_keyboard(&theme);
            assert_eq!(
                keyboard["backgroundTextureColor"],
                rgba(expected),
                "{scheme:?}"
            );
            assert_eq!(keyboard["backgroundTextureScale"], 1.0);
        }

        // Alpha caps at 0x80 for explicit colours, then `backgroundOpacity` halves it.
        for (hex, opacity, resolved, rendered) in [
            ("#102030CC", 1.0, 0x80, 0x80),
            ("#102030CC", 0.5, 0x80, 0x40),
            ("#10203060", 0.5, 0x60, 0x30),
            ("#102030", 1.0, 0x80, 0x80),
        ] {
            let source = texture_source(json!({
                "backgroundTexture": "dots",
                "backgroundTextureColor": hex,
                "backgroundOpacity": opacity
            }));
            let theme = resolve_theme_source(&source, EffectiveColorScheme::Light);
            assert_eq!(
                theme.mobile["keyboard"]["backgroundTextureColor"],
                json!({"red": 16, "green": 32, "blue": 48, "alpha": resolved}),
                "{hex}"
            );
            assert_eq!(
                renderer_keyboard(&theme)["backgroundTextureColor"]["alpha"],
                rendered,
                "{hex} {opacity}"
            );
        }
    }

    fn theme(dark: bool, overrides: Value) -> Value {
        let scheme = if dark {
            EffectiveColorScheme::Dark
        } else {
            EffectiveColorScheme::Light
        };
        let pc = resolve_compiled_theme_yaml("", scheme);
        resolve_mobile_theme(&pc, &overrides, dark)
    }

    fn key(value: Value) -> crate::mobile_layout::MobileKey {
        serde_json::from_value(value).unwrap()
    }

    fn style(mobile: &Value, command: &str) -> Value {
        resolve_mobile_key_style(
            mobile,
            &key(json!({"label":"a", "action":{"type":command}})),
            false,
            false,
            false,
        )
    }

    #[test]
    fn alpha1_mobile_surfaces_follow_accent_and_preserve_explicit_overrides() {
        for dark in [false, true] {
            let scheme = if dark {
                EffectiveColorScheme::Dark
            } else {
                EffectiveColorScheme::Light
            };
            let mut pc = resolve_compiled_theme_yaml("", scheme);
            pc.ui.accent_color = parse_color("#8060C080");
            for ios in [false, true] {
                let mobile = resolve_mobile_theme_for_platform(&pc, &json!({}), dark, ios);
                let candidate = &mobile["candidateBar"];
                let toolbar = &mobile["keyboard"]["toolbar"];
                assert_eq!(
                    candidate["borderColor"],
                    color(parse_color(if dark { "#8060C03E" } else { "#8060C059" }).unwrap())
                );
                assert_eq!(
                    toolbar["activeBorderColor"],
                    color(parse_color(if dark { "#8060C06B" } else { "#8060C099" }).unwrap())
                );
                assert_eq!(candidate["cornerRadius"], 8.0);
                assert_eq!(candidate["paddingX"], 8.0);
                assert_eq!(candidate["inlineGap"], 3.0);
                assert_eq!(
                    candidate["selectedBorderColor"],
                    color(pc.candidate.selected_border_color)
                );
                assert_eq!(
                    candidate["itemBackground"],
                    if ios {
                        mobile["keyboard"]["key"]["background"].clone()
                    } else {
                        color(pc.candidate.background)
                    }
                );
                assert_eq!(
                    toolbar["buttonBackground"],
                    mobile["keyboard"]["key"]["background"]
                );
                assert_eq!(toolbar["buttonCornerRadius"], 10.0);
                let explicit = json!({"candidateBar":{"itemBackground":"#11223304","borderColor":"#22334405","selectedBorderColor":"#33445506","labelColor":"#44556607","selectedLabelColor":"#55667708","selectedCommentColor":"#66778809","paddingX":100,"inlineGap":-1},"keyboard":{"toolbar":{"buttonBackground":"#7788990A","activeBackground":"#8899AA0B","selectedBackground":"#99AABB0C","pressedBackground":"#AABBCC0D","buttonBorderColor":"#BBCCDD0E","activeBorderColor":"#CCDDEE0F"}}});
                let resolved = resolve_mobile_theme_for_platform(&pc, &explicit, dark, ios);
                for (section, fields) in [
                    (&resolved["candidateBar"], &explicit["candidateBar"]),
                    (
                        &resolved["keyboard"]["toolbar"],
                        &explicit["keyboard"]["toolbar"],
                    ),
                ] {
                    for (field, value) in fields.as_object().unwrap() {
                        if let Some(value) = value.as_str() {
                            assert_eq!(
                                section[field],
                                color(parse_color(value).unwrap()),
                                "{field}"
                            );
                        }
                    }
                }
                assert_eq!(resolved["candidateBar"]["paddingX"], 28.0);
                assert_eq!(resolved["candidateBar"]["inlineGap"], 0.0);
            }
        }
    }

    #[test]
    fn old_compiled_mobile_keeps_custom_colors_and_receives_new_surfaces() {
        for (scheme, variant) in [
            (EffectiveColorScheme::Light, "mobile"),
            (EffectiveColorScheme::Dark, "dark"),
        ] {
            let mut theme = resolve_compiled_theme_yaml("", scheme);
            let custom = color(parse_color("#11223344").unwrap());
            let selected = color(parse_color("#55667788").unwrap());
            let soft = color(parse_color("#99AABBCC").unwrap());
            let mut compiled = json!({"mobile":{"keyboard":{"key":{"background":custom},"keyStates":{"selected":{"background":selected,"softBackground":soft}}}}});
            if variant == "dark" {
                compiled = json!({"dark":compiled});
            }
            crate::restore_compiled_theme(&mut theme, &compiled);
            assert_eq!(theme.mobile["keyboard"]["key"]["background"], custom);
            assert_eq!(theme.mobile["keyboard"]["keyStates"]["selected"]["background"], selected);
            assert_eq!(theme.mobile["keyboard"]["keyStates"]["selected"]["softBackground"], soft);
            assert_eq!(
                theme.mobile["keyboard"]["toolbar"]["buttonBackground"],
                custom
            );
            assert!(theme.mobile["candidateBar"]["borderWidth"].is_number());
            assert!(theme.mobile["candidateBar"]["selectedBorderColor"].is_object());
        }
    }

    #[test]
    fn defaults_and_derivations_follow_pc_and_yaml() {
        for dark in [false, true] {
            let scheme = if dark {
                EffectiveColorScheme::Dark
            } else {
                EffectiveColorScheme::Light
            };
            let mut pc = resolve_compiled_theme_yaml("", scheme);
            pc.panel.background = parse_color("#10203040").unwrap();
            pc.ui.accent_color = parse_color("#A0B0C080");
            let mobile = resolve_mobile_theme_for_platform(&pc, &json!({}), dark, false);
            assert_eq!(mobile["isDark"], dark);
            assert_eq!(
                mobile["keyboard"]["background"],
                color(parse_color("#1A2A3A40").unwrap())
            );
            assert_eq!(
                mobile["keyboard"]["keyTypes"]["function"]["background"],
                color(parse_color("#37475740").unwrap())
            );
            assert_eq!(
                mobile["keyboard"]["keyStates"]["selected"]["softBackground"],
                color(pc.candidate.selected_background)
            );
            assert_eq!(mobile["keyboard"]["key"]["cornerRadius"], 10.0);
            assert_eq!(
                mobile["keyboard"]["key"]["hintForeground"],
                color(pc.candidate.comment_color)
            );
            assert_eq!(
                mobile["candidateBar"]["foreground"],
                color(pc.candidate.foreground)
            );
            assert_eq!(
                mobile["keyboard"]["key"]["background"]["alpha"],
                if dark { 170 } else { 210 }
            );
            pc.candidate.background = parse_color("#12345601").unwrap();
            assert_eq!(
                resolve_mobile_theme_for_platform(&pc, &json!({}), dark, false)["keyboard"]["key"]
                    ["background"],
                color(pc.candidate.background)
            );
            pc.candidate.selected_background.alpha = 128;
            assert_eq!(
                resolve_mobile_theme_for_platform(&pc, &json!({}), dark, false)["keyboard"]
                    ["keyStates"]["selected"]["background"]["alpha"],
                128
            );
            assert_eq!(
                resolve_mobile_theme_for_platform(&pc, &json!({}), dark, false)["keyboard"]
                    ["keyStates"]["selected"]["pressedBackground"],
                color(with_alpha(
                    mix_color(
                        pc.candidate.selected_background,
                        pc.candidate.pressed_background,
                        0.52
                    ),
                    128,
                ))
            );

            let ios = resolve_mobile_theme_for_platform(&pc, &json!({}), dark, true);
            assert_eq!(
                ios["keyboard"]["keyTypes"]["function"]["background"],
                color(parse_color(if dark { "#384858BC" } else { "#38485899" }).unwrap())
            );
            assert_eq!(
                ios["keyboard"]["key"]["background"],
                color(with_alpha(
                    pc.candidate.background,
                    if dark { 87 } else { 133 }
                ))
            );
        }
    }

    #[test]
    fn shift_on_uses_key_background_and_selected_border_unless_overridden() {
        for (scheme, dark) in [
            (EffectiveColorScheme::Light, false),
            (EffectiveColorScheme::Dark, true),
        ] {
            let pc = resolve_compiled_theme_yaml("", scheme);
            for ios in [false, true] {
                for overrides in [
                    json!({}),
                    json!({"keyboard":{"key":{"background":"#10203040"},
                        "keyClasses":{"accent":{"background":"#50607080","borderColor":"#90A0B0C0"}}}}),
                    json!({"keyboard":{"keyStates":{"shiftOn":{
                        "background":"#11223344","borderColor":"#55667788"}}}}),
                ] {
                    let mobile = resolve_mobile_theme_for_platform(&pc, &overrides, dark, ios);
                    let shifted = resolve_mobile_key_style(
                        &mobile,
                        &key(json!({"label":"shift","action":{"type":"shift"}})),
                        false,
                        false,
                        true,
                    );
                    let explicit = &overrides["keyboard"]["keyStates"]["shiftOn"];
                    let background = explicit["background"]
                        .as_str()
                        .map(|value| color(parse_color(value).unwrap()))
                        .unwrap_or_else(|| mobile["keyboard"]["key"]["background"].clone());
                    let border = explicit["borderColor"]
                        .as_str()
                        .map(|value| color(parse_color(value).unwrap()))
                        .unwrap_or_else(|| color(pc.candidate.selected_border_color));
                    assert_eq!(shifted["background"], background, "{scheme:?}, ios={ios}");
                    assert_eq!(shifted["borderColor"], border, "{scheme:?}, ios={ios}");
                }
            }
        }
    }

    #[test]
    fn ios_defaults_match_resolved_theme_contract() {
        for (scheme, dark, fixture) in [
            (
                EffectiveColorScheme::Light,
                false,
                include_str!("../tests/fixtures/default-ios-light.json"),
            ),
            (
                EffectiveColorScheme::Dark,
                true,
                include_str!("../tests/fixtures/default-ios-dark.json"),
            ),
        ] {
            let pc = resolve_compiled_theme_yaml("", scheme);
            let expected: Value = serde_json::from_str(fixture).unwrap();
            assert_eq!(
                resolve_mobile_theme_for_platform(&pc, &json!({}), dark, true),
                expected["mobile"]
            );
        }
    }

    #[test]
    fn explicit_colors_keep_alpha_and_dependent_defaults() {
        let mobile = theme(
            false,
            json!({"keyboard": {
                "background":"#01020304", "key":{"background":"#10203000", "hintForeground":"#40506070", "borderColor":"#708090A0", "borderWidth":0.5, "pressedBackground":"#22334455", "foreground":"#66778899", "fontWeight":"black"},
                "keyStates":{"selected":{"background":"#AABBCC09"}},
                "keyClasses":{"accent":{"background":"#11223344", "cornerRadius":3}}
            }}),
        );
        assert_eq!(mobile["keyboard"]["key"]["fontWeight"], "black");
        for path in [
            "/keyboard/background",
            "/keyboard/pageBackground",
            "/candidateBar/expandedBackground",
        ] {
            assert_eq!(
                mobile.pointer(path).unwrap(),
                &color(parse_color("#01020304").unwrap())
            );
        }
        assert_eq!(mobile["keyboard"]["key"]["background"]["alpha"], 0);
        assert_eq!(
            mobile["keyboard"]["key"]["swipeHintForeground"]["alpha"],
            112
        );
        assert_eq!(mobile["keyboard"]["floating"]["borderColor"]["alpha"], 160);
        assert_eq!(
            mobile["keyboard"]["keyStates"]["shiftOn"]["background"]["alpha"],
            0
        );
        assert!(mobile["keyboard"]["keyStates"]["shiftOn"]
            .get("cornerRadius")
            .is_none());
        for spec in [
            json!({"label":"a"}),
            json!({"label":"a","style":"accent"}),
            json!({"label":"."}),
            json!({"label":"space","action":{"type":"space"}}),
        ] {
            let style = resolve_mobile_key_style(&mobile, &key(spec), false, false, false);
            for field in [
                "pressedBackground",
                "borderColor",
                "borderWidth",
                "foreground",
            ] {
                assert_eq!(style[field], mobile["keyboard"]["key"][field]);
            }
        }
        for command in ["input", "space"] {
            let selected = resolve_mobile_key_style(
                &mobile,
                &key(json!({"label":"a","action":{"type":command}})),
                false,
                true,
                false,
            );
            assert_eq!(selected["background"]["alpha"], 9);
            assert_eq!(
                selected["pressedBackground"],
                mobile["keyboard"]["key"]["pressedBackground"]
            );
        }
        let mobile = theme(
            false,
            json!({"keyboard": {
                "key":{"pressedBackground":"#112233", "borderColor":"#445566", "borderWidth":0.5, "foreground":"#778899"},
                "keyTypes":{"function":{"pressedBackground":"#223344", "borderColor":"#556677", "borderWidth":1.5, "foreground":"#8899AA"}},
                "keyClasses":{"accent":{"pressedBackground":"#334455", "borderColor":"#667788", "borderWidth":2, "foreground":"#99AABB"}},
                "keyStates":{"selected":{"pressedBackground":"#445566"}}
            }}),
        );
        for (spec, expected) in [
            (
                json!({"label":"space","action":{"type":"space"}}),
                &mobile["keyboard"]["keyTypes"]["function"],
            ),
            (
                json!({"label":"space","action":{"type":"space"},"style":"accent"}),
                &mobile["keyboard"]["keyClasses"]["accent"],
            ),
        ] {
            let style = resolve_mobile_key_style(&mobile, &key(spec), false, false, false);
            for field in [
                "pressedBackground",
                "borderColor",
                "borderWidth",
                "foreground",
            ] {
                assert_eq!(style[field], expected[field]);
            }
        }
        let selected =
            resolve_mobile_key_style(&mobile, &key(json!({"label":"a"})), false, true, false);
        assert_eq!(
            selected["pressedBackground"],
            color(parse_color("#445566").unwrap())
        );
    }

    #[test]
    fn effective_action_sets_function_and_character_types() {
        let mobile = theme(
            false,
            json!({"keyboard":{"keyTypes":{
                "character":{"foreground":"#111111"}, "function":{"foreground":"#222222"},
                "space":{"hintForeground":"#333333"}, "shift":{"borderColor":"#444444"}
            }}}),
        );
        assert_eq!(
            mobile["keyboard"]["functionCommands"],
            json!(FUNCTION_KEY_COMMANDS)
        );
        for command in FUNCTION_KEY_COMMANDS {
            assert_eq!(
                style(&mobile, command)["foreground"],
                color(parse_color("#222222").unwrap()),
                "expected function style for {command}"
            );
        }
        for command in [
            "input",
            "directInput",
            "rimeInput",
            "openPage",
            "floating",
            "unknown",
            "shift",
        ] {
            assert_eq!(
                style(&mobile, command)["foreground"],
                color(parse_color("#111111").unwrap()),
                "expected character style for {command}"
            );
        }
        assert_eq!(
            style(&mobile, "space")["hintForeground"],
            color(parse_color("#333333").unwrap())
        );
        assert_eq!(
            style(&mobile, "shift")["borderColor"],
            color(parse_color("#444444").unwrap())
        );
        let key =
            key(json!({"label":"a","action":{"type":"space"},"asciiAction":{"type":"unknown"}}));
        assert_eq!(
            resolve_mobile_key_style(&mobile, &key, false, false, false)["foreground"],
            color(parse_color("#222222").unwrap())
        );
        assert_eq!(
            resolve_mobile_key_style(&mobile, &key, true, false, false)["foreground"],
            color(parse_color("#111111").unwrap())
        );
        let plain = self::key(json!({"label":"a"}));
        for ascii_mode in [false, true] {
            assert_eq!(
                resolve_mobile_key_style(&mobile, &plain, ascii_mode, false, false)["foreground"],
                color(parse_color("#111111").unwrap())
            );
        }
        // R1: in Chinese mode an explicit non-text action wins over rimeValue and asciiValue;
        // in English mode asciiValue still wins over action.
        let space_with_ascii =
            self::key(json!({"label":"a", "action":{"type":"space"}, "asciiValue":"b"}));
        assert_eq!(
            resolve_mobile_key_style(&mobile, &space_with_ascii, false, false, false)["foreground"],
            color(parse_color("#222222").unwrap())
        );
        assert_eq!(
            resolve_mobile_key_style(&mobile, &space_with_ascii, true, false, false)["foreground"],
            color(parse_color("#111111").unwrap())
        );
        let space_with_rime =
            self::key(json!({"label":"a", "action":{"type":"space"}, "rimeValue":"b"}));
        assert_eq!(
            resolve_mobile_key_style(&mobile, &space_with_rime, false, false, false)["foreground"],
            color(parse_color("#222222").unwrap())
        );
        assert_eq!(
            resolve_mobile_key_style(&mobile, &space_with_rime, true, false, false)["foreground"],
            color(parse_color("#222222").unwrap())
        );
    }

    #[test]
    fn selectors_layer_and_punctuation_follows_key_style() {
        let mobile = theme(
            false,
            json!({"keyboard":{
                "key":{"background":"#111111", "cornerRadius":5},
                "keyTypes":{"character":{"background":"#222222"}},
                "keyClasses":{"accent":{"background":"#333333"}},
                "keyStates":{"selected":{"background":"#555555","cornerRadius":20},"shiftOn":{"background":"#666666","cornerRadius":21}}
            }}),
        );
        let key_spec =
            key(json!({"label":"，", "asciiLabel":"a", "asciiValue":"a", "style":"accent"}));
        assert_eq!(
            resolve_mobile_key_style(&mobile, &key_spec, false, false, false)["background"],
            color(parse_color("#333333").unwrap())
        );
        assert_eq!(
            resolve_mobile_key_style(&mobile, &key_spec, true, false, false)["background"],
            color(parse_color("#333333").unwrap())
        );
        let selected = resolve_mobile_key_style(&mobile, &key_spec, true, true, true);
        assert_eq!(
            selected["background"],
            color(parse_color("#555555").unwrap())
        );
        assert_eq!(selected["cornerRadius"], 5.0);
        let shift = key(json!({"label":"shift", "action":{"type":"shift"}}));
        let shifted = resolve_mobile_key_style(&mobile, &shift, false, true, true);
        assert_eq!(
            shifted["background"],
            color(parse_color("#666666").unwrap())
        );
        assert_eq!(shifted["cornerRadius"], 5.0);
        for field in ["label", "value"] {
            for punctuation in ["，", "。", ",", "."] {
                let mut key = json!({"label":"a"});
                key[field] = json!(punctuation);
                assert_eq!(
                    resolve_mobile_key_style(&mobile, &super::tests::key(key), false, false, false)
                        ["background"],
                    color(parse_color("#222222").unwrap())
                );
            }
        }
    }

    #[test]
    fn selected_defaults_are_resolved_for_each_key_class_and_appearance() {
        for dark in [false, true] {
            let mobile = theme(dark, json!({}));
            for (key, soft) in [
                (json!({"label":"a"}), false),
                (json!({"label":"a","style":"accent"}), true),
                (json!({"label":"."}), false),
                (json!({"label":"space","action":{"type":"space"}}), true),
            ] {
                let selected =
                    resolve_mobile_key_style(&mobile, &self::key(key), false, true, false);
                assert_eq!(
                    selected["background"],
                    mobile["keyboard"]["keyStates"]["selected"]
                        [if soft { "softBackground" } else { "background" }]
                );
                if !soft {
                    assert_eq!(selected["background"]["alpha"], 255);
                }
            }
        }
    }

    #[test]
    fn numeric_limits_share_the_validation_ranges() {
        for (field, low, high) in [
            ("backgroundGradientAngle", 0.0, 360.0),
            ("borderWidth", 0.0, 2.0),
            ("cornerRadius", 0.0, 24.0),
            ("shadowOffsetY", 0.0, 4.0),
            ("fontScale", 0.8, 1.3),
            ("hintFontScale", 0.8, 1.3),
            ("pressDuration", 0.0, 200.0),
            ("keyPressDuration", 0.0, 250.0),
            ("panelTransitionDuration", 0.0, 500.0),
            ("tabSwitchDuration", 0.0, 400.0),
            ("popupEnterDuration", 0.0, 350.0),
            ("highlightBlur", 0.0, 8.0),
        ] {
            assert_eq!(sanitize_mobile_number(field, -1.0), Some(low));
            assert_eq!(sanitize_mobile_number(field, high + 1.0), Some(high));
            assert_eq!(sanitize_mobile_number(field, f64::NAN), None);
        }
        for field in ["shadowOffsetX", "highlightOffsetX", "highlightOffsetY"] {
            assert_eq!(sanitize_mobile_number(field, -5.0), Some(-4.0));
            assert_eq!(sanitize_mobile_number(field, -3.0), Some(-3.0));
            assert_eq!(sanitize_mobile_number(field, 5.0), Some(4.0));
            assert_eq!(sanitize_mobile_number(field, f64::NAN), None);
        }
        let mobile = theme(
            false,
            json!({"keyboard":{"key":{"cornerRadius":100,"fontScale":0,"pressDuration":999}}}),
        );
        assert_eq!(mobile["keyboard"]["key"]["cornerRadius"], 24.0);
        assert_eq!(mobile["keyboard"]["key"]["fontScale"], 0.8);
        assert_eq!(mobile["keyboard"]["key"]["pressDuration"], 200.0);
    }

    #[test]
    fn key_rows_and_ids_resolve_to_rgba_in_both_appearances() {
        let source = press_fx_source(json!({
            "backgroundOpacity": 0.5,
            "keyRows": {"1": {"background": "#FF000080"}},
            "keyIds": {"w": {"foreground": "#00FF00"}}
        }));
        let source = parse_theme_source_json(&source.to_string()).unwrap();
        assert!(source.report.unknown.is_empty(), "{:?}", source.report);
        for scheme in [EffectiveColorScheme::Light, EffectiveColorScheme::Dark] {
            let theme = resolve_theme_source(&source, scheme);
            let keyboard = &theme.mobile["keyboard"];
            assert_eq!(
                keyboard["keyRows"]["1"]["background"],
                json!({"red": 255, "green": 0, "blue": 0, "alpha": 0x80})
            );
            assert_eq!(
                keyboard["keyIds"]["w"]["foreground"],
                json!({"red": 0, "green": 255, "blue": 0, "alpha": 255})
            );
            let resolved: Value =
                serde_json::from_str(&crate::resolved_theme_json(&theme).unwrap()).unwrap();
            let keyboard = &resolved["mobile"]["keyboard"];
            assert_eq!(keyboard["keyRows"]["1"]["background"]["alpha"], 0x40);
            assert_eq!(keyboard["keyIds"]["w"]["foreground"]["alpha"], 255);
        }
    }

    #[test]
    fn key_rows_and_ids_reject_unknown_selectors_and_fields() {
        let source = press_fx_source(json!({
            "keyRows": {
                "8": {"background": "#111111"},
                "-1": {"background": "#111111"},
                "last": {"background": "#111111"},
                "0": {"cornerRadius": 4},
                "1": {"background": "#GGGGGG", "foreground": "#222222"}
            },
            "keyIds": {
                "W": {"background": "#111111"},
                "wa": {"background": "#111111"},
                "，": {"background": "#111111"}
            }
        }));
        let source = parse_theme_source_json(&source.to_string()).unwrap();
        let mut unknown = source.report.unknown.clone();
        unknown.sort();
        let mut expected: Vec<String> = [
            "keyRows.8",
            "keyRows.-1",
            "keyRows.last",
            "keyRows.0.cornerRadius",
            "keyIds.W",
            "keyIds.wa",
            "keyIds.，",
        ]
        .iter()
        .map(|path| format!("mobile.keyboard.{path}"))
        .collect();
        expected.sort();
        assert_eq!(unknown, expected);
        assert_eq!(
            source.report.dropped,
            ["mobile.keyboard.keyRows.1.background"]
        );
        for scheme in [EffectiveColorScheme::Light, EffectiveColorScheme::Dark] {
            let theme = resolve_theme_source(&source, scheme);
            let keyboard = &theme.mobile["keyboard"];
            let rows = keyboard["keyRows"].as_object().unwrap();
            assert_eq!(rows.keys().collect::<Vec<_>>(), ["0", "1"]);
            assert!(rows["0"].as_object().unwrap().is_empty());
            assert!(rows["1"].get("background").is_none());
            assert_eq!(
                rows["1"]["foreground"],
                color(parse_color("#222222").unwrap())
            );
            assert!(keyboard["keyIds"].as_object().unwrap().is_empty());
        }
    }

    #[test]
    fn key_rows_and_ids_follow_the_selector_order() {
        let highlight = |style: Value| style.get("highlightColor").cloned();
        let rgba = |hex: &str| Some(color(parse_color(hex).unwrap()));
        let layers = [
            ("keyTypes", "character"),
            ("keyRows", "1"),
            ("keyClasses", "accent"),
            ("keyIds", "w"),
            ("keyStates", "selected"),
        ];
        let w = key(json!({"label": "w", "style": "accent"}));
        for top in 0..layers.len() {
            let mut keyboard = json!({});
            for (index, (group, name)) in layers[..=top].iter().enumerate() {
                keyboard[group][name] = json!({"highlightColor": format!("#0000{index:02X}")});
            }
            let mobile = theme(false, json!({"keyboard": keyboard}));
            assert_eq!(
                highlight(resolve_mobile_key_style_at(
                    &mobile,
                    &w,
                    Some(1),
                    false,
                    true,
                    false
                )),
                rgba(&format!("#0000{top:02X}")),
                "{:?} must win",
                layers[top]
            );
        }

        // Rows tint plain characters only; `row=None` ignores them.
        let mobile = theme(
            false,
            json!({"keyboard": {"keyRows": {"1": {"highlightColor": "#010203"}}}}),
        );
        let plain = key(json!({"label": "w"}));
        assert_eq!(
            highlight(resolve_mobile_key_style_at(
                &mobile,
                &plain,
                Some(1),
                false,
                false,
                false
            )),
            rgba("#010203")
        );
        assert_eq!(
            highlight(resolve_mobile_key_style_at(
                &mobile, &plain, None, false, false, false
            )),
            None
        );
        assert_eq!(
            highlight(resolve_mobile_key_style(
                &mobile, &plain, false, false, false
            )),
            None
        );
        for command in [
            "space",
            "enter",
            "backspace",
            "mode",
            "keyboardMode",
            "shift",
        ] {
            let spec = key(json!({"label": "w", "action": {"type": command}}));
            assert_eq!(
                highlight(resolve_mobile_key_style_at(
                    &mobile,
                    &spec,
                    Some(1),
                    false,
                    false,
                    false
                )),
                None,
                "{command}"
            );
        }

        // An id reaches a shift key, but `shiftOn` still wins.
        let mobile = theme(
            false,
            json!({"keyboard": {
                "keyIds": {"z": {"highlightColor": "#0A0A0A"}},
                "keyStates": {"shiftOn": {"highlightColor": "#0B0B0B"}}
            }}),
        );
        let shift = key(json!({"label": "z", "action": {"type": "shift"}}));
        let shift_style = |shift_on| {
            highlight(resolve_mobile_key_style_at(
                &mobile, &shift, None, false, false, shift_on,
            ))
        };
        assert_eq!(shift_style(false), rgba("#0A0A0A"));
        assert_eq!(shift_style(true), rgba("#0B0B0B"));

        // The id is the mode-aware value.
        let mobile = theme(
            false,
            json!({"keyboard": {"keyIds": {
                "b": {"highlightColor": "#0000B0"},
                "q": {"highlightColor": "#0000C0"},
                "x": {"highlightColor": "#0000D0"}
            }}}),
        );
        let spec = key(json!({"label": "b", "value": "q", "asciiValue": "x"}));
        for (ascii, expected) in [(false, "#0000C0"), (true, "#0000D0")] {
            assert_eq!(
                highlight(resolve_mobile_key_style_at(
                    &mobile, &spec, None, ascii, false, false
                )),
                rgba(expected)
            );
        }
    }

    #[test]
    fn dark_only_key_row_keeps_root_rows() {
        let mut source = press_fx_source(json!({"keyRows": {"0": {"background": "#112233"}}}));
        source["dark"] =
            json!({"mobile": {"keyboard": {"keyRows": {"2": {"background": "#445566"}}}}});
        let source = parse_theme_source_json(&source.to_string()).unwrap();
        let row = |scheme, index: &str| {
            resolve_theme_source(&source, scheme).mobile["keyboard"]["keyRows"][index].clone()
        };
        let root = color(parse_color("#112233").unwrap());
        assert_eq!(row(EffectiveColorScheme::Dark, "0")["background"], root);
        assert_eq!(
            row(EffectiveColorScheme::Dark, "2")["background"],
            color(parse_color("#445566").unwrap())
        );
        assert_eq!(row(EffectiveColorScheme::Light, "0")["background"], root);
        assert!(row(EffectiveColorScheme::Light, "2").is_null());
    }

    #[test]
    fn key_gradient_yields_to_row_and_id_backgrounds() {
        let selectors = json!({
            "keyRows": {"1": {"background": "#FFD6D6"}, "2": {"foreground": "#B0201A"}},
            "keyIds": {"w": {"background": "#2F5BFF"}}
        });
        let fill = |mobile: &Value, label: &str, row: usize| {
            resolve_mobile_key_style_at(
                mobile,
                &key(json!({"label": label})),
                Some(row),
                false,
                false,
                false,
            )
            .get("backgroundGradient")
            .cloned()
        };
        let mut keyboard = selectors.clone();
        keyboard["key"] = json!({"backgroundGradient": ["#FFFFFF", "#7F98C8"]});
        let source = parse_theme_source_json(&press_fx_source(keyboard).to_string()).unwrap();
        for scheme in [EffectiveColorScheme::Light, EffectiveColorScheme::Dark] {
            let mobile = resolve_theme_source(&source, scheme).mobile;
            let keyboard = &mobile["keyboard"];
            let key_fill = keyboard["key"].get("backgroundGradient").cloned();
            assert!(key_fill.is_some(), "{scheme:?}");
            assert_eq!(keyboard["keyRows"]["1"]["backgroundGradient"], json!([]));
            assert_eq!(keyboard["keyIds"]["w"]["backgroundGradient"], json!([]));
            assert!(keyboard["keyRows"]["2"].get("backgroundGradient").is_none());
            assert_eq!(fill(&mobile, "a", 1), Some(json!([])), "{scheme:?}");
            assert_eq!(fill(&mobile, "w", 2), Some(json!([])), "{scheme:?}");
            assert_eq!(fill(&mobile, "a", 2), key_fill, "{scheme:?}");
        }

        // Without key stops nothing is pinned.
        let source = parse_theme_source_json(&press_fx_source(selectors).to_string()).unwrap();
        for scheme in [EffectiveColorScheme::Light, EffectiveColorScheme::Dark] {
            let keyboard = &resolve_theme_source(&source, scheme).mobile["keyboard"];
            for group in ["keyRows", "keyIds"] {
                for (name, layer) in keyboard[group].as_object().unwrap() {
                    assert!(
                        layer.get("backgroundGradient").is_none(),
                        "{scheme:?} {group}.{name}"
                    );
                }
            }
        }
    }

    #[test]
    fn background_opacity_scales_texture_and_key_stops_once() {
        let source = texture_source(json!({
            "backgroundOpacity": 0.5,
            "backgroundTexture": "grain",
            "backgroundTextureColor": "#10203080",
            "key": {"backgroundGradient": ["#FFFFFFFF", "#00000080"]}
        }));
        let theme = resolve_theme_source(&source, EffectiveColorScheme::Light);
        let resolved: Value =
            serde_json::from_str(&crate::resolved_theme_json(&theme).unwrap()).unwrap();
        let keyboard = &resolved["mobile"]["keyboard"];
        assert_eq!(keyboard["backgroundTextureColor"]["alpha"], 0x40);
        let stops: Vec<_> = keyboard["key"]["backgroundGradient"]
            .as_array()
            .unwrap()
            .iter()
            .map(|stop| stop["alpha"].as_u64().unwrap())
            .collect();
        assert_eq!(stops, [0x80, 0x40]);
    }

    #[test]
    fn key_rows_tint_only_single_letter_or_digit_values() {
        let mobile = theme(
            false,
            json!({"keyboard": {"keyRows": {
                "1": {"highlightColor": "#010101"},
                "3": {"highlightColor": "#030303"}
            }}}),
        );
        let highlight = |spec: Value, row: usize| {
            resolve_mobile_key_style_at(&mobile, &key(spec), Some(row), false, false, false)
                .get("highlightColor")
                .cloned()
        };
        let row = |hex: &str| Some(color(parse_color(hex).unwrap()));
        assert_eq!(highlight(json!({"label": "，"}), 3), None);
        assert_eq!(highlight(json!({"label": "。", "value": "。"}), 3), None);
        let arrow = json!({"label": "←", "action": {"type": "edit", "value": "cursorLeft"}});
        assert_eq!(highlight(arrow, 3), None);
        assert_eq!(highlight(json!({"label": "w"}), 1), row("#010101"));
        assert_eq!(
            highlight(json!({"label": "ABC", "value": "2"}), 3),
            row("#030303")
        );
    }

    #[test]
    fn effective_command_type_respects_edited_keys_and_explicit_actions() {
        let owner_key = key(json!({
            "label": "s",
            "value": ";",
            "asciiLabel": ".",
            "asciiValue": "."
        }));
        assert_eq!(effective_command_type(&owner_key, false), "input");
        assert_eq!(effective_command_type(&owner_key, true), "input");

        let edited_punct = key(json!({
            "label": "，",
            "value": "，",
            "asciiLabel": ",",
            "asciiValue": ",",
            "action": {"type": "edit", "value": "paste"}
        }));
        assert_eq!(effective_command_type(&edited_punct, false), "edit");
        assert_eq!(effective_command_type(&edited_punct, true), "input");

        let partner_punct = key(json!({
            "label": "。",
            "value": "。",
            "asciiLabel": ".",
            "asciiValue": "."
        }));
        assert_eq!(effective_command_type(&partner_punct, false), "rimeInput");
    }
}
