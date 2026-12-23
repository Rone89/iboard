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
pub(super) const SPLIT_ZONES: usize = 5;
/// 每个分带保留的前半词 / 后半词数量上限。
const TOP_PER_ZONE: usize = 8;
/// 主起止锚点（最近 2 键）与次锚点（第 3 键）每个 `(first, last)` 桶内最多扫描的 1–2 音节词条数。
const PRIMARY_BUCKET_CAP: usize = 260;
const SECONDARY_BUCKET_CAP: usize = 64;
/// 最终送入整笔 `score_pinyin_dual_bounded` 复评的最大拼接候选数。
const MAX_JOINED_CANDIDATES: usize = 32;
/// 次级起止锚点（`anchor_rank > 0`）的单侧确定性评估上限：主锚点（`anchor_rank == 0`）完整扫完所有可达桶，
/// 彻底消除旧版 `5 / 2 = 2 ms` 墙钟早退导致的非确定性波动与按字母序歧视 `w/x/y/z` 词的问题。
const SECONDARY_SIDE_EVAL_CAP: usize = 5200;
/// 允许至多 2 个极端大角度切弯（如 30% 圆角）内侧字母脱出 `reach` 时的发现期松弛罚分（复评仍走严格整笔双通道）。
const RELAXED_SKIP_PENALTY: f32 = 1.65;
/// 前/后缀发现阶段过滤极生僻 1–2 字杂词的量化词频下限（`weight >= ~760`），避免生僻杂词挤掉常用半词。
const MIN_HALF_WEIGHT_Q: u16 = 3400;
/// 前/后缀发现阶段单字母内侧对齐代价封顶与连线折减系数：既缓和 23%–30% 发卡切弯，又保持对跳弯词的几何区分度。
const DISCOVERY_ALIGN_CAP: f32 = 2.6;
const DISCOVERY_LINE_SCALE: f32 = 0.65;
const SUB_ARC_RATIO_SCALE: f32 = 2.5;

/// 内部状态缓存 Trie 的最大深度（最多缓存 4 个严格内部字母转移，绝不缓存起止端点步）。
const DP_CACHE_MAX_DEPTH: usize = 4;
/// 单次组合词调用内左/右扫描各自最多保留的缓存节点数；超过后无缝回退精确无缓存 DP。
const DP_CACHE_MAX_NODES: usize = 1024;
/// Trie 子节点槽位：空槽与已判定不可缓存的失败槽（保证重复前缀不反复尝试构建）。
const DP_CACHE_NO_CHILD: u16 = u16::MAX;
const DP_CACHE_BLOCKED: u16 = u16::MAX - 1;

#[derive(Clone, Copy)]
struct DpCacheNode {
    children: [u16; 26],
    letter: u8,
    depth: u8,
    val_start: u32,
    val_len: u16,
    row_min_global: f32,
    /// 前向为最小有限值位置 `min_valid_at`；后向为最大有限值位置 `max_valid_at`。
    valid_at: usize,
    /// 前向为沿链最大 `max_req`；后向为沿链最小 `min_req`。
    boundary_req: usize,
}

/// 单次 `score_compositional_two_part` 调用内临时分配的局部 DP 状态缓存（退出即释放）。
pub(super) struct InteriorDpCache {
    nodes: Vec<DpCacheNode>,
    pool: Vec<f32>,
}

/// 每侧内部步与切分端点步的 26 键最小贡献下界表。
#[derive(Clone, Copy)]
pub(super) struct StepBounds {
    min_interior_step: [f32; 26],
    min_split_step: [f32; 26],
}

impl InteriorDpCache {
    pub(super) fn new() -> Self {
        Self {
            nodes: Vec::new(),
            pool: Vec::new(),
        }
    }

    /// 为前向扫描的起点锚点 `first` 建立根节点（仅 `costs[0]` 有限，其余可达槽位为 INF）。
    pub(super) fn reset_forward(&mut self, decoder: &Decoder, first: usize) -> bool {
        self.nodes.clear();
        self.pool.clear();
        let Some(align) = decoder.align[first].as_deref() else {
            return false;
        };
        let reach = &decoder.reach[first];
        if reach.first() != Some(&0) {
            return false;
        }
        let base = align[0] + LETTER_COST;
        if !base.is_finite() {
            return false;
        }
        for (i, _) in reach.iter().enumerate() {
            self.pool
                .push(if i == 0 { base } else { f32::INFINITY });
        }
        self.nodes.push(DpCacheNode {
            children: [DP_CACHE_NO_CHILD; 26],
            letter: first as u8,
            depth: 0,
            val_start: 0,
            val_len: reach.len() as u16,
            row_min_global: base,
            valid_at: 0,
            boundary_req: 0,
        });
        true
    }

    /// 为后向扫描的终点锚点 `last_letter` 建立根节点（仅 `costs[last]` 有限）。
    pub(super) fn reset_suffix(&mut self, decoder: &Decoder, last_letter: usize, last: usize) -> bool {
        self.nodes.clear();
        self.pool.clear();
        let Some(align) = decoder.align[last_letter].as_deref() else {
            return false;
        };
        let reach = &decoder.reach[last_letter];
        if reach.last() != Some(&last) {
            return false;
        }
        let base = align[last] + LETTER_COST;
        if !base.is_finite() {
            return false;
        }
        for &at in reach {
            self.pool
                .push(if at == last { base } else { f32::INFINITY });
        }
        self.nodes.push(DpCacheNode {
            children: [DP_CACHE_NO_CHILD; 26],
            letter: last_letter as u8,
            depth: 0,
            val_start: 0,
            val_len: reach.len() as u16,
            row_min_global: base,
            valid_at: last,
            boundary_req: usize::MAX,
        });
        true
    }

    /// 取得或按全局 `upper = max_split - 1` 构建前向内部转移 `parent -> to` 的缓存节点。
    fn ensure_forward_child(
        &mut self,
        parent_idx: usize,
        to: usize,
        decoder: &Decoder,
        upper_global: usize,
    ) -> u16 {
        let existing = self.nodes[parent_idx].children[to];
        if existing != DP_CACHE_NO_CHILD {
            return existing;
        }
        let parent = self.nodes[parent_idx];
        let parent_letter = usize::from(parent.letter);
        if usize::from(parent.depth) >= DP_CACHE_MAX_DEPTH
            || self.nodes.len() >= DP_CACHE_MAX_NODES
        {
            self.nodes[parent_idx].children[to] = DP_CACHE_BLOCKED;
            return DP_CACHE_BLOCKED;
        }
        let reach_to = &decoder.reach[to];
        if reach_to.is_empty() {
            self.nodes[parent_idx].children[to] = DP_CACHE_BLOCKED;
            return DP_CACHE_BLOCKED;
        }
        let Some(line) = decoder.line(parent_letter, to) else {
            self.nodes[parent_idx].children[to] = DP_CACHE_BLOCKED;
            return DP_CACHE_BLOCKED;
        };
        let Some(align) = decoder.align[to].as_deref() else {
            self.nodes[parent_idx].children[to] = DP_CACHE_BLOCKED;
            return DP_CACHE_BLOCKED;
        };
        let prior_reach = &decoder.reach[parent_letter];
        let parent_start = parent.val_start as usize;
        let mut vals = [f32::INFINITY; MAX_SAMPLES];
        let mut row_min = f32::INFINITY;
        let mut min_valid_at = usize::MAX;
        let mut best = f32::INFINITY;
        let mut cursor = 0usize;
        for (i, &at) in reach_to.iter().enumerate() {
            if at == 0 || at > upper_global {
                continue;
            }
            while cursor < prior_reach.len() && prior_reach[cursor] < at {
                let idx = prior_reach[cursor];
                let c = self.pool[parent_start + cursor];
                if c.is_finite() {
                    let cand = c - line[idx] * DISCOVERY_LINE_SCALE;
                    if cand < best {
                        best = cand;
                    }
                }
                cursor += 1;
            }
            if best.is_finite() {
                let step_align = align[at].min(DISCOVERY_ALIGN_CAP);
                let val = best + line[at - 1] * DISCOVERY_LINE_SCALE + step_align + LETTER_COST;
                vals[i] = val;
                if val < row_min {
                    row_min = val;
                }
                if at < min_valid_at {
                    min_valid_at = at;
                }
            }
        }
        if !row_min.is_finite() {
            self.nodes[parent_idx].children[to] = DP_CACHE_BLOCKED;
            return DP_CACHE_BLOCKED;
        }
        let val_start = self.pool.len();
        self.pool.extend_from_slice(&vals[..reach_to.len()]);
        let child_idx = self.nodes.len();
        self.nodes.push(DpCacheNode {
            children: [DP_CACHE_NO_CHILD; 26],
            letter: to as u8,
            depth: parent.depth + 1,
            val_start: val_start as u32,
            val_len: reach_to.len() as u16,
            row_min_global: row_min,
            valid_at: min_valid_at,
            boundary_req: parent.boundary_req.max(min_valid_at),
        });
        self.nodes[parent_idx].children[to] = child_idx as u16;
        child_idx as u16
    }

    /// 取得或按全局 `lower = min_split + 1` 构建后向内部转移 `parent -> from` 的缓存节点。
    fn ensure_suffix_child(
        &mut self,
        parent_idx: usize,
        from: usize,
        decoder: &Decoder,
        lower_global: usize,
    ) -> u16 {
        let existing = self.nodes[parent_idx].children[from];
        if existing != DP_CACHE_NO_CHILD {
            return existing;
        }
        let parent = self.nodes[parent_idx];
        let parent_letter = usize::from(parent.letter);
        if usize::from(parent.depth) >= DP_CACHE_MAX_DEPTH
            || self.nodes.len() >= DP_CACHE_MAX_NODES
        {
            self.nodes[parent_idx].children[from] = DP_CACHE_BLOCKED;
            return DP_CACHE_BLOCKED;
        }
        let reach_from = &decoder.reach[from];
        if reach_from.is_empty() {
            self.nodes[parent_idx].children[from] = DP_CACHE_BLOCKED;
            return DP_CACHE_BLOCKED;
        }
        let Some(line) = decoder.line(from, parent_letter) else {
            self.nodes[parent_idx].children[from] = DP_CACHE_BLOCKED;
            return DP_CACHE_BLOCKED;
        };
        let Some(align) = decoder.align[from].as_deref() else {
            self.nodes[parent_idx].children[from] = DP_CACHE_BLOCKED;
            return DP_CACHE_BLOCKED;
        };
        let prior_reach = &decoder.reach[parent_letter];
        let last = decoder.count - 1;
        let parent_start = parent.val_start as usize;
        let mut vals = [f32::INFINITY; MAX_SAMPLES];
        let mut row_min = f32::INFINITY;
        let mut max_valid_at = usize::MAX;
        let mut best = f32::INFINITY;
        let mut cursor = prior_reach.len();
        for asc_idx in (0..reach_from.len()).rev() {
            let at = reach_from[asc_idx];
            if at == last {
                continue;
            }
            if at < lower_global {
                break;
            }
            while cursor > 0 && prior_reach[cursor - 1] > at {
                cursor -= 1;
                let idx = prior_reach[cursor];
                let c = self.pool[parent_start + cursor];
                if c.is_finite() {
                    let cand = c + line[idx - 1] * DISCOVERY_LINE_SCALE;
                    if cand < best {
                        best = cand;
                    }
                }
            }
            if best.is_finite() {
                let step_align = align[at].min(DISCOVERY_ALIGN_CAP);
                let val = best - line[at] * DISCOVERY_LINE_SCALE + step_align + LETTER_COST;
                vals[asc_idx] = val;
                if val < row_min {
                    row_min = val;
                }
                if max_valid_at == usize::MAX || at > max_valid_at {
                    max_valid_at = at;
                }
            }
        }
        if !row_min.is_finite() {
            self.nodes[parent_idx].children[from] = DP_CACHE_BLOCKED;
            return DP_CACHE_BLOCKED;
        }
        let val_start = self.pool.len();
        self.pool.extend_from_slice(&vals[..reach_from.len()]);
        let child_idx = self.nodes.len();
        self.nodes.push(DpCacheNode {
            children: [DP_CACHE_NO_CHILD; 26],
            letter: from as u8,
            depth: parent.depth + 1,
            val_start: val_start as u32,
            val_len: reach_from.len() as u16,
            row_min_global: row_min,
            valid_at: max_valid_at,
            boundary_req: parent.boundary_req.min(max_valid_at),
        });
        self.nodes[parent_idx].children[from] = child_idx as u16;
        child_idx as u16
    }
}

#[cfg(test)]
std::thread_local! {
    static COMPOSITIONAL_PRUNE_STATS: std::cell::Cell<(usize, usize, usize, usize)> =
        const { std::cell::Cell::new((0, 0, 0, 0)) };
}

#[cfg(test)]
pub(super) fn reset_compositional_prune_stats_for_test() {
    COMPOSITIONAL_PRUNE_STATS.with(|cell| cell.set((0, 0, 0, 0)));
}

/// 返回 `(可用满窗剪枝词数, 有界剪枝命中次数, 部分缓存命中次数, 缓存直读末步次数)`，
/// 供严格单测确认全部新路径确实被执行。
#[cfg(test)]
pub(super) fn compositional_prune_stats_for_test() -> (usize, usize, usize, usize) {
    COMPOSITIONAL_PRUNE_STATS.with(|cell| cell.get())
}

#[cfg(test)]
#[inline]
fn count_bucket_full_prune() {
    COMPOSITIONAL_PRUNE_STATS.with(|cell| {
        let (cutoff, prunes, partial, direct) = cell.get();
        cell.set((cutoff + 1, prunes, partial, direct));
    });
}

#[cfg(test)]
#[inline]
fn count_cutoff_prune() {
    COMPOSITIONAL_PRUNE_STATS.with(|cell| {
        let (cutoff, prunes, partial, direct) = cell.get();
        cell.set((cutoff, prunes + 1, partial, direct));
    });
}

#[cfg(test)]
#[inline]
fn count_partial_cache_hit() {
    COMPOSITIONAL_PRUNE_STATS.with(|cell| {
        let (cutoff, prunes, partial, direct) = cell.get();
        cell.set((cutoff, prunes, partial + 1, direct));
    });
}

#[cfg(test)]
#[inline]
fn count_direct_cache_final() {
    COMPOSITIONAL_PRUNE_STATS.with(|cell| {
        let (cutoff, prunes, partial, direct) = cell.get();
        cell.set((cutoff, prunes, partial, direct + 1));
    });
}

#[cfg(not(test))]
#[inline(always)]
fn count_bucket_full_prune() {}

#[cfg(not(test))]
#[inline(always)]
fn count_cutoff_prune() {}

#[cfg(not(test))]
#[inline(always)]
fn count_partial_cache_hit() {}

#[cfg(not(test))]
#[inline(always)]
fn count_direct_cache_final() {}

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
        self.score_compositional_two_part_impl(bin, limit, mode, initial_cutoff, true)
    }

    /// 等价性测试参考：关闭局部缓存与分带上界剪枝，走精确无缓存 DP，其余拼接与整笔复评流程完全一致。
    #[cfg(test)]
    pub(super) fn score_compositional_two_part_reference(
        &self,
        bin: &GlideLexiconBin,
        limit: usize,
        mode: GlideDecodeMode,
        initial_cutoff: f32,
    ) -> Vec<GlideHypothesis> {
        self.score_compositional_two_part_impl(bin, limit, mode, initial_cutoff, false)
    }

    fn score_compositional_two_part_impl(
        &self,
        bin: &GlideLexiconBin,
        limit: usize,
        mode: GlideDecodeMode,
        initial_cutoff: f32,
        optimized: bool,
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
        let mut left_zone_worst = [f32::INFINITY; SPLIT_ZONES];
        let mut right_zone_worst = [f32::INFINITY; SPLIT_ZONES];
        let mut dp_rows = [[f32::INFINITY; MAX_SAMPLES]; 2];
        // 顶部一次性预计算内部字母 O(1) 可达边界，供每个候选取代线性扫描。
        let mut first_pos_after_0 = [usize::MAX; 26];
        let mut last_pos_before_last = [usize::MAX; 26];
        for letter in 0..26usize {
            if let Some(&idx) = self.decoder.reach[letter].iter().find(|&&j| j > 0) {
                first_pos_after_0[letter] = idx;
            }
            if let Some(&idx) = self.decoder.reach[letter].iter().rev().find(|&&j| j < last) {
                last_pos_before_last[letter] = idx;
            }
        }
        let prefix_bounds =
            self.compute_step_bounds(1, max_split.saturating_sub(1), min_split, max_split);
        let suffix_bounds =
            self.compute_step_bounds(min_split + 1, last.saturating_sub(1), min_split, max_split);
        let mut left_cache = InteriorDpCache::new();
        let mut right_cache = InteriorDpCache::new();

        // 1. 前半词分带检索：`first` 贴近起点，`end_letter` 贴近中段切分区。
        let start_letters: Vec<(usize, f32)> = self.sorted_mask_letters(self.lex_start_mask, self.start_point);
        let mut left_evals = 0usize;
        'left_scan: for (anchor_rank, &(first, _)) in start_letters.iter().take(3).enumerate() {
            // 外层提前过滤不在严格起点的首字母，跳过整组 26 个无效桶。
            if self.decoder.reach[first].first() != Some(&0) {
                continue;
            }
            if !left_cache.reset_forward(&self.decoder, first) {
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
                if anchor_rank > 0 && left_evals >= SECONDARY_SIDE_EVAL_CAP {
                    break 'left_scan;
                }
                bin.for_each_quanpin_bucket_by_syms_bytes(
                    first,
                    end_letter,
                    left_near_mask,
                    2,
                    MIN_HALF_WEIGHT_Q,
                    cap,
                    |letters, weight_q, syms| {
                        left_evals += 1;
                        // 同分带内按几何代价扣除词频先验与跨度偏置，避免生僻词/单字挤掉高频双字前半词。
                        let freq_bonus = (f32::from(weight_q) / 512.0) * 0.25
                            + f32::from(syms.saturating_sub(1)) * 0.85;
                        let scored = if optimized {
                            self.score_prefix_to_interior_cached(
                                letters,
                                min_split,
                                max_end_at,
                                max_split,
                                &cum_arc,
                                &mut dp_rows,
                                &first_pos_after_0,
                                &mut left_cache,
                                &prefix_bounds,
                                &left_zone_worst,
                                freq_bonus,
                            )
                        } else {
                            self.score_prefix_to_interior_impl(
                                letters,
                                min_split,
                                max_end_at,
                                &cum_arc,
                                &mut dp_rows,
                                &first_pos_after_0,
                                None,
                                None,
                                max_split,
                            )
                        };
                        if let Some((split_idx, dp_cost)) = scored {
                            let Ok(letters_str) = std::str::from_utf8(letters) else {
                                return;
                            };
                            let zone = split_zone(split_idx, min_split, max_split);
                            let rank_score = dp_cost - freq_bonus;
                            let changed = push_zone_top(
                                &mut left_zones[zone],
                                HalfMatch {
                                    letters: letters_str,
                                    split_idx,
                                    edge_letter: end_letter,
                                    dp_cost,
                                    rank_score,
                                    weight_q,
                                    syms,
                                },
                                TOP_PER_ZONE,
                            );
                            if changed && left_zones[zone].len() >= TOP_PER_ZONE {
                                let mut worst = f32::NEG_INFINITY;
                                for entry in &left_zones[zone] {
                                    if entry.rank_score > worst {
                                        worst = entry.rank_score;
                                    }
                                }
                                left_zone_worst[zone] = worst;
                            }
                        }
                    },
                );
            }
        }

        // 2. 后半词分带检索：`last_letter` 贴近终点，`start_letter` 贴近中段切分区。
        let end_letters: Vec<(usize, f32)> = self.sorted_mask_letters(self.lex_end_mask, self.end_point);
        let mut right_evals = 0usize;
        'right_scan: for (anchor_rank, &(last_letter, _)) in end_letters.iter().take(3).enumerate() {
            if self.decoder.reach[last_letter].last() != Some(&last) {
                continue;
            }
            if !right_cache.reset_suffix(&self.decoder, last_letter, last) {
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
                if anchor_rank > 0 && right_evals >= SECONDARY_SIDE_EVAL_CAP {
                    break 'right_scan;
                }
                bin.for_each_quanpin_bucket_by_syms_bytes(
                    start_letter,
                    last_letter,
                    right_near_mask,
                    2,
                    MIN_HALF_WEIGHT_Q,
                    cap,
                    |letters, weight_q, syms| {
                        right_evals += 1;
                        let freq_bonus = (f32::from(weight_q) / 512.0) * 0.25
                            + f32::from(syms.saturating_sub(1)) * 0.85;
                        let scored = if optimized {
                            self.score_suffix_from_interior_cached(
                                letters,
                                min_start_at,
                                max_split,
                                min_split,
                                &cum_arc,
                                total_arc,
                                &mut dp_rows,
                                &last_pos_before_last,
                                &mut right_cache,
                                &suffix_bounds,
                                &right_zone_worst,
                                freq_bonus,
                            )
                        } else {
                            self.score_suffix_from_interior_impl(
                                letters,
                                min_start_at,
                                max_split,
                                &cum_arc,
                                total_arc,
                                &mut dp_rows,
                                &last_pos_before_last,
                                None,
                                None,
                                min_split,
                            )
                        };
                        if let Some((split_idx, dp_cost)) = scored {
                            let Ok(letters_str) = std::str::from_utf8(letters) else {
                                return;
                            };
                            let zone = split_zone(split_idx, min_split, max_split);
                            let rank_score = dp_cost - freq_bonus;
                            let changed = push_zone_top(
                                &mut right_zones[zone],
                                HalfMatch {
                                    letters: letters_str,
                                    split_idx,
                                    edge_letter: start_letter,
                                    dp_cost,
                                    rank_score,
                                    weight_q,
                                    syms,
                                },
                                TOP_PER_ZONE,
                            );
                            if changed && right_zones[zone].len() >= TOP_PER_ZONE {
                                let mut worst = f32::NEG_INFINITY;
                                for entry in &right_zones[zone] {
                                    if entry.rank_score > worst {
                                        worst = entry.rank_score;
                                    }
                                }
                                right_zone_worst[zone] = worst;
                            }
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

        // 4. 全部候选统一通过整笔双通道精评（超长轨迹走 48 点高分辨率通道避免 24 点混叠误杀）并动态收紧上界。
        let mut results: Vec<GlideHypothesis> = Vec::with_capacity(joined.len().min(limit) + 1);
        let mut cutoff = initial_cutoff;
        let use_hd48 = self.has_long_shape();
        for (word, _) in joined {
            let scored = if use_hd48 {
                self.score_pinyin_dual_hd48_bounded(&word, mode, cutoff)
            } else {
                self.score_pinyin_dual_bounded(&word, mode, cutoff)
            };
            let Some(cost) = scored else {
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

    /// 计算前向/后向内部步与切分端点步的 26 键最小贡献下界表（因 `interior_align_cost >= 0`、
    /// `line` 前缀和非递减且 `short_pen >= 0`，两者均为严格可容许下界）。
    pub(super) fn compute_step_bounds(
        &self,
        interior_lo: usize,
        interior_hi: usize,
        split_lo: usize,
        split_hi: usize,
    ) -> StepBounds {
        let mut bounds = StepBounds {
            min_interior_step: [RELAXED_SKIP_PENALTY; 26],
            min_split_step: [f32::INFINITY; 26],
        };
        for letter in 0..26usize {
            let mut min_interior = f32::INFINITY;
            let mut min_split = f32::INFINITY;
            if let Some(align) = self.decoder.align[letter].as_deref() {
                for &at in &self.decoder.reach[letter] {
                    if at >= interior_lo && at <= interior_hi {
                        let value = align[at];
                        if value < min_interior {
                            min_interior = value;
                        }
                    }
                    if at >= split_lo && at <= split_hi {
                        let value = align[at];
                        if value < min_split {
                            min_split = value;
                        }
                    }
                }
            }
            bounds.min_interior_step[letter] =
                (min_interior.min(DISCOVERY_ALIGN_CAP) + LETTER_COST).min(RELAXED_SKIP_PENALTY);
            bounds.min_split_step[letter] = min_split + LETTER_COST;
        }
        bounds
    }

    /// 单趟扫描字节完成连续去重字母与模板弧长累加（直接查 `key_dist`），取代原先两次字母扫描。
    fn parse_dedup_letters_and_arc(
        &self,
        bytes: &[u8],
        out: &mut [usize; MAX_GLIDE_LETTERS],
    ) -> Option<(usize, f32)> {
        if !(2..=MAX_GLIDE_LETTERS).contains(&bytes.len()) {
            return None;
        }
        let mut len = 0usize;
        let mut arc = 0.0f32;
        for &b in bytes {
            if !b.is_ascii_lowercase() {
                return None;
            }
            let idx = usize::from(b - b'a');
            if len == 0 || out[len - 1] != idx {
                if len > 0 {
                    arc += self.key_dist[out[len - 1] * 26 + idx];
                }
                out[len] = idx;
                len += 1;
            }
        }
        if len < 2 {
            return None;
        }
        Some((len, arc.max(0.5)))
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
        let mut first_pos_after_0 = [usize::MAX; 26];
        for letter in 0..26usize {
            first_pos_after_0[letter] = self.decoder.reach[letter]
                .iter()
                .copied()
                .find(|&at| at > 0)
                .unwrap_or(usize::MAX);
        }
        self.score_prefix_to_interior_impl(
            word.as_bytes(),
            min_split,
            max_end_at,
            cum_arc,
            rows,
            &first_pos_after_0,
            None,
            None,
            max_end_at,
        )
    }

    fn finish_prefix_final<F>(
        &self,
        from: usize,
        end_letter: usize,
        word_arc: f32,
        min_split: usize,
        max_end_at: usize,
        cum_arc: &[f32; MAX_SAMPLES],
        get_prev: F,
    ) -> Option<(usize, f32)>
    where
        F: Fn(usize, usize) -> f32,
    {
        let reach_to = &self.decoder.reach[end_letter];
        if reach_to.is_empty() {
            return None;
        }
        let line = self.decoder.line(from, end_letter)?;
        let align = self.decoder.align[end_letter].as_deref()?;
        let prior_reach = &self.decoder.reach[from];
        let prior_valid_len = prior_reach.partition_point(|&idx| idx < max_end_at);
        let mut cursor = 0usize;
        let mut best = f32::INFINITY;
        let mut best_pos = None;
        let mut best_cost = f32::INFINITY;
        for &at in reach_to {
            if at == 0 {
                continue;
            }
            if at > max_end_at {
                break;
            }
            while cursor < prior_valid_len && prior_reach[cursor] < at {
                let idx = prior_reach[cursor];
                let c = get_prev(cursor, idx);
                if c.is_finite() {
                    let cand = c - line[idx] * DISCOVERY_LINE_SCALE;
                    if cand < best {
                        best = cand;
                    }
                }
                cursor += 1;
            }
            if at < min_split {
                continue;
            }
            let ratio = word_arc / cum_arc[at].max(0.5);
            if ratio < 0.60 {
                break;
            }
            if ratio > 2.80 || !best.is_finite() {
                continue;
            }
            let step_align = align[at];
            let val = best + line[at - 1] * DISCOVERY_LINE_SCALE + step_align + LETTER_COST;
            let short_pen = if ratio < 0.90 {
                (0.90 / ratio).ln() * SUB_ARC_RATIO_SCALE
            } else {
                0.0
            };
            let total = val + short_pen;
            if total < best_cost {
                best_cost = total;
                best_pos = Some(at);
            }
        }
        best_pos.map(|pos| (pos, best_cost))
    }

    fn finish_suffix_final<F>(
        &self,
        start_letter: usize,
        to: usize,
        word_arc: f32,
        min_start_at: usize,
        max_split: usize,
        total_arc: f32,
        cum_arc: &[f32; MAX_SAMPLES],
        get_prev: F,
    ) -> Option<(usize, f32)>
    where
        F: Fn(usize, usize) -> f32,
    {
        let reach_from = &self.decoder.reach[start_letter];
        if reach_from.is_empty() {
            return None;
        }
        let last = self.decoder.count - 1;
        let line = self.decoder.line(start_letter, to)?;
        let align = self.decoder.align[start_letter].as_deref()?;
        let prior_reach = &self.decoder.reach[to];
        let mut cursor = prior_reach.len();
        let mut best = f32::INFINITY;
        let mut best_pos = None;
        let mut best_cost = f32::INFINITY;
        for &at in reach_from.iter().rev() {
            if at == last {
                continue;
            }
            if at < min_start_at {
                break;
            }
            if at > max_split {
                continue;
            }
            let sub_arc = (total_arc - cum_arc[at]).max(0.5);
            let ratio = word_arc / sub_arc;
            if ratio < 0.60 {
                break;
            }
            while cursor > 0 && prior_reach[cursor - 1] > at {
                cursor -= 1;
                let idx = prior_reach[cursor];
                let c = get_prev(cursor, idx);
                if c.is_finite() {
                    let cand = c + line[idx - 1] * DISCOVERY_LINE_SCALE;
                    if cand < best {
                        best = cand;
                    }
                }
            }
            if ratio > 2.80 || !best.is_finite() {
                continue;
            }
            let step_align = align[at];
            let val = best - line[at] * DISCOVERY_LINE_SCALE + step_align + LETTER_COST;
            let short_pen = if ratio < 0.90 {
                (0.90 / ratio).ln() * SUB_ARC_RATIO_SCALE
            } else {
                0.0
            };
            let total = val + short_pen;
            // 降序扫描下用 `<=` 取等代价中最小切点，与原升序严格 `<` 的选择结果一致。
            if total <= best_cost {
                best_cost = total;
                best_pos = Some(at);
            }
        }
        best_pos.map(|pos| (pos, best_cost))
    }

    #[allow(clippy::too_many_arguments)]
    fn score_prefix_to_interior_cached(
        &self,
        bytes: &[u8],
        min_split: usize,
        max_end_at: usize,
        max_split_for_cache: usize,
        cum_arc: &[f32; MAX_SAMPLES],
        rows: &mut [[f32; MAX_SAMPLES]; 2],
        first_pos_after_0: &[usize; 26],
        cache: &mut InteriorDpCache,
        bounds: &StepBounds,
        zone_worst: &[f32; SPLIT_ZONES],
        freq_bonus: f32,
    ) -> Option<(usize, f32)> {
        self.score_prefix_to_interior_impl(
            bytes,
            min_split,
            max_end_at,
            cum_arc,
            rows,
            first_pos_after_0,
            Some((cache, bounds)),
            Some((zone_worst, freq_bonus)),
            max_split_for_cache,
        )
    }

    #[allow(clippy::too_many_arguments)]
    fn score_prefix_to_interior_impl(
        &self,
        bytes: &[u8],
        min_split: usize,
        max_end_at: usize,
        cum_arc: &[f32; MAX_SAMPLES],
        rows: &mut [[f32; MAX_SAMPLES]; 2],
        first_pos_after_0: &[usize; 26],
        cache: Option<(&mut InteriorDpCache, &StepBounds)>,
        cutoff_zones: Option<(&[f32; SPLIT_ZONES], f32)>,
        max_split_for_cache: usize,
    ) -> Option<(usize, f32)> {
        let mut letters = [0usize; MAX_GLIDE_LETTERS];
        let (len, word_arc) = self.parse_dedup_letters_and_arc(bytes, &mut letters)?;
        let (arc_lo, arc_hi) =
            prefix_legal_split_interval(word_arc, min_split, max_end_at, cum_arc)?;
        let first = letters[0];
        let end_letter = letters[len - 1];
        if self.decoder.reach[first].first() != Some(&0) {
            return None;
        }
        let local_upper = max_end_at.saturating_sub(1);
        // 不可达预检：内侧字母若完全无法落在 `(0, local_upper]`，至多跳过 2 次，超限直接返回。
        if len > 2 {
            let mut unreachable = 0usize;
            for &to in &letters[1..len - 1] {
                let pos = first_pos_after_0[to];
                if pos == usize::MAX || pos > local_upper {
                    unreachable += 1;
                    if unreachable > 2 {
                        return None;
                    }
                }
            }
        }
        let first_align = self.decoder.align[first].as_ref()?;
        let base = first_align[0] + LETTER_COST;
        let mut dp_cutoff = f32::INFINITY;
        if let Some((zone_worst, freq_bonus)) = cutoff_zones {
            let z_lo = split_zone(arc_lo, min_split, max_split_for_cache);
            let z_hi = split_zone(arc_hi, min_split, max_split_for_cache);
            let mut worst = f32::NEG_INFINITY;
            for zone in z_lo..=z_hi {
                if zone_worst[zone] > worst {
                    worst = zone_worst[zone];
                }
            }
            if worst.is_finite() {
                dp_cutoff = worst + freq_bonus + 1e-4;
                count_bucket_full_prune();
            }
        }
        let bounds = cache.as_ref().map(|(_, bounds)| **bounds);
        let mut suffix_lb = [0.0f64; MAX_GLIDE_LETTERS];
        if let Some(bounds) = bounds {
            suffix_lb[len - 1] = bounds.min_split_step[end_letter] as f64;
            for k in (1..len - 1).rev() {
                suffix_lb[k] = bounds.min_interior_step[letters[k]] as f64 + suffix_lb[k + 1];
            }
            if dp_cutoff.is_finite() {
                let lb = base as f64 + suffix_lb[1];
                if lb >= dp_cutoff as f64 {
                    count_cutoff_prune();
                    return None;
                }
            }
        }
        let global_upper = max_split_for_cache.saturating_sub(1);
        let [mut costs, mut next] = rows.each_mut();
        let mut used_steps = 0usize;
        let mut current_letter = first;
        let mut cache_ready = false;
        if let Some((cache, _)) = cache {
            if cache
                .nodes
                .first()
                .is_some_and(|node| usize::from(node.letter) == first)
            {
                let interior_count = len - 2;
                let mut node_idx = 0usize;
                while used_steps < interior_count && used_steps < DP_CACHE_MAX_DEPTH {
                    let to = letters[1 + used_steps];
                    let child = cache.ensure_forward_child(
                        node_idx,
                        to,
                        &self.decoder,
                        global_upper,
                    );
                    if child == DP_CACHE_BLOCKED || child == DP_CACHE_NO_CHILD {
                        break;
                    }
                    let node = cache.nodes[usize::from(child)];
                    if local_upper < node.boundary_req {
                        break;
                    }
                    if dp_cutoff.is_finite() {
                        let rem = suffix_lb[used_steps + 2];
                        if (node.row_min_global as f64) + rem >= dp_cutoff as f64 {
                            count_cutoff_prune();
                            return None;
                        }
                    }
                    node_idx = usize::from(child);
                    current_letter = to;
                    used_steps += 1;
                }
                if used_steps == interior_count {
                    count_direct_cache_final();
                    let node = cache.nodes[node_idx];
                    let start = node.val_start as usize;
                    let reach_cur = &self.decoder.reach[current_letter];
                    debug_assert_eq!(usize::from(node.val_len), reach_cur.len());
                    debug_assert!(node.valid_at != usize::MAX);
                    let prev_slice = &cache.pool[start..start + reach_cur.len()];
                    return self.finish_prefix_final(
                        current_letter,
                        end_letter,
                        word_arc,
                        min_split,
                        max_end_at,
                        cum_arc,
                        |cursor, _| prev_slice[cursor],
                    );
                }
                if used_steps > 0 {
                    count_partial_cache_hit();
                    cache_ready = true;
                    let node = cache.nodes[node_idx];
                    let start = node.val_start as usize;
                    let reach_cur = &self.decoder.reach[current_letter];
                    debug_assert_eq!(usize::from(node.val_len), reach_cur.len());
                    debug_assert!(node.valid_at != usize::MAX);
                    for (i, &pos) in reach_cur.iter().enumerate() {
                        costs[pos] = if pos <= local_upper {
                            cache.pool[start + i]
                        } else {
                            f32::INFINITY
                        };
                    }
                }
            }
        }
        if !cache_ready {
            for &idx in &self.decoder.reach[first] {
                costs[idx] = f32::INFINITY;
            }
            costs[0] = base;
            used_steps = 0;
            current_letter = first;
        }
        let mut from = current_letter;
        let mut skipped = 0usize;

        for step_idx in used_steps..(len - 2) {
            let to = letters[step_idx + 1];
            let reach_to = &self.decoder.reach[to];
            if reach_to.is_empty() {
                if skipped >= 2 {
                    return None;
                }
                skipped += 1;
                let reach_from = &self.decoder.reach[from];
                let valid_end = reach_from.partition_point(|&idx| idx <= local_upper);
                for &idx in &reach_from[..valid_end] {
                    if costs[idx].is_finite() {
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
            let mut row_min = f32::INFINITY;
            let prior_valid_len = prior_reach.partition_point(|&idx| idx < local_upper);
            for &at in reach_to {
                if at == 0 {
                    continue;
                }
                if at > local_upper {
                    break;
                }
                while cursor < prior_valid_len && prior_reach[cursor] < at {
                    let idx = prior_reach[cursor];
                    let c = costs[idx];
                    if c.is_finite() {
                        let cand = c - line[idx] * DISCOVERY_LINE_SCALE;
                        if cand < best {
                            best = cand;
                        }
                    }
                    cursor += 1;
                }
                if best.is_finite() {
                    let step_align = align[at].min(DISCOVERY_ALIGN_CAP);
                    let val =
                        best + line[at - 1] * DISCOVERY_LINE_SCALE + step_align + LETTER_COST;
                    next[at] = val;
                    if val < row_min {
                        row_min = val;
                    }
                    any_next = true;
                } else {
                    next[at] = f32::INFINITY;
                }
            }
            if !any_next {
                if skipped < 2 {
                    skipped += 1;
                    let valid_end = prior_reach.partition_point(|&idx| idx <= local_upper);
                    for &idx in &prior_reach[..valid_end] {
                        if costs[idx].is_finite() {
                            costs[idx] += RELAXED_SKIP_PENALTY;
                        }
                    }
                    continue;
                }
                return None;
            }
            std::mem::swap(&mut costs, &mut next);
            from = to;
            if bounds.is_some() && dp_cutoff.is_finite() {
                let to_idx = step_idx + 1;
                let rem = suffix_lb[to_idx + 1];
                if (row_min as f64) + rem >= dp_cutoff as f64 {
                    count_cutoff_prune();
                    return None;
                }
            }
        }

        self.finish_prefix_final(
            from,
            end_letter,
            word_arc,
            min_split,
            max_end_at,
            cum_arc,
            |_, idx| costs[idx],
        )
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
        let last = self.decoder.count - 1;
        let mut last_pos_before_last = [usize::MAX; 26];
        for letter in 0..26usize {
            last_pos_before_last[letter] = self.decoder.reach[letter]
                .iter()
                .rev()
                .copied()
                .find(|&at| at < last)
                .unwrap_or(usize::MAX);
        }
        self.score_suffix_from_interior_impl(
            word.as_bytes(),
            min_start_at,
            max_split,
            cum_arc,
            total_arc,
            rows,
            &last_pos_before_last,
            None,
            None,
            min_start_at,
        )
    }

    #[allow(clippy::too_many_arguments)]
    fn score_suffix_from_interior_cached(
        &self,
        bytes: &[u8],
        min_start_at: usize,
        max_split: usize,
        min_split_for_cache: usize,
        cum_arc: &[f32; MAX_SAMPLES],
        total_arc: f32,
        rows: &mut [[f32; MAX_SAMPLES]; 2],
        last_pos_before_last: &[usize; 26],
        cache: &mut InteriorDpCache,
        bounds: &StepBounds,
        zone_worst: &[f32; SPLIT_ZONES],
        freq_bonus: f32,
    ) -> Option<(usize, f32)> {
        self.score_suffix_from_interior_impl(
            bytes,
            min_start_at,
            max_split,
            cum_arc,
            total_arc,
            rows,
            last_pos_before_last,
            Some((cache, bounds)),
            Some((zone_worst, freq_bonus)),
            min_split_for_cache,
        )
    }

    #[allow(clippy::too_many_arguments)]
    fn score_suffix_from_interior_impl(
        &self,
        bytes: &[u8],
        min_start_at: usize,
        max_split: usize,
        cum_arc: &[f32; MAX_SAMPLES],
        total_arc: f32,
        rows: &mut [[f32; MAX_SAMPLES]; 2],
        last_pos_before_last: &[usize; 26],
        cache: Option<(&mut InteriorDpCache, &StepBounds)>,
        cutoff_zones: Option<(&[f32; SPLIT_ZONES], f32)>,
        min_split_for_cache: usize,
    ) -> Option<(usize, f32)> {
        let mut letters = [0usize; MAX_GLIDE_LETTERS];
        let (len, word_arc) = self.parse_dedup_letters_and_arc(bytes, &mut letters)?;
        let (arc_lo, arc_hi) =
            suffix_legal_split_interval(word_arc, min_start_at, max_split, total_arc, cum_arc)?;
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
                let pos = last_pos_before_last[from];
                if pos == usize::MAX || pos < lower {
                    unreachable += 1;
                    if unreachable > 2 {
                        return None;
                    }
                }
            }
        }
        let last_align = self.decoder.align[last_letter].as_ref()?;
        let base = last_align[last] + LETTER_COST;
        let mut dp_cutoff = f32::INFINITY;
        if let Some((zone_worst, freq_bonus)) = cutoff_zones {
            let z_lo = split_zone(arc_lo, min_split_for_cache, max_split);
            let z_hi = split_zone(arc_hi, min_split_for_cache, max_split);
            let mut worst = f32::NEG_INFINITY;
            for zone in z_lo..=z_hi {
                if zone_worst[zone] > worst {
                    worst = zone_worst[zone];
                }
            }
            if worst.is_finite() {
                dp_cutoff = worst + freq_bonus + 1e-4;
                count_bucket_full_prune();
            }
        }
        let bounds = cache.as_ref().map(|(_, bounds)| **bounds);
        let mut prefix_lb = [0.0f64; MAX_GLIDE_LETTERS];
        if let Some(bounds) = bounds {
            prefix_lb[0] = bounds.min_split_step[start_letter] as f64;
            for j in 1..(len - 1) {
                prefix_lb[j] = prefix_lb[j - 1] + bounds.min_interior_step[letters[j]] as f64;
            }
            if dp_cutoff.is_finite() {
                let lb = base as f64 + prefix_lb[len - 2];
                if lb >= dp_cutoff as f64 {
                    count_cutoff_prune();
                    return None;
                }
            }
        }
        let local_lower = min_start_at + 1;
        let global_lower = min_split_for_cache + 1;
        let [mut costs, mut next] = rows.each_mut();
        let mut used_steps = 0usize;
        let mut to = last_letter;
        let mut cache_ready = false;
        if let Some((cache, _)) = cache {
            if cache
                .nodes
                .first()
                .is_some_and(|node| usize::from(node.letter) == last_letter)
            {
                let interior_count = len - 2;
                let mut node_idx = 0usize;
                while used_steps < interior_count && used_steps < DP_CACHE_MAX_DEPTH {
                    let from = letters[len - 2 - used_steps];
                    let child = cache.ensure_suffix_child(
                        node_idx,
                        from,
                        &self.decoder,
                        global_lower,
                    );
                    if child == DP_CACHE_BLOCKED || child == DP_CACHE_NO_CHILD {
                        break;
                    }
                    let node = cache.nodes[usize::from(child)];
                    if local_lower > node.boundary_req {
                        break;
                    }
                    if dp_cutoff.is_finite() {
                        let j = len - 2 - used_steps;
                        let rem = if j == 0 { 0.0 } else { prefix_lb[j - 1] };
                        if (node.row_min_global as f64) + rem >= dp_cutoff as f64 {
                            count_cutoff_prune();
                            return None;
                        }
                    }
                    node_idx = usize::from(child);
                    to = from;
                    used_steps += 1;
                }
                if used_steps == interior_count {
                    count_direct_cache_final();
                    let node = cache.nodes[node_idx];
                    let start = node.val_start as usize;
                    let reach_cur = &self.decoder.reach[to];
                    debug_assert_eq!(usize::from(node.val_len), reach_cur.len());
                    debug_assert!(node.valid_at != usize::MAX);
                    let prev_slice = &cache.pool[start..start + reach_cur.len()];
                    return self.finish_suffix_final(
                        start_letter,
                        to,
                        word_arc,
                        min_start_at,
                        max_split,
                        total_arc,
                        cum_arc,
                        |cursor, _| prev_slice[cursor],
                    );
                }
                if used_steps > 0 {
                    count_partial_cache_hit();
                    cache_ready = true;
                    let node = cache.nodes[node_idx];
                    let start = node.val_start as usize;
                    let reach_cur = &self.decoder.reach[to];
                    debug_assert_eq!(usize::from(node.val_len), reach_cur.len());
                    debug_assert!(node.valid_at != usize::MAX);
                    for (i, &pos) in reach_cur.iter().enumerate() {
                        costs[pos] = if pos >= local_lower {
                            cache.pool[start + i]
                        } else {
                            f32::INFINITY
                        };
                    }
                }
            }
        }
        if !cache_ready {
            for &idx in &self.decoder.reach[last_letter] {
                costs[idx] = f32::INFINITY;
            }
            costs[last] = base;
            used_steps = 0;
            to = last_letter;
        }
        let mut skipped = 0usize;
        let start_target_idx = (len - 2).saturating_sub(used_steps);

        for j in (1..=start_target_idx).rev() {
            let from = letters[j];
            let reach_from = &self.decoder.reach[from];
            if reach_from.is_empty() {
                if skipped >= 2 {
                    return None;
                }
                skipped += 1;
                let reach_to = &self.decoder.reach[to];
                let start_idx = reach_to.partition_point(|&idx| idx < min_start_at + 1);
                for &idx in &reach_to[start_idx..] {
                    if costs[idx].is_finite() {
                        costs[idx] += RELAXED_SKIP_PENALTY;
                    }
                }
                continue;
            }
            let line = self.decoder.line(from, to)?;
            let align = self.decoder.align[from].as_deref()?;
            let prior_reach = &self.decoder.reach[to];
            next[last] = f32::INFINITY;
            let lower = min_start_at + 1;
            let mut best = f32::INFINITY;
            let mut cursor = prior_reach.len();
            let mut any_prev = false;
            let mut row_min = f32::INFINITY;
            for &at in reach_from.iter().rev() {
                if at == last {
                    continue;
                }
                if at < lower {
                    break;
                }
                while cursor > 0 && prior_reach[cursor - 1] > at {
                    cursor -= 1;
                    let idx = prior_reach[cursor];
                    let c = costs[idx];
                    if c.is_finite() {
                        // 沿 `from -> to` 从 `at` 走到 `idx` 的折减连线代价。
                        let cand = c + line[idx - 1] * DISCOVERY_LINE_SCALE;
                        if cand < best {
                            best = cand;
                        }
                    }
                }
                if best.is_finite() {
                    let step_align = align[at].min(DISCOVERY_ALIGN_CAP);
                    let val =
                        best - line[at] * DISCOVERY_LINE_SCALE + step_align + LETTER_COST;
                    next[at] = val;
                    if val < row_min {
                        row_min = val;
                    }
                    any_prev = true;
                } else {
                    next[at] = f32::INFINITY;
                }
            }
            if !any_prev {
                if skipped < 2 {
                    skipped += 1;
                    let start_idx = prior_reach.partition_point(|&idx| idx < min_start_at + 1);
                    for &idx in &prior_reach[start_idx..] {
                        if costs[idx].is_finite() {
                            costs[idx] += RELAXED_SKIP_PENALTY;
                        }
                    }
                    continue;
                }
                return None;
            }
            std::mem::swap(&mut costs, &mut next);
            to = from;
            if bounds.is_some() && dp_cutoff.is_finite() {
                let rem = prefix_lb[j - 1];
                if (row_min as f64) + rem >= dp_cutoff as f64 {
                    count_cutoff_prune();
                    return None;
                }
            }
        }

        self.finish_suffix_final(
            start_letter,
            to,
            word_arc,
            min_start_at,
            max_split,
            total_arc,
            cum_arc,
            |_, idx| costs[idx],
        )
    }

    #[cfg(test)]
    #[allow(clippy::too_many_arguments)]
    pub(super) fn prefix_final_fused_vs_reference_for_test(
        &self,
        from: usize,
        end_letter: usize,
        word_arc: f32,
        min_split: usize,
        max_end_at: usize,
        cum_arc: &[f32; MAX_SAMPLES],
        prev: &[f32; MAX_SAMPLES],
    ) -> (Option<(usize, f32)>, Option<(usize, f32)>) {
        let fused = self.finish_prefix_final(
            from,
            end_letter,
            word_arc,
            min_split,
            max_end_at,
            cum_arc,
            |_, idx| prev[idx],
        );
        let reference = (|| {
            let reach_to = &self.decoder.reach[end_letter];
            if reach_to.is_empty() {
                return None;
            }
            let line = self.decoder.line(from, end_letter)?;
            let align = self.decoder.align[end_letter].as_deref()?;
            let prior_reach = &self.decoder.reach[from];
            let prior_valid_len = prior_reach.partition_point(|&idx| idx < max_end_at);
            let mut cursor = 0usize;
            let mut best = f32::INFINITY;
            let mut next = [f32::INFINITY; MAX_SAMPLES];
            next[0] = f32::INFINITY;
            let mut any_next = false;
            for &at in reach_to {
                if at == 0 {
                    continue;
                }
                if at > max_end_at {
                    break;
                }
                while cursor < prior_valid_len && prior_reach[cursor] < at {
                    let idx = prior_reach[cursor];
                    let c = prev[idx];
                    if c.is_finite() {
                        let cand = c - line[idx] * DISCOVERY_LINE_SCALE;
                        if cand < best {
                            best = cand;
                        }
                    }
                    cursor += 1;
                }
                if best.is_finite() {
                    next[at] = best
                        + line[at - 1] * DISCOVERY_LINE_SCALE
                        + align[at]
                        + LETTER_COST;
                    any_next = true;
                } else {
                    next[at] = f32::INFINITY;
                }
            }
            if !any_next {
                return None;
            }
            let mut best_pos = None;
            let mut best_cost = f32::INFINITY;
            for &at in reach_to {
                if at < min_split {
                    continue;
                }
                if at > max_end_at {
                    break;
                }
                let c = next[at];
                if !c.is_finite() {
                    continue;
                }
                let ratio = word_arc / cum_arc[at].max(0.5);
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
        })();
        (fused, reference)
    }

    #[cfg(test)]
    #[allow(clippy::too_many_arguments)]
    pub(super) fn suffix_final_fused_vs_reference_for_test(
        &self,
        start_letter: usize,
        to: usize,
        word_arc: f32,
        min_start_at: usize,
        max_split: usize,
        total_arc: f32,
        cum_arc: &[f32; MAX_SAMPLES],
        prev: &[f32; MAX_SAMPLES],
    ) -> (Option<(usize, f32)>, Option<(usize, f32)>) {
        let fused = self.finish_suffix_final(
            start_letter,
            to,
            word_arc,
            min_start_at,
            max_split,
            total_arc,
            cum_arc,
            |_, idx| prev[idx],
        );
        let reference = (|| {
            let reach_from = &self.decoder.reach[start_letter];
            if reach_from.is_empty() {
                return None;
            }
            let last = self.decoder.count - 1;
            let line = self.decoder.line(start_letter, to)?;
            let align = self.decoder.align[start_letter].as_deref()?;
            let prior_reach = &self.decoder.reach[to];
            let mut next = [f32::INFINITY; MAX_SAMPLES];
            next[last] = f32::INFINITY;
            let mut cursor = prior_reach.len();
            let mut best = f32::INFINITY;
            let mut any_prev = false;
            for &at in reach_from.iter().rev() {
                if at == last {
                    continue;
                }
                if at < min_start_at {
                    break;
                }
                while cursor > 0 && prior_reach[cursor - 1] > at {
                    cursor -= 1;
                    let idx = prior_reach[cursor];
                    let c = prev[idx];
                    if c.is_finite() {
                        let cand = c + line[idx - 1] * DISCOVERY_LINE_SCALE;
                        if cand < best {
                            best = cand;
                        }
                    }
                }
                if best.is_finite() {
                    next[at] = best - line[at] * DISCOVERY_LINE_SCALE
                        + align[at]
                        + LETTER_COST;
                    any_prev = true;
                } else {
                    next[at] = f32::INFINITY;
                }
            }
            if !any_prev {
                return None;
            }
            let mut best_pos = None;
            let mut best_cost = f32::INFINITY;
            for &at in reach_from {
                if at < min_start_at {
                    continue;
                }
                if at > max_split {
                    break;
                }
                let c = next[at];
                if !c.is_finite() {
                    continue;
                }
                let ratio = word_arc / (total_arc - cum_arc[at]).max(0.5);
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
        })();
        (fused, reference)
    }

    #[cfg(test)]
    #[allow(clippy::too_many_arguments)]
    pub(super) fn score_prefix_to_interior_cached_for_test(
        &self,
        bytes: &[u8],
        min_split: usize,
        max_end_at: usize,
        max_split_for_cache: usize,
        cum_arc: &[f32; MAX_SAMPLES],
        rows: &mut [[f32; MAX_SAMPLES]; 2],
        first_pos_after_0: &[usize; 26],
        cache: &mut InteriorDpCache,
        bounds: &StepBounds,
        zone_worst: &[f32; SPLIT_ZONES],
        freq_bonus: f32,
    ) -> Option<(usize, f32)> {
        self.score_prefix_to_interior_cached(
            bytes,
            min_split,
            max_end_at,
            max_split_for_cache,
            cum_arc,
            rows,
            first_pos_after_0,
            cache,
            bounds,
            zone_worst,
            freq_bonus,
        )
    }

    #[cfg(test)]
    #[allow(clippy::too_many_arguments)]
    pub(super) fn score_suffix_from_interior_cached_for_test(
        &self,
        bytes: &[u8],
        min_start_at: usize,
        max_split: usize,
        min_split_for_cache: usize,
        cum_arc: &[f32; MAX_SAMPLES],
        total_arc: f32,
        rows: &mut [[f32; MAX_SAMPLES]; 2],
        last_pos_before_last: &[usize; 26],
        cache: &mut InteriorDpCache,
        bounds: &StepBounds,
        zone_worst: &[f32; SPLIT_ZONES],
        freq_bonus: f32,
    ) -> Option<(usize, f32)> {
        self.score_suffix_from_interior_cached(
            bytes,
            min_start_at,
            max_split,
            min_split_for_cache,
            cum_arc,
            total_arc,
            rows,
            last_pos_before_last,
            cache,
            bounds,
            zone_worst,
            freq_bonus,
        )
    }

    #[allow(dead_code)]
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

#[allow(dead_code)]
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

#[inline]
fn prefix_arc_ratio(word_arc: f32, at: usize, cum_arc: &[f32; MAX_SAMPLES]) -> f32 {
    word_arc / cum_arc[at].max(0.5)
}

#[inline]
fn suffix_arc_ratio(
    word_arc: f32,
    at: usize,
    total_arc: f32,
    cum_arc: &[f32; MAX_SAMPLES],
) -> f32 {
    word_arc / (total_arc - cum_arc[at]).max(0.5)
}

/// 前向合法切点闭区间：`ratio = word_arc / max(cum_arc[at], 0.5)` 随 `at` 单调不增，
/// 在 `[min_split, max_end_at]` 上二分定位 `0.60 <= ratio <= 2.80` 的全部切点；无解返回 `None`。
pub(super) fn prefix_legal_split_interval(
    word_arc: f32,
    min_split: usize,
    max_end_at: usize,
    cum_arc: &[f32; MAX_SAMPLES],
) -> Option<(usize, usize)> {
    if min_split > max_end_at {
        return None;
    }
    if prefix_arc_ratio(word_arc, max_end_at, cum_arc) > 2.80
        || prefix_arc_ratio(word_arc, min_split, cum_arc) < 0.60
    {
        return None;
    }
    let mut left = min_split;
    let mut right = max_end_at + 1;
    while left < right {
        let mid = left + (right - left) / 2;
        if prefix_arc_ratio(word_arc, mid, cum_arc) <= 2.80 {
            right = mid;
        } else {
            left = mid + 1;
        }
    }
    let first_ok = left;
    let mut left = first_ok;
    let mut right = max_end_at + 1;
    while left < right {
        let mid = left + (right - left) / 2;
        if prefix_arc_ratio(word_arc, mid, cum_arc) < 0.60 {
            right = mid;
        } else {
            left = mid + 1;
        }
    }
    let last_ok = left.saturating_sub(1);
    (first_ok <= max_end_at && last_ok >= min_split && first_ok <= last_ok)
        .then_some((first_ok, last_ok))
}

/// 后向合法切点闭区间：`ratio = word_arc / max(total_arc - cum_arc[at], 0.5)` 随 `at` 单调不减，
/// 在 `[min_start_at, max_split]` 上二分定位 `0.60 <= ratio <= 2.80` 的全部切点；无解返回 `None`。
pub(super) fn suffix_legal_split_interval(
    word_arc: f32,
    min_start_at: usize,
    max_split: usize,
    total_arc: f32,
    cum_arc: &[f32; MAX_SAMPLES],
) -> Option<(usize, usize)> {
    if min_start_at > max_split {
        return None;
    }
    if suffix_arc_ratio(word_arc, min_start_at, total_arc, cum_arc) > 2.80
        || suffix_arc_ratio(word_arc, max_split, total_arc, cum_arc) < 0.60
    {
        return None;
    }
    let mut left = min_start_at;
    let mut right = max_split + 1;
    while left < right {
        let mid = left + (right - left) / 2;
        if suffix_arc_ratio(word_arc, mid, total_arc, cum_arc) >= 0.60 {
            right = mid;
        } else {
            left = mid + 1;
        }
    }
    let first_ok = left;
    let mut left = first_ok;
    let mut right = max_split + 1;
    while left < right {
        let mid = left + (right - left) / 2;
        if suffix_arc_ratio(word_arc, mid, total_arc, cum_arc) > 2.80 {
            right = mid;
        } else {
            left = mid + 1;
        }
    }
    let last_ok = left.saturating_sub(1);
    (first_ok <= max_split && last_ok >= min_start_at && first_ok <= last_ok)
        .then_some((first_ok, last_ok))
}

fn split_zone(idx: usize, min_split: usize, max_split: usize) -> usize {
    let span = (max_split - min_split + 1).max(1);
    let rel = idx.saturating_sub(min_split);
    ((rel * SPLIT_ZONES) / span).min(SPLIT_ZONES - 1)
}

fn push_zone_top<'a>(zone: &mut Vec<HalfMatch<'a>>, item: HalfMatch<'a>, cap: usize) -> bool {
    if let Some(existing) = zone.iter_mut().find(|x| x.letters == item.letters) {
        if item.rank_score < existing.rank_score {
            *existing = item;
            return true;
        }
        return false;
    }
    if zone.len() < cap {
        zone.push(item);
        return true;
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
        return true;
    }
    false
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
