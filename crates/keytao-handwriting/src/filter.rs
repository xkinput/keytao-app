//! Candidate text filtering.
//!
//! Removes strange OCR outputs (spaces, control characters, box-drawing/table
//! signs, block/geometric symbols, private-use code points) while preserving
//! CJK ideographs, Chinese/ASCII punctuation, digits, and Latin letters.

pub fn is_allowed_char(ch: char) -> bool {
    if ch.is_control() || ch.is_whitespace() {
        return false;
    }
    let cp = ch as u32;
    match cp {
        // Replacement / BOM / specials / invisible formatters
        0x00AD | 0x034F | 0x200B..=0x200F | 0x202A..=0x202E | 0x2060..=0x206F | 0xFEFF | 0xFFFC..=0xFFFF => false,
        // Box drawing, block elements, geometric shapes, misc symbols, dingbats, braille
        0x2500..=0x27BF | 0x2800..=0x28FF | 0x2B00..=0x2BFF => false,
        // Private use areas & surrogates
        0xE000..=0xF8FF | 0xF0000..=0x10FFFF => false,
        // Variation selectors
        0xFE00..=0xFE0F => false,
        // Vertical presentation forms / small form table ornaments
        0xFE10..=0xFE1F => false,
        // Standard printable ASCII (digits, Latin letters, ASCII punctuation)
        0x0021..=0x007E => true,
        // Latin-1 Supplement / Latin Extended (accented letters, ± × ÷ £ ¥ ° ·)
        0x00A1..=0x024F => true,
        // Greek & Cyrillic letters occasionally written in math/names
        0x0370..=0x04FF => true,
        // General punctuation (— … “ ” ‘ ’ • ′ ″ ‰)
        0x2010..=0x203B => true,
        // Currency & basic math operators (¥ € ℃ ℉ ± ≠ ≤ ≥ ∞ √)
        0x20A0..=0x20CF | 0x2103 | 0x2109 | 0x2200..=0x22FF => true,
        // CJK Symbols & Punctuation (exclude U+3000 ideographic space, U+303E/303F)
        0x3001..=0x301F => true,
        // Hiragana, Katakana, Bopomofo
        0x3041..=0x30FF | 0x3105..=0x312F => true,
        // CJK Unified Ideographs Extension A & main block
        0x3400..=0x4DBF | 0x4E00..=0x9FFF => true,
        // CJK Compatibility Ideographs
        0xF900..=0xFAFF => true,
        // Fullwidth ASCII punctuation, digits, Latin letters, currency
        0xFF01..=0xFF5E | 0xFFE0..=0xFFE6 => true,
        // CJK Extension B..G
        0x20000..=0x323AF => true,
        _ => false,
    }
}

/// A single horizontal stroke also decodes as every mix of dashes and underscores (`—_`, `—-`).
/// Only the two combinations people really write survive.
fn is_bar_mix(text: &str) -> bool {
    text.chars().nth(1).is_some()
        && text.chars().all(|ch| matches!(ch, '-' | '_' | '\u{2010}'..='\u{2015}' | '一' | 'ー' | '－' | '＿'))
        && !matches!(text, "——" | "一一")
}

pub fn is_valid_candidate(text: &str) -> bool {
    !text.is_empty() && text.chars().all(is_allowed_char) && !is_bar_mix(text)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn keeps_cjk_latin_digits_and_punctuation() {
        for s in ["谢", "明天见", "Hello", "2026", "3.14", "？", "！", "，", "。", "a+b=c", "￥100"] {
            assert!(is_valid_candidate(s), "expected allowed: {s}");
        }
    }

    #[test]
    fn keeps_single_bars_and_real_pairs_but_no_mixes() {
        for s in ["一", "—", "_", "-", "——", "一一", "三-一", "ー"] {
            assert!(is_valid_candidate(s), "expected allowed: {s}");
        }
        for s in ["—_", "—-", "_—", "__", "一_", "---"] {
            assert!(!is_valid_candidate(s), "expected rejected: {s}");
        }
    }

    #[test]
    fn rejects_spaces_controls_and_table_signs() {
        for s in ["", " ", "明 天", "\t", "\n", "\u{3000}", "─", "│", "┌", "┼", "█", "■", "□", "○", "\u{FFFD}", "明│天"] {
            assert!(!is_valid_candidate(s), "expected rejected: {s:?}");
        }
    }
}
