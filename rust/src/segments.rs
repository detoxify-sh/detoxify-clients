//! How a text too long for one request is cut into the segments it is sent in.
//!
//! The API counts a text in UTF-16 code units, and every client cuts at the same places, so
//! lengths here are counted in those units (`char::len_utf16`), not in bytes or `char`s. Cuts
//! are made between `char`s, so a segment is always valid UTF-8 and no character is parted.

use crate::{AnalyzeResult, Scores};

/// The longest text the API takes in one request when no model is named, in UTF-16 code
/// units: a `char` above U+FFFF counts 2, any other 1. For most text that is its number of
/// `char`s, not its `len()` in bytes.
pub const MAX_TEXT_LENGTH: usize = 12_000;

/// The longest text each model takes, by its name. A model that costs more to run takes less
/// at once.
pub const MAX_TEXT_LENGTHS: &[(&str, usize)] = &[
    ("original", MAX_TEXT_LENGTH),
    ("unbiased", 2_000),
    ("multilingual", 12_000),
    ("textdetox", 1_500),
    ("granite", 12_000),
];

/// Where a text for this model is split: its own limit, or the default's for one unknown here.
pub(crate) fn max_text_length_of(model: Option<&str>) -> usize {
    MAX_TEXT_LENGTHS
        .iter()
        .find(|(name, _)| Some(*name) == model)
        .map_or(MAX_TEXT_LENGTH, |&(_, limit)| limit)
}

fn is_space(character: char) -> bool {
    matches!(character, ' ' | '\t' | '\n' | '\r')
}

/// A text as the segments it is sent in: itself when it is no longer than `limit`, otherwise
/// pieces of at most `limit`, each cut after a sentence where one ends in reach, else after
/// a word, else at the limit. Pieces that are only whitespace are left out.
pub(crate) fn segments_of(text: &str, limit: usize) -> Vec<&str> {
    // A text has at least as many bytes as UTF-16 code units, so most need no counting.
    if text.len() <= limit {
        return vec![text];
    }
    let mut remaining = text.encode_utf16().count();

    if remaining <= limit {
        return vec![text];
    }
    let mut segments = Vec::new();
    let mut start = 0;

    while remaining > limit {
        let (cut, units) = cut_of(&text[start..], limit);

        segments.push(&text[start..start + cut]);
        start += cut;
        remaining -= units;
    }
    segments.push(&text[start..]);
    segments.retain(|segment| !segment.chars().all(is_space));

    // A text that is all whitespace is sent as it is, for the API to refuse.
    if segments.is_empty() {
        segments.push(text);
    }
    segments
}

/// Where the first segment of `rest` (which is longer than `limit`) ends: the best place to
/// cut within `limit`, as a byte offset, and how many UTF-16 code units come before it.
fn cut_of(rest: &str, limit: usize) -> (usize, usize) {
    let mut units = 0;
    let mut after_sentence = None;
    let mut after_space = None;
    let mut ends_sentence = false;

    for (at, character) in rest.char_indices() {
        // After the last sentence that fits. The whitespace that ends it need not fit.
        if ends_sentence && is_space(character) {
            after_sentence = Some((at, units));
        }
        let width = character.len_utf16();

        if units + width > limit {
            return after_sentence
                // Failing that, after the last word that fits.
                .or(after_space)
                // Failing that, at the limit: here, the last place between two characters
                // that is within it. A character wider than the limit itself is sent whole
                // rather than never.
                .unwrap_or(if at == 0 {
                    (character.len_utf8(), width)
                } else {
                    (at, units)
                });
        }
        units += width;
        if is_space(character) {
            after_space = Some((at + character.len_utf8(), units));
        }
        ends_sentence = matches!(character, '.' | '!' | '?');
    }

    (rest.len(), units)
}

/// The segments' results as one: the first one's model and, for each score it has, the
/// highest among those that have it, since a text is as toxic as its worst part.
pub(crate) fn worst_of(results: Vec<AnalyzeResult>) -> AnalyzeResult {
    let mut results = results.into_iter();
    let mut worst = results
        .next()
        .expect("a text is sent as at least one segment");

    for AnalyzeResult { scores, .. } in results {
        let Scores {
            toxicity,
            severe_toxicity,
            obscene,
            threat,
            insult,
            identity_attack,
            sexual_explicit,
        } = &mut worst.scores;

        *toxicity = toxicity.max(scores.toxicity);
        *severe_toxicity = higher(*severe_toxicity, scores.severe_toxicity);
        *obscene = higher(*obscene, scores.obscene);
        *threat = higher(*threat, scores.threat);
        *insult = higher(*insult, scores.insult);
        *identity_attack = higher(*identity_attack, scores.identity_attack);
        *sexual_explicit = higher(*sexual_explicit, scores.sexual_explicit);
    }

    worst
}

/// The higher of two segments' scores. Only the scores the model has: one the first segment
/// lacks stays absent, and a segment without one changes nothing.
fn higher(worst: Option<f64>, score: Option<f64>) -> Option<f64> {
    worst.map(|worst| score.map_or(worst, |score| worst.max(score)))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn units(text: &str) -> usize {
        text.encode_utf16().count()
    }

    #[test]
    fn leaves_a_text_that_fits_alone_whatever_is_in_it() {
        let longest = "a".repeat(MAX_TEXT_LENGTH);
        // 12,000 code units, but 24,000 bytes: it is the units that count.
        let accented = "é".repeat(MAX_TEXT_LENGTH);
        let emoji = "😀".repeat(MAX_TEXT_LENGTH / 2);

        for text in ["", "hi", "   ", &longest, &accented, &emoji] {
            assert_eq!(segments_of(text, MAX_TEXT_LENGTH), [text]);
        }
    }

    #[test]
    fn cuts_after_the_last_sentence_that_fits_then_the_last_word_then_at_the_limit() {
        assert_eq!(
            segments_of("One two. Three four! Five six? Seven", 12),
            ["One two.", " Three four!", " Five six?", " Seven"]
        );
        assert_eq!(
            segments_of("alpha beta gamma delta", 12),
            ["alpha beta ", "gamma delta"]
        );
        assert_eq!(segments_of("abcdefghij", 4), ["abcd", "efgh", "ij"]);
    }

    #[test]
    fn does_not_take_a_full_stop_inside_a_word_or_number_for_a_sentences_end() {
        assert_eq!(
            segments_of("v1.2.3 costs 4.50 today ok", 16),
            ["v1.2.3 costs ", "4.50 today ok"]
        );
    }

    #[test]
    fn never_parts_the_two_halves_of_one_character() {
        let text = format!("a{}", "😀".repeat(5));

        assert_eq!(segments_of(&text, 4), ["a😀", "😀😀", "😀😀"]);
    }

    #[test]
    fn counts_utf16_code_units_not_bytes_or_chars() {
        // Each é is 2 bytes and 1 unit; each 😀 is 4 bytes, 1 char and 2 units.
        assert_eq!(segments_of("éééééééééé", 4), ["éééé", "éééé", "éé"]);
        assert_eq!(segments_of("😀😀😀😀😀", 4), ["😀😀", "😀😀", "😀"]);
        assert_eq!(segments_of("éé. 😀😀 éé", 6), ["éé.", " 😀😀 ", "éé"]);
    }

    #[test]
    fn leaves_out_segments_that_are_only_whitespace_and_sends_an_all_blank_text_whole() {
        let trailing = format!("word {}", " ".repeat(10));
        let blank = " \n\t ".repeat(4);

        assert_eq!(segments_of(&trailing, 5), ["word "]);
        assert_eq!(segments_of(&blank, 5), [blank.as_str()]);
    }

    #[test]
    fn loses_nothing_but_blank_segments() {
        let text = "The quick brown fox. Jumps over! The lazy dog? ".repeat(2_000);
        let segments = segments_of(&text, MAX_TEXT_LENGTH);

        assert_eq!(segments.concat(), text);
        assert!(
            segments
                .iter()
                .all(|segment| units(segment) <= MAX_TEXT_LENGTH)
        );
    }

    #[test]
    fn each_model_has_its_own_limit_and_one_unknown_here_has_the_defaults() {
        assert_eq!(max_text_length_of(None), MAX_TEXT_LENGTH);
        assert_eq!(max_text_length_of(Some("original")), MAX_TEXT_LENGTH);
        assert_eq!(max_text_length_of(Some("unbiased")), 2_000);
        assert_eq!(max_text_length_of(Some("textdetox")), 1_500);
        assert_eq!(max_text_length_of(Some("a-later-model")), MAX_TEXT_LENGTH);
    }

    #[test]
    fn the_worst_of_segments_has_only_the_scores_the_first_has() {
        let result = |toxicity, insult, threat| AnalyzeResult {
            model: "a-later-model".to_string(),
            scores: Scores {
                toxicity,
                severe_toxicity: None,
                obscene: None,
                threat,
                insult,
                identity_attack: None,
                sexual_explicit: None,
            },
        };
        let worst = worst_of(vec![
            result(0.2, Some(0.5), None),
            result(0.9, None, Some(0.8)),
            result(0.1, Some(0.7), None),
        ]);

        assert_eq!(worst, result(0.9, Some(0.7), None));
    }

    #[test]
    fn a_character_wider_than_the_limit_is_still_sent() {
        assert_eq!(segments_of("😀😀", 1), ["😀", "😀"]);
    }
}
