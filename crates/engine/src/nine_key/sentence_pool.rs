//! 九键整句召回与 ONNX 重排协同辅助：
//! 1. 挂载逐键 ONNX 打分器时为每条九键切分开放受控的词网格 N-best 下限（`NINE_KEY_PER_PATH_SENTENCE_POOL`），
//!    在不增加 SQLite 查询的前提下多回溯几条末列束路径，避免「我到家了」「我马上到」等高概率同拼音整句在进池前被 6 条上限挤掉；
//!    未挂打分器或打分器不报整句池（`0`）时保持 `0`，非 ONNX 基线逐字节不变。
//! 2. 零额外推理成本的 ONNX 胜出种子回喂：运行时逐键重排挑出更优候选后，将其 `canonical_pinyin` 置顶回九键按键间种子束，
//!    保证后续按键沿模型确认过的正确切分前缀继续生长。

use crate::types::WordItem;

/// 九键挂载 ONNX 整句池时，单条切分向 `QuanpinDictionary` 申请的词网格整句条数上限。
/// 解码束宽本身已覆盖完整末列，从默认 6 条放到 12 条仅多回溯 6 条路径，几乎不增查库开销。
pub(super) const NINE_KEY_PER_PATH_SENTENCE_POOL: usize = 12;

/// 九键种子束与尾段扩展预算（未挂整句池时沿用原常数 4 / 8 / 3，挂池时仅将尾段扩展放宽至 4 条以留住同码第 4 顺位音节）。
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) struct SeedBeamBudget {
    pub(super) fresh_limit: usize,
    pub(super) retain_limit: usize,
    pub(super) tail_limit: usize,
}

/// 按当前是否启用整句池返回九键种子束预算。
/// 挂载 ONNX 整句池时仅把种子尾段展开从 3 条放宽至 4 条，保住同码第 4 顺位音节（如 `xu'yao`、`shui'zhao`）且避免过度膨胀候选取样。
#[inline]
pub(super) fn seed_beam_budget(sentence_pool: usize) -> SeedBeamBudget {
    if sentence_pool > 0 {
        SeedBeamBudget {
            fresh_limit: super::SENTENCE_SEED_LIMIT,
            retain_limit: super::SEED_RETAIN_LIMIT,
            tail_limit: 4,
        }
    } else {
        SeedBeamBudget {
            fresh_limit: super::SENTENCE_SEED_LIMIT,
            retain_limit: super::SEED_RETAIN_LIMIT,
            tail_limit: super::SEED_TAIL_LIMIT,
        }
    }
}

/// 计算九键词库实际生效的单切分整句条数下限：`0` 表示保持默认 6 条，其余截断在上限内。
#[inline]
pub(super) fn effective_nine_key_sentence_pool(requested: usize) -> usize {
    if requested == 0 {
        0
    } else {
        requested.min(NINE_KEY_PER_PATH_SENTENCE_POOL)
    }
}

/// 将运行时 ONNX 重排胜出的九键候选读音置顶到 `seeds[0]`，按 `seed_prefix` 去重并守住 `retain_limit` 上限。
/// 若对应候选未覆盖全部已输入数字、缺少规范拼音或为模糊音行，则不做改动并返回 `false`。
pub(super) fn promote_seed_reading(
    digits: &str,
    candidates: &[WordItem],
    candidate_index: usize,
    seeds: &mut Vec<String>,
    retain_limit: usize,
) -> bool {
    if retain_limit == 0 || digits.is_empty() {
        return false;
    }
    let Some(item) = candidates.get(candidate_index) else {
        return false;
    };
    if item.pinyin.len() != digits.len() || item.canonical_pinyin.is_empty() || item.fuzzy {
        return false;
    }
    let reading = item.canonical_pinyin.as_str();
    let prefix = super::seed_prefix(reading);
    if let Some(pos) = seeds
        .iter()
        .position(|existing| super::seed_prefix(existing) == prefix)
    {
        if seeds[pos] == reading {
            if pos != 0 {
                seeds[..=pos].rotate_right(1);
            }
            return true;
        }
        seeds.remove(pos);
    }
    seeds.insert(0, reading.to_owned());
    if seeds.len() > retain_limit {
        seeds.truncate(retain_limit);
    }
    true
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::types::CandidateSource;

    fn make_row(digits: &str, word: &str, canonical: &str) -> WordItem {
        WordItem::new(digits, word, 0, CandidateSource::Generated, canonical)
    }

    #[test]
    fn effective_pool_preserves_zero_and_caps_positive_requests() {
        assert_eq!(effective_nine_key_sentence_pool(0), 0);
        assert_eq!(effective_nine_key_sentence_pool(9), 9);
        assert_eq!(
            effective_nine_key_sentence_pool(32),
            NINE_KEY_PER_PATH_SENTENCE_POOL
        );
    }

    #[test]
    fn seed_beam_budget_widens_only_tail_when_pool_active() {
        let base = seed_beam_budget(0);
        assert_eq!(base.fresh_limit, super::super::SENTENCE_SEED_LIMIT);
        assert_eq!(base.retain_limit, super::super::SEED_RETAIN_LIMIT);
        assert_eq!(base.tail_limit, super::super::SEED_TAIL_LIMIT);

        let pooled = seed_beam_budget(9);
        assert_eq!(pooled.fresh_limit, base.fresh_limit);
        assert_eq!(pooled.retain_limit, base.retain_limit);
        assert_eq!(pooled.tail_limit, 4);
    }

    #[test]
    fn promote_seed_pins_winner_deduplicates_prefix_and_respects_cap() {
        let candidates = vec![
            make_row("966274264", "我妈抢", "wo'ma'qiang"),
            make_row("966274264", "我马上", "wo'ma'shang"),
        ];
        let mut seeds = vec!["wo'ma'qiang".to_owned(), "wo'na'shang".to_owned()];
        assert!(promote_seed_reading(
            "966274264",
            &candidates,
            1,
            &mut seeds,
            2
        ));
        // `wo'ma'shang` 与 `wo'ma'qiang` 共用 `seed_prefix = "wo'ma"`，替换并置顶，同时保住另一条前缀。
        assert_eq!(seeds, vec!["wo'ma'shang", "wo'na'shang"]);

        // 覆盖不完整或模糊音行不得污染种子束。
        let mut fuzzy = make_row("966274264", "我马上", "wo'ma'shang");
        fuzzy.fuzzy = true;
        let bad = vec![make_row("9662", "我妈", "wo'ma"), fuzzy];
        assert!(!promote_seed_reading("966274264", &bad, 0, &mut seeds, 2));
        assert!(!promote_seed_reading("966274264", &bad, 1, &mut seeds, 2));
    }
}
