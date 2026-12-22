//! 中英混合滑行的英文词表几何匹配，复用拼音滑行的轨迹度量。

use super::*;

/// 词典中高频全拼词条的紧凑滑行索引：按起手字母分桶懒加载，用位掩码 O(1) 筛掉无关词后直接交由 `GlideMatcher` 零分配打分，彻底消除多音节常用词在纯字母束搜索中被挤掉的问题。
#[derive(Clone, Debug)]
pub struct GlideLexiconEntry {
    pub letters: Box<str>,
    pub letter_mask: u32,
    pub last: u8,
}

impl GlideLexiconEntry {
    /// 从词典的 `'` 分隔拼音键（如 `"xian'zai"`）构造紧凑索引；长度越界或含非小写字母时返回 `None`。
    pub fn from_key(key: &str) -> Option<Self> {
        let mut letters = String::with_capacity(key.len());
        let mut mask = 0u32;
        for byte in key.bytes() {
            if byte == b'\'' {
                continue;
            }
            if !byte.is_ascii_lowercase() {
                return None;
            }
            mask |= 1u32 << (byte - b'a');
            letters.push(char::from(byte));
        }
        if !(2..=MAX_GLIDE_LETTERS).contains(&letters.len()) {
            return None;
        }
        let last = letters.as_bytes()[letters.len() - 1] - b'a';
        Some(Self {
            letters: letters.into_boxed_str(),
            letter_mask: mask,
            last,
        })
    }
}

/// SHARK2 形状通道的固定重采样点数（全部在栈上完成，零堆分配）。
pub(super) const SHAPE_POINTS: usize = 24;
/// 形状与位置带状 DTW 的时间偏移带宽（±2 步，约 ±8% 弧长弹性，吸收快慢不均与不对称切弯）。
const DTW_BAND: usize = 2;
const PREVIEW_SHARP_THRESHOLD: f32 = 3.8;
const SHAPE_OUT_OF_REACH_PENALTY: f32 = 0.75;
/// 词典直评通道对缩手/圆角切弯的放宽邻域半径（键宽单位）：避免单手滑长词时边缘键（`a`/`q`/`i`/`o`）被硬拒。
pub(super) const LEXICON_NEAR_DISTANCE: f32 = 2.45;
pub(super) const LEXICON_ENDPOINT_NEAR: f32 = 1.65;
/// 急转拐点沿外角平分线方向触发扩域的转角阈值、额外半径系数（`turn == 1.0` 时由 `2.45` 放宽至 `2.95` 键）
/// 与窄扇区余弦平方阈值（`cos >= 0.65`，约 ±49° 外侧扇区），精准救回被强切角切掉的边缘顶点键且减少侧向杂键。
const LEXICON_CORNER_OUTWARD_TURN: f32 = 0.50;
const LEXICON_CORNER_OUTWARD_EXTRA: f32 = 0.50;
const LEXICON_CORNER_OUTWARD_COS_SQ: f32 = 0.4225;
/// 形状归一化均方误差、绝对位置均方误差、局部峰值偏移、方向一致性、弧长比例与基础偏置，对齐束搜索几何代价尺度（防止干净笔画上形状通道反超精确位置匹配）。
const SHAPE_MSE_SCALE: f32 = 34.0;
const LOC_MSE_SCALE: f32 = 4.2;
const LOC_PEAK_SCALE: f32 = 2.1;
/// 切向夹角误差对多拐角切弯真词与少拐角近邻假词具有尺度/偏移无关的强区分度，取 `10.0`（位于 `8.0–12.0` 稳定平台中央）。
const SHAPE_DIR_SCALE: f32 = 10.0;

/// 本构建实际编入的方向权重；离线评测程序读取它写进自证（attestation）行，防止“标签 4.0、二进制 10.0”的错标归档。
pub fn compiled_shape_dir_scale() -> f32 {
    SHAPE_DIR_SCALE
}
const SHAPE_ARC_RATIO_SCALE: f32 = 5.0;
/// 局部急转弧长罚分修正：切角会把模板顶点内缩，使候选弧长比 `> 1` 不再代表路径不匹配。
/// 轨迹每检出 1 个急转采样点（`turn >= 0.45`），就折减 35% 的超额弧长比例（最多折尽）。
/// 只依赖轨迹局部转角和候选模板几何；无急转采样点或弧长未超长时与原版完全一致。
const TURN_ARC_DISCOUNT: f32 = 0.35;
const TURN_ARC_TURN_THRESHOLD: f32 = 0.45;
/// 离线对照可覆盖的折减系数（默认 0.35 为产品值；0 为原版几何）。
static TURN_ARC_DISCOUNT_BITS: std::sync::atomic::AtomicU32 =
    std::sync::atomic::AtomicU32::new(TURN_ARC_DISCOUNT.to_bits());

#[doc(hidden)]
pub fn set_glide_turn_arc_discount(discount: f32) {
    TURN_ARC_DISCOUNT_BITS.store(
        discount.clamp(0.0, 1.0).to_bits(),
        std::sync::atomic::Ordering::Relaxed,
    );
}

#[doc(hidden)]
pub fn glide_turn_arc_discount() -> f32 {
    f32::from_bits(TURN_ARC_DISCOUNT_BITS.load(std::sync::atomic::Ordering::Relaxed))
}

pub(super) const SHAPE_BASE_BIAS: f32 = 2.15;
pub(super) const SHAPE_ROUNDED_BIAS: f32 = 0.25;
pub(super) const SHAPE_LETTER_SCALE: f32 = LETTER_COST;

/// 快速计算折线总弧长，供重采样与 DTW 之前做 O(len) 弧长门控早退。
pub(super) fn polyline_arc_len(points: &[(f32, f32)]) -> f32 {
    let mut total = 0.0f32;
    for pair in points.windows(2) {
        total += ((pair[1].0 - pair[0].0).powi(2) + (pair[1].1 - pair[0].1).powi(2)).sqrt();
    }
    total
}

/// 对折线中间拐点执行一轮 Chaikin 圆角切弯（`t = 0.25`，首尾锚点不动），模拟真实人手拇指弧线切弯后的模板形状。
pub(super) fn smooth_polyline_corners(
    points: &[(f32, f32)],
    out: &mut [(f32, f32); MAX_GLIDE_LETTERS * 2],
) -> usize {
    if points.len() < 3 {
        for (i, &p) in points.iter().enumerate() {
            out[i] = p;
        }
        return points.len();
    }
    const T: f32 = 0.25;
    let mut n = 0usize;
    out[n] = points[0];
    n += 1;
    for i in 0..(points.len() - 1) {
        let a = points[i];
        let b = points[i + 1];
        if i > 0 && n < out.len() {
            out[n] = (a.0 * (1.0 - T) + b.0 * T, a.1 * (1.0 - T) + b.1 * T);
            n += 1;
        }
        if i + 2 < points.len() && n < out.len() {
            out[n] = (a.0 * T + b.0 * (1.0 - T), a.1 * T + b.1 * (1.0 - T));
            n += 1;
        }
    }
    if n < out.len() {
        out[n] = points[points.len() - 1];
        n += 1;
    }
    n
}

/// 在栈上计算两条定长重采样折线的有界 Sakoe-Chiba 带状 DTW 均方误差（零堆分配）；
/// 当某一行最小累计误差已超过 `max_mse * SHAPE_POINTS` 时立即早退，与无早退版本数学等价但跳过绝大多数不匹配词条的后半段计算。
pub(super) fn banded_dtw_mse_bounded(
    a: &[(f32, f32); SHAPE_POINTS],
    b: &[(f32, f32); SHAPE_POINTS],
    max_mse: f32,
) -> f32 {
    let max_total = max_mse * SHAPE_POINTS as f32;
    let mut costs = [f32::INFINITY; SHAPE_POINTS];
    let d0 = (a[0].0 - b[0].0).powi(2) + (a[0].1 - b[0].1).powi(2);
    if d0 > max_total {
        return f32::INFINITY;
    }
    costs[0] = d0;
    for j in 1..=DTW_BAND.min(SHAPE_POINTS - 1) {
        let d = (a[0].0 - b[j].0).powi(2) + (a[0].1 - b[j].1).powi(2);
        costs[j] = costs[j - 1] + d;
    }
    for i in 1..SHAPE_POINTS {
        let j_start = i.saturating_sub(DTW_BAND);
        let j_end = (i + DTW_BAND).min(SHAPE_POINTS - 1);
        // 带窗口只向右移动。覆盖上一行前保存左上角，带外左邻始终不可达。
        let mut diagonal = if j_start == 0 {
            f32::INFINITY
        } else {
            costs[j_start - 1]
        };
        let mut left = f32::INFINITY;
        let mut row_min = f32::INFINITY;
        for j in j_start..=j_end {
            let d = (a[i].0 - b[j].0).powi(2) + (a[i].1 - b[j].1).powi(2);
            let above = costs[j];
            let val = d + above.min(diagonal).min(left);
            diagonal = above;
            left = val;
            costs[j] = val;
            row_min = row_min.min(val);
        }
        if row_min > max_total {
            return f32::INFINITY;
        }
    }
    costs[SHAPE_POINTS - 1] / SHAPE_POINTS as f32
}

/// 复用外部已算好的 `seg_lens` 与 `total_len`，把折线按等弧长重采样成 `SHAPE_POINTS` 个点（消除重复 `sqrt`）。
fn resample_raw_with_seg_lens(
    points: &[(f32, f32)],
    seg_lens: &[f32],
    total_len: f32,
) -> [(f32, f32); SHAPE_POINTS] {
    let mut raw = [(0.0f32, 0.0f32); SHAPE_POINTS];
    if points.is_empty() {
        return raw;
    }
    if points.len() == 1 || total_len <= 1e-5 {
        raw.fill(points[0]);
        return raw;
    }
    raw[0] = points[0];
    raw[SHAPE_POINTS - 1] = points[points.len() - 1];
    let step = total_len / (SHAPE_POINTS - 1) as f32;
    let mut seg_idx = 0usize;
    let mut seg_start_arc = 0.0f32;
    let mut seg_len = seg_lens[0];
    for k in 1..(SHAPE_POINTS - 1) {
        let target = step * k as f32;
        while seg_idx + 2 < points.len() && seg_start_arc + seg_len < target {
            seg_start_arc += seg_len;
            seg_idx += 1;
            seg_len = seg_lens[seg_idx];
        }
        let a = points[seg_idx];
        let b = points[seg_idx + 1];
        let t = if seg_len > 1e-5 {
            ((target - seg_start_arc) / seg_len).clamp(0.0, 1.0)
        } else {
            0.0
        };
        raw[k] = (a.0 + (b.0 - a.0) * t, a.1 + (b.1 - a.1) * t);
    }
    raw
}

/// 零均值 + 最大包络跨度归一化（与 `resample_polyline` 完全一致）。
fn normalize_shape_points(raw: &[(f32, f32); SHAPE_POINTS]) -> [(f32, f32); SHAPE_POINTS] {
    let mut sum_x = 0.0f32;
    let mut sum_y = 0.0f32;
    let mut min_x = f32::INFINITY;
    let mut max_x = f32::NEG_INFINITY;
    let mut min_y = f32::INFINITY;
    let mut max_y = f32::NEG_INFINITY;
    for &(x, y) in raw {
        sum_x += x;
        sum_y += y;
        min_x = min_x.min(x);
        max_x = max_x.max(x);
        min_y = min_y.min(y);
        max_y = max_y.max(y);
    }
    let inv_n = 1.0 / SHAPE_POINTS as f32;
    let cx = sum_x * inv_n;
    let cy = sum_y * inv_n;
    let scale = (max_x - min_x).max(max_y - min_y).max(0.75);
    let inv_scale = 1.0 / scale;
    let mut norm = [(0.0f32, 0.0f32); SHAPE_POINTS];
    for k in 0..SHAPE_POINTS {
        norm[k] = ((raw[k].0 - cx) * inv_scale, (raw[k].1 - cy) * inv_scale);
    }
    norm
}

/// 预计算带状 DTW 窗口 `±DTW_BAND` 内的轴对齐包络，供 `LB_Keogh` 零分配下界早退。
fn compute_dtw_envelope(
    seq: &[(f32, f32); SHAPE_POINTS],
) -> ([(f32, f32); SHAPE_POINTS], [(f32, f32); SHAPE_POINTS]) {
    let mut env_min = [(0.0f32, 0.0f32); SHAPE_POINTS];
    let mut env_max = [(0.0f32, 0.0f32); SHAPE_POINTS];
    for j in 0..SHAPE_POINTS {
        let lo = j.saturating_sub(DTW_BAND);
        let hi = (j + DTW_BAND).min(SHAPE_POINTS - 1);
        let mut min_x = f32::INFINITY;
        let mut min_y = f32::INFINITY;
        let mut max_x = f32::NEG_INFINITY;
        let mut max_y = f32::NEG_INFINITY;
        for &(x, y) in &seq[lo..=hi] {
            min_x = min_x.min(x);
            min_y = min_y.min(y);
            max_x = max_x.max(x);
            max_y = max_y.max(y);
        }
        env_min[j] = (min_x, min_y);
        env_max[j] = (max_x, max_y);
    }
    (env_min, env_max)
}

/// 可证明无损的二维 `LB_Keogh` 下界检查：当包络最小累计平方误差已超过 `max_total` 时立即返回 `true`。
#[inline]
fn banded_dtw_lb_keogh_exceeds(
    seq: &[(f32, f32); SHAPE_POINTS],
    env_min: &[(f32, f32); SHAPE_POINTS],
    env_max: &[(f32, f32); SHAPE_POINTS],
    max_total: f32,
) -> bool {
    let limit = max_total * (1.0 + 1e-5) + 1e-6;
    let mut sum = 0.0f32;
    for j in 0..SHAPE_POINTS {
        let (x, y) = seq[j];
        let (min_x, min_y) = env_min[j];
        let (max_x, max_y) = env_max[j];
        let dx = if x < min_x {
            min_x - x
        } else if x > max_x {
            x - max_x
        } else {
            0.0
        };
        let dy = if y < min_y {
            min_y - y
        } else if y > max_y {
            y - max_y
        } else {
            0.0
        };
        sum += dx * dx + dy * dy;
        if sum > limit {
            return true;
        }
    }
    false
}

/// 把归一化坐标折线按等弧长重采样成 `SHAPE_POINTS` 个点，返回 `(原始采样, 零均值归一化形状, 单位切向, 总弧长)`。
pub(super) fn resample_polyline(
    points: &[(f32, f32)],
) -> (
    [(f32, f32); SHAPE_POINTS],
    [(f32, f32); SHAPE_POINTS],
    [(f32, f32); SHAPE_POINTS - 1],
    f32,
) {
    let mut raw = [(0.0f32, 0.0f32); SHAPE_POINTS];
    let mut total_len = 0.0f32;
    if points.is_empty() {
        return (raw, raw, [(0.0, 0.0); SHAPE_POINTS - 1], 0.0);
    }
    if points.len() == 1 {
        raw.fill(points[0]);
    } else {
        for pair in points.windows(2) {
            total_len += ((pair[1].0 - pair[0].0).powi(2) + (pair[1].1 - pair[0].1).powi(2)).sqrt();
        }
        if total_len <= 1e-5 {
            raw.fill(points[0]);
        } else {
            raw[0] = points[0];
            raw[SHAPE_POINTS - 1] = points[points.len() - 1];
            let step = total_len / (SHAPE_POINTS - 1) as f32;
            let mut seg_idx = 0usize;
            let mut seg_start_arc = 0.0f32;
            let mut seg_len = ((points[1].0 - points[0].0).powi(2) + (points[1].1 - points[0].1).powi(2)).sqrt();
            for k in 1..(SHAPE_POINTS - 1) {
                let target = step * k as f32;
                while seg_idx + 2 < points.len() && seg_start_arc + seg_len < target {
                    seg_start_arc += seg_len;
                    seg_idx += 1;
                    let a = points[seg_idx];
                    let b = points[seg_idx + 1];
                    seg_len = ((b.0 - a.0).powi(2) + (b.1 - a.1).powi(2)).sqrt();
                }
                let a = points[seg_idx];
                let b = points[seg_idx + 1];
                let t = if seg_len > 1e-5 {
                    ((target - seg_start_arc) / seg_len).clamp(0.0, 1.0)
                } else {
                    0.0
                };
                raw[k] = (a.0 + (b.0 - a.0) * t, a.1 + (b.1 - a.1) * t);
            }
        }
    }

    // 零均值 + 最大包络跨度归一化（SHARK2 尺度无关形状通道）。
    let mut sum_x = 0.0f32;
    let mut sum_y = 0.0f32;
    let mut min_x = f32::INFINITY;
    let mut max_x = f32::NEG_INFINITY;
    let mut min_y = f32::INFINITY;
    let mut max_y = f32::NEG_INFINITY;
    for &(x, y) in &raw {
        sum_x += x;
        sum_y += y;
        min_x = min_x.min(x);
        max_x = max_x.max(x);
        min_y = min_y.min(y);
        max_y = max_y.max(y);
    }
    let inv_n = 1.0 / SHAPE_POINTS as f32;
    let cx = sum_x * inv_n;
    let cy = sum_y * inv_n;
    let scale = (max_x - min_x).max(max_y - min_y).max(0.75);
    let inv_scale = 1.0 / scale;
    let mut norm = [(0.0f32, 0.0f32); SHAPE_POINTS];
    for k in 0..SHAPE_POINTS {
        norm[k] = ((raw[k].0 - cx) * inv_scale, (raw[k].1 - cy) * inv_scale);
    }
    let mut dirs = [(0.0f32, 0.0f32); SHAPE_POINTS - 1];
    for k in 0..(SHAPE_POINTS - 1) {
        let dx = raw[k + 1].0 - raw[k].0;
        let dy = raw[k + 1].1 - raw[k].1;
        let len = (dx * dx + dy * dy).sqrt();
        if len > 1e-4 {
            dirs[k] = (dx / len, dy / len);
        }
    }
    (raw, norm, dirs, total_len)
}

/// 判断 ASCII 字节是否为全拼元音字母（不含 `v`）。
#[inline]
fn is_ascii_vowel(b: u8) -> bool {
    matches!(b, b'a' | b'e' | b'i' | b'o' | b'u')
}

/// 英文词表与拼音共用同一套轨迹几何；英文的连续重复字母不要求手指重复画一遍。
/// 预计算起点/终点/可达字母位掩码以及 SHARK2 24 点归一化形状模板，让双语滑行与中文整词直评都能零堆分配完成 O(1) 剪枝与形状+位置双通道计分。
/// 形状模板离线诊断分量（含转折附近误差子集）。
#[derive(Debug, Clone, Copy)]
struct TemplateDiag {
    cost: f32,
    base_lb: f32,
    arc_ratio: f32,
    arc_penalty: f32,
    shape_mse: f32,
    loc_mse: f32,
    peak_excess: f32,
    dir_mean: f32,
    dir_turn_mismatch: f32,
    dir_turn_count: usize,
    dir_straight_mismatch: f32,
    dir_straight_count: usize,
    loc_turn_mse: f32,
    loc_turn_count: usize,
    peak_turn_excess: f32,
    shape_turn_mse: f32,
    turn_dir_cost: f32,
}

pub struct GlideMatcher {
    pub(super) decoder: Decoder,
    pub(super) centers: [(f32, f32); 26],
    start_mask: u32,
    end_mask: u32,
    near_mask: u32,
    pub(super) lex_start_mask: u32,
    pub(super) lex_end_mask: u32,
    lex_near_mask: u32,
    stroke_raw: [(f32, f32); SHAPE_POINTS],
    stroke_norm: [(f32, f32); SHAPE_POINTS],
    stroke_dirs: [(f32, f32); SHAPE_POINTS - 1],
    /// 轨迹重采样 24 点各自就近采样的局部转角强度（`0..=1`），供局部急转弧长修正与离线切角几何诊断使用。
    pub(super) stroke_turns: [f32; SHAPE_POINTS],
    /// 重采样点中局部急转（`turn >= TURN_ARC_TURN_THRESHOLD`）点数，预计算避免每次模板评分重扫 24 点。
    turn_arc_count: f32,
    raw_env_min: [(f32, f32); SHAPE_POINTS],
    raw_env_max: [(f32, f32); SHAPE_POINTS],
    norm_env_min: [(f32, f32); SHAPE_POINTS],
    norm_env_max: [(f32, f32); SHAPE_POINTS],
    shift: (f32, f32),
    pub(crate) stroke_arc_len: f32,
    pub(super) start_point: (f32, f32),
    pub(super) end_point: (f32, f32),
    /// 26×26 键心欧氏距离查找表，供形状通道与双段组合弧长门控零 `sqrt` 查表。
    pub(super) key_dist: [f32; 26 * 26],
    pause_anchors: Vec<geometry::PauseAnchor>,
    /// 原始主动停留坐标（不受急转拐角抑制，专供 `da'an` 等折返元音重复判定放宽罚分）。
    raw_dwell_points: Vec<(f32, f32)>,
    /// 每个字母在整笔中段被直线高速掠过的最小罚分（无速度特征或存在减速/转弯经过点时为 `0.0`）。
    key_min_fast_pass: [f32; 26],
    /// 每个字母在 `decoder.reach[k]` 内的最小 `align` 代价（无可达点为 `f32::INFINITY`），供 `score_strict_bounded` 做 100% 无损 O(L) 下界预检。
    key_min_align: [f32; 26],
    /// 每个字母在 `decoder.reach[k]` 中的首个/末个可达采样索引（空则为 `u16::MAX` / `0`），供单调可达 O(1) 快速淘汰。
    key_last_reach: [u16; 26],
}

impl GlideMatcher {
    pub fn new(keyboard: &GlideKeyboard, points: &[GlidePoint]) -> Option<Self> {
        Self::new_with_incremental(keyboard, points, 0, None).map(|(m, _)| m)
    }

    pub(crate) fn new_with_incremental(
        keyboard: &GlideKeyboard,
        points: &[GlidePoint],
        keyboard_fp: u64,
        prev: Option<&stream_cache::IncrementalDecoderState>,
    ) -> Option<(Self, bool)> {
        if !keyboard.is_valid()
            || points.len() < 2
            || points
                .iter()
                .any(|point| !point.x.is_finite() || !point.y.is_finite())
        {
            return None;
        }
        let points: Vec<_> = points
            .iter()
            .map(|point| GlidePoint {
                x: point.x / keyboard.key_width,
                y: point.y / keyboard.key_height,
                time_ms: point.time_ms,
            })
            .collect();
        let mut samples = resample(&points);
        if samples.len() < 2 {
            return None;
        }
        let centers = keyboard.normalized_centers();
        // 保留未平移的原始采样点供 `align_letters` 喂给拇指偏移校准器，解码几何则扣除冷启动保守共模平移。
        let raw_samples_xy: Vec<(f32, f32)> = samples.iter().map(|s| (s.x, s.y)).collect();
        let (shift_x, shift_y) = geometry::compute_common_mode_shift(&centers, &samples);
        if shift_x != 0.0 || shift_y != 0.0 {
            for s in &mut samples {
                s.x -= shift_x;
                s.y -= shift_y;
            }
        }
        let aspect = (keyboard.key_width / keyboard.key_height).clamp(0.5, 2.5);
        let iso_x = aspect.sqrt();
        let iso_y = 1.0 / iso_x;
        let (decoder, reused) = Decoder::new_with_incremental_prefix(
            centers,
            &samples,
            raw_samples_xy,
            iso_x,
            iso_y,
            keyboard_fp,
            (shift_x, shift_y),
            prev,
        );
        let last = decoder.count - 1;
        let mut start_mask = 0u32;
        let mut end_mask = 0u32;
        let mut near_mask = 0u32;
        for letter in 0..26 {
            let reach = &decoder.reach[letter];
            if !reach.is_empty() {
                near_mask |= 1u32 << letter;
                if reach.first() == Some(&0) {
                    start_mask |= 1u32 << letter;
                }
                if reach.last() == Some(&last) {
                    end_mask |= 1u32 << letter;
                }
            }
        }
        // 为整词词典直评预计算更宽容的缩手可达掩码，避免单手滑长词时边缘键（a/q/i/o）被硬截断。
        let lex_near_sq = LEXICON_NEAR_DISTANCE * LEXICON_NEAR_DISTANCE;
        let lex_end_sq = LEXICON_ENDPOINT_NEAR * LEXICON_ENDPOINT_NEAR;
        let start_point = (samples[0].x, samples[0].y);
        let end_point = (samples[last].x, samples[last].y);
        let mut lex_start_mask = start_mask;
        let mut lex_end_mask = end_mask;
        let mut lex_near_mask = near_mask;
        for letter in 0..26 {
            let (cx, cy) = centers[letter];
            let d0 = (start_point.0 - cx).powi(2) + (start_point.1 - cy).powi(2);
            if d0 <= lex_end_sq {
                lex_start_mask |= 1u32 << letter;
            }
            let d1 = (end_point.0 - cx).powi(2) + (end_point.1 - cy).powi(2);
            if d1 <= lex_end_sq {
                lex_end_mask |= 1u32 << letter;
            }
            if (lex_near_mask & (1u32 << letter)) == 0
                && samples
                    .iter()
                    .any(|s| (s.x - cx).powi(2) + (s.y - cy).powi(2) <= lex_near_sq)
            {
                lex_near_mask |= 1u32 << letter;
            }
        }
        // 急转拐点外法向窄锥扩域：仅在 `turn >= 0.50` 的弯道顶点沿外角平分线 ±49° 扇区适度外扩，
        // 救回强切角被内缩切掉的外侧边缘键，直线笔画与弯道内侧零扩域。
        for i in 2..samples.len().saturating_sub(2) {
            let turn = samples[i].turn;
            if turn < LEXICON_CORNER_OUTWARD_TURN {
                continue;
            }
            let span = if i >= 3 && i + 3 < samples.len() { 3 } else { 2 };
            let ax = samples[i].x - samples[i - span].x;
            let ay = samples[i].y - samples[i - span].y;
            let bx = samples[i + span].x - samples[i].x;
            let by = samples[i + span].y - samples[i].y;
            let al = ax.hypot(ay);
            let bl = bx.hypot(by);
            if al < 0.25 || bl < 0.25 {
                continue;
            }
            let ox = ax / al - bx / bl;
            let oy = ay / al - by / bl;
            let olen = ox.hypot(oy);
            if olen < 0.25 {
                continue;
            }
            let ux = ox / olen;
            let uy = oy / olen;
            let r_out = LEXICON_NEAR_DISTANCE + LEXICON_CORNER_OUTWARD_EXTRA * turn;
            let r_out_sq = r_out * r_out;
            for letter in 0..26 {
                let bit = 1u32 << letter;
                if (lex_near_mask & bit) != 0 {
                    continue;
                }
                let vx = centers[letter].0 - samples[i].x;
                let vy = centers[letter].1 - samples[i].y;
                let d2 = vx * vx + vy * vy;
                if d2 <= r_out_sq && d2 > 1e-6 {
                    let dot = vx * ux + vy * uy;
                    if dot > 0.0 && dot * dot >= LEXICON_CORNER_OUTWARD_COS_SQ * d2 {
                        lex_near_mask |= bit;
                    }
                }
            }
        }
        let sample_coords: Vec<(f32, f32)> = samples.iter().map(|s| (s.x, s.y)).collect();
        let (stroke_raw, stroke_norm, stroke_dirs, stroke_arc_len) =
            resample_polyline(&sample_coords);
        // 每个重采样点取最近原始采样点的局部转角，同时累计其中急转点数，供弧长罚分修正与诊断复用。
        let mut stroke_turns = [0.0f32; SHAPE_POINTS];
        let mut turn_arc_count = 0.0f32;
        for (k, slot) in stroke_turns.iter_mut().enumerate() {
            let point = stroke_raw[k];
            let mut best_d2 = f32::INFINITY;
            let mut best_turn = 0.0f32;
            for sample in &samples {
                let d2 = (sample.x - point.0).powi(2) + (sample.y - point.1).powi(2);
                if d2 < best_d2 {
                    best_d2 = d2;
                    best_turn = sample.turn;
                }
            }
            *slot = best_turn;
            if best_turn >= TURN_ARC_TURN_THRESHOLD {
                turn_arc_count += 1.0;
            }
        }
        let (raw_env_min, raw_env_max) = compute_dtw_envelope(&stroke_raw);
        let (norm_env_min, norm_env_max) = compute_dtw_envelope(&stroke_norm);
        let pause_anchors = geometry::collect_pause_anchors(&samples);
        let exempt_sq = ENDPOINT_EXEMPT_RADIUS * ENDPOINT_EXEMPT_RADIUS;
        let raw_dwell_points: Vec<(f32, f32)> = dwell_locations(&points)
            .into_iter()
            .filter_map(|(dx, dy)| {
                let x = dx - shift_x;
                let y = dy - shift_y;
                let d_head = (x - start_point.0).powi(2) + (y - start_point.1).powi(2);
                let d_tail = (x - end_point.0).powi(2) + (y - end_point.1).powi(2);
                (d_head > exempt_sq && d_tail > exempt_sq).then_some((x, y))
            })
            .collect();
        let mut key_min_fast_pass = [0.0f32; 26];
        let mut time_rel_speeds = vec![1.0f32; samples.len()];
        let has_speed_profile = samples.iter().any(|s| (s.rel_speed - 1.0).abs() > 1e-4);
        if has_speed_profile && samples.len() >= 7 {
            // 基于原始时间序列做最近弧长投影估算时间加权相对速度，专供共线伪拆音节去加成，不干扰 `slow_valley` 与拐角对齐。
            let mut raw_v_dt: Vec<(f32, f32)> = Vec::new();
            for i in 2..points.len().saturating_sub(2) {
                if let (Some(t0), Some(t1)) = (points[i - 2].time_ms, points[i + 2].time_ms) {
                    let dt = t1.saturating_sub(t0) as f32;
                    if dt > 1.0 {
                        let ds = ((points[i + 2].x - points[i - 2].x).powi(2)
                            + (points[i + 2].y - points[i - 2].y).powi(2))
                        .sqrt();
                        if ds > 1e-4 {
                            raw_v_dt.push((ds / dt, dt));
                        }
                    }
                }
            }
            if raw_v_dt.len() >= 4 {
                raw_v_dt.sort_by(|a, b| a.0.total_cmp(&b.0));
                let half_dt = raw_v_dt.iter().map(|&(_, dt)| dt).sum::<f32>() * 0.5;
                let mut acc_dt = 0.0f32;
                let mut med_t = raw_v_dt[raw_v_dt.len() - 1].0;
                for &(v, dt) in &raw_v_dt {
                    acc_dt += dt;
                    if acc_dt >= half_dt {
                        med_t = v;
                        break;
                    }
                }
                if med_t > 1e-6 {
                    for (si, s) in samples.iter().enumerate() {
                        let sx = s.x + shift_x;
                        let sy = s.y + shift_y;
                        let mut best_j = 0usize;
                        let mut best_d2 = f32::INFINITY;
                        for (j, p) in points.iter().enumerate() {
                            let d2 = (p.x - sx).powi(2) + (p.y - sy).powi(2);
                            if d2 < best_d2 {
                                best_d2 = d2;
                                best_j = j;
                            }
                        }
                        if best_j >= 2 && best_j + 2 < points.len() {
                            if let (Some(t0), Some(t1)) =
                                (points[best_j - 2].time_ms, points[best_j + 2].time_ms)
                            {
                                let dt = t1.saturating_sub(t0) as f32;
                                if dt > 1.0 {
                                    let ds = ((points[best_j + 2].x - points[best_j - 2].x).powi(2)
                                        + (points[best_j + 2].y - points[best_j - 2].y).powi(2))
                                    .sqrt();
                                    time_rel_speeds[si] = ((ds / dt) / med_t).clamp(0.1, 4.0);
                                }
                            }
                        }
                    }
                }
            }
            for (letter, slot) in key_min_fast_pass.iter_mut().enumerate() {
                let (cx, cy) = centers[letter];
                let mut closest_d2 = f32::INFINITY;
                let mut closest_pen = 0.0f32;
                for (si, s) in samples.iter().enumerate() {
                    let d_head = (s.x - start_point.0).powi(2) + (s.y - start_point.1).powi(2);
                    let d_tail = (s.x - end_point.0).powi(2) + (s.y - end_point.1).powi(2);
                    if d_head <= exempt_sq || d_tail <= exempt_sq {
                        continue;
                    }
                    let d2 = (s.x - cx).powi(2) + (s.y - cy).powi(2);
                    if d2 < closest_d2 {
                        closest_d2 = d2;
                        let rv = time_rel_speeds[si];
                        closest_pen = if rv > geometry::FAST_PASS_SPEED_RATIO {
                            let excess = (rv - geometry::FAST_PASS_SPEED_RATIO).min(2.2);
                            let straightness = (1.0 - s.turn * 2.5).clamp(0.35, 1.0);
                            excess * 0.85 * straightness
                        } else {
                            0.0
                        };
                    }
                }
                *slot = if closest_d2.is_finite() {
                    closest_pen
                } else {
                    0.0
                };
            }
        }
        let mut key_dist = [0.0f32; 26 * 26];
        for a in 0..26 {
            for b in 0..26 {
                if a != b {
                    let dx = centers[b].0 - centers[a].0;
                    let dy = centers[b].1 - centers[a].1;
                    key_dist[a * 26 + b] = (dx * dx + dy * dy).sqrt();
                }
            }
        }
        let mut key_min_align = [f32::INFINITY; 26];
        let mut key_last_reach = [0u16; 26];
        for letter in 0..26 {
            let reach = &decoder.reach[letter];
            if !reach.is_empty() {
                key_last_reach[letter] = *reach.last().unwrap() as u16;
                if let Some(align) = decoder.align[letter].as_deref() {
                    let mut min_a = f32::INFINITY;
                    for &at in reach {
                        if align[at] < min_a {
                            min_a = align[at];
                        }
                    }
                    key_min_align[letter] = min_a;
                }
            }
        }
        let matcher = Self {
            decoder,
            centers,
            start_mask,
            end_mask,
            near_mask,
            lex_start_mask,
            lex_end_mask,
            lex_near_mask,
            stroke_raw,
            stroke_norm,
            stroke_dirs,
            stroke_turns,
            turn_arc_count,
            raw_env_min,
            raw_env_max,
            norm_env_min,
            norm_env_max,
            shift: (shift_x, shift_y),
            stroke_arc_len,
            start_point,
            end_point,
            key_dist,
            pause_anchors,
            raw_dwell_points,
            key_min_fast_pass,
            key_min_align,
            key_last_reach,
        };
        Some((matcher, reused))
    }

    pub(crate) fn export_incremental_state(
        &self,
        keyboard_fp: u64,
    ) -> stream_cache::IncrementalDecoderState {
        self.decoder.export_incremental_state(keyboard_fp, self.shift)
    }

    /// 直接复用已构建的 `Decoder` 解码全拼假设，避免双语滑行时对同一笔轨迹重复重采样与重建 26×26 连线前缀表。
    #[allow(dead_code)]
    pub fn decode_quanpin(&self, limit: usize) -> Vec<GlideHypothesis> {
        self.decode_quanpin_with_mode(limit, GlideDecodeMode::Final)
    }

    /// 按算力档位（`Final` / `Preview`）解码全拼假设。
    #[allow(dead_code)]
    pub fn decode_quanpin_with_mode(
        &self,
        limit: usize,
        mode: GlideDecodeMode,
    ) -> Vec<GlideHypothesis> {
        self.decode_quanpin_with_mode_and_bigram(limit, mode, None)
    }

    /// 按算力档位（`Final` / `Preview`）及可选的离线 `421×421` 音节 Bigram 表解码全拼假设。
    pub fn decode_quanpin_with_mode_and_bigram(
        &self,
        limit: usize,
        mode: GlideDecodeMode,
        bigram: Option<&GlideLexiconBin>,
    ) -> Vec<GlideHypothesis> {
        if limit == 0 {
            return Vec::new();
        }
        self.decoder.run_with_mode(limit, mode, bigram)
    }

    /// 只查询起点附近的首字母，每个首字母的词数另有上限。
    #[allow(dead_code)]
    pub fn starting_letters(&self) -> Vec<u8> {
        (0..26u8)
            .filter(|&letter| (self.start_mask & (1u32 << letter)) != 0)
            .map(|letter| b'a' + letter)
            .collect()
    }

    /// 放宽邻域的尾字母位掩码（供 26×26 双端分桶 O(1) 选桶）。
    #[inline]
    pub fn lexicon_end_mask(&self) -> u32 {
        self.lex_end_mask
    }

    /// 扫描同一首字母桶内的词典词条，用宽松缩手位掩码 O(1) 剪枝，对多音节词结合 SHARK2 形状+方向双通道与位置 DP 计分，返回代价最低的至多 `limit` 条假设。
    #[allow(dead_code)]
    pub fn score_lexicon(
        &self,
        entries: &[GlideLexiconEntry],
        limit: usize,
    ) -> Vec<GlideHypothesis> {
        self.score_lexicon_with_mode(entries, limit, GlideDecodeMode::Final)
    }

    /// 按算力档位扫描中文词典直评桶（`Preview` 跳过第二套 Chaikin 圆角模板以减半拖动中 CPU 开销）。
    pub fn score_lexicon_with_mode(
        &self,
        entries: &[GlideLexiconEntry],
        limit: usize,
        mode: GlideDecodeMode,
    ) -> Vec<GlideHypothesis> {
        if limit == 0 || entries.is_empty() {
            return Vec::new();
        }
        // 只保留当前最好的若干项，最后再复制读音。满窗后用末项给形状匹配设上界。
        let mut best: Vec<(&str, f32)> = Vec::with_capacity(limit.min(entries.len()).min(48));
        // 预览在锐角足够好时跳过圆角。即使扣掉位置失配罚分，也要保留这条判断。
        let min_cutoff = if mode == GlideDecodeMode::Preview {
            PREVIEW_SHARP_THRESHOLD + SHAPE_OUT_OF_REACH_PENALTY
        } else {
            0.0
        };
        let mut cutoff = f32::INFINITY;
        for entry in entries {
            if !self.matches_lexicon_masks(entry.letter_mask, entry.last) {
                continue;
            }
            let letters = entry.letters.as_ref();
            let Some(cost) = self.score_pinyin_dual_bounded(letters, mode, cutoff) else {
                continue;
            };
            let pos = best.partition_point(|&(word, score)| {
                score.total_cmp(&cost).then_with(|| word.cmp(letters)).is_le()
            });
            if pos == limit {
                continue;
            }
            if best.len() == limit {
                best.pop();
            }
            best.insert(pos, (letters, cost));
            if best.len() == limit {
                // 为形状计分的浮点舍入留余量，确保同分读音仍可按字典序竞争。
                let worst = best[limit - 1].1;
                cutoff = worst.max(min_cutoff) + 1e-4;
            }
        }
        best.into_iter()
            .map(|(letters, cost)| GlideHypothesis {
                letters: letters.to_owned(),
                cost,
            })
            .collect()
    }

    /// 零拷贝扫描 `msime-glide.bin` 的 676 (`26×26`) 双端全拼滑行桶：
    /// 仅访问匹配 `lex_start_mask × lex_end_mask` 的少量连续子桶；
    /// 结合桶内词频降序高优截断（`Final` 650 / `Preview` 180）、时间预算保护（`Final` 16ms / `Preview` 8ms）
    /// 与可容许长度下界（`len × 0.45 > cutoff`）分支定界剪枝，覆盖高密大桶同时杜绝抬手卡顿。
    pub fn score_binary_lexicon(
        &self,
        bin: &GlideLexiconBin,
        limit: usize,
        mode: GlideDecodeMode,
    ) -> Vec<GlideHypothesis> {
        if limit == 0 || bin.quanpin_entry_count() == 0 {
            return Vec::new();
        }
        let debug_scale: u64 = if cfg!(debug_assertions) { 8 } else { 1 };
        let (per_bucket_cap, budget) = match mode {
            GlideDecodeMode::Final => (650usize, std::time::Duration::from_millis(16 * debug_scale)),
            GlideDecodeMode::Preview => (180usize, std::time::Duration::from_millis(8 * debug_scale)),
        };
        let started = std::time::Instant::now();
        let mut evaluated = 0usize;
        let mut timed_out = false;
        let mut results: Vec<(&str, f32)> = Vec::with_capacity(limit + 1);
        let mut cutoff = f32::INFINITY;
        // 仅在超长弧长时才施加极其保守的长度下界（2 字母可跨全盘 ~9 键），避免短词在掩码过滤前占满大桶预算又绝不误杀合法短词。
        let min_len = if self.stroke_arc_len > 14.0 {
            4usize
        } else if self.stroke_arc_len > 10.5 {
            3usize
        } else {
            2usize
        };
        let mut max_len = MAX_GLIDE_LETTERS;
        // 将全部合法 `(first, last)` 桶按首尾采样点距键心平方和升序排列，确保最贴近起止落点的主桶最先收紧分支定界 `cutoff`。
        let mut bucket_pairs: Vec<(usize, usize, f32)> = Vec::with_capacity(32);
        for first in 0..26usize {
            if (self.lex_start_mask & (1u32 << first)) == 0 {
                continue;
            }
            let d_start = (self.start_point.0 - self.centers[first].0).powi(2)
                + (self.start_point.1 - self.centers[first].1).powi(2);
            for last in 0..26usize {
                if (self.lex_end_mask & (1u32 << last)) == 0 {
                    continue;
                }
                let d_end = (self.end_point.0 - self.centers[last].0).powi(2)
                    + (self.end_point.1 - self.centers[last].1).powi(2);
                bucket_pairs.push((first, last, d_start + d_end));
            }
        }
        bucket_pairs.sort_by(|a, b| a.2.total_cmp(&b.2));
        let profile_on = super::glide_profile_enabled();
        let will_run_long = mode == GlideDecodeMode::Final && self.stroke_arc_len >= 27.5;
        // 仅在长笔画启用长词补扫时缓存前 4 个主桶的精确分（仅记录未被紧上界截断的真实精确分），消除 `lex_reg` 与 `lex_long` 重复打分且零字符串分配。
        let mut reusable_scores: HashMap<&str, f32> = if will_run_long {
            HashMap::with_capacity(256)
        } else {
            HashMap::new()
        };
        let mut dp_rows = [[f32::INFINITY; MAX_SAMPLES]; 2];
        let mut buckets_visited = 0usize;
        for (pair_idx, &(first, last, d_pair_sq)) in bucket_pairs.iter().enumerate() {
            if timed_out {
                break;
            }
            // 整桶无损剪枝：当该 `(first, last)` 对既不满足严格起止掩码、且端点代价 + 形状基础下界已不低于当前 `cutoff` 时直接跳过整桶。
            let in_strict_ends = (self.start_mask & (1u32 << first)) != 0
                && (self.end_mask & (1u32 << last)) != 0;
            let endpoint_lb = (d_pair_sq / ALIGN_SCALE) * ENDPOINT_ALIGN_WEIGHT;
            if !in_strict_ends
                && cutoff.is_finite()
                && SHAPE_BASE_BIAS + SHAPE_OUT_OF_REACH_PENALTY + endpoint_lb + 2.0 * SHAPE_LETTER_SCALE >= cutoff
            {
                continue;
            }
            buckets_visited += 1;
            let cache_bucket_for_long = will_run_long && pair_idx < 4;
            let keep_going = bin.for_each_quanpin_bucket_len_filtered_budgeted(
                first,
                last,
                self.lex_near_mask,
                min_len,
                &mut max_len,
                per_bucket_cap,
                |letters, live_max_len| {
                    evaluated += 1;
                    if evaluated & 31 == 0 && !results.is_empty() && started.elapsed() >= budget {
                        timed_out = true;
                        return false;
                    }
                    let score_opt =
                        self.score_pinyin_dual_bounded_with_buf(letters, mode, cutoff, &mut dp_rows);
                    if cache_bucket_for_long && letters.len() >= 9 {
                        match score_opt {
                            Some(cost) if cost < cutoff => {
                                reusable_scores.insert(letters, cost);
                            }
                            None if !cutoff.is_finite() => {
                                reusable_scores.insert(letters, f32::INFINITY);
                            }
                            _ => {}
                        }
                    }
                    let Some(cost) = score_opt else {
                        return true;
                    };
                    if cost >= cutoff {
                        return true;
                    }
                    results.push((letters, cost));
                    if results.len() > limit {
                        // 维护容量为 `limit` 的有序小窗，动态收紧分支定界阈值 `cutoff` 与 `max_len`。
                        let mut worst_idx = 0usize;
                        let mut worst_cost = results[0].1;
                        for (i, item) in results.iter().enumerate().skip(1) {
                            if item.1 > worst_cost {
                                worst_cost = item.1;
                                worst_idx = i;
                            }
                        }
                        results.swap_remove(worst_idx);
                        cutoff = results
                            .iter()
                            .map(|h| h.1)
                            .fold(f32::NEG_INFINITY, f32::max);
                        // 拼音字母串的严格可容许下界为 `letters_len * 0.45`（非重复字母 0.55、边界连辅音 0.30），超过此长度的词绝无可能击败 `cutoff`。
                        *live_max_len = ((cutoff / 0.45).floor() as usize).clamp(min_len, MAX_GLIDE_LETTERS);
                    }
                    true
                },
            );
            if !keep_going {
                break;
            }
        }
        let regular_ms = if profile_on {
            started.elapsed().as_secs_f64() * 1000.0
        } else {
            0.0
        };
        let mut long_ms = 0.0;
        let mut long_eval_total = 0usize;
        let mut long_overlap = 0usize;
        let mut long_timed_out_flag = false;
        // 长笔画（弧长 >= 27.5 键，用于补召回 3–4 字长词，部分两字词也会触发）在最近 4 个 `(first, last)` 主桶上追加独立的长词直扫（`syms >= 3 && len >= 9`），
        // 避免桶前段 2 字词占满 `per_bucket_cap` 或低代价短词收紧 `cutoff`/`max_len` 剪死 `谷歌邮箱`/`快递单号`/`早上好` 等长词。
        if will_run_long {
            let long_budget = std::time::Duration::from_millis(12 * debug_scale);
            let long_started = std::time::Instant::now();
            let long_limit = limit.min(12);
            let mut long_results: Vec<(&str, f32)> = Vec::with_capacity(long_limit + 1);
            let best_reg_cost = results
                .iter()
                .map(|h| h.1)
                .fold(f32::INFINITY, f32::min);
            // 词典重排中 3–5 字词相对 1–2 字词的音节与词频增益上限不超过 ~10 几何单位；
            // Tier 1 桶内已按有效权重降序排列，仅扫描最近 2 个主桶、每桶前 600 条长词即可兼顾召回与真机长尾延迟。
            let mut long_cutoff = if best_reg_cost.is_finite() {
                best_reg_cost + 10.0
            } else {
                f32::INFINITY
            };
            let mut long_max_len = if long_cutoff.is_finite() {
                ((long_cutoff / 0.45).floor() as usize).clamp(9, MAX_GLIDE_LETTERS)
            } else {
                MAX_GLIDE_LETTERS
            };
            let mut long_eval = 0usize;
            let mut long_timed_out = false;
            for &(first, last, d_pair_sq) in bucket_pairs.iter().take(2) {
                if long_timed_out {
                    break;
                }
                let in_strict_ends = (self.start_mask & (1u32 << first)) != 0
                    && (self.end_mask & (1u32 << last)) != 0;
                let endpoint_lb = (d_pair_sq / ALIGN_SCALE) * ENDPOINT_ALIGN_WEIGHT;
                if !in_strict_ends
                    && long_cutoff.is_finite()
                    && SHAPE_BASE_BIAS
                        + SHAPE_OUT_OF_REACH_PENALTY
                        + endpoint_lb
                        + 9.0 * SHAPE_LETTER_SCALE
                        >= long_cutoff
                {
                    continue;
                }
                let keep = bin.for_each_quanpin_bucket_long_words(
                    first,
                    last,
                    self.lex_near_mask,
                    3,
                    9,
                    &mut long_max_len,
                    600,
                    |letters, live_max_len| {
                        long_eval += 1;
                        if long_eval & 31 == 0
                            && !long_results.is_empty()
                            && long_started.elapsed() >= long_budget
                        {
                            long_timed_out = true;
                            return false;
                        }
                        let cost_opt = if let Some(&cached) = reusable_scores.get(letters) {
                            if profile_on {
                                long_overlap += 1;
                            }
                            cached.is_finite().then_some(cached)
                        } else {
                            self.score_pinyin_dual_bounded_with_buf(
                                letters,
                                mode,
                                long_cutoff,
                                &mut dp_rows,
                            )
                        };
                        let Some(cost) = cost_opt else {
                            return true;
                        };
                        if cost >= long_cutoff {
                            return true;
                        }
                        long_results.push((letters, cost));
                        if long_results.len() > long_limit {
                            let mut worst_idx = 0usize;
                            let mut worst_cost = long_results[0].1;
                            for (i, item) in long_results.iter().enumerate().skip(1) {
                                if item.1 > worst_cost {
                                    worst_cost = item.1;
                                    worst_idx = i;
                                }
                            }
                            long_results.swap_remove(worst_idx);
                            long_cutoff = long_results
                                .iter()
                                .map(|h| h.1)
                                .fold(f32::NEG_INFINITY, f32::max);
                            *live_max_len = ((long_cutoff / 0.45).floor() as usize)
                                .clamp(9, MAX_GLIDE_LETTERS);
                        }
                        true
                    },
                );
                if !keep {
                    break;
                }
            }
            for (letters, cost) in long_results {
                if let Some(existing) = results.iter_mut().find(|(w, _)| *w == letters) {
                    existing.1 = existing.1.min(cost);
                } else {
                    results.push((letters, cost));
                }
            }
            if profile_on {
                long_ms = long_started.elapsed().as_secs_f64() * 1000.0;
                long_eval_total = long_eval;
                long_timed_out_flag = long_timed_out;
            }
        }
        if profile_on {
            super::with_glide_profile_mut(|p| {
                p.lex_regular_ms += regular_ms;
                p.lex_buckets += buckets_visited;
                p.lex_regular_evals += evaluated;
                p.lex_regular_timed_out |= timed_out;
                p.lex_long_ms += long_ms;
                p.lex_long_evals += long_eval_total;
                p.lex_long_overlap_evals += long_overlap;
                p.lex_long_timed_out |= long_timed_out_flag;
            });
        }
        results.sort_by(|a, b| a.1.total_cmp(&b.1).then_with(|| a.0.cmp(b.0)));
        results
            .into_iter()
            .map(|(letters, cost)| GlideHypothesis {
                letters: letters.to_owned(),
                cost,
            })
            .collect()
    }

    /// 统计一组已切分音节中，有多少个非首音节的起始字母处于「高共线且仅高速直线掠过」状态，
    /// 供词典重排撤销这类伪拆音节的 `WORD_SYLLABLE_BONUS`（不影响单音节自身声母及真减速/拐弯双字词）。
    pub(crate) fn collinear_fast_pass_onset_count(&self, syllables: &[&str]) -> usize {
        if syllables.len() < 2 {
            return 0;
        }
        let mut letters = [0usize; MAX_GLIDE_LETTERS];
        let mut onsets = [false; MAX_GLIDE_LETTERS];
        let mut len = 0usize;
        for (syl_idx, &syl) in syllables.iter().enumerate() {
            for (byte_idx, &b) in syl.as_bytes().iter().enumerate() {
                if !b.is_ascii_lowercase() || len >= MAX_GLIDE_LETTERS {
                    continue;
                }
                letters[len] = usize::from(b - b'a');
                if syl_idx > 0 && byte_idx == 0 {
                    onsets[len] = true;
                }
                len += 1;
            }
        }
        if len < 3 {
            return 0;
        }
        let mut count = 0usize;
        for i in 1..(len - 1) {
            if !onsets[i] {
                continue;
            }
            let cur = letters[i];
            if self.key_min_fast_pass[cur] <= 0.0 {
                continue;
            }
            let Some(&prev) = letters[..i].iter().rev().find(|&&l| l != cur) else {
                continue;
            };
            let Some(&next) = letters[(i + 1)..len].iter().find(|&&l| l != cur) else {
                continue;
            };
            let (px, py) = self.centers[prev];
            let (cx, cy) = self.centers[cur];
            let (nx, ny) = self.centers[next];
            let ax = cx - px;
            let ay = cy - py;
            let bx = nx - cx;
            let by = ny - cy;
            let al = (ax * ax + ay * ay).sqrt();
            let bl = (bx * bx + by * by).sqrt();
            if al > 1e-4 && bl > 1e-4 {
                let cos = (ax * bx + ay * by) / (al * bl);
                if cos >= 0.72 {
                    count += 1;
                }
            }
        }
        count
    }

    /// 供中文整词直评与英文 SHARK2 双通道查询的起手字母（允许首点微偏到邻键）。
    pub fn lexicon_starting_letters(&self) -> Vec<u8> {
        (0..26u8)
            .filter(|&letter| (self.lex_start_mask & (1u32 << letter)) != 0)
            .map(|letter| b'a' + letter)
            .collect()
    }

    /// 中文词典整词双通道计分（保证严格单调：未进严格邻域的词绝不会比同等形状下已进严格邻域的词更便宜）。
    pub(crate) fn score_pinyin_dual(&self, word: &str) -> Option<f32> {
        self.score_pinyin_dual_with_mode(word, GlideDecodeMode::Final)
    }

    pub(crate) fn score_pinyin_dual_with_mode(
        &self,
        word: &str,
        mode: GlideDecodeMode,
    ) -> Option<f32> {
        self.score_pinyin_dual_bounded(word, mode, f32::INFINITY)
    }

    /// 带无损分支定界上界 `max_cost` 的中文词典整词双通道计分：
    /// 若已知可容许下界（基础偏置 + 首尾端点对齐 + 弧长差 + 停顿锚点 + 字母步长）已不低于 `max_cost`，
    /// 直接跳过 SHARK2 模板重采样与带状 DTW，与无界版本数学等价。
    /// 计算中文拼音词的连续重复字母代价：
    /// - 音节边界同辅音（如 `dian'nao`、`jin'nian`）维持 `BOUNDARY_CONSONANT_REPEAT_COST`（`0.30`）；
    /// - 元音重复（如 `da'an` 的 `aa`）若有就近停顿/减速锚点收 `LETTER_COST`（`0.55`），否则与束搜索对齐收 `LETTER_COST + REPEAT_COST`（`1.40`）。
    fn chinese_repeat_cost(&self, word: &str) -> f32 {
        const VOWEL_PAUSE_RADIUS_SQ: f32 = 0.75 * 0.75;
        let bytes = word.as_bytes();
        let mut cost = 0.0f32;
        let mut prev_b = 0u8;
        for (i, &b) in bytes.iter().enumerate() {
            if i > 0 && b == prev_b {
                if !is_ascii_vowel(b) {
                    cost += BOUNDARY_CONSONANT_REPEAT_COST;
                } else if let Some(idx) = b.checked_sub(b'a').filter(|&idx| idx < 26) {
                    let (cx, cy) = self.centers[usize::from(idx)];
                    let has_pause = self.pause_anchors.iter().any(|a| {
                        (a.x - cx).powi(2) + (a.y - cy).powi(2) <= VOWEL_PAUSE_RADIUS_SQ
                    }) || self.raw_dwell_points.iter().any(|&(dx, dy)| {
                        (dx - cx).powi(2) + (dy - cy).powi(2) <= VOWEL_PAUSE_RADIUS_SQ
                    });
                    cost += if has_pause {
                        LETTER_COST
                    } else {
                        LETTER_COST + REPEAT_COST
                    };
                } else {
                    cost += LETTER_COST + REPEAT_COST;
                }
            }
            prev_b = b;
        }
        cost
    }

    pub(crate) fn score_pinyin_dual_bounded(
        &self,
        word: &str,
        mode: GlideDecodeMode,
        max_cost: f32,
    ) -> Option<f32> {
        let mut dp_rows = [[f32::INFINITY; MAX_SAMPLES]; 2];
        self.score_pinyin_dual_bounded_with_buf(word, mode, max_cost, &mut dp_rows)
    }

    pub(crate) fn score_pinyin_dual_bounded_with_buf(
        &self,
        word: &str,
        mode: GlideDecodeMode,
        max_cost: f32,
        dp_rows: &mut [[f32; MAX_SAMPLES]; 2],
    ) -> Option<f32> {
        let bytes = word.as_bytes();
        let mut unique_len = 0usize;
        let mut prev_b = 0u8;
        for (i, &b) in bytes.iter().enumerate() {
            if i == 0 || b != prev_b {
                unique_len += 1;
                prev_b = b;
            }
        }
        let repeat_cost = self.chinese_repeat_cost(word);
        let shape_floor = SHAPE_BASE_BIAS + unique_len as f32 * SHAPE_LETTER_SCALE + repeat_cost;
        // 短词（`unique_len < 5`）无界逻辑会在 `t < unique_len * 1.45` 时直接返回 `Some(t)` 不跑形状通道；
        // 仅当 `max_cost` 低于 `shape_floor`、或已达 `unique_len * 1.45`、或长词（>= 5）时才允许位置 DP 提前超界返回 `AboveBound`。
        let allow_early_prune =
            unique_len >= 5 || max_cost <= shape_floor || max_cost >= unique_len as f32 * 1.45;
        match self.score_strict_bounded(word, max_cost, repeat_cost, allow_early_prune, dp_rows) {
            BoundedTightScore::Within(t) => {
                // 形状通道代价数学下界为 `SHAPE_BASE_BIAS + unique_len * SHAPE_LETTER_SCALE`，严格位置 DP 已低于下界时必胜，直接短路省去模板重采样与 DTW。
                if t <= shape_floor {
                    return Some(t);
                }
                // 短词在干净笔画上保持严格位置 DP；当大角度圆角切弯拉高 `t`（如单手缩手滑 `hao`/`men`/`woqu`）时同样允许形状通道兜底。
                if unique_len < 5 && t < unique_len as f32 * 1.45 {
                    return Some(t);
                }
                let shape_cap = max_cost.min(t);
                if let Some(s) = self.score_shape_channel_bounded(
                    word,
                    mode,
                    true,
                    Some(repeat_cost),
                    shape_cap,
                ) {
                    return Some(t.min(s));
                }
                Some(t)
            }
            BoundedTightScore::AboveBound => {
                if max_cost <= shape_floor {
                    return None;
                }
                self.score_shape_channel_bounded(word, mode, true, Some(repeat_cost), max_cost)
            }
            BoundedTightScore::OutOfReach => {
                if unique_len == 2 {
                    return self
                        .score_two_letter_fallback(word)
                        .map(|s| s + SHAPE_OUT_OF_REACH_PENALTY);
                }
                let shape_cap = max_cost - SHAPE_OUT_OF_REACH_PENALTY;
                if shape_cap <= shape_floor {
                    return None;
                }
                self.score_shape_channel_bounded(word, mode, true, Some(repeat_cost), shape_cap)
                    .map(|s| s + SHAPE_OUT_OF_REACH_PENALTY)
            }
        }
    }

    /// 2 字母高频全拼短词（如 `ta`/`ma`/`wo`/`ni`/`bu`/`qu`/`de`/`le`）单手边缘缩手兜底：
    /// 仅在严格位置 DP 因首/尾端略超 `1.25` 键而落空时触发，要求首尾落在宽松端域（`1.65` 键）内、方向同向且弧长不过长，零堆分配。
    fn score_two_letter_fallback(&self, word: &str) -> Option<f32> {
        let bytes = word.as_bytes();
        if bytes.len() != 2 || !bytes[0].is_ascii_lowercase() || !bytes[1].is_ascii_lowercase() {
            return None;
        }
        let first = usize::from(bytes[0] - b'a');
        let last = usize::from(bytes[1] - b'a');
        if first == last
            || (self.lex_start_mask & (1u32 << first)) == 0
            || (self.lex_end_mask & (1u32 << last)) == 0
        {
            return None;
        }
        let sc = self.centers[first];
        let ec = self.centers[last];
        let seg_dx = ec.0 - sc.0;
        let seg_dy = ec.1 - sc.1;
        let seg_len = (seg_dx * seg_dx + seg_dy * seg_dy).sqrt();
        if seg_len < 0.5 {
            return None;
        }
        let u_dx = self.end_point.0 - self.start_point.0;
        let u_dy = self.end_point.1 - self.start_point.1;
        let u_len = (u_dx * u_dx + u_dy * u_dy).sqrt();
        if u_len < 0.45 {
            return None;
        }
        // 方向同向约束，避免反向短划（如 `am` 误命中 `ma`）
        let dir_cos = (u_dx * seg_dx + u_dy * seg_dy) / (u_len * seg_len);
        if dir_cos < 0.45 {
            return None;
        }
        // 弧长约束，避免明显多拐弯长划误落到 2 字母直连词
        if self.stroke_arc_len > seg_len * 1.55 + 0.85 {
            return None;
        }
        let start_d2 = (self.start_point.0 - sc.0).powi(2) + (self.start_point.1 - sc.1).powi(2);
        let end_d2 = (self.end_point.0 - ec.0).powi(2) + (self.end_point.1 - ec.1).powi(2);
        let endpoint_cost = (start_d2 + end_d2) / ALIGN_SCALE * ENDPOINT_ALIGN_WEIGHT;
        // 计算轨迹中段点到理想线段 `sc -> ec` 的均方偏移
        let inv_seg_sq = 1.0 / (seg_len * seg_len);
        let mut line_d2_sum = 0.0f32;
        for &(px, py) in &self.stroke_raw {
            let t = (((px - sc.0) * seg_dx + (py - sc.1) * seg_dy) * inv_seg_sq).clamp(0.0, 1.0);
            let qx = sc.0 + seg_dx * t;
            let qy = sc.1 + seg_dy * t;
            line_d2_sum += (px - qx).powi(2) + (py - qy).powi(2);
        }
        let mean_line_d2 = line_d2_sum / SHAPE_POINTS as f32;
        if mean_line_d2 > 1.8 {
            return None;
        }
        let dir_penalty = (1.0 - dir_cos).max(0.0) * 2.4;
        let cost = 2.0 * LETTER_COST + endpoint_cost + mean_line_d2 * 2.2 + dir_penalty;
        cost.is_finite().then_some(cost)
    }

    /// 英文词表双通道计分（对称复刻中文 SHARK2+Chaikin 圆角+带状 DTW 兜底）：
    /// - 英文连续重复字母（如 `tomorrow` 的 `rr`、`letter` 的 `tt`）滑行时自然折叠不额外收重复罚分；
    /// - 干净笔画上严格位置 DP 直接短路保真；大角度切弯或缩手长英文词由 SHARK2 形状+DTW 通道救援，并与中文保持同一量纲。
    pub(crate) fn score_english_dual(&self, word: &str, mode: GlideDecodeMode) -> Option<f32> {
        self.score_english_dual_bounded(word, mode, f32::INFINITY)
    }

    pub(crate) fn score_english_dual_bounded(
        &self,
        word: &str,
        mode: GlideDecodeMode,
        max_cost: f32,
    ) -> Option<f32> {
        let mut dp_rows = [[f32::INFINITY; MAX_SAMPLES]; 2];
        self.score_english_dual_bounded_with_buf(word, mode, max_cost, &mut dp_rows)
    }

    /// 复用调用方 `dp_rows` 缓冲的英文双通道计分，避免在高频分桶扫描中重复零初始化栈数组。
    pub(crate) fn score_english_dual_bounded_with_buf(
        &self,
        word: &str,
        mode: GlideDecodeMode,
        max_cost: f32,
        dp_rows: &mut [[f32; MAX_SAMPLES]; 2],
    ) -> Option<f32> {
        let bytes = word.as_bytes();
        let mut unique_len = 0usize;
        let mut prev_b = 0u8;
        for (i, &b) in bytes.iter().enumerate() {
            if i == 0 || b != prev_b {
                unique_len += 1;
                prev_b = b;
            }
        }
        let shape_floor = SHAPE_BASE_BIAS + unique_len as f32 * SHAPE_LETTER_SCALE;
        let allow_early_prune =
            unique_len >= 5 || max_cost <= shape_floor || max_cost >= unique_len as f32 * 1.45;
        match self.score_strict_bounded(word, max_cost, 0.0, allow_early_prune, dp_rows) {
            BoundedTightScore::Within(t) => {
                if t <= shape_floor {
                    return Some(t);
                }
                if unique_len < 5 && t < unique_len as f32 * 1.45 {
                    return Some(t);
                }
                let shape_cap = max_cost.min(t);
                if let Some(s) =
                    self.score_shape_channel_bounded(word, mode, false, Some(0.0), shape_cap)
                {
                    return Some(t.min(s));
                }
                Some(t)
            }
            BoundedTightScore::AboveBound => {
                if max_cost <= shape_floor {
                    return None;
                }
                self.score_shape_channel_bounded(word, mode, false, Some(0.0), max_cost)
            }
            BoundedTightScore::OutOfReach => {
                let shape_cap = max_cost - SHAPE_OUT_OF_REACH_PENALTY;
                if shape_cap <= shape_floor {
                    return None;
                }
                self.score_shape_channel_bounded(word, mode, false, Some(0.0), shape_cap)
                    .map(|s| s + SHAPE_OUT_OF_REACH_PENALTY)
            }
        }
    }

    /// 返回按首尾距键心平方和升序排列的 `(first, last, d_pair_sq)` 合法双端桶，
    /// 供英文滑行优先扫描最近桶并配合 [`Self::english_bucket_can_beat`] 整桶无损剪枝。
    pub(crate) fn english_bucket_pairs_sorted_with_dist(&self) -> Vec<(usize, usize, f32)> {
        let mut pairs: Vec<(usize, usize, f32)> = Vec::with_capacity(32);
        for first in 0..26usize {
            if (self.lex_start_mask & (1u32 << first)) == 0 {
                continue;
            }
            let d_start = (self.start_point.0 - self.centers[first].0).powi(2)
                + (self.start_point.1 - self.centers[first].1).powi(2);
            for last in 0..26usize {
                if (self.lex_end_mask & (1u32 << last)) == 0 {
                    continue;
                }
                let d_end = (self.end_point.0 - self.centers[last].0).powi(2)
                    + (self.end_point.1 - self.centers[last].1).powi(2);
                pairs.push((first, last, d_start + d_end));
            }
        }
        pairs.sort_by(|a, b| a.2.total_cmp(&b.2));
        pairs
    }

    /// 整桶无损下界校验：若 `(first, last)` 不在严格起止掩码内，且仅端点代价 + 形状基础下界已不低于 `max_cost`，则整桶不可能胜出。
    #[inline]
    pub(crate) fn english_bucket_can_beat(
        &self,
        first: usize,
        last: usize,
        d_pair_sq: f32,
        max_cost: f32,
    ) -> bool {
        if !max_cost.is_finite() {
            return true;
        }
        let in_strict_ends = (self.start_mask & (1u32 << first)) != 0
            && (self.end_mask & (1u32 << last)) != 0;
        if in_strict_ends {
            return true;
        }
        let endpoint_lb = (d_pair_sq / ALIGN_SCALE) * ENDPOINT_ALIGN_WEIGHT;
        SHAPE_BASE_BIAS + SHAPE_OUT_OF_REACH_PENALTY + endpoint_lb + 2.0 * SHAPE_LETTER_SCALE
            < max_cost
    }

    /// O(1) 宽松双通道位掩码预检，供 26×26 双端分桶内的英文词条剪枝。
    #[inline]
    pub(crate) fn matches_lexicon_masks(&self, letter_mask: u32, last: u8) -> bool {
        (self.lex_end_mask & (1u32 << last)) != 0 && (letter_mask & !self.lex_near_mask) == 0
    }

    /// 形状通道弧长罚分：默认原版；离线实验开启后按轨迹局部急转点数折减超额弧长比例（最多折尽），无急转时与原版完全一致。
    #[inline]
    fn effective_arc_penalty(&self, arc_ratio: f32) -> f32 {
        self.effective_arc_penalty_with_discount(arc_ratio, glide_turn_arc_discount())
    }

    #[inline]
    fn effective_arc_penalty_with_discount(&self, arc_ratio: f32, discount: f32) -> f32 {
        let mut ratio = arc_ratio;
        if arc_ratio > 1.0 && self.turn_arc_count > 0.0 && discount > 0.0 {
            let keep = (1.0 - discount * self.turn_arc_count).max(0.0);
            ratio = 1.0 + (arc_ratio - 1.0) * keep;
        }
        ratio.ln().abs() * SHAPE_ARC_RATIO_SCALE
    }

    /// 评估单条理想模板折线（锐角或圆角）与用户轨迹的 SHARK2 形状 + 位置 DTW + 局部峰值偏移 + 切向 + 弧长代价，
    /// 并在重采样与两次带状 DTW 之前严格按 `max_cost` 做无损分支定界早退。
    #[allow(clippy::too_many_arguments)]
    fn eval_shape_template_bounded(
        &self,
        coords: &[(f32, f32)],
        precomputed_segs: Option<(&[f32], f32)>,
        endpoint_cost: f32,
        unique_len: usize,
        repeat_cost: f32,
        extra_bias: f32,
        max_cost: f32,
    ) -> Option<f32> {
        let stroke_len = self.stroke_arc_len.max(0.5);
        // 若调用方已从 `key_dist` 拼好每段弧长与总长则直接复用，免去重复 `sqrt`；圆角模板则单趟现算。
        let mut local_seg_lens = [0.0f32; MAX_GLIDE_LETTERS * 2];
        let (seg_lens_slice, approx_arc_len) = if let Some((segs, total)) = precomputed_segs {
            (segs, total)
        } else {
            let mut total = 0.0f32;
            for i in 0..coords.len().saturating_sub(1) {
                let a = coords[i];
                let b = coords[i + 1];
                let len = ((b.0 - a.0).powi(2) + (b.1 - a.1).powi(2)).sqrt();
                local_seg_lens[i] = len;
                total += len;
            }
            (&local_seg_lens[..coords.len().saturating_sub(1)], total)
        };
        let arc_ratio = approx_arc_len.max(0.5) / stroke_len;
        // 短划更严防长词反超（`hao` 不应被 `heshuo` 抢走），长词（>= 10 键）为 23% 多拐角切弯留足弧长余量。
        let max_arc_ratio = if stroke_len < 5.5 {
            1.48
        } else if stroke_len >= 10.0 {
            1.92
        } else {
            1.75
        };
        if !(0.60..=max_arc_ratio).contains(&arc_ratio) {
            return None;
        }
        let arc_penalty = self.effective_arc_penalty(arc_ratio);
        let base_lb = SHAPE_BASE_BIAS
            + extra_bias
            + endpoint_cost
            + arc_penalty
            + unique_len as f32 * SHAPE_LETTER_SCALE
            + repeat_cost;
        if base_lb >= max_cost {
            return None;
        }
        let rem_budget = max_cost - base_lb;
        let word_raw = resample_raw_with_seg_lens(coords, seg_lens_slice, approx_arc_len);

        // 第一道无损 `LB_Keogh` 下界：仅凭位置包络即可淘汰绝大多数不匹配词条，跳过归一化、两次带状 DTW 与 23 次切向开方。
        let max_loc_mse_upper = 3.2f32.min(rem_budget / LOC_MSE_SCALE);
        if max_loc_mse_upper <= 0.0
            || banded_dtw_lb_keogh_exceeds(
                &word_raw,
                &self.raw_env_min,
                &self.raw_env_max,
                max_loc_mse_upper * SHAPE_POINTS as f32,
            )
        {
            return None;
        }

        let word_norm = normalize_shape_points(&word_raw);
        let max_shape_mse = 0.26f32.min(rem_budget / SHAPE_MSE_SCALE);
        if max_shape_mse <= 0.0
            || banded_dtw_lb_keogh_exceeds(
                &word_norm,
                &self.norm_env_min,
                &self.norm_env_max,
                max_shape_mse * SHAPE_POINTS as f32,
            )
        {
            return None;
        }
        let shape_mse = banded_dtw_mse_bounded(&self.stroke_norm, &word_norm, max_shape_mse);
        if shape_mse > max_shape_mse {
            return None;
        }
        let rem_after_shape = rem_budget - shape_mse * SHAPE_MSE_SCALE;
        let max_loc_mse = 3.2f32.min(rem_after_shape / LOC_MSE_SCALE);
        if max_loc_mse <= 0.0 {
            return None;
        }
        let loc_mse = banded_dtw_mse_bounded(&self.stroke_raw, &word_raw, max_loc_mse);
        if loc_mse > max_loc_mse {
            return None;
        }
        let rem_after_loc = rem_after_shape - loc_mse * LOC_MSE_SCALE;
        let max_peak_d2 = 0.50 + rem_after_loc / LOC_PEAK_SCALE;
        // 局部峰值偏移：捕捉单键偏错（如 `shige` 相对干净 `shide` 的 `g` 键偏 2 格），防止被其余 20 个对齐点平均稀释，并在超限时无损早退。
        let mut peak_loc_d2 = 0.0f32;
        for i in 0..SHAPE_POINTS {
            let j_start = i.saturating_sub(DTW_BAND);
            let j_end = (i + DTW_BAND).min(SHAPE_POINTS - 1);
            let mut best_d2 = f32::INFINITY;
            for j in j_start..=j_end {
                let dx = self.stroke_raw[i].0 - word_raw[j].0;
                let dy = self.stroke_raw[i].1 - word_raw[j].1;
                best_d2 = best_d2.min(dx * dx + dy * dy);
            }
            if best_d2 > max_peak_d2 + 1e-4 {
                return None;
            }
            peak_loc_d2 = peak_loc_d2.max(best_d2);
        }
        let peak_excess = (peak_loc_d2 - 0.50).max(0.0);
        let rem_after_peak = rem_after_loc - peak_excess * LOC_PEAK_SCALE;
        if rem_after_peak <= 0.0 {
            return None;
        }
        // 仅对通过所有前置 DTW 与峰值校验的极少数词条延迟计算切向夹角误差，并在超界时无损早退。
        let dir_step_limit = rem_after_peak * (SHAPE_POINTS - 1) as f32 / SHAPE_DIR_SCALE;
        let mut dir_mismatch = 0.0f32;
        for k in 0..(SHAPE_POINTS - 1) {
            let dx = word_raw[k + 1].0 - word_raw[k].0;
            let dy = word_raw[k + 1].1 - word_raw[k].1;
            let len = (dx * dx + dy * dy).sqrt();
            let (wx, wy) = if len > 1e-4 {
                (dx / len, dy / len)
            } else {
                (0.0, 0.0)
            };
            let dot = self.stroke_dirs[k].0 * wx + self.stroke_dirs[k].1 * wy;
            dir_mismatch += (1.0 - dot).max(0.0);
            if dir_mismatch >= dir_step_limit {
                return None;
            }
        }
        let dir_mean = dir_mismatch / (SHAPE_POINTS - 1) as f32;

        let cost = base_lb
            + shape_mse * SHAPE_MSE_SCALE
            + loc_mse * LOC_MSE_SCALE
            + peak_excess * LOC_PEAK_SCALE
            + dir_mean * SHAPE_DIR_SCALE;
        (cost.is_finite() && cost < max_cost).then_some(cost)
    }

    /// SHARK2 形状+方向+首尾锚点通道（支持 `>= 3` 独立键位，`Final` 模式同步评估锐角与 Chaikin 圆角切弯模板，`Preview` 仅评估锐角模板以省算力，零堆分配）。
    fn score_shape_channel_bounded(
        &self,
        word: &str,
        mode: GlideDecodeMode,
        charge_repeats: bool,
        precomputed_repeat: Option<f32>,
        max_cost: f32,
    ) -> Option<f32> {
        let bytes = word.as_bytes();
        if !(3..=MAX_GLIDE_LETTERS).contains(&bytes.len()) {
            return None;
        }
        let first = usize::from(bytes[0].checked_sub(b'a')?);
        let last = usize::from(bytes[bytes.len() - 1].checked_sub(b'a')?);
        if first >= 26
            || last >= 26
            || (self.lex_start_mask & (1u32 << first)) == 0
            || (self.lex_end_mask & (1u32 << last)) == 0
        {
            return None;
        }
        let sc = self.centers[first];
        let ec = self.centers[last];
        let start_d2 = (self.start_point.0 - sc.0).powi(2) + (self.start_point.1 - sc.1).powi(2);
        let end_d2 = (self.end_point.0 - ec.0).powi(2) + (self.end_point.1 - ec.1).powi(2);
        let endpoint_cost = (start_d2 + end_d2) / ALIGN_SCALE * ENDPOINT_ALIGN_WEIGHT;
        // 仅凭端点代价 + 基础偏置已超出上界时立刻早退，免构造模板坐标数组。
        if SHAPE_BASE_BIAS + endpoint_cost + 3.0 * SHAPE_LETTER_SCALE >= max_cost {
            return None;
        }
        let mut coords = [(0.0f32, 0.0f32); MAX_GLIDE_LETTERS];
        let mut letter_indices = [0usize; MAX_GLIDE_LETTERS];
        let mut sharp_seg_lens = [0.0f32; MAX_GLIDE_LETTERS];
        let mut sharp_arc_len = 0.0f32;
        let mut len = 0usize;
        let mut prev_idx = usize::MAX;
        for &b in bytes {
            if !b.is_ascii_lowercase() {
                return None;
            }
            let idx = usize::from(b - b'a');
            if (self.lex_near_mask & (1u32 << idx)) == 0 {
                return None;
            }
            if idx == prev_idx {
                continue;
            }
            if len > 0 {
                let seg_len = self.key_dist[prev_idx * 26 + idx];
                sharp_seg_lens[len - 1] = seg_len;
                sharp_arc_len += seg_len;
            }
            coords[len] = self.centers[idx];
            letter_indices[len] = idx;
            len += 1;
            prev_idx = idx;
        }
        if len < 3 {
            return None;
        }
        let repeat_cost = if charge_repeats {
            precomputed_repeat.unwrap_or_else(|| self.chinese_repeat_cost(word))
        } else {
            0.0
        };
        // 在构造停顿锚点罚分前先跑两道 100% 数学无损早退：
        // 1) 基础下界已超 `max_cost`；2) 由 Chaikin 弧长定理 `0.5 * L_sharp <= L_rounded <= L_sharp`，锐角过短或过长超过 2 倍上限时锐/圆两模板必均越界。
        let no_pause_lb = SHAPE_BASE_BIAS
            + endpoint_cost
            + len as f32 * SHAPE_LETTER_SCALE
            + repeat_cost;
        if no_pause_lb >= max_cost {
            return None;
        }
        let stroke_len = self.stroke_arc_len.max(0.5);
        let max_arc_ratio = if stroke_len < 5.5 {
            1.48
        } else if stroke_len >= 10.0 {
            1.92
        } else {
            1.75
        };
        let sharp_ratio = sharp_arc_len.max(0.5) / stroke_len;
        if sharp_ratio < 0.60 || sharp_ratio > 2.0 * max_arc_ratio {
            return None;
        }
        let mut collinear_fast_pass = 0.0f32;
        if charge_repeats && len >= 3 {
            for i in 1..(len - 1) {
                let pen = self.key_min_fast_pass[letter_indices[i]];
                if pen <= 0.0 {
                    continue;
                }
                let ax = coords[i].0 - coords[i - 1].0;
                let ay = coords[i].1 - coords[i - 1].1;
                let bx = coords[i + 1].0 - coords[i].0;
                let by = coords[i + 1].1 - coords[i].1;
                let al = sharp_seg_lens[i - 1];
                let bl = sharp_seg_lens[i];
                if al > 1e-4 && bl > 1e-4 {
                    let cos = (ax * bx + ay * by) / (al * bl);
                    if cos >= 0.65 {
                        collinear_fast_pass += pen;
                    }
                }
            }
        }
        let pause_penalty =
            geometry::uncovered_pause_penalty(&self.pause_anchors, &coords[..len])
                + collinear_fast_pass;
        let min_sharp_lb = no_pause_lb + pause_penalty;
        if min_sharp_lb >= max_cost {
            return None;
        }
        let sharp = if sharp_ratio <= max_arc_ratio {
            self.eval_shape_template_bounded(
                &coords[..len],
                Some((&sharp_seg_lens[..len - 1], sharp_arc_len)),
                endpoint_cost,
                len,
                repeat_cost,
                pause_penalty,
                max_cost,
            )
        } else {
            None
        };
        // `Preview` 档若锐角模板已足够清晰则跳过圆角以省算力；锐角落空或代价偏高时仍补算圆角模板，减少拖动预览与抬手精解的跳词。
        if mode == GlideDecodeMode::Preview && sharp.is_some_and(|s| s < PREVIEW_SHARP_THRESHOLD) {
            return sharp;
        }
        let rounded_cap = sharp.map_or(max_cost, |s| s.min(max_cost));
        if min_sharp_lb + SHAPE_ROUNDED_BIAS >= rounded_cap {
            return sharp;
        }
        let mut rounded_buf = [(0.0f32, 0.0f32); MAX_GLIDE_LETTERS * 2];
        let rlen = smooth_polyline_corners(&coords[..len], &mut rounded_buf);
        let rounded = self.eval_shape_template_bounded(
            &rounded_buf[..rlen],
            None,
            endpoint_cost,
            len,
            repeat_cost,
            SHAPE_ROUNDED_BIAS + pause_penalty,
            rounded_cap,
        );
        match (sharp, rounded) {
            (Some(a), Some(b)) => Some(a.min(b)),
            (Some(a), None) => Some(a),
            (None, Some(b)) => Some(b),
            (None, None) => None,
        }
    }

    #[cfg(test)]
    pub(super) fn turn_arc_count_for_test(&self) -> usize {
        self.turn_arc_count as usize
    }

    #[cfg(test)]
    pub(super) fn effective_arc_penalty_for_test(&self, arc_ratio: f32, discount: f32) -> f32 {
        self.effective_arc_penalty_with_discount(arc_ratio, discount)
    }

    #[cfg(test)]
    pub(super) fn effective_arc_penalty_default_for_test(&self, arc_ratio: f32) -> f32 {
        self.effective_arc_penalty(arc_ratio)
    }

    /// 离线切角诊断：返回一条读音的严格位置 DP、形状模板分解分量以及转折附近几何误差。
    /// 仅用于离线评测程序输出，不影响任何生产打分路径。
    #[doc(hidden)]
    pub fn geometry_diag(&self, word: &str, mode: GlideDecodeMode) -> Option<serde_json::Value> {
        let bytes = word.as_bytes();
        if bytes.is_empty()
            || bytes.len() > MAX_GLIDE_LETTERS
            || !bytes.iter().all(|b| b.is_ascii_lowercase())
        {
            return None;
        }
        let repeat_cost = self.chinese_repeat_cost(word);
        let mut dp_rows = [[f32::INFINITY; MAX_SAMPLES]; 2];
        let strict_result =
            self.score_strict_bounded(word, f32::INFINITY, repeat_cost, false, &mut dp_rows);
        let (strict, strict_status) = match strict_result {
            BoundedTightScore::Within(t) => (Some(t), "within"),
            BoundedTightScore::AboveBound => (Some(f32::INFINITY), "above_bound"),
            BoundedTightScore::OutOfReach => (None, "out_of_reach"),
        };
        // 与生产双通道保持同一语义：严格位置通道 OutOfReach 时，长度 >= 3 的词走形状通道并叠加 0.75 罚分。
        let actual_dual = self.score_pinyin_dual_bounded(word, mode, f32::INFINITY);
        let mut coords = [(0.0f32, 0.0f32); MAX_GLIDE_LETTERS];
        let mut letter_indices = [0usize; MAX_GLIDE_LETTERS];
        let mut sharp_seg_lens = [0.0f32; MAX_GLIDE_LETTERS];
        let mut sharp_arc_len = 0.0f32;
        let mut len = 0usize;
        let mut prev_idx = usize::MAX;
        for &b in bytes {
            let idx = usize::from(b - b'a');
            if idx == prev_idx {
                continue;
            }
            if len > 0 {
                let seg_len = self.key_dist[prev_idx * 26 + idx];
                sharp_seg_lens[len - 1] = seg_len;
                sharp_arc_len += seg_len;
            }
            coords[len] = self.centers[idx];
            letter_indices[len] = idx;
            len += 1;
            prev_idx = idx;
        }
        let first = letter_indices[0];
        let last = letter_indices[len - 1];
        let sc = self.centers[first];
        let ec = self.centers[last];
        let start_d2 = (self.start_point.0 - sc.0).powi(2) + (self.start_point.1 - sc.1).powi(2);
        let end_d2 = (self.end_point.0 - ec.0).powi(2) + (self.end_point.1 - ec.1).powi(2);
        let endpoint_cost = (start_d2 + end_d2) / ALIGN_SCALE * ENDPOINT_ALIGN_WEIGHT;
        let mut collinear_fast_pass = 0.0f32;
        if len >= 3 {
            for i in 1..(len - 1) {
                let pen = self.key_min_fast_pass[letter_indices[i]];
                if pen <= 0.0 {
                    continue;
                }
                let ax = coords[i].0 - coords[i - 1].0;
                let ay = coords[i].1 - coords[i - 1].1;
                let bx = coords[i + 1].0 - coords[i].0;
                let by = coords[i + 1].1 - coords[i].1;
                let al = sharp_seg_lens[i - 1];
                let bl = sharp_seg_lens[i];
                if al > 1e-4 && bl > 1e-4 && (ax * bx + ay * by) / (al * bl) >= 0.65 {
                    collinear_fast_pass += pen;
                }
            }
        }
        let pause_penalty = geometry::uncovered_pause_penalty(&self.pause_anchors, &coords[..len])
            + collinear_fast_pass;
        let sharp = if len >= 3 {
            self.eval_template_diag(
                &coords[..len],
                Some((&sharp_seg_lens[..len - 1], sharp_arc_len)),
                endpoint_cost,
                len,
                repeat_cost,
                pause_penalty,
            )
        } else {
            None
        };
        let rounded = if len >= 3 {
            let mut rounded_buf = [(0.0f32, 0.0f32); MAX_GLIDE_LETTERS * 2];
            let rlen = smooth_polyline_corners(&coords[..len], &mut rounded_buf);
            self.eval_template_diag(
                &rounded_buf[..rlen],
                None,
                endpoint_cost,
                len,
                repeat_cost,
                SHAPE_ROUNDED_BIAS + pause_penalty,
            )
        } else {
            None
        };
        let shape_best = match (&sharp, &rounded) {
            (Some(a), Some(b)) => Some(a.cost.min(b.cost)),
            (Some(a), None) => Some(a.cost),
            (None, Some(b)) => Some(b.cost),
            (None, None) => None,
        };
        let dual_best = actual_dual;
        let shape_with_penalty = match (strict, shape_best) {
            (None, Some(s)) if len >= 3 => Some(s + SHAPE_OUT_OF_REACH_PENALTY),
            (None, Some(s)) => Some(s),
            (Some(t), Some(s)) => Some(t.min(s)),
            (Some(t), None) => Some(t),
            (None, None) => None,
        };
        let (align, align_source) = match self.align_letters(word) {
            Some(items) => (
                items
                    .into_iter()
                    .map(|(idx, x, y)| {
                        serde_json::json!({"letter": char::from(b'a' + idx as u8).to_string(), "x": x, "y": y})
                    })
                    .collect::<Vec<_>>(),
                "dp",
            ),
            None => {
                // 严格通道 OutOfReach 的切角候选（如 `wei'zhi`）按每个字母键心最近的轨迹点给出
                // 保守对齐，供离线诊断仍能同时比较目标与首选的轨迹对齐，不参与任何生产打分或校准。
                let mut letter_indices = Vec::new();
                let mut prev_idx = usize::MAX;
                for &b in bytes {
                    let idx = usize::from(b - b'a');
                    if idx >= 26 || idx == prev_idx {
                        continue;
                    }
                    letter_indices.push(idx);
                    prev_idx = idx;
                }
                let mut items = Vec::new();
                for idx in letter_indices {
                    let center = self.centers[idx];
                    let mut best = self.decoder.samples_xy[0];
                    let mut best_d2 = f32::INFINITY;
                    for &(x, y) in &self.decoder.samples_xy {
                        let d2 = (x - center.0).powi(2) + (y - center.1).powi(2);
                        if d2 < best_d2 {
                            best_d2 = d2;
                            best = (x, y);
                        }
                    }
                    items.push(serde_json::json!({
                        "letter": char::from(b'a' + idx as u8).to_string(),
                        "x": best.0,
                        "y": best.1,
                    }));
                }
                (items, "nearest_fallback")
            }
        };
        let template_json = |t: &TemplateDiag| {
            serde_json::json!({
                "cost": t.cost,
                "base_lb": t.base_lb,
                "arc_ratio": t.arc_ratio,
                "arc_penalty": t.arc_penalty,
                "shape_mse": t.shape_mse,
                "loc_mse": t.loc_mse,
                "peak_excess": t.peak_excess,
                "dir_mean": t.dir_mean,
                "dir_turn_mismatch": t.dir_turn_mismatch,
                "dir_turn_count": t.dir_turn_count,
                "dir_straight_mismatch": t.dir_straight_mismatch,
                "dir_straight_count": t.dir_straight_count,
                "loc_turn_mse": t.loc_turn_mse,
                "loc_turn_count": t.loc_turn_count,
                "peak_turn_excess": t.peak_turn_excess,
                "shape_turn_mse": t.shape_turn_mse,
                "turn_dir_cost": t.turn_dir_cost,
            })
        };
        Some(serde_json::json!({
            "word": word,
            "mode": match mode { GlideDecodeMode::Preview => "preview", GlideDecodeMode::Final => "final" },
            "len": len,
            "strict_dp": strict,
            "strict_status": strict_status,
            "shape_best": shape_best,
            "shape_with_out_of_reach_penalty": shape_with_penalty,
            "dual_best": dual_best,
            "endpoint_cost": endpoint_cost,
            "repeat_cost": repeat_cost,
            "pause_penalty": pause_penalty,
            "sharp": sharp.as_ref().map(template_json),
            "rounded": rounded.as_ref().map(template_json),
            "align": align,
            "align_source": align_source,
            "stroke_turns": self.stroke_turns.to_vec(),
        }))
    }

    /// 计算一份形状模板全部几何分量（无上界早退；仅供离线诊断）。
    fn eval_template_diag(
        &self,
        coords: &[(f32, f32)],
        precomputed_segs: Option<(&[f32], f32)>,
        endpoint_cost: f32,
        unique_len: usize,
        repeat_cost: f32,
        extra_bias: f32,
    ) -> Option<TemplateDiag> {
        let stroke_len = self.stroke_arc_len.max(0.5);
        let mut local_seg_lens = [0.0f32; MAX_GLIDE_LETTERS * 2];
        let (seg_lens_slice, approx_arc_len) = if let Some((segs, total)) = precomputed_segs {
            (segs, total)
        } else {
            let mut total = 0.0f32;
            for i in 0..coords.len().saturating_sub(1) {
                let a = coords[i];
                let b = coords[i + 1];
                let len = ((b.0 - a.0).powi(2) + (b.1 - a.1).powi(2)).sqrt();
                local_seg_lens[i] = len;
                total += len;
            }
            (&local_seg_lens[..coords.len().saturating_sub(1)], total)
        };
        let arc_ratio = approx_arc_len.max(0.5) / stroke_len;
        let arc_penalty = self.effective_arc_penalty(arc_ratio);
        let base_lb = SHAPE_BASE_BIAS
            + extra_bias
            + endpoint_cost
            + arc_penalty
            + unique_len as f32 * SHAPE_LETTER_SCALE
            + repeat_cost;
        let word_raw = resample_raw_with_seg_lens(coords, seg_lens_slice, approx_arc_len);
        let word_norm = normalize_shape_points(&word_raw);
        let shape_mse = banded_dtw_mse_bounded(&self.stroke_norm, &word_norm, f32::INFINITY);
        let loc_mse = banded_dtw_mse_bounded(&self.stroke_raw, &word_raw, f32::INFINITY);
        let mut peak_loc_d2 = 0.0f32;
        let mut loc_turn_sum = 0.0f32;
        let mut loc_turn_count = 0usize;
        let mut shape_turn_sum = 0.0f32;
        let mut peak_turn_excess = 0.0f32;
        for i in 0..SHAPE_POINTS {
            let j_start = i.saturating_sub(DTW_BAND);
            let j_end = (i + DTW_BAND).min(SHAPE_POINTS - 1);
            let mut best_d2 = f32::INFINITY;
            let mut best_norm_d2 = f32::INFINITY;
            for j in j_start..=j_end {
                let dx = self.stroke_raw[i].0 - word_raw[j].0;
                let dy = self.stroke_raw[i].1 - word_raw[j].1;
                best_d2 = best_d2.min(dx * dx + dy * dy);
                let nx = self.stroke_norm[i].0 - word_norm[j].0;
                let ny = self.stroke_norm[i].1 - word_norm[j].1;
                best_norm_d2 = best_norm_d2.min(nx * nx + ny * ny);
            }
            peak_loc_d2 = peak_loc_d2.max(best_d2);
            if self.stroke_turns[i] >= geometry::CORNER_BRAKING_TURN_THRESHOLD {
                loc_turn_sum += best_d2;
                loc_turn_count += 1;
                shape_turn_sum += best_norm_d2;
                peak_turn_excess = peak_turn_excess.max((best_d2 - 0.50).max(0.0));
            }
        }
        let peak_excess = (peak_loc_d2 - 0.50).max(0.0);
        let mut dir_mismatch = 0.0f32;
        let mut dir_turn_mismatch = 0.0f32;
        let mut dir_turn_count = 0usize;
        let mut dir_straight_mismatch = 0.0f32;
        let mut dir_straight_count = 0usize;
        let mut turn_dir_cost = 0.0f32;
        for k in 0..(SHAPE_POINTS - 1) {
            let dx = word_raw[k + 1].0 - word_raw[k].0;
            let dy = word_raw[k + 1].1 - word_raw[k].1;
            let len = (dx * dx + dy * dy).sqrt();
            let (wx, wy) = if len > 1e-4 {
                (dx / len, dy / len)
            } else {
                (0.0, 0.0)
            };
            let dot = self.stroke_dirs[k].0 * wx + self.stroke_dirs[k].1 * wy;
            let mismatch = (1.0 - dot).max(0.0);
            dir_mismatch += mismatch;
            let turn = self.stroke_turns[k].max(self.stroke_turns[k + 1]);
            if turn >= geometry::CORNER_BRAKING_TURN_THRESHOLD {
                dir_turn_mismatch += mismatch;
                dir_turn_count += 1;
                turn_dir_cost += mismatch * turn * SHAPE_DIR_SCALE / (SHAPE_POINTS - 1) as f32;
            } else {
                dir_straight_mismatch += mismatch;
                dir_straight_count += 1;
            }
        }
        let dir_mean = dir_mismatch / (SHAPE_POINTS - 1) as f32;
        let cost = base_lb
            + shape_mse * SHAPE_MSE_SCALE
            + loc_mse * LOC_MSE_SCALE
            + peak_excess * LOC_PEAK_SCALE
            + dir_mean * SHAPE_DIR_SCALE;
        Some(TemplateDiag {
            cost,
            base_lb,
            arc_ratio,
            arc_penalty,
            shape_mse,
            loc_mse,
            peak_excess,
            dir_mean,
            dir_turn_mismatch,
            dir_turn_count,
            dir_straight_mismatch,
            dir_straight_count,
            loc_turn_mse: if loc_turn_count > 0 {
                loc_turn_sum / loc_turn_count as f32
            } else {
                0.0
            },
            loc_turn_count,
            peak_turn_excess,
            shape_turn_mse: if loc_turn_count > 0 {
                shape_turn_sum / loc_turn_count as f32
            } else {
                0.0
            },
            turn_dir_cost,
        })
    }

    /// 反向对齐一条已确认上屏词的拼音字母到本次轨迹采样点，返回各去重字母对应的 `(字母下标, 归一化采样 x, 归一化采样 y)`，供拇指偏移自适应学习。
    pub fn align_letters(&self, word: &str) -> Option<Vec<(usize, f32, f32)>> {
        let bytes = word.as_bytes();
        if !(2..=MAX_GLIDE_LETTERS).contains(&bytes.len()) {
            return None;
        }
        let mut letters = [0usize; MAX_GLIDE_LETTERS];
        let mut len = 0usize;
        for &b in bytes {
            if b == b'\'' {
                continue;
            }
            if !b.is_ascii_lowercase() {
                return None;
            }
            let idx = usize::from(b - b'a');
            if (self.near_mask & (1u32 << idx)) == 0 {
                return None;
            }
            if len == 0 || letters[len - 1] != idx {
                if len >= MAX_GLIDE_LETTERS {
                    return None;
                }
                letters[len] = idx;
                len += 1;
            }
        }
        if len < 2 {
            return None;
        }
        let first = letters[0];
        let last_letter = letters[len - 1];
        if (self.start_mask & (1u32 << first)) == 0
            || (self.end_mask & (1u32 << last_letter)) == 0
        {
            return None;
        }
        let count = self.decoder.count;
        let first_align = self.decoder.align[first].as_ref()?;
        let mut costs = [f32::INFINITY; MAX_SAMPLES];
        let mut back = [[0u8; MAX_SAMPLES]; MAX_GLIDE_LETTERS];
        costs[0] = first_align[0] + LETTER_COST;
        let mut from = first;
        for step in 1..len {
            let to = letters[step];
            let line = self.decoder.line(from, to)?;
            let align = self.decoder.align[to].as_deref()?;
            let mut next = [f32::INFINITY; MAX_SAMPLES];
            let mut best = f32::INFINITY;
            let mut best_prev = 0usize;
            let mut cursor = 0usize;
            for &at in &self.decoder.reach[to] {
                if at == 0 {
                    continue;
                }
                while cursor < at {
                    let c = costs[cursor];
                    if c.is_finite() {
                        let cand = c - line[cursor];
                        if cand < best {
                            best = cand;
                            best_prev = cursor;
                        }
                    }
                    cursor += 1;
                }
                if best.is_finite() {
                    next[at] = best + line[at - 1] + align[at] + LETTER_COST;
                    back[step][at] = best_prev as u8;
                }
            }
            costs = next;
            from = to;
        }
        if !costs[count - 1].is_finite() {
            return None;
        }
        let mut positions = [0usize; MAX_GLIDE_LETTERS];
        let mut cur = count - 1;
        for step in (0..len).rev() {
            positions[step] = cur;
            if step > 0 {
                cur = usize::from(back[step][cur]);
            }
        }
        let mut result = Vec::with_capacity(len);
        for step in 0..len {
            let sample = self.decoder.samples_xy[positions[step]];
            result.push((letters[step], sample.0, sample.1));
        }
        Some(result)
    }

    /// O(1) 严格位置通道位掩码预检：与 `score` 内对终点键与可达字母集的判定完全等价，供英文滑行词表零分配剪枝。
    #[allow(dead_code)]
    #[inline]
    pub(crate) fn matches_strict_masks(&self, letter_mask: u32, last: u8) -> bool {
        (self.end_mask & (1u32 << last)) != 0 && (letter_mask & !self.near_mask) == 0
    }

    #[allow(dead_code)]
    pub fn score(&self, word: &str) -> Option<f32> {
        let mut dp_rows = [[f32::INFINITY; MAX_SAMPLES]; 2];
        match self.score_strict_bounded(word, f32::INFINITY, 0.0, false, &mut dp_rows) {
            BoundedTightScore::Within(cost) => Some(cost),
            BoundedTightScore::AboveBound | BoundedTightScore::OutOfReach => None,
        }
    }

    /// 带无损早退的严格位置通道 DP：
    /// 区分 `OutOfReach`（未通过掩码/单调可达链）与 `AboveBound`（严格可达但已知高于 `max_cost`），
    /// 避免在双通道计分中把超界词误判成“出界”而错误叠加 `SHAPE_OUT_OF_REACH_PENALTY`。
    fn score_strict_bounded(
        &self,
        word: &str,
        max_cost: f32,
        extra_cost: f32,
        allow_early_prune: bool,
        rows: &mut [[f32; MAX_SAMPLES]; 2],
    ) -> BoundedTightScore {
        let bytes = word.as_bytes();
        if !(2..=MAX_GLIDE_LETTERS).contains(&bytes.len()) {
            return BoundedTightScore::OutOfReach;
        }
        let first_byte = bytes[0];
        let last_byte = bytes[bytes.len() - 1];
        if !first_byte.is_ascii_lowercase() || !last_byte.is_ascii_lowercase() {
            return BoundedTightScore::OutOfReach;
        }
        let first = usize::from(first_byte - b'a');
        let last = usize::from(last_byte - b'a');
        if (self.start_mask & (1u32 << first)) == 0 || (self.end_mask & (1u32 << last)) == 0 {
            return BoundedTightScore::OutOfReach;
        }
        // 栈上原地去重并同步检查所有字母是否均靠近轨迹，避免每词堆分配 Vec。
        let mut letters = [0usize; MAX_GLIDE_LETTERS];
        let mut len = 0usize;
        for &b in bytes {
            if !b.is_ascii_lowercase() {
                return BoundedTightScore::OutOfReach;
            }
            let idx = usize::from(b - b'a');
            if (self.near_mask & (1u32 << idx)) == 0 {
                return BoundedTightScore::OutOfReach;
            }
            if len == 0 || letters[len - 1] != idx {
                letters[len] = idx;
                len += 1;
            }
        }
        if len < 2 {
            return BoundedTightScore::OutOfReach;
        }
        // 单调可达预检：先用 `key_last_reach` O(1) 快速淘汰，再在需要时推进严格递增链。
        let mut min_idx = 0usize;
        for &to in &letters[1..len] {
            if usize::from(self.key_last_reach[to]) <= min_idx {
                return BoundedTightScore::OutOfReach;
            }
            let Some(next_min) = self.decoder.reach[to].iter().copied().find(|&idx| idx > min_idx)
            else {
                return BoundedTightScore::OutOfReach;
            };
            min_idx = next_min;
        }
        let count = self.decoder.count;
        let Some(first_align) = self.decoder.align[first].as_ref() else {
            return BoundedTightScore::OutOfReach;
        };
        let Some(last_align) = self.decoder.align[last].as_ref() else {
            return BoundedTightScore::OutOfReach;
        };
        let last_align_end = last_align[count - 1];
        // 预计算各步内部字母的最小 align 后缀和（因 line 单调非负，数学上 100% 可容许且无损）。
        let mut rem_align_lb = [0.0f32; MAX_GLIDE_LETTERS];
        if len > 2 {
            for idx in (1..(len - 1)).rev() {
                rem_align_lb[idx - 1] = rem_align_lb[idx] + self.key_min_align[letters[idx]];
            }
        }
        let base_lb =
            first_align[0] + last_align_end + rem_align_lb[0] + (len as f32) * LETTER_COST + extra_cost;
        if allow_early_prune && base_lb >= max_cost + 1e-4 {
            return BoundedTightScore::AboveBound;
        }
        // 仅清零起点字母可达槽并写入 `costs[0]`，复用调用方传入的 2 行栈缓冲，免去每词 1KB 无效清零。
        let [mut costs, mut next] = rows.each_mut();
        for &at in &self.decoder.reach[first] {
            costs[at] = f32::INFINITY;
        }
        costs[0] = first_align[0] + LETTER_COST;
        let mut from = first;
        for (step_idx, &to) in letters[1..len].iter().enumerate() {
            let Some(line) = self.decoder.line(from, to) else {
                return BoundedTightScore::OutOfReach;
            };
            let Some(align) = self.decoder.align[to].as_deref() else {
                return BoundedTightScore::OutOfReach;
            };
            let prior = &self.decoder.reach[from];
            let mut best = f32::INFINITY;
            let mut cursor = 0usize;
            let mut row_min = f32::INFINITY;
            for &at in &self.decoder.reach[to] {
                while cursor < prior.len() && prior[cursor] < at {
                    let index = prior[cursor];
                    if costs[index].is_finite() {
                        best = best.min(costs[index] - line[index]);
                    }
                    cursor += 1;
                }
                if best.is_finite() {
                    let val = best + line[at - 1] + align[at] + LETTER_COST;
                    next[at] = val;
                    if val < row_min {
                        row_min = val;
                    }
                } else {
                    next[at] = f32::INFINITY;
                }
            }
            if !row_min.is_finite() {
                return BoundedTightScore::OutOfReach;
            }
            let remaining = len - 2 - step_idx;
            if allow_early_prune
                && remaining > 0
                && row_min
                    + (remaining as f32) * LETTER_COST
                    + rem_align_lb[step_idx + 1]
                    + last_align_end
                    + extra_cost
                    >= max_cost + 1e-4
            {
                return BoundedTightScore::AboveBound;
            }
            std::mem::swap(&mut costs, &mut next);
            from = to;
        }
        let score = costs[count - 1];
        if !score.is_finite() {
            return BoundedTightScore::OutOfReach;
        }
        let total = score + extra_cost;
        if allow_early_prune && total >= max_cost {
            BoundedTightScore::AboveBound
        } else {
            BoundedTightScore::Within(total)
        }
    }
}

/// 严格位置通道有界计算结果。
enum BoundedTightScore {
    OutOfReach,
    AboveBound,
    Within(f32),
}
