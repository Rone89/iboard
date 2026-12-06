//! 常见英文缩略的字母手势与显示词形；仅供混合滑行，不改普通英文词库。

use super::*;

/// 手写的常见形式：`(手势字母, 显示词形, 基础词, 是否无歧义缩略)`。
/// 无歧义缩略（非日常独立实词，如 `dont`/`didnt`/`youre`/`thats`/`im`）使用更公平的先验并自动替换裸拼写；
/// 与日常实词同形者（`were`/`well`/`wed`/`hell`/`hed`/`shell`/`shed`/`ill`/`id`/`its`）保持保守折扣，避免劫持原词。
const FORMS: &[(&str, &str, &str, bool)] = &[
    ("dont", "don't", "do", true),
    ("doesnt", "doesn't", "does", true),
    ("didnt", "didn't", "did", true),
    ("cant", "can't", "can", true),
    ("couldnt", "couldn't", "could", true),
    ("wont", "won't", "will", true),
    ("wouldnt", "wouldn't", "would", true),
    ("shouldnt", "shouldn't", "should", true),
    ("isnt", "isn't", "is", true),
    ("arent", "aren't", "are", true),
    ("wasnt", "wasn't", "was", true),
    ("werent", "weren't", "were", true),
    ("havent", "haven't", "have", true),
    ("hasnt", "hasn't", "has", true),
    ("hadnt", "hadn't", "had", true),
    ("mustnt", "mustn't", "must", true),
    // 随包词库没有单字母 I，用同人称 me 的频度作有折扣的代用先验。
    ("im", "I'm", "me", true),
    ("ill", "I'll", "me", false),
    ("ive", "I've", "me", true),
    ("id", "I'd", "me", false),
    ("youre", "you're", "you", true),
    ("youll", "you'll", "you", true),
    ("youve", "you've", "you", true),
    ("youd", "you'd", "you", true),
    ("were", "we're", "we", false),
    ("well", "we'll", "we", false),
    ("weve", "we've", "we", true),
    ("wed", "we'd", "we", false),
    ("theyre", "they're", "they", true),
    ("theyll", "they'll", "they", true),
    ("theyve", "they've", "they", true),
    ("theyd", "they'd", "they", true),
    ("hes", "he's", "he", true),
    ("hell", "he'll", "he", false),
    ("hed", "he'd", "he", false),
    ("shes", "she's", "she", true),
    ("shell", "she'll", "she", false),
    ("shed", "she'd", "she", false),
    ("its", "it's", "it", false),
    ("itll", "it'll", "it", true),
    ("thats", "that's", "that", true),
    ("theres", "there's", "there", true),
    ("whats", "what's", "what", true),
    ("whos", "who's", "who", true),
    ("wheres", "where's", "where", true),
    ("hows", "how's", "how", true),
    ("lets", "let's", "let", true),
];

pub(super) fn append(
    matcher: &GlideMatcher,
    mode: GlideDecodeMode,
    mut base_weight: impl FnMut(&str) -> Option<i64>,
    rows: &mut Vec<(String, WordItem, f32)>,
) {
    for &(letters, display, base, unambiguous) in FORMS {
        let Some(cost) = matcher.score_english_dual(letters, mode) else {
            continue;
        };
        let Some(weight) = base_weight(base) else {
            continue;
        };
        let divisor = if unambiguous { 4 } else { 16 };
        let scaled_weight = (weight.max(divisor) / divisor).max(1);
        if unambiguous {
            // 若英文词库本身带有无撇号裸拼写（如 `dont`、`im`、`thats`），就地升级为标准缩略词形，避免压过 `don't`。
            if let Some((_, existing_row, existing_cost)) = rows
                .iter_mut()
                .find(|(w, row, _)| w.eq_ignore_ascii_case(letters) && row.word.eq_ignore_ascii_case(letters))
            {
                existing_row.word = display.into();
                existing_row.weight = existing_row.weight.max(scaled_weight);
                *existing_cost = existing_cost.min(cost);
                continue;
            }
        }
        let row = WordItem::new(
            letters,
            display,
            scaled_weight,
            CandidateSource::EnglishDictionary,
            "",
        );
        rows.push((letters.to_owned(), row, cost));
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::pinyin::glide::{GlideKeyboard, GlidePoint};

    fn qwerty_keyboard() -> GlideKeyboard {
        let mut centers = [(0.0f32, 0.0f32); 26];
        for (row, (letters, offset)) in [
            (b"qwertyuiop".as_slice(), 0.0f32),
            (b"asdfghjkl".as_slice(), 0.5f32),
            (b"zxcvbnm".as_slice(), 1.5f32),
        ]
        .into_iter()
        .enumerate()
        {
            for (col, &b) in letters.iter().enumerate() {
                centers[usize::from(b - b'a')] = ((col as f32 + offset) * 40.0 + 20.0, row as f32 * 50.0 + 25.0);
            }
        }
        GlideKeyboard {
            centers,
            key_width: 38.0,
            key_height: 46.0,
            semicolon: None,
            landscape: false,
            posture: crate::pinyin::glide::GlidePosture::Portrait,
        }
    }

    fn stroke_word(kb: &GlideKeyboard, word: &str) -> Vec<GlidePoint> {
        let mut pts = Vec::new();
        let bytes: Vec<u8> = word.bytes().collect();
        let mut t = 0u32;
        for pair in bytes.windows(2) {
            let a = kb.centers[usize::from(pair[0] - b'a')];
            let b = kb.centers[usize::from(pair[1] - b'a')];
            for step in 0..=6 {
                let frac = step as f32 / 6.0;
                pts.push(GlidePoint {
                    x: a.0 + (b.0 - a.0) * frac,
                    y: a.1 + (b.1 - a.1) * frac,
                    time_ms: Some(t),
                });
                t += 12;
            }
        }
        pts
    }

    #[test]
    fn unambiguous_contractions_upgrade_bare_spellings_while_ambiguous_words_stay_safe() {
        let kb = qwerty_keyboard();
        let pts = stroke_word(&kb, "dont");
        let matcher = GlideMatcher::new(&kb, &pts).unwrap();
        let mut rows = vec![(
            "dont".to_owned(),
            WordItem::new("dont", "dont", 500, CandidateSource::EnglishDictionary, ""),
            0.25,
        )];
        append(&matcher, GlideDecodeMode::Final, |base| (base == "do").then_some(80_000), &mut rows);
        assert!(
            rows.iter().any(|(_, r, _)| r.word.as_ref() == "don't"),
            "无歧义缩略词 dont 应升级为 don't"
        );
        assert!(
            !rows.iter().any(|(_, r, _)| r.word.as_ref() == "dont"),
            "不应再保留裸拼写 dont 压过 don't"
        );

        // 与常见实词同形的 `were` 不得覆盖原词 `were`。
        let pts_were = stroke_word(&kb, "were");
        let matcher_were = GlideMatcher::new(&kb, &pts_were).unwrap();
        let mut rows_were = vec![(
            "were".to_owned(),
            WordItem::new("were", "were", 60_000, CandidateSource::EnglishDictionary, ""),
            0.2,
        )];
        append(&matcher_were, GlideDecodeMode::Final, |base| (base == "we").then_some(80_000), &mut rows_were);
        assert!(rows_were.iter().any(|(_, r, _)| r.word.as_ref() == "were"));
        assert!(rows_were.iter().any(|(_, r, _)| r.word.as_ref() == "we're"));
    }

    #[test]
    fn trailing_english_context_words_extracts_last_two_words_with_apostrophes() {
        assert_eq!(
            InputSession::trailing_english_context_words("Hello, thank you "),
            (Some("thank"), Some("you"))
        );
        assert_eq!(
            InputSession::trailing_english_context_words("I don't "),
            (Some("I"), Some("don't"))
        );
        assert_eq!(
            InputSession::trailing_english_context_words("中文 thank "),
            (None, Some("thank"))
        );
        assert_eq!(InputSession::trailing_english_context_words("纯中文"), (None, None));
    }
}
