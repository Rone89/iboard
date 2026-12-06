//! 26 键全拼一到两个完整音节的亚像素触点纠错：
//! 当输入的字母恰好构成合法音节（例如想打 `hao`「好」或 `ni'hao`「你好」却按到了 `g` 键靠右边缘成了 `gao` / `ni'gao`），
//! 按每个按键在 `KeyGeometry` 上的真实落点筛选空间罚分不超过 `TouchTuning::show_penalty` 的邻键音节，
//! 查询完整词条并交给全拼双头纠错网络（`correction_gate::CorrectionNet`）统一排序与门控：
//! - 键心明确点击或信号不足时直接抑制；
//! - 字面破碎且手指明显偏靠邻键时将高置信纠错词提至首位并标记 `confident_correction = true`；
//! - 字面本身已是精确词典词或存在竞争歧义时保留字面首选，仅在次选位提供触点纠错候选。

use super::super::correction_gate::{
    CorrectionCandidateFeatures, CorrectionDecision, CorrectionNet,
};
use super::super::series::fold_reading;
use super::super::typo_edges::{priced_quanpin_variants, TYPO_KEY_BUDGET, TYPO_ROWS_PER_KEY};
use super::{matched_letters, QuanpinDictionary, TYPO_EDGE_TYPES};
use crate::pinyin::syllables::has_only_complete_pinyin_segments;
use crate::types::{CandidateSource, WordItem};

/// 2 音节整词相对「两单字硬拼」的凝聚度得分优势（对标词网格里的 `PHRASE_LENGTH_BONUS` 尺度）。
const SHORT_PHRASE_COHESION_ADVANTAGE: f64 = 10.0;

fn score(weight: i64) -> f64 {
    (weight.max(1) as f64).ln()
}

struct ScoredShortCandidate {
    word: WordItem,
    rank: f64,
    ranker_score: f64,
    features: CorrectionCandidateFeatures,
}

impl QuanpinDictionary {
    /// 对 1–2 个完整音节且携带全量按键触点的 26 键全拼查询，按亚像素触点偏移经双头纠错网络并入邻键纠错词条。
    pub(super) fn merge_short_touch_words(
        &mut self,
        candidates: &mut Vec<WordItem>,
        raw: &str,
        segments: &[String],
    ) {
        let types = self.current_autocorrect_types & TYPO_EDGE_TYPES;
        if types == 0
            || raw.contains('\'')
            || !matches!(segments.len(), 1 | 2)
            || !has_only_complete_pinyin_segments(segments)
            || self.key_touches.is_empty()
            || raw != self.touch_input
            || self.key_touches.len() != raw.len()
            || self.key_touches.iter().any(Option::is_none)
            || candidates.is_empty()
        {
            return;
        }
        let Some(geometry) = self.key_geometry.as_deref() else {
            return;
        };
        let segment_bytes: usize = segments.iter().map(String::len).sum();
        if segment_bytes != self.key_touches.len() {
            return;
        }

        let tuning = self.touch_tuning;
        let variants = priced_quanpin_variants(
            raw,
            segments,
            &self.key_touches,
            geometry,
            &tuning,
            &self.typo_profile,
            types,
        );
        // `(替换后规范键, 最小空间罚分, 个人纠错接受次数)`。
        let mut planned: Vec<(String, f64, i32)> = Vec::new();
        for (position, alternatives) in variants.iter().enumerate() {
            for variant in alternatives
                .iter()
                .filter(|v| v.penalty <= tuning.show_penalty)
            {
                let mut syllables = segments.to_vec();
                syllables[position] = variant.syllable.to_owned();
                let key = syllables.join("'");
                let accepted = self.typo_profile.accepted(&segments[position], variant.syllable);
                if let Some((_, penalty, old_accepted)) =
                    planned.iter_mut().find(|(old, _, _)| *old == key)
                {
                    if variant.penalty < *penalty {
                        *penalty = variant.penalty;
                    }
                    *old_accepted = (*old_accepted).max(accepted);
                } else {
                    planned.push((key, variant.penalty, accepted));
                }
            }
        }
        if planned.is_empty() {
            return;
        }
        planned.sort_by(|left, right| {
            left.1
                .total_cmp(&right.1)
                .then_with(|| left.0.cmp(&right.0))
        });
        planned.truncate(TYPO_KEY_BUDGET);

        let misses: Vec<String> = planned
            .iter()
            .filter(|(key, _, _)| self.typo_span_cache.get_ref(key).is_none())
            .map(|(key, _, _)| key.clone())
            .collect();
        if !misses.is_empty() {
            let mut rows = self
                .database
                .query_exact_keys_per_key(&misses, TYPO_ROWS_PER_KEY);
            for key in misses {
                let found = rows.remove(&key).unwrap_or_default();
                self.typo_span_cache.insert(key, found);
            }
        }

        let literal_key = segments.join("'");
        let literal_best = candidates
            .iter()
            .filter(|row| {
                row.source.is_dictionary()
                    && row.canonical_pinyin == literal_key
                    && row.corrected_from.is_empty()
            })
            .map(|row| score(row.weight))
            .reduce(f64::max);
        let has_literal_exact_phrase = literal_best.is_some();

        let (literal_single_chars, literal_word_count) = if has_literal_exact_phrase {
            (0usize, 1usize)
        } else if let Some(first) = candidates
            .first()
            .filter(|row| row.sentence_association && !row.sentence_words.is_empty())
        {
            let singles = first
                .sentence_words
                .iter()
                .filter(|w| w.chars().count() == 1)
                .count();
            (singles, first.sentence_words.len().max(1))
        } else {
            (segments.len(), segments.len())
        };

        let literal_log_weight = literal_best.unwrap_or_else(|| {
            candidates
                .iter()
                .filter(|row| row.source.is_dictionary() && row.corrected_from.is_empty())
                .map(|row| score(row.weight))
                .reduce(f64::max)
                .unwrap_or(8.0)
        });
        let cohesion_bonus = if !has_literal_exact_phrase && segments.len() >= 2 {
            SHORT_PHRASE_COHESION_ADVANTAGE
        } else {
            0.0
        };

        let net = CorrectionNet::default_quanpin();
        let folded_raw = fold_reading(raw);
        let mut corrected: Vec<ScoredShortCandidate> = Vec::new();
        for (key, penalty, accepted) in planned {
            let Some(rows) = self.typo_span_cache.get_ref(&key) else {
                continue;
            };
            for row in rows {
                let cand_ln = score(row.weight);
                let rank = cand_ln - penalty;
                if literal_best.is_some_and(|best| rank < best - tuning.show_margin)
                    || candidates.iter().enumerate().any(|(index, old)| {
                        old.word == row.value
                            && (index == 0 || matched_letters(&old.pinyin) >= raw.len())
                    })
                {
                    continue;
                }
                let features = CorrectionCandidateFeatures::from_raw(
                    cand_ln + cohesion_bonus - penalty,
                    literal_log_weight,
                    1,
                    segments.len(),
                    has_literal_exact_phrase,
                    literal_single_chars,
                    literal_word_count,
                    1,
                    true,
                    true,
                    penalty,
                    accepted,
                    literal_log_weight,
                    cand_ln,
                    true,
                );
                let ranker_score = net.score_candidate(&features);
                let mut word = WordItem::new(
                    &literal_key,
                    row.value.clone(),
                    row.weight,
                    CandidateSource::Database,
                    row.key.clone(),
                );
                word.corrected_from = folded_raw.clone().into();
                word.touch_supported = true;
                corrected.push(ScoredShortCandidate {
                    word,
                    rank,
                    ranker_score,
                    features,
                });
            }
        }
        if corrected.is_empty() {
            return;
        }
        corrected.sort_by(|left, right| {
            right
                .ranker_score
                .total_cmp(&left.ranker_score)
                .then_with(|| right.rank.total_cmp(&left.rank))
                .then_with(|| left.word.canonical_pinyin.cmp(&right.word.canonical_pinyin))
                .then_with(|| left.word.word.cmp(&right.word.word))
        });

        // 按词去重后再交给触发门控头，避免同一词的不同读法互相压低冠亚军分差。
        let mut deduped: Vec<ScoredShortCandidate> = Vec::with_capacity(corrected.len());
        for item in corrected {
            if deduped.iter().any(|old| old.word.word == item.word.word) {
                continue;
            }
            deduped.push(item);
        }

        let feature_batch: Vec<CorrectionCandidateFeatures> =
            deduped.iter().map(|item| item.features).collect();
        let Some(eval) = net.evaluate(&feature_batch) else {
            return;
        };
        if eval.decision == CorrectionDecision::Suppress {
            return;
        }

        let mut count = 0usize;
        let promoted_first = eval.decision == CorrectionDecision::PromoteToFirst;
        if promoted_first {
            let mut winner = deduped.remove(eval.winner_index);
            winner.word.confident_correction = true;
            winner.word.touch_supported = true;
            candidates.retain(|old| old.word != winner.word.word);
            candidates.insert(0, winner.word);
            count += 1;
        }

        // 若已将高置信纠错词提到第 0 位，字面原首选顺延在第 1 位；其余次优触点候选从其后开始安放。
        let protected_prefix = if promoted_first { 2 } else { 1 };
        for item in deduped {
            if count >= TYPO_ROWS_PER_KEY {
                break;
            }
            if candidates.iter().enumerate().any(|(index, old)| {
                old.word == item.word.word
                    && (index < protected_prefix || matched_letters(&old.pinyin) >= raw.len())
            }) {
                continue;
            }
            candidates.retain(|old| old.word != item.word.word);
            let at = candidates
                .iter()
                .enumerate()
                .skip(protected_prefix.min(candidates.len()))
                .find(|(_, old)| {
                    if !old.corrected_from.is_empty() {
                        return false;
                    }
                    matched_letters(&old.pinyin) < raw.len()
                        || (old.source.is_dictionary() && score(old.weight) < item.rank)
                })
                .map_or(candidates.len(), |(at, _)| at);
            candidates.insert(at, item.word);
            count += 1;
        }
    }
}

#[cfg(test)]
mod tests {
    use std::sync::Arc;

    use crate::quanpin::dictionary::QuanpinDictionary;
    use crate::quanpin::fixture::Fixture;
    use crate::touch::{KeyGeometry, TouchTuning};
    use crate::types::{autocorrect_type, FuzzyPinyinOptions};

    fn test_geometry() -> (Arc<KeyGeometry>, [[f32; 4]; 26]) {
        let rows: [&[u8]; 3] = [b"qwertyuiop", b"asdfghjkl", b"zxcvbnm"];
        let mut keys = [[0.0f32; 4]; 26];
        for (r, row) in rows.iter().enumerate() {
            let indent = match r {
                0 => 0.0,
                1 => 0.5,
                _ => 1.5,
            };
            for (c, &byte) in row.iter().enumerate() {
                keys[(byte - b'a') as usize] =
                    [(c as f32 + indent) * 36.0, r as f32 * 48.0, 30.0, 40.0];
            }
        }
        (
            Arc::new(KeyGeometry::new(1, &keys, None, &[]).unwrap()),
            keys,
        )
    }

    #[test]
    fn short_touch_words_merge_neighbor_word_only_when_touch_leans_toward_neighbor() {
        let fixture = Fixture::new();
        fixture
            .insert("ni", "你", 5000)
            .insert("gao", "高", 4000)
            .insert("hao", "好", 9000)
            .insert("ni'hao", "你好", 12000);
        let mut dict = QuanpinDictionary::new(&fixture.paths);
        let (geometry, keys) = test_geometry();
        let tuning = TouchTuning::default();
        let types = autocorrect_type::NEIGHBOR | autocorrect_type::TRANSPOSITION;

        let center = |b: u8| {
            let k = keys[(b - b'a') as usize];
            geometry.touch(b, k[0], k[1])
        };
        let g_rect = keys[(b'g' - b'a') as usize];
        let g_lean_h = geometry.touch(b'g', g_rect[0] + 13.5, g_rect[1]);

        // 1. 按在 `g` 键心输入 `nigao`：不应误把 `你好` 注入前排。
        dict.set_key_touches(
            &[center(b'n'), center(b'i'), center(b'g'), center(b'a'), center(b'o')],
            "nigao",
            Some(&geometry),
            tuning,
        );
        let centered_rows = dict.query("nigao", "ni'gao", types, FuzzyPinyinOptions::default());
        assert!(
            centered_rows.iter().all(|row| row.word != "你好"),
            "键心明确点击 g 时不应注入「你好」: {centered_rows:?}"
        );

        // 2. 按在 `g` 靠右边缘（偏向 `h`）输入 `nigao`：字面只能拆成单字「你」「高」，双头门控应将「你好」提至首位并标记 `confident_correction = true`。
        dict.set_key_touches(
            &[center(b'n'), center(b'i'), g_lean_h, center(b'a'), center(b'o')],
            "nigao",
            Some(&geometry),
            tuning,
        );
        let leaned_rows = dict.query("nigao", "ni'gao", types, FuzzyPinyinOptions::default());
        let nihao = leaned_rows
            .iter()
            .find(|row| row.word == "你好")
            .expect("落点偏向 h 时应并入「你好」");
        assert!(nihao.touch_supported);
        assert!(
            nihao.confident_correction,
            "高置信短词触点误触应标记 confident_correction: {leaned_rows:?}"
        );
        assert_eq!(nihao.corrected_from.as_str(), "nigao");
        let nihao_pos = leaned_rows.iter().position(|row| row.word == "你好").unwrap();
        let prefix_pos = leaned_rows.iter().position(|row| row.word == "你").unwrap();
        assert_eq!(nihao_pos, 0, "高置信触点纠错「你好」应升至第 0 位: {leaned_rows:?}");
        assert!(
            nihao_pos < prefix_pos,
            "完整触点纠错词「你好」({nihao_pos})应排在单字前缀「你」({prefix_pos})前面"
        );
        assert!(
            leaned_rows[1..].iter().all(|row| !row.confident_correction),
            "仅第 0 位可携带 confident_correction"
        );
    }

    #[test]
    fn exact_literal_phrase_is_protected_from_mild_edge_lean() {
        let fixture = Fixture::new();
        fixture
            .insert("ni", "你", 5000)
            .insert("gao", "高", 4000)
            .insert("hao", "好", 9000)
            .insert("ni'gao", "拟稿", 10000)
            .insert("ni'hao", "你好", 12000);
        let mut dict = QuanpinDictionary::new(&fixture.paths);
        let (geometry, keys) = test_geometry();
        let tuning = TouchTuning::default();
        let types = autocorrect_type::NEIGHBOR | autocorrect_type::TRANSPOSITION;

        let center = |b: u8| {
            let k = keys[(b - b'a') as usize];
            geometry.touch(b, k[0], k[1])
        };
        let g_rect = keys[(b'g' - b'a') as usize];
        // 轻度偏向 `h`：落点在 `g` 右侧 9pt（尚未贴近边界）。
        let g_mild_lean_h = geometry.touch(b'g', g_rect[0] + 9.0, g_rect[1]);

        dict.set_key_touches(
            &[
                center(b'n'),
                center(b'i'),
                g_mild_lean_h,
                center(b'a'),
                center(b'o'),
            ],
            "nigao",
            Some(&geometry),
            tuning,
        );
        let rows = dict.query("nigao", "ni'gao", types, FuzzyPinyinOptions::default());
        assert_eq!(
            rows[0].word.as_str(),
            "拟稿",
            "字面命中高频精确词典词时，轻度偏移不得覆盖首位: {rows:?}"
        );
        assert!(!rows[0].confident_correction);
    }

    #[test]
    fn three_syllable_touch_typo_promotes_when_edge_leaned_and_suppresses_when_centered() {
        let fixture = Fixture::new();
        fixture
            .insert("ni", "你", 5000)
            .insert("gao", "高", 4000)
            .insert("hao", "好", 9000)
            .insert("ma", "吗", 8000)
            .insert("ni'hao", "你好", 15000)
            .insert("ni'hao'ma", "你好吗", 18000);
        let mut dict = QuanpinDictionary::new(&fixture.paths);
        let (geometry, keys) = test_geometry();
        let tuning = TouchTuning::default();
        let types = autocorrect_type::NEIGHBOR | autocorrect_type::TRANSPOSITION;

        let center = |b: u8| {
            let k = keys[(b - b'a') as usize];
            geometry.touch(b, k[0], k[1])
        };
        let g_rect = keys[(b'g' - b'a') as usize];
        let g_lean_h = geometry.touch(b'g', g_rect[0] + 13.5, g_rect[1]);

        // 1. 键心点击 `nigaoma`：双头门控应抑制纠错噪声，首位保留字面整句。
        dict.set_key_touches(
            &[
                center(b'n'),
                center(b'i'),
                center(b'g'),
                center(b'a'),
                center(b'o'),
                center(b'm'),
                center(b'a'),
            ],
            "nigaoma",
            Some(&geometry),
            tuning,
        );
        let centered = dict.query("nigaoma", "ni'gao'ma", types, FuzzyPinyinOptions::default());
        assert_ne!(
            centered[0].word.as_str(),
            "你好吗",
            "键心点击时不应将纠错整句提到首位: {centered:?}"
        );
        assert!(centered.iter().all(|row| !row.confident_correction));

        // 2. `g` 落点明显偏向 `h`：字面「你高吗」破碎，双头门控应将「你好吗」提至首位并标记 `confident_correction = true`。
        dict.set_key_touches(
            &[
                center(b'n'),
                center(b'i'),
                g_lean_h,
                center(b'a'),
                center(b'o'),
                center(b'm'),
                center(b'a'),
            ],
            "nigaoma",
            Some(&geometry),
            tuning,
        );
        let leaned = dict.query("nigaoma", "ni'gao'ma", types, FuzzyPinyinOptions::default());
        assert_eq!(
            leaned[0].word.as_str(),
            "你好吗",
            "边缘误触且字面破碎时，双头门控应将「你好吗」提至首位: {leaned:?}"
        );
        assert!(leaned[0].confident_correction && leaned[0].touch_supported);
        assert!(leaned[1..].iter().all(|row| !row.confident_correction));
    }

    #[test]
    fn centered_tap_on_lue_keeps_canonical_lve_at_first_and_uses_u_geometry() {
        let fixture = Fixture::new();
        fixture
            .insert("lve", "略", 165_323)
            .insert("lve", "掠", 5_384)
            .insert("lie", "列", 154_792)
            .insert("lu", "路", 200_000)
            .insert("e", "额", 80_000);
        let mut dict = QuanpinDictionary::new(&fixture.paths);
        let (geometry, keys) = test_geometry();
        let tuning = TouchTuning::default();
        let types = autocorrect_type::NEIGHBOR
            | autocorrect_type::TRANSPOSITION
            | autocorrect_type::MISSING_OR_EXTRA;

        let center = |b: u8| {
            let k = keys[(b - b'a') as usize];
            geometry.touch(b, k[0], k[1])
        };
        // 键心点击 `lue`：必须保持「略」为第 0 位，不能因为 `lue -> lve` 规范化误注入「列」。
        dict.set_key_touches(
            &[center(b'l'), center(b'u'), center(b'e')],
            "lue",
            Some(&geometry),
            tuning,
        );
        let centered = dict.query("lue", "", types, FuzzyPinyinOptions::default());
        assert_eq!(centered[0].word.as_str(), "略", "{centered:?}");
        assert!(
            centered.iter().all(|row| row.word != "列"),
            "键心点击 lue 时不应把「列」注入候选: {centered:?}"
        );
    }
}
