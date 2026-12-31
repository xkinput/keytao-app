use keytao_app_core::code_suggest::{
    CodeSuggestionItem, CodeSuggestionResult, normalize_word, parse_code_suggest_response,
};

const REAL_FANGANKU: &str = r#"{"word":"方案库","codes":["fxk","fxko","fxkoo","fxkooo"],"candidateOccupancy":[{"code":"fxk","occupants":[{"word":"复选框","weight":100}]},{"code":"fxko","occupants":[]},{"code":"fxkoo","occupants":[]},{"code":"fxkooo","occupants":[]}],"suggestion":"fxko"}"#;
const REAL_GAOTIEZHAN: &str = r#"{"word":"高铁站","codes":["gtq","gtqo","gtqoi","gtqoio"],"candidateOccupancy":[{"code":"gtq","occupants":[{"word":"高铁站","weight":100}]},{"code":"gtqo","occupants":[]},{"code":"gtqoi","occupants":[]},{"code":"gtqoio","occupants":[]}],"suggestion":"gtqo"}"#;

#[test]
fn parity_table_common_cases() {
    // C1: real 方案库
    let fxk = parse_code_suggest_response(REAL_FANGANKU.as_bytes());
    assert_eq!(fxk.suggestion.as_deref(), Some("fxko"));
    assert_eq!(
        fxk.codes,
        vec![
            CodeSuggestionItem {
                code: "fxk".into(),
                taken_by: Some("复选框".into()),
            },
            CodeSuggestionItem {
                code: "fxko".into(),
                taken_by: None,
            },
            CodeSuggestionItem {
                code: "fxkoo".into(),
                taken_by: None,
            },
            CodeSuggestionItem {
                code: "fxkooo".into(),
                taken_by: None,
            },
        ]
    );

    // C2: real 高铁站
    let gtz = parse_code_suggest_response(REAL_GAOTIEZHAN.as_bytes());
    assert_eq!(gtz.suggestion.as_deref(), Some("gtqo"));
    assert_eq!(gtz.codes[0].taken_by.as_deref(), Some("高铁站"));

    // C3: suggestion is NOT the first free code (codes=[a(甲), b, c], suggestion=c)
    let c3 = parse_code_suggest_response(
        r#"{"codes":["a","b","c"],"candidateOccupancy":[{"code":"a","occupants":[{"word":"甲"}]}],"suggestion":"c"}"#.as_bytes(),
    );
    assert_eq!(c3.suggestion.as_deref(), Some("c"));

    // C4: empty codes with non-empty suggestion -> no suggestion
    let c4 = parse_code_suggest_response(br#"{"codes":[],"suggestion":"x"}"#);
    assert_eq!(c4, CodeSuggestionResult::default());

    // C7: Han validation including U+3007, Ext I, emoji, Latin, length boundaries
    assert_eq!(normalize_word("〇"), Some("〇"));
    assert_eq!(normalize_word("\u{2EBF0}"), Some("\u{2EBF0}"));
    assert_eq!(normalize_word("高😀"), Some("高😀"));
    assert_eq!(normalize_word("😀"), None);
    assert_eq!(normalize_word("hello"), None);
    assert_eq!(normalize_word("AI助手"), Some("AI助手"));
    assert_eq!(normalize_word("  高铁站  "), Some("高铁站"));
    assert_eq!(normalize_word("高铁 站"), Some("高铁 站"));
    let max_ok = format!("高{}", "😀".repeat(31));
    let too_long = format!("高{}", "😀".repeat(32));
    assert_eq!(normalize_word(&max_ok), Some(max_ok.as_str()));
    assert_eq!(normalize_word(&too_long), None);
}

#[test]
fn proof_c5_mixed_case_codes_must_normalize_like_ios() {
    // Mixed-case API response: "FXK" vs occupant "fxk", "FXKO" vs "fxko".
    // iOS Swift lowercases codes/occupants/suggestion; Rust does not, leaving "FXK"
    // falsely marked free and "FXKO" mismatched against chip "fxko".
    let raw = r#"{
        "codes": ["FXK", "fxko"],
        "candidateOccupancy": [{"code": "fxk", "occupants": [{"word": "复选框"}]}],
        "suggestion": "FXKO"
    }"#
    .as_bytes();
    let parsed = parse_code_suggest_response(raw);
    assert_eq!(parsed.suggestion.as_deref(), Some("fxko"));
    assert_eq!(parsed.codes[0].code, "fxk");
    assert_eq!(parsed.codes[0].taken_by.as_deref(), Some("复选框"));
}

#[test]
fn proof_c6_code_with_internal_whitespace_must_not_pass_verbatim() {
    // Flutter rejects whitespace in codes (`编码不能包含空白字符`); iOS strips whitespace.
    // Rust emits "fx ko" verbatim, causing auto-filled suggestion to fail validation.
    let raw = br#"{"codes": ["fx ko", "fxkoo"], "suggestion": "fx ko"}"#;
    let parsed = parse_code_suggest_response(raw);
    assert!(
        parsed
            .suggestion
            .as_deref()
            .is_none_or(|s| !s.chars().any(char::is_whitespace)),
        "suggestion must not contain whitespace: {:?}",
        parsed.suggestion
    );
    assert!(
        parsed
            .codes
            .iter()
            .all(|item| !item.code.chars().any(char::is_whitespace)),
        "codes must not contain whitespace: {:?}",
        parsed.codes
    );
}
