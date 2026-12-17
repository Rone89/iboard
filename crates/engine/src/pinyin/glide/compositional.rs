//! 26 键长笔画双段组合词滑行桥接（Compositional Split-Stroke）：
//!
//! 针对 3–4 字及以上长词（如 `谷歌邮箱 = guge + youxiang`、`快递单号 = kuaidi + danhao`、
//! `早上好 = zaoshang + hao`、`明天见 = mingtian + jian` 以及任何未作为整体收录进 `msime-glide.bin` 的常用组合）：
//! 1. 仅在长笔画（弧长 `>= 10.5` 键且采样点 `>= 24`）时启动，短词零额外开销；
//! 2. 分别对轨迹前段（从 `0` 出发的前缀 DP）与后段（倒推至 `last` 的后缀 DP）在 `msime-glide.bin`
//!    1–2 音节词桶中按 5 个弧长分带各自保留最优候选，避免短前缀挤掉真实半词；
//! 3. 将采样区间衔接顺畅的前后半词拼接，统一交由整笔 `score_pinyin_dual_bounded`（位置 DP + SHARK2/DTW）
//!    严格复评，保证与整词直评同一几何量纲且零误报。

use super::lexicon::LEXICON_NEAR_DISTANCE;
use super::*;

/// 启动双段组合桥接的最小笔画弧长（键宽单位）与最少采样点数；
/// 仅在超长 3–4 字笔画（弧长 `>= 28.0` 键）上启动，彻底不触碰日常 2 字词（含 `shaodeng`）。
const MIN_COMPOSITIONAL_ARC_LEN: f32 = 28.0;
const MIN_COMPOSITIONAL_SAMPLES: usize = 56;
/// 切分弧长分带数（覆盖 12%..88% 的任意 1+2 / 2+2 / 2+1 / 3+1 比例）。
const SPLIT_ZONES: usize = 5;
/// 每个分带保留的前半词 / 后半词数量上限。
const TOP_PER_ZONE: usize = 8;
/// 主起止锚点（最近 2 键）与次锚点（第 3 键）每个 `(first, last)` 桶内最多扫描的 1–2 音节词条数。
const PRIMARY_BUCKET_CAP: usize = 260;
const SECONDARY_BUCKET_CAP: usize = 64;
/// 最终送入整笔 `score_pinyin_dual_bounded` 复评的最大拼接候选数。
const MAX_JOINED_CANDIDATES: usize = 32;
/// 组合桥接的总时间预算（毫秒，release 模式），避免长笔画抬手卡顿。
const COMPOSITIONAL_BUDGET_MS: u64 = 5;
/// 允许至多 2 个极端大角度切弯（如 30% 圆角）内侧字母脱出 `reach` 时的发现期松弛罚分（复评仍走严格整笔双通道）。
const RELAXED_SKIP_PENALTY: f32 = 1.65;
/// 前/后缀发现阶段过滤极生僻 1–2 字杂词的量化词频下限（`weight >= ~760`），避免生僻杂词挤掉常用半词。
const MIN_HALF_WEIGHT_Q: u16 = 3400;
/// 前/后缀发现阶段单字母内侧对齐代价封顶与连线折减系数：既缓和 23%–30% 发卡切弯，又保持对跳弯词的几何区分度。
const DISCOVERY_ALIGN_CAP: f32 = 2.6;
const DISCOVERY_LINE_SCALE: f32 = 0.65;
const SUB_ARC_RATIO_SCALE: f32 = 2.5;

#[derive(Clone)]
struct HalfMatch<'a> {
    letters: &'a str,
    split_idx: usize,
    edge_letter: usize,
    dp_cost: f32,
    rank_score: f32,
    weight_q: u16,
    syms: u8,
}

impl GlideMatcher {
    /// 长笔画双段组合词召回：在 `msime-glide.bin` 1–2 音节高频词上做带子段弧长门控的前向/后向分带 DP 并拼接，
    /// 全部拼接候选经由整笔 `score_pinyin_dual_bounded` 统一精评，且受已有最优几何代价 `initial_cutoff` 约束不干扰干净短词。
    pub fn score_compositional_two_part(
        &self,
        bin: &GlideLexiconBin,
        limit: usize,
        mode: GlideDecodeMode,
        initial_cutoff: f32,
    ) -> Vec<GlideHypothesis> {
        let count = self.decoder.count;
        if limit == 0
            || mode != GlideDecodeMode::Final
            || bin.quanpin_entry_count() == 0
            || count < MIN_COMPOSITIONAL_SAMPLES
            || self.stroke_arc_len < MIN_COMPOSITIONAL_ARC_LEN
        {
            return Vec::new();
        }

        let last = count - 1;
        let min_split = (count * 12 / 100).max(3);
        let max_split = (count * 88 / 100).min(last.saturating_sub(3));
        if min_split >= max_split {
            return Vec::new();
        }

        // 预计算整笔累计弧长表，供前/后缀候选 O(1) 检验子段弧长比例。
        let mut cum_arc = [0.0f32; MAX_SAMPLES];
        for i in 1..count {
            let a = self.decoder.samples_xy[i - 1];
            let b = self.decoder.samples_xy[i];
            cum_arc[i] = cum_arc[i - 1] + ((b.0 - a.0).powi(2) + (b.1 - a.1).powi(2)).sqrt();
        }
        let total_arc = cum_arc[last].max(1.0);

        // 统计轨迹前段 / 后段宽松可达掩码（包含 2.45 键宽半径），供 O(1) 剪枝。
        let split_hi_for_left = (count * 88 / 100).min(last);
        let split_lo_for_right = (count * 12 / 100).max(1);
        let (left_near_mask, left_end_mask) =
            self.span_masks(0..=split_hi_for_left, min_split..=max_split);
        let (right_near_mask, right_start_mask) =
            self.span_masks(split_lo_for_right..=last, min_split..=max_split);

        let mut left_zones: [Vec<HalfMatch<'_>>; SPLIT_ZONES] = std::array::from_fn(|_| Vec::new());
        let mut right_zones: [Vec<HalfMatch<'_>>; SPLIT_ZONES] = std::array::from_fn(|_| Vec::new());
        let mut dp_rows = [[f32::INFINITY; MAX_SAMPLES]; 2];
        let debug_scale: u64 = if cfg!(debug_assertions) { 8 } else { 1 };
        let half_budget = std::time::Duration::from_millis((COMPOSITIONAL_BUDGET_MS / 2) * debug_scale);
        let started_left = std::time::Instant::now();

        // 1. 前半词分带检索：`first` 贴近起点，`end_letter` 贴近中段切分区。
        let start_letters: Vec<(usize, f32)> = self.sorted_mask_letters(self.lex_start_mask, self.start_point);
        let mut left_evals = 0usize;
        'left_scan: for (anchor_rank, &(first, _)) in start_letters.iter().take(3).enumerate() {
            // 外层提前过滤不在严格起点的首字母，跳过整组 26 个无效桶。
            if self.decoder.reach[first].first() != Some(&0) {
                continue;
            }
            let cap = if anchor_rank < 2 { PRIMARY_BUCKET_CAP } else { SECONDARY_BUCKET_CAP };
            for end_letter in 0..26usize {
                if (left_end_mask & (1u32 << end_letter)) == 0 {
                    continue;
                }
                let Some(max_end_at) = self.decoder.reach[end_letter]
                    .iter()
                    .rev()
                    .find(|&&j| j >= min_split && j <= max_split)
                    .copied()
                else {
                    continue;
                };
                if (anchor_rank > 0 || left_evals >= 1024)
                    && started_left.elapsed() >= half_budget
                {
                    break 'left_scan;
                }
                bin.for_each_quanpin_bucket_by_syms(
                    first,
                    end_letter,
                    left_near_mask,
                    2,
                    MIN_HALF_WEIGHT_Q,
                    cap,
                    |letters, weight_q, syms| {
                        left_evals += 1;
                        if let Some((split_idx, dp_cost)) = self.score_prefix_to_interior_with_rows(
                            letters,
                            min_split,
                            max_end_at,
                            &cum_arc,
                            &mut dp_rows,
                        ) {
                            let zone = split_zone(split_idx, min_split, max_split);
                            // 同分带内按几何代价扣除词频先验与跨度偏置，避免生僻词/单字挤掉高频双字前半词。
                            let freq_bonus = (f32::from(weight_q) / 512.0) * 0.25
                                + f32::from(syms.saturating_sub(1)) * 0.85;
                            let rank_score = dp_cost - freq_bonus;
                            push_zone_top(
                                &mut left_zones[zone],
                                HalfMatch {
                                    letters,
                                    split_idx,
                                    edge_letter: end_letter,
                                    dp_cost,
                                    rank_score,
                                    weight_q,
                                    syms,
                                },
                                TOP_PER_ZONE,
                            );
                        }
                    },
                );
            }
        }

        // 2. 后半词分带检索：`last_letter` 贴近终点，`start_letter` 贴近中段切分区。
        let started_right = std::time::Instant::now();
        let end_letters: Vec<(usize, f32)> = self.sorted_mask_letters(self.lex_end_mask, self.end_point);
        let mut right_evals = 0usize;
        'right_scan: for (anchor_rank, &(last_letter, _)) in end_letters.iter().take(3).enumerate() {
            if self.decoder.reach[last_letter].last() != Some(&last) {
                continue;
            }
            let cap = if anchor_rank < 2 { PRIMARY_BUCKET_CAP } else { SECONDARY_BUCKET_CAP };
            for start_letter in 0..26usize {
                if (right_start_mask & (1u32 << start_letter)) == 0 {
                    continue;
                }
                let Some(min_start_at) = self.decoder.reach[start_letter]
                    .iter()
                    .find(|&&j| j >= min_split && j <= max_split)
                    .copied()
                else {
                    continue;
                };
                if (anchor_rank > 0 || right_evals >= 1024)
                    && started_right.elapsed() >= half_budget
                {
                    break 'right_scan;
                }
                bin.for_each_quanpin_bucket_by_syms(
                    start_letter,
                    last_letter,
                    right_near_mask,
                    2,
                    MIN_HALF_WEIGHT_Q,
                    cap,
                    |letters, weight_q, syms| {
                        right_evals += 1;
                        if let Some((split_idx, dp_cost)) = self.score_suffix_from_interior_with_rows(
                            letters,
                            min_start_at,
                            max_split,
                            &cum_arc,
                            total_arc,
                            &mut dp_rows,
                        ) {
                            let zone = split_zone(split_idx, min_split, max_split);
                            let freq_bonus = (f32::from(weight_q) / 512.0) * 0.25
                                + f32::from(syms.saturating_sub(1)) * 0.85;
                            let rank_score = dp_cost - freq_bonus;
                            push_zone_top(
                                &mut right_zones[zone],
                                HalfMatch {
                                    letters,
                                    split_idx,
                                    edge_letter: start_letter,
                                    dp_cost,
                                    rank_score,
                                    weight_q,
                                    syms,
                                },
                                TOP_PER_ZONE,
                            );
                        }
                    },
                );
            }
        }

        // 3. 汇总去重前后半词并按桥接段几何代价精选 Top-N 拼接对。
        let left_pool = flatten_zones(left_zones);
        let right_pool = flatten_zones(right_zones);
        if left_pool.is_empty() || right_pool.is_empty() {
            return Vec::new();
        }

        let mut joined: Vec<(String, f32)> = Vec::with_capacity(64);
        for l in &left_pool {
            for r in &right_pool {
                let total_len = l.letters.len() + r.letters.len();
                // 仅组合 9 字母以上、至少 3 音节的真实长词，避免 2 字短词被假 3 音节拆词反超。
                if !(9..=MAX_GLIDE_LETTERS).contains(&total_len) {
                    continue;
                }
                if l.syms + r.syms < 3 {
                    continue;
                }
                // 前半词落点必须在后半词起点之前（允许 2 采样点的微小重叠或同辅音共点）。
                if l.split_idx > r.split_idx + 2 {
                    continue;
                }
                // 前后切点之间跨度不能超过整笔的 35%，防止中间漏掉一整段字母。
                let gap = r.split_idx.saturating_sub(l.split_idx);
                if gap > (count * 35 / 100).max(10) {
                    continue;
                }
                let bridge = self.bridge_cost(l.edge_letter, l.split_idx, r.edge_letter, r.split_idx);
                if !bridge.is_finite() {
                    continue;
                }
                let joint_freq = (f32::from(l.weight_q) + f32::from(r.weight_q)) / 512.0 * 0.28;
                let est_cost = l.dp_cost + r.dp_cost + bridge - joint_freq;
                let mut combined = String::with_capacity(total_len);
                combined.push_str(l.letters);
                combined.push_str(r.letters);
                if let Some(existing) = joined.iter_mut().find(|(w, _)| w == &combined) {
                    existing.1 = existing.1.min(est_cost);
                } else {
                    joined.push((combined, est_cost));
                }
            }
        }
        joined.sort_by(|a, b| a.1.total_cmp(&b.1).then_with(|| a.0.cmp(&b.0)));
        joined.truncate(MAX_JOINED_CANDIDATES);

        // 4. 全部候选统一通过整笔 `score_pinyin_dual_bounded`（精确位置 DP + SHARK2/DTW）复评并动态收紧上界。
        let mut results: Vec<GlideHypothesis> = Vec::with_capacity(joined.len().min(limit) + 1);
        let mut cutoff = initial_cutoff;
        for (word, _) in joined {
            let Some(cost) = self.score_pinyin_dual_bounded(&word, mode, cutoff) else {
                continue;
            };
            if cost >= cutoff {
                continue;
            }
            results.push(GlideHypothesis { letters: word, cost });
            if results.len() > limit {
                let mut worst_idx = 0usize;
                let mut worst_cost = results[0].cost;
                for (i, item) in results.iter().enumerate().skip(1) {
                    if item.cost > worst_cost {
                        worst_cost = item.cost;
                        worst_idx = i;
                    }
                }
                results.swap_remove(worst_idx);
                cutoff = results
                    .iter()
                    .map(|h| h.cost)
                    .fold(f32::NEG_INFINITY, f32::max);
            }
        }
        results.sort_by(|a, b| a.cost.total_cmp(&b.cost).then_with(|| a.letters.cmp(&b.letters)));
        results
    }

    fn sorted_mask_letters(&self, mask: u32, anchor: (f32, f32)) -> Vec<(usize, f32)> {
        let mut out = Vec::with_capacity(6);
        for l in 0..26usize {
            if (mask & (1u32 << l)) != 0 {
                let d2 = (anchor.0 - self.centers[l].0).powi(2)
                    + (anchor.1 - self.centers[l].1).powi(2);
                out.push((l, d2));
            }
        }
        out.sort_by(|a, b| a.1.total_cmp(&b.1));
        out
    }

    /// 计算采样区间 `near_range` 内的宽松可达字母掩码，以及切分带 `edge_range` 内的端点可达字母掩码。
    fn span_masks(
        &self,
        near_range: std::ops::RangeInclusive<usize>,
        edge_range: std::ops::RangeInclusive<usize>,
    ) -> (u32, u32) {
        let mut near_mask = 0u32;
        let mut edge_mask = 0u32;
        let lex_sq = LEXICON_NEAR_DISTANCE * LEXICON_NEAR_DISTANCE;
        let samples = &self.decoder.samples_xy;
        for l in 0..26usize {
            let (cx, cy) = self.centers[l];
            // 优先检查 `reach`，再回退宽松 2.45 键宽半径。
            if self.decoder.reach[l].iter().any(|&j| edge_range.contains(&j)) {
                edge_mask |= 1u32 << l;
                near_mask |= 1u32 << l;
                continue;
            }
            if self.decoder.reach[l].iter().any(|&j| near_range.contains(&j)) {
                near_mask |= 1u32 << l;
                continue;
            }
            for j in near_range.clone() {
                if let Some(&(sx, sy)) = samples.get(j) {
                    if (sx - cx).powi(2) + (sy - cy).powi(2) <= lex_sq {
                        near_mask |= 1u32 << l;
                        break;
                    }
                }
            }
        }
        (near_mask, edge_mask)
    }

    /// 前向前缀 DP：计算词 `word` 从采样点 `0` 出发、结束在 `[min_split, max_end_at]` 内某个采样点的最优 `(split_idx, cost)`。
    /// 若某个内侧字母因大角度切弯暂时不在 `reach` 中，允许至多 2 次松弛跳过以便候选进入整笔 SHARK2 复评。
    #[allow(dead_code)]
    pub(super) fn score_prefix_to_interior(
        &self,
        word: &str,
        min_split: usize,
        max_end_at: usize,
        cum_arc: &[f32; MAX_SAMPLES],
    ) -> Option<(usize, f32)> {
        let mut rows = [[f32::INFINITY; MAX_SAMPLES]; 2];
        self.score_prefix_to_interior_with_rows(word, min_split, max_end_at, cum_arc, &mut rows)
    }

    fn score_prefix_to_interior_with_rows(
        &self,
        word: &str,
        min_split: usize,
        max_end_at: usize,
        cum_arc: &[f32; MAX_SAMPLES],
        rows: &mut [[f32; MAX_SAMPLES]; 2],
    ) -> Option<(usize, f32)> {
        let mut letters = [0usize; MAX_GLIDE_LETTERS];
        let len = dedup_word_letters(word, &mut letters)?;
        let word_arc = self.word_template_arc(&letters[..len]);
        // 可证明子段弧长门控：由于 `at ∈ [min_split, max_end_at]` 且 `cum_arc` 单调不减，
        // 若最大可能比例仍 < 0.60 或最小可能比例仍 > 2.80，则任何切点都不可能通过。
        if word_arc / cum_arc[max_end_at].max(0.5) > 2.80
            || word_arc / cum_arc[min_split].max(0.5) < 0.60
        {
            return None;
        }
        let first = letters[0];
        let end_letter = letters[len - 1];
        if self.decoder.reach[first].first() != Some(&0) {
            return None;
        }
        // 不可达预检：内侧字母若完全无法落在 `(0, max_end_at]`，至多跳过 2 次，超限直接返回。
        if len > 2 {
            let mut unreachable = 0usize;
            for (step_idx, &to) in letters[1..len - 1].iter().enumerate() {
                let _ = step_idx;
                let upper = max_end_at.saturating_sub(1);
                if !self.decoder.reach[to].iter().any(|&at| at > 0 && at <= upper) {
                    unreachable += 1;
                    if unreachable > 2 {
                        return None;
                    }
                }
            }
        }
        let first_align = self.decoder.align[first].as_ref()?;
        let [mut costs, mut next] = rows.each_mut();
        for &idx in &self.decoder.reach[first] {
            costs[idx] = f32::INFINITY;
        }
        costs[0] = first_align[0] + LETTER_COST;
        let mut from = first;
        let mut skipped = 0usize;

        for (step_idx, &to) in letters[1..len].iter().enumerate() {
            let is_end = step_idx + 2 == len;
            let reach_to = &self.decoder.reach[to];
            if reach_to.is_empty() {
                if is_end || skipped >= 2 {
                    return None;
                }
                skipped += 1;
                for &idx in &self.decoder.reach[from] {
                    if idx <= max_end_at && costs[idx].is_finite() {
                        costs[idx] += RELAXED_SKIP_PENALTY;
                    }
                }
                continue;
            }
            let line = self.decoder.line(from, to)?;
            let align = self.decoder.align[to].as_deref()?;
            let prior_reach = &self.decoder.reach[from];
            next[0] = f32::INFINITY;
            let mut best = f32::INFINITY;
            let mut cursor = 0usize;
            let mut any_next = false;
            let upper = if is_end { max_end_at } else { max_end_at.saturating_sub(1) };
            for &at in reach_to {
                if at == 0 {
                    continue;
                }
                if at > upper {
                    next[at] = f32::INFINITY;
                    continue;
                }
                while cursor < prior_reach.len() && prior_reach[cursor] < at {
                    let idx = prior_reach[cursor];
                    let c = costs[idx];
                    if c.is_finite() {
                        best = best.min(c - line[idx] * DISCOVERY_LINE_SCALE);
                    }
                    cursor += 1;
                }
                if best.is_finite() {
                    let step_align = if is_end {
                        align[at]
                    } else {
                        align[at].min(DISCOVERY_ALIGN_CAP)
                    };
                    next[at] = best + line[at - 1] * DISCOVERY_LINE_SCALE + step_align + LETTER_COST;
                    any_next = true;
                } else {
                    next[at] = f32::INFINITY;
                }
            }
            if !any_next {
                if !is_end && skipped < 2 {
                    skipped += 1;
                    for &idx in prior_reach {
                        if idx <= max_end_at && costs[idx].is_finite() {
                            costs[idx] += RELAXED_SKIP_PENALTY;
                        }
                    }
                    continue;
                }
                return None;
            }
            std::mem::swap(&mut costs, &mut next);
            from = to;
        }

        let mut best_pos = None;
        let mut best_cost = f32::INFINITY;
        for &at in &self.decoder.reach[end_letter] {
            if at < min_split {
                continue;
            }
            if at > max_end_at {
                break;
            }
            let c = costs[at];
            if !c.is_finite() {
                continue;
            }
            let sub_arc = cum_arc[at].max(0.5);
            let ratio = word_arc / sub_arc;
            // 只拒绝模板过短、跳过大段轨迹的假词（如 `dao`/`kedi`）；切弯会把实际半段弧长缩短使 `ratio > 1`，不误杀。
            if !(0.60..=2.80).contains(&ratio) {
                continue;
            }
            let short_pen = if ratio < 0.90 {
                (0.90 / ratio).ln() * SUB_ARC_RATIO_SCALE
            } else {
                0.0
            };
            let total = c + short_pen;
            if total < best_cost {
                best_cost = total;
                best_pos = Some(at);
            }
        }
        best_pos.map(|pos| (pos, best_cost))
    }

    /// 后向后缀 DP：计算词 `word` 起始于 `[min_start_at, max_split]` 内某个采样点、结束于 `last` 的最优 `(split_idx, cost)`。
    #[allow(dead_code)]
    pub(super) fn score_suffix_from_interior(
        &self,
        word: &str,
        min_start_at: usize,
        max_split: usize,
        cum_arc: &[f32; MAX_SAMPLES],
        total_arc: f32,
    ) -> Option<(usize, f32)> {
        let mut rows = [[f32::INFINITY; MAX_SAMPLES]; 2];
        self.score_suffix_from_interior_with_rows(
            word,
            min_start_at,
            max_split,
            cum_arc,
            total_arc,
            &mut rows,
        )
    }

    fn score_suffix_from_interior_with_rows(
        &self,
        word: &str,
        min_start_at: usize,
        max_split: usize,
        cum_arc: &[f32; MAX_SAMPLES],
        total_arc: f32,
        rows: &mut [[f32; MAX_SAMPLES]; 2],
    ) -> Option<(usize, f32)> {
        let mut letters = [0usize; MAX_GLIDE_LETTERS];
        let len = dedup_word_letters(word, &mut letters)?;
        let word_arc = self.word_template_arc(&letters[..len]);
        // 可证明子段弧长门控：由于 `at ∈ [min_start_at, max_split]` 且 `total_arc - cum_arc[at]` 单调递减，
        // 提前排除绝无可能落入 `[0.60, 2.80]` 的后缀候选。
        if word_arc / (total_arc - cum_arc[min_start_at]).max(0.5) > 2.80
            || word_arc / (total_arc - cum_arc[max_split]).max(0.5) < 0.60
        {
            return None;
        }
        let last = self.decoder.count - 1;
        let start_letter = letters[0];
        let last_letter = letters[len - 1];
        if self.decoder.reach[last_letter].last() != Some(&last) {
            return None;
        }
        // 不可达预检：内侧字母若完全无法落在 `[min_start_at + 1, last)`，至多跳过 2 次，超限直接返回。
        if len > 2 {
            let mut unreachable = 0usize;
            let lower = min_start_at + 1;
            for &from in &letters[1..len - 1] {
                if !self.decoder.reach[from].iter().any(|&at| at >= lower && at < last) {
                    unreachable += 1;
                    if unreachable > 2 {
                        return None;
                    }
                }
            }
        }
        let last_align = self.decoder.align[last_letter].as_ref()?;
        let [mut costs, mut next] = rows.each_mut();
        for &idx in &self.decoder.reach[last_letter] {
            costs[idx] = f32::INFINITY;
        }
        costs[last] = last_align[last] + LETTER_COST;
        let mut to = last_letter;
        let mut skipped = 0usize;

        for (rev_idx, &from) in letters[..len - 1].iter().rev().enumerate() {
            let is_start = rev_idx + 2 == len;
            let reach_from = &self.decoder.reach[from];
            if reach_from.is_empty() {
                if is_start || skipped >= 2 {
                    return None;
                }
                skipped += 1;
                for &idx in &self.decoder.reach[to] {
                    if idx >= min_start_at && costs[idx].is_finite() {
                        costs[idx] += RELAXED_SKIP_PENALTY;
                    }
                }
                continue;
            }
            let line = self.decoder.line(from, to)?;
            let align = self.decoder.align[from].as_deref()?;
            let prior_reach = &self.decoder.reach[to];
            next[last] = f32::INFINITY;
            let mut best = f32::INFINITY;
            let mut cursor = prior_reach.len();
            let mut any_prev = false;
            let lower = if is_start { min_start_at } else { min_start_at + 1 };
            for &at in reach_from.iter().rev() {
                if at == last {
                    continue;
                }
                if at < lower {
                    next[at] = f32::INFINITY;
                    continue;
                }
                while cursor > 0 && prior_reach[cursor - 1] > at {
                    cursor -= 1;
                    let idx = prior_reach[cursor];
                    let c = costs[idx];
                    if c.is_finite() {
                        // 沿 `from -> to` 从 `at` 走到 `idx` 的折减连线代价。
                        best = best.min(c + line[idx - 1] * DISCOVERY_LINE_SCALE);
                    }
                }
                if best.is_finite() {
                    let step_align = if is_start {
                        align[at]
                    } else {
                        align[at].min(DISCOVERY_ALIGN_CAP)
                    };
                    next[at] = best - line[at] * DISCOVERY_LINE_SCALE + step_align + LETTER_COST;
                    any_prev = true;
                } else {
                    next[at] = f32::INFINITY;
                }
            }
            if !any_prev {
                if !is_start && skipped < 2 {
                    skipped += 1;
                    for &idx in prior_reach {
                        if idx >= min_start_at && costs[idx].is_finite() {
                            costs[idx] += RELAXED_SKIP_PENALTY;
                        }
                    }
                    continue;
                }
                return None;
            }
            std::mem::swap(&mut costs, &mut next);
            to = from;
        }

        let mut best_pos = None;
        let mut best_cost = f32::INFINITY;
        for &at in &self.decoder.reach[start_letter] {
            if at < min_start_at {
                continue;
            }
            if at > max_split {
                break;
            }
            let c = costs[at];
            if !c.is_finite() {
                continue;
            }
            let sub_arc = (total_arc - cum_arc[at]).max(0.5);
            let ratio = word_arc / sub_arc;
            if !(0.60..=2.80).contains(&ratio) {
                continue;
            }
            let short_pen = if ratio < 0.90 {
                (0.90 / ratio).ln() * SUB_ARC_RATIO_SCALE
            } else {
                0.0
            };
            let total = c + short_pen;
            if total < best_cost {
                best_cost = total;
                best_pos = Some(at);
            }
        }
        best_pos.map(|pos| (pos, best_cost))
    }

    fn word_template_arc(&self, letters: &[usize]) -> f32 {
        let mut total = 0.0f32;
        for pair in letters.windows(2) {
            total += self.key_dist[pair[0] * 26 + pair[1]];
        }
        total.max(0.5)
    }

    /// 评估前半词尾键 `(from, from_idx)` 到后半词首键 `(to, to_idx)` 之间的过渡段代价。
    fn bridge_cost(&self, from: usize, from_idx: usize, to: usize, to_idx: usize) -> f32 {
        if from_idx >= to_idx {
            return if from == to {
                BOUNDARY_CONSONANT_REPEAT_COST
            } else {
                // 微小重叠（1–2 采样点）按两键中心距估算温和过渡代价。
                let dx = self.centers[from].0 - self.centers[to].0;
                let dy = self.centers[from].1 - self.centers[to].1;
                (dx * dx + dy * dy).sqrt() * 0.45
            };
        }
        if let Some(line) = self.decoder.line(from, to) {
            (line[to_idx - 1] - line[from_idx]).max(0.0) * DISCOVERY_LINE_SCALE
        } else {
            f32::INFINITY
        }
    }
}

fn dedup_word_letters(word: &str, out: &mut [usize; MAX_GLIDE_LETTERS]) -> Option<usize> {
    let bytes = word.as_bytes();
    if !(2..=MAX_GLIDE_LETTERS).contains(&bytes.len()) {
        return None;
    }
    let mut len = 0usize;
    for &b in bytes {
        if !b.is_ascii_lowercase() {
            return None;
        }
        let idx = usize::from(b - b'a');
        if len == 0 || out[len - 1] != idx {
            out[len] = idx;
            len += 1;
        }
    }
    (len >= 2).then_some(len)
}

fn split_zone(idx: usize, min_split: usize, max_split: usize) -> usize {
    let span = (max_split - min_split + 1).max(1);
    let rel = idx.saturating_sub(min_split);
    ((rel * SPLIT_ZONES) / span).min(SPLIT_ZONES - 1)
}

fn push_zone_top<'a>(zone: &mut Vec<HalfMatch<'a>>, item: HalfMatch<'a>, cap: usize) {
    if let Some(existing) = zone.iter_mut().find(|x| x.letters == item.letters) {
        if item.rank_score < existing.rank_score {
            *existing = item;
        }
        return;
    }
    if zone.len() < cap {
        zone.push(item);
        return;
    }
    let mut worst_idx = 0usize;
    let mut worst_score = zone[0].rank_score;
    for (i, entry) in zone.iter().enumerate().skip(1) {
        if entry.rank_score > worst_score {
            worst_score = entry.rank_score;
            worst_idx = i;
        }
    }
    if item.rank_score < worst_score {
        zone[worst_idx] = item;
    }
}

fn flatten_zones<'a>(zones: [Vec<HalfMatch<'a>>; SPLIT_ZONES]) -> Vec<HalfMatch<'a>> {
    let mut all: Vec<HalfMatch<'a>> = Vec::with_capacity(SPLIT_ZONES * TOP_PER_ZONE);
    for z in zones {
        for item in z {
            if let Some(existing) = all.iter_mut().find(|x| x.letters == item.letters) {
                if item.rank_score < existing.rank_score {
                    *existing = item;
                }
            } else {
                all.push(item);
            }
        }
    }
    all
}
