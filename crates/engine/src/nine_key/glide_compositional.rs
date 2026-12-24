//! 九键超长轨迹 2+2 双段组合词桥接模块（Compositional Split-Stroke）：
//!
//! 针对真机 11–12 键四字超长词（如 `谷歌邮箱 = gu'ge + you'xiang`、`微信消息 = wei'xin + xiao'xi`、
//! `腾讯会议 = teng'xun + hui'yi`、`快递单号 = kuai'di + dan'hao`、`支付密码 = zhi'fu + mi'ma`）：
//! 1. **零短词开销**：仅在非预览且物理轨迹弧长 `>= 13.5` 键、采样点 `>= 36` 时触发，日常 1–3 字短中词零触发；
//! 2. **零分配双段发现**：复用 `msime-glide.bin` 九键 8×8 折叠路径索引，对左半段（从 `sample 0` 出发的前向 DP）
//!    与右半段（倒推至 `last_sample` 的后向 DP）在 5 个等宽弧长切分带内各保留最优 2 字高频半词路径；
//! 3. **同量纲整笔严格复评**：将衔接顺畅的左右半词拼接为完整折叠路径，统一交由 `score_collapsed_path_dual`
//!    在整条轨迹上做精确 DP + SHARK2/DTW 双通道复评，保证与整词直评严格同量纲、零误报；
//! 4. **零额外 SQL 往返**：返回最优 `(left_pinyin, right_pinyin, full_pinyin, digits, geom_cost)` 供调用方并入
//!    同一次 `exact_rows_for_keys` 批量查询完成 2+2 汉字合成，再交由共享 ONNX 整句模型终审。

use std::collections::HashSet;
use std::time::{Duration, Instant};

use super::glide::{
    iso_distance_xy, NineKeyDecoder, END_REPEAT_LOOP_BONUS, START_REPEAT_LOOP_BONUS,
};
use super::glide_lexicon::{
    collapsed_arc_mismatch_penalty, has_same_key_single_key_tail_syllable,
    score_collapsed_path_dual, ShapeContext, LEX_ENDPOINT_REACH, LEX_EXCESS_REPEAT_COST, LEX_REACH,
    LEX_SYLLABLE_COST,
};
use super::KEYPAD;
use crate::pinyin::glide::GlideLexiconBin;

/// 启动九键双段组合的最小物理弧长与最少采样点数：避开日常 1–2 字词与短 3 字词，覆盖 24% 切角后的 4 字超长轨迹（如「谷歌邮箱」切角弧长 ~12.7）。
const MIN_COMP_ARC_LEN: f32 = 11.5;
const MIN_COMP_SAMPLES: usize = 36;
/// 切分弧长分带数（覆盖 20%..80% 弧长的任意 2+2 切分比例）。
const SPLIT_ZONES: usize = 5;
/// 每个弧长分带每侧保留的最优半词路径上限。
const TOP_PER_ZONE: usize = 8;
/// 半词路径扫描的折叠键数范围（覆盖绝大多数 2 字词的 3–8 折叠键）。
const HALF_MIN_COLLAPSED: usize = 3;
const HALF_MAX_COLLAPSED: usize = 8;
/// 单桶半词扫描上限与半词最低词频代价上限（400 覆盖 `you'xiang(#192)`、`dao'hang(#203)`、`kuai'di(#217)`、`guo'qing(#359)` 等高频半词）。
const HALF_PER_BUCKET_CAP: usize = 400;
const HALF_MAX_WORD_COST: f32 = 3.2;
/// 半段模板弧长与实际子弧长偏离的排序权重（防止过短 3 键前缀挤掉真实 6–7 键半词）。
const SUB_ARC_MISMATCH_SCALE: f32 = 1.65;
/// 送入整笔 `score_collapsed_path_dual` 严格复评的最大拼接路径数。
const MAX_JOINED_REVAL: usize = 24;
/// 跨半段同边界键拼接允许的最大各向同性弧长间隙（匹配 `80×49pt` 宽扁九键 `iso_scales` 物理尺度）。
const SAME_BOUNDARY_MAX_GAP_ARC: f32 = 2.4;
/// 跨半段异边界键拼接允许的最大各向同性弧长间隙（覆盖如 `kuai'di(4) -> dan'hao(3)` 等自然弧形跨键跳步）。
const CROSS_BOUNDARY_MAX_GAP_ARC: f32 = 4.8;
/// 最终返回给联合查词的 2+2 拼音对上限。
const MAX_OUTPUT_PAIRS: usize = 24;
/// 路径多样性保底阶段中，允许真实 4 音节词典整词读音（`is_exact_whole`）跨路径保底的最大几何落后窗口。
const DIVERSE_EXACT_WHOLE_GEOM_WINDOW: f32 = 1.5;
/// 路径多样性保底阶段中，允许普通 2+2 合并路径各保留 1 条代表读音的最大几何落后窗口。
const DIVERSE_PATH_REP_GEOM_WINDOW: f32 = 1.2;
/// 竞争填满阶段中，单条合并路径的软上限：既保证主路径同码低频真词（如第 5 名的「国庆旅游」）稳定入选，
/// 又阻止单条路径的 16 组笛卡尔积占满 24 槽挤死次优真实路径（如「谷歌邮箱」）。
const PER_MERGED_PATH_SOFT_CAP: usize = 8;
/// 每侧路径展开的 2 音节读音上限。
const PER_HALF_ENTRIES_CAP: usize = 4;
/// 合并路径反查九键整词索引时提取的 4 音节词典读音上限。
const MERGED_WHOLE_ENTRIES_CAP: usize = 4;

#[inline]
fn pack_keys(keys: &[u8]) -> Option<u64> {
    if keys.len() < 2 || keys.len() > 16 {
        return None;
    }
    let mut packed = (keys.len() as u64) << 48;
    for (i, &k) in keys.iter().enumerate() {
        packed |= u64::from(k & 7) << (i * 3);
    }
    Some(packed)
}

#[inline]
fn split_four_syllable_halves(full_pinyin: &str) -> Option<(&str, &str)> {
    let mut apos = full_pinyin.match_indices('\'');
    let _first = apos.next()?;
    let (second_idx, _) = apos.next()?;
    let _third = apos.next()?;
    if apos.next().is_some() {
        return None;
    }
    Some((&full_pinyin[..second_idx], &full_pinyin[second_idx + 1..]))
}

/// 一条通过整笔严格复评的九键 2+2 双段组合命中。
#[derive(Clone, Debug)]
pub(super) struct NineKeyCompositionalPair {
    pub left_pinyin: String,
    pub right_pinyin: String,
    pub full_pinyin: String,
    pub digits: String,
    pub geom_cost: f32,
}

#[derive(Clone, Copy)]
struct HalfCandidate {
    packed: u64,
    entry_start: u32,
    entry_count: u16,
    first_key: u8,
    last_key: u8,
    boundary_sample: usize,
    dp_cost: f32,
    rank_cost: f32,
    word_cost: f32,
}

#[derive(Clone, Copy)]
struct JoinedCandidate {
    left: HalfCandidate,
    right: HalfCandidate,
    merged: [u8; 16],
    merged_len: usize,
    est_cost: f32,
}

#[inline]
fn unpack_keys(packed: u64, out: &mut [u8; 16]) -> usize {
    let klen = ((packed >> 48) as usize).min(16);
    for (i, slot) in out.iter_mut().take(klen).enumerate() {
        *slot = ((packed >> (i * 3)) & 7) as u8;
    }
    klen
}

/// 分层路径多样性挑选：
/// 1) 轮次 1A：在 `best_geom + DIVERSE_EXACT_WHOLE_GEOM_WINDOW` 窗口内，为每条反查命中真实 4 音节词典整词的合并路径
///    保底 1 条最优整词读音（确保如「谷歌邮箱」即使排在第 6+ 条拼接路径也能进入 SQLite 查词）；
/// 2) 轮次 1B：在 `best_geom + DIVERSE_PATH_REP_GEOM_WINDOW` 窗口内，为其余尚未入选的竞争路径各保底 1 条最优代表读音；
/// 3) 轮次 2：将剩余绝大部分名额按全局 `rank_score` 自由填满至 `limit`，避免高优主路径上的同码低频真词
///    （如「国庆旅游」之于同码高频「国庆具有」）被均分名额截断。
fn select_diverse_compositional_pairs(
    mut candidates: Vec<(NineKeyCompositionalPair, f32, u64, bool)>,
    limit: usize,
) -> Vec<NineKeyCompositionalPair> {
    candidates.sort_by(|a, b| {
        a.1.total_cmp(&b.1)
            .then_with(|| a.0.geom_cost.total_cmp(&b.0.geom_cost))
            .then_with(|| a.0.full_pinyin.cmp(&b.0.full_pinyin))
    });
    if candidates.len() <= limit {
        return candidates.into_iter().map(|(p, _, _, _)| p).collect();
    }

    let best_geom = candidates
        .iter()
        .map(|(p, _, _, _)| p.geom_cost)
        .fold(f32::INFINITY, f32::min);
    let exact_geom_cap = best_geom + DIVERSE_EXACT_WHOLE_GEOM_WINDOW;
    let rep_geom_cap = best_geom + DIVERSE_PATH_REP_GEOM_WINDOW;

    let mut chosen = vec![false; candidates.len()];
    let mut selected_indices: Vec<usize> = Vec::with_capacity(limit);
    let mut path_counts: std::collections::HashMap<u64, usize> =
        std::collections::HashMap::with_capacity(16);

    // 轮次 1A：窗口内每条含真实 4 音节词典整词读音的合并路径保底 1 槽。
    for (idx, (pair, _, merged_packed, is_exact_whole)) in candidates.iter().enumerate() {
        if selected_indices.len() >= limit {
            break;
        }
        if !*is_exact_whole || pair.geom_cost > exact_geom_cap {
            continue;
        }
        let cnt = path_counts.entry(*merged_packed).or_insert(0);
        if *cnt == 0 {
            *cnt = 1;
            chosen[idx] = true;
            selected_indices.push(idx);
        }
    }

    // 轮次 1B：窗口内其余竞争合并路径各保底 1 槽代表读音。
    for (idx, (pair, _, merged_packed, _)) in candidates.iter().enumerate() {
        if selected_indices.len() >= limit {
            break;
        }
        if chosen[idx] || pair.geom_cost > rep_geom_cap {
            continue;
        }
        let cnt = path_counts.entry(*merged_packed).or_insert(0);
        if *cnt == 0 {
            *cnt = 1;
            chosen[idx] = true;
            selected_indices.push(idx);
        }
    }

    // 轮次 2A：按全局排序填充至 `limit`，同时对每条合并路径施加软上限 `PER_MERGED_PATH_SOFT_CAP`，
    // 防止单条路径的 16 组笛卡尔积吃光剩余名额，把邻近真实路径上的第 2–4 位读音（如 `gu'ge'you'xiang`）挤出。
    for (idx, (_, _, merged_packed, _)) in candidates.iter().enumerate() {
        if selected_indices.len() >= limit {
            break;
        }
        if chosen[idx] {
            continue;
        }
        let cnt = path_counts.entry(*merged_packed).or_insert(0);
        if *cnt < PER_MERGED_PATH_SOFT_CAP {
            *cnt += 1;
            chosen[idx] = true;
            selected_indices.push(idx);
        }
    }

    // 轮次 2B：若不同路径总数很少导致尚未填满 `limit`，放开单路径软上限按全局顺序补满。
    for idx in 0..candidates.len() {
        if selected_indices.len() >= limit {
            break;
        }
        if !chosen[idx] {
            chosen[idx] = true;
            selected_indices.push(idx);
        }
    }

    selected_indices.sort_unstable();
    let mut out = Vec::with_capacity(selected_indices.len());
    let mut slots: Vec<Option<NineKeyCompositionalPair>> =
        candidates.into_iter().map(|(p, _, _, _)| Some(p)).collect();
    for idx in selected_indices {
        if let Some(pair) = slots[idx].take() {
            out.push(pair);
        }
    }
    out
}

/// 按切分中段 `[split_lo..=split_hi]` 的最小键对齐代价筛选并升序排列合法中段切分键：
/// 1) 若某键在中段完全无可达采样点，对应半词 DP 必然为空，直接跳过零浪费；
/// 2) 按中段贴合度升序扫描，根治固定 `0..8` 顺序在超时预算下饿死高编号键（如 `8`/`9`）的问题。
fn ordered_split_mid_keys(
    decoder: &NineKeyDecoder,
    lex_present_mask: u8,
    split_lo: usize,
    split_hi: usize,
) -> ([usize; 8], usize) {
    let mut scored = [(0usize, f32::INFINITY); 8];
    let mut len = 0usize;
    for k in 0..8usize {
        if (lex_present_mask & (1u8 << k)) == 0 {
            continue;
        }
        let reach = &decoder.reach[k];
        let lo_idx = reach.partition_point(|&t| t < split_lo);
        let mut best_align = f32::INFINITY;
        for &t in &reach[lo_idx..] {
            if t > split_hi {
                break;
            }
            let a = decoder.align[k][t];
            if a < best_align {
                best_align = a;
            }
        }
        if best_align.is_finite() {
            scored[len] = (k, best_align);
            len += 1;
        }
    }
    scored[..len].sort_by(|a, b| a.1.total_cmp(&b.1).then_with(|| a.0.cmp(&b.0)));
    let mut out = [0usize; 8];
    for i in 0..len {
        out[i] = scored[i].0;
    }
    (out, len)
}

#[inline]
fn record_joined_candidate(
    joined: &mut Vec<JoinedCandidate>,
    seen_pair_packed: &mut std::collections::HashMap<(u64, u64), usize>,
    pair: (u64, u64),
    est_cost: f32,
    build: impl FnOnce() -> JoinedCandidate,
) -> bool {
    use std::collections::hash_map::Entry;
    match seen_pair_packed.entry(pair) {
        Entry::Occupied(entry) => {
            let previous = &mut joined[*entry.get()];
            previous.est_cost = previous.est_cost.min(est_cost);
            false
        }
        Entry::Vacant(entry) => {
            entry.insert(joined.len());
            joined.push(build());
            true
        }
    }
}

#[inline]
fn half_arc_penalty(cand: &HalfCandidate) -> f32 {
    // rank_cost 含 dp、半段弧长罚分和词频项；仅取弧长罚分的非负部分，避免重复计词频。
    (cand.rank_cost - cand.dp_cost - cand.word_cost * 0.20).max(0.0)
}

#[inline]
fn joined_estimate_cost(left: &HalfCandidate, right: &HalfCandidate, bridge_cost: f32) -> f32 {
    left.dp_cost
        + half_arc_penalty(left)
        + bridge_cost
        + right.dp_cost
        + half_arc_penalty(right)
        + (left.word_cost + right.word_cost) * 0.25
}

#[inline]
fn sub_arc_penalty(tpl_arc: f32, actual_arc: f32) -> f32 {
    let ratio = tpl_arc.max(0.5) / actual_arc.max(0.5);
    ratio.ln().abs() * SUB_ARC_MISMATCH_SCALE
}

/// 在 `[split_lo ..= split_hi]` 范围内执行零分配前向 DP，把每条左半路径按 5 个弧长分带写入最优池。
#[allow(clippy::too_many_arguments)]
fn score_prefix_into_zones(
    keys: &[u8],
    packed: u64,
    entry_start: u32,
    entry_count: u16,
    word_cost: f32,
    tpl_arc: f32,
    decoder: &NineKeyDecoder,
    cum_arc: &[f32; 96],
    zone_bounds: &[f32; SPLIT_ZONES + 1],
    split_lo: usize,
    split_hi: usize,
    dp: &mut [f32; 96],
    next_dp: &mut [f32; 96],
    zones: &mut [Vec<HalfCandidate>; SPLIT_ZONES],
    zone_cutoffs: &mut [f32; SPLIT_ZONES],
) {
    let klen = keys.len();
    let first = usize::from(keys[0]);
    if decoder.reach[first].first() != Some(&0) {
        return;
    }
    let worst_cutoff = zone_cutoffs
        .iter()
        .copied()
        .fold(f32::NEG_INFINITY, f32::max);
    let start_align = decoder.align[first][0];
    if start_align >= worst_cutoff {
        return;
    }

    let mut active = [0usize; 96];
    let mut active_len = 1usize;
    active[0] = 0;
    dp[0] = start_align;

    let mut from_key = first;
    let mut prefix_min_dp = [f32::INFINITY; 96];
    for (step_idx, &to_u8) in keys[1..].iter().enumerate() {
        let to_key = usize::from(to_u8);
        let to_reach = &decoder.reach[to_key];
        let mut run_min = f32::INFINITY;
        for j in 0..active_len {
            let c = dp[active[j]];
            if c < run_min {
                run_min = c;
            }
            prefix_min_dp[j] = run_min;
        }
        let min_prev = active[0];
        let max_prev = active[active_len - 1];
        let line = &decoder.lines[from_key * 8 + to_key];
        let line_at_max_prev = if line.is_empty() { 0.0 } else { line[max_prev] };
        let start_idx = to_reach.partition_point(|&t| t <= min_prev);
        let is_last = step_idx + 2 == klen;
        let max_target = if is_last {
            split_hi
        } else {
            split_hi.saturating_sub(1)
        };

        let mut next_active = [0usize; 96];
        let mut next_len = 0usize;
        let mut hi = 0usize;
        for &t in &to_reach[start_idx..] {
            if t > max_target {
                break;
            }
            if is_last && t < split_lo {
                continue;
            }
            if !line.is_empty()
                && t > max_prev + 1
                && run_min + (line[t - 1] - line_at_max_prev) >= worst_cutoff
            {
                break;
            }
            let align_t = decoder.align[to_key][t];
            if run_min + align_t >= worst_cutoff {
                continue;
            }
            while hi < active_len && active[hi] < t {
                hi += 1;
            }
            let mut best = worst_cutoff;
            let line_tm1 = if line.is_empty() || t == 0 {
                0.0
            } else {
                line[t - 1]
            };
            for j in (0..hi).rev() {
                let prev_t = active[j];
                if !line.is_empty() && t > prev_t + 1 {
                    let min_possible = prefix_min_dp[j] + align_t + (line_tm1 - line[prev_t]);
                    if min_possible >= best {
                        break;
                    }
                }
                let base = dp[prev_t] + align_t;
                if base >= best {
                    continue;
                }
                let cand = base + decoder.segment_cost(from_key, to_key, prev_t, t);
                if cand < best {
                    best = cand;
                }
            }
            if best < worst_cutoff {
                next_dp[t] = best;
                next_active[next_len] = t;
                next_len += 1;
            }
        }
        for &idx in &active[..active_len] {
            dp[idx] = f32::INFINITY;
        }
        if next_len == 0 {
            return;
        }
        std::mem::swap(dp, next_dp);
        active[..next_len].copy_from_slice(&next_active[..next_len]);
        active_len = next_len;
        from_key = to_key;
    }

    // 按 5 个弧长分带各自取该路径的最优落点，入带保持 Top-K。
    let mut best_in_zone = [(usize::MAX, f32::INFINITY, f32::INFINITY); SPLIT_ZONES];
    for &t in &active[..active_len] {
        let dp_c = dp[t];
        dp[t] = f32::INFINITY;
        if t < split_lo || t > split_hi || !dp_c.is_finite() {
            continue;
        }
        let arc_t = cum_arc[t];
        let mut z = 0usize;
        while z + 1 < SPLIT_ZONES && arc_t >= zone_bounds[z + 1] {
            z += 1;
        }
        let rank_c = dp_c + sub_arc_penalty(tpl_arc, arc_t) + word_cost * 0.20;
        if rank_c < best_in_zone[z].2 {
            best_in_zone[z] = (t, dp_c, rank_c);
        }
    }
    let last_key = keys[klen - 1];
    for z in 0..SPLIT_ZONES {
        let (t, dp_c, rank_c) = best_in_zone[z];
        if t == usize::MAX || rank_c >= zone_cutoffs[z] {
            continue;
        }
        insert_half_into_zone(
            &mut zones[z],
            &mut zone_cutoffs[z],
            HalfCandidate {
                packed,
                entry_start,
                entry_count,
                first_key: keys[0],
                last_key,
                boundary_sample: t,
                dp_cost: dp_c,
                rank_cost: rank_c,
                word_cost,
            },
        );
    }
}

/// 从 `last_sample` 倒推至 `[split_lo ..= split_hi]` 执行零分配后向 DP，把每条右半路径按 5 个弧长分带写入最优池。
#[allow(clippy::too_many_arguments)]
fn score_suffix_into_zones(
    keys: &[u8],
    packed: u64,
    entry_start: u32,
    entry_count: u16,
    word_cost: f32,
    tpl_arc: f32,
    decoder: &NineKeyDecoder,
    cum_arc: &[f32; 96],
    total_arc: f32,
    zone_bounds: &[f32; SPLIT_ZONES + 1],
    split_lo: usize,
    split_hi: usize,
    dp: &mut [f32; 96],
    next_dp: &mut [f32; 96],
    zones: &mut [Vec<HalfCandidate>; SPLIT_ZONES],
    zone_cutoffs: &mut [f32; SPLIT_ZONES],
) {
    let klen = keys.len();
    let last_sample = decoder.count - 1;
    let last_key = usize::from(keys[klen - 1]);
    if decoder.reach[last_key].last() != Some(&last_sample) {
        return;
    }
    let worst_cutoff = zone_cutoffs
        .iter()
        .copied()
        .fold(f32::NEG_INFINITY, f32::max);
    let end_align = decoder.align[last_key][last_sample];
    if end_align >= worst_cutoff {
        return;
    }

    let mut active = [0usize; 96];
    let mut active_len = 1usize;
    active[0] = last_sample;
    dp[last_sample] = end_align;

    let mut to_key = last_key;
    let mut suffix_min_dp = [f32::INFINITY; 96];
    for step_rev in (0..(klen - 1)).rev() {
        let from_key = usize::from(keys[step_rev]);
        let from_reach = &decoder.reach[from_key];
        // `active` 保持严格升序；自右向左累计最小 DP 供无损早退。
        let mut run_min = f32::INFINITY;
        for j in (0..active_len).rev() {
            let c = dp[active[j]];
            if c < run_min {
                run_min = c;
            }
            suffix_min_dp[j] = run_min;
        }
        let max_next = active[active_len - 1];
        let min_next = active[0];
        let line = &decoder.lines[from_key * 8 + to_key];
        let line_at_min_next = if line.is_empty() || min_next == 0 {
            0.0
        } else {
            line[min_next - 1]
        };
        let is_first = step_rev == 0;
        let min_target = if is_first {
            split_lo
        } else {
            split_lo + 1
        };
        let end_idx = from_reach.partition_point(|&t| t < max_next);

        let mut next_active = [0usize; 96];
        let mut next_len = 0usize;
        let mut lo = 0usize;
        for &prev_t in &from_reach[..end_idx] {
            if prev_t < min_target {
                continue;
            }
            if is_first && prev_t > split_hi {
                break;
            }
            let align_p = decoder.align[from_key][prev_t];
            if run_min + align_p >= worst_cutoff {
                continue;
            }
            if !line.is_empty()
                && min_next > prev_t + 1
                && run_min + align_p + (line_at_min_next - line[prev_t]) >= worst_cutoff
            {
                continue;
            }
            while lo < active_len && active[lo] <= prev_t {
                lo += 1;
            }
            let mut best = worst_cutoff;
            let line_p = if line.is_empty() { 0.0 } else { line[prev_t] };
            for j in lo..active_len {
                let next_t = active[j];
                if !line.is_empty() && next_t > prev_t + 1 {
                    let min_possible = suffix_min_dp[j] + align_p + (line[next_t - 1] - line_p);
                    if min_possible >= best {
                        break;
                    }
                }
                let base = dp[next_t] + align_p;
                if base >= best {
                    continue;
                }
                let cand = base + decoder.segment_cost(from_key, to_key, prev_t, next_t);
                if cand < best {
                    best = cand;
                }
            }
            if best < worst_cutoff {
                next_dp[prev_t] = best;
                next_active[next_len] = prev_t;
                next_len += 1;
            }
        }
        for &idx in &active[..active_len] {
            dp[idx] = f32::INFINITY;
        }
        if next_len == 0 {
            return;
        }
        std::mem::swap(dp, next_dp);
        active[..next_len].copy_from_slice(&next_active[..next_len]);
        active_len = next_len;
        to_key = from_key;
    }

    let mut best_in_zone = [(usize::MAX, f32::INFINITY, f32::INFINITY); SPLIT_ZONES];
    for &t in &active[..active_len] {
        let dp_c = dp[t];
        dp[t] = f32::INFINITY;
        if t < split_lo || t > split_hi || !dp_c.is_finite() {
            continue;
        }
        let arc_t = cum_arc[t];
        let right_arc = (total_arc - arc_t).max(0.5);
        let mut z = 0usize;
        while z + 1 < SPLIT_ZONES && arc_t >= zone_bounds[z + 1] {
            z += 1;
        }
        let rank_c = dp_c + sub_arc_penalty(tpl_arc, right_arc) + word_cost * 0.20;
        if rank_c < best_in_zone[z].2 {
            best_in_zone[z] = (t, dp_c, rank_c);
        }
    }
    let first_key = keys[0];
    for z in 0..SPLIT_ZONES {
        let (t, dp_c, rank_c) = best_in_zone[z];
        if t == usize::MAX || rank_c >= zone_cutoffs[z] {
            continue;
        }
        insert_half_into_zone(
            &mut zones[z],
            &mut zone_cutoffs[z],
            HalfCandidate {
                packed,
                entry_start,
                entry_count,
                first_key,
                last_key: keys[klen - 1],
                boundary_sample: t,
                dp_cost: dp_c,
                rank_cost: rank_c,
                word_cost,
            },
        );
    }
}

fn insert_half_into_zone(zone: &mut Vec<HalfCandidate>, cutoff: &mut f32, cand: HalfCandidate) {
    if let Some(existing) = zone.iter_mut().find(|c| c.packed == cand.packed) {
        if cand.rank_cost < existing.rank_cost {
            *existing = cand;
            if zone.len() >= TOP_PER_ZONE {
                *cutoff = zone
                    .iter()
                    .map(|c| c.rank_cost)
                    .fold(f32::NEG_INFINITY, f32::max);
            }
        }
        return;
    }
    zone.push(cand);
    if zone.len() > TOP_PER_ZONE {
        let mut worst_idx = 0usize;
        let mut worst_c = zone[0].rank_cost;
        for (i, item) in zone.iter().enumerate().skip(1) {
            if item.rank_cost > worst_c {
                worst_c = item.rank_cost;
                worst_idx = i;
            }
        }
        zone.swap_remove(worst_idx);
        *cutoff = zone
            .iter()
            .map(|c| c.rank_cost)
            .fold(f32::NEG_INFINITY, f32::max);
    } else if zone.len() == TOP_PER_ZONE {
        *cutoff = zone
            .iter()
            .map(|c| c.rank_cost)
            .fold(f32::NEG_INFINITY, f32::max);
    }
}

/// 在超长九键轨迹上执行 2+2 双段组合发现与整笔严格复评，返回最优 2+2 读音对。
pub(super) fn score_nine_key_compositional(
    bin: &GlideLexiconBin,
    decoder: &NineKeyDecoder,
    centers: [(f32, f32); 8],
    iso_x: f32,
    iso_y: f32,
    is_preview: bool,
) -> Vec<NineKeyCompositionalPair> {
    if is_preview
        || decoder.arc_length < MIN_COMP_ARC_LEN
        || decoder.count < MIN_COMP_SAMPLES
        || decoder.count > 96
        || !bin.has_nine_key_index()
    {
        return Vec::new();
    }

    let count = decoder.count;
    let start_pt = (decoder.samples[0].x, decoder.samples[0].y);
    let end_pt = (decoder.samples[count - 1].x, decoder.samples[count - 1].y);

    let mut lex_start_mask = decoder.start_mask;
    let mut lex_end_mask = decoder.end_mask;
    let mut lex_present_mask = decoder.present_mask;
    for k in 0..8usize {
        let (cx, cy) = centers[k];
        if (start_pt.0 - cx).hypot(start_pt.1 - cy) <= LEX_ENDPOINT_REACH {
            lex_start_mask |= 1u8 << k;
        }
        if (end_pt.0 - cx).hypot(end_pt.1 - cy) <= LEX_ENDPOINT_REACH {
            lex_end_mask |= 1u8 << k;
        }
        if (lex_present_mask & (1u8 << k)) == 0
            && decoder
                .samples
                .iter()
                .any(|s| (s.x - cx).hypot(s.y - cy) <= LEX_REACH)
        {
            lex_present_mask |= 1u8 << k;
        }
    }

    let mut start_digits = [0usize; 8];
    let mut start_len = 0usize;
    let mut end_digits = [0usize; 8];
    let mut end_len = 0usize;
    for k in 0..8usize {
        if (lex_start_mask & (1u8 << k)) != 0 {
            start_digits[start_len] = k;
            start_len += 1;
        }
        if (lex_end_mask & (1u8 << k)) != 0 {
            end_digits[end_len] = k;
            end_len += 1;
        }
    }
    if start_len == 0 || end_len == 0 {
        return Vec::new();
    }
    start_digits[..start_len].sort_by(|&a, &b| {
        let da = (start_pt.0 - centers[a].0).powi(2) + (start_pt.1 - centers[a].1).powi(2);
        let db = (start_pt.0 - centers[b].0).powi(2) + (start_pt.1 - centers[b].1).powi(2);
        da.total_cmp(&db)
    });
    end_digits[..end_len].sort_by(|&a, &b| {
        let da = (end_pt.0 - centers[a].0).powi(2) + (end_pt.1 - centers[a].1).powi(2);
        let db = (end_pt.0 - centers[b].0).powi(2) + (end_pt.1 - centers[b].1).powi(2);
        da.total_cmp(&db)
    });
    let start_use = start_len.min(2);
    let end_use = end_len.min(2);

    // 预计算每个采样点的累计各向同性弧长与 5 个切分分带边界（覆盖 20%..80% 总弧长）。
    let mut cum_arc = [0.0f32; 96];
    for i in 1..count {
        cum_arc[i] = cum_arc[i - 1]
            + iso_distance_xy(
                decoder.samples[i - 1].x,
                decoder.samples[i - 1].y,
                decoder.samples[i].x,
                decoder.samples[i].y,
                iso_x,
                iso_y,
            );
    }
    let total_arc = cum_arc[count - 1].max(1.0);
    let arc_lo = total_arc * 0.20;
    let arc_hi = total_arc * 0.80;
    let mut zone_bounds = [0.0f32; SPLIT_ZONES + 1];
    for (i, slot) in zone_bounds.iter_mut().enumerate() {
        *slot = arc_lo + (arc_hi - arc_lo) * (i as f32 / SPLIT_ZONES as f32);
    }
    let split_lo = cum_arc[..count]
        .partition_point(|&a| a < arc_lo)
        .clamp(3, count - 4);
    let split_hi = cum_arc[..count]
        .partition_point(|&a| a <= arc_hi)
        .min(count - 4)
        .max(split_lo);

    let (mid_digits, mid_len) =
        ordered_split_mid_keys(decoder, lex_present_mask, split_lo, split_hi);
    if mid_len == 0 {
        return Vec::new();
    }

    let shape_ctx = ShapeContext::from_decoder(decoder, centers, iso_x, iso_y);
    let debug_scale: u64 = if cfg!(debug_assertions) { 8 } else { 1 };
    // 真机上 2+2 组合单侧仅 3ms 会在 4 字长词（如「谷歌邮箱」「高德导航」）中途截断，放宽至 6ms 保障真机完整扫描。
    let side_budget = Duration::from_millis(6 * debug_scale);
    let mut dp_buf = [f32::INFINITY; 96];
    let mut next_dp_buf = [f32::INFINITY; 96];

    // 1) 左半段 2 字高频半词发现（按中段贴合度升序遍历 `mid_k`，避免高编号键被预算截断饿死）
    let mut left_zones: [Vec<HalfCandidate>; SPLIT_ZONES] =
        std::array::from_fn(|_| Vec::with_capacity(TOP_PER_ZONE + 1));
    let mut left_cutoffs = [f32::INFINITY; SPLIT_ZONES];
    let left_started = Instant::now();
    let mut left_evals = 0usize;
    let mut left_timed_out = false;
    for &sk in &start_digits[..start_use] {
        if left_timed_out {
            break;
        }
        for &mid_k in &mid_digits[..mid_len] {
            if left_timed_out {
                break;
            }
            bin.for_each_nine_key_bucket_paths(
                sk,
                mid_k,
                lex_present_mask,
                HALF_MIN_COLLAPSED,
                HALF_MAX_COLLAPSED,
                HALF_PER_BUCKET_CAP,
                |packed, entry_start, entry_count, best_word_cost| {
                    if best_word_cost > HALF_MAX_WORD_COST {
                        return false;
                    }
                    left_evals += 1;
                    if left_evals & 63 == 0 && left_started.elapsed() >= side_budget {
                        left_timed_out = true;
                        return false;
                    }
                    let mut keys = [0u8; 16];
                    let klen = unpack_keys(packed, &mut keys);
                    if !(HALF_MIN_COLLAPSED..=HALF_MAX_COLLAPSED).contains(&klen) {
                        return true;
                    }
                    let tpl_arc = shape_ctx.template_arc_len(&keys[..klen]);
                    if tpl_arc > arc_hi * 1.65 {
                        return true;
                    }
                    score_prefix_into_zones(
                        &keys[..klen],
                        packed,
                        entry_start,
                        entry_count,
                        best_word_cost,
                        tpl_arc,
                        decoder,
                        &cum_arc,
                        &zone_bounds,
                        split_lo,
                        split_hi,
                        &mut dp_buf,
                        &mut next_dp_buf,
                        &mut left_zones,
                        &mut left_cutoffs,
                    );
                    true
                },
            );
        }
    }

    // 2) 右半段 2 字高频半词发现（按中段贴合度升序遍历 `mid_k`，避免高编号键被预算截断饿死）
    let mut right_zones: [Vec<HalfCandidate>; SPLIT_ZONES] =
        std::array::from_fn(|_| Vec::with_capacity(TOP_PER_ZONE + 1));
    let mut right_cutoffs = [f32::INFINITY; SPLIT_ZONES];
    let right_started = Instant::now();
    let mut right_evals = 0usize;
    let mut right_timed_out = false;
    for &ek in &end_digits[..end_use] {
        if right_timed_out {
            break;
        }
        for &mid_k in &mid_digits[..mid_len] {
            if right_timed_out {
                break;
            }
            bin.for_each_nine_key_bucket_paths(
                mid_k,
                ek,
                lex_present_mask,
                HALF_MIN_COLLAPSED,
                HALF_MAX_COLLAPSED,
                HALF_PER_BUCKET_CAP,
                |packed, entry_start, entry_count, best_word_cost| {
                    if best_word_cost > HALF_MAX_WORD_COST {
                        return false;
                    }
                    right_evals += 1;
                    if right_evals & 63 == 0 && right_started.elapsed() >= side_budget {
                        right_timed_out = true;
                        return false;
                    }
                    let mut keys = [0u8; 16];
                    let klen = unpack_keys(packed, &mut keys);
                    if !(HALF_MIN_COLLAPSED..=HALF_MAX_COLLAPSED).contains(&klen) {
                        return true;
                    }
                    let tpl_arc = shape_ctx.template_arc_len(&keys[..klen]);
                    if tpl_arc > arc_hi * 1.65 {
                        return true;
                    }
                    score_suffix_into_zones(
                        &keys[..klen],
                        packed,
                        entry_start,
                        entry_count,
                        best_word_cost,
                        tpl_arc,
                        decoder,
                        &cum_arc,
                        total_arc,
                        &zone_bounds,
                        split_lo,
                        split_hi,
                        &mut dp_buf,
                        &mut next_dp_buf,
                        &mut right_zones,
                        &mut right_cutoffs,
                    );
                    true
                },
            );
        }
    }

    // 3) 同带与相邻带拼接衔接顺畅的 (L, R) 对，取估算最优 Top-24 交由整笔精确复评。
    let mut joined: Vec<JoinedCandidate> = Vec::with_capacity(128);
    let mut seen_pair_packed = std::collections::HashMap::with_capacity(128);
    for z in 0..SPLIT_ZONES {
        for &l in &left_zones[z] {
            let mut l_keys = [0u8; 16];
            let l_len = unpack_keys(l.packed, &mut l_keys);
            let r_zone_lo = z.saturating_sub(1);
            let r_zone_hi = (z + 1).min(SPLIT_ZONES - 1);
            for rz in r_zone_lo..=r_zone_hi {
                for &r in &right_zones[rz] {
                    let same_boundary = l.last_key == r.first_key;
                    let bridge_cost = if same_boundary {
                        if r.boundary_sample < l.boundary_sample {
                            continue;
                        }
                        let gap_arc = cum_arc[r.boundary_sample] - cum_arc[l.boundary_sample];
                        if gap_arc > SAME_BOUNDARY_MAX_GAP_ARC {
                            continue;
                        }
                        gap_arc * 0.35
                    } else {
                        if r.boundary_sample <= l.boundary_sample {
                            continue;
                        }
                        let gap_arc = cum_arc[r.boundary_sample] - cum_arc[l.boundary_sample];
                        if gap_arc > CROSS_BOUNDARY_MAX_GAP_ARC {
                            continue;
                        }
                        decoder.segment_cost(
                            usize::from(l.last_key),
                            usize::from(r.first_key),
                            l.boundary_sample,
                            r.boundary_sample,
                        )
                    };
                    if !bridge_cost.is_finite() {
                        continue;
                    }
                    let mut r_keys = [0u8; 16];
                    let r_len = unpack_keys(r.packed, &mut r_keys);
                    let skip_r0 = usize::from(same_boundary);
                    let merged_len = l_len + r_len - skip_r0;
                    if !(6..=16).contains(&merged_len) {
                        continue;
                    }
                    // 相同左右路径可能在不同切分带相接。整笔复评只依赖合并键序，
                    // 取最优衔接代价，避免首次遇到的较差切点决定路径能否进入复评。
                    // 拼接收入左右半段既有弧长罚分，避免忽略弧长后过短半段挤占复评名额。
                    let est_cost = joined_estimate_cost(&l, &r, bridge_cost);
                    record_joined_candidate(
                        &mut joined,
                        &mut seen_pair_packed,
                        (l.packed, r.packed),
                        est_cost,
                        || {
                            let mut merged = [0u8; 16];
                            merged[..l_len].copy_from_slice(&l_keys[..l_len]);
                            merged[l_len..merged_len].copy_from_slice(&r_keys[skip_r0..r_len]);
                            JoinedCandidate {
                                left: l,
                                right: r,
                                merged,
                                merged_len,
                                est_cost,
                            }
                        },
                    );
                }
            }
        }
    }
    if joined.is_empty() {
        return Vec::new();
    }
    joined.sort_by(|a, b| a.est_cost.total_cmp(&b.est_cost));
    let joined_count = joined.len();
    joined.truncate(MAX_JOINED_REVAL);

    // 4) 对 Top-24 拼接路径执行整笔 `score_collapsed_path_dual` 严格同量纲复评，展开 2+2 高频读音对。
    // 元素格式：`(pair, rank_score, merged_packed, is_exact_whole)`。
    let mut results: Vec<(NineKeyCompositionalPair, f32, u64, bool)> =
        Vec::with_capacity(MAX_OUTPUT_PAIRS * 2);
    let mut seen_full: HashSet<String> = HashSet::with_capacity(MAX_OUTPUT_PAIRS * 2);
    let mut best_geom = f32::INFINITY;
    for jc in joined {
        let keys = &jc.merged[..jc.merged_len];
        let cutoff = if best_geom.is_finite() {
            best_geom + 4.5
        } else {
            f32::INFINITY
        };
        let Some(base_geom) = score_collapsed_path_dual(
            keys,
            decoder,
            &shape_ctx,
            &mut dp_buf,
            &mut next_dp_buf,
            false,
            cutoff,
        ) else {
            continue;
        };
        let arc_pen = collapsed_arc_mismatch_penalty(keys, 4, decoder);
        if base_geom + arc_pen < best_geom {
            best_geom = base_geom + arc_pen;
        }
        let merged_packed_opt = pack_keys(keys);
        let merged_group_key = merged_packed_opt.unwrap_or(jc.left.packed ^ jc.right.packed.rotate_left(17));

        // 先反查合并后的完整折叠路径在九键索引中是否已有真实 4 音节词典整词：
        // 即使某半段（如 `dan'hao` 在 `326426` 桶排第 22）被 `PER_HALF_ENTRIES_CAP = 4` 截断，
        // 或整词在原直评大桶中排在 `per_bucket_paths` 之后，只要合并路径命中即可零 OOV 噪声救回。
        if let Some(merged_packed) = merged_packed_opt {
            let mut whole_added = 0usize;
            bin.for_each_nine_key_exact_path_entries(
                usize::from(keys[0]),
                usize::from(keys[keys.len() - 1]),
                merged_packed,
                16,
                |entry| {
                    if entry.syl_count != 4 || whole_added >= MERGED_WHOLE_ENTRIES_CAP {
                        return;
                    }
                    let Some((lp, rp)) = split_four_syllable_halves(entry.pinyin_key) else {
                        return;
                    };
                    if !seen_full.insert(entry.pinyin_key.to_owned()) {
                        return;
                    }
                    whole_added += 1;
                    let mut digits = String::with_capacity(entry.pinyin_key.len());
                    for &b in entry.pinyin_key.as_bytes() {
                        if b.is_ascii_lowercase() {
                            digits.push(char::from(KEYPAD[usize::from(b - b'a')]));
                        }
                    }
                    let letter_len = digits.len();
                    let mut cost = base_geom;
                    if decoder.has_start_repeat && entry.starts_with_repeat {
                        cost -= START_REPEAT_LOOP_BONUS;
                    }
                    let eligible_end_repeat = decoder.has_end_repeat
                        && entry.ends_with_repeat
                        && !has_same_key_single_key_tail_syllable(entry.pinyin_key);
                    if eligible_end_repeat {
                        cost -= END_REPEAT_LOOP_BONUS;
                    }
                    let hidden_repeats = letter_len.saturating_sub(jc.merged_len);
                    let free_repeats = 2usize
                        + usize::from(decoder.has_start_repeat && entry.starts_with_repeat)
                        + usize::from(eligible_end_repeat);
                    let excess_repeat_pen = (hidden_repeats.saturating_sub(free_repeats) as f32
                        * LEX_EXCESS_REPEAT_COST)
                        .min(0.12);
                    let geom_cost = cost + arc_pen + 4.0 * LEX_SYLLABLE_COST + excess_repeat_pen;
                    let rank_score = geom_cost + entry.word_cost * 0.25;
                    results.push((
                        NineKeyCompositionalPair {
                            left_pinyin: lp.to_owned(),
                            right_pinyin: rp.to_owned(),
                            full_pinyin: entry.pinyin_key.to_owned(),
                            digits,
                            geom_cost,
                        },
                        rank_score,
                        merged_group_key,
                        true,
                    ));
                },
            );
        }

        // 分别提取左右路径中至多 `PER_HALF_ENTRIES_CAP` 条 2 音节读音。
        let mut left_entries: Vec<(String, f32, bool)> = Vec::with_capacity(PER_HALF_ENTRIES_CAP);
        bin.for_each_nine_key_path_entries(
            jc.left.entry_start,
            jc.left.entry_count,
            16,
            |entry| {
                if entry.syl_count == 2 && left_entries.len() < PER_HALF_ENTRIES_CAP {
                    left_entries.push((
                        entry.pinyin_key.to_owned(),
                        entry.word_cost,
                        entry.starts_with_repeat,
                    ));
                }
            },
        );
        if left_entries.is_empty() {
            continue;
        }
        let mut right_entries: Vec<(String, f32, bool)> = Vec::with_capacity(PER_HALF_ENTRIES_CAP);
        bin.for_each_nine_key_path_entries(
            jc.right.entry_start,
            jc.right.entry_count,
            16,
            |entry| {
                if entry.syl_count == 2 && right_entries.len() < PER_HALF_ENTRIES_CAP {
                    right_entries.push((
                        entry.pinyin_key.to_owned(),
                        entry.word_cost,
                        entry.ends_with_repeat,
                    ));
                }
            },
        );
        if right_entries.is_empty() {
            continue;
        }

        for (lp, lw, l_start_rep) in &left_entries {
            for (rp, rw, r_end_rep) in &right_entries {
                let mut full_pinyin = String::with_capacity(lp.len() + 1 + rp.len());
                full_pinyin.push_str(lp);
                full_pinyin.push('\'');
                full_pinyin.push_str(rp);
                if !seen_full.insert(full_pinyin.clone()) {
                    continue;
                }
                let mut digits = String::with_capacity(full_pinyin.len());
                for &b in full_pinyin.as_bytes() {
                    if b.is_ascii_lowercase() {
                        digits.push(char::from(KEYPAD[usize::from(b - b'a')]));
                    }
                }
                let letter_len = digits.len();
                let mut cost = base_geom;
                if decoder.has_start_repeat && *l_start_rep {
                    cost -= START_REPEAT_LOOP_BONUS;
                }
                let eligible_end_repeat = decoder.has_end_repeat
                    && *r_end_rep
                    && !has_same_key_single_key_tail_syllable(&full_pinyin);
                if eligible_end_repeat {
                    cost -= END_REPEAT_LOOP_BONUS;
                }
                let hidden_repeats = letter_len.saturating_sub(jc.merged_len);
                let free_repeats = 2usize
                    + usize::from(decoder.has_start_repeat && *l_start_rep)
                    + usize::from(eligible_end_repeat);
                let excess_repeat_pen = (hidden_repeats.saturating_sub(free_repeats) as f32
                    * LEX_EXCESS_REPEAT_COST)
                    .min(0.12);
                let geom_cost =
                    cost + arc_pen + 4.0 * LEX_SYLLABLE_COST + excess_repeat_pen;
                let rank_score = geom_cost + (*lw + *rw) * 0.25;
                results.push((
                    NineKeyCompositionalPair {
                        left_pinyin: lp.clone(),
                        right_pinyin: rp.clone(),
                        full_pinyin,
                        digits,
                        geom_cost,
                    },
                    rank_score,
                    merged_group_key,
                    false,
                ));
            }
        }
    }

    let expanded_count = results.len();
    let selected = select_diverse_compositional_pairs(results, MAX_OUTPUT_PAIRS);
    // 离线构建时显式开启。只输出阶段计数，避免记录触摸、读音或候选文本。
    if option_env!("MSIME_NK_COMP_STATS").is_some() {
        eprintln!(
            "[NK_COMP] left_timeout={left_timed_out} right_timeout={right_timed_out} joined={joined_count} rechecked={} expanded={expanded_count} kept={}",
            joined_count.min(MAX_JOINED_REVAL),
            selected.len(),
        );
    }
    selected
}

/// 2+2 合成权重校准区间：与真实 4 字词典词频同量纲，上限同时是拼接罚分减免的可信度门槛。
pub(super) const SYNTH_COMP_WEIGHT_MIN: i64 = 1000;
pub(super) const SYNTH_COMP_WEIGHT_MAX: i64 = 5000;

/// 计算词库外 2+2 组合的拼接罚分。
/// 仅当合成权重达到上限、几何领先为有限值且超过 `lead_margin` 时，按超出门槛的部分线性减免，
/// 最多减免 `max_penalty`，不产生负罚分；其余情况保留原始罚分。
#[inline]
pub(super) fn non_whole_comp_stitch_penalty(
    synth_w: i64,
    geom_cost: f32,
    best_whole_geom: f32,
    lead_margin: f32,
    max_penalty: f32,
) -> f32 {
    if synth_w < SYNTH_COMP_WEIGHT_MAX
        || !geom_cost.is_finite()
        || !best_whole_geom.is_finite()
    {
        return max_penalty;
    }
    let lead_excess = (best_whole_geom - geom_cost - lead_margin).max(0.0);
    let relief = lead_excess.min(max_penalty.max(0.0));
    (max_penalty - relief).max(0.0)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn stitch_penalty_relief_clamps_at_margin_nonfinite_and_low_weight() {
        let margin = 0.50;
        let max_penalty = 0.85;
        // 恰好领先门槛：无减免。
        assert!((non_whole_comp_stitch_penalty(5000, 3.5, 4.0, margin, max_penalty) - 0.85).abs() < 1e-6);
        // 非有限几何或无可比整词：无减免。
        assert_eq!(non_whole_comp_stitch_penalty(5000, f32::NAN, 4.0, margin, max_penalty), 0.85);
        assert_eq!(non_whole_comp_stitch_penalty(5000, 3.0, f32::INFINITY, margin, max_penalty), 0.85);
        // 未达权重上限：无减免。
        assert_eq!(non_whole_comp_stitch_penalty(4999, 3.0, 4.0, margin, max_penalty), 0.85);
        // 超过门槛的部分线性减免。
        let p = non_whole_comp_stitch_penalty(5000, 3.25, 4.0, margin, max_penalty);
        assert!((p - 0.60).abs() < 1e-6);
        // 截断为 0，不产生负罚分。
        assert_eq!(non_whole_comp_stitch_penalty(5000, 2.0, 4.0, margin, max_penalty), 0.0);
    }

    #[test]
    fn stitch_penalty_relief_is_monotonic_with_geom_lead() {
        let lead = |geom: f32| non_whole_comp_stitch_penalty(5000, geom, 5.0, 0.50, 0.85);
        assert!((lead(4.6) - 0.85).abs() < 1e-6);
        assert!((lead(4.4) - 0.75).abs() < 1e-6);
        assert!((lead(4.0) - 0.35).abs() < 1e-6);
        assert!(lead(3.5) <= lead(4.0));
        assert_eq!(lead(3.5), 0.0);
    }

    #[test]
    fn sub_arc_penalty_is_zero_on_exact_match_and_symmetric_in_log_ratio() {
        assert!((sub_arc_penalty(8.0, 8.0)).abs() < 1e-6);
        let p_double = sub_arc_penalty(16.0, 8.0);
        let p_half = sub_arc_penalty(4.0, 8.0);
        assert!(p_double > 1.0);
        assert!((p_double - p_half).abs() < 1e-5);
    }

    #[test]
    fn unpack_keys_round_trips_packed_nine_key_path() {
        let keys = [2u8, 6, 2, 1, 7, 4, 6, 7, 2, 0, 4, 2];
        let mut packed = (keys.len() as u64) << 48;
        for (i, &k) in keys.iter().enumerate() {
            packed |= u64::from(k) << (i * 3);
        }
        let mut out = [0u8; 16];
        let len = unpack_keys(packed, &mut out);
        assert_eq!(len, keys.len());
        assert_eq!(&out[..len], &keys);
    }

    #[test]
    fn insert_half_into_zone_dedupes_and_maintains_top_k_cutoff() {
        let mk = |packed: u64, rank_cost: f32| HalfCandidate {
            packed,
            entry_start: 0,
            entry_count: 1,
            first_key: 0,
            last_key: 1,
            boundary_sample: 10,
            dp_cost: rank_cost,
            rank_cost,
            word_cost: 0.5,
        };
        let mut zone = Vec::new();
        let mut cutoff = f32::INFINITY;
        for i in 0..(TOP_PER_ZONE as u64 + 4) {
            insert_half_into_zone(&mut zone, &mut cutoff, mk(100 + i, 5.0 - i as f32 * 0.25));
        }
        assert_eq!(zone.len(), TOP_PER_ZONE);
        let actual_max = zone
            .iter()
            .map(|c| c.rank_cost)
            .fold(f32::NEG_INFINITY, f32::max);
        assert!((cutoff - actual_max).abs() < 1e-6);

        // 相同 packed 若 rank_cost 更优应原地更新且不增加元素个数。
        let best_packed = zone[0].packed;
        insert_half_into_zone(&mut zone, &mut cutoff, mk(best_packed, 0.1));
        assert_eq!(zone.len(), TOP_PER_ZONE);
        assert!(
            zone.iter()
                .find(|c| c.packed == best_packed)
                .is_some_and(|c| (c.rank_cost - 0.1).abs() < 1e-6)
        );
    }

    fn synth_joined_candidate(est_cost: f32, tag: u8) -> JoinedCandidate {
        let half = HalfCandidate {
            packed: u64::from(tag),
            entry_start: 0,
            entry_count: 1,
            first_key: 1,
            last_key: 2,
            boundary_sample: 10,
            dp_cost: 0.0,
            rank_cost: 0.0,
            word_cost: 0.0,
        };
        JoinedCandidate {
            left: half,
            right: half,
            merged: [tag; 16],
            merged_len: usize::from(tag),
            est_cost,
        }
    }

    #[test]
    fn record_joined_candidate_keeps_better_cost_when_same_pair_seen_later() {
        let mut joined = Vec::new();
        let mut seen = std::collections::HashMap::new();
        let pair = (11u64, 22u64);
        assert!(record_joined_candidate(
            &mut joined,
            &mut seen,
            pair,
            5.0,
            || synth_joined_candidate(5.0, 3),
        ));
        assert_eq!(joined.len(), 1);
        assert!(!record_joined_candidate(
            &mut joined,
            &mut seen,
            pair,
            2.0,
            || synth_joined_candidate(2.0, 9),
        ));
        assert_eq!(joined.len(), 1);
        assert_eq!(seen.len(), 1);
        assert!((joined[0].est_cost - 2.0).abs() < 1e-6);
        assert_eq!(joined[0].merged_len, 3);
        assert_eq!(joined[0].merged[0], 3);
    }

    #[test]
    fn record_joined_candidate_ignores_worse_cost_when_same_pair_seen_later() {
        let mut joined = Vec::new();
        let mut seen = std::collections::HashMap::new();
        let pair = (11u64, 22u64);
        assert!(record_joined_candidate(
            &mut joined,
            &mut seen,
            pair,
            2.0,
            || synth_joined_candidate(2.0, 3),
        ));
        assert!(!record_joined_candidate(
            &mut joined,
            &mut seen,
            pair,
            5.0,
            || synth_joined_candidate(5.0, 9),
        ));
        assert_eq!(joined.len(), 1);
        assert_eq!(seen.len(), 1);
        assert!((joined[0].est_cost - 2.0).abs() < 1e-6);
        assert_eq!(joined[0].merged_len, 3);
        assert_eq!(joined[0].merged[0], 3);
    }

    #[test]
    fn record_joined_candidate_keeps_different_pairs_independent() {
        let mut joined = Vec::new();
        let mut seen = std::collections::HashMap::new();
        let pair_a = (11u64, 22u64);
        let pair_b = (11u64, 23u64);
        let pair_c = (12u64, 22u64);
        assert!(record_joined_candidate(
            &mut joined,
            &mut seen,
            pair_a,
            4.0,
            || synth_joined_candidate(4.0, 1),
        ));
        assert!(record_joined_candidate(
            &mut joined,
            &mut seen,
            pair_b,
            6.0,
            || synth_joined_candidate(6.0, 2),
        ));
        assert!(record_joined_candidate(
            &mut joined,
            &mut seen,
            pair_c,
            7.0,
            || synth_joined_candidate(7.0, 3),
        ));
        assert_eq!(joined.len(), 3);
        assert_eq!(seen.len(), 3);
        assert!(!record_joined_candidate(
            &mut joined,
            &mut seen,
            pair_b,
            1.0,
            || synth_joined_candidate(1.0, 9),
        ));
        assert_eq!(joined.len(), 3);
        assert_eq!(seen.len(), 3);
        assert!((joined[0].est_cost - 4.0).abs() < 1e-6);
        assert!((joined[1].est_cost - 1.0).abs() < 1e-6);
        assert!((joined[2].est_cost - 7.0).abs() < 1e-6);
        assert_eq!(joined[1].merged[0], 2);
    }

    #[test]
    fn joined_estimate_cost_adds_nonnegative_half_arc_penalties_without_word_double_count() {
        let half = |dp_cost: f32, rank_cost: f32, word_cost: f32| HalfCandidate {
            packed: 1,
            entry_start: 0,
            entry_count: 1,
            first_key: 1,
            last_key: 2,
            boundary_sample: 10,
            dp_cost,
            rank_cost,
            word_cost,
        };
        // 弧长罚分 0.6，词频项 0.20*1.0 已包含在 rank_cost 内，不应再被取进罚分。
        let left = half(1.0, 1.0 + 0.6 + 0.20, 1.0);
        assert!((half_arc_penalty(&left) - 0.6).abs() < 1e-6);
        // 缺失弧长罚分时钳制为 0，不产生负代价。
        let right = half(2.0, 2.0 + 0.20, 1.0);
        assert!(half_arc_penalty(&right).abs() < 1e-6);
        // 1.0 + 0.6 + 3.0 + 2.0 + 0 + 0.25*(1.0+1.0) = 7.1
        let est = joined_estimate_cost(&left, &right, 3.0);
        assert!((est - 7.1).abs() < 1e-5);
    }

    #[test]
    fn split_four_syllable_halves_accepts_only_four_syllables() {
        assert_eq!(
            split_four_syllable_halves("kuai'di'dan'hao"),
            Some(("kuai'di", "dan'hao"))
        );
        assert_eq!(split_four_syllable_halves("wei'xin"), None);
        assert_eq!(split_four_syllable_halves("zhang'jing'yi"), None);
        assert_eq!(split_four_syllable_halves("zhao'wo'men'lao'shi"), None);
    }

    #[test]
    fn select_diverse_compositional_pairs_preserves_primary_depth_and_secondary_paths() {
        let mk = |full: &str, geom: f32, rank: f32, packed: u64, exact: bool| {
            let (l, r) = split_four_syllable_halves(full).unwrap_or(("a'b", "c'd"));
            (
                NineKeyCompositionalPair {
                    left_pinyin: l.to_owned(),
                    right_pinyin: r.to_owned(),
                    full_pinyin: full.to_owned(),
                    digits: String::new(),
                    geom_cost: geom,
                },
                rank,
                packed,
                exact,
            )
        };
        // 路径 A 含 16 条笛卡尔积读音（模拟 `484386894264` 霸占名额）；
        // 路径 A 第 5 名为同码低频真词（模拟 `guo'qing'lv'you`），
        // 路径 B 第 2 名为次优竞争路径真词（模拟 `gu'ge'you'xiang`），
        // 路径 C 含真实 4 音节词典整词（`is_exact_whole = true`）。
        let mut cands = Vec::new();
        for i in 0..16u32 {
            cands.push(mk(
                &format!("a'a'b'b{i}"),
                5.0,
                5.0 + i as f32 * 0.02,
                0xAAA,
                false,
            ));
        }
        cands.push(mk("hui'he'you'xiang", 5.3, 5.40, 0xBBB, false));
        cands.push(mk("gu'ge'you'xiang", 5.3, 5.45, 0xBBB, false));
        cands.push(mk("kuai'di'dan'hao", 6.2, 6.50, 0xCCC, true));

        let picked = select_diverse_compositional_pairs(cands, 12);
        let names: Vec<&str> = picked.iter().map(|p| p.full_pinyin.as_str()).collect();
        assert_eq!(picked.len(), 12);
        // 主路径第 5 名（index 4）仍在软上限 8 内，稳定保留。
        assert!(names.contains(&"a'a'b'b4"), "主路径第 5 名不应被截断: {names:?}");
        // 次优路径的第 1、2 名（`gu'ge'you'xiang`）不被主路径 16 条笛卡尔积挤出。
        assert!(
            names.contains(&"gu'ge'you'xiang"),
            "次优竞争路径应稳定保留: {names:?}"
        );
        // 窗口内（6.2 <= 5.0 + 1.5）真实 4 音节词典整词保底入选。
        assert!(
            names.contains(&"kuai'di'dan'hao"),
            "窗口内 exact_whole 整词应保底入选: {names:?}"
        );
    }

    #[test]
    fn ordered_split_mid_keys_prioritizes_high_digit_mid_hit_and_prunes_unreachable() {
        let kb = super::super::glide::tests::nine_key_keyboard();
        // 构造一条中段严格经过键 9（k=7）而完全远离键 2（k=0）的轨迹：4 -> 9 -> 6。
        let pts = super::super::glide::tests::stroke_digits(&kb, "496");
        let prep = super::super::glide::tests::build_nine_key_decoder_for_test(&kb, &pts);
        let n = prep.count;
        let split_lo = n / 3;
        let split_hi = (n * 2) / 3;
        let (ordered, len) = ordered_split_mid_keys(&prep, 0xff, split_lo, split_hi);
        assert!(len >= 1);
        assert_eq!(
            ordered[0], 7,
            "中段精准命中键 9 (idx 7) 时应排在扫描首位而非固定 0..8 末尾: {:?}",
            &ordered[..len]
        );
        assert!(
            !ordered[..len].contains(&0),
            "中段不可达键 2 (idx 0) 应被剪枝跳过: {:?}",
            &ordered[..len]
        );
    }


}
