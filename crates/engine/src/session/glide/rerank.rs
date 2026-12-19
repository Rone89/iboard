//! 26 键滑行跨拼音汉字候选联合重排。
//!
//! 传统单读音路径先锁死唯一 `best.letters` 再把次优读音机械插到第 2 位后，导致：
//! 1. 读音微差时正确汉字无法越过主读音夺回首选；
//! 2. 有前文或个人语境时，次选读音或次选同音词（如「给手机充电，换个……」下的「电池」vs「点此」）无法按词级语境统一竞争。
//!
//! 本模块对前若干条相近拼音的完整覆盖汉字候选保留来源读音、读音代价差、词内词频落差、词级语境分与个人滑行词频，
//! 同一汉字去重取最优证据后联合排序，并在胜出候选来自次优读音时返回该读音供会话同步切换组字。

use std::collections::HashMap;

use crate::glide_lm::{score_neural_penalties, GlideLmBackend};
use crate::types::{CandidateSource, WordItem};

/// 参与跨拼音联合重排的最多读音条数（与 GlideBeam 默认输出 5 条对齐，避免扩搜拖慢或引入尾部噪音）。
pub(super) const MAX_RERANK_READINGS: usize = 5;
/// 参与联合重排的读音相对最优读音的最大代价窗口。
pub(super) const RERANK_COST_MARGIN: f32 = 5.5;
/// 主读音参与联合竞争的头部同音词条数（尾部其余同音词仍会原样追加在候选表后，保证翻页深度不丢）。
pub(super) const PRIMARY_POOL_DEPTH: usize = 8;
/// 次优读音参与联合竞争的头部同音词条数。
pub(super) const SECONDARY_POOL_DEPTH: usize = 4;
/// 单笔 26 键神经 PMI 消歧的读音代价差护栏与联合分竞争窗口。
const NEURAL_READING_DELTA_GUARD: f32 = 2.60;
const NEURAL_JOINT_SCORE_WINDOW: f32 = 4.20;

/// 一条拼音读音及其查询到的完整覆盖中文候选列表。
pub(super) struct ReadingCandidateBatch {
    pub reading: String,
    /// 该读音在 `rank_by_dictionary_with_options` 后的总代价（越小越好）。
    pub reading_cost: f32,
    /// 该读音的完整覆盖中文候选（已按引擎词典/调频/固定位排好序）。
    pub rows: Vec<WordItem>,
}

/// 单条候选的联合重排评分分解（便于单测断言与离线诊断）。
#[derive(Debug, Clone)]
#[allow(dead_code)]
pub(super) struct ScoredCandidateEntry {
    pub row: WordItem,
    pub source_reading: String,
    pub reading_delta: f32,
    pub within_freq_drop: f32,
    pub within_rank_penalty: f32,
    pub context_gain: f32,
    pub personal_bonus: f32,
    pub joint_cost: f32,
    pub is_primary_reading: bool,
}

/// 跨拼音联合重排结果。
pub(super) struct CrossPinyinRerankOutcome {
    /// 胜出首选候选所属的读音（可能不同于原 `ranked[0]`，调用方据此同步组字文本）。
    pub chosen_reading: String,
    /// 联合去重排序后的候选列表（尾部已补全 `chosen_reading` 剩余同音词）。
    pub candidates: Vec<WordItem>,
    /// 最终候选列表里是否混入了来自非 `chosen_reading` 读音的词条（决定是否需要写入 `glide_candidates`）。
    pub has_secondary_candidates: bool,
}

/// 按是否外部已含词频先验的解码器（GlideBeam vs 内置纯几何）配置正交权重：
/// - 外部读音在读音级只用了 `0.14` 词典权重，因此词级语境补足 `0.76`（同音次选全额 `0.90`），总语境权重保持 `0.90`；
/// - 内置纯几何在读音级已用 `0.70` 词典权重，首词词级语境只补足残差 `0.20`（同音次选全额 `0.90`），避免对首词语境双重计权。
#[derive(Clone, Copy)]
pub(super) struct RerankProfile {
    pub within_freq_weight: f32,
    pub within_rank_weight: f32,
    pub top_row_context_weight: f32,
    pub non_top_row_context_weight: f32,
    pub lattice_fallback_penalty: f32,
}

impl RerankProfile {
    pub const EXTERNAL_SCORED: Self = Self {
        within_freq_weight: 0.34,
        within_rank_weight: 0.16,
        top_row_context_weight: 0.62,
        non_top_row_context_weight: 0.80,
        lattice_fallback_penalty: 0.95,
    };

    pub const GEOMETRIC: Self = Self {
        within_freq_weight: 0.42,
        within_rank_weight: 0.18,
        top_row_context_weight: 0.0,
        non_top_row_context_weight: 0.70,
        lattice_fallback_penalty: 1.10,
    };
}

/// 判断一条候选是否为普通正权重词典项（排除 `sentence_association` 负对数概率整句行）。
fn positive_dict_ln_weight(row: &WordItem) -> Option<f32> {
    if !row.sentence_association && row.weight > 0 {
        Some((row.weight as f32).ln_1p())
    } else {
        None
    }
}

/// 对多条拼音读音的候选执行联合去重与重排（无神经后端便捷入口，供单测复用）。
#[cfg(test)]
pub(super) fn rerank_cross_pinyin_candidates<F>(
    batches: &[ReadingCandidateBatch],
    profile: RerankProfile,
    context_bonuses: F,
) -> Option<CrossPinyinRerankOutcome>
where
    F: FnOnce(&[&str]) -> Vec<f32>,
{
    rerank_cross_pinyin_candidates_with_lm(batches, profile, context_bonuses, None)
}

/// 26 键跨拼音联合重排（可选叠加共享 ONNX / 键盘神经模型贝叶斯 PMI 语境消歧）：
///
/// - `batches`：按 `reading_cost` 升序排列的读音批次（最多 `MAX_RERANK_READINGS` 条）；
/// - `profile`：按解码器来源区分正交权重；
/// - `context_bonuses`：批量查询词级静态对数语境加成的回调；
/// - `neural`：可选 `(combined_context, backend, uncond_cache)`，在明确前文下对护栏内同音及近路径竞争候选计算贝叶斯 PMI。
pub(super) fn rerank_cross_pinyin_candidates_with_lm<F>(
    batches: &[ReadingCandidateBatch],
    profile: RerankProfile,
    context_bonuses: F,
    neural: Option<(&str, &mut GlideLmBackend<'_>, &mut HashMap<String, f32>)>,
) -> Option<CrossPinyinRerankOutcome>
where
    F: FnOnce(&[&str]) -> Vec<f32>,
{
    let non_empty: Vec<&ReadingCandidateBatch> =
        batches.iter().filter(|b| !b.rows.is_empty()).collect();
    if non_empty.is_empty() {
        return None;
    }

    let min_reading_cost = non_empty
        .iter()
        .map(|b| b.reading_cost)
        .fold(f32::INFINITY, f32::min);
    let primary_reading = non_empty[0].reading.as_str();
    let primary_anchor_ln = non_empty[0]
        .rows
        .iter()
        .take(PRIMARY_POOL_DEPTH)
        .filter_map(positive_dict_ln_weight)
        .fold(0.0f32, f32::max)
        .min(13.5);
    let primary_chars = non_empty[0]
        .rows
        .first()
        .map_or(1, |r| r.word.chars().count().max(1)) as f32;
    const SECONDARY_CROSS_FREQ_DEADZONE: f32 = 2.5;

    // 1. 收集参与联合重排的唯一中文词列表，单次批量查语境加成。
    let mut unique_words: Vec<&str> = Vec::new();
    let mut word_indices: HashMap<&str, usize> = HashMap::new();
    for (batch_idx, batch) in non_empty.iter().enumerate() {
        let depth = if batch_idx == 0 {
            PRIMARY_POOL_DEPTH
        } else {
            SECONDARY_POOL_DEPTH
        };
        for row in batch.rows.iter().take(depth) {
            let word = row.word.as_ref();
            if !word_indices.contains_key(word) {
                let idx = unique_words.len();
                unique_words.push(word);
                word_indices.insert(word, idx);
            }
        }
    }
    let bonuses = context_bonuses(&unique_words);

    // 2. 对每条读音的头部候选逐条计算正交联合代价，同一汉字去重保留最低代价的读音证据。
    let mut best_by_word: HashMap<String, ScoredCandidateEntry> =
        HashMap::with_capacity(unique_words.len());
    for (batch_idx, batch) in non_empty.iter().enumerate() {
        let depth = if batch_idx == 0 {
            PRIMARY_POOL_DEPTH
        } else {
            SECONDARY_POOL_DEPTH
        };
        let reading_delta = (batch.reading_cost - min_reading_cost).max(0.0);
        // 读音内词频锚点取该读音头部词典行最高权重；第 0 位候选（可能已被 Pin/动态调频/固定位置顶）词频落差强制为 0，绝不破坏用户调频。
        let reading_anchor_ln = batch
            .rows
            .iter()
            .take(depth)
            .filter_map(positive_dict_ln_weight)
            .fold(0.0f32, f32::max);

        for (within_rank, row) in batch.rows.iter().take(depth).enumerate() {
            let is_top_or_pinned = within_rank == 0 || row.fixed_position == 1;
            let row_ln_opt = positive_dict_ln_weight(row);
            // 过滤次选读音中明显生僻的尾部噪音词，防止其污染前排或挤占 12 槽神经 LM 打分池。
            if batch_idx > 0 && within_rank > 0 && row.fixed_position != 1 {
                if let Some(ln_w) = row_ln_opt {
                    if ln_w < 6.0 && reading_anchor_ln - ln_w > 4.0 {
                        continue;
                    }
                }
            }
            let cross_freq_deficit = if batch_idx > 0 && row.fixed_position != 1 {
                if let Some(ln_w) = row_ln_opt {
                    let char_diff = (row.word.chars().count().max(1) as f32 - primary_chars).max(0.0);
                    let expected_ln = (primary_anchor_ln - 1.2 * char_diff).max(0.0);
                    (expected_ln - ln_w - SECONDARY_CROSS_FREQ_DEADZONE)
                        .max(0.0)
                        .min(6.0)
                } else {
                    0.0
                }
            } else {
                0.0
            };
            let (within_freq_drop, lattice_pen) = if is_top_or_pinned {
                let pen = if row_ln_opt.is_some() {
                    0.0
                } else if batch_idx > 0 && within_rank == 0 && row.fixed_position != 1 {
                    profile.lattice_fallback_penalty
                } else {
                    profile.lattice_fallback_penalty * 0.5
                };
                (cross_freq_deficit, pen)
            } else if let Some(ln_w) = row_ln_opt {
                (
                    (reading_anchor_ln - ln_w).max(0.0).min(6.0).max(cross_freq_deficit),
                    0.0,
                )
            } else {
                (1.5f32.max(cross_freq_deficit), profile.lattice_fallback_penalty)
            };

            let within_rank_penalty = if is_top_or_pinned {
                0.0
            } else {
                profile.within_rank_weight * (within_rank as f32).ln_1p()
            };

            let raw_context = word_indices
                .get(row.word.as_ref())
                .and_then(|&idx| bonuses.get(idx).copied())
                .unwrap_or(0.0)
                .max(0.0);
            let ctx_weight = if within_rank == 0 {
                profile.top_row_context_weight
            } else {
                profile.non_top_row_context_weight
            };
            let context_gain = ctx_weight * raw_context;

            let joint_cost = reading_delta
                + profile.within_freq_weight * within_freq_drop
                + within_rank_penalty
                + lattice_pen
                - context_gain;

            let mut candidate_row = row.clone();
            if batch.reading != primary_reading && !candidate_row.source.is_dictionary() {
                candidate_row.source = CandidateSource::Generated;
            }

            let entry = ScoredCandidateEntry {
                row: candidate_row,
                source_reading: batch.reading.clone(),
                reading_delta,
                within_freq_drop,
                within_rank_penalty,
                context_gain,
                personal_bonus: 0.0,
                joint_cost,
                is_primary_reading: batch_idx == 0,
            };

            let word_key = row.word.to_string();
            match best_by_word.get(&word_key) {
                Some(existing) if existing.joint_cost <= entry.joint_cost => {}
                _ => {
                    best_by_word.insert(word_key, entry);
                }
            }
        }
    }

    let mut ranked_entries: Vec<ScoredCandidateEntry> = best_by_word.into_values().collect();
    if ranked_entries.is_empty() {
        return None;
    }
    ranked_entries.sort_by(|a, b| {
        a.joint_cost
            .total_cmp(&b.joint_cost)
            .then_with(|| a.reading_delta.total_cmp(&b.reading_delta))
            .then_with(|| b.is_primary_reading.cmp(&a.is_primary_reading))
            .then_with(|| b.row.weight.cmp(&a.row.weight))
            .then_with(|| a.row.word.cmp(&b.row.word))
    });

    // 2.5 若存在明确前文且已挂载神经打分后端，对几何/读音护栏内的竞争候选执行贝叶斯 PMI 语境消歧。
    if let Some((ctx, backend, uncond_cache)) = neural {
        if !ctx.trim().is_empty() && ranked_entries.len() >= 2 {
            let leader_cost = ranked_entries[0].joint_cost;
            let limit = backend.pool_limit_for(false);
            let mut eligible: Vec<usize> = Vec::with_capacity(limit * 2);
            for (idx, entry) in ranked_entries.iter().enumerate() {
                if entry.row.word.is_empty() || entry.row.word.is_ascii() {
                    continue;
                }
                let reading_ok = idx == 0 || entry.reading_delta <= NEURAL_READING_DELTA_GUARD;
                let score_ok = idx == 0 || entry.joint_cost <= leader_cost + NEURAL_JOINT_SCORE_WINDOW;
                if reading_ok && score_ok {
                    eligible.push(idx);
                }
            }
            // 两轮选池：首轮主读音最多取 6 槽、次读音各最多取 3 槽，确保同音竞争词与跨读音目标词均进入打分池。
            let pool: Vec<usize> = if eligible.len() <= limit {
                eligible
            } else {
                let mut picked = Vec::with_capacity(limit);
                let mut deferred = Vec::new();
                let mut per_reading: HashMap<&str, usize> = HashMap::with_capacity(8);
                for idx in eligible {
                    let cap = if ranked_entries[idx].is_primary_reading {
                        6
                    } else {
                        3
                    };
                    let cnt = per_reading
                        .entry(ranked_entries[idx].source_reading.as_str())
                        .or_insert(0);
                    if *cnt < cap && picked.len() < limit {
                        *cnt += 1;
                        picked.push(idx);
                    } else {
                        deferred.push(idx);
                    }
                }
                for idx in deferred {
                    if picked.len() >= limit {
                        break;
                    }
                    picked.push(idx);
                }
                picked
            };
            if pool.len() >= 2 {
                let words: Vec<&str> = pool
                    .iter()
                    .map(|&idx| ranked_entries[idx].row.word.as_ref())
                    .collect();
                if let Some((penalties, tail_bump)) =
                    score_neural_penalties(&words, ctx, false, backend, uncond_cache)
                {
                    let mut in_pool = vec![false; ranked_entries.len()];
                    for (&entry_idx, &pen) in pool.iter().zip(penalties.iter()) {
                        ranked_entries[entry_idx].joint_cost += pen;
                        in_pool[entry_idx] = true;
                    }
                    for (idx, entry) in ranked_entries.iter_mut().enumerate() {
                        if !in_pool[idx] {
                            entry.joint_cost += tail_bump;
                        }
                    }
                    ranked_entries.sort_by(|a, b| {
                        a.joint_cost
                            .total_cmp(&b.joint_cost)
                            .then_with(|| a.reading_delta.total_cmp(&b.reading_delta))
                            .then_with(|| b.is_primary_reading.cmp(&a.is_primary_reading))
                            .then_with(|| b.row.weight.cmp(&a.row.weight))
                            .then_with(|| a.row.word.cmp(&b.row.word))
                    });
                }
            }
        }
    }

    let chosen_reading = ranked_entries[0].source_reading.clone();
    let mut has_secondary_candidates = false;
    let mut candidates: Vec<WordItem> = Vec::with_capacity(ranked_entries.len() + 16);
    for entry in ranked_entries {
        if entry.source_reading != chosen_reading {
            has_secondary_candidates = true;
        }
        candidates.push(entry.row);
    }

    // 3. 把胜出读音剩余未进入头部竞争池的同音词依次补在尾部，保证候选栏翻页完整。
    if let Some(chosen_batch) = non_empty.iter().find(|b| b.reading == chosen_reading) {
        for row in &chosen_batch.rows {
            if !candidates.iter().any(|existing| existing.word == row.word) {
                candidates.push(row.clone());
            }
        }
    }

    Some(CrossPinyinRerankOutcome {
        chosen_reading,
        candidates,
        has_secondary_candidates,
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::types::SchemeType;

    fn dict_row(pinyin: &str, canonical: &str, word: &str, weight: i64) -> WordItem {
        let mut item = WordItem::new(
            pinyin,
            word,
            weight,
            CandidateSource::Database,
            canonical,
        );
        item.scheme = SchemeType::Quanpin;
        item
    }

    #[test]
    fn context_lifts_secondary_reading_word_to_top_and_switches_chosen_reading() {
        // 模拟 `dianci`（点此）略领先 `dianchi`（电池）0.25，但前文为「给手机充电，换个」显著偏爱「电池」。
        let batches = vec![
            ReadingCandidateBatch {
                reading: "dianci".into(),
                reading_cost: 0.0,
                rows: vec![
                    dict_row("dian'ci", "dian'ci", "点此", 400_000),
                    dict_row("dian'ci", "dian'ci", "电磁", 180_000),
                ],
            },
            ReadingCandidateBatch {
                reading: "dianchi".into(),
                reading_cost: 0.25,
                rows: vec![
                    dict_row("dian'chi", "dian'chi", "电池", 320_000),
                    dict_row("dian'chi", "dian'chi", "滇池", 50_000),
                ],
            },
        ];
        let outcome = rerank_cross_pinyin_candidates(
            &batches,
            RerankProfile::EXTERNAL_SCORED,
            |words| {
                words
                    .iter()
                    .map(|&w| if w == "电池" { 1.4 } else { 0.0 })
                    .collect()
            },
        )
        .expect("rerank outcome");
        assert_eq!(outcome.chosen_reading, "dianchi");
        assert_eq!(outcome.candidates[0].word.as_ref(), "电池");
        assert!(outcome.has_secondary_candidates);
        assert!(outcome.candidates.iter().any(|c| c.word.as_ref() == "点此"));
    }

    #[test]
    fn duplicate_word_across_readings_keeps_best_evidence_once() {
        let batches = vec![
            ReadingCandidateBatch {
                reading: "zhongguo".into(),
                reading_cost: 0.0,
                rows: vec![dict_row("zhong'guo", "zhong'guo", "中国", 900_000)],
            },
            ReadingCandidateBatch {
                reading: "zongguo".into(),
                reading_cost: 0.8,
                rows: vec![
                    dict_row("zong'guo", "zhong'guo", "中国", 900_000),
                    dict_row("zong'guo", "zong'guo", "总过", 10_000),
                ],
            },
        ];
        let outcome = rerank_cross_pinyin_candidates(
            &batches,
            RerankProfile::EXTERNAL_SCORED,
            |words| vec![0.0; words.len()],
        )
        .expect("rerank outcome");
        let cn_count = outcome
            .candidates
            .iter()
            .filter(|c| c.word.as_ref() == "中国")
            .count();
        assert_eq!(cn_count, 1);
        assert_eq!(outcome.chosen_reading, "zhongguo");
    }

    #[test]
    fn pinned_top_row_is_not_demoted_behind_higher_static_weight_homophone() {
        // 模拟动态调频/置顶把「时」(weight 20000) 排在「是」(weight 50000) 前面。
        let batches = vec![ReadingCandidateBatch {
            reading: "shi".into(),
            reading_cost: 0.0,
            rows: vec![
                dict_row("shi", "shi", "时", 20_000),
                dict_row("shi", "shi", "是", 50_000),
            ],
        }];
        let outcome = rerank_cross_pinyin_candidates(
            &batches,
            RerankProfile::GEOMETRIC,
            |words| vec![0.0; words.len()],
        )
        .expect("rerank outcome");
        assert_eq!(outcome.candidates[0].word.as_ref(), "时");
    }

    #[test]
    fn neural_pmi_flips_homophone_and_secondary_reading_under_context() {
        struct MockScorer;
        impl crate::ordering::SentenceScorer for MockScorer {
            fn log_probabilities(&self, context: &str, candidates: &[&str]) -> Vec<f32> {
                candidates
                    .iter()
                    .map(|&w| match (context.is_empty(), w) {
                        // 无条件先验：「使用」远高于「实用」
                        (true, "使用") => -1.5,
                        (true, "实用") => -3.2,
                        // 带前文「这个工具非常方便」：「实用」条件概率显著领先
                        (false, "实用") => -1.2,
                        (false, "使用") => -4.5,
                        _ => -6.0,
                    })
                    .collect()
            }
        }
        let batches = vec![ReadingCandidateBatch {
            reading: "shiyong".into(),
            reading_cost: 0.0,
            rows: vec![
                dict_row("shi'yong", "shi'yong", "使用", 4_000_000),
                dict_row("shi'yong", "shi'yong", "实用", 500_000),
            ],
        }];
        let scorer = MockScorer;
        let mut backend = GlideLmBackend::Scorer(&scorer);
        let mut cache = HashMap::new();
        let outcome = rerank_cross_pinyin_candidates_with_lm(
            &batches,
            RerankProfile::GEOMETRIC,
            |words| vec![0.0; words.len()],
            Some(("这个工具非常方便", &mut backend, &mut cache)),
        )
        .expect("rerank outcome");
        assert_eq!(outcome.candidates[0].word.as_ref(), "实用");
        assert_eq!(cache.len(), 2);
    }

    #[test]
    fn rare_secondary_reading_does_not_outrank_high_freq_primary_homophone() {
        let batches = vec![
            ReadingCandidateBatch {
                reading: "biancheng".into(),
                reading_cost: 0.0,
                rows: vec![
                    dict_row("bian'cheng", "bian'cheng", "变成", 1_135_473),
                    dict_row("bian'cheng", "bian'cheng", "编程", 374_468),
                ],
            },
            ReadingCandidateBatch {
                reading: "birancheng".into(),
                reading_cost: 0.25,
                rows: vec![dict_row("bi'ran'cheng", "bi'ran'cheng", "必然呈", 26)],
            },
            ReadingCandidateBatch {
                reading: "buwancheng".into(),
                reading_cost: 0.30,
                rows: vec![dict_row("bu'wan'cheng", "bu'wan'cheng", "不完成", 1_996)],
            },
            ReadingCandidateBatch {
                reading: "bianzheng".into(),
                reading_cost: 0.35,
                rows: vec![
                    dict_row("bian'zheng", "bian'zheng", "辩证", 35_328),
                    dict_row("bian'zheng", "bian'zheng", "辨证", 99),
                    dict_row("bian'zheng", "bian'zheng", "辨正", 5),
                ],
            },
        ];
        let outcome = rerank_cross_pinyin_candidates(
            &batches,
            RerankProfile::GEOMETRIC,
            |words| vec![0.0; words.len()],
        )
        .expect("rerank outcome");
        let pos = |w: &str| outcome.candidates.iter().position(|c| c.word.as_ref() == w);
        let bc_pos = pos("编程").expect("编程 必须在候选列表中");
        assert_eq!(outcome.candidates[0].word.as_ref(), "变成");
        assert!(
            pos("必然呈").is_none_or(|p| bc_pos < p),
            "编程({bc_pos}) 应排在 必然呈 前: {:?}",
            outcome.candidates.iter().map(|c| c.word.as_ref()).collect::<Vec<_>>()
        );
        assert!(
            pos("不完成").is_none_or(|p| bc_pos < p),
            "编程({bc_pos}) 应排在 不完成 前: {:?}",
            outcome.candidates.iter().map(|c| c.word.as_ref()).collect::<Vec<_>>()
        );
        assert!(pos("辨证").is_none(), "极低频次选尾部词 辨证 应被过滤");
        assert!(pos("辨正").is_none(), "极低频次选尾部词 辨正 应被过滤");
    }
}
