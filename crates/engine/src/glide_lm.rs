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
/// 多笔空上文整句重排的句首 BOS 加性去偏量（nats）：
/// 句首字承受额外的 BOS 无条件惊奇度 `-B`，在逐字均值 `S(w)/N` 里造成 `-B/N` 的长度负偏置；
/// 补回 `+B/N` 后对同字数候选零影响，精准抵消 `2→3` 与 `3→4` 的过切偏袒，同时对 `4→5` 长句衰减 40% 以保护高流畅长整句。
pub(crate) const MULTI_STROKE_BOS_DEBIAS: f32 = 3.5;
/// 宿主共享 `SentenceScorer`（如 iOS 前缀树批处理 ONNX）的多笔整句打分池上限：仅跑单次条件前向，28 槽可减少同尾词挤压长句漏审。
pub(crate) const MAX_SCORER_PATHS: usize = 28;
/// 内置 `NeuralReranker` 在多笔整句模式下的打分池上限（对标 Gboard T9 扩池策略，防止高歧义九键多笔前序前缀挤死目标句）。
pub(crate) const MULTI_STROKE_RERANKER_PATHS: usize = 24;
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

    /// 九键高歧义多笔词网格专用打分池上限（对齐 Gboard T9 相对 QWERTY 扩容策略，不影响 26 键滑行）。
    #[inline]
    pub(crate) fn nine_key_pool_limit_for(&self, is_multi_stroke: bool) -> usize {
        match self {
            GlideLmBackend::Scorer(_) => {
                if is_multi_stroke {
                    MAX_SCORER_PATHS
                } else {
                    SINGLE_STROKE_SCORER_PATHS
                }
            }
            GlideLmBackend::Reranker(_) => {
                if is_multi_stroke {
                    MULTI_STROKE_RERANKER_PATHS
                } else {
                    MAX_RERANK_PATHS
                }
            }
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
        let max_paths = match self {
            GlideLmBackend::Scorer(_) => MAX_SCORER_PATHS,
            GlideLmBackend::Reranker(_) => MULTI_STROKE_RERANKER_PATHS,
        };
        let scored = candidates.len().min(max_paths);
        match self {
            GlideLmBackend::Scorer(s) => {
                let tail = tail_chars(context, 64);
                let out = s.log_probabilities(tail, &candidates[..scored]);
                (out.len() == scored).then_some(out)
            }
            GlideLmBackend::Reranker(r) => {
                r.mean_log_probabilities_with_limit(context, &candidates[..scored], max_paths)
            }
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

/// 截取滑行神经 LM 可安全利用的「当前从句有效上文」：
/// - 丢弃最后一个句末/分句标点或换行（`。！？；，、：…\n\r.!?;,:`）之前的前序句段，避免在备忘录/聊天框换行或标点后
///   把上一条无关文本当作当前词的紧邻句法前缀；
/// - 若上文以非 ASCII 字符后紧跟空白（如中文词表空格分隔）结尾，同样视作新起段返回空串。
pub(crate) fn effective_glide_lm_context(context: &str) -> &str {
    let raw = context.trim_end_matches([' ', '\t']);
    if raw.is_empty() {
        return "";
    }
    let ended_with_space = raw.len() < context.len();
    let is_clause_break = |ch: char| {
        matches!(
            ch,
            '\n' | '\r'
                | '。'
                | '！'
                | '？'
                | '；'
                | '，'
                | '、'
                | '：'
                | '…'
                | '.'
                | '!'
                | '?'
                | ';'
                | ','
                | ':'
        )
    };
    let tail = match raw.rfind(is_clause_break) {
        Some(pos) => {
            let ch = raw[pos..].chars().next().unwrap();
            raw[pos + ch.len_utf8()..].trim_start()
        }
        None => raw.trim_start(),
    };
    if tail.is_empty() {
        return "";
    }
    if ended_with_space && tail.chars().last().is_some_and(|c| !c.is_ascii_alphanumeric()) {
        return "";
    }
    tail
}

/// 统一计算候选池 `words` 在语境 `context` 下的神经相对惩罚与池外尾部基准对齐值 `(penalties, tail_bump)`：
/// - 单笔带前文（`!is_multi_stroke`）：贝叶斯 PMI + OOD 低置信度平滑衰减 + 单字/多字分层对齐；
/// - 多笔整句（`is_multi_stroke`）：条件整句长度公平对数概率（`S(w)/N^γ` 抵消 BOS 摊薄偏差）+ 句长正差值放大（空前文 2 字短词自动收敛以护住整词）。
pub(crate) fn score_neural_penalties(
    words: &[&str],
    context: &str,
    is_multi_stroke: bool,
    backend: &mut GlideLmBackend<'_>,
    uncond_cache: &mut HashMap<String, f32>,
) -> Option<(Vec<f32>, f32)> {
    let trimmed_ctx = effective_glide_lm_context(context);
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

    let leader_chars = words.first().map(|w| w.chars().count()).unwrap_or(0);

    let mut eff_scores: Vec<f32> = Vec::with_capacity(words.len());
    let mut best_cond = f32::NEG_INFINITY;
    let mut best_eff_single = f32::NEG_INFINITY;
    let mut best_eff_multi = f32::NEG_INFINITY;
    for (i, &cond_lp) in cond_means.iter().enumerate() {
        if cond_lp.is_finite() {
            best_cond = best_cond.max(cond_lp);
        }
        let n_chars = words[i].chars().count().max(1);
        let is_single_char = n_chars <= 1;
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
        } else if is_multi_stroke && !has_context {
            // 空上文多笔整句受句首 BOS 额外负对数概率影响，按 `+B/N` 抵消长度摊薄偏置而不改变同字数排序。
            cond_lp + MULTI_STROKE_BOS_DEBIAS / (n_chars as f32)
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

    struct TableScorer {
        scores: HashMap<(String, String), f32>,
    }

    impl SentenceScorer for TableScorer {
        fn log_probabilities(&self, context: &str, candidates: &[&str]) -> Vec<f32> {
            candidates
                .iter()
                .map(|w| {
                    self.scores
                        .get(&(context.to_owned(), (*w).to_owned()))
                        .copied()
                        .unwrap_or(-6.0)
                })
                .collect()
        }
    }

    #[test]
    fn shared_scorer_caps_single_stroke_pmi_pool_tighter_than_multi_stroke() {
        let scorer = DummyScorer;
        let backend = GlideLmBackend::Scorer(&scorer);
        assert_eq!(backend.pool_limit_for(false), SINGLE_STROKE_SCORER_PATHS);
        assert_eq!(backend.pool_limit_for(true), MAX_SCORER_PATHS);
        assert_eq!(
            backend.nine_key_pool_limit_for(false),
            SINGLE_STROKE_SCORER_PATHS
        );
        assert_eq!(backend.nine_key_pool_limit_for(true), MAX_SCORER_PATHS);
        assert!(SINGLE_STROKE_SCORER_PATHS < MAX_SCORER_PATHS);
        assert!(MULTI_STROKE_RERANKER_PATHS > MAX_RERANK_PATHS);
        assert!(MULTI_STROKE_RERANKER_PATHS <= MAX_SCORER_PATHS);
    }

    #[test]
    fn effective_glide_lm_context_strips_clause_and_sentence_boundaries() {
        assert_eq!(effective_glide_lm_context("把你的收货"), "把你的收货");
        assert_eq!(
            effective_glide_lm_context("第一条。把你的收货"),
            "把你的收货"
        );
        assert_eq!(
            effective_glide_lm_context("上一行\n晚上想吃"),
            "晚上想吃"
        );
        assert_eq!(effective_glide_lm_context("测试记录，"), "");
        assert_eq!(effective_glide_lm_context("昨天去过。  "), "");
        assert_eq!(effective_glide_lm_context("第一行\n"), "");
        assert_eq!(effective_glide_lm_context("苹果 "), "");
        assert_eq!(effective_glide_lm_context("hello "), "hello");
    }

    #[test]
    fn score_neural_penalties_debiases_multi_stroke_bos_length_dilution() {
        // 构造两条逐字内部流畅度完全相同（首字 BOS=-6.5，后续每字=-3.0）的 3 字与 4 字句：
        // - 3 字句均值 (-6.5 - 6.0)/3 = -4.1667
        // - 4 字句均值 (-6.5 - 9.0)/4 = -3.8750
        // 加性 BOS 去偏（+3.5/N）后两者均还原到 -3.000，不再给过切 4 字句白送优势；
        // 同时高流畅度 5 字整句（均值 -2.40）相对低流畅度 4 字捷径（均值 -4.50）仍保持显著胜出。
        let mut scores = HashMap::new();
        scores.insert(("".to_owned(), "找老师".to_owned()), -12.5 / 3.0);
        scores.insert(("".to_owned(), "一般老师".to_owned()), -15.5 / 4.0);
        scores.insert(("".to_owned(), "先问老师".to_owned()), -4.5);
        scores.insert(("".to_owned(), "找我们老师".to_owned()), -2.4);
        let scorer = TableScorer { scores };
        let mut backend = GlideLmBackend::Scorer(&scorer);
        let mut cache = HashMap::new();

        let (pen_equal, _) = score_neural_penalties(
            &["找老师", "一般老师"],
            "",
            true,
            &mut backend,
            &mut cache,
        )
        .expect("should score");
        assert!(
            (pen_equal[0] - pen_equal[1]).abs() < 0.02,
            "等价流畅度的 3 字与 4 字句经 BOS 去偏后罚分差应近乎为零，实际={pen_equal:?}"
        );

        let (pen_fluent, _) = score_neural_penalties(
            &["先问老师", "找我们老师"],
            "",
            true,
            &mut backend,
            &mut cache,
        )
        .expect("should score");
        assert!(
            pen_fluent[0] > pen_fluent[1] + 2.0,
            "真实高流畅度 5 字整句仍应显著胜过低流畅度 4 字捷径，实际={pen_fluent:?}"
        );
    }

    #[test]
    fn score_neural_penalties_treats_punctuation_ended_context_as_empty() {
        let mut scores = HashMap::new();
        scores.insert(("".to_owned(), "你好".to_owned()), -3.0);
        scores.insert(("".to_owned(), "一般".to_owned()), -2.0);
        let scorer = TableScorer { scores };
        let mut backend = GlideLmBackend::Scorer(&scorer);
        let mut cache = HashMap::new();

        // 单笔在标点断句上文后视作空上文，不触发误导性 PMI 重排。
        assert!(score_neural_penalties(
            &["你好", "一般"],
            "测试记录，",
            false,
            &mut backend,
            &mut cache,
        )
        .is_none());

        // 多笔 2 字短句在标点断句上文后保持空上文轻权重护栏（0.32），不因无关前文放大至 1.35。
        let (pen_punct, _) = score_neural_penalties(
            &["你好", "一般"],
            "测试记录，",
            true,
            &mut backend,
            &mut cache,
        )
        .expect("multi-stroke scores even with empty effective context");
        let (pen_empty, _) =
            score_neural_penalties(&["你好", "一般"], "", true, &mut backend, &mut cache)
                .expect("empty multi-stroke");
        assert!((pen_punct[0] - pen_empty[0]).abs() < 1e-5);
        assert!(pen_punct[0] <= 0.40, "标点断句后 2 字短句应维持轻权重护栏，实际={pen_punct:?}");
    }
}
