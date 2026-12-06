//! 26 键全拼跨音节边界相邻字母倒序纠错（如 `nhiao -> ni'hao`、`wmoen -> wo'men`、`shemne -> shen'me`）。
//!
//! 原有 `autocorrect.rs` 与 `typo_edges.rs` 均按「单个音节内一次编辑」建表，快打时跨越两个音节交界处的
//! 相邻字母倒序（首音节韵母与次音节声母互换）无法落入单音节纠错表。本模块仅在原始全拼缺少未纠错的
//! 精确词典整词命中时触发，枚举相邻字节对调后可完整切分为多音节合法全拼的读音键，经单次批量索引点查
//! 温和补充高置信整词候选，对正常有效拼写零额外开销、零干扰。

use std::collections::HashSet;

use crate::dictionary::pinyin::PinyinDatabase;
use crate::pinyin::segment::cut_one_piece_min_segments;
use crate::pinyin::syllables::normalized_syllable;
use crate::text::is_all_han;
use crate::types::{autocorrect_type, CandidateSource, SchemeType, SharedString, WordItem};
use crate::user_dictionary::typo_profile::PersonalTypoProfile;

/// 参与跨音节倒序试探的输入长度范围（至少 2 个音节，至多常规 4–5 字短语）。
const MIN_INPUT_LEN: usize = 4;
const MAX_INPUT_LEN: usize = 16;
/// 单次批量查询的最多候选全拼键数。
const MAX_SWAPPED_KEYS: usize = 12;
/// 最多插入的跨音节倒序纠错候选条数。
const MAX_INSERTED_CANDIDATES: usize = 2;
/// 原输入完全没有全覆盖候选时接受的最低词频。
const MIN_WEIGHT_WHEN_UNCOVERED: i64 = 5_000;
/// 原输入已有拼句（无精确词库整词）时插入次位/首位所需的最低词频。
const MIN_WEIGHT_WHEN_GENERATED_ONLY: i64 = 100_000;
/// 原输入已有全覆盖拼句时，整词要压过它坐上首位所需的最低词频。
const MIN_WEIGHT_TO_LEAD_GENERATED: i64 = 200_000;
/// 标记为高置信纠错（`confident_correction`）的最低词频。
const CONFIDENT_WEIGHT: i64 = 50_000;

/// 枚举 `raw` 相邻两字节互换后，能按纯完整音节（`intact_only = true`）切分为 2 个及以上音节的规范全拼键。
pub(crate) fn cross_syllable_transposition_keys(raw: &str) -> Vec<String> {
    if !(MIN_INPUT_LEN..=MAX_INPUT_LEN).contains(&raw.len())
        || !raw.bytes().all(|b| b.is_ascii_lowercase())
    {
        return Vec::new();
    }
    let bytes = raw.as_bytes();
    // 原串本身已能直接切出完整多音节串时记录一份，跳过与原切分完全相同的键。
    let literal_cut = cut_one_piece_min_segments(raw, true);
    let literal_key = if literal_cut.len() >= 2 {
        Some(
            literal_cut
                .iter()
                .map(|s| normalized_syllable(s))
                .collect::<Vec<_>>()
                .join("'"),
        )
    } else {
        None
    };

    let mut keys = Vec::new();
    let mut seen = HashSet::new();
    let mut buf = bytes.to_vec();
    for i in 0..bytes.len().saturating_sub(1) {
        if bytes[i] == bytes[i + 1] {
            continue;
        }
        buf.copy_from_slice(bytes);
        buf.swap(i, i + 1);
        let Ok(swapped) = std::str::from_utf8(&buf) else {
            continue;
        };
        let segments = cut_one_piece_min_segments(swapped, true);
        if segments.len() < 2 {
            continue;
        }
        let key = segments
            .iter()
            .map(|s| normalized_syllable(s))
            .collect::<Vec<_>>()
            .join("'");
        if literal_key.as_deref() == Some(key.as_str()) {
            continue;
        }
        if seen.insert(key.clone()) {
            keys.push(key);
            if keys.len() >= MAX_SWAPPED_KEYS {
                break;
            }
        }
    }
    keys
}

/// 当 26 键全拼缺少未纠错的精确词典整词命中时，补充跨音节边界相邻字母倒序的高置信整词。
pub(super) fn merge_cross_syllable_transpositions(
    database: &PinyinDatabase,
    typo_profile: &PersonalTypoProfile,
    raw: &str,
    segmentation: &str,
    autocorrect_types: u32,
    result: &mut Vec<WordItem>,
) {
    if autocorrect_types & autocorrect_type::TRANSPOSITION == 0
        || !segmentation.is_empty()
        || !(MIN_INPUT_LEN..=MAX_INPUT_LEN).contains(&raw.len())
        || !raw.bytes().all(|b| b.is_ascii_lowercase())
        || typo_profile.suppressed(raw)
    {
        return;
    }

    // 正常合法全拼（已有未纠错、非模糊的精确全覆盖词典整词）零查询直通。
    let has_literal_exact_dict_word = result.iter().any(|item| {
        item.source.is_dictionary()
            && !item.fuzzy
            && item.corrected_from.is_empty()
            && item.pinyin.bytes().filter(|&b| b != b'\'').count() == raw.len()
    });
    if has_literal_exact_dict_word {
        return;
    }

    // 已有其他高置信纠错整词（例如单音节内纠错已把正确词放到首位）时不再干扰。
    let has_existing_full_correction = result.iter().any(|item| {
        !item.corrected_from.is_empty()
            && item.source.is_dictionary()
            && item.pinyin.bytes().filter(|&b| b != b'\'').count() == raw.len()
    });
    if has_existing_full_correction {
        return;
    }

    let keys = cross_syllable_transposition_keys(raw);
    if keys.is_empty() {
        return;
    }

    let has_full_coverage_candidate = result
        .iter()
        .any(|item| item.pinyin.bytes().filter(|&b| b != b'\'').count() == raw.len());
    let min_weight = if has_full_coverage_candidate {
        MIN_WEIGHT_WHEN_GENERATED_ONLY
    } else {
        MIN_WEIGHT_WHEN_UNCOVERED
    };

    let fetched = database.query_exact_keys_per_key(&keys, 3);
    let offensive = database.offensive_words();
    let mut ranked: Vec<(String, String, i64)> = Vec::new();
    for key in &keys {
        let Some(rows) = fetched.get(key) else {
            continue;
        };
        for row in rows {
            if row.weight < min_weight
                || !is_all_han(&row.value)
                || offensive.is_offensive(&row.value)
                || result.iter().any(|existing| existing.word == row.value)
                || ranked.iter().any(|(w, _, _)| w == &row.value)
            {
                continue;
            }
            ranked.push((row.value.clone(), key.clone(), row.weight));
        }
    }
    if ranked.is_empty() {
        return;
    }
    ranked.sort_by(|a, b| b.2.cmp(&a.2).then_with(|| a.0.cmp(&b.0)));
    ranked.truncate(MAX_INSERTED_CANDIDATES);

    let insert_at = if !has_full_coverage_candidate || ranked[0].2 >= MIN_WEIGHT_TO_LEAD_GENERATED {
        0
    } else {
        1.min(result.len())
    };
    let confident = !has_full_coverage_candidate && ranked[0].2 >= CONFIDENT_WEIGHT;
    let items: Vec<WordItem> = ranked
        .into_iter()
        .enumerate()
        .map(|(idx, (word, canonical, weight))| {
            let mut item = WordItem::new(
                raw,
                &word,
                weight,
                CandidateSource::Database,
                &canonical,
            );
            item.scheme = SchemeType::Quanpin;
            item.corrected_from = SharedString::from(raw);
            item.confident_correction = idx == 0 && confident;
            item
        })
        .collect();
    result.splice(insert_at..insert_at, items);
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::quanpin::fixture::Fixture;
    use crate::quanpin::QuanpinDictionary;
    use crate::types::FuzzyPinyinOptions;

    #[test]
    fn generates_cross_syllable_transposition_keys_for_common_slips() {
        assert!(cross_syllable_transposition_keys("nhiao").contains(&"ni'hao".to_owned()));
        assert!(cross_syllable_transposition_keys("wmoen").contains(&"wo'men".to_owned()));
        assert!(cross_syllable_transposition_keys("shemne").contains(&"shen'me".to_owned()));
        assert!(cross_syllable_transposition_keys("xeixie").contains(&"xie'xie".to_owned()));
        assert!(cross_syllable_transposition_keys("jnitian").contains(&"jin'tian".to_owned()));
        assert!(cross_syllable_transposition_keys("kyei").contains(&"ke'yi".to_owned()));
    }

    #[test]
    fn rescues_cross_syllable_transpositions_without_affecting_literal_words() {
        let fixture = Fixture::new();
        fixture
            .insert("ni'hao", "你好", 500_000)
            .insert("wo'men", "我们", 600_000)
            .insert("shen'me", "什么", 700_000);
        let mut dict = QuanpinDictionary::new(&fixture.paths);
        let mask = autocorrect_type::TRANSPOSITION;

        for (slip, expected) in [("nhiao", "你好"), ("wmoen", "我们"), ("shemne", "什么")] {
            let rows = dict.query(slip, "", mask, FuzzyPinyinOptions::default());
            assert_eq!(
                rows.first().map(|r| r.word.as_ref()),
                Some(expected),
                "跨音节倒序 {slip} 应命中首位 {expected}，实际: {:?}",
                rows.iter().take(4).map(|r| r.word.as_ref()).collect::<Vec<_>>()
            );
            assert_eq!(rows[0].corrected_from.as_ref(), slip);
        }

        // 正常有效全拼不受影响。
        let normal = dict.query("nihao", "", mask, FuzzyPinyinOptions::default());
        assert_eq!(normal.first().map(|r| r.word.as_ref()), Some("你好"));
        assert!(normal[0].corrected_from.is_empty());

        // 关闭乱序纠错掩码时静默不触发。
        let disabled = dict.query("nhiao", "", 0, FuzzyPinyinOptions::default());
        assert!(!disabled.iter().any(|r| r.word.as_ref() == "你好"));
    }
}
