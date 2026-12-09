//! 26 键与九键滑行共享的神经语言模型重排基础设施（零额外内存复用宿主 `SentenceScorer` / 内置 `NeuralReranker`）。
//!
//! 统一提供：
//! 1. `GlideLmBackend`：优先零额外内存复用宿主挂载在 `Session` 上的共享 `SentenceScorer`（如 iOS ONNX 前缀树批处理模型），
//!    在独立引擎或评测模式开启 `sentence_association.neural_keyboard` 时回退到内置 `NeuralReranker`；
//! 2. `fetch_uncond_log_probs`：带 512 槽会话缓存的无条件逐字平均对数概率 `log P(w | "")` 查询（配合 `OnnxScorer` 空上文临时缓冲实现零 KV-Cache 驱逐）；
//! 3. `score_neural_penalties`：单笔贝叶斯 PMI（含 OOD 置信度衰减与单字/多字分层对齐）与多笔整句流畅度（含句长补偿）统一打分函数。

use std::collections::HashMap;

use crate::lattice::neural::{NeuralReranker, MAX_RERANK_PATHS};
use crate::ordering::SentenceScorer;

/// 无条件对数概率缓存上限（上下文无关的 `log P(w | "")`，避免重复跑空前缀推理）。
pub(crate) const UNCOND_CACHE_LIMIT: usize = 512;
/// 贝叶斯 PMI 语境增益中对无条件先验的扣除系数：
/// 联合基础分已含静态词典先验，将 `β` 设为 `0.42` 并将无条件概率下界钳位在 `-6.2`
///（消除高频词如 `的时候/线上/奥迪/时间/使用/手机` 的先验双计，绝不为低频生僻词凭空加分）。
pub(crate) const PMI_UNCOND_BETA: f32 = 0.42;
/// 仅对中高先验多字词（`uncond > -6.2`）扣除无条件先验，避免生僻词因极低无条件概率获得虚高 PMI 增益。
pub(crate) const PMI_UNCOND_FLOOR: f32 = -6.2;
/// 单笔语境消歧的 PMI 相对差值权重与封顶。
pub(crate) const NEURAL_PMI_WEIGHT: f32 = 1.18;
pub(crate) const NEURAL_PMI_MAX_PEN: f32 = 3.80;
/// 多笔连滑整句流畅度（每字平均对数概率差 × 句长补偿）权重与封顶。
pub(crate) const NEURAL_SENTENCE_WEIGHT: f32 = 1.35;
pub(crate) const NEURAL_SENTENCE_MAX_PEN: f32 = 5.20;
/// 宿主共享 `SentenceScorer`（如 iOS 前缀树批处理 ONNX）的多笔整句打分池上限：仅跑单次条件前向，20 槽可避免长句截断。
pub(crate) const MAX_SCORER_PATHS: usize = 20;
/// 宿主共享 `SentenceScorer` 的单笔贝叶斯 PMI 打分池上限：单笔带前文需同时评估条件与无条件两路，
/// 12 槽已覆盖全部几何护栏内同路径与跨读音头部位竞争词，同时显著压低无内存池 iOS 扩展上的推理与分配开销。
pub(crate) const SINGLE_STROKE_SCORER_PATHS: usize = 12;

/// 滑行神经语言模型后端：优先零额外内存复用宿主共享 `SentenceScorer`，必要时回退内置 `NeuralReranker`。
pub(crate) enum GlideLmBackend<'a> {
    Scorer(&'a dyn SentenceScorer),
    Reranker(&'a mut NeuralReranker),
}

impl GlideLmBackend<'_> {
    #[inline]
    pub(crate) fn pool_limit(&self) -> usize {
        self.pool_limit_for(true)
    }

    #[inline]
    pub(crate) fn pool_limit_for(&self, is_multi_stroke: bool) -> usize {
        match self {
            GlideLmBackend::Scorer(_) => {
                if is_multi_stroke {
                    MAX_SCORER_PATHS
                } else {
                    SINGLE_STROKE_SCORER_PATHS
                }
            }
            GlideLmBackend::Reranker(_) => MAX_RERANK_PATHS,
        }
    }

    pub(crate) fn mean_log_probabilities(
        &mut self,
        context: &str,
        candidates: &[&str],
    ) -> Option<Vec<f32>> {
        if candidates.is_empty() {
            return Some(Vec::new());
        }
        let scored = candidates.len().min(self.pool_limit());
        match self {
            GlideLmBackend::Scorer(s) => {
                let tail = tail_chars(context, 64);
                let out = s.log_probabilities(tail, &candidates[..scored]);
                (out.len() == scored).then_some(out)
            }
            GlideLmBackend::Reranker(r) => r.mean_log_probabilities(context, &candidates[..scored]),
        }
    }
}

/// 截取上文末尾最多 `max_chars` 个 Unicode 字符（与模型 64 字前缀窗口对齐）。
pub(crate) fn tail_chars(text: &str, max_chars: usize) -> &str {
    if max_chars == 0 || text.is_empty() {
        return "";
    }
    let mut count = 0usize;
    for (idx, _) in text.char_indices().rev() {
        count += 1;
        if count == max_chars {
            return &text[idx..];
        }
    }
    text
}

/// 批量查询候选词的无条件逐字平均对数概率 `log P_LM(w | "")`，命中缓存零推理，未命中一次批算并写入缓存。
pub(crate) fn fetch_uncond_log_probs(
    words: &[&str],
    backend: &mut GlideLmBackend<'_>,
    cache: &mut HashMap<String, f32>,
) -> Option<Vec<f32>> {
    let mut out = vec![f32::NAN; words.len()];
    let mut missing_indices: Vec<usize> = Vec::new();
    let mut missing_words: Vec<&str> = Vec::new();
    for (i, &w) in words.iter().enumerate() {
        if let Some(&v) = cache.get(w) {
            out[i] = v;
        } else {
            missing_indices.push(i);
            missing_words.push(w);
        }
    }
    if !missing_words.is_empty() {
        let computed = backend.mean_log_probabilities("", &missing_words)?;
        if computed.len() != missing_words.len() {
            return None;
        }
        if cache.len() + computed.len() > UNCOND_CACHE_LIMIT {
            cache.clear();
        }
        for (&idx, (&w, &val)) in missing_indices
            .iter()
            .zip(missing_words.iter().zip(computed.iter()))
        {
            out[idx] = val;
            if val.is_finite() {
                cache.insert(w.to_owned(), val);
            }
        }
    }
    Some(out)
}

/// 统一计算候选池 `words` 在语境 `context` 下的神经相对惩罚与池外尾部基准对齐值 `(penalties, tail_bump)`：
/// - 单笔带前文（`!is_multi_stroke`）：贝叶斯 PMI + OOD 低置信度平滑衰减 + 单字/多字分层对齐；
/// - 多笔整句（`is_multi_stroke`）：条件整句逐字平均对数概率 + 句长正差值放大（空前文 2 字短词自动收敛以护住整词）。
pub(crate) fn score_neural_penalties(
    words: &[&str],
    context: &str,
    is_multi_stroke: bool,
    backend: &mut GlideLmBackend<'_>,
    uncond_cache: &mut HashMap<String, f32>,
) -> Option<(Vec<f32>, f32)> {
    let trimmed_ctx = context.trim();
    let has_context = !trimmed_ctx.is_empty();
    if words.len() < 2 || (!has_context && !is_multi_stroke) {
        return None;
    }

    let cond_means = backend.mean_log_probabilities(trimmed_ctx, words)?;
    if cond_means.len() != words.len() {
        return None;
    }

    let use_pmi = has_context && !is_multi_stroke;
    let uncond_means = if use_pmi {
        fetch_uncond_log_probs(words, backend, uncond_cache)
    } else {
        None
    };

    let mut eff_scores: Vec<f32> = Vec::with_capacity(words.len());
    let mut best_cond = f32::NEG_INFINITY;
    let mut best_eff_single = f32::NEG_INFINITY;
    let mut best_eff_multi = f32::NEG_INFINITY;
    for (i, &cond_lp) in cond_means.iter().enumerate() {
        if cond_lp.is_finite() {
            best_cond = best_cond.max(cond_lp);
        }
        let is_single_char = words[i].chars().count() <= 1;
        let eff = if !cond_lp.is_finite() {
            f32::NEG_INFINITY
        } else if let Some(ref uncond) = uncond_means {
            let u = uncond[i];
            if u.is_finite() {
                let floor = if is_single_char { -6.8 } else { PMI_UNCOND_FLOOR };
                cond_lp - PMI_UNCOND_BETA * u.clamp(floor, -0.5)
            } else {
                cond_lp
            }
        } else {
            cond_lp
        };
        if eff.is_finite() {
            if is_single_char {
                best_eff_single = best_eff_single.max(eff);
            } else {
                best_eff_multi = best_eff_multi.max(eff);
            }
        }
        eff_scores.push(eff);
    }

    let best_eff = best_eff_single.max(best_eff_multi);
    if !best_eff.is_finite() {
        return None;
    }

    let confidence = if use_pmi {
        ((best_cond + 7.4) / 1.8).clamp(0.18, 1.0)
    } else {
        1.0
    };
    let leader_chars = words.first().map(|w| w.chars().count()).unwrap_or(0);
    let (weight, max_pen) = if use_pmi {
        (
            NEURAL_PMI_WEIGHT * confidence,
            NEURAL_PMI_MAX_PEN * confidence,
        )
    } else if !has_context && leader_chars <= 2 {
        (0.32, 1.20)
    } else {
        // 长句单字差异会被逐字平均稀释 1/N，按 N^0.50 温和补偿使 5–6 字长句维持语义分辨力，同时护住几何首位。
        let len_gain = ((leader_chars.max(2) as f32) / 2.5)
            .powf(0.50)
            .clamp(1.0, 1.62);
        (NEURAL_SENTENCE_WEIGHT * len_gain, NEURAL_SENTENCE_MAX_PEN)
    };

    let mut penalties = vec![0.0f32; words.len()];
    for (i, &eff) in eff_scores.iter().enumerate() {
        if eff.is_finite() {
            let group_best = if use_pmi {
                if words[i].chars().count() <= 1 {
                    best_eff_single
                } else {
                    best_eff_multi
                }
            } else {
                best_eff
            };
            let delta = (group_best - eff).max(0.0);
            penalties[i] = (delta * weight).min(max_pen);
        }
    }
    Some((penalties, max_pen * 0.5))
}

#[cfg(test)]
mod tests {
    use super::*;

    struct DummyScorer;
    impl SentenceScorer for DummyScorer {
        fn log_probabilities(&self, _context: &str, candidates: &[&str]) -> Vec<f32> {
            vec![-3.0; candidates.len()]
        }
    }

    #[test]
    fn shared_scorer_caps_single_stroke_pmi_pool_tighter_than_multi_stroke() {
        let scorer = DummyScorer;
        let backend = GlideLmBackend::Scorer(&scorer);
        assert_eq!(backend.pool_limit_for(false), SINGLE_STROKE_SCORER_PATHS);
        assert_eq!(backend.pool_limit_for(true), MAX_SCORER_PATHS);
        assert!(SINGLE_STROKE_SCORER_PATHS < MAX_SCORER_PATHS);
    }
}
