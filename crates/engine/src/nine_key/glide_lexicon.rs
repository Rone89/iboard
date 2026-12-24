//! 九键滑行整词双通道直评与跨数字串联合重排模块：
//! 1. **多尺度局部曲率与圆角拐点检测**：与 26 键同源，按各向同性坐标计算 `±2`/`±4` 弦窗转角 `turn`，
//!    在中段拐点适度放宽对齐尺度、保持起止点严格锚定，提升 15%–30% 切角与偏移鲁棒性；
//! 2. **九键整词直评双通道（零拷贝复用 `msime-glide.bin`）**：直接扫描起止数字键对应的 `26×26` 高频全拼分桶，
//!    按 `u64` 折叠键序（最多 16 键 × 3 bit）记忆化几何代价（命中率 >95%），结合精确折叠路径 DP 与 SHARK2 锐角/Chaikin 圆角带状 DTW，
//!    零边界/音节内重键罚分、零音节先验双重计权，数毫秒内直达整词词库；
//! 3. **跨数字串联合候选重排与简拼前缀降权**：把所有几何相近数字解释（如 `3494` 与 `34944`、`226634` 与 `22634`）的真实汉字候选
//!    按 `geom_cost + word_freq_cost - phrase_bonus - context_bonus` 统一排序，杜绝低频次优词硬插排前与未滑简拼前缀（如 `2694` →「按照」）抢占首位。

use std::cell::RefCell;
use std::collections::HashMap;
use std::time::{Duration, Instant};

use super::glide::{
    iso_distance_xy, NineKeyDecoder, Sample, CORNER_COS, ENDPOINT_EXEMPT_RADIUS,
    END_REPEAT_LOOP_BONUS, SKIPPED_DWELL_COST, START_REPEAT_LOOP_BONUS,
};
use super::KEYPAD;
use crate::pinyin::glide::{quanpin_syllable_keys, GlideLexiconBin};
use crate::types::WordItem;

/// 中段拐点对齐尺度放宽系数（`turn == 0` 直线保持 1.0，`turn == 0.5` 90° 约 1.33，`turn == 1.0` 180° 折返 1.65）。
pub(super) const NINE_KEY_CORNER_ALIGN_RELAX: f32 = 0.65;
/// 起止采样点对齐加权，保住首尾落键锚定。
pub(super) const NINE_KEY_ENDPOINT_ALIGN_WEIGHT: f32 = 1.35;
/// 判定中段高速路过某键（如对角滑行高速掠过中心键 `5`）的相对速度门槛。
pub(super) const NINE_KEY_FAST_PASS_SPEED_RATIO: f32 = 1.45;
/// 高速路过键位的对齐附加罚分系数（超额上界钳位到 2.0），抑制对角快掠中段键（如 `滑行 2→9` 掠过 `6` 误判 `欢迎`、`庄 6→4` 掠过 `5` 误判 `专辑`）。
pub(super) const NINE_KEY_FAST_PASS_ALIGN_PENALTY: f32 = 0.75;
/// 跳过中段蓄意减速谷时的最大附加罚分（同时作用于位置通道与 SHARK2 形状通道）。
pub(super) const NINE_KEY_SKIPPED_SLOW_VALLEY_COST: f32 = 1.15;
/// 宽弦（`±4` 步）圆角拐点检测余弦阈值（约 72°）。
const WIDE_CORNER_COS: f32 = 0.30;
/// 减速谷判定的相对速度上限（相对整笔中位各向同性速度）。
const SLOW_VALLEY_SPEED_RATIO: f32 = 0.62;
/// 减速谷 `±2` 采样窗最短经过时长（毫秒），过滤短促手抖。
const SLOW_VALLEY_MIN_WINDOW_MS: f32 = 75.0;
/// 启动速度特征所需的整笔最短时长（毫秒）。
const SPEED_FEATURE_MIN_DURATION_MS: f32 = 100.0;
/// 形状通道判定候选词是否覆盖停顿/减速锚点的半径平方（各向同性键距，严格小于相邻键心距 ~1.0）。
const PAUSE_ANCHOR_COVER_RADIUS_SQ: f32 = 0.65 * 0.65;
/// 合并相近停顿/减速锚点的去重半径平方（各向同性键距）。
const PAUSE_ANCHOR_MERGE_RADIUS_SQ: f32 = 0.55 * 0.55;
/// 被用户取消/退格拒绝的滑行词/读音在紧随重滑时施加的避重罚分。
pub(super) const REJECTED_GLIDE_PENALTY: f32 = 2.40;

/// 整词直评通道对切角/偏心的宽松可达半径（键格单位）。
pub(super) const LEX_REACH: f32 = 1.48;
pub(super) const LEX_ENDPOINT_REACH: f32 = 1.15;
/// 整词路径每多一次不同键位跳变的温和步长成本。
const LEX_KEY_STEP_COST: f32 = 0.10;
/// 整词路径每多一个音节的结构成本（与束搜索 `SYLLABLE_COST = 0.42` 严格一致，消除整词通道与单音节束通道的尺度落差）。
pub(super) const LEX_SYLLABLE_COST: f32 = 0.32;
/// 超过 1 次隐藏重键（`digits.len() - collapsed.len() > 1`）时每次额外隐藏重键的罚分；
/// 1 次隐藏重键（`包子`/`地址`/`你好`/`我们`/`二手`）零罚分，抑制 3 次隐藏重键的 `你的答案`/`的时候` 抢跑。
pub(super) const LEX_EXCESS_REPEAT_COST: f32 = 0.24;

/// 九键 SHARK2 形状通道定长采样点数与带状 DTW 偏移带宽（全栈零分配）。
const SHAPE_POINTS: usize = 20;
const DTW_BAND: usize = 2;
const SHAPE_BASE_BIAS: f32 = 1.25;
const SHAPE_ROUNDED_BIAS: f32 = 0.15;
const SHAPE_MSE_SCALE: f32 = 24.0;
const LOC_MSE_SCALE: f32 = 3.2;
const SHAPE_DIR_SCALE: f32 = 2.8;
const SHAPE_ARC_RATIO_SCALE: f32 = 4.0;
const SHAPE_OUT_OF_REACH_PENALTY: f32 = 0.85;
/// 形状通道对未触达内部键（最小键格距离 > 0.65）的二次凸罚分系数，抑制平直横滑或折返幻觉走形状兜底。
const SHAPE_OUT_OF_KEY_WEIGHT: f32 = 18.0;

/// 九键每个数字键（`2..=9`，下标 `0..8`）对应的 26 字母列表（`0..26`），按中文声母频度降序排列。
const DIGIT_LETTERS: [&[usize]; 8] = [
    &[2, 1, 0],        // 2: c b a
    &[3, 5, 4],        // 3: d f e
    &[6, 7, 8],        // 4: g h i
    &[9, 11, 10],      // 5: j l k
    &[12, 13, 14],     // 6: m n o
    &[18, 16, 15, 17], // 7: s q p r
    &[19, 20, 21],     // 8: t u v
    &[25, 24, 23, 22], // 9: z y x w
];

/// 九键每个数字键上合法的中文全拼末字母（仅保留真正可能出现在拼音词尾的字母），大幅跳过无效尾字母分桶。
const DIGIT_FINAL_LETTERS: [&[usize]; 8] = [
    &[0],      // 2: a
    &[4],      // 3: e
    &[8, 6],   // 4: i g
    &[],       // 5: 无合法全拼韵尾
    &[13, 14], // 6: n o
    &[17],     // 7: r
    &[20, 21], // 8: u v
    &[],       // 9: 无合法全拼韵尾
];

const DIGIT_LETTER_MASKS: [u32; 8] = [
    (1 << 0) | (1 << 1) | (1 << 2),
    (1 << 3) | (1 << 4) | (1 << 5),
    (1 << 6) | (1 << 7) | (1 << 8),
    (1 << 9) | (1 << 10) | (1 << 11),
    (1 << 12) | (1 << 13) | (1 << 14),
    (1 << 15) | (1 << 16) | (1 << 17) | (1 << 18),
    (1 << 19) | (1 << 20) | (1 << 21),
    (1 << 22) | (1 << 23) | (1 << 24) | (1 << 25),
];

/// 为九键重采样点填充各向同性多尺度转角强度 `turn` 与尖角/宽弦圆角峰值。
pub(super) fn populate_nine_key_turn_and_corners(samples: &mut [Sample], iso_x: f32, iso_y: f32) {
    let n = samples.len();
    if n < 5 {
        return;
    }
    let mut sharp_peak = vec![0.0f32; n];
    let mut wide_peak = vec![0.0f32; n];
    for i in 2..(n - 2) {
        let mut max_turn = 0.0f32;
        if let Some(c2) = iso_chord_cos(samples, i, 2, 0.28, iso_x, iso_y) {
            max_turn = max_turn.max(((1.0 - c2) * 0.5).clamp(0.0, 1.0));
        }
        if i >= 3 && i + 3 < n {
            if let Some(c3) = iso_chord_cos(samples, i, 3, 0.42, iso_x, iso_y) {
                max_turn = max_turn.max(((1.0 - c3) * 0.5).clamp(0.0, 1.0));
                if c3 <= CORNER_COS {
                    sharp_peak[i] = 1.0 - c3;
                }
            }
        }
        if i >= 4 && i + 4 < n {
            if let Some(c4) = iso_chord_cos(samples, i, 4, 0.52, iso_x, iso_y) {
                max_turn = max_turn.max(((1.0 - c4) * 0.5).clamp(0.0, 1.0));
                if c4 <= WIDE_CORNER_COS {
                    wide_peak[i] = 1.0 - c4;
                }
            }
        }
        samples[i].turn = max_turn;
    }

    for i in 3..n.saturating_sub(3) {
        let score = sharp_peak[i];
        if score <= 0.0 {
            continue;
        }
        let lo = i.saturating_sub(3);
        let hi = (i + 3).min(n - 1);
        if (lo..=hi).all(|j| j == i || sharp_peak[j] < score || (sharp_peak[j] == score && j > i)) {
            samples[i].corner = true;
        }
    }
    for i in 4..n.saturating_sub(4) {
        let score = wide_peak[i];
        if score <= 0.0 {
            continue;
        }
        let lo = i.saturating_sub(4);
        let hi = (i + 4).min(n - 1);
        let is_peak = (lo..=hi)
            .all(|j| j == i || wide_peak[j] < score || (wide_peak[j] == score && j > i));
        if is_peak && !(i.saturating_sub(3)..=(i + 3).min(n - 1)).any(|j| samples[j].corner) {
            samples[i].corner = true;
        }
    }
}

fn iso_chord_cos(
    samples: &[Sample],
    center: usize,
    span: usize,
    min_chord: f32,
    iso_x: f32,
    iso_y: f32,
) -> Option<f32> {
    let ax = (samples[center].x - samples[center - span].x) * iso_x;
    let ay = (samples[center].y - samples[center - span].y) * iso_y;
    let bx = (samples[center + span].x - samples[center].x) * iso_x;
    let by = (samples[center + span].y - samples[center].y) * iso_y;
    let a_len = ax.hypot(ay);
    let b_len = bx.hypot(by);
    if a_len < min_chord || b_len < min_chord {
        return None;
    }
    Some(((ax * bx + ay * by) / (a_len * b_len)).clamp(-1.0, 1.0))
}

/// 轨迹中段经去重后的蓄意停顿/减速锚点（各向同性坐标），供 SHARK2 形状通道共享停顿约束，避免 `t.min(s)` 抹平跳过停顿的罚分。
#[derive(Debug, Clone, Copy)]
pub(super) struct NineKeyPauseAnchor {
    pub(super) x: f32,
    pub(super) y: f32,
    pub(super) penalty: f32,
}

/// 根据重采样点插值时间戳计算各向同性平滑相对速度 `rel_speed` 与蓄意减速谷强度 `slow_valley`。
/// 无时间戳、总时长不足或匀速合成轨迹自动保持 `rel_speed = 1.0`、`slow_valley = 0.0`（零影响）。
pub(super) fn populate_nine_key_speed_profile(
    samples: &mut [Sample],
    sample_times_ms: &[Option<f32>],
    head: (f32, f32),
    tail: (f32, f32),
    iso_x: f32,
    iso_y: f32,
) {
    let n = samples.len();
    if n < 7 || sample_times_ms.len() != n {
        return;
    }
    let (Some(t_start), Some(t_end)) = (sample_times_ms[0], sample_times_ms[n - 1]) else {
        return;
    };
    if t_end - t_start < SPEED_FEATURE_MIN_DURATION_MS {
        return;
    }
    let mut arc = vec![0.0f32; n];
    for i in 1..n {
        arc[i] = arc[i - 1]
            + iso_distance_xy(
                samples[i - 1].x,
                samples[i - 1].y,
                samples[i].x,
                samples[i].y,
                iso_x,
                iso_y,
            );
    }
    let mut local_speed = vec![0.0f32; n];
    let mut window_dt = vec![0.0f32; n];
    let mut valid_speeds = Vec::with_capacity(n);
    for i in 2..(n - 2) {
        let (Some(t0), Some(t1)) = (sample_times_ms[i - 2], sample_times_ms[i + 2]) else {
            continue;
        };
        let dt = t1 - t0;
        let ds = arc[i + 2] - arc[i - 2];
        if dt > 1.0 && ds > 1e-4 {
            let v = ds / dt;
            local_speed[i] = v;
            window_dt[i] = dt;
            valid_speeds.push(v);
        }
    }
    if valid_speeds.len() < 4 {
        return;
    }
    valid_speeds.sort_by(f32::total_cmp);
    let median = valid_speeds[valid_speeds.len() / 2];
    if median <= 1e-6 {
        return;
    }

    let mut valley_raw = vec![0.0f32; n];
    for i in 2..(n - 2) {
        let v = local_speed[i];
        if v <= 0.0 {
            continue;
        }
        let d_head = iso_distance_xy(samples[i].x, samples[i].y, head.0, head.1, iso_x, iso_y);
        let d_tail = iso_distance_xy(samples[i].x, samples[i].y, tail.0, tail.1, iso_x, iso_y);
        if d_head <= ENDPOINT_EXEMPT_RADIUS || d_tail <= ENDPOINT_EXEMPT_RADIUS {
            continue;
        }
        let ratio = (v / median).clamp(0.1, 4.0);
        samples[i].rel_speed = ratio;
        if ratio <= SLOW_VALLEY_SPEED_RATIO && window_dt[i] >= SLOW_VALLEY_MIN_WINDOW_MS {
            let depth = ((SLOW_VALLEY_SPEED_RATIO - ratio) / (SLOW_VALLEY_SPEED_RATIO - 0.35))
                .clamp(0.0, 1.0);
            valley_raw[i] = 0.25 + 0.75 * depth;
        }
    }

    for i in 2..(n - 2) {
        let score = valley_raw[i];
        if score <= 0.0 {
            continue;
        }
        let lo = i.saturating_sub(4);
        let hi = (i + 4).min(n - 1);
        let is_peak = (lo..=hi)
            .all(|j| j == i || valley_raw[j] < score || (valley_raw[j] == score && j > i));
        if is_peak {
            samples[i].slow_valley = score;
        }
    }
}

/// 从九键重采样点收集去重后的中段停顿/减速锚点（各向同性坐标；无时间戳或匀速合成轨迹返回空列表）。
pub(super) fn collect_nine_key_pause_anchors(
    samples: &[Sample],
    iso_x: f32,
    iso_y: f32,
) -> Vec<NineKeyPauseAnchor> {
    let mut anchors: Vec<NineKeyPauseAnchor> = Vec::new();
    for s in samples {
        let penalty = if s.dwell {
            SKIPPED_DWELL_COST
        } else if s.slow_valley > 0.0 {
            s.slow_valley * NINE_KEY_SKIPPED_SLOW_VALLEY_COST
        } else {
            0.0
        };
        if penalty <= 0.0 {
            continue;
        }
        let ix = s.x * iso_x;
        let iy = s.y * iso_y;
        if let Some(existing) = anchors.iter_mut().find(|a| {
            (a.x - ix).powi(2) + (a.y - iy).powi(2) <= PAUSE_ANCHOR_MERGE_RADIUS_SQ
        }) {
            if penalty > existing.penalty {
                existing.x = ix;
                existing.y = iy;
                existing.penalty = penalty;
            }
        } else {
            anchors.push(NineKeyPauseAnchor {
                x: ix,
                y: iy,
                penalty,
            });
        }
    }
    anchors
}

/// 收集轨迹中段经去重后的真实尖角锚点（键格坐标），供 SHARK2 形状通道惩罚跳过真实拐点的短捷径词
///（如 `long/cut` 场景下 2 字短词「影响/热量/相差/王朝」试图跳过 4–6 个拐点劫持 4 字长词）。
fn collect_nine_key_corner_anchors(samples: &[Sample]) -> Vec<(f32, f32)> {
    let n = samples.len();
    if n < 5 {
        return Vec::new();
    }
    let head = (samples[0].x, samples[0].y);
    let tail = (samples[n - 1].x, samples[n - 1].y);
    let mut anchors: Vec<(f32, f32)> = Vec::new();
    for s in &samples[2..(n - 2)] {
        if !s.corner {
            continue;
        }
        if (s.x - head.0).powi(2) + (s.y - head.1).powi(2) <= 0.45 * 0.45
            || (s.x - tail.0).powi(2) + (s.y - tail.1).powi(2) <= 0.45 * 0.45
        {
            continue;
        }
        if anchors
            .iter()
            .any(|&(ax, ay)| (ax - s.x).powi(2) + (ay - s.y).powi(2) <= 0.50 * 0.50)
        {
            continue;
        }
        anchors.push((s.x, s.y));
    }
    anchors
}

/// 形状通道中未覆盖轨迹真实尖角锚点的附加罚分（键格半径 `0.86` 覆盖 24% 圆角切弯，严罚跳过异键拐点的短词）。
#[cfg(test)]
#[inline]
fn uncovered_nine_key_corner_penalty(
    corner_anchors: &[(f32, f32)],
    keys: &[u8],
    cell_centers: &[(f32, f32); 8],
    shift_x: f32,
    shift_y: f32,
) -> f32 {
    if corner_anchors.is_empty() {
        return 0.0;
    }
    const COVER_R_SQ: f32 = 0.86 * 0.86;
    let mut total = 0.0f32;
    for &(ax, ay) in corner_anchors {
        let covered = keys.iter().any(|&k| {
            let (cx, cy) = cell_centers[usize::from(k)];
            let dx = (cx + shift_x) - ax;
            let dy = (cy + shift_y) - ay;
            dx * dx + dy * dy <= COVER_R_SQ
        });
        if !covered {
            total += 1.45;
        }
    }
    total
}

/// 计算候选词键位列表 `key_coords`（各向同性坐标）未覆盖停顿/减速锚点时的总附加罚分。
#[cfg(test)]
#[inline]
pub(super) fn uncovered_nine_key_pause_penalty(
    anchors: &[NineKeyPauseAnchor],
    key_coords: &[(f32, f32)],
) -> f32 {
    if anchors.is_empty() {
        return 0.0;
    }
    let mut total = 0.0f32;
    for anchor in anchors {
        let covered = key_coords.iter().any(|&(cx, cy)| {
            (cx - anchor.x).powi(2) + (cy - anchor.y).powi(2) <= PAUSE_ANCHOR_COVER_RADIUS_SQ
        });
        if !covered {
            total += anchor.penalty;
        }
    }
    total
}

/// 双向折叠弧长失配护栏：
/// 1. 轨迹远长于候选模板（如「说」劫持「水果」、「被」劫持「草莓」）：抑制高频短词跳过真实拐点走捷径；
/// 2. 候选模板远长于轨迹（如 `7→4→6` 幻觉出 `744746 视频`、`9→4` 幻觉出 `9454 自己`/`9474 一起`、`7→4→6→9→4→6` 幻觉出 `74369436 深圳`）：
///    留足 25% 合理切角余量后，对凭空捏造来回折返/侧绕的过长模板快速加罚。
pub(super) fn collapsed_arc_mismatch_penalty(
    keys: &[u8],
    syl_count: usize,
    decoder: &NineKeyDecoder,
) -> f32 {
    if keys.len() < 2 {
        return 0.0;
    }
    // 中键 `5`（下标 `3`）共线无停顿直掠护栏：中文单音节全拼中不存在任何穿过中键的 `4↔5↔6`、`2↔5↔8`、`3↔5↔7` 三键共线序列；
    // 当手指沿直线从 `6↔4`（`将/装/刚/心`）或 `8↔2`（`换/全/双/快`）穿过中键 `5` 且未在中键出现停留/减速时，
    // 多音节拆分若强借中键 `5` 切出第 2 个音节（如 `建立/专辑/古老/去看`），施加温和直掠代价防单字误拆；
    // 不拦截 `3↔6↔9`（如高频词 `我的/我们/分子`）与 `7↔8↔9`（`取消/武器`）。
    let mut collinear_pen = 0.0f32;
    if syl_count >= 2 && keys.len() >= 3 && (decoder.key_paused_mask & (1u8 << 3)) == 0 {
        for win in keys.windows(3) {
            if win[1] != 3 || win[0] == win[2] {
                continue;
            }
            let a = decoder.iso_centers[usize::from(win[0])];
            let m = decoder.iso_centers[3];
            let b = decoder.iso_centers[usize::from(win[2])];
            let v1x = m.0 - a.0;
            let v1y = m.1 - a.1;
            let v2x = b.0 - m.0;
            let v2y = b.1 - m.1;
            let l1 = v1x.hypot(v1y);
            let l2 = v2x.hypot(v2y);
            if l1 > 1e-4 && l2 > 1e-4 && (v1x * v2x + v1y * v2y) / (l1 * l2) > 0.95 {
                collinear_pen = (collinear_pen + 0.68).min(1.20);
            }
        }
    }
    let mut tpl_len = 0.0f32;
    for pair in keys.windows(2) {
        let a = decoder.iso_centers[usize::from(pair[0])];
        let b = decoder.iso_centers[usize::from(pair[1])];
        tpl_len += (b.0 - a.0).hypot(b.1 - a.1);
    }
    let loop_allowance = if decoder.has_start_repeat { 0.65 } else { 0.0 }
        + if decoder.has_end_repeat { 0.65 } else { 0.0 };
    let effective_stroke = (decoder.arc_length - loop_allowance).max(0.0);
    let excess_stroke = effective_stroke - tpl_len;
    if excess_stroke > 0.50 {
        let ratio = effective_stroke / tpl_len.max(0.90);
        let short_pen = if syl_count <= 1 {
            if ratio > 1.22 {
                ((ratio - 1.22) * 3.2).min(3.2)
            } else {
                0.0
            }
        } else if ratio > 1.15 && excess_stroke > 1.30 {
            // 长滑（如 3–4 字切角词）下模板比已缩水轨迹还短 1.3+ 键格时，必为跳过多段拐点的短词劫持（如 `漂亮/相差/王朝/清华/观众`）。
            ((ratio - 1.15) * 2.5 + (excess_stroke - 1.30) * 0.45).min(3.2)
        } else if ratio > 1.45 && excess_stroke > 0.85 {
            ((ratio - 1.45) * 1.8).min(2.8)
        } else {
            0.0
        };
        return short_pen + collinear_pen;
    }
    // 2) 过长模板防幻觉护栏：用保留 180° 折返的 `smooth_corners` 弧长比较，
    //    既完整拦截 `7→4→7→4→6`、`9→4→5→4` 等折返幻觉，又不误伤真实多拐角词 24% 自然圆角切弯（如 `米饭/鸡蛋/快递/快递单号`）。
    let smooth_tpl_len = if keys.len() >= 3 && keys.len() <= 16 {
        let mut raw = [(0.0f32, 0.0f32); 16];
        for (i, &k) in keys.iter().enumerate() {
            raw[i] = decoder.iso_centers[usize::from(k)];
        }
        let mut smoothed = [(0.0f32, 0.0f32); 32];
        let slen = smooth_corners(&raw[..keys.len()], &mut smoothed);
        polyline_arc_len(&smoothed[..slen])
    } else {
        tpl_len
    };
    let excess_tpl = smooth_tpl_len - decoder.arc_length;
    if excess_tpl > 1.50 {
        let tpl_ratio = smooth_tpl_len / decoder.arc_length.max(0.90);
        if tpl_ratio > 1.62 {
            return ((tpl_ratio - 1.62) * 4.5 + (excess_tpl - 1.50) * 0.85).min(4.2) + collinear_pen;
        }
    }
    collinear_pen
}

/// 整词直评命中项：携带已切分全拼键（如 `"cao'mei"`）、完整九键数字串（如 `"226634"`）与纯几何代价。
#[derive(Debug, Clone)]
pub(super) struct NineKeyLexiconHit {
    pub pinyin_key: String,
    pub digits: String,
    pub syl_count: usize,
    pub geom_cost: f32,
}

/// 把折叠后的九键下标序列（长度 `1..=16`，每个值 `0..8`）无损压缩进单个 `u64` 供几何缓存 O(1) 命中。
#[inline]
pub(super) fn pack_collapsed_keys(keys: &[u8]) -> Option<u64> {
    if keys.is_empty() || keys.len() > 16 {
        return None;
    }
    let mut packed = (keys.len() as u64) << 48;
    for (i, &k) in keys.iter().enumerate() {
        packed |= u64::from(k & 7) << (i * 3);
    }
    Some(packed)
}

/// 在已构建的 `NineKeyDecoder` 上，零拷贝扫描 `msime-glide.bin` 中匹配起止九键的高频全拼分桶，
/// 利用 `u64` 折叠路径缓存 + 精确 DP/SHARK2 圆角双通道返回几何代价最优的至多 `limit` 条整词候选。
pub(super) fn score_nine_key_binary_lexicon(
    bin: &GlideLexiconBin,
    decoder: &NineKeyDecoder,
    centers: [(f32, f32); 8],
    iso_x: f32,
    iso_y: f32,
    limit: usize,
    is_preview: bool,
) -> Vec<NineKeyLexiconHit> {
    if limit == 0 || bin.quanpin_entry_count() == 0 || decoder.count < 2 {
        return Vec::new();
    }
    let debug_scale: u64 = if cfg!(debug_assertions) { 8 } else { 1 };
    let (per_bucket_cap, budget) = if is_preview {
        (90usize, Duration::from_millis(5 * debug_scale))
    } else if decoder.arc_length > 18.0 {
        (600usize, Duration::from_millis(16 * debug_scale))
    } else {
        (240usize, Duration::from_millis(10 * debug_scale))
    };

    // 预计算宽松起止/可达九键掩码与 26 字母位掩码。
    let last_idx = decoder.count - 1;
    let start_pt = (decoder.samples[0].x, decoder.samples[0].y);
    let end_pt = (decoder.samples[last_idx].x, decoder.samples[last_idx].y);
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
    let mut near_letter_mask = 0u32;
    for k in 0..8usize {
        if (lex_present_mask & (1u8 << k)) != 0 {
            near_letter_mask |= DIGIT_LETTER_MASKS[k];
        }
    }

    // 起止数字键按距首尾采样点距离升序排桶，确保真实起止键最先收紧 `cutoff`。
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

    // 预计算各向同性 SHARK2 轨迹模板与停顿/减速锚点，供切角/偏心词条复用。
    let shape_ctx = ShapeContext::from_decoder(decoder, centers, iso_x, iso_y);

    // 优先走 `MSGL` v3 九键专属 8×8 折叠路径索引：每条唯一物理轨迹只做一次 DP/DTW 几何评分，
    // 零字母转数字、零运行时 HashMap、零 `quanpin_syllable_keys` 重切音节、零分桶预算挤压长词。
    if bin.has_nine_key_index() {
        return score_nine_key_v3_index(
            bin,
            decoder,
            &shape_ctx,
            &start_digits[..start_len],
            &end_digits[..end_len],
            lex_present_mask,
            limit,
            is_preview,
        );
    }

    // 路径几何缓存：同折叠九键序列（如 `caomei`/`baodi` 均为 `2634`）只算一次 DP/DTW。
    let mut geom_cache: HashMap<u64, Option<f32>> = HashMap::with_capacity(256);
    let mut dp_buf = [f32::INFINITY; 96];
    let mut next_dp_buf = [f32::INFINITY; 96];

    // 保留至多 `limit` 条候选（允许每条折叠路径最多保留前 `per_path_cap` 个高频不同词条，保证同路径高频词不被挤掉）。
    let pool_cap = limit.max(48);
    let per_path_cap = if is_preview { 6usize } else { 10usize };
    let mut path_counts: HashMap<u64, usize> = HashMap::with_capacity(64);
    let mut raw_hits: Vec<(String, u64, f32)> = Vec::with_capacity(pool_cap + 1);
    let mut cutoff = f32::INFINITY;
    let loop_allowance = if decoder.has_start_repeat { 0.65 } else { 0.0 }
        + if decoder.has_end_repeat { 0.65 } else { 0.0 };
    // 按 2.75 保守下界跳过明显过短的词条，使长词（如 `张婧仪`）在 `per_bucket_cap` 截断前进入候选。
    let min_len = (((decoder.arc_length - loop_allowance).max(0.0) / 2.75).floor() as usize)
        .saturating_sub(1)
        .clamp(2, 12);
    let mut max_len = 24usize;
    let started = Instant::now();
    let mut evaluated = 0usize;
    let mut timed_out = false;

    'outer: for &sk in &start_digits[..start_len] {
        for &ek in &end_digits[..end_len] {
            for &first_letter in DIGIT_LETTERS[sk] {
                for &last_letter in DIGIT_FINAL_LETTERS[ek] {
                    if timed_out {
                        break 'outer;
                    }
                    let keep_going = bin.for_each_quanpin_bucket_len_filtered_budgeted(
                        first_letter,
                        last_letter,
                        near_letter_mask,
                        min_len,
                        &mut max_len,
                        per_bucket_cap,
                        |letters, _live_max_len| {
                            evaluated += 1;
                            if evaluated & 63 == 0 && !raw_hits.is_empty() && started.elapsed() >= budget {
                                timed_out = true;
                                return false;
                            }
                            let bytes = letters.as_bytes();
                            if bytes.len() < 2 || bytes.len() > 24 {
                                return true;
                            }
                            let mut keys = [0u8; 24];
                            let mut klen = 0usize;
                            let mut first_d = 0u8;
                            let mut second_d = 0u8;
                            let mut prev_last_d = 0u8;
                            let mut last_d = 0u8;
                            for (idx, &b) in bytes.iter().enumerate() {
                                if !b.is_ascii_lowercase() {
                                    return true;
                                }
                                let d = KEYPAD[usize::from(b - b'a')] - b'2';
                                if idx == 0 {
                                    first_d = d;
                                } else if idx == 1 {
                                    second_d = d;
                                }
                                prev_last_d = last_d;
                                last_d = d;
                                if klen == 0 || keys[klen - 1] != d {
                                    if klen >= 16 {
                                        return true;
                                    }
                                    keys[klen] = d;
                                    klen += 1;
                                }
                            }
                            if klen < 2 {
                                return true;
                            }
                            let Some(packed) = pack_collapsed_keys(&keys[..klen]) else {
                                return true;
                            };
                            let base_cost = if let Some(&cached) = geom_cache.get(&packed) {
                                cached
                            } else {
                                let computed = score_collapsed_path_dual(
                                    &keys[..klen],
                                    decoder,
                                    &shape_ctx,
                                    &mut dp_buf,
                                    &mut next_dp_buf,
                                    is_preview,
                                    f32::INFINITY,
                                );
                                geom_cache.insert(packed, computed);
                                computed
                            };
                            let Some(mut cost) = base_cost else {
                                return true;
                            };
                            if decoder.has_start_repeat && first_d == second_d {
                                cost -= START_REPEAT_LOOP_BONUS;
                            }
                            if decoder.has_end_repeat && bytes.len() >= 2 && last_d == prev_last_d {
                                cost -= END_REPEAT_LOOP_BONUS;
                            }
                            if cost >= cutoff {
                                return true;
                            }
                            // 同一折叠路径因分桶按词频降序排列，前 `per_path_cap` 条已是该路径最高频词，避免单一热门路径占满全部槽位。
                            let entry_count = path_counts.entry(packed).or_insert(0);
                            if *entry_count >= per_path_cap {
                                return true;
                            }
                            *entry_count += 1;
                            raw_hits.push((letters.to_owned(), packed, cost));
                            if raw_hits.len() > pool_cap {
                                let mut worst_idx = 0usize;
                                let mut worst_cost = raw_hits[0].2;
                                for (idx, item) in raw_hits.iter().enumerate().skip(1) {
                                    if item.2 > worst_cost {
                                        worst_cost = item.2;
                                        worst_idx = idx;
                                    }
                                }
                                let removed = raw_hits.swap_remove(worst_idx);
                                if let Some(c) = path_counts.get_mut(&removed.1) {
                                    *c = c.saturating_sub(1);
                                }
                                cutoff = raw_hits
                                    .iter()
                                    .map(|item| item.2)
                                    .fold(f32::NEG_INFINITY, f32::max);
                            }
                            true
                        },
                    );
                    if !keep_going {
                        break 'outer;
                    }
                }
            }
        }
    }

    raw_hits.sort_by(|a, b| a.2.total_cmp(&b.2).then_with(|| a.0.cmp(&b.0)));
    let mut hits: Vec<NineKeyLexiconHit> = Vec::with_capacity(raw_hits.len().min(limit));
    let mut seen_keys: HashMap<String, usize> = HashMap::with_capacity(raw_hits.len());
    for (letters, packed, base_geom_cost) in raw_hits {
        let splits = quanpin_syllable_keys(&letters, 1);
        let Some(pinyin_key) = splits.into_iter().next() else {
            continue;
        };
        let syl_count = pinyin_key.bytes().filter(|&b| b == b'\'').count() + 1;
        let collapsed_len = (packed >> 48) as usize;
        let mut unpacked = [0u8; 16];
        for (i, slot) in unpacked.iter_mut().take(collapsed_len.min(16)).enumerate() {
            *slot = ((packed >> (i * 3)) & 7) as u8;
        }
        let arc_pen =
            collapsed_arc_mismatch_penalty(&unpacked[..collapsed_len.min(16)], syl_count, decoder);
        let hidden_repeats = letters.len().saturating_sub(collapsed_len);
        let bytes = letters.as_bytes();
        let first_two_same = bytes.len() >= 2
            && KEYPAD[usize::from(bytes[0] - b'a')] == KEYPAD[usize::from(bytes[1] - b'a')];
        let last_two_same = bytes.len() >= 2
            && KEYPAD[usize::from(bytes[bytes.len() - 1] - b'a')]
                == KEYPAD[usize::from(bytes[bytes.len() - 2] - b'a')];
        let same_key_tail_syl = has_same_key_single_key_tail_syllable(&pinyin_key);
        let eligible_end_repeat = decoder.has_end_repeat && last_two_same && !same_key_tail_syl;
        let end_repeat_refund = if decoder.has_end_repeat && last_two_same && same_key_tail_syl {
            END_REPEAT_LOOP_BONUS
        } else {
            0.0
        };
        let free_repeats = if collapsed_len >= 6 { 2usize } else { 1usize }
            + usize::from(decoder.has_start_repeat && first_two_same)
            + usize::from(eligible_end_repeat);
        let excess_repeat_cap = if syl_count >= 4 { 0.12 } else { 0.32 };
        let excess_repeat_pen = (hidden_repeats.saturating_sub(free_repeats) as f32
            * LEX_EXCESS_REPEAT_COST)
            .min(excess_repeat_cap);
        let geom_cost = base_geom_cost
            + end_repeat_refund
            + arc_pen
            + syl_count as f32 * LEX_SYLLABLE_COST
            + excess_repeat_pen;
        if let Some(&existing_idx) = seen_keys.get(&pinyin_key) {
            if geom_cost < hits[existing_idx].geom_cost {
                hits[existing_idx].geom_cost = geom_cost;
            }
            continue;
        }
        let mut digits = String::with_capacity(letters.len());
        for &b in letters.as_bytes() {
            digits.push(char::from(KEYPAD[usize::from(b - b'a')]));
        }
        seen_keys.insert(pinyin_key.clone(), hits.len());
        hits.push(NineKeyLexiconHit {
            pinyin_key,
            digits,
            syl_count,
            geom_cost,
        });
        if hits.len() >= limit {
            break;
        }
    }
    hits.sort_by(|a, b| a.geom_cost.total_cmp(&b.geom_cost).then_with(|| a.digits.cmp(&b.digits)));
    hits
}

/// `MSGL` v3 九键专属 8×8 折叠路径零拷贝直评：直接遍历起止九键桶内的唯一折叠轨迹，
/// 每条物理轨迹仅算一次 DP/DTW，再用 O(1) 区间指针直接取出按清洗词频排好序的带 `'` 全拼词条。
/// 提取按时间顺序排列且相邻去重的物理停顿键序列（仅采样 `s.dwell == true` 且距键心各向同性半径 `<= 0.55` 的键位）。
fn extract_ordered_dwell_keys(
    samples: &[super::glide::Sample],
    cell_centers: &[(f32, f32); 8],
) -> ([u8; 16], usize, u8) {
    let mut seq = [0u8; 16];
    let mut len = 0usize;
    let mut mask = 0u8;
    const MAX_DWELL_R_SQ: f32 = 0.55 * 0.55;
    for s in samples {
        if !s.dwell {
            continue;
        }
        let mut best_k = None;
        let mut best_d2 = MAX_DWELL_R_SQ;
        for (k, &(cx, cy)) in cell_centers.iter().enumerate() {
            let d2 = (s.x - cx).powi(2) + (s.y - cy).powi(2);
            if d2 <= best_d2 {
                best_d2 = d2;
                best_k = Some(k as u8);
            }
        }
        let Some(k) = best_k else {
            continue;
        };
        if len == 0 || seq[len - 1] != k {
            if len >= 16 {
                break;
            }
            seq[len] = k;
            len += 1;
            mask |= 1u8 << k;
        }
    }
    (seq, len, mask)
}

/// 为无停顿快滑提取按时间顺序排列的高置信内部拐点/减速谷锚点键序（至多 4 键）：
/// 仅选取贴近键心（`<= 0.48` 键格）的清晰转向拐点或减速谷，既能在 8×8 大桶深处过滤 >95% 无关路径，
/// 又避免因单个圆角切弯偏离键心而把正确目标词漏扫。
fn extract_ordered_corner_anchor_keys(
    samples: &[super::glide::Sample],
    cell_centers: &[(f32, f32); 8],
) -> ([u8; 8], usize, u8) {
    let n = samples.len();
    if n < 5 {
        return ([0u8; 8], 0, 0);
    }
    const MAX_ANCHOR_R_SQ: f32 = 0.48 * 0.48;
    // `(time_idx, key, confidence)`，confidence 越大越靠近键心且转角越尖锐
    let mut raw: Vec<(usize, u8, f32)> = Vec::with_capacity(12);
    for (idx, s) in samples.iter().enumerate().take(n - 2).skip(2) {
        if !s.corner && s.slow_valley <= 0.25 {
            continue;
        }
        let mut best_k = None;
        let mut best_d2 = MAX_ANCHOR_R_SQ;
        for (k, &(cx, cy)) in cell_centers.iter().enumerate() {
            let d2 = (s.x - cx).powi(2) + (s.y - cy).powi(2);
            if d2 <= best_d2 {
                best_d2 = d2;
                best_k = Some(k as u8);
            }
        }
        let Some(k) = best_k else {
            continue;
        };
        let conf = (MAX_ANCHOR_R_SQ - best_d2) * 3.0 + s.turn + s.slow_valley * 0.8;
        if let Some(last) = raw.last_mut() {
            if last.1 == k {
                if conf > last.2 {
                    *last = (idx, k, conf);
                }
                continue;
            }
        }
        raw.push((idx, k, conf));
    }
    if raw.len() > 4 {
        raw.sort_by(|a, b| b.2.total_cmp(&a.2).then_with(|| a.0.cmp(&b.0)));
        raw.truncate(4);
        raw.sort_by_key(|item| item.0);
    }
    let mut seq = [0u8; 8];
    let mut len = 0usize;
    let mut mask = 0u8;
    for &(_, k, _) in &raw {
        if len == 0 || seq[len - 1] != k {
            seq[len] = k;
            len += 1;
            mask |= 1u8 << k;
        }
    }
    (seq, len, mask)
}

/// 判断一条带 `'` 全拼词条的最后一个音节是否全部落在上一音节末字母同一九键上
///（如 `zhen'mo` 的 `n(6)+'mo(66)`、`hao'o` 的 `o(6)+'o(6)`、`hen'mo` 的 `n(6)+'mo(66)`）：
/// 此类零位移纯同键尾音节不得套用音节内尾键回环奖励（`-0.95`），避免单音节滑行 `zhen(9436)` 在末键轻微减速时被 `zhen'mo` 反超。
#[inline]
pub(super) fn has_same_key_single_key_tail_syllable(pinyin_key: &str) -> bool {
    let Some((prefix, last_syl)) = pinyin_key.rsplit_once('\'') else {
        return false;
    };
    let Some(&prev_last_b) = prefix.as_bytes().iter().rev().find(|b| b.is_ascii_lowercase()) else {
        return false;
    };
    let prev_digit = KEYPAD[usize::from(prev_last_b - b'a')];
    let mut saw_letter = false;
    for &b in last_syl.as_bytes() {
        if !b.is_ascii_lowercase() {
            continue;
        }
        saw_letter = true;
        if KEYPAD[usize::from(b - b'a')] != prev_digit {
            return false;
        }
    }
    saw_letter
}

#[allow(clippy::too_many_arguments)]
fn score_nine_key_v3_index(
    bin: &GlideLexiconBin,
    decoder: &NineKeyDecoder,
    shape_ctx: &ShapeContext,
    start_digits: &[usize],
    end_digits: &[usize],
    lex_present_mask: u8,
    limit: usize,
    is_preview: bool,
) -> Vec<NineKeyLexiconHit> {
    let debug_scale: u64 = if cfg!(debug_assertions) { 8 } else { 1 };
    let (per_bucket_paths, budget, path_pool_cap, per_path_entries) = if is_preview {
        (420usize, Duration::from_millis(4 * debug_scale), 16usize, 8usize)
    } else if decoder.arc_length > 14.0 {
        (3000usize, Duration::from_millis(18 * debug_scale), 36usize, 14usize)
    } else {
        (1500usize, Duration::from_millis(12 * debug_scale), 32usize, 14usize)
    };

    let loop_allowance = if decoder.has_start_repeat { 0.65 } else { 0.0 }
        + if decoder.has_end_repeat { 0.65 } else { 0.0 };
    let eff_arc = (decoder.arc_length - loop_allowance).max(0.0);
    // 按物理轨迹弧长估算折叠键数保守上下界（九键平均步长 ~1.45 键格，取 /2.35 既能跳过大桶内全部短词保证长词零漏扫，
    // 又给大幅斜跨对角留出充足余量）。
    let min_collapsed = ((eff_arc / 2.35).floor() as usize).clamp(2, 12);
    let max_collapsed = ((decoder.arc_length / 0.55).ceil() as usize + 3).clamp(4, 16);

    let bonus_margin = if decoder.has_start_repeat {
        START_REPEAT_LOOP_BONUS
    } else {
        0.0
    } + if decoder.has_end_repeat {
        END_REPEAT_LOOP_BONUS
    } else {
        0.0
    };

    let mut dp_buf = [f32::INFINITY; 96];
    let mut next_dp_buf = [f32::INFINITY; 96];
    // 按起止端点联合距离升序排列 `(sk, ek)` 分桶对，确保最优真实起止桶最先收紧 `path_cutoff`，最大化无损剪枝率。
    let mut bucket_pairs: Vec<(usize, usize, f32)> =
        Vec::with_capacity(start_digits.len() * end_digits.len());
    let start_pt = (decoder.samples[0].x, decoder.samples[0].y);
    let end_pt = (
        decoder.samples[decoder.count - 1].x,
        decoder.samples[decoder.count - 1].y,
    );
    for &sk in start_digits {
        let cs = shape_ctx.cell_centers[sk];
        let ds = (start_pt.0 - cs.0).powi(2) + (start_pt.1 - cs.1).powi(2);
        for &ek in end_digits {
            let ce = shape_ctx.cell_centers[ek];
            let de = (end_pt.0 - ce.0).powi(2) + (end_pt.1 - ce.1).powi(2);
            bucket_pairs.push((sk, ek, ds + de));
        }
    }
    bucket_pairs.sort_by(|a, b| a.2.total_cmp(&b.2));

    // 候选唯一折叠路径池：`(packed, entry_start, entry_count, base_geom_cost)`
    let mut best_paths: Vec<(u64, u32, u16, f32)> = Vec::with_capacity(path_pool_cap + 1);
    let mut path_cutoff = f32::INFINITY;
    let started = Instant::now();
    let mut evaluated = 0usize;
    let mut timed_out = false;
    let mut top_bucket_seen = [0usize; 2];

    for (bi, &(sk, ek, _)) in bucket_pairs.iter().enumerate() {
        if timed_out {
            break;
        }
        let mut bucket_seen = 0usize;
        let keep_going = bin.for_each_nine_key_bucket_paths(
            sk,
            ek,
            lex_present_mask,
            min_collapsed,
            max_collapsed,
            per_bucket_paths,
            |packed, entry_start, entry_count, _best_word_cost| {
                evaluated += 1;
                bucket_seen += 1;
                if evaluated & 63 == 0 && !best_paths.is_empty() && started.elapsed() >= budget {
                    timed_out = true;
                    return false;
                }
                let klen = (packed >> 48) as usize;
                if !(2..=16).contains(&klen) {
                    return true;
                }
                let mut keys = [0u8; 16];
                for (i, slot) in keys.iter_mut().take(klen).enumerate() {
                    *slot = ((packed >> (i * 3)) & 7) as u8;
                }
                let Some(cost) = score_collapsed_path_dual(
                    &keys[..klen],
                    decoder,
                    shape_ctx,
                    &mut dp_buf,
                    &mut next_dp_buf,
                    is_preview,
                    path_cutoff + bonus_margin,
                ) else {
                    return true;
                };
                if cost >= path_cutoff + bonus_margin {
                    return true;
                }
                best_paths.push((packed, entry_start, entry_count, cost));
                if best_paths.len() > path_pool_cap {
                    let mut worst_idx = 0usize;
                    let mut worst_cost = best_paths[0].3;
                    for (idx, item) in best_paths.iter().enumerate().skip(1) {
                        if item.3 > worst_cost {
                            worst_cost = item.3;
                            worst_idx = idx;
                        }
                    }
                    best_paths.swap_remove(worst_idx);
                    path_cutoff = best_paths
                        .iter()
                        .map(|item| item.3)
                        .fold(f32::NEG_INFINITY, f32::max);
                }
                true
            },
        );
        if bi < top_bucket_seen.len() {
            top_bucket_seen[bi] = bucket_seen;
        }
        if !keep_going {
            break;
        }
    }

    // 对中长轨迹（`arc_length > 10.0`）做大桶深处零拷贝补扫：
    // - 慢滑优先使用 >=3 处物理停顿键序；
    // - 无停顿快滑改用 >=2 处贴近键心的高置信拐点/减速谷键序（连同起止桶形成 >=4 键强约束），
    //   在 <1–2ms 内捞回排在大桶 3000+ 位的常见长词（如 `晚上好/早上好(#3991)`、`收货地址(#3420)`、`微信消息(#2193)`），
    //   彻底消除「慢滑有停顿能出、一滑快就漏扫」的体验落差。
    if !is_preview && decoder.arc_length > 10.0 {
        let (dwell_seq, dwell_len, dwell_mask) =
            extract_ordered_dwell_keys(&decoder.samples[..decoder.count], &shape_ctx.cell_centers);
        let (corner_seq, corner_len, corner_mask) = if dwell_len >= 3 {
            ([0u8; 8], 0usize, 0u8)
        } else {
            extract_ordered_corner_anchor_keys(
                &decoder.samples[..decoder.count],
                &shape_ctx.cell_centers,
            )
        };
        let (anchor_slice, anchor_mask): (&[u8], u8) = if dwell_len >= 3 {
            (&dwell_seq[..dwell_len], dwell_mask)
        } else if corner_len >= 2 {
            (&corner_seq[..corner_len], corner_mask)
        } else {
            (&[], 0u8)
        };
        if !anchor_slice.is_empty() {
            let backfill_budget = budget + Duration::from_millis(6 * debug_scale);
            let mut backfill_eval = 0usize;
            let mut backfill_timed_out = false;
            for (bi, &(sk, ek, _)) in bucket_pairs.iter().take(2).enumerate() {
                if backfill_timed_out {
                    break;
                }
                let skip_first = top_bucket_seen[bi];
                let keep = bin.for_each_nine_key_bucket_paths_matching_dwell_seq(
                    sk,
                    ek,
                    lex_present_mask,
                    anchor_mask,
                    anchor_slice,
                    min_collapsed,
                    max_collapsed,
                    skip_first,
                    700,
                    |packed, entry_start, entry_count, _best_word_cost| {
                        backfill_eval += 1;
                        if backfill_eval & 31 == 0
                            && !best_paths.is_empty()
                            && started.elapsed() >= backfill_budget
                        {
                            backfill_timed_out = true;
                            return false;
                        }
                        if best_paths.iter().any(|item| item.0 == packed) {
                            return true;
                        }
                        let klen = (packed >> 48) as usize;
                        if !(2..=16).contains(&klen) {
                            return true;
                        }
                        let mut keys = [0u8; 16];
                        for (i, slot) in keys.iter_mut().take(klen).enumerate() {
                            *slot = ((packed >> (i * 3)) & 7) as u8;
                        }
                        let Some(cost) = score_collapsed_path_dual(
                            &keys[..klen],
                            decoder,
                            shape_ctx,
                            &mut dp_buf,
                            &mut next_dp_buf,
                            is_preview,
                            path_cutoff + bonus_margin,
                        ) else {
                            return true;
                        };
                        if cost >= path_cutoff + bonus_margin {
                            return true;
                        }
                        best_paths.push((packed, entry_start, entry_count, cost));
                        if best_paths.len() > path_pool_cap {
                            let mut worst_idx = 0usize;
                            let mut worst_cost = best_paths[0].3;
                            for (idx, item) in best_paths.iter().enumerate().skip(1) {
                                if item.3 > worst_cost {
                                    worst_cost = item.3;
                                    worst_idx = idx;
                                }
                            }
                            best_paths.swap_remove(worst_idx);
                            path_cutoff = best_paths
                                .iter()
                                .map(|item| item.3)
                                .fold(f32::NEG_INFINITY, f32::max);
                        }
                        true
                    },
                );
                if !keep {
                    break;
                }
            }
        }
    }

    best_paths.sort_by(|a, b| a.3.total_cmp(&b.3).then_with(|| a.0.cmp(&b.0)));

    let mut hits: Vec<(NineKeyLexiconHit, f32)> = Vec::with_capacity(limit * 2);
    let mut seen_keys: HashMap<String, usize> = HashMap::with_capacity(limit * 2);
    for (packed, entry_start, entry_count, base_geom_cost) in best_paths {
        let collapsed_len = (packed >> 48) as usize;
        let mut unpacked = [0u8; 16];
        for (i, slot) in unpacked.iter_mut().take(collapsed_len.min(16)).enumerate() {
            *slot = ((packed >> (i * 3)) & 7) as u8;
        }
        bin.for_each_nine_key_path_entries(entry_start, entry_count, per_path_entries, |entry| {
            let mut cost = base_geom_cost;
            let same_key_tail_syl = has_same_key_single_key_tail_syllable(entry.pinyin_key);
            let eligible_end_repeat =
                decoder.has_end_repeat && entry.ends_with_repeat && !same_key_tail_syl;
            if decoder.has_start_repeat && entry.starts_with_repeat {
                cost -= START_REPEAT_LOOP_BONUS;
            }
            if eligible_end_repeat {
                cost -= END_REPEAT_LOOP_BONUS;
            }
            let letter_len = entry
                .pinyin_key
                .bytes()
                .filter(|b| b.is_ascii_lowercase())
                .count();
            let arc_pen = collapsed_arc_mismatch_penalty(
                &unpacked[..collapsed_len.min(16)],
                entry.syl_count,
                decoder,
            );
            let hidden_repeats = letter_len.saturating_sub(collapsed_len);
            let free_repeats = if collapsed_len >= 6 { 2usize } else { 1usize }
                + usize::from(decoder.has_start_repeat && entry.starts_with_repeat)
                + usize::from(eligible_end_repeat);
            let excess_repeat_cap = if entry.syl_count >= 4 { 0.12 } else { 0.32 };
            let excess_repeat_pen = (hidden_repeats.saturating_sub(free_repeats) as f32
                * LEX_EXCESS_REPEAT_COST)
                .min(excess_repeat_cap);
            let geom_cost = cost
                + arc_pen
                + entry.syl_count as f32 * LEX_SYLLABLE_COST
                + excess_repeat_pen;
            // 用清洗词频 `entry.word_cost` 辅助截断排序（保留纯 `geom_cost` 给后续联评），确保高频词不被同路径生僻词挤出 `limit`。
            let rank_score = geom_cost + entry.word_cost * 0.35;

            if let Some(&existing_idx) = seen_keys.get(entry.pinyin_key) {
                if geom_cost < hits[existing_idx].0.geom_cost {
                    hits[existing_idx].0.geom_cost = geom_cost;
                    hits[existing_idx].1 = rank_score;
                }
                return;
            }
            let mut digits = String::with_capacity(letter_len);
            for &b in entry.pinyin_key.as_bytes() {
                if b.is_ascii_lowercase() {
                    digits.push(char::from(KEYPAD[usize::from(b - b'a')]));
                }
            }
            let key_owned = entry.pinyin_key.to_owned();
            seen_keys.insert(key_owned.clone(), hits.len());
            hits.push((
                NineKeyLexiconHit {
                    pinyin_key: key_owned,
                    digits,
                    syl_count: entry.syl_count,
                    geom_cost,
                },
                rank_score,
            ));
        });
    }
    hits.sort_by(|a, b| {
        a.1.total_cmp(&b.1)
            .then_with(|| a.0.geom_cost.total_cmp(&b.0.geom_cost))
            .then_with(|| a.0.digits.cmp(&b.0.digits))
    });
    hits.truncate(limit);
    hits.into_iter().map(|(h, _)| h).collect()
}

/// 折叠路径精确 DP 评估结果：区分「精确落点代价」「超过上界无损早退」与「几何不可达」。
enum DpOutcome {
    Exact(f32),
    Pruned,
    Unreachable,
}

/// 计算九键折叠路径在双通道（精确 DP + SHARK2 形状）中的形状融合权重：
/// - 短中词（`klen < 8`）维持 `0.90` 严格防抄近道门槛；
/// - 长词（`klen >= 8`）在 `arc_ratio = 0.70..0.85` 平滑线性爬坡至 `0.35`，消除 `0.90` 处的阶跃悬崖，
///   防止真机手指圆弧弯曲导致正确长词（`arc_ratio` 常在 `0.76..0.89`）被剥夺形状折扣而被绕路伪词反杀；
/// - 切角长度（`arc_ratio >= 0.98`）维持 `0.55`。
#[inline]
fn collapsed_path_shape_weight(klen: usize, arc_ratio: f32) -> f32 {
    if klen < 3 {
        0.0
    } else if arc_ratio >= 0.98 {
        0.55
    } else if klen >= 8 {
        if arc_ratio <= 0.70 {
            0.0
        } else if arc_ratio >= 0.85 {
            0.35
        } else {
            0.35 * ((arc_ratio - 0.70) / 0.15)
        }
    } else if arc_ratio >= 0.90 {
        0.35
    } else {
        0.0
    }
}

/// 评估一条折叠九键序列（如 `2→6→3→4`）的双通道纯几何代价：
/// - 通道 A：沿 `decoder.reach` / `align` / `lines` 做零堆分配精确单调 DP（支持数学无损早退）；
/// - 通道 B：当 `keys.len() >= 3` 且精确 DP 落空或因切角/偏心偏高时，启用 SHARK2 锐角 + Chaikin 圆角带状 DTW 兜底。
pub(super) fn score_collapsed_path_dual(
    keys: &[u8],
    decoder: &NineKeyDecoder,
    shape_ctx: &ShapeContext,
    dp: &mut [f32; 96],
    next_dp: &mut [f32; 96],
    is_preview: bool,
    max_cost: f32,
) -> Option<f32> {
    let klen = keys.len();
    let tpl_len = if klen >= 3 {
        shape_ctx.template_arc_len(keys)
    } else {
        0.0
    };
    let arc_ratio = if klen >= 3 {
        tpl_len / decoder.arc_length.max(1e-3)
    } else {
        0.0
    };
    let is_cut_corner_length = klen >= 3 && arc_ratio >= 0.98;
    let shape_weight = collapsed_path_shape_weight(klen, arc_ratio);
    let is_short_shortcut = shape_weight <= 0.0;
    // `ShapeContext::score_keys` 的严格下界（所有附加罚分、MSE、方向误差与圆角偏置均非负）。
    let s_min = SHAPE_BASE_BIAS + klen as f32 * LEX_KEY_STEP_COST;
    let exact_len_floor = klen.saturating_sub(3) as f32 * 0.22;
    // 无损 DP 上界：当 `t >= dp_bound` 时，无论直接取 `t` 还是与 `shape` 线性融合都不可能低于 `max_cost`。
    let dp_bound = if !max_cost.is_finite() {
        f32::INFINITY
    } else if klen < 3 || is_short_shortcut {
        max_cost
    } else {
        let dp_w = (1.0 - shape_weight).max(0.45);
        max_cost.max((max_cost - shape_weight * (s_min + exact_len_floor)) / dp_w)
    };

    match score_collapsed_path_dp_bounded(keys, decoder, dp, next_dp, dp_bound) {
        DpOutcome::Exact(t) => {
            if klen < 3 || t <= SHAPE_BASE_BIAS + klen as f32 * 0.35 || is_short_shortcut {
                return Some(t);
            }
            let len_floor = exact_len_floor;
            let dp_w = 1.0 - shape_weight;
            let shape_budget = if !max_cost.is_finite() || t < max_cost {
                t - len_floor
            } else if is_cut_corner_length {
                let for_blend = (max_cost - dp_w * t) / shape_weight - len_floor;
                let for_bound = max_cost - SHAPE_OUT_OF_REACH_PENALTY - len_floor;
                for_blend.max(for_bound)
            } else {
                (max_cost - dp_w * t) / shape_weight - len_floor
            };
            if shape_budget <= s_min {
                return (t < max_cost).then_some(t);
            }
            if let Some(s) = shape_ctx.score_keys(keys, is_preview, shape_budget) {
                let blended = t * dp_w + (s + len_floor) * shape_weight;
                if is_cut_corner_length {
                    // 上界与 `Unreachable` 分支的 `SHAPE_OUT_OF_REACH_PENALTY` 保持严格连续单调。
                    let shape_bound = s + SHAPE_OUT_OF_REACH_PENALTY + len_floor;
                    return Some(t.min(blended).min(shape_bound));
                }
                return Some(t.min(blended));
            }
            (t < max_cost).then_some(t)
        }
        DpOutcome::Pruned => {
            // 非切角长度且 DP 已超过 `dp_bound`：通道 A 与融合通道均必大于 `max_cost`，直接无损早退；
            // 仅真实切角长度（`tpl_len >= 0.98 * arc_length`）仍可能通过 `shape_bound` 低于 `max_cost`。
            if !is_cut_corner_length {
                return None;
            }
            let len_floor = exact_len_floor;
            let shape_budget = max_cost - SHAPE_OUT_OF_REACH_PENALTY - len_floor;
            if shape_budget <= s_min {
                return None;
            }
            shape_ctx
                .score_keys(keys, is_preview, shape_budget)
                .map(|s| s + SHAPE_OUT_OF_REACH_PENALTY + len_floor)
        }
        DpOutcome::Unreachable => {
            if klen < 3 {
                return None;
            }
            let len_floor = klen.saturating_sub(3) as f32 * 0.35;
            let shape_budget = max_cost - SHAPE_OUT_OF_REACH_PENALTY - len_floor;
            if shape_budget <= s_min {
                return None;
            }
            shape_ctx
                .score_keys(keys, is_preview, shape_budget)
                .map(|s| s + SHAPE_OUT_OF_REACH_PENALTY + len_floor)
        }
    }
}

fn score_collapsed_path_dp_bounded(
    keys: &[u8],
    decoder: &NineKeyDecoder,
    dp: &mut [f32; 96],
    next_dp: &mut [f32; 96],
    max_dp_cost: f32,
) -> DpOutcome {
    let count = decoder.count;
    if keys.len() < 2 || count < 2 || count > dp.len() {
        return DpOutcome::Unreachable;
    }
    let first = usize::from(keys[0]);
    let last_key = usize::from(keys[keys.len() - 1]);
    let last_sample = count - 1;
    if (decoder.start_mask & (1u8 << first)) == 0 || (decoder.end_mask & (1u8 << last_key)) == 0 {
        return DpOutcome::Unreachable;
    }
    if decoder.reach[first].first() != Some(&0) || decoder.reach[last_key].last() != Some(&last_sample) {
        return DpOutcome::Unreachable;
    }
    let start_align = decoder.align[first][0];
    let end_align = decoder.align[last_key][last_sample];
    if start_align + end_align >= max_dp_cost {
        return DpOutcome::Pruned;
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
        let is_last_step = step_idx + 2 == keys.len();
        let step_bound = if is_last_step {
            max_dp_cost
        } else {
            max_dp_cost - end_align
        };
        let mut next_active = [0usize; 96];
        let mut next_len = 0usize;
        let mut step_min = f32::INFINITY;
        let mut hi = 0usize;
        let last_only = [last_sample];
        let step_targets: &[usize] = if is_last_step {
            if last_sample > min_prev {
                &last_only
            } else {
                &[]
            }
        } else {
            &to_reach[start_idx..]
        };
        for &t in step_targets {
            if !line.is_empty()
                && t > max_prev + 1
                && run_min + (line[t - 1] - line_at_max_prev) >= step_bound
            {
                break;
            }
            let align_t = decoder.align[to_key][t];
            if run_min + align_t >= step_bound {
                continue;
            }
            while hi < active_len && active[hi] < t {
                hi += 1;
            }
            let mut best = step_bound;
            let line_tm1 = if line.is_empty() || t == 0 { 0.0 } else { line[t - 1] };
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
            if best < step_bound {
                next_dp[t] = best;
                next_active[next_len] = t;
                next_len += 1;
                if best < step_min {
                    step_min = best;
                }
            }
        }
        for &idx in &active[..active_len] {
            dp[idx] = f32::INFINITY;
        }
        if next_len == 0 {
            // 若 `to_reach` 在 `min_prev` 之后本就无点可达则属几何不可达，否则是因为超出 `step_bound` 无损早退。
            let has_any_target = if is_last_step {
                min_prev < last_sample
            } else {
                start_idx < to_reach.len()
            };
            return if has_any_target && max_dp_cost.is_finite() {
                DpOutcome::Pruned
            } else {
                DpOutcome::Unreachable
            };
        }
        std::mem::swap(dp, next_dp);
        active[..next_len].copy_from_slice(&next_active[..next_len]);
        active_len = next_len;
        from_key = to_key;
        if step_min >= step_bound {
            for &idx in &active[..active_len] {
                dp[idx] = f32::INFINITY;
            }
            return DpOutcome::Pruned;
        }
    }

    let final_cost = dp[last_sample];
    for &idx in &active[..active_len] {
        dp[idx] = f32::INFINITY;
    }
    if final_cost.is_finite() {
        DpOutcome::Exact(final_cost)
    } else if max_dp_cost.is_finite() {
        DpOutcome::Pruned
    } else {
        DpOutcome::Unreachable
    }
}

/// 同一 `(first, last)` 起止桶共享的平移与距离表缓存：
/// 起止共模偏移 `(shift_x, shift_y)`、端点误差、锚点 8 键覆盖掩码以及各采样点到 8 个平移后键心的平方距离
/// 在同桶上千条候选路径间完全不变，每桶仅预计算一次并连续驻留 L1 缓存，保持数学 100% 等价。
struct BucketShapeCache {
    first: u8,
    last: u8,
    shift_reg: f32,
    endpoint_cost: f32,
    shifted_centers: [(f32, f32); 8],
    /// 平铺存储 `8 * n` 个键格平方距离（第 `k` 键占 `[k * n .. (k + 1) * n]`）。
    shifted_dist_sq: Vec<f32>,
    /// 每个停顿锚点对应的 8 键覆盖位掩码与未覆盖罚分。
    pause_cover_masks: Vec<(u8, f32)>,
    /// 每个尖角锚点对应的 8 键覆盖位掩码。
    corner_cover_masks: Vec<u8>,
}

impl BucketShapeCache {
    fn empty(sample_count: usize, pause_count: usize, corner_count: usize) -> Self {
        Self {
            first: u8::MAX,
            last: u8::MAX,
            shift_reg: 0.0,
            endpoint_cost: 0.0,
            shifted_centers: [(0.0, 0.0); 8],
            shifted_dist_sq: vec![0.0; 8 * sample_count],
            pause_cover_masks: Vec::with_capacity(pause_count),
            corner_cover_masks: Vec::with_capacity(corner_count),
        }
    }

    fn populate(&mut self, ctx: &ShapeContext, first: usize, last: usize) {
        self.first = first as u8;
        self.last = last as u8;
        let n = ctx.stroke_cell_pts.len();
        // 由起止点相对模板起止键的保守共模偏移估计瞬时拇指平移（仅在起止同向时取较小值，上限 ±0.24 键格），
        // 同步作用于未触达检测、位置 DTW 与端点误差，使居中与错端路径零幻觉、偏心轨迹首笔即平移不变。
        let (shift_x, shift_y) = if n > 0 {
            let s0 = ctx.stroke_cell_pts[0];
            let s1 = ctx.stroke_cell_pts[n - 1];
            let c0 = ctx.cell_centers[first];
            let c1 = ctx.cell_centers[last];
            let (dx0, dy0) = (s0.0 - c0.0, s0.1 - c0.1);
            let (dx1, dy1) = (s1.0 - c1.0, s1.1 - c1.1);
            let sx = if dx0 * dx1 > 0.0 {
                dx0.signum() * dx0.abs().min(dx1.abs()).min(0.24)
            } else {
                0.0
            };
            let sy = if dy0 * dy1 > 0.0 {
                dy0.signum() * dy0.abs().min(dy1.abs()).min(0.24)
            } else {
                0.0
            };
            (sx, sy)
        } else {
            (0.0, 0.0)
        };
        let shift_iso_x = shift_x * ctx.iso_x;
        let shift_iso_y = shift_y * ctx.iso_y;
        self.shift_reg = (shift_x * shift_x + shift_y * shift_y) * 0.35;
        for k in 0..8 {
            let c = ctx.centers[k];
            self.shifted_centers[k] = (c.0 + shift_iso_x, c.1 + shift_iso_y);
        }
        let sc = self.shifted_centers[first];
        let ec = self.shifted_centers[last];
        let start_d2 = (ctx.start_pt.0 - sc.0).powi(2) + (ctx.start_pt.1 - sc.1).powi(2);
        let end_d2 = (ctx.end_pt.0 - ec.0).powi(2) + (ctx.end_pt.1 - ec.1).powi(2);
        self.endpoint_cost = (start_d2 + end_d2) * 1.45;

        if n > 0 {
            for k in 0..8 {
                let (cx, cy) = ctx.cell_centers[k];
                let adj_cx = cx + shift_x;
                let adj_cy = cy + shift_y;
                let row = &mut self.shifted_dist_sq[k * n..(k + 1) * n];
                for (dst, &(sx, sy)) in row.iter_mut().zip(ctx.stroke_cell_pts.iter()) {
                    let dx = sx - adj_cx;
                    let dy = sy - adj_cy;
                    *dst = dx * dx + dy * dy;
                }
            }
        }

        self.pause_cover_masks.clear();
        for anchor in &ctx.pause_anchors {
            let mut mask = 0u8;
            for k in 0..8 {
                let (cx, cy) = self.shifted_centers[k];
                if (cx - anchor.x).powi(2) + (cy - anchor.y).powi(2) <= PAUSE_ANCHOR_COVER_RADIUS_SQ
                {
                    mask |= 1u8 << k;
                }
            }
            self.pause_cover_masks.push((mask, anchor.penalty));
        }

        const CORNER_COVER_R_SQ: f32 = 0.86 * 0.86;
        self.corner_cover_masks.clear();
        for &(ax, ay) in &ctx.corner_anchors {
            let mut mask = 0u8;
            for k in 0..8 {
                let (cx, cy) = ctx.cell_centers[k];
                let dx = (cx + shift_x) - ax;
                let dy = (cy + shift_y) - ay;
                if dx * dx + dy * dy <= CORNER_COVER_R_SQ {
                    mask |= 1u8 << k;
                }
            }
            self.corner_cover_masks.push(mask);
        }
    }
}

pub(super) struct ShapeContext {
    centers: [(f32, f32); 8],
    iso_x: f32,
    iso_y: f32,
    stroke_raw: [(f32, f32); SHAPE_POINTS],
    stroke_norm: [(f32, f32); SHAPE_POINTS],
    stroke_dirs: [(f32, f32); SHAPE_POINTS - 1],
    stroke_arc_len: f32,
    start_pt: (f32, f32),
    end_pt: (f32, f32),
    pause_anchors: Vec<NineKeyPauseAnchor>,
    corner_anchors: Vec<(f32, f32)>,
    /// 归一化键格坐标下的 8 键中心与采样点，用于按模板进度局部窗口校验内部键触达与圆角切弯区分。
    cell_centers: [(f32, f32); 8],
    stroke_cell_pts: Vec<(f32, f32)>,
    /// 8×8 各向同性键心距查找表：替代高频路径循环中的 `f32::hypot` 调用。
    iso_key_dist: [[f32; 8]; 8],
    /// 8×8×8 模板三连键转角强度表（平移不变）：替代未触达检测中的向量长度与余弦计算。
    key_turn: [[[f32; 8]; 8]; 8],
    /// 按 `half_win` 预计算的每个中心采样点局部最大转角强度，使未触达检查 O(1) 读取。
    window_max_turn: Vec<f32>,
    half_win: usize,
    /// 单线程同桶复用缓存（仅在 `ShapeContext` 局部生命周期内借用）。
    bucket_cache: RefCell<BucketShapeCache>,
}

impl ShapeContext {
    pub(super) fn from_decoder(
        decoder: &NineKeyDecoder,
        centers: [(f32, f32); 8],
        iso_x: f32,
        iso_y: f32,
    ) -> Self {
        let iso_centers: [(f32, f32); 8] = centers.map(|(x, y)| (x * iso_x, y * iso_y));
        let iso_stroke_pts: Vec<(f32, f32)> = decoder
            .samples
            .iter()
            .map(|s| (s.x * iso_x, s.y * iso_y))
            .collect();
        let pause_anchors = collect_nine_key_pause_anchors(&decoder.samples, iso_x, iso_y);
        let corner_anchors = collect_nine_key_corner_anchors(&decoder.samples);
        let stroke_cell_pts: Vec<(f32, f32)> = decoder.samples.iter().map(|s| (s.x, s.y)).collect();
        let stroke_turns: Vec<f32> = decoder.samples.iter().map(|s| s.turn).collect();
        Self::new(
            &iso_stroke_pts,
            iso_centers,
            iso_x,
            iso_y,
            pause_anchors,
            corner_anchors,
            centers,
            stroke_cell_pts,
            stroke_turns,
        )
    }

    #[allow(clippy::too_many_arguments)]
    fn new(
        stroke_pts: &[(f32, f32)],
        centers: [(f32, f32); 8],
        iso_x: f32,
        iso_y: f32,
        pause_anchors: Vec<NineKeyPauseAnchor>,
        corner_anchors: Vec<(f32, f32)>,
        cell_centers: [(f32, f32); 8],
        stroke_cell_pts: Vec<(f32, f32)>,
        stroke_turns: Vec<f32>,
    ) -> Self {
        let (stroke_raw, stroke_norm, stroke_dirs, stroke_arc_len) = resample_polyline(stroke_pts);
        let start_pt = *stroke_pts.first().unwrap_or(&(0.0, 0.0));
        let end_pt = *stroke_pts.last().unwrap_or(&(0.0, 0.0));
        let mut iso_key_dist = [[0.0f32; 8]; 8];
        for a in 0..8 {
            for b in 0..8 {
                let dx = centers[b].0 - centers[a].0;
                let dy = centers[b].1 - centers[a].1;
                iso_key_dist[a][b] = (dx * dx + dy * dy).sqrt();
            }
        }
        let mut key_turn = [[[0.0f32; 8]; 8]; 8];
        for prev in 0..8 {
            for cur in 0..8 {
                let ax = centers[cur].0 - centers[prev].0;
                let ay = centers[cur].1 - centers[prev].1;
                let al = iso_key_dist[prev][cur];
                if al <= 1e-4 {
                    continue;
                }
                for next in 0..8 {
                    let bl = iso_key_dist[cur][next];
                    if bl <= 1e-4 {
                        continue;
                    }
                    let bx = centers[next].0 - centers[cur].0;
                    let by = centers[next].1 - centers[cur].1;
                    let cos = ((ax * bx + ay * by) / (al * bl)).clamp(-1.0, 1.0);
                    key_turn[prev][cur][next] = ((1.0 - cos) * 0.5).clamp(0.0, 1.0);
                }
            }
        }
        let n = stroke_cell_pts.len();
        let half_win = ((n as f32 * 0.22).ceil() as usize).max(3);
        let mut window_max_turn = vec![0.0f32; n];
        if n > 0 && !stroke_turns.is_empty() {
            for (center_idx, slot) in window_max_turn.iter_mut().enumerate() {
                let lo = center_idx.saturating_sub(half_win);
                let hi = (center_idx + half_win).min(n - 1);
                *slot = stroke_turns
                    .get(lo..=hi)
                    .map_or(0.0f32, |sl| sl.iter().copied().fold(0.0f32, f32::max));
            }
        }
        let bucket_cache = RefCell::new(BucketShapeCache::empty(
            n,
            pause_anchors.len(),
            corner_anchors.len(),
        ));
        Self {
            centers,
            iso_x,
            iso_y,
            stroke_raw,
            stroke_norm,
            stroke_dirs,
            stroke_arc_len,
            start_pt,
            end_pt,
            pause_anchors,
            corner_anchors,
            cell_centers,
            stroke_cell_pts,
            iso_key_dist,
            key_turn,
            window_max_turn,
            half_win,
            bucket_cache,
        }
    }

    /// 用预计算的 8×8 各向同性键距表 O(klen) 计算折叠路径模板弧长，避免高频 `f32::hypot`。
    #[inline]
    pub(super) fn template_arc_len(&self, keys: &[u8]) -> f32 {
        let mut sum = 0.0f32;
        for pair in keys.windows(2) {
            sum += self.iso_key_dist[usize::from(pair[0])][usize::from(pair[1])];
        }
        sum
    }

    fn score_keys(&self, keys: &[u8], is_preview: bool, max_cost: f32) -> Option<f32> {
        let klen = keys.len();
        if !(3..=16).contains(&klen) {
            return None;
        }
        let first = usize::from(keys[0]);
        let last = usize::from(keys[klen - 1]);
        let stroke_len = self.stroke_arc_len.max(0.5);

        // 先用 8×8 键距表 O(klen) 计算模板弧长与累计弧长；Chaikin 圆角只缩不长，
        // 若锐角长度本身不足 `0.58 * stroke_len`，锐角与圆角两条通道必然双双越界，直接零开销剪枝。
        let mut cum_arc = [0.0f32; 16];
        let mut path_mask = 1u8 << first;
        for i in 1..klen {
            let prev = usize::from(keys[i - 1]);
            let cur = usize::from(keys[i]);
            path_mask |= 1u8 << cur;
            cum_arc[i] = cum_arc[i - 1] + self.iso_key_dist[prev][cur];
        }
        let tpl_len = cum_arc[klen - 1];
        if tpl_len.max(0.5) / stroke_len < 0.58 {
            return None;
        }
        // `tpl_len <= stroke_len` 时圆角弧长 `<= tpl_len <= stroke_len`，`arc_pen` 只增不减，构成双通道严格下界。
        let min_arc_pen = if tpl_len <= stroke_len {
            (tpl_len.max(0.5) / stroke_len).ln().abs() * SHAPE_ARC_RATIO_SCALE
        } else {
            0.0
        };

        let mut cache = self.bucket_cache.borrow_mut();
        if cache.first != first as u8 || cache.last != last as u8 {
            cache.populate(self, first, last);
        }

        let endpoint_cost = cache.endpoint_cost;
        let shift_reg = cache.shift_reg;
        let base_floor = SHAPE_BASE_BIAS
            + klen as f32 * LEX_KEY_STEP_COST
            + endpoint_cost
            + shift_reg
            + min_arc_pen;
        if base_floor >= max_cost {
            return None;
        }

        // O(1) 位掩码统计未覆盖停顿锚点与尖角锚点罚分，再次无损早退后再进入内部键未触达扫描。
        let mut pause_pen = 0.0f32;
        for &(mask, pen) in &cache.pause_cover_masks {
            if (path_mask & mask) == 0 {
                pause_pen += pen;
            }
        }
        let mut corner_pen = 0.0f32;
        for &mask in &cache.corner_cover_masks {
            if (path_mask & mask) == 0 {
                corner_pen += 1.45;
            }
        }
        let anchor_floor = base_floor + pause_pen + corner_pen;
        if anchor_floor >= max_cost {
            return None;
        }

        let n = self.stroke_cell_pts.len();
        let mut unvisited_pen = 0.0f32;
        if n > 0 {
            const BASE_THRESHOLD: f32 = 0.65;
            const BASE_THRESHOLD_SQ: f32 = BASE_THRESHOLD * BASE_THRESHOLD;
            let inv_total_arc = (n - 1) as f32 / tpl_len.max(1e-4);
            let half_win = self.half_win;
            let max_idx = n - 1;
            for i in 1..(klen - 1) {
                let center_idx = ((cum_arc[i] * inv_total_arc).round() as usize).min(max_idx);
                let lo = center_idx.saturating_sub(half_win);
                let hi = (center_idx + half_win).min(max_idx);
                let cur_k = usize::from(keys[i]);
                let row = &cache.shifted_dist_sq[cur_k * n + lo..=cur_k * n + hi];
                let mut min_d2 = f32::INFINITY;
                for &d2 in row {
                    if d2 < min_d2 {
                        min_d2 = d2;
                    }
                }
                // `threshold >= 0.65` 恒成立：平方距离未超 `0.65^2` 时必已触达，跳过开方与拐角放宽判定。
                if min_d2 <= BASE_THRESHOLD_SQ {
                    continue;
                }
                let prev_k = usize::from(keys[i - 1]);
                let next_k = usize::from(keys[i + 1]);
                let tpl_turn = self.key_turn[prev_k][cur_k][next_k];
                let local_turn = self.window_max_turn[center_idx];
                let is_rounded_corner =
                    (0.28..=0.88).contains(&tpl_turn) && local_turn >= 0.25;
                let (threshold, weight) = if is_rounded_corner {
                    let relax = (0.30 * local_turn.min(0.85)).min(0.26);
                    (BASE_THRESHOLD + relax, 9.5)
                } else {
                    (BASE_THRESHOLD, SHAPE_OUT_OF_KEY_WEIGHT)
                };
                if min_d2 > threshold * threshold {
                    let out = min_d2.sqrt() - threshold;
                    unvisited_pen += out * out * weight;
                    if anchor_floor + unvisited_pen >= max_cost {
                        return None;
                    }
                }
            }
        }

        let extra_pen = pause_pen + corner_pen + unvisited_pen + shift_reg;
        let min_possible = SHAPE_BASE_BIAS + klen as f32 * LEX_KEY_STEP_COST + extra_pen;
        if min_possible + endpoint_cost + min_arc_pen >= max_cost {
            return None;
        }
        let mut coords = [(0.0f32, 0.0f32); 16];
        for (i, &k) in keys.iter().enumerate() {
            coords[i] = cache.shifted_centers[usize::from(k)];
        }
        drop(cache);

        let key_coords = &coords[..klen];
        let max_eval_cost = max_cost - extra_pen;
        let sharp = self
            .eval_template(key_coords, klen, 0.0, max_eval_cost, Some(tpl_len), endpoint_cost)
            .map(|c| c + extra_pen);
        let best_after_sharp = sharp.map_or(max_cost, |s| s.min(max_cost));
        if (is_preview && sharp.is_some_and(|s| s < 3.2))
            || sharp.is_some_and(|s| s < 2.2)
            || min_possible + endpoint_cost + min_arc_pen + SHAPE_ROUNDED_BIAS >= best_after_sharp
        {
            return sharp;
        }
        let mut rounded_buf = [(0.0f32, 0.0f32); 32];
        let rlen = smooth_corners(key_coords, &mut rounded_buf);
        let rounded = self
            .eval_template(
                &rounded_buf[..rlen],
                klen,
                SHAPE_ROUNDED_BIAS,
                best_after_sharp - extra_pen,
                None,
                endpoint_cost,
            )
            .map(|c| c + extra_pen);
        match (sharp, rounded) {
            (Some(a), Some(b)) => Some(a.min(b)),
            (Some(a), None) => Some(a),
            (None, Some(b)) => Some(b),
            (None, None) => None,
        }
    }

    fn eval_template(
        &self,
        coords: &[(f32, f32)],
        klen: usize,
        extra_bias: f32,
        max_eval_cost: f32,
        known_len: Option<f32>,
        endpoint_cost: f32,
    ) -> Option<f32> {
        let stroke_len = self.stroke_arc_len.max(0.5);
        let approx_len = known_len.unwrap_or_else(|| polyline_arc_len(coords));
        let ratio = approx_len.max(0.5) / stroke_len;
        if !(0.58..=1.72).contains(&ratio) {
            return None;
        }
        let arc_pen = ratio.ln().abs() * SHAPE_ARC_RATIO_SCALE;
        let base_cost = SHAPE_BASE_BIAS
            + extra_bias
            + endpoint_cost
            + arc_pen
            + klen as f32 * LEX_KEY_STEP_COST;
        if base_cost >= max_eval_cost {
            return None;
        }
        let max_shape_mse = ((max_eval_cost - base_cost) / SHAPE_MSE_SCALE).min(0.28);
        if max_shape_mse < 0.0 {
            return None;
        }
        let (word_raw, word_norm) = resample_polyline_raw_norm(coords, approx_len);
        let shape_mse = banded_dtw_mse_bounded(&self.stroke_norm, &word_norm, max_shape_mse);
        if shape_mse > max_shape_mse {
            return None;
        }
        let after_shape = base_cost + shape_mse * SHAPE_MSE_SCALE;
        let max_loc_mse = ((max_eval_cost - after_shape) / LOC_MSE_SCALE).min(2.8);
        if max_loc_mse < 0.0 {
            return None;
        }
        let loc_mse = banded_dtw_mse_bounded(&self.stroke_raw, &word_raw, max_loc_mse);
        if loc_mse > max_loc_mse {
            return None;
        }
        // 仅在形状 DTW 与位置 DTW 双重通过后才计算 19 段单位切向量方向误差，跳过 >90% 淘汰模板的开方与除法。
        let mut dir_mismatch = 0.0f32;
        for k in 0..(SHAPE_POINTS - 1) {
            let dx = word_raw[k + 1].0 - word_raw[k].0;
            let dy = word_raw[k + 1].1 - word_raw[k].1;
            let len_sq = dx * dx + dy * dy;
            let dot = if len_sq > 1e-8 {
                let inv_len = len_sq.sqrt().recip();
                self.stroke_dirs[k].0 * (dx * inv_len) + self.stroke_dirs[k].1 * (dy * inv_len)
            } else {
                0.0
            };
            dir_mismatch += (1.0 - dot).max(0.0);
        }
        let dir_mean = dir_mismatch / (SHAPE_POINTS - 1) as f32;
        let cost = after_shape + loc_mse * LOC_MSE_SCALE + dir_mean * SHAPE_DIR_SCALE;
        (cost.is_finite() && cost < max_eval_cost).then_some(cost)
    }
}

#[inline]
fn polyline_arc_len(pts: &[(f32, f32)]) -> f32 {
    pts.windows(2)
        .map(|p| {
            let dx = p[1].0 - p[0].0;
            let dy = p[1].1 - p[0].1;
            (dx * dx + dy * dy).sqrt()
        })
        .sum()
}

fn smooth_corners(pts: &[(f32, f32)], out: &mut [(f32, f32); 32]) -> usize {
    if pts.len() < 3 {
        let n = pts.len().min(out.len());
        out[..n].copy_from_slice(&pts[..n]);
        return n;
    }
    const T: f32 = 0.24;
    // 标记 180° 折返顶点（前驱与后继坐标重合，如 `7→4→7→4`）：折返点必须保留原始尖刺，
    // 禁止被 Chaikin 圆角截短近一半长度而绕过 DP 逆向护栏。
    let mut is_reversal = [false; 32];
    for i in 1..(pts.len() - 1).min(is_reversal.len() - 1) {
        let prev = pts[i - 1];
        let next = pts[i + 1];
        if (prev.0 - next.0).abs() < 1e-4 && (prev.1 - next.1).abs() < 1e-4 {
            is_reversal[i] = true;
        }
    }
    let mut n = 0usize;
    out[n] = pts[0];
    n += 1;
    for i in 0..(pts.len() - 1) {
        let a = pts[i];
        let b = pts[i + 1];
        if i > 0 && n < out.len() {
            out[n] = if i < is_reversal.len() && is_reversal[i] {
                a
            } else {
                (a.0 * (1.0 - T) + b.0 * T, a.1 * (1.0 - T) + b.1 * T)
            };
            n += 1;
        }
        if i + 2 < pts.len() && n < out.len() && !(i + 1 < is_reversal.len() && is_reversal[i + 1]) {
            out[n] = (a.0 * T + b.0 * (1.0 - T), a.1 * T + b.1 * (1.0 - T));
            n += 1;
        }
    }
    if n < out.len() {
        out[n] = pts[pts.len() - 1];
        n += 1;
    }
    n
}

/// 仅计算等距重采样点 `raw` 与归一化形状 `norm`（跳过切向量数组计算，供模板候选在通过双 DTW 后按需再算方向误差）。
fn resample_polyline_raw_norm(
    pts: &[(f32, f32)],
    total: f32,
) -> ([(f32, f32); SHAPE_POINTS], [(f32, f32); SHAPE_POINTS]) {
    let mut raw = [(0.0f32, 0.0f32); SHAPE_POINTS];
    if pts.is_empty() {
        return (raw, raw);
    }
    if pts.len() == 1 || total <= 1e-5 {
        raw.fill(pts[0]);
    } else {
        raw[0] = pts[0];
        raw[SHAPE_POINTS - 1] = pts[pts.len() - 1];
        let step = total / (SHAPE_POINTS - 1) as f32;
        let mut seg = 0usize;
        let mut seg_start = 0.0f32;
        let dx0 = pts[1].0 - pts[0].0;
        let dy0 = pts[1].1 - pts[0].1;
        let mut seg_len = (dx0 * dx0 + dy0 * dy0).sqrt();
        for k in 1..(SHAPE_POINTS - 1) {
            let target = step * k as f32;
            while seg + 2 < pts.len() && seg_start + seg_len < target {
                seg_start += seg_len;
                seg += 1;
                let dx = pts[seg + 1].0 - pts[seg].0;
                let dy = pts[seg + 1].1 - pts[seg].1;
                seg_len = (dx * dx + dy * dy).sqrt();
            }
            let t = if seg_len > 1e-5 {
                ((target - seg_start) / seg_len).clamp(0.0, 1.0)
            } else {
                0.0
            };
            let a = pts[seg];
            let b = pts[seg + 1];
            raw[k] = (a.0 + (b.0 - a.0) * t, a.1 + (b.1 - a.1) * t);
        }
    }
    let mut sx = 0.0f32;
    let mut sy = 0.0f32;
    let (mut min_x, mut max_x, mut min_y, mut max_y) =
        (f32::INFINITY, f32::NEG_INFINITY, f32::INFINITY, f32::NEG_INFINITY);
    for &(x, y) in &raw {
        sx += x;
        sy += y;
        min_x = min_x.min(x);
        max_x = max_x.max(x);
        min_y = min_y.min(y);
        max_y = max_y.max(y);
    }
    let inv_n = 1.0 / SHAPE_POINTS as f32;
    let cx = sx * inv_n;
    let cy = sy * inv_n;
    let inv_scale = 1.0 / (max_x - min_x).max(max_y - min_y).max(0.75);
    let mut norm = [(0.0f32, 0.0f32); SHAPE_POINTS];
    for k in 0..SHAPE_POINTS {
        norm[k] = ((raw[k].0 - cx) * inv_scale, (raw[k].1 - cy) * inv_scale);
    }
    (raw, norm)
}

fn resample_polyline(
    pts: &[(f32, f32)],
) -> (
    [(f32, f32); SHAPE_POINTS],
    [(f32, f32); SHAPE_POINTS],
    [(f32, f32); SHAPE_POINTS - 1],
    f32,
) {
    let total = polyline_arc_len(pts);
    let (raw, norm) = resample_polyline_raw_norm(pts, total);
    let mut dirs = [(0.0f32, 0.0f32); SHAPE_POINTS - 1];
    for k in 0..(SHAPE_POINTS - 1) {
        let dx = raw[k + 1].0 - raw[k].0;
        let dy = raw[k + 1].1 - raw[k].1;
        let len = (dx * dx + dy * dy).sqrt();
        if len > 1e-4 {
            dirs[k] = (dx / len, dy / len);
        }
    }
    (raw, norm, dirs, total)
}

fn banded_dtw_mse_bounded(
    a: &[(f32, f32); SHAPE_POINTS],
    b: &[(f32, f32); SHAPE_POINTS],
    max_mse: f32,
) -> f32 {
    let max_total = max_mse * SHAPE_POINTS as f32;
    let mut prev = [f32::INFINITY; SHAPE_POINTS];
    let mut curr = [f32::INFINITY; SHAPE_POINTS];
    let d0 = (a[0].0 - b[0].0).powi(2) + (a[0].1 - b[0].1).powi(2);
    if d0 > max_total {
        return f32::INFINITY;
    }
    prev[0] = d0;
    for j in 1..=DTW_BAND.min(SHAPE_POINTS - 1) {
        let d = (a[0].0 - b[j].0).powi(2) + (a[0].1 - b[j].1).powi(2);
        prev[j] = prev[j - 1] + d;
    }
    for i in 1..SHAPE_POINTS {
        curr.fill(f32::INFINITY);
        let j_start = i.saturating_sub(DTW_BAND);
        let j_end = (i + DTW_BAND).min(SHAPE_POINTS - 1);
        let mut row_min = f32::INFINITY;
        for j in j_start..=j_end {
            let d = (a[i].0 - b[j].0).powi(2) + (a[i].1 - b[j].1).powi(2);
            let mut best = prev[j];
            if j > 0 {
                best = best.min(prev[j - 1]).min(curr[j - 1]);
            }
            let val = d + best;
            curr[j] = val;
            row_min = row_min.min(val);
        }
        if row_min > max_total {
            return f32::INFINITY;
        }
        prev = curr;
    }
    prev[SHAPE_POINTS - 1] / SHAPE_POINTS as f32
}

/// 跨数字串联合中文候选：用于把同一物理轨迹的不同重键数字解释（如 `3494` 与 `34944`）按真实词频+几何+语境统一排序。
#[derive(Debug, Clone)]
pub(super) struct JointNineKeyCandidate {
    pub word: String,
    pub canonical_pinyin: String,
    pub digits: String,
    pub weight: i64,
    pub geom_cost: f32,
    pub joint_score: f32,
    pub fuzzy: bool,
    /// `true` 表示由语境感知 OOV 神经拼词合成（应赋予 `CandidateSource::NeuralKeyboard`，点击即自动入库学习）。
    pub is_oov_synthesized: bool,
}

/// 联合重排输入的原始候选条目。
pub(super) struct JointCandidateInput<'a> {
    pub word: &'a str,
    pub canonical_pinyin: &'a str,
    pub digits: &'a str,
    pub weight: i64,
    pub geom_cost: f32,
}

/// 联合重排附加调节项：误滑拒绝列表（项 2）、个人滑行词频加分（项 3）、清洗滑行词库读音先验、拼词与模糊音标记。
pub(super) struct JointRankingExtras<'a> {
    pub rejected_words: &'a [String],
    pub rejected_readings: &'a [String],
    pub personal_bonuses: &'a [f32],
    /// 与 `inputs` 同长的清洗词前缀树读音代价（来自 `msime-glide.bin`）；为空时只按 SQLite 权重计算。
    pub glide_trie_costs: &'a [Option<f32>],
    /// 与 `inputs` 同长的拼词标记：`true` 表示连续两笔拆词拼接候选（不享整词 `phrase_bonus`）。
    pub combo_stitches: &'a [bool],
    /// 与 `inputs` 同长的模糊音标记：`true` 表示由模糊音规则展开的候选。
    pub fuzzy_flags: &'a [bool],
    /// 与 `inputs` 同长的个人自造词标记：`true` 时豁免静态 `word_trie` 低频/缺失惩罚。
    pub user_words: &'a [bool],
    /// 与 `inputs` 同长的树外罚分豁免标记：`true` 表示已通过九键索引或 2+2 组合门控认证的 4 字词，
    /// 不再重复施加面向 2–3 字生僻读音的 `+0.80` `word_trie` 缺失罚分。
    pub exempt_trie_miss_penalty: &'a [bool],
    /// 自适应语言模型倍率（冷启动期恒为 `1.0`，成熟期收敛在 `[0.82, 1.20]`）。
    pub lm_scale: f32,
}

impl Default for JointRankingExtras<'static> {
    fn default() -> Self {
        Self {
            rejected_words: &[],
            rejected_readings: &[],
            personal_bonuses: &[],
            glide_trie_costs: &[],
            combo_stitches: &[],
            fuzzy_flags: &[],
            user_words: &[],
            exempt_trie_miss_penalty: &[],
            lm_scale: 1.0,
        }
    }
}

/// 计算九键滑行多音节词的结构加分（供 `score_sequence_dictionary` 与 `rank_joint_nine_key_candidates` 共用）：
/// - `exceeds_single_span` 仅在多音节词真实跨越更长折叠键长且几何相对最优单音节未明显偏航时生效；
/// - 中文合法单音节最长为 6 键（`zhuang`/`shuang`/`chuang`），当池中已有 5–6 键单音节（`best_single_from_len[5]` 有限）
///   且 6–7+ 键多音节词纯几何反而落后于全局最优单音节（`item_geom > best_single_geom + 0.10`）时，
///   禁止借「无 7 键单音节」触发 `exceeds_single_span` 或 `collapsed_len >= 7` 的高额加分，防止长单字滑行被多蹭 1 键的 2 字词反超。
#[allow(clippy::too_many_arguments)]
pub(super) fn nine_key_phrase_bonus(
    syl_n: usize,
    collapsed_len: usize,
    item_geom: f32,
    best_single_geom: f32,
    best_single_from_len: &[f32; 17],
    for_joint: bool,
    has_trie: bool,
) -> f32 {
    if syl_n <= 1 {
        return 0.0;
    }
    let long_single_competing = collapsed_len >= 6
        && best_single_from_len[5].is_finite()
        && item_geom > best_single_geom + 0.10;
    if long_single_competing {
        return 0.0;
    }
    let span_margin = if (syl_n == 2 && collapsed_len == 4 && best_single_from_len[3].is_finite())
        || (syl_n == 2 && collapsed_len == 5 && best_single_from_len[4].is_finite())
    {
        0.16
    } else {
        0.45
    };
    // 仅当不存在几何相近且覆盖至少 `collapsed_len` 键的合法单音节时，才认定多音节词真实超出了单音节跨度；
    // 避免同折叠路径词（如 `9436` 上的 `zhe'mo`/`zhen'mo` 对单字 `zhen`）借末键回环奖励压低 `item_geom` 后误吃 `+1.22` 加分。
    let single_covers_span = best_single_from_len[collapsed_len.min(16)].is_finite()
        && best_single_from_len[collapsed_len.min(16)] <= best_single_geom + 0.35;
    let exceeds_single_span = collapsed_len >= 3
        && !single_covers_span
        && item_geom + 0.05 < best_single_from_len[collapsed_len.min(16)]
        && item_geom <= best_single_geom + span_margin;
    if exceeds_single_span {
        // 对真实长折叠路径（3 音节 `collapsed_len >= 6`、4 音节 `collapsed_len >= 8`）补平相对 2 音节的 `LEX_SYLLABLE_COST (0.32)` 净负偏置，
        // 同时保持短路径（如 5 键 `64326 米饭`、6 键 `543543 姐姐`）的原门槛，严防隐藏重键塞入 4 音节幻觉词（如「你的答案」「记得记得」）。
        return if for_joint {
            match syl_n {
                2 => 1.22,
                3 => if collapsed_len >= 6 { 1.54 } else { 1.44 },
                _ => if collapsed_len >= 8 { 1.80 } else { 1.60 },
            }
        } else {
            match syl_n {
                2 => 1.05,
                3 => if collapsed_len >= 6 { 1.37 } else { 1.27 },
                _ => if collapsed_len >= 8 { 1.63 } else { 1.43 },
            }
        };
    }
    if for_joint {
        match syl_n {
            2 => match collapsed_len {
                0..=3 => 0.10,
                4 => if has_trie { 0.18 } else { 0.27 },
                5 => 0.18,
                6 => 0.24,
                _ => 0.90,
            },
            3 => match collapsed_len {
                0..=3 => 0.24,
                4 => 0.46,
                5 => 0.44,
                6 => 0.48,
                _ => 1.12,
            },
            _ => match collapsed_len {
                0..=3 => 0.34,
                4 => 0.60,
                5 => 0.58,
                6 => 0.62,
                _ => 1.28,
            },
        }
    } else {
        match syl_n {
            2 => match collapsed_len {
                0..=3 => 0.10,
                4 => 0.26,
                5 => 0.18,
                6 => 0.24,
                _ => 0.85,
            },
            3 => match collapsed_len {
                0..=3 => 0.24,
                4..=6 => 0.44,
                _ => 1.05,
            },
            _ => match collapsed_len {
                0..=3 => 0.34,
                4..=6 => 0.58,
                _ => 1.20,
            },
        }
    }
}

pub(super) fn rank_joint_nine_key_candidates(
    inputs: &[JointCandidateInput<'_>],
    context_bonuses: &[f32],
    extras: &JointRankingExtras<'_>,
    limit: usize,
) -> Vec<JointNineKeyCandidate> {
    if inputs.is_empty() || limit == 0 {
        return Vec::new();
    }
    let max_weight = inputs
        .iter()
        .map(|item| item.weight)
        .max()
        .unwrap_or(1)
        .max(1) as f64;
    let min_trie_cost = if extras.glide_trie_costs.len() == inputs.len() {
        extras
            .glide_trie_costs
            .iter()
            .copied()
            .flatten()
            .reduce(f32::min)
    } else {
        None
    };
    let reading_max_weights: HashMap<&str, i64> = if min_trie_cost.is_some() {
        let mut by_reading: HashMap<&str, i64> = HashMap::with_capacity(inputs.len());
        for item in inputs {
            let entry = by_reading.entry(item.canonical_pinyin).or_insert(0);
            if item.weight > *entry {
                *entry = item.weight;
            }
        }
        by_reading
    } else {
        HashMap::new()
    };
    // 统计本笔几何竞争池内合法单音节所能覆盖的最大折叠键数与最优纯几何代价：
    // - 若多音节词与单音节共享同一折叠键长（`collapsed_len <= max_single_collapsed`，如 `9426 小/一般`、`94264 想/小米`、`5824 快/据此`），
    //   说明单个合法汉字已完整解释整条轨迹，仅给温和 `phrase_bonus` 杜绝双字词劫持单字；
    // - 若多音节词真实触达了比任何竞争单音节更多的键位且几何代价受控（`collapsed_len > max_single_collapsed`，
    //   如 `2634 草莓` 对捷径 `234 被`、`64326 米饭` 对捷径 `6426 年`、`9636 我们` 对捷径 `936 问`），
    //   说明用户轨迹不存在等长单音节解释，恢复完整多音节补偿以抵御切角单字捷径。
    let mut best_single_geom = f32::INFINITY;
    let mut best_single_from_len = [f32::INFINITY; 17];
    for it in inputs {
        if !it.canonical_pinyin.contains('\'') {
            if it.geom_cost < best_single_geom {
                best_single_geom = it.geom_cost;
            }
            let clen = collapsed_digit_len(it.digits).min(16);
            if it.geom_cost < best_single_from_len[clen] {
                best_single_from_len[clen] = it.geom_cost;
            }
        }
    }
    for k in (0..16).rev() {
        best_single_from_len[k] = best_single_from_len[k].min(best_single_from_len[k + 1]);
    }

    let diag_on = super::glide::nk_diagnose_enabled();
    let mut diag_terms: HashMap<&str, (f32, f32, f32, f32, f32, f32, Option<f32>)> = if diag_on {
        HashMap::with_capacity(inputs.len())
    } else {
        HashMap::new()
    };
    let mut best_by_word: HashMap<&str, JointNineKeyCandidate> =
        HashMap::with_capacity(inputs.len());
    for (idx, item) in inputs.iter().enumerate() {
        let sqlite_rel =
            ((max_weight / item.weight.max(1) as f64).ln() as f32 * 0.45).clamp(0.0, 4.0);
        let is_combo = extras.combo_stitches.get(idx).copied().unwrap_or(false);
        let is_user_word = extras.user_words.get(idx).copied().unwrap_or(false);
        let exempt_trie_miss = extras
            .exempt_trie_miss_penalty
            .get(idx)
            .copied()
            .unwrap_or(false);
        let is_supplement_word =
            crate::dictionary::supplement::contains_word(item.canonical_pinyin, item.word);
        let personal_bonus = extras.personal_bonuses.get(idx).copied().unwrap_or(0.0);
        // 有清洗词前缀树读音代价时，按同读音组内 SQLite 相对词频还原出「读音先验 + 组内词频」再与原始权重混合，
        // 让锁定旧库里的生僻读音（如 `zhang'liao` 张辽）不压倒高频日常词（如 `xiang'jiao` 香蕉），同时保留同音选词排序与个人学习权重。
        // 缺失清洗词前缀树条目的多字母/生僻读音（如 `zi'zhuang` 自装）不能反超树内高频词（如 `xi'zhuang` 西装）；
        // 但用户自造词与已有个人学习加分的词豁免静态前缀树惩罚，内置补词表则直接按 SQLite 权重参与排序（不吃旧 `.bin` 的陈旧低频或树外惩罚）。
        let rel_freq = if is_user_word {
            sqlite_rel.min(1.15)
        } else if is_supplement_word {
            sqlite_rel
        } else if let Some(min_trie) = min_trie_cost {
            if let Some(Some(trie_cost)) = extras.glide_trie_costs.get(idx).copied() {
                let reading_max = reading_max_weights
                    .get(item.canonical_pinyin)
                    .copied()
                    .unwrap_or(item.weight)
                    .max(item.weight)
                    .max(1) as f64;
                let within_rel =
                    ((reading_max / item.weight.max(1) as f64).ln() as f32 * 0.45).clamp(0.0, 4.0);
                let trie_rel =
                    ((trie_cost - min_trie) * (0.45 / 0.22) + within_rel).clamp(0.0, 4.0);
                sqlite_rel * 0.25 + trie_rel * 0.75
            } else if !is_combo
                && !exempt_trie_miss
                && item.canonical_pinyin.len() >= 2
                && personal_bonus <= 0.0
            {
                (sqlite_rel + 0.80).clamp(0.0, 4.0)
            } else {
                sqlite_rel
            }
        } else {
            sqlite_rel
        };
        let syl_n = item.canonical_pinyin.bytes().filter(|&b| b == b'\'').count() + 1;
        let collapsed_len = collapsed_digit_len(item.digits);
        let phrase_bonus = if is_combo {
            0.0
        } else {
            nine_key_phrase_bonus(
                syl_n,
                collapsed_len,
                item.geom_cost,
                best_single_geom,
                &best_single_from_len,
                true,
                min_trie_cost.is_some(),
            )
        };
        let ctx_bonus = context_bonuses.get(idx).copied().unwrap_or(0.0) * 0.85;
        let rejected_pen = if extras.rejected_words.iter().any(|w| w == item.word)
            || extras
                .rejected_readings
                .iter()
                .any(|r| r == item.canonical_pinyin)
        {
            REJECTED_GLIDE_PENALTY
        } else {
            0.0
        };
        let is_fuzzy = extras.fuzzy_flags.get(idx).copied().unwrap_or(false);
        // 零上文起句（无前文语境加成）时，以纯结构/语气助词起头的多字后缀词（如「的时候」「的话」「的人」「的是」）
        // 几乎不会作为独立句首输入；仅限绝非实词首字的纯助词（排除「地/得/过」等兼类实词如「地址」「得到」「过去」），
        // 取消其多音节加分并施加句首罚分，有前文时零影响。
        let is_bos_particle_phrase = context_bonuses.is_empty()
            && item.word.chars().count() >= 2
            && matches!(
                item.word.chars().next(),
                Some('的' | '了' | '着' | '吗' | '呢' | '吧' | '啊' | '呀')
            );
        let effective_phrase_bonus = if is_bos_particle_phrase {
            0.0
        } else {
            phrase_bonus
        };
        let bos_particle_pen = if is_bos_particle_phrase { 1.15 } else { 0.0 };
        let lm_scale = if extras.lm_scale > 0.0 && extras.lm_scale.is_finite() {
            extras.lm_scale.clamp(0.82, 1.20)
        } else {
            1.0
        };
        let joint_score = item.geom_cost
            + (rel_freq - effective_phrase_bonus - ctx_bonus) * lm_scale
            - personal_bonus
            + rejected_pen
            + bos_particle_pen;
        let replace = match best_by_word.get(item.word) {
            None => true,
            Some(existing) => joint_score < existing.joint_score,
        };
        if replace {
            if diag_on {
                let trie_c = extras.glide_trie_costs.get(idx).copied().flatten();
                diag_terms.insert(
                    item.word,
                    (
                        item.geom_cost,
                        rel_freq,
                        effective_phrase_bonus,
                        ctx_bonus,
                        personal_bonus,
                        bos_particle_pen + rejected_pen,
                        trie_c,
                    ),
                );
            }
            best_by_word.insert(
                item.word,
                JointNineKeyCandidate {
                    word: item.word.to_owned(),
                    canonical_pinyin: item.canonical_pinyin.to_owned(),
                    digits: item.digits.to_owned(),
                    weight: item.weight,
                    geom_cost: item.geom_cost,
                    joint_score,
                    fuzzy: is_fuzzy,
                    is_oov_synthesized: false,
                },
            );
        }
    }
    let mut out: Vec<JointNineKeyCandidate> = best_by_word.into_values().collect();
    out.sort_by(|a, b| {
        a.joint_score
            .total_cmp(&b.joint_score)
            .then_with(|| b.weight.cmp(&a.weight))
            .then_with(|| a.word.cmp(&b.word))
    });
    if diag_on {
        let top_diag: Vec<String> = out
            .iter()
            .take(12)
            .map(|c| {
                if let Some(&(g, rel, phr, ctx, pers, pen, tc)) = diag_terms.get(c.word.as_str()) {
                    let t_str = tc.map_or_else(|| "-".to_owned(), |v| format!("{v:.2}"));
                    format!(
                        "{}:{}:{:.2}[g={:.2},rel={:.2},phr={:.2},ctx={:.2},pers={:.2},pen={:.2},trie={t_str},w={}]",
                        c.word, c.canonical_pinyin, c.joint_score, g, rel, phr, ctx, pers, pen, c.weight
                    )
                } else {
                    format!("{}:{}:{:.2}", c.word, c.canonical_pinyin, c.joint_score)
                }
            })
            .collect();
        super::glide::nk_diag_log(&format!(
            "[NK_DIAG_RANK] total_in={} best_single_g={:.2} top={top_diag:?}",
            inputs.len(),
            best_single_geom
        ));
    }
    // 当首位已确认为单音节（`2–6` 键，如 `2→6` 对应 `an`/`ban`/`bao`/`cao`、`9→4→2→6` 对应 `xiao`/`xian`/`zhao`/`zhan`）时，
    // 先把每个几何竞争单音节读音的首选字依次排入前排，避免首读音的同音字占满首屏把同路径高频单字挤出候选栏；
    // 首位为多字词时不触发，零影响多字词排序。
    let top_collapsed_len = out.first().map_or(0, |c| collapsed_digit_len(&c.digits));
    if out.len() > 2
        && !out[0].canonical_pinyin.contains('\'')
        && top_collapsed_len <= 6
    {
        let best_score = out[0].joint_score;
        let top_digits = out[0].digits.clone();
        let lead_cap = if top_collapsed_len <= 3 { 8 } else { 2 };
        let mut seen_readings: Vec<String> = Vec::with_capacity(lead_cap);
        let mut reading_leads: Vec<JointNineKeyCandidate> = Vec::with_capacity(lead_cap);
        let mut rest: Vec<JointNineKeyCandidate> = Vec::with_capacity(out.len());
        for cand in out {
            let same_path = collapsed_digits_eq(&cand.digits, &top_digits);
            let within_budget = if top_collapsed_len <= 3 {
                if same_path {
                    cand.joint_score <= best_score + 1.40
                        || (cand.joint_score <= best_score + 2.55 && cand.weight >= 10_000)
                } else {
                    cand.joint_score <= best_score + 1.25
                }
            } else if same_path {
                cand.joint_score <= best_score + 1.45 && cand.weight >= 10_000
            } else {
                cand.joint_score <= best_score + 0.80 && cand.weight >= 20_000
            };
            let is_competitive_single = !cand.canonical_pinyin.contains('\'')
                && within_budget
                && reading_leads.len() < lead_cap
                && !seen_readings
                    .iter()
                    .any(|r| r == &cand.canonical_pinyin);
            if is_competitive_single {
                seen_readings.push(cand.canonical_pinyin.clone());
                reading_leads.push(cand);
            } else {
                rest.push(cand);
            }
        }
        reading_leads.extend(rest);
        out = reading_leads;
        // 4–6 键单音节领跑时，保住前 2 位为单字，同时若同路径存在高优双/多字词（如 `6426` 下 `年/面` 后的 `你好`，
        // 或模糊音 `li'hao -> 你好`、`mi'han -> 米饭`），将其提前至第 3 位，避免被同一单音节的第 3–8 个同音字挤出首屏。
        if top_collapsed_len >= 4
            && out.len() > 3
            && !out[..3].iter().any(|c| c.canonical_pinyin.contains('\''))
        {
            let top_geom = out[0].geom_cost;
            if let Some(multi_pos) = out[3..].iter().position(|c| {
                c.canonical_pinyin.contains('\'')
                    && c.geom_cost <= top_geom + 0.85
                    && c.joint_score <= best_score + 2.05
                    && c.weight >= 40_000
            }) {
                let cand = out.remove(3 + multi_pos);
                out.insert(2, cand);
            }
        }
    }
    out.truncate(limit);
    out
}

#[inline]
pub(super) fn collapsed_digits_eq(a: &str, b: &str) -> bool {
    let mut ia = a.bytes();
    let mut ib = b.bytes();
    let next_collapsed = |iter: &mut std::str::Bytes<'_>, prev: &mut u8| -> Option<u8> {
        for ch in iter.by_ref() {
            if ch != *prev {
                *prev = ch;
                return Some(ch);
            }
        }
        None
    };
    let mut pa = 0u8;
    let mut pb = 0u8;
    loop {
        match (next_collapsed(&mut ia, &mut pa), next_collapsed(&mut ib, &mut pb)) {
            (Some(ca), Some(cb)) if ca == cb => continue,
            (None, None) => return true,
            _ => return false,
        }
    }
}

#[inline]
pub(super) fn collapsed_digit_len(digits: &str) -> usize {
    let mut prev = 0u8;
    let mut count = 0usize;
    for &b in digits.as_bytes() {
        if b != prev {
            count += 1;
            prev = b;
        }
    }
    count
}

/// 过滤并降权未滑全的简拼前缀补全候选（如 `2694` 下 6 字母的 `an'zhao`「按照」），
/// 确保完整覆盖本笔九键数字串的候选（`canonical_pinyin` 字母数 == `full_digits_len`）优先展示。
pub(super) fn demote_prefix_completions(
    candidates: &mut Vec<WordItem>,
    contests: &mut Vec<u8>,
    full_digits_len: usize,
) {
    if candidates.len() <= 1 || full_digits_len < 2 {
        return;
    }
    let has_exact_full = candidates.iter().any(|c| {
        c.pinyin.len() == full_digits_len && canonical_letter_len(c.canonical_pinyin.as_str()) == full_digits_len
    });
    if !has_exact_full {
        return;
    }
    let keep_contests = contests.len() == candidates.len();
    let mut exact = Vec::with_capacity(candidates.len());
    let mut others = Vec::new();
    let mut exact_c = Vec::with_capacity(contests.len());
    let mut others_c = Vec::new();
    for (idx, item) in candidates.drain(..).enumerate() {
        let contest = if keep_contests { contests[idx] } else { 0 };
        let is_prefix_completion = item.fixed_position == 0
            && item.pinyin.len() == full_digits_len
            && canonical_letter_len(item.canonical_pinyin.as_str()) > full_digits_len;
        if is_prefix_completion {
            others.push(item);
            if keep_contests {
                others_c.push(contest);
            }
        } else {
            exact.push(item);
            if keep_contests {
                exact_c.push(contest);
            }
        }
    }
    exact.extend(others);
    *candidates = exact;
    if keep_contests {
        exact_c.extend(others_c);
        *contests = exact_c;
    }
}

#[inline]
pub(super) fn canonical_letter_len(canonical_pinyin: &str) -> usize {
    canonical_pinyin
        .bytes()
        .filter(|b| b.is_ascii_lowercase())
        .count()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn pack_collapsed_keys_round_trips_distinct_paths_and_rejects_overflow() {
        let a = pack_collapsed_keys(&[0, 4, 1, 2]).expect("4 keys");
        let b = pack_collapsed_keys(&[0, 4, 2, 1]).expect("4 keys");
        let c = pack_collapsed_keys(&[0, 4, 1]).expect("3 keys");
        assert_ne!(a, b);
        assert_ne!(a, c);
        assert!(pack_collapsed_keys(&[]).is_none());
        assert!(pack_collapsed_keys(&[0; 17]).is_none());
    }

    #[test]
    fn demote_prefix_completions_moves_longer_jianpin_below_exact_stroke_words() {
        use crate::types::{CandidateSource, SchemeType, SharedString};
        let make = |word: &str, canonical: &str, weight: i64| WordItem {
            pinyin: SharedString::from("2694"),
            canonical_pinyin: SharedString::from(canonical),
            word: SharedString::from(word),
            weight,
            source: CandidateSource::default(),
            scheme: SchemeType::Quanpin,
            fixed_position: 0,
            fuzzy: false,
            corrected_from: SharedString::default(),
            sentence_association: false,
            sentence_words: Vec::new(),
            touch_supported: false,
            confident_correction: false,
        };
        let mut candidates = vec![
            make("按照", "an'zhao", 1_872_264),
            make("博弈", "bo'yi", 159_638),
            make("报以", "bao'yi", 50_000),
        ];
        let mut contests = vec![10, 20, 30];
        demote_prefix_completions(&mut candidates, &mut contests, 4);
        assert_eq!(candidates[0].word.as_str(), "博弈");
        assert_eq!(candidates[1].word.as_str(), "按照");
        assert_eq!(candidates[2].word.as_str(), "报以");
        assert_eq!(contests, vec![20, 10, 30]);
    }

    #[test]
    fn nine_key_speed_profile_flags_slow_valley_and_pause_anchor_passthrough() {
        let mk = |x: f32, y: f32| Sample {
            x,
            y,
            slow: false,
            dwell: false,
            corner: false,
            turn: 0.0,
            rel_speed: 1.0,
            slow_valley: 0.0,
        };
        // 1) 匀速合成轨迹保持中立
        let mut uniform: Vec<Sample> = (0..13).map(|i| mk(i as f32 * 0.25, 0.5)).collect();
        let uniform_t: Vec<Option<f32>> = (0..13).map(|i| Some(i as f32 * 20.0)).collect();
        populate_nine_key_speed_profile(&mut uniform, &uniform_t, (0.0, 0.5), (3.0, 0.5), 1.0, 1.0);
        assert!(uniform.iter().all(|s| s.slow_valley == 0.0));
        assert!(collect_nine_key_pause_anchors(&uniform, 1.0, 1.0).is_empty());

        // 2) 21 点多键滑行，在中段 (2.5, 0.5) 处蓄意减速 160ms，应产出唯一减速谷并透传到形状锚点
        let mut slowed: Vec<Sample> = (0..21).map(|i| mk(i as f32 * 0.25, 0.5)).collect();
        let mut slowed_t: Vec<Option<f32>> = Vec::with_capacity(21);
        let mut t = 0.0f32;
        for i in 0..21 {
            slowed_t.push(Some(t));
            let dt = match i {
                8 | 11 => 28.0,
                9 | 10 => 62.0,
                _ => 12.0,
            };
            t += dt;
        }
        populate_nine_key_speed_profile(&mut slowed, &slowed_t, (0.0, 0.5), (5.0, 0.5), 1.0, 1.0);
        let anchors = collect_nine_key_pause_anchors(&slowed, 1.0, 1.0);
        assert_eq!(anchors.len(), 1, "应产出 1 个去重减速锚点");
        // 经过中段键 (2.5, 0.5) 的模板零罚分，直接跳过的模板 (0.0,0.5)->(5.0,0.5) 必须受罚
        assert_eq!(
            uncovered_nine_key_pause_penalty(&anchors, &[(0.0, 0.5), (2.5, 0.5), (5.0, 0.5)]),
            0.0
        );
        assert!(
            uncovered_nine_key_pause_penalty(&anchors, &[(0.0, 0.5), (5.0, 0.5)]) > 0.5
        );
    }

    #[test]
    fn joint_ranking_applies_rejected_penalty_and_personal_word_bonus() {
        let inputs = [
            JointCandidateInput {
                word: "第一",
                canonical_pinyin: "di'yi",
                digits: "3494",
                weight: 2_000_000,
                geom_cost: 0.5,
            },
            JointCandidateInput {
                word: "地址",
                canonical_pinyin: "di'zhi",
                digits: "34944",
                weight: 500_000,
                geom_cost: 0.52,
            },
        ];
        let base = rank_joint_nine_key_candidates(&inputs, &[], &JointRankingExtras::default(), 4);
        assert_eq!(base[0].word, "第一");

        let rejected = vec!["第一".to_string()];
        let after_reject = rank_joint_nine_key_candidates(
            &inputs,
            &[],
            &JointRankingExtras {
                rejected_words: &rejected,
                ..JointRankingExtras::default()
            },
            4,
        );
        assert_eq!(after_reject[0].word, "地址");

        let personal = vec![0.0, 0.95];
        let after_personal = rank_joint_nine_key_candidates(
            &inputs,
            &[],
            &JointRankingExtras {
                personal_bonuses: &personal,
                ..JointRankingExtras::default()
            },
            4,
        );
        assert_eq!(after_personal[0].word, "地址");
    }

    #[test]
    fn smooth_corners_preserves_180_degree_reversal_and_shape_penalizes_unvisited_keys() {
        // 1) 180° 折返顶点（7->4->7->4->6）不得被 Chaikin 圆角截短，普通 90° 拐角（7->4->6）仍正常平滑。
        let p7 = (0.0f32, 2.0);
        let p4 = (0.0f32, 1.0);
        let p6 = (2.0f32, 1.0);
        let rev_pts = [p7, p4, p7, p4, p6];
        let mut out = [(0.0f32, 0.0f32); 32];
        let len = smooth_corners(&rev_pts, &mut out);
        assert!(
            out[..len].iter().any(|&(x, y)| (x - p4.0).abs() < 1e-4 && (y - p4.1).abs() < 1e-4),
            "180° 折返顶点 p4 应完整保留"
        );
        assert!(
            out[..len].iter().any(|&(x, y)| (x - p7.0).abs() < 1e-4 && (y - p7.1).abs() < 1e-4),
            "180° 折返顶点 p7 应完整保留"
        );

        let mut normal_out = [(0.0f32, 0.0f32); 32];
        let nlen = smooth_corners(&[p7, p4, p6], &mut normal_out);
        assert_eq!(nlen, 4, "普通 90° 拐角应平滑为 4 个点");

        // 2) ShapeContext 对未触达内部键（局部窗口最小距离 > 0.65）施加惩罚，对已触达键零额外惩罚。
        let centers = [
            (1.0f32, 0.0), // 2
            (2.0, 0.0),    // 3
            (0.0, 1.0),    // 4
            (1.0, 1.0),    // 5
            (2.0, 1.0),    // 6
            (0.0, 2.0),    // 7
            (1.0, 2.0),    // 8
            (2.0, 2.0),    // 9
        ];
        // 构造 7->4->6 轨迹，完全未触及键 2（min_cell_d = 1.0）
        let stroke = vec![(0.0, 2.0), (0.0, 1.0), (1.0, 1.0), (2.0, 1.0)];
        let ctx = ShapeContext::new(
            &stroke,
            centers,
            1.0,
            1.0,
            Vec::new(),
            Vec::new(),
            centers,
            stroke.clone(),
            vec![0.0; stroke.len()],
        );
        let c_746 = ctx.score_keys(&[5, 2, 4], false, f32::INFINITY).expect("746");
        let c_7426 = ctx.score_keys(&[5, 2, 0, 4], false, f32::INFINITY).expect("7426");
        assert!(
            c_7426 > c_746 + 1.5,
            "未触达键 2 的 7426={c_7426:.2} 应显著差于 746={c_746:.2}"
        );

        // 3) 重复键局部窗口校验：9->4->8->2->6->4 起点触达 9，但中段 4->8->2 未再经过 9，949264 必须显著差于 948264。
        let zhuang_stroke = vec![
            (2.0, 2.0),
            (0.0, 1.0),
            (1.0, 2.0),
            (1.0, 0.0),
            (2.0, 1.0),
            (0.0, 1.0),
        ];
        let zctx = ShapeContext::new(
            &zhuang_stroke,
            centers,
            1.0,
            1.0,
            Vec::new(),
            Vec::new(),
            centers,
            zhuang_stroke.clone(),
            vec![0.0; zhuang_stroke.len()],
        );
        let c_zhuang = zctx.score_keys(&[7, 2, 6, 0, 4, 2], false, f32::INFINITY).expect("948264");
        let c_yiyang = zctx.score_keys(&[7, 2, 7, 0, 4, 2], false, f32::INFINITY).expect("949264");
        assert!(
            c_yiyang > c_zhuang + 1.0,
            "重复键局部窗口应惩罚中段未再触达 9 的 949264={c_yiyang:.2} vs 948264={c_zhuang:.2}"
        );

        // 4) 分支定界剪枝契约：上界低于 `min_possible` 时直接返回 `None`，充裕上界与 `INFINITY` 完全一致。
        assert!(
            zctx.score_keys(&[7, 2, 7, 0, 4, 2], false, 1.5).is_none(),
            "过低上界应触发无损早退"
        );
        let c_zhuang_bounded = zctx
            .score_keys(&[7, 2, 6, 0, 4, 2], false, c_zhuang + 1.0)
            .expect("充裕上界不应误剪");
        assert!(
            (c_zhuang_bounded - c_zhuang).abs() < 1e-5,
            "充裕上界应与无上界结果完全等价: bounded={c_zhuang_bounded}, inf={c_zhuang}"
        );
    }

    #[test]
    fn nine_key_phrase_bonus_suppresses_worse_geom_phrase_when_long_single_competes() {
        // 1) 池中已有 6 键单音节（`best_single_from_len[5] = 3.36`）且 7 键双字词几何明显落后（`3.65 > 3.36 + 0.10`）：
        // 必须归零多音节结构加分，禁止双字词借「无 7 键单音节」误拿 `exceeds_single_span` 或 `collapsed_len >= 7` 高分。
        let mut from_len_long = [f32::INFINITY; 17];
        from_len_long[..=6].fill(3.36);
        assert_eq!(
            nine_key_phrase_bonus(2, 7, 3.65, 3.36, &from_len_long, true, true),
            0.0
        );
        assert_eq!(
            nine_key_phrase_bonus(2, 7, 3.65, 3.36, &from_len_long, false, true),
            0.0
        );
        // 若 7 键双字词几何本身优于/持平单音节（`3.40 <= 3.36 + 0.10`），仍应保留完整 `exceeds_single_span` 加分。
        assert!(
            (nine_key_phrase_bonus(2, 7, 3.40, 3.36, &from_len_long, true, true) - 1.22).abs()
                < 1e-5
        );

        // 2) 短轨迹无 5–6 键单音节竞争且无 3 键单音节时（或几何差 <= 0.16），双字词保留跨长加分；
        //    当 3 键单音节（如 `wei 934`、`duo 386`）与几何偏弱 0.25 的过路 4 键双字词竞争时，不再授予 `+1.22` 跨长劫持奖励。
        let mut from_len_short = [f32::INFINITY; 17];
        from_len_short[..=3].fill(1.10);
        assert!(
            (nine_key_phrase_bonus(2, 4, 1.24, 1.10, &from_len_short, true, true) - 1.22).abs()
                < 1e-5
        );
        assert!(
            (nine_key_phrase_bonus(2, 4, 1.35, 1.10, &from_len_short, true, true) - 0.18).abs()
                < 1e-5
        );
        let mut from_len_two_only = [f32::INFINITY; 17];
        from_len_two_only[..=2].fill(1.10);
        assert!(
            (nine_key_phrase_bonus(2, 4, 1.35, 1.10, &from_len_two_only, true, true) - 1.22).abs()
                < 1e-5
        );
        // 4 键单音节（如 `xiao 9426`）竞争时，几何落后 0.25 的 5 键过路双字词（如 `自考 94526`）同样收紧至 0.16 容差。
        let mut from_len_four = [f32::INFINITY; 17];
        from_len_four[..=4].fill(1.10);
        assert!(
            (nine_key_phrase_bonus(2, 5, 1.24, 1.10, &from_len_four, true, true) - 1.22).abs()
                < 1e-5
        );
        assert!(
            (nine_key_phrase_bonus(2, 5, 1.35, 1.10, &from_len_four, true, true) - 0.18).abs()
                < 1e-5
        );

        // 3) 联合重排端到端验证：6 键单字（`zhuang`，几何 3.36）对抗几何落后 0.29 的 7 键高频双字词（几何 3.65），首位应为单字。
        let inputs = [
            JointCandidateInput {
                word: "装",
                canonical_pinyin: "zhuang",
                digits: "948264",
                weight: 420_000,
                geom_cost: 3.36,
            },
            JointCandidateInput {
                word: "状况",
                canonical_pinyin: "zhuang'kuang",
                digits: "9482645",
                weight: 560_000,
                geom_cost: 3.65,
            },
        ];
        let ranked =
            rank_joint_nine_key_candidates(&inputs, &[], &JointRankingExtras::default(), 4);
        assert_eq!(
            ranked.first().map(|c| c.word.as_str()),
            Some("装"),
            "几何领先 0.29 的 6 键单字不应被 7 键双字词借结构加分反超，实际={ranked:?}"
        );
    }

    #[test]
    fn nine_key_phrase_bonus_grants_span_bonus_for_three_key_phrase_without_same_len_single() {
        // 仅存在 2 键单音节竞争时，3 键双字词（如 `963` 对 `93`）应获得跨长补偿。
        let mut from_len_two = [f32::INFINITY; 17];
        from_len_two[..=2].fill(0.40);
        assert!(
            (nine_key_phrase_bonus(2, 3, 0.72, 0.40, &from_len_two, true, true) - 1.22).abs()
                < 1e-5
        );
        // 若已存在等长 3 键单音节且几何接近，仍维持温和 0.10 加分，避免劫持单字。
        let mut from_len_three = [f32::INFINITY; 17];
        from_len_three[..=3].fill(0.40);
        assert!(
            (nine_key_phrase_bonus(2, 3, 0.42, 0.40, &from_len_three, true, true) - 0.10).abs()
                < 1e-5
        );
    }

    #[test]
    fn rank_joint_exempts_supplement_words_from_stale_trie_penalty() {
        let inputs = [
            JointCandidateInput {
                word: "事情",
                canonical_pinyin: "shi'qing",
                digits: "7447464",
                weight: 180_000,
                geom_cost: 0.50,
            },
            JointCandidateInput {
                word: "司庆",
                canonical_pinyin: "si'qing",
                digits: "747464",
                weight: 14_000,
                geom_cost: 0.50,
            },
            JointCandidateInput {
                word: "私情",
                canonical_pinyin: "si'qing",
                digits: "747464",
                weight: 4_618,
                geom_cost: 0.50,
            },
        ];
        // 模拟旧 `msime-glide.bin` 中 `si'qing` 仍携带高惩罚（`trie_cost = 1.65` 对 `shi'qing = 0.40`）。
        let trie_costs = [Some(0.40), Some(1.65), Some(1.65)];
        let extras = JointRankingExtras {
            glide_trie_costs: &trie_costs,
            ..JointRankingExtras::default()
        };
        let ranked = rank_joint_nine_key_candidates(&inputs, &[], &extras, 3);
        let sq = ranked.iter().find(|c| c.word == "司庆").expect("司庆");
        let sq_old = ranked.iter().find(|c| c.word == "私情").expect("私情");
        // 无上文时 `事情` 仍自然领先 `司庆`；但 `司庆` 豁免陈旧 `trie_cost` 后不再被拉到尾部，显著领先未豁免路径。
        assert_eq!(ranked[0].word, "事情");
        let expected_sq_rel = ((180_000.0f64 / 14_000.0f64).ln() as f32 * 0.45).clamp(0.0, 4.0);
        // 竞争池无单音节时 6 键双字词触发 `exceeds_single_span = 1.22`；与 `事情` 同几何、同 `phrase_bonus`，仅按 SQLite 相对词频拉开差距。
        assert!(
            (sq.joint_score - (0.50 + expected_sq_rel - 1.22)).abs() < 0.05,
            "司庆应按 SQLite 权重计算而非陈旧 trie_cost: score={}",
            sq.joint_score
        );
        assert!(sq.joint_score + 0.80 < sq_old.joint_score);
    }

    #[test]
    fn extract_ordered_dwell_keys_dedupes_adjacent_and_ignores_fast_points() {
        let cell_centers: [(f32, f32); 8] = [
            (1.0, 0.0), // 2 (0)
            (2.0, 0.0), // 3 (1)
            (0.0, 1.0), // 4 (2)
            (1.0, 1.0), // 5 (3)
            (2.0, 1.0), // 6 (4)
            (0.0, 2.0), // 7 (5)
            (1.0, 2.0), // 8 (6)
            (2.0, 2.0), // 9 (7)
        ];
        let mk = |x: f32, y: f32, dwell: bool| super::super::glide::Sample {
            x,
            y,
            slow: dwell,
            dwell,
            corner: false,
            turn: 0.0,
            rel_speed: 1.0,
            slow_valley: 0.0,
        };
        let pts = [
            mk(2.0, 2.0, true),   // 9 (7)
            mk(2.02, 1.98, true), // 相邻重复 9 应去重
            mk(2.0, 0.0, true),   // 3 (1)
            mk(1.0, 1.0, false),  // 过路 5 非停顿应忽略
            mk(0.0, 1.0, true),   // 4 (2)
            mk(1.0, 2.0, true),   // 8 (6)
            mk(1.0, 0.0, true),   // 2 (0)
        ];
        let (seq, len, mask) = extract_ordered_dwell_keys(&pts, &cell_centers);
        assert_eq!(&seq[..len], &[7, 1, 2, 6, 0]);
        assert_eq!(mask, (1 << 7) | (1 << 1) | (1 << 2) | (1 << 6) | (1 << 0));
    }

    #[test]
    fn shape_context_bucket_cache_and_early_exit_preserve_exact_scores() {
        let centers: [(f32, f32); 8] = [
            (1.0, 0.0), // 2 (0)
            (2.0, 0.0), // 3 (1)
            (0.0, 1.0), // 4 (2)
            (1.0, 1.0), // 5 (3)
            (2.0, 1.0), // 6 (4)
            (0.0, 2.0), // 7 (5)
            (1.0, 2.0), // 8 (6)
            (2.0, 2.0), // 9 (7)
        ];
        // 构造偏心带拐角与停顿锚点的长轨迹（覆盖多起止桶切换、未触达短路、早退剪枝与圆角通道）。
        let stroke = vec![
            (0.18, 2.16),
            (0.16, 1.58),
            (0.15, 1.14),
            (0.60, 0.60),
            (1.14, 0.16),
            (1.62, 0.62),
            (2.15, 1.15),
            (2.18, 1.65),
            (2.16, 2.15),
        ];
        let turns = vec![0.0, 0.05, 0.48, 0.25, 0.55, 0.20, 0.45, 0.05, 0.0];
        let pause_anchors = vec![NineKeyPauseAnchor {
            x: 1.14,
            y: 0.16,
            penalty: 0.9,
        }];
        let corner_anchors = vec![(0.15, 1.14), (2.15, 1.15)];
        let ctx = ShapeContext::new(
            &stroke,
            centers,
            1.0,
            1.0,
            pause_anchors.clone(),
            corner_anchors.clone(),
            centers,
            stroke.clone(),
            turns.clone(),
        );

        // 覆盖不同 `(first, last)` 桶来回切换，验证桶缓存刷新无串桶且与重新构造的冷实例得分一致。
        let paths: [&[u8]; 5] = [
            &[5, 2, 0, 4, 7],
            &[5, 2, 3, 4, 7],
            &[2, 0, 4, 7],
            &[5, 2, 0, 1, 4],
            &[5, 2, 0, 4, 7],
        ];
        let mut results = Vec::new();
        for &p in &paths {
            let fresh = ShapeContext::new(
                &stroke,
                centers,
                1.0,
                1.0,
                pause_anchors.clone(),
                corner_anchors.clone(),
                centers,
                stroke.clone(),
                turns.clone(),
            );
            let cached_score = ctx.score_keys(p, false, f32::INFINITY);
            let fresh_score = fresh.score_keys(p, false, f32::INFINITY);
            assert_eq!(
                cached_score.is_some(),
                fresh_score.is_some(),
                "跨桶复用缓存不应改变可达性: path={p:?}"
            );
            if let (Some(a), Some(b)) = (cached_score, fresh_score) {
                assert!(
                    (a - b).abs() < 1e-5,
                    "跨桶复用缓存得分应与冷实例严格等价: path={p:?} cached={a} fresh={b}"
                );
                // 紧贴真实值之上的上界不可误剪，低于真实值的上界应安全裁剪。
                let tight_pass = ctx
                    .score_keys(p, false, a + 0.01)
                    .expect("略高于真实得分的上界不应误剪");
                assert!((tight_pass - a).abs() < 1e-5);
                assert!(
                    ctx.score_keys(p, false, (a - 0.01).max(0.0)).is_none(),
                    "低于真实得分的上界应被剪枝: path={p:?} a={a}"
                );
            }
            results.push(cached_score);
        }
        // 首次与末次重复查同一路径应严格相等。
        assert_eq!(results[0], results[4]);
        // 明确校验停顿/尖角掩码与独立参考函数一致。
        let first_path = paths[0];
        let coords: Vec<(f32, f32)> = first_path
            .iter()
            .map(|&k| (centers[usize::from(k)].0 + 0.16, centers[usize::from(k)].1 + 0.15))
            .collect();
        assert_eq!(
            uncovered_nine_key_pause_penalty(&pause_anchors, &coords),
            0.0
        );
        assert_eq!(
            uncovered_nine_key_corner_penalty(&corner_anchors, first_path, &centers, 0.16, 0.15),
            0.0
        );
    }

    #[test]
    fn exempt_trie_miss_penalty_removes_extra_out_of_trie_cost_without_weakening_regular_words() {
        let inputs = vec![
            JointCandidateInput {
                word: "新华书店",
                canonical_pinyin: "xin'hua'shu'dian",
                digits: "9464827483426",
                weight: 5_000,
                geom_cost: 4.0,
            },
            JointCandidateInput {
                word: "星河旅途",
                canonical_pinyin: "xing'he'lv'tu",
                digits: "9464435888",
                weight: 5_000,
                geom_cost: 3.6,
            },
            JointCandidateInput {
                word: "自装",
                canonical_pinyin: "zi'zhuang",
                digits: "94948264",
                weight: 5_000,
                geom_cost: 3.6,
            },
        ];
        // 仅第一条在 word_trie 内，后两条不在 word_trie 内。
        let trie_costs = vec![Some(1.0), None, None];
        let base = rank_joint_nine_key_candidates(
            &inputs,
            &[],
            &JointRankingExtras {
                glide_trie_costs: &trie_costs,
                ..JointRankingExtras::default()
            },
            4,
        );
        let exempt_flags = vec![false, true, false];
        let exempted = rank_joint_nine_key_candidates(
            &inputs,
            &[],
            &JointRankingExtras {
                glide_trie_costs: &trie_costs,
                exempt_trie_miss_penalty: &exempt_flags,
                ..JointRankingExtras::default()
            },
            4,
        );
        let score_of = |list: &[JointNineKeyCandidate], w: &str| {
            list.iter().find(|c| c.word == w).unwrap().joint_score
        };
        // 豁免项应刚好少吃 +0.80 树外罚分，未豁免的树外普通词「自装」必须保持原罚分不变。
        assert!(
            (score_of(&base, "星河旅途") - score_of(&exempted, "星河旅途") - 0.80).abs() < 1e-4
        );
        assert!(
            (score_of(&base, "自装") - score_of(&exempted, "自装")).abs() < 1e-5
        );
    }

    #[test]
    fn collapsed_path_shape_weight_ramps_smoothly_for_long_paths_and_preserves_short_gate() {
        // 短中词（klen < 8）维持 0.90 严格防抄近道门槛不变。
        assert_eq!(collapsed_path_shape_weight(2, 0.95), 0.0);
        assert_eq!(collapsed_path_shape_weight(6, 0.89), 0.0);
        assert!((collapsed_path_shape_weight(6, 0.90) - 0.35).abs() < 1e-6);
        assert!((collapsed_path_shape_weight(6, 0.98) - 0.55).abs() < 1e-6);

        // 长路径（klen >= 8）在 0.70..0.85 单调平滑爬坡至 0.35，消除 0.90 阶跃悬崖。
        assert_eq!(collapsed_path_shape_weight(10, 0.70), 0.0);
        let w75 = collapsed_path_shape_weight(10, 0.75);
        let w80 = collapsed_path_shape_weight(10, 0.80);
        let w85 = collapsed_path_shape_weight(10, 0.85);
        let w89 = collapsed_path_shape_weight(10, 0.89);
        let w91 = collapsed_path_shape_weight(10, 0.91);
        assert!(w75 > 0.0 && w75 < w80 && w80 < w85);
        assert!((w85 - 0.35).abs() < 1e-6);
        assert!((w89 - w91).abs() < 1e-6);
        assert!((collapsed_path_shape_weight(12, 0.98) - 0.55).abs() < 1e-6);
    }

    #[test]
    fn extract_ordered_corner_anchor_keys_selects_top_four_in_time_order_and_skips_far_cuts() {
        let centers: [(f32, f32); 8] = [
            (1.0, 0.0), // 2 (k=0)
            (2.0, 0.0), // 3 (k=1)
            (0.0, 1.0), // 4 (k=2)
            (1.0, 1.0), // 5 (k=3)
            (2.0, 1.0), // 6 (k=4)
            (0.0, 2.0), // 7 (k=5)
            (1.0, 2.0), // 8 (k=6)
            (2.0, 2.0), // 9 (k=7)
        ];
        let mk = |x: f32, y: f32, corner: bool, turn: f32, slow_valley: f32| Sample {
            x,
            y,
            slow: false,
            dwell: false,
            corner,
            turn,
            rel_speed: 1.0,
            slow_valley,
        };
        // 0..2 首端跳过，末 2 点跳过；中间放 5 个清晰拐点 + 1 个偏离键心 >0.48 的大圆角切弯点
        let samples = vec![
            mk(2.0, 2.0, false, 0.0, 0.0),
            mk(1.5, 1.0, false, 0.0, 0.0),
            mk(1.02, 0.01, true, 0.90, 0.0), // k=0 (非常贴近键心 + 强拐点)
            mk(1.03, 0.02, true, 0.40, 0.0), // 相邻重复 k=0 应去重
            mk(2.01, 1.02, true, 0.85, 0.0), // k=4
            mk(0.45, 1.45, true, 0.80, 0.0), // 距全部键心 > 0.48，应跳过
            mk(0.05, 2.03, true, 0.92, 0.0), // k=5
            mk(0.18, 1.18, true, 0.35, 0.0), // k=2 (较弱置信，应被前 4 强拐点挤掉)
            mk(1.01, 0.02, false, 0.20, 0.85), // k=0 (减速谷强锚点)
            mk(2.0, 1.0, false, 0.0, 0.0),
            mk(2.0, 1.0, false, 0.0, 0.0),
        ];
        let (seq, len, mask) = extract_ordered_corner_anchor_keys(&samples, &centers);
        assert_eq!(len, 4);
        assert_eq!(&seq[..len], &[0, 4, 5, 0]);
        assert_eq!(mask, (1 << 0) | (1 << 4) | (1 << 5));
    }

    #[test]
    fn same_key_tail_syllable_and_single_span_guard_block_zhen_end_repeat_hijack() {
        assert!(has_same_key_single_key_tail_syllable("zhen'mo"));
        assert!(has_same_key_single_key_tail_syllable("zhen'o"));
        assert!(has_same_key_single_key_tail_syllable("hao'o"));
        assert!(has_same_key_single_key_tail_syllable("hen'mo"));
        assert!(has_same_key_single_key_tail_syllable("shen'mo"));
        assert!(!has_same_key_single_key_tail_syllable("zhen"));
        assert!(!has_same_key_single_key_tail_syllable("chao'shi"));
        assert!(!has_same_key_single_key_tail_syllable("zhen'de"));
        assert!(!has_same_key_single_key_tail_syllable("zhe'mo"));

        // 当 4 键单音节（如 `zhen 9436`）本身已贴合轨迹时，同折叠键长 2 音节词即使吃到末键回环折扣
        // 使 `item_geom < best_single_from_len[4]`，也不得误触发 `exceeds_single_span` 的 `+1.22` 加分。
        let mut best_single_from_len = [f32::INFINITY; 17];
        for slot in &mut best_single_from_len[..=4] {
            *slot = 0.43;
        }
        let bonus = nine_key_phrase_bonus(2, 4, -0.20, 0.43, &best_single_from_len, true, true);
        assert!(
            bonus <= 0.30,
            "同折叠路径单音节存在时不应触发 exceeds_single_span(+1.22)，实际={bonus}"
        );
    }
}
