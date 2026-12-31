//! CTC prefix beam search decoder.

use std::collections::HashMap;

const BEAM_WIDTH: usize = 24;
const TOP_CLASSES_PER_STEP: usize = 12;
const NEG_INF: f32 = -1e9;

/// Raw decoded CTC beam hypothesis before filtering and simplified-first sorting.
#[derive(Clone, Debug)]
pub struct DecodedHypothesis {
    pub text: String,
    pub score: f32,
}

#[inline]
fn log_add_exp(a: f32, b: f32) -> f32 {
    if a <= NEG_INF * 0.5 {
        return b;
    }
    if b <= NEG_INF * 0.5 {
        return a;
    }
    let m = a.max(b);
    m + ((a - m).exp() + (b - m).exp()).ln()
}

/// Decode a `[steps, num_classes]` probability matrix (index `0` = CTC blank)
/// using CTC prefix beam search.
///
/// `dict[i]` maps class index `i` (`1..num_classes`) to its token string.
pub fn ctc_beam_decode(
    probs: &[f32],
    steps: usize,
    num_classes: usize,
    dict: &[String],
    max_results: usize,
) -> Vec<DecodedHypothesis> {
    let Some(needed) = steps.checked_mul(num_classes) else {
        return Vec::new();
    };
    if steps == 0 || num_classes <= 1 || max_results == 0 || probs.len() < needed {
        return Vec::new();
    }

    // Track (log_p_blank, log_p_non_blank) for each class-index prefix.
    let mut beams: Vec<(Vec<u32>, (f32, f32))> = vec![(Vec::new(), (0.0, NEG_INF))];
    let mut top_classes: Vec<(u32, f32)> = Vec::with_capacity(TOP_CLASSES_PER_STEP + 1);

    for t in 0..steps {
        let row = &probs[t * num_classes..(t + 1) * num_classes];

        // Find top-K classes for this timestep. Always include blank (0) if
        // its probability is non-trivial so beam continuation never starves.
        top_classes.clear();
        for (cls, &p) in row.iter().enumerate() {
            if !p.is_finite() || p <= 1e-7 {
                continue;
            }
            if top_classes.len() < TOP_CLASSES_PER_STEP {
                top_classes.push((cls as u32, p));
                if top_classes.len() == TOP_CLASSES_PER_STEP {
                    top_classes.sort_by(|a, b| b.1.total_cmp(&a.1));
                }
            } else if p > top_classes[TOP_CLASSES_PER_STEP - 1].1 {
                top_classes[TOP_CLASSES_PER_STEP - 1] = (cls as u32, p);
                let mut i = TOP_CLASSES_PER_STEP - 1;
                while i > 0 && top_classes[i].1 > top_classes[i - 1].1 {
                    top_classes.swap(i, i - 1);
                    i -= 1;
                }
            }
        }
        if top_classes.len() < TOP_CLASSES_PER_STEP {
            top_classes.sort_by(|a, b| b.1.total_cmp(&a.1));
        }
        if !top_classes.iter().any(|&(c, _)| c == 0) {
            let p0 = if row[0].is_finite() {
                row[0].max(1e-12)
            } else {
                1e-12
            };
            top_classes.push((0, p0));
        }

        let mut next: HashMap<Vec<u32>, (f32, f32)> =
            HashMap::with_capacity(beams.len() * TOP_CLASSES_PER_STEP / 2 + 8);

        for (prefix, (pb, pnb)) in &beams {
            let p_total = log_add_exp(*pb, *pnb);
            for &(cls, prob) in &top_classes {
                let lp = prob.max(1e-12).ln();
                if cls == 0 {
                    let entry = next.entry(prefix.clone()).or_insert((NEG_INF, NEG_INF));
                    entry.0 = log_add_exp(entry.0, p_total + lp);
                } else {
                    if prefix.last().copied() == Some(cls) {
                        // Staying on the same repeated character without blank.
                        let stay = next.entry(prefix.clone()).or_insert((NEG_INF, NEG_INF));
                        stay.1 = log_add_exp(stay.1, *pnb + lp);

                        // Emitting a repeated character after a blank.
                        if *pb > NEG_INF * 0.5 {
                            let mut extended = prefix.clone();
                            extended.push(cls);
                            let entry = next.entry(extended).or_insert((NEG_INF, NEG_INF));
                            entry.1 = log_add_exp(entry.1, *pb + lp);
                        }
                    } else {
                        let mut extended = prefix.clone();
                        extended.push(cls);
                        let entry = next.entry(extended).or_insert((NEG_INF, NEG_INF));
                        entry.1 = log_add_exp(entry.1, p_total + lp);
                    }
                }
            }
        }

        let mut pruned: Vec<(Vec<u32>, (f32, f32))> = next.into_iter().collect();
        pruned.sort_by(|a, b| {
            let sa = log_add_exp(a.1 .0, a.1 .1);
            let sb = log_add_exp(b.1 .0, b.1 .1);
            sb.total_cmp(&sa)
        });
        pruned.truncate(BEAM_WIDTH);
        beams = pruned;
    }

    let mut out = Vec::with_capacity(max_results.min(beams.len()));
    for (prefix, (pb, pnb)) in beams {
        if prefix.is_empty() {
            continue;
        }
        let log_p = log_add_exp(pb, pnb);
        let raw_score = log_p.exp();
        if !raw_score.is_finite() {
            continue;
        }
        let score = raw_score.clamp(0.0, 1.0);
        let mut text = String::new();
        let mut valid = true;
        for cls in prefix {
            if let Some(tok) = dict.get(cls as usize) {
                text.push_str(tok);
            } else {
                valid = false;
                break;
            }
        }
        if valid && !text.is_empty() {
            out.push(DecodedHypothesis { text, score });
            if out.len() >= max_results {
                break;
            }
        }
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn decodes_multi_char_sequence_and_alternatives() {
        // Classes: 0=blank, 1="明", 2="天", 3="夭", 4="见"
        let dict: Vec<String> = ["", "明", "天", "夭", "见"]
            .iter()
            .map(|s| s.to_string())
            .collect();
        let probs = vec![
            // t0: 明
            0.05, 0.90, 0.02, 0.02, 0.01, // t1: blank
            0.90, 0.04, 0.02, 0.02, 0.02, // t2: 天 (0.60) vs 夭 (0.35)
            0.03, 0.01, 0.60, 0.35, 0.01, // t3: blank
            0.90, 0.02, 0.03, 0.03, 0.02, // t4: 见
            0.05, 0.01, 0.02, 0.02, 0.90,
        ];
        let res = ctc_beam_decode(&probs, 5, 5, &dict, 4);
        assert!(res.len() >= 2);
        assert_eq!(res[0].text, "明天见");
        assert_eq!(res[1].text, "明夭见");
        assert!(res[0].score > res[1].score);
    }

    #[test]
    fn merges_duplicate_adjacent_frames_and_allows_blank_separated_repeats() {
        // Classes: 0=blank, 1="谢"
        let dict = vec!["".to_string(), "谢".to_string()];
        // "谢" repeated without blank collapses to single "谢"
        let single = vec![0.05, 0.95, 0.05, 0.95];
        let r1 = ctc_beam_decode(&single, 2, 2, &dict, 2);
        assert_eq!(r1[0].text, "谢");

        // "谢" blank "谢" yields "谢谢"
        let double = vec![0.05, 0.95, 0.95, 0.05, 0.05, 0.95];
        let r2 = ctc_beam_decode(&double, 3, 2, &dict, 2);
        assert_eq!(r2[0].text, "谢谢");
    }
}
