#![recursion_limit = "256"]

use flate2::read::GzDecoder;
use keytao_theme::{
    keyboard_store::{
        apply_keyboard, delete_keyboard, get_keyboard_document, import_keyboard, list_keyboards,
        repair_and_complete_keyboards, resolve_active_keyboard, save_keyboard_document,
        LAST_GOOD_KEYBOARD_FILE,
    },
    mobile_layout::{
        mobile_layout_json, resolve_mobile_layout_from_paths, DEFAULT_KEYBOARD_ID,
    },
    theme_store, EffectiveColorScheme, UiColorScheme,
};
use serde_json::{json, Value};
use std::{
    fs,
    io::Read,
    path::{Path, PathBuf},
    sync::atomic::{AtomicUsize, Ordering},
};

fn temp_dir(tag: &str) -> PathBuf {
    static NEXT: AtomicUsize = AtomicUsize::new(0);
    let dir = std::env::temp_dir().join(format!(
        "keytao-upg-matrix-{tag}-{}-{}",
        std::process::id(),
        NEXT.fetch_add(1, Ordering::Relaxed)
    ));
    let _ = fs::remove_dir_all(&dir);
    fs::create_dir_all(&dir).unwrap();
    dir
}

fn load_matrix() -> Value {
    let path = Path::new(env!("CARGO_MANIFEST_DIR")).join("testdata/upgrade-matrix.json.gz");
    let meta = fs::metadata(&path).expect("upgrade-matrix.json.gz must exist");
    assert!(
        meta.len() <= 300 * 1024,
        "upgrade matrix must be at most 300 KB compressed, got {} bytes",
        meta.len()
    );
    let bytes = fs::read(&path).unwrap();
    let mut decoder = GzDecoder::new(bytes.as_slice());
    let mut raw = String::new();
    decoder.read_to_string(&mut raw).unwrap();
    serde_json::from_str(&raw).unwrap()
}

fn normalize_abc_mode_key_labels(rows: &Value) -> Value {
    let mut cloned = rows.clone();
    if let Some(row_list) = cloned.as_array_mut() {
        for row in row_list {
            if let Some(keys) = row.as_array_mut() {
                for key in keys {
                    let is_letters_mode = key
                        .get("action")
                        .and_then(|a| {
                            (a.get("type").and_then(Value::as_str) == Some("keyboardMode")
                                && a.get("value").and_then(Value::as_str) == Some("letters"))
                            .then_some(())
                        })
                        .is_some();
                    if is_letters_mode
                        && matches!(key.get("label").and_then(Value::as_str), Some("ABC" | "键盘"))
                    {
                        key["label"] = json!("<letters-mode>");
                    }
                }
            }
        }
    }
    cloned
}

fn assert_layout_matches_old_typed(version: &str, old_typed: &Value, actual: &Value) {
    assert_eq!(actual["id"], old_typed["id"], "{version}: id");
    assert_eq!(actual["name"], old_typed["name"], "{version}: name");
    assert_eq!(actual["numberRow"], old_typed["numberRow"], "{version}: numberRow");
    assert_eq!(actual["height"], old_typed["height"], "{version}: height");
    assert_eq!(
        actual["candidateBarHeight"], old_typed["candidateBarHeight"],
        "{version}: candidateBarHeight"
    );
    assert_eq!(
        actual["horizontalGap"], old_typed["horizontalGap"],
        "{version}: horizontalGap"
    );
    assert_eq!(
        actual["verticalGap"], old_typed["verticalGap"],
        "{version}: verticalGap"
    );
    assert_eq!(
        actual["outerInset"], old_typed["outerInset"],
        "{version}: outerInset"
    );
    assert_eq!(
        actual["maxKeyHeight"], old_typed["maxKeyHeight"],
        "{version}: maxKeyHeight"
    );
    assert_eq!(actual["floating"], old_typed["floating"], "{version}: floating");
    assert_eq!(actual["rows"], old_typed["rows"], "{version}: rows");
    assert_eq!(
        actual["numberRows"], old_typed["numberRows"],
        "{version}: numberRows"
    );
    assert_eq!(
        normalize_abc_mode_key_labels(&actual["symbolRows"]),
        normalize_abc_mode_key_labels(&old_typed["symbolRows"]),
        "{version}: symbolRows"
    );
}

#[test]
fn upgrade_matrix_all_released_versions_preserve_keyboards_themes_and_quick_settings() {
    let matrix = load_matrix();
    let entries = matrix["entries"].as_array().expect("entries array");
    assert_eq!(entries.len(), 5, "must cover 3.0.4 and alpha.1..alpha.4");

    for entry in entries {
        let version = entry["version"].as_str().unwrap();

        // 1. Keyboard upgrade: active file + library sources -> single source of truth + completion.
        let kb_dir = temp_dir(&format!("kb-{version}"));
        let kb_path = kb_dir.join("keyboard.yaml");
        let sources_dir = kb_dir.join("keyboards");
        fs::create_dir_all(&sources_dir).unwrap();
        fs::write(&kb_path, entry["keyboard"]["activeYaml"].as_str().unwrap()).unwrap();
        for (name, content) in entry["keyboard"]["sources"].as_object().unwrap() {
            fs::write(sources_dir.join(name), content.as_str().unwrap()).unwrap();
        }
        let expected_id = entry["keyboard"]["id"].as_str().unwrap();
        let old_typed = &entry["keyboard"]["oldTyped"];

        // Before startup completion: IME, resolve_active_keyboard, list_keyboards, and editor agree.
        let resolved = resolve_active_keyboard(&kb_path);
        assert_eq!(resolved.id, expected_id, "{version}: resolved id");
        assert!(resolved.problem.is_none(), "{version}: unexpected problem {:?}", resolved.problem);
        let resolved_json: Value =
            serde_json::from_str(&mobile_layout_json(&resolved.layout).unwrap()).unwrap();
        assert_layout_matches_old_typed(version, old_typed, &resolved_json);

        let ime_layout = resolve_mobile_layout_from_paths(None, Some(&kb_path)).unwrap();
        let ime_json: Value =
            serde_json::from_str(&mobile_layout_json(&ime_layout).unwrap()).unwrap();
        assert_layout_matches_old_typed(version, old_typed, &ime_json);

        let list = list_keyboards(&kb_path).unwrap();
        let cur: Vec<_> = list.iter().filter(|k| k.current).map(|k| k.id.as_str()).collect();
        assert_eq!(cur, vec![expected_id], "{version}: list current must match active");

        let doc = get_keyboard_document(&kb_path, expected_id).unwrap();
        let doc_json: Value = serde_json::from_str(&doc.layout_json).unwrap();
        assert_layout_matches_old_typed(version, old_typed, &doc_json);

        // One-time completion fills missing explicit fields without changing anything visible.
        repair_and_complete_keyboards(&kb_path).unwrap();
        let after_complete = resolve_active_keyboard(&kb_path);
        let after_json: Value =
            serde_json::from_str(&mobile_layout_json(&after_complete.layout).unwrap()).unwrap();
        assert_layout_matches_old_typed(version, old_typed, &after_json);
        // Second completion call is a no-op (idempotent).
        assert!(!repair_and_complete_keyboards(&kb_path).unwrap(), "{version}: completion must be once");
        // Verify source file now explicitly writes rows, asciiRows, numberRow, numberRows, symbolRows, sizes.
        let completed_src = fs::read_to_string(sources_dir.join(format!("{expected_id}.yaml"))).unwrap();
        let completed_val: Value = serde_yaml::from_str(&completed_src).unwrap();
        for required in [
            "rows",
            "asciiRows",
            "numberRow",
            "numberRows",
            "symbolRows",
            "height",
            "candidateBarHeight",
            "bottomInset",
            "horizontalGap",
            "verticalGap",
            "outerInset",
            "maxKeyHeight",
            "floating",
        ] {
            assert!(
                completed_val.get(required).is_some(),
                "{version}: completed own keyboard missing {required}"
            );
        }
        let _ = fs::remove_dir_all(&kb_dir);

        // 2. Own theme upgrade: cornerRadius edit + dark choice survive refresh_current_theme.
        let th_dir = temp_dir(&format!("own-theme-{version}"));
        let th_path = th_dir.join("theme.yaml");
        fs::create_dir_all(th_dir.join("themes")).unwrap();
        fs::write(&th_path, entry["ownTheme"]["themeYaml"].as_str().unwrap()).unwrap();
        for (name, content) in entry["ownTheme"]["sources"].as_object().unwrap() {
            fs::write(th_dir.join("themes").join(name), content.as_str().unwrap()).unwrap();
        }
        if let Some(adj) = entry["ownTheme"]["adjustments"].as_str() {
            fs::write(th_dir.join("themes/.theme-adjustments.json"), adj).unwrap();
        }
        theme_store::refresh_current_theme(&th_path).unwrap();
        let resolved_dark = keytao_theme::resolve_theme_from_paths_with_system_scheme(
            None,
            Some(&th_path),
            EffectiveColorScheme::Light,
        );
        assert_eq!(
            resolved_dark.ui.color_scheme,
            UiColorScheme::Dark,
            "{version}: own theme colorScheme"
        );
        let _ = fs::remove_dir_all(&th_dir);

        // 3. Retired theme upgrade (3.0.4, alpha.1, alpha.2): becomes own copy, preserves colorScheme and look.
        if let Some(retired) = entry["retiredTheme"].as_object() {
            let r_dir = temp_dir(&format!("retired-theme-{version}"));
            let r_path = r_dir.join("theme.yaml");
            fs::write(&r_path, retired["themeYaml"].as_str().unwrap()).unwrap();
            theme_store::refresh_current_theme(&r_path).unwrap();
            let list = theme_store::list_themes(&r_path).unwrap();
            let current = list
                .iter()
                .find(|t| t.current)
                .expect("retired theme must migrate to a current own copy");
            assert!(!current.built_in, "{version}: retired theme must migrate to own copy");
            let r_dark = keytao_theme::resolve_theme_from_paths_with_system_scheme(
                None,
                Some(&r_path),
                EffectiveColorScheme::Light,
            );
            assert_eq!(r_dark.ui.color_scheme, UiColorScheme::Dark, "{version}: retired theme dark mode");
            let actual_bg = format!(
                "#{:02X}{:02X}{:02X}{:02X}",
                r_dark.panel.background.red,
                r_dark.panel.background.green,
                r_dark.panel.background.blue,
                r_dark.panel.background.alpha
            );
            assert_eq!(
                actual_bg,
                retired["expectedPanelBg"].as_str().unwrap(),
                "{version}: retired theme panel background must not change"
            );
            let _ = fs::remove_dir_all(&r_dir);
        }

        // 4. Quick settings upgrade.
        let qs = entry["quickSettings"].as_object().unwrap();
        let qs_dir = temp_dir(&format!("qs-{version}"));
        let qs_path = qs_dir.join("theme.yaml");
        fs::create_dir_all(qs_dir.join("themes")).unwrap();
        fs::write(&qs_path, qs["themeYaml"].as_str().unwrap()).unwrap();
        for (name, content) in qs["themes"].as_object().unwrap() {
            fs::write(qs_dir.join("themes").join(name), content.as_str().unwrap()).unwrap();
        }
        if let Some(adj) = qs["adjustments"].as_str() {
            fs::write(qs_dir.join("themes/.theme-adjustments.json"), adj).unwrap();
        }
        theme_store::refresh_current_theme(&qs_path).unwrap();
        let qs_after = keytao_theme::resolve_theme_from_paths_with_system_scheme(
            None,
            Some(&qs_path),
            EffectiveColorScheme::Light,
        );
        assert_eq!(
            qs_after.font.size,
            qs["expectedFontSize"].as_f64().unwrap() as f32,
            "{version}: quick settings fontSize"
        );
        assert_eq!(
            format!("{:?}", qs_after.ui.color_scheme),
            qs["expectedColorScheme"].as_str().unwrap(),
            "{version}: quick settings colorScheme"
        );
        assert_eq!(
            format!("{:?}", qs_after.panel.orientation),
            qs["expectedOrientation"].as_str().unwrap(),
            "{version}: quick settings orientation"
        );
        let _ = fs::remove_dir_all(&qs_dir);
    }
}

#[test]
fn retired_theme_with_per_theme_quick_settings_keeps_adjustments_after_upgrade() {
    let dir = temp_dir("retired-with-adj");
    let theme_path = dir.join("theme.yaml");
    let themes_dir = dir.join("themes");
    fs::create_dir_all(&themes_dir).unwrap();

    // Simulate a user who had retired built-in `keytao.aurora` with quick settings in `.theme-adjustments.json`.
    let matrix = load_matrix();
    let v304_retired = matrix["entries"][0]["retiredTheme"]["themeYaml"]
        .as_str()
        .unwrap();
    fs::write(&theme_path, v304_retired).unwrap();
    fs::write(
        themes_dir.join(".theme-adjustments.json"),
        serde_json::to_string(&json!({
            "keytao.aurora": {
                "accentColor": "#2277CC",
                "fontSize": 22.0,
                "cornerRadius": 16.0,
                "orientation": "vertical"
            }
        }))
        .unwrap(),
    )
    .unwrap();

    theme_store::refresh_current_theme(&theme_path).unwrap();

    let list = theme_store::list_themes(&theme_path).unwrap();
    let current = list.iter().find(|t| t.current).expect("migrated retired theme must be current");
    assert!(current.id.starts_with("my.aurora"), "expected my.aurora*, got {}", current.id);

    let adj = theme_store::get_theme_adjustments(&theme_path).unwrap();
    assert_eq!(adj.accent_color.as_deref(), Some("#2277CC"));
    assert_eq!(adj.font_size, Some(22.0));
    assert_eq!(adj.corner_radius, Some(16.0));
    assert_eq!(adj.orientation, Some(keytao_theme::PanelOrientation::Vertical));

    let resolved = keytao_theme::resolve_theme_from_paths_with_system_scheme(
        None,
        Some(&theme_path),
        EffectiveColorScheme::Light,
    );
    assert_eq!(resolved.font.size, 22.0);
    assert_eq!(resolved.panel.orientation, keytao_theme::PanelOrientation::Vertical);
    assert_eq!(resolved.ui.color_scheme, UiColorScheme::Dark);

    let _ = fs::remove_dir_all(&dir);
}

#[test]
fn damaged_field_costs_only_that_field_for_every_kind_of_field() {
    let base = json!({
        "version": 2,
        "keyboardId": "my.resilient",
        "meta": {"id": "my.resilient", "name": "耐损键盘"},
        "numberRow": "embedded",
        "height": 270.0,
        "candidateBarHeight": 58.0,
        "bottomInset": 12.0,
        "horizontalGap": 6.0,
        "verticalGap": 8.0,
        "outerInset": 10.0,
        "maxKeyHeight": 62.0,
        "symbolAutoReturn": true,
        "hintAlign": "center",
        "bottomHintAlign": "left",
        "phrases": ["保留短语"],
        "toolbarButtons": [
            {"id": "ai"},
            {"id": "custom1", "label": "撤", "action": {"type": "edit", "value": "undo"}}
        ],
        "keyGroups": {
            "accent": {"light": {"background": "#112233"}}
        },
        "floating": {
            "margin": 14.0,
            "portrait": {"enabled": true, "scale": 0.85},
            "landscape": {"enabled": false, "scale": 0.7}
        },
        "rows": [[
            {
                "label": "甲",
                "value": "a",
                "weight": 1.5,
                "gapLeft": 0.5,
                "gapRight": 0.25,
                "rowSpan": 2,
                "stackItemHeight": 42.0,
                "hint": "1",
                "bottomHint": "下",
                "slots": {"topLeft": "左", "bottomCenter": "底"},
                "mnemonic": {"top": "助", "bottomLines": ["字根"]},
                "action": {"type": "input", "value": "a"},
                "swipeUp": {"type": "input", "value": "上"},
                "swipeDown": {"type": "input", "value": "下"},
                "swipeLeft": {"type": "input", "value": "左"},
                "swipeRight": {"type": "input", "value": "右"},
                "longPress": {"type": "directInput", "value": "长"},
                "alternates": [{"label": "备A", "value": "备A"}],
                "stack": [{"label": "堆A", "value": "堆A"}]
            },
            {"label": "乙", "value": "b"}
        ]],
        "numberRows": [[{"label": "壹", "value": "1"}, {"label": "贰", "value": "2"}]],
        "symbolRows": [[{"label": "※", "value": "※"}, {"label": "§", "value": "§"}]],
        "layers": {"custom_layer": [[{"label": "层1", "value": "L1"}, {"label": "层2", "value": "L2"}]]}
    });

    let cases: Vec<(&str, Box<dyn Fn(&mut Value)>)> = vec![
        ("numberRow", Box::new(|v| v["numberRow"] = json!("always"))),
        ("height", Box::new(|v| v["height"] = json!("tall"))),
        ("candidateBarHeight", Box::new(|v| v["candidateBarHeight"] = json!("bad"))),
        ("bottomInset", Box::new(|v| v["bottomInset"] = json!(true))),
        ("horizontalGap", Box::new(|v| v["horizontalGap"] = json!("wide"))),
        ("verticalGap", Box::new(|v| v["verticalGap"] = json!([]))),
        ("outerInset", Box::new(|v| v["outerInset"] = json!({}))),
        ("maxKeyHeight", Box::new(|v| v["maxKeyHeight"] = json!("big"))),
        ("symbolAutoReturn", Box::new(|v| v["symbolAutoReturn"] = json!("yes"))),
        ("hintAlign", Box::new(|v| v["hintAlign"] = json!(123))),
        ("bottomHintAlign", Box::new(|v| v["bottomHintAlign"] = json!(["left"]))),
        ("phrases", Box::new(|v| v["phrases"] = json!("not-a-list"))),
        ("toolbarButtons_item", Box::new(|v| v["toolbarButtons"] = json!([{"bad": 1}, {"id": "ai"}]))),
        ("keyGroups_entry", Box::new(|v| v["keyGroups"]["broken"] = json!(42))),
        ("floating_portrait_scale", Box::new(|v| v["floating"]["portrait"]["scale"] = json!("bad"))),
        ("key_weight", Box::new(|v| v["rows"][0][0]["weight"] = json!("heavy"))),
        ("key_gapLeft", Box::new(|v| v["rows"][0][0]["gapLeft"] = json!("bad"))),
        ("key_rowSpan", Box::new(|v| v["rows"][0][0]["rowSpan"] = json!("two"))),
        ("key_stackItemHeight", Box::new(|v| v["rows"][0][0]["stackItemHeight"] = json!("tall"))),
        ("key_action", Box::new(|v| v["rows"][0][0]["action"] = json!("not-a-command"))),
        ("key_swipeUp", Box::new(|v| v["rows"][0][0]["swipeUp"] = json!(999))),
        ("key_longPress", Box::new(|v| v["rows"][0][0]["longPress"] = json!({"missingType": true}))),
        ("key_alternates_item", Box::new(|v| v["rows"][0][0]["alternates"] = json!([{"bad": 1}, {"label": "备A", "value": "备A"}]))),
        ("key_stack_item", Box::new(|v| v["rows"][0][0]["stack"] = json!([{"bad": 1}, {"label": "堆A", "value": "堆A"}]))),
        ("key_slots", Box::new(|v| v["rows"][0][0]["slots"] = json!("bad-slots"))),
        ("key_mnemonic", Box::new(|v| v["rows"][0][0]["mnemonic"] = json!("bad-mnemonic"))),
        ("bad_key_in_rows", Box::new(|v| v["rows"][0].as_array_mut().unwrap().insert(1, json!({"notAKey": true})))),
        ("bad_key_in_numberRows", Box::new(|v| v["numberRows"][0].as_array_mut().unwrap().insert(0, json!(123)))),
        ("bad_key_in_symbolRows", Box::new(|v| v["symbolRows"][0].as_array_mut().unwrap().insert(0, json!({"label": [99]})))),
        ("bad_key_in_custom_layer", Box::new(|v| v["layers"]["custom_layer"][0].as_array_mut().unwrap().insert(0, json!(null)))),
    ];

    for (name, mutate) in cases {
        let dir = temp_dir(&format!("dmg-{name}"));
        let path = dir.join("keyboard.yaml");
        let mut doc = base.clone();
        mutate(&mut doc);
        fs::write(&path, serde_yaml::to_string(&doc).unwrap()).unwrap();

        let resolved = resolve_active_keyboard(&path);
        assert_eq!(resolved.id, "my.resilient", "{name}: keyboard id must stay");
        assert_eq!(resolved.name, "耐损键盘", "{name}: keyboard name must stay");
        assert!(
            !resolved.problem.as_ref().is_some_and(|p| p.fell_back_to_default),
            "{name}: must NOT fall back to default"
        );
        // Untouched sibling keys & layers must survive.
        assert_eq!(resolved.layout.rows[0][0].label, "甲", "{name}: first letter key must stay");
        assert_eq!(resolved.layout.rows[0].last().unwrap().label, "乙", "{name}: sibling key must stay");
        assert_eq!(resolved.layout.number_rows[0][0].label, "壹", "{name}: number layer must stay");
        assert_eq!(resolved.layout.symbol_rows[0][0].label, "※", "{name}: symbol layer must stay");
        assert_eq!(
            resolved.layout.layers["custom_layer"][0][0].label, "层1",
            "{name}: custom layer must stay"
        );
        if name != "height" {
            assert_eq!(resolved.layout.height, 270.0, "{name}: height must stay");
        }
        if name != "numberRow" {
            assert_eq!(
                resolved.layout.number_row,
                keytao_theme::mobile_layout::MobileNumberRowMode::Embedded,
                "{name}: numberRow must stay"
            );
        }
        if name != "key_swipeUp" {
            assert_eq!(
                resolved.layout.rows[0][0].swipe_up.as_deref().and_then(|c| c.value.as_deref()),
                Some("上"),
                "{name}: swipeUp must stay"
            );
        }
        if name != "key_longPress" {
            assert_eq!(
                resolved.layout.rows[0][0].long_press.as_deref().and_then(|c| c.value.as_deref()),
                Some("长"),
                "{name}: longPress must stay"
            );
        }
        if name == "toolbarButtons_item" {
            assert_eq!(resolved.layout.toolbar_buttons.len(), 1);
            assert_eq!(resolved.layout.toolbar_buttons[0].id, "ai");
        }
        if name == "key_alternates_item" {
            assert_eq!(resolved.layout.rows[0][0].alternates.len(), 1);
            assert_eq!(resolved.layout.rows[0][0].alternates[0].label, "备A");
        }
        if name == "key_stack_item" {
            assert_eq!(resolved.layout.rows[0][0].stack.len(), 1);
            assert_eq!(resolved.layout.rows[0][0].stack[0].label, "堆A");
        }
        let _ = fs::remove_dir_all(&dir);
    }
}

#[test]
fn fallback_chain_library_then_last_good_then_default_and_auto_recovery() {
    let dir = temp_dir("fallback-chain");
    let path = dir.join("keyboard.yaml");

    // Create and apply an own keyboard.
    let doc = get_keyboard_document(&path, "keytao.qwerty26").unwrap();
    let mut v: Value = serde_json::from_str(&doc.layout_json).unwrap();
    v["name"] = json!("我的恢复测试");
    v["rows"][0][0]["label"] = json!("稳");
    v["rows"][0][0]["value"] = json!("稳");
    let saved = save_keyboard_document(&path, "my.recover", &v.to_string(), true).unwrap();
    apply_keyboard(&path, &saved.id).unwrap();
    assert!(dir.join(LAST_GOOD_KEYBOARD_FILE).is_file(), "last-good snapshot must be written");

    // 1. Corrupt active keyboard.yaml (broken YAML) while header still names `my.recover` and library exists.
    fs::write(&path, "keyboardId: my.recover\nrows: [[{broken\n").unwrap();
    let tier1 = resolve_active_keyboard(&path);
    assert_eq!(tier1.id, "my.recover");
    assert_eq!(tier1.layout.rows[0][0].label, "稳");
    assert_eq!(tier1.problem.as_ref().map(|p| p.code.as_str()), Some("library_fallback"));
    assert!(!tier1.problem.as_ref().unwrap().fell_back_to_default);

    // Requirement 7: first-start repair automatically restores keyboard.yaml from library without user action.
    assert!(repair_and_complete_keyboards(&path).unwrap());
    let after_auto_recover = resolve_active_keyboard(&path);
    assert_eq!(after_auto_recover.id, "my.recover");
    assert_eq!(after_auto_recover.layout.rows[0][0].label, "稳");
    assert!(after_auto_recover.problem.is_none());

    // 2. Corrupt active keyboard.yaml AND remove library file -> Tier 2 uses `.keyboard.last-good.json`.
    fs::remove_file(dir.join("keyboards/my.recover.yaml")).unwrap();
    fs::write(&path, "keyboardId: my.recover\nrows: [[{broken\n").unwrap();
    let tier2 = resolve_active_keyboard(&path);
    assert_eq!(tier2.id, "my.recover");
    assert_eq!(tier2.layout.rows[0][0].label, "稳");
    assert_eq!(tier2.problem.as_ref().map(|p| p.code.as_str()), Some("last_good_fallback"));

    // 3. Remove last-good snapshot too -> Tier 3 falls back to default, reports problem, and list marks default current.
    fs::remove_file(dir.join(LAST_GOOD_KEYBOARD_FILE)).unwrap();
    let tier3 = resolve_active_keyboard(&path);
    assert_eq!(tier3.id, DEFAULT_KEYBOARD_ID);
    assert_eq!(tier3.problem.as_ref().map(|p| p.code.as_str()), Some("default_fallback"));
    assert!(tier3.problem.as_ref().unwrap().fell_back_to_default);
    assert_eq!(tier3.problem.as_ref().unwrap().requested_id.as_deref(), Some("my.recover"));
    let list = list_keyboards(&path).unwrap();
    let current_ids: Vec<_> = list.iter().filter(|k| k.current).map(|k| k.id.as_str()).collect();
    assert_eq!(current_ids, vec![DEFAULT_KEYBOARD_ID]);

    let _ = fs::remove_dir_all(&dir);
}

fn create_own_kb(kb_path: &std::path::Path, id: &str, name: &str, first_label: &str) {
    let doc = get_keyboard_document(kb_path, DEFAULT_KEYBOARD_ID).unwrap();
    let mut v: Value = serde_json::from_str(&doc.layout_json).unwrap();
    v["name"] = json!(name);
    v["height"] = json!(270.0);
    v["rows"][0][0]["label"] = json!(first_label);
    v["rows"][0][0]["value"] = json!(first_label);
    save_keyboard_document(kb_path, id, &v.to_string(), true).unwrap();
}

#[test]
fn m1_completion_completes_active_keyboard_yaml_including_symbol_auto_return_and_phrases() {
    let dir = temp_dir("m1-second-update");
    let kb_path = dir.join("keyboard.yaml");
    let keyboards_dir = dir.join("keyboards");
    fs::create_dir_all(&keyboards_dir).unwrap();

    let old_src = r#"version: 2
meta:
  id: my.old
  name: 老版本键盘
rows:
  - - { label: "老", value: "a" }
"#;
    fs::write(keyboards_dir.join("my.old.yaml"), old_src).unwrap();
    fs::write(&kb_path, format!("keyboardId: my.old\n{old_src}")).unwrap();

    assert!(repair_and_complete_keyboards(&kb_path).unwrap());
    assert!(!repair_and_complete_keyboards(&kb_path).unwrap());
    assert!(dir.join(LAST_GOOD_KEYBOARD_FILE).is_file());

    let completed_src: Value =
        serde_yaml::from_str(&fs::read_to_string(keyboards_dir.join("my.old.yaml")).unwrap())
            .unwrap();
    let completed_active: Value =
        serde_yaml::from_str(&fs::read_to_string(&kb_path).unwrap()).unwrap();
    for field in [
        "height",
        "numberRows",
        "symbolRows",
        "symbolAutoReturn",
        "phrases",
    ] {
        assert!(completed_src.get(field).is_some(), "lib missing {field}");
        assert!(completed_active.get(field).is_some(), "active missing {field}");
    }

    let new_default = dir.join("new-default.yaml");
    fs::write(
        &new_default,
        r#"version: 2
height: 310
symbolAutoReturn: true
phrases: ["新默认"]
numberRows:
  - - { label: "NEW1", value: "NEW1" }
symbolRows:
  - - { label: "NEWSYM", value: "NEWSYM" }
"#,
    )
    .unwrap();
    let after_active =
        resolve_mobile_layout_from_paths(Some(&new_default), Some(&kb_path)).unwrap();
    let after_lib = resolve_mobile_layout_from_paths(
        Some(&new_default),
        Some(&keyboards_dir.join("my.old.yaml")),
    )
    .unwrap();
    assert_eq!(after_active.height, after_lib.height);
    assert_ne!(after_active.height, 310.0);
    assert_eq!(after_active.number_rows[0][0].label, after_lib.number_rows[0][0].label);
    assert_ne!(after_active.number_rows[0][0].label, "NEW1");
    assert_eq!(after_active.symbol_rows[0][0].label, after_lib.symbol_rows[0][0].label);
    assert_ne!(after_active.symbol_rows[0][0].label, "NEWSYM");
    assert_eq!(after_active.symbol_auto_return, after_lib.symbol_auto_return);
    assert!(!after_active.symbol_auto_return);
    assert_eq!(after_active.phrases, after_lib.phrases);
    assert_ne!(after_active.phrases, vec!["新默认".to_string()]);

    let _ = fs::remove_dir_all(&dir);
}

#[test]
fn m2_half_written_keyboard_yaml_before_rows_recovers_without_poisoning_last_good() {
    let dir = temp_dir("m2-half-written");
    let kb_path = dir.join("keyboard.yaml");
    create_own_kb(&kb_path, "my.own", "自用键盘", "稳");

    let compiled = fs::read_to_string(&kb_path).unwrap();
    let cut = compiled.find("\nrows:").expect("compiled yaml has rows:");
    fs::write(&kb_path, &compiled[..cut]).unwrap();

    let resolved = resolve_active_keyboard(&kb_path);
    assert_eq!(resolved.id, "my.own");
    assert_eq!(resolved.layout.rows[0][0].label, "稳");
    assert_eq!(
        resolved.problem.as_ref().map(|p| p.code.as_str()),
        Some("library_fallback")
    );
    let ime = resolve_mobile_layout_from_paths(None, Some(&kb_path)).unwrap();
    assert_eq!(ime.rows[0][0].label, "稳");

    assert!(repair_and_complete_keyboards(&kb_path).unwrap());
    let last_good: Value =
        serde_json::from_str(&fs::read_to_string(dir.join(LAST_GOOD_KEYBOARD_FILE)).unwrap())
            .unwrap();
    assert_eq!(last_good["rows"][0][0]["label"], "稳");

    let _ = fs::remove_dir_all(&dir);
}

#[test]
fn m3_non_utf8_keyboard_yaml_agrees_across_app_and_ime() {
    let dir = temp_dir("m3-non-utf8");
    let kb_path = dir.join("keyboard.yaml");
    create_own_kb(&kb_path, "my.own", "自用键盘", "稳");

    fs::write(&kb_path, [0xffu8, 0xfe, 0x00, 0x80]).unwrap();
    let app_active = resolve_active_keyboard(&kb_path);
    let app_list = list_keyboards(&kb_path).unwrap();
    let app_cur = app_list.iter().find(|k| k.current).map(|k| k.id.as_str());
    let ime = resolve_mobile_layout_from_paths(None, Some(&kb_path)).unwrap();
    assert_eq!(app_active.id, "my.own");
    assert_eq!(app_cur, Some("my.own"));
    assert_eq!(ime.id, "my.own");
    assert_eq!(ime.rows[0][0].label, "稳");

    let _ = fs::remove_dir_all(&dir);
}

#[test]
fn m5_tolerant_reading_rejects_no_text_keys_and_accepts_digits_only() {
    let dir = temp_dir("m5-text-keys");
    let kb_path = dir.join("keyboard.yaml");
    create_own_kb(&kb_path, "my.own", "自用键盘", "稳");

    // Only Backspace survives -> must recover from library.
    fs::write(
        &kb_path,
        r#"keyboardId: my.own
meta:
  id: my.own
  name: 自用键盘
rows:
  - - { value: "q" }
    - { label: 123, value: "w" }
    - { label: "⌫", action: { type: backspace } }
"#,
    )
    .unwrap();
    let resolved = resolve_active_keyboard(&kb_path);
    assert_eq!(resolved.layout.rows[0][0].label, "稳");
    assert_eq!(
        resolved.problem.as_ref().map(|p| p.code.as_str()),
        Some("library_fallback")
    );

    // Single blank-label key -> must recover from library.
    fs::write(
        &kb_path,
        "keyboardId: my.own\nmeta:\n  id: my.own\n  name: 自用键盘\nrows:\n  - - { label: \"\" }\n",
    )
    .unwrap();
    let resolved_blank = resolve_active_keyboard(&kb_path);
    assert_eq!(resolved_blank.layout.rows[0][0].label, "稳");

    // Numbers-only keyboard (digits) counts as putting out text -> usable!
    fs::write(
        &kb_path,
        "keyboardId: my.digits\nmeta:\n  id: my.digits\n  name: 数字键盘\nrows:\n  - - { label: \"1\", value: \"1\" }\n    - { label: \"2\", value: \"2\" }\n",
    )
    .unwrap();
    let digits = resolve_active_keyboard(&kb_path);
    assert_eq!(digits.id, "my.digits");
    assert!(digits.problem.is_none());
    assert_eq!(digits.layout.rows[0][0].label, "1");

    let _ = fs::remove_dir_all(&dir);
}

#[test]
fn m6_delete_and_import_overwrite_update_last_good_and_complete_source() {
    // Delete active own keyboard -> stale last-good cannot resurrect it.
    let dir = temp_dir("m6-delete");
    let kb_path = dir.join("keyboard.yaml");
    create_own_kb(&kb_path, "my.temp", "临时键盘", "临");
    delete_keyboard(&kb_path, "my.temp").unwrap();
    fs::write(&kb_path, "").unwrap();
    let resolved = resolve_active_keyboard(&kb_path);
    assert_eq!(resolved.id, DEFAULT_KEYBOARD_ID);
    let _ = fs::remove_dir_all(&dir);

    // Import with overwrite on active own keyboard updates last-good and completes fields.
    let dir = temp_dir("m6-import");
    let kb_path = dir.join("keyboard.yaml");
    create_own_kb(&kb_path, "my.imp", "旧导入", "旧");
    let replacement = json!({
        "version": 2,
        "meta": {"id": "my.imp", "name": "新导入"},
        "rows": [[{"label": "新", "value": "a"}]]
    })
    .to_string();
    let res = import_keyboard(&kb_path, &replacement, true).unwrap();
    assert_eq!(res.disposition, "overwritten");

    let lib_val: Value =
        serde_yaml::from_str(&fs::read_to_string(dir.join("keyboards/my.imp.yaml")).unwrap())
            .unwrap();
    assert!(lib_val.get("numberRows").is_some());
    assert!(lib_val.get("symbolAutoReturn").is_some());
    assert!(lib_val.get("phrases").is_some());

    fs::write(&kb_path, ":::bad").unwrap();
    let fallback = resolve_active_keyboard(&kb_path);
    assert_eq!(fallback.id, "my.imp");
    assert_eq!(fallback.layout.rows[0][0].label, "新");
    let _ = fs::remove_dir_all(&dir);
}

#[test]
fn m7_header_mismatch_removed_variant_and_mtime_sync_rules() {
    // Case 1: header and content disagree -> fallback chain, App & IME agree.
    let dir = temp_dir("m7-case1");
    let kb_path = dir.join("keyboard.yaml");
    create_own_kb(&kb_path, "my.a", "键盘甲", "甲");
    create_own_kb(&kb_path, "my.b", "键盘乙", "乙");
    let my_b_yaml = fs::read_to_string(&kb_path).unwrap();

    for (mismatched, expected_id) in [
        (my_b_yaml.replace("keyboardId: my.b", "keyboardId: keytao.keytao26"), "keytao.keytao26"),
        (my_b_yaml.replace("keyboardId: my.b", "keyboardId: my.a"), "my.a"),
    ] {
        fs::write(&kb_path, &mismatched).unwrap();
        let app_list = list_keyboards(&kb_path).unwrap();
        let app_cur = app_list.iter().find(|k| k.current).unwrap();
        let app_preview: Value = serde_json::from_str(&app_cur.preview_layout_json).unwrap();
        let ime = resolve_mobile_layout_from_paths(None, Some(&kb_path)).unwrap();
        assert_eq!(app_cur.id, expected_id);
        assert_eq!(ime.id, expected_id);
        assert_eq!(
            app_preview["rows"][0][0]["label"].as_str(),
            Some(ime.rows[0][0].label.as_str())
        );
    }
    let _ = fs::remove_dir_all(&dir);

    // Case 2: active variant removed from library file -> IME keeps typing keyboard.yaml,
    // list shows that exact layout as current (and does NOT mark `main` current).
    let dir = temp_dir("m7-case2");
    let kb_path = dir.join("keyboard.yaml");
    let keyboards_dir = dir.join("keyboards");
    fs::create_dir_all(&keyboards_dir).unwrap();
    fs::write(
        keyboards_dir.join("my.multi.yaml"),
        r#"version: 2
meta:
  id: my.multi
  name: 多变体键盘
  variantName: 主版
rows:
  - - { label: "主", value: "a" }
variants:
  - id: extra
    name: 副版
    rows:
      - - { label: "副", value: "b" }
"#,
    )
    .unwrap();
    apply_keyboard(&kb_path, "my.multi#extra").unwrap();
    // Wait briefly so library mtime is strictly newer, then remove `extra` variant.
    std::thread::sleep(std::time::Duration::from_millis(20));
    fs::write(
        keyboards_dir.join("my.multi.yaml"),
        r#"version: 2
meta:
  id: my.multi
  name: 多变体键盘
  variantName: 主版
rows:
  - - { label: "主", value: "a" }
variants:
  - id: other
    name: 另版
    rows:
      - - { label: "另", value: "c" }
"#,
    )
    .unwrap();
    // Startup repair must NOT overwrite removed active variant.
    let _ = repair_and_complete_keyboards(&kb_path).unwrap();
    let app_list = list_keyboards(&kb_path).unwrap();
    let own = app_list.iter().find(|k| k.id == "my.multi").unwrap();
    let ime = resolve_mobile_layout_from_paths(None, Some(&kb_path)).unwrap();
    assert_eq!(ime.rows[0][0].label, "副");
    assert_eq!(ime.variant_id.as_deref(), Some("extra"));
    assert!(
        !own.variants.iter().any(|v| v.id == "my.multi#main" && v.current),
        "must not mark main as current while extra types"
    );
    let cur_var = own.variants.iter().find(|v| v.current).unwrap();
    assert_eq!(cur_var.id, "my.multi#extra");
    let cur_var_preview: Value = serde_json::from_str(&cur_var.preview_layout_json).unwrap();
    assert_eq!(cur_var_preview["rows"][0][0]["label"], "副");
    let card_preview: Value = serde_json::from_str(&own.preview_layout_json).unwrap();
    assert_eq!(card_preview["rows"][0][0]["label"], "副");
    let _ = fs::remove_dir_all(&dir);

    // Case 3: library file newer than keyboard.yaml -> list agrees before recompile,
    // repair_and_complete_keyboards recompiles; newer hand-edited keyboard.yaml is kept.
    let dir = temp_dir("m7-case3");
    let kb_path = dir.join("keyboard.yaml");
    create_own_kb(&kb_path, "my.synced", "同步键盘", "原");
    let lib_path = dir.join("keyboards/my.synced.yaml");

    std::thread::sleep(std::time::Duration::from_millis(20));
    let raw_lib = fs::read_to_string(&lib_path).unwrap();
    fs::write(
        &lib_path,
        raw_lib.replace("label: 原", "label: 改").replace("\"原\"", "\"改\""),
    )
    .unwrap();

    // Even before recompile runs, list preview agrees with IME (`原`).
    let before_list = list_keyboards(&kb_path).unwrap();
    let before_cur = before_list.iter().find(|k| k.current).unwrap();
    let before_preview: Value = serde_json::from_str(&before_cur.preview_layout_json).unwrap();
    let before_ime = resolve_mobile_layout_from_paths(None, Some(&kb_path)).unwrap();
    assert_eq!(before_preview["rows"][0][0]["label"], "原");
    assert_eq!(before_ime.rows[0][0].label, "原");

    // Next start / library read recompiles active keyboard.yaml because library is newer.
    assert!(repair_and_complete_keyboards(&kb_path).unwrap());
    let after_list = list_keyboards(&kb_path).unwrap();
    let after_cur = after_list.iter().find(|k| k.current).unwrap();
    let after_preview: Value = serde_json::from_str(&after_cur.preview_layout_json).unwrap();
    let after_ime = resolve_mobile_layout_from_paths(None, Some(&kb_path)).unwrap();
    assert_eq!(after_preview["rows"][0][0]["label"], "改");
    assert_eq!(after_ime.rows[0][0].label, "改");

    // Hand-editing keyboard.yaml makes keyboard.yaml newer: must NOT be overwritten,
    // and list shows what is really typed (`手`).
    std::thread::sleep(std::time::Duration::from_millis(20));
    let raw_active = fs::read_to_string(&kb_path).unwrap();
    fs::write(
        &kb_path,
        raw_active.replace("label: 改", "label: 手").replace("\"改\"", "\"手\""),
    )
    .unwrap();
    assert!(!repair_and_complete_keyboards(&kb_path).unwrap());
    let manual_list = list_keyboards(&kb_path).unwrap();
    let manual_cur = manual_list.iter().find(|k| k.current).unwrap();
    let manual_preview: Value = serde_json::from_str(&manual_cur.preview_layout_json).unwrap();
    let manual_ime = resolve_mobile_layout_from_paths(None, Some(&kb_path)).unwrap();
    assert_eq!(manual_preview["rows"][0][0]["label"], "手");
    assert_eq!(manual_ime.rows[0][0].label, "手");

    let _ = fs::remove_dir_all(&dir);
}
