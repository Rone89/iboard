//! 九键滑行神经语言模型重排、模糊音等价展开与个人热词补召回模块（对标 Gboard Neural Search Space 与 Fuzzy C-Layer）。
//!
//! 拆分为独立模块以避免膨胀 `nine_key/glide.rs`：
//! 1. **键盘神经 LM 语义消歧（`rerank_joint_candidates_with_neural_lm`）**：直接复用随包 `sentence-model.safetensors`
//!    及其 64 字前缀缓存，对几何护栏内的同路径高频竞争候选（如 `地址/第一`、`医院/资源`、`老师/老是`、`二手/的时候`）
//!    与多笔整句候选计算条件逐字平均对数概率，精准打破静态词频死锁，同时绝不覆盖清晰几何轨迹；
//! 2. **模糊音读音展开（`expand_fuzzy_glide_readings`）**：当用户启用模糊音（`z/zh`、`c/ch`、`s/sh`、`n/l`、`f/h`、
//!    `an/ang`、`en/eng`、`in/ing` 等）时，复用仓内 `pinyin::fuzzy::fuzzy_segmentations` 对高优滑行读音展开合法模糊等价读音，
//!    附带温和非精确罚分并入同一批次联合查词，未开启模糊音时零开销直通；
//! 3. **个人词频动态小索引补召回**：将个人学习词库中的高频词按九键折叠路径匹配补入，确保用户常用人名/专名不因静态词表截断而漏召回。

use std::collections::HashMap;

use super::glide_lexicon::JointNineKeyCandidate;
use crate::lattice::neural::{NeuralReranker, MAX_RERANK_PATHS};
use crate::ordering::SentenceScorer;
use crate::pinyin::fuzzy::fuzzy_segmentations;
use crate::types::FuzzyPinyinOptions;

/// 模糊音滑行读音相对精确读音的温和几何罚分：保证精确匹配仍优先，同时允许高频模糊目标词顺利进入前排。
pub(super) const FUZZY_GLIDE_PENALTY: f32 = 0.14;

/// 无条件对数概率缓存上限（上下文无关的 `log P(w | "")`，避免重复跑空前缀推理）。
const UNCOND_CACHE_LIMIT: usize = 512;
/// 单笔上下文消歧的几何护栏：同路径同码竞争词（如 `地址/第一`、`二手/的时候`、`招商/线上`）的几何差均在 `<= 0.55` 内，
/// 收紧护栏可杜绝偏离路径的 4 字词（如 `喜欢小米`）混入打分池污染基准分。
const NEURAL_SINGLE_GEOM_GUARD: f32 = 0.55;
/// 多笔连滑整句重排的几何护栏：允许不同切分路径（如 `点一份外卖` vs `点阵外卖`、`找我们老师` vs `先问老师`）同池竞争。
const NEURAL_MULTI_GEOM_GUARD: f32 = 1.15;
/// 联合分竞争窗口：在几何护栏内，与首位联合分差 `<= 4.20` 的候选进入神经打分池。
const NEURAL_SCORE_WINDOW: f32 = 4.20;
/// 贝叶斯 PMI 语境增益中对无条件先验的扣除系数：
/// 联合基础分已含 `0.45 · ln(w)` 的静态词典先验，将 `β` 设为 `0.42` 并将无条件概率下界钳位在 `-6.2`
///（仅消除高频词如 `的时候/线上/奥迪/时间` 的先验双计，绝不为低频生僻词如 `小强/香料/餐费` 凭空加分）。
const PMI_UNCOND_BETA: f32 = 0.42;
/// 仅对中高先验词（`uncond > -6.2`）扣除无条件先验，避免生僻词因 `u = -7 ~ -10` 获得虚高 PMI 增益。
const PMI_UNCOND_FLOOR: f32 = -6.2;
/// 单笔语境消歧的 PMI 相对差值权重与封顶。
const NEURAL_PMI_WEIGHT: f32 = 1.18;
const NEURAL_PMI_MAX_PEN: f32 = 3.80;
/// 多笔连滑整句流畅度（每字平均对数概率差 × 字长补偿）权重与封顶。
const NEURAL_SENTENCE_WEIGHT: f32 = 1.35;
const NEURAL_SENTENCE_MAX_PEN: f32 = 5.20;
/// 宿主共享 `SentenceScorer`（如 iOS 前缀树批处理 ONNX）支持的打分池上限：共享前缀只算一次，扩容到 20 槽开销极低且显著减少长句截断。
const MAX_SCORER_PATHS: usize = 20;

/// 九键滑行神经语言模型后端：优先复用真实宿主挂载在 `Session` 上的共享 `SentenceScorer`（零额外内存），
/// 在独立引擎或评测模式启用 `sentence_association.neural_keyboard` 时回退到引擎内置 `NeuralReranker`。
pub(super) enum GlideLmBackend<'a> {
    Scorer(&'a dyn SentenceScorer),
    Reranker(&'a mut NeuralReranker),
}

impl GlideLmBackend<'_> {
    fn pool_limit(&self) -> usize {
        match self {
            GlideLmBackend::Scorer(_) => MAX_SCORER_PATHS,
            GlideLmBackend::Reranker(_) => MAX_RERANK_PATHS,
        }
    }

    fn mean_log_probabilities(&mut self, context: &str, candidates: &[&str]) -> Option<Vec<f32>> {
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

fn tail_chars(text: &str, max_chars: usize) -> &str {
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
fn fetch_uncond_log_probs(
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

/// 选取进入神经打分池的候选下标（上限 `MAX_RERANK_PATHS = 12`）：
/// - 严格满足几何护栏与联合分竞争窗口；
/// - 多笔整句模式采用两轮选池，第一轮限制同一前两字前缀最多占 2 槽，避免低频 2-span 前缀乘以同音尾词
///   占满全部 12 槽把真正的高流畅度路径（如 `找我们老师`）挤出打分窗口。
fn select_neural_pool(
    candidates: &[JointNineKeyCandidate],
    is_multi_stroke: bool,
    limit: usize,
) -> Vec<usize> {
    let leader_geom = candidates[0].geom_cost;
    let leader_score = candidates[0].joint_score;
    let geom_guard = if is_multi_stroke {
        NEURAL_MULTI_GEOM_GUARD
    } else {
        NEURAL_SINGLE_GEOM_GUARD
    };
    let mut eligible: Vec<usize> = Vec::with_capacity(limit * 2);
    for (idx, cand) in candidates.iter().enumerate() {
        if cand.word.is_empty() || cand.word.is_ascii() {
            continue;
        }
        let geom_ok = idx == 0 || cand.geom_cost <= leader_geom + geom_guard;
        let score_ok = idx == 0 || cand.joint_score <= leader_score + NEURAL_SCORE_WINDOW;
        if geom_ok && score_ok {
            eligible.push(idx);
        }
    }
    if eligible.len() <= limit {
        return eligible;
    }
    let mut picked: Vec<usize> = Vec::with_capacity(limit);
    let mut deferred: Vec<usize> = Vec::new();
    if !is_multi_stroke {
        // 单笔带前文时按规范拼音分组首轮各限 2 槽，避免同读音同音字占满 12 槽而把同路径语境目标（如 `保底`/`招商`）截断在池外。
        let mut reading_counts: HashMap<&str, usize> = HashMap::with_capacity(16);
        for idx in eligible {
            let reading = candidates[idx].canonical_pinyin.as_str();
            let cnt = reading_counts.entry(reading).or_insert(0);
            if *cnt < 2 && picked.len() < limit {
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
        return picked;
    }
    let mut prefix_counts: HashMap<String, usize> = HashMap::with_capacity(16);
    for idx in eligible {
        let n_chars = candidates[idx].word.chars().count();
        let prefix_len = n_chars.saturating_sub(2).max(2);
        let prefix: String = candidates[idx].word.chars().take(prefix_len).collect();
        let cnt = prefix_counts.entry(prefix).or_insert(0);
        if *cnt < 2 && picked.len() < limit {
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
}

/// 使用随包键盘神经模型对九键滑行联合候选做语义消歧重排：
/// - 单笔且有前文时：采用贝叶斯 PMI 语境增益 `log P(w|ctx) - β·log P(w|"")`，消除静态高频词（如 `的时候/奥迪/线上/山东`）
///   在神经模型中的无条件先验双计，精准翻转同路径语境词（如 `二手/草莓/保底/招商/稍等/老是/地址/医院/超市/商店`），
///   并在 OOD 低置信度语境下自动平滑衰减以免噪声踢掉几何首位（如 `滑行`）；
/// - 多笔连滑整句时：对 12 槽多样性整句池计算整句语义流畅度，支持跨笔回溯纠错（如 `我想吃草莓`、`找我们老师`、`点一份外卖`）。
pub(super) fn rerank_joint_candidates_with_neural_lm(
    candidates: &mut [JointNineKeyCandidate],
    context: &str,
    is_multi_stroke: bool,
    backend: &mut GlideLmBackend<'_>,
    uncond_cache: &mut HashMap<String, f32>,
) -> bool {
    let trimmed_ctx = context.trim();
    let has_context = !trimmed_ctx.is_empty();
    if candidates.len() < 2 || (!has_context && !is_multi_stroke) {
        return false;
    }

    let eligible_indices = select_neural_pool(candidates, is_multi_stroke, backend.pool_limit());
    if eligible_indices.len() < 2 {
        return false;
    }

    let words: Vec<&str> = eligible_indices
        .iter()
        .map(|&idx| candidates[idx].word.as_str())
        .collect();
    let Some(cond_means) = backend.mean_log_probabilities(trimmed_ctx, &words) else {
        return false;
    };
    if cond_means.len() != eligible_indices.len() {
        return false;
    }

    // 单笔带前文采用贝叶斯 PMI 增益；多笔整句采用条件整句流畅度（结合平滑字长系数防止长句尾词差异被 1/N 过度稀释）。
    let use_pmi = has_context && !is_multi_stroke;
    let uncond_means = if use_pmi {
        fetch_uncond_log_probs(&words, backend, uncond_cache)
    } else {
        None
    };

    let mut eff_scores: Vec<f32> = Vec::with_capacity(eligible_indices.len());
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
            // 多笔整句保持每字平均对数概率（对不同字长中立），不在负值 `cond_lp` 上乘字长系数以免反罚长句。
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
        return false;
    }

    // 当所有候选在当前语境下均处于 OOD 极低概率区（如 `best_cond < -6.5`）时，线性衰减重排权重，
    // 防止模型未见过的新词/专名（如「九键也支持 + 滑行」）被无意义噪点踢下首位。
    let confidence = if use_pmi {
        ((best_cond + 7.4) / 1.8).clamp(0.18, 1.0)
    } else {
        1.0
    };
    // 无前文且仅拼出 2 字短词（如两笔合词「倒霉」「草莓」）时，静态词典整词先验远比字符 LM 的空前文概率可靠，
    // 收敛其 LM 权重以免常见拆字（如「但没」）压倒整词（如「倒霉」）；
    // 3 字及以上整句或带前文时启用完整语义流畅度权重，并按句长放大正差值 `delta` 以抵消 `1/N` 对尾词差异的稀释。
    let leader_chars = words
        .first()
        .map(|w| w.chars().count())
        .unwrap_or(0);
    let (weight, max_pen) = if use_pmi {
        (NEURAL_PMI_WEIGHT * confidence, NEURAL_PMI_MAX_PEN * confidence)
    } else if !has_context && leader_chars <= 2 {
        (0.32, 1.20)
    } else {
        let len_gain = ((leader_chars.max(2) as f32) / 2.5).powf(0.45).clamp(1.0, 1.50);
        (NEURAL_SENTENCE_WEIGHT * len_gain, NEURAL_SENTENCE_MAX_PEN)
    };

    // 单笔 PMI 模式下按「单字组」与「多字组」各自锚定最优 `best_eff`：
    // 字符级 LM 的 `mean_log_probabilities` 在多字词上包含词内高确定转移 `log P(c2|c1) ≈ -0.4`，
    // 若跨单/多字直接求差会给任意双字词（如 `模拟/得分/把你/试过`）凭空注入 ~1.5 分均值优势而劫持单字滑行；
    // 组内各自求差既完整保留 24 组多字词 PMI 消歧与单字同音/异音语境消歧，又消除跨字长均值偏差。
    for (&cand_idx, &eff) in eligible_indices.iter().zip(eff_scores.iter()) {
        if eff.is_finite() {
            let group_best = if use_pmi {
                if candidates[cand_idx].word.chars().count() <= 1 {
                    best_eff_single
                } else {
                    best_eff_multi
                }
            } else {
                best_eff
            };
            let delta = (group_best - eff).max(0.0);
            let pen = (delta * weight).min(max_pen);
            candidates[cand_idx].joint_score += pen;
        }
    }
    // 未进入本轮打分池的尾部候选按最大神经惩罚上界对齐，防止被挤到本轮最差竞争词之前。
    let tail_bump = max_pen * 0.5;
    let mut in_pool = [false; 64];
    for &idx in &eligible_indices {
        if idx < in_pool.len() {
            in_pool[idx] = true;
        }
    }
    for (idx, cand) in candidates.iter_mut().enumerate() {
        let scored = idx < in_pool.len() && in_pool[idx];
        if !scored {
            cand.joint_score += tail_bump;
        }
    }

    candidates.sort_by(|a, b| {
        a.joint_score
            .total_cmp(&b.joint_score)
            .then_with(|| b.weight.cmp(&a.weight))
            .then_with(|| a.word.cmp(&b.word))
    });
    true
}

/// 当开启模糊音时，对一组原始滑行拼音读音展开其合法模糊等价读音（如 `zao'shang -> zhao'shang`、`li'hao -> ni'hao`、`mi'han -> mi'fan`）。
///
/// 返回新增的 `(fuzzy_reading, source_digits, adjusted_geom_cost)` 列表（已去重且排除已存在的精确读音），
/// 供调用方与精确读音合并为同一批 SQLite 查词，零额外数据库往返。
pub(super) fn expand_fuzzy_glide_readings(
    seeds: &[(String, String, f32)],
    fuzzy: FuzzyPinyinOptions,
    per_seed_limit: usize,
    total_limit: usize,
) -> Vec<(String, String, f32)> {
    if fuzzy.rules == 0 || seeds.is_empty() || total_limit == 0 || per_seed_limit == 0 {
        return Vec::new();
    }
    // 仅跳过本身已作为更低代价原种子出现的精确键，绝不因高代价绕路假设占坑而丢弃真正的低代价模糊展开（如 `sen'me -> shen'me`）。
    let mut seed_best: HashMap<&str, f32> = HashMap::with_capacity(seeds.len());
    for (r, _, g) in seeds {
        let e = seed_best.entry(r.as_str()).or_insert(*g);
        if *g < *e {
            *e = *g;
        }
    }
    let mut best_by_key: HashMap<String, (String, f32)> = HashMap::with_capacity(total_limit);
    for (reading, digits, geom_cost) in seeds {
        let segs: Vec<&str> = reading.split('\'').filter(|s| !s.is_empty()).collect();
        if segs.is_empty() || segs.len() > 5 {
            continue;
        }
        let variants = fuzzy_segmentations(&segs, fuzzy, per_seed_limit + 1);
        for variant in variants {
            let fuzzy_key = variant.join("'");
            let cost = *geom_cost + FUZZY_GLIDE_PENALTY;
            if seed_best.get(fuzzy_key.as_str()).is_some_and(|&sg| sg <= cost) {
                continue;
            }
            match best_by_key.get_mut(&fuzzy_key) {
                Some(entry) => {
                    if cost < entry.1 {
                        entry.0 = digits.clone();
                        entry.1 = cost;
                    }
                }
                None => {
                    if best_by_key.len() < total_limit * 2 {
                        best_by_key.insert(fuzzy_key, (digits.clone(), cost));
                    }
                }
            }
        }
    }
    let mut out: Vec<(String, String, f32)> = best_by_key
        .into_iter()
        .map(|(k, (d, c))| (k, d, c))
        .collect();
    out.sort_by(|a, b| a.2.total_cmp(&b.2).then_with(|| a.0.cmp(&b.0)));
    out.truncate(total_limit);
    out
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::types::fuzzy_rule;

    #[test]
    fn fuzzy_glide_expansion_generates_expected_equivalents_and_skips_exact() {
        let seeds = vec![
            ("zao'shang".to_string(), "92674264".to_string(), 0.5),
            ("li'hao".to_string(), "54426".to_string(), 0.4),
            ("mi'han".to_string(), "64426".to_string(), 0.45),
        ];
        let expanded = expand_fuzzy_glide_readings(
            &seeds,
            FuzzyPinyinOptions {
                rules: fuzzy_rule::Z_ZH | fuzzy_rule::N_L | fuzzy_rule::F_H,
            },
            6,
            24,
        );
        let keys: Vec<&str> = expanded.iter().map(|(k, _, _)| k.as_str()).collect();
        assert!(keys.contains(&"zhao'shang"), "got {keys:?}");
        assert!(keys.contains(&"ni'hao"), "got {keys:?}");
        assert!(keys.contains(&"mi'fan"), "got {keys:?}");
        assert!(!keys.contains(&"zao'shang"), "不应重复输出已作为低代价精确种子的键");
    }

    #[test]
    fn fuzzy_glide_expansion_is_noop_when_rules_disabled() {
        let seeds = vec![("zao'shang".to_string(), "92674264".to_string(), 0.5)];
        let expanded = expand_fuzzy_glide_readings(
            &seeds,
            FuzzyPinyinOptions { rules: 0 },
            6,
            16,
        );
        assert!(expanded.is_empty());
    }

    #[test]
    fn fuzzy_glide_expansion_overrides_high_cost_detour_exact_seed() {
        // 模拟 `sen'me`（代价 0.50）与绕路精确种子 `shen'me`（代价 1.80）并存：
        // 模糊展开 `sen'me -> shen'me`（代价 0.74 < 1.80）不得被绕路精确键拦截。
        let seeds = vec![
            ("sen'me".to_string(), "73663".to_string(), 0.50),
            ("shen'me".to_string(), "743663".to_string(), 1.80),
        ];
        let expanded = expand_fuzzy_glide_readings(
            &seeds,
            FuzzyPinyinOptions {
                rules: fuzzy_rule::S_SH,
            },
            6,
            16,
        );
        let hit = expanded.iter().find(|(k, _, _)| k == "shen'me");
        assert!(hit.is_some(), "低代价模糊展开应覆盖绕路精确键，got={expanded:?}");
        assert!(hit.unwrap().2 < 1.0);
    }

    struct MockScorer {
        cond: HashMap<String, f32>,
        uncond: HashMap<String, f32>,
    }

    impl SentenceScorer for MockScorer {
        fn log_probabilities(&self, context: &str, candidates: &[&str]) -> Vec<f32> {
            let table = if context.is_empty() {
                &self.uncond
            } else {
                &self.cond
            };
            candidates
                .iter()
                .map(|w| table.get(*w).copied().unwrap_or(-8.0))
                .collect()
        }
    }

    fn cand(word: &str, py: &str, geom: f32, score: f32) -> JointNineKeyCandidate {
        JointNineKeyCandidate {
            word: word.to_owned(),
            canonical_pinyin: py.to_owned(),
            digits: "3494".to_owned(),
            weight: 100_000,
            geom_cost: geom,
            joint_score: score,
            fuzzy: false,
        }
    }

    #[test]
    fn neural_pmi_disambiguates_same_path_and_respects_geometry_guard() {
        let scorer = MockScorer {
            cond: HashMap::from([
                ("第一".to_string(), -5.2),
                ("地址".to_string(), -3.1),
                ("偏离强词".to_string(), -1.5),
            ]),
            uncond: HashMap::from([
                ("第一".to_string(), -3.4),
                ("地址".to_string(), -4.8),
                ("偏离强词".to_string(), -5.0),
            ]),
        };
        let mut backend = GlideLmBackend::Scorer(&scorer);
        let mut cache = HashMap::new();
        let mut list = vec![
            cand("第一", "di'yi", 0.85, -0.50),
            cand("地址", "di'zhi", 0.87, -0.15),
            // 几何代价超出单笔护栏 0.55（0.85 + 0.55 = 1.40），即便语义极强也不得抢首位
            cand("偏离强词", "pian'li", 1.85, 0.30),
        ];
        assert!(rerank_joint_candidates_with_neural_lm(
            &mut list,
            "把你的收货",
            false,
            &mut backend,
            &mut cache,
        ));
        assert_eq!(list[0].word, "地址", "同路径语境词应经 PMI 翻盘至首位");
        assert_ne!(list[0].word, "偏离强词", "超出几何护栏的候选不得推翻清晰轨迹");
        assert!(cache.contains_key("地址"), "无条件概率应写入缓存避免重复推理");
    }

    #[test]
    fn multi_stroke_pool_diversity_protects_distinct_prefixes() {
        // 构造前 12 条均由 4 个低频前缀各自 ×3 尾词占满、第 13 条才是 `找我们老师` 的候选列表：
        // 前缀多样性选池应确保 `找我们老师` 进入 12 槽打分池。
        let mut list = Vec::new();
        for (i, pref) in ["先问", "献吻", "小文", "站稳"].iter().enumerate() {
            for (j, tail) in ["老是", "老师", "考试"].iter().enumerate() {
                list.push(cand(
                    &format!("{pref}{tail}"),
                    "xian'wen'lao'shi",
                    2.0,
                    -0.5 + (i * 3 + j) as f32 * 0.05,
                ));
            }
        }
        list.push(cand("找我们老师", "zhao'wo'men'lao'shi", 2.4, 0.25));
        let pool = select_neural_pool(&list, true, MAX_RERANK_PATHS);
        assert_eq!(pool.len(), MAX_RERANK_PATHS);
        assert!(
            pool.iter().any(|&idx| list[idx].word == "找我们老师"),
            "多笔多样性选池应保住不同前缀候选，实际池={:?}",
            pool.iter().map(|&i| &list[i].word).collect::<Vec<_>>()
        );
    }

    #[test]
    fn single_stroke_pool_diversity_protects_distinct_readings() {
        // 构造前 12 条被 4 个读音各占 3 个同音字填满、第 13 条才是 `保底 (bao'di)` 的单笔候选列表：
        // 单笔按规范拼音每读音首轮限 2 槽，应确保 `保底` 进入 12 槽神经打分池。
        let mut list = Vec::new();
        for (i, (py, words)) in [
            ("ao'di", ["奥迪", "奥地", "凹地"]),
            ("cao'mei", ["草莓", "草眉", "槽眉"]),
            ("cao'di", ["草地", "操地", "槽底"]),
            ("bao'dao", ["报道", "报到", "宝岛"]),
        ]
        .iter()
        .enumerate()
        {
            for (j, word) in words.iter().enumerate() {
                list.push(cand(
                    word,
                    py,
                    1.0,
                    -0.4 + (i * 3 + j) as f32 * 0.05,
                ));
            }
        }
        list.push(cand("保底", "bao'di", 1.02, 0.30));
        let pool = select_neural_pool(&list, false, MAX_RERANK_PATHS);
        assert_eq!(pool.len(), MAX_RERANK_PATHS);
        assert!(
            pool.iter().any(|&idx| list[idx].word == "保底"),
            "单笔多样性选池应保住不同读音候选，实际池={:?}",
            pool.iter().map(|&i| &list[i].word).collect::<Vec<_>>()
        );
    }
}
