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
pub(super) use crate::glide_lm::GlideLmBackend;
use crate::glide_lm::score_neural_penalties;
use crate::pinyin::fuzzy::fuzzy_segmentations;
use crate::types::FuzzyPinyinOptions;

/// 模糊音滑行读音相对精确读音的温和几何罚分：保证精确匹配仍优先，同时允许高频模糊目标词顺利进入前排。
pub(super) const FUZZY_GLIDE_PENALTY: f32 = 0.14;

/// 单笔上下文消歧的几何护栏：同路径同码竞争词（如 `地址/第一`、`二手/的时候`、`招商/线上`）的几何差均在 `<= 0.55` 内，
/// 收紧护栏可杜绝偏离路径的 4 字词（如 `喜欢小米`）混入打分池污染基准分。
const NEURAL_SINGLE_GEOM_GUARD: f32 = 0.55;
/// 多笔连滑整句重排的几何护栏：允许不同切分路径（如 `点一份外卖` vs `点阵外卖`、`找我们老师` vs `先问老师`）同池竞争。
const NEURAL_MULTI_GEOM_GUARD: f32 = 1.15;
/// 联合分竞争窗口：在几何护栏内，与首位联合分差 `<= 4.20` 的候选进入神经打分池。
const NEURAL_SCORE_WINDOW: f32 = 4.20;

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
    // 三阶段选池（广度保护不同前缀 -> 主前缀深度保护第 2–5 尾词 -> 空槽顺序补齐），
    // 既阻止少数低频前缀占满打分池，又保证最优主前缀的第 3/4 尾词（如「我想吃草莓」「找我们老师」）进入神经终审。
    let mut meta: Vec<(usize, String, String)> = Vec::with_capacity(eligible.len());
    let mut prefix_ranks: HashMap<String, usize> = HashMap::with_capacity(16);
    for idx in eligible {
        let chars: Vec<char> = candidates[idx].word.chars().collect();
        let n_chars = chars.len();
        let prefix_len = n_chars.saturating_sub(2).max(2).min(n_chars);
        let prefix: String = chars[..prefix_len].iter().collect();
        let suffix_len = if n_chars >= 5 { 3 } else { 2 }.min(n_chars);
        let suffix: String = chars[n_chars - suffix_len..].iter().collect();
        let next_rank = prefix_ranks.len();
        prefix_ranks.entry(prefix.clone()).or_insert(next_rank);
        meta.push((idx, prefix, suffix));
    }

    let mut prefix_counts: HashMap<String, usize> = HashMap::with_capacity(16);
    let mut suffix_counts: HashMap<String, usize> = HashMap::with_capacity(16);
    // 放宽单尾词上限：末笔为清晰多字词（如「买水果」）时允许多个不同前序前缀同时带该尾词进入终审，
    // 避免「去超市买水果」等第 5+ 前缀被 `suffix_cap = 4` 误拦截而让槽位浪费在弱尾词（如「求婚/蔬果」）上。
    let suffix_cap = if limit >= 24 {
        ((limit * 2) / 3).max(12)
    } else {
        (limit / 2).max(5)
    };
    let breadth_budget = if limit >= 24 {
        9
    } else if limit >= 16 {
        8
    } else {
        (limit * 2 / 3).max(6).min(limit)
    };
    let mut used = vec![false; meta.len()];

    // 1) 广度优先：前 `breadth_budget` 个不同前缀各取 1 槽。
    for (m_idx, (idx, prefix, suffix)) in meta.iter().enumerate() {
        if picked.len() >= breadth_budget {
            break;
        }
        let n_chars = candidates[*idx].word.chars().count();
        let p_cnt = prefix_counts.get(prefix).copied().unwrap_or(0);
        let s_ok = n_chars < 4 || suffix_counts.get(suffix).copied().unwrap_or(0) < suffix_cap;
        if p_cnt == 0 && s_ok {
            *prefix_counts.entry(prefix.clone()).or_insert(0) += 1;
            if n_chars >= 4 {
                *suffix_counts.entry(suffix.clone()).or_insert(0) += 1;
            }
            picked.push(*idx);
            used[m_idx] = true;
        }
    }

    if limit >= 24 {
        // 24–28 槽大池采用分层轮转（Round-Robin）扩深：
        // - 广度 9 槽：覆盖第 9 主前缀（如「去超市买+水果」）；
        // - 28 槽（宿主 ONNX）：深度 2–3 覆盖前 8 主前缀，深度 4+ 覆盖前 4 主前缀；
        // - 24 槽（内置九键模型）：深度 2–3 覆盖前 7 主前缀（保住「找我们+老师」），深度 4+ 覆盖前 3 主前缀（保住「我想吃+草莓」）。
        let deep_width = if limit >= 28 { 8 } else { 7 };
        let extra_depth_width = if limit >= 28 { 4 } else { 3 };
        for target_depth in 2..=5usize {
            let max_rank = match target_depth {
                2 | 3 => deep_width,
                _ => extra_depth_width,
            };
            for (m_idx, (idx, prefix, suffix)) in meta.iter().enumerate() {
                if picked.len() >= limit {
                    break;
                }
                if used[m_idx] {
                    continue;
                }
                let p_rank = prefix_ranks.get(prefix).copied().unwrap_or(usize::MAX);
                if p_rank >= max_rank {
                    continue;
                }
                let p_cnt = prefix_counts.get(prefix).copied().unwrap_or(0);
                let n_chars = candidates[*idx].word.chars().count();
                let s_ok =
                    n_chars < 4 || suffix_counts.get(suffix).copied().unwrap_or(0) < suffix_cap;
                if p_cnt < target_depth && s_ok {
                    *prefix_counts.entry(prefix.clone()).or_insert(0) += 1;
                    if n_chars >= 4 {
                        *suffix_counts.entry(suffix.clone()).or_insert(0) += 1;
                    }
                    picked.push(*idx);
                    used[m_idx] = true;
                }
            }
        }
    } else {
        let top_prefix_cap = if limit >= 16 { 5 } else { 4 };
        // 2a) 优先回填前三主前缀（`p_rank < 3`）至 `top_prefix_cap` 槽，防止后续弱前缀次优尾词抢占主前缀第 3/4 尾词席位。
        for (m_idx, (idx, prefix, suffix)) in meta.iter().enumerate() {
            if picked.len() >= limit {
                break;
            }
            if used[m_idx] {
                continue;
            }
            let p_rank = prefix_ranks.get(prefix).copied().unwrap_or(usize::MAX);
            if p_rank >= 3 {
                continue;
            }
            let p_cnt = prefix_counts.get(prefix).copied().unwrap_or(0);
            let n_chars = candidates[*idx].word.chars().count();
            let s_ok =
                n_chars < 4 || suffix_counts.get(suffix).copied().unwrap_or(0) < suffix_cap;
            if p_cnt < top_prefix_cap && s_ok {
                *prefix_counts.entry(prefix.clone()).or_insert(0) += 1;
                if n_chars >= 4 {
                    *suffix_counts.entry(suffix.clone()).or_insert(0) += 1;
                }
                picked.push(*idx);
                used[m_idx] = true;
            }
        }

        // 2b) 其余前缀补槽（`limit >= 16` 允许至 3 槽），仍遵守后缀上限。
        let other_prefix_cap = if limit >= 16 { 3 } else { 2 };
        for (m_idx, (idx, prefix, suffix)) in meta.iter().enumerate() {
            if picked.len() >= limit {
                break;
            }
            if used[m_idx] {
                continue;
            }
            let p_cnt = prefix_counts.get(prefix).copied().unwrap_or(0);
            let n_chars = candidates[*idx].word.chars().count();
            let s_ok =
                n_chars < 4 || suffix_counts.get(suffix).copied().unwrap_or(0) < suffix_cap;
            if p_cnt < other_prefix_cap && s_ok {
                *prefix_counts.entry(prefix.clone()).or_insert(0) += 1;
                if n_chars >= 4 {
                    *suffix_counts.entry(suffix.clone()).or_insert(0) += 1;
                }
                picked.push(*idx);
                used[m_idx] = true;
            }
        }
    }

    // 3) 空槽补齐：按原始综合排序顺序填满剩余席位。
    for (m_idx, (idx, _, _)) in meta.iter().enumerate() {
        if picked.len() >= limit {
            break;
        }
        if !used[m_idx] {
            picked.push(*idx);
        }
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

    let eligible_indices = select_neural_pool(
        candidates,
        is_multi_stroke,
        backend.nine_key_pool_limit_for(is_multi_stroke),
    );
    if eligible_indices.len() < 2 {
        return false;
    }

    let words: Vec<&str> = eligible_indices
        .iter()
        .map(|&idx| candidates[idx].word.as_str())
        .collect();
    let Some((penalties, tail_bump)) =
        score_neural_penalties(&words, trimmed_ctx, is_multi_stroke, backend, uncond_cache)
    else {
        return false;
    };
    if super::glide::nk_diagnose_enabled() {
        let items: Vec<String> = eligible_indices
            .iter()
            .zip(penalties.iter())
            .map(|(&idx, &p)| {
                format!(
                    "{}(pre={:.2}+lm={:.2}={:.2})",
                    candidates[idx].word,
                    candidates[idx].joint_score,
                    p,
                    candidates[idx].joint_score + p
                )
            })
            .collect();
        super::glide::nk_diag_log(&format!(
            "[NK_DIAG_LM] multi={is_multi_stroke} ctx={trimmed_ctx:?} tail_bump={tail_bump:.2} pool({})={items:?}",
            eligible_indices.len()
        ));
    }

    for (&cand_idx, &pen) in eligible_indices.iter().zip(penalties.iter()) {
        candidates[cand_idx].joint_score += pen;
    }
    // 未进入本轮打分池的尾部候选按最大神经惩罚上界对齐，防止被挤到本轮最差竞争词之前。
    let mut in_pool = vec![false; candidates.len()];
    for &idx in &eligible_indices {
        if idx < in_pool.len() {
            in_pool[idx] = true;
        }
    }
    for (idx, cand) in candidates.iter_mut().enumerate() {
        if !in_pool[idx] {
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
    use crate::lattice::neural::MAX_RERANK_PATHS;
    use crate::ordering::SentenceScorer;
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
            is_oov_synthesized: false,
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

    #[test]
    fn multi_stroke_pool_diversity_protects_distinct_suffixes() {
        // 构造前 12 条均以前缀各异、但全部共享尾段「卖水果」的 6 字候选占满，第 13 条才是「去超市买水果」：
        // 多笔选池应对长句同后缀设上限，确保「去超市买水果」进入 12 槽神经打分池而不吃池外尾罚。
        let mut list = Vec::new();
        let prefixes = [
            "去表示", "如表示", "去超市", "如超市", "区表示", "去标识",
            "入表示", "去便是", "取表示", "去潮湿", "区超市", "入超市",
        ];
        for (i, pref) in prefixes.iter().enumerate() {
            list.push(cand(
                &format!("{pref}卖水果"),
                "qu'chao'shi'mai'shui'guo",
                2.18,
                -0.6 + i as f32 * 0.05,
            ));
        }
        list.push(cand("去超市买水果", "qu'chao'shi'mai'shui'guo", 2.18, 0.35));
        let pool = select_neural_pool(&list, true, MAX_RERANK_PATHS);
        assert_eq!(pool.len(), MAX_RERANK_PATHS);
        assert!(
            pool.iter().any(|&idx| list[idx].word == "去超市买水果"),
            "多笔后缀多样性保护应阻止单一错尾占满 12 槽，实际池={:?}",
            pool.iter().map(|&i| &list[i].word).collect::<Vec<_>>()
        );
    }

    #[test]
    fn multi_stroke_pool_allows_top_prefix_third_and_fourth_tail_words() {
        // 模拟前 2 个主前缀各有 4 个尾词（目标词位于第 3、4 位），后续另有 9 个弱前缀各占 2 槽（共 18 条）：
        // 20 槽打分池在保证前 6–8 个不同前缀广度的同时，必须允许主前缀的第 3/4 个尾词进入神经终审，不能被前 2 槽硬限踢出。
        let mut list = Vec::new();
        for (j, tail) in ["奥迪", "报废", "保底", "草莓"].iter().enumerate() {
            list.push(cand(
                &format!("我想吃{tail}"),
                "wo'xiang'chi'cao'mei",
                2.0,
                -0.6 + j as f32 * 0.25,
            ));
        }
        for (j, tail) in ["老是", "考试", "看似", "老师"].iter().enumerate() {
            list.push(cand(
                &format!("找我们{tail}"),
                "zhao'wo'men'lao'shi",
                2.0,
                -0.4 + j as f32 * 0.25,
            ));
        }
        for (i, pref) in [
            "我想比", "我相比", "我想爱", "我想次", "小我们", "先我们", "先问", "小文", "站稳",
        ]
        .iter()
        .enumerate()
        {
            for (j, tail) in ["老是", "考试"].iter().enumerate() {
                list.push(cand(
                    &format!("{pref}{tail}"),
                    "weak'prefix",
                    2.1,
                    -0.35 + (i * 2 + j) as f32 * 0.03,
                ));
            }
        }
        list.sort_by(|a, b| a.joint_score.total_cmp(&b.joint_score));
        let pool = select_neural_pool(&list, true, 20);
        let picked_words: Vec<&str> = pool.iter().map(|&i| list[i].word.as_str()).collect();
        assert!(
            picked_words.contains(&"我想吃草莓"),
            "主前缀第 4 尾词「我想吃草莓」必须进入 20 槽池: {picked_words:?}"
        );
        assert!(
            picked_words.contains(&"找我们老师"),
            "主前缀第 4 尾词「找我们老师」必须进入 20 槽池: {picked_words:?}"
        );
    }

    #[test]
    fn multi_stroke_pool_allows_fourth_prefix_third_tail_when_limit_at_least_16() {
        let mut list = Vec::new();
        for (i, pref) in ["一般我们", "小我们", "先我们"].iter().enumerate() {
            for (j, tail) in ["考试", "老是", "看似"].iter().enumerate() {
                list.push(cand(
                    &format!("{pref}{tail}"),
                    "prefix'wo'men",
                    2.0,
                    -0.8 + (i * 3 + j) as f32 * 0.04,
                ));
            }
        }
        for (j, tail) in ["考试", "老是", "老师"].iter().enumerate() {
            list.push(cand(
                &format!("找我们{tail}"),
                "zhao'wo'men'lao'shi",
                2.0,
                -0.3 + j as f32 * 0.05,
            ));
        }
        for i in 0..10 {
            list.push(cand(
                &format!("弱前缀{i}词"),
                "weak'tail",
                2.1,
                -0.25 + i as f32 * 0.03,
            ));
        }
        list.sort_by(|a, b| a.joint_score.total_cmp(&b.joint_score));
        let pool = select_neural_pool(&list, true, 20);
        let picked_words: Vec<&str> = pool.iter().map(|&i| list[i].word.as_str()).collect();
        assert!(
            picked_words.contains(&"找我们老师"),
            "20+ 槽多笔池中第 4 前缀第 3 尾词「找我们老师」应入选: {picked_words:?}"
        );
    }

    #[test]
    fn multi_stroke_large_pool_protects_fourth_and_eighth_prefix_via_round_robin() {
        // 模拟宿主 ONNX 28 槽大池下：
        // 1) 前 7 个高频前缀各有 5 个尾词，第 8 主前缀（`p_rank = 7`）「找我们」的第 3 尾词「老师」必须靠分层轮转进入 28 槽池；
        // 2) 前 4 主前缀的第 4 尾词亦在余槽中获得保留。
        let mut list = Vec::new();
        for (i, pref) in [
            "先问", "小文", "站稳", "献吻", "小雯", "小我们", "先我们",
        ]
        .iter()
        .enumerate()
        {
            for (j, tail) in ["老是", "考试", "看似", "蓝狮", "劳什"].iter().enumerate() {
                list.push(cand(
                    &format!("{pref}{tail}"),
                    "prefix'tail",
                    2.0,
                    -0.95 + (i * 5 + j) as f32 * 0.02,
                ));
            }
        }
        for (j, tail) in ["考试", "老是", "老师"].iter().enumerate() {
            list.push(cand(
                &format!("找我们{tail}"),
                "zhao'wo'men'lao'shi",
                2.0,
                -0.20 + j as f32 * 0.05,
            ));
        }
        list.sort_by(|a, b| a.joint_score.total_cmp(&b.joint_score));
        let pool = select_neural_pool(&list, true, crate::glide_lm::MAX_SCORER_PATHS);
        let picked_words: Vec<&str> = pool.iter().map(|&i| list[i].word.as_str()).collect();
        assert!(
            picked_words.contains(&"找我们老师"),
            "28 槽分层轮转池应保住第 8 主前缀第 3 尾词「找我们老师」进入神经打分池: {picked_words:?}"
        );
        assert!(
            picked_words.contains(&"先问蓝狮"),
            "28 槽分层轮转池应同时保留首主前缀第 4 尾词: {picked_words:?}"
        );
    }

    #[test]
    fn multi_stroke_24_pool_protects_top_prefix_fourth_tail_and_common_suffix_ninth_prefix() {
        // 1) 首位主前缀第 4 尾词（「我想吃草莓」）在 24 槽九键多笔池中不得被其他弱前缀饿死；
        let mut list = vec![
            cand("我想吃报废", "wo'xiang'chi'bao'fei", 2.0, -0.63),
            cand("我想吃奥迪", "wo'xiang'chi'ao'di", 2.0, -0.49),
            cand("我想吃保底", "wo'xiang'chi'bao'di", 2.0, -0.39),
            cand("我想吃草莓", "wo'xiang'chi'cao'mei", 2.0, -0.27),
        ];
        for (i, pref) in [
            "我想比", "我相比", "我想才", "我想次", "我想此", "我想哎", "我想必",
        ]
        .iter()
        .enumerate()
        {
            for (j, tail) in ["报废", "奥迪", "保底"].iter().enumerate() {
                list.push(cand(
                    &format!("{pref}{tail}"),
                    "wo'xiang'weak",
                    2.0,
                    0.10 + (i * 3 + j) as f32 * 0.05,
                ));
            }
        }
        list.sort_by(|a, b| a.joint_score.total_cmp(&b.joint_score));
        let pool = select_neural_pool(&list, true, crate::glide_lm::MULTI_STROKE_RERANKER_PATHS);
        let picked_words: Vec<&str> = pool.iter().map(|&i| list[i].word.as_str()).collect();
        assert!(
            picked_words.contains(&"我想吃草莓"),
            "24 槽九键多笔池应保住首位主前缀第 4 尾词「我想吃草莓」: {picked_words:?}"
        );

        // 2) 第 9 主前缀共享高频尾词（「去超市买水果」）不得被过窄的 `suffix_cap` 误拦。
        let mut suffix_list = Vec::new();
        for (i, pref) in [
            "去表示", "普遍是", "去便是", "如表示", "区表示", "取表示", "入表示", "如便是",
            "去超市",
        ]
        .iter()
        .enumerate()
        {
            suffix_list.push(cand(
                &format!("{pref}买水果"),
                "qu'prefix'mai'shui'guo",
                2.0,
                3.0 + i as f32 * 0.12,
            ));
            suffix_list.push(cand(
                &format!("{pref}买求婚"),
                "qu'prefix'mai'qiu'hun",
                2.0,
                3.9 + i as f32 * 0.12,
            ));
        }
        suffix_list.sort_by(|a, b| a.joint_score.total_cmp(&b.joint_score));
        let suffix_pool = select_neural_pool(
            &suffix_list,
            true,
            crate::glide_lm::MULTI_STROKE_RERANKER_PATHS,
        );
        let suffix_words: Vec<&str> = suffix_pool
            .iter()
            .map(|&i| suffix_list[i].word.as_str())
            .collect();
        assert!(
            suffix_words.contains(&"去超市买水果"),
            "24 槽九键多笔池中共享真实尾词的第 9 主前缀「去超市买水果」不应被 suffix_cap 拦截: {suffix_words:?}"
        );
    }
}
