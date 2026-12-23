//! 26 键滑行轨迹的局部曲率与连续速度特征：
//! - 多尺度转角强度（`±2` / `±4` 弦窗）同时覆盖尖锐拐点与 15%–30% 圆角切弯，供 `Decoder` 在中段拐点放宽对齐尺度、保持起止点严格锚定；
//! - 基于 `±2` 重采样点（约 1 键跨度）平滑相对速度区分「蓄意减速经过」（实录约 `0.37–0.55×` 中位速度、耗时 `>= 75ms`）与「高速路过」（`>= 1.50×` 中位速度），对无时间戳或匀速合成轨迹自动零影响。

use super::{GlidePoint, Sample, CORNER_COS_THRESHOLD, ENDPOINT_EXEMPT_RADIUS, SKIPPED_DWELL_COST};

/// 形状通道判定某候选词是否「覆盖」了轨迹停顿/减速锚点的最大键距（键宽单位）；小于相邻键中心距 `1.0`，避免邻键冒领。
pub(super) const PAUSE_ANCHOR_COVER_RADIUS_SQ: f32 = 0.75 * 0.75;
/// 合并相近停顿/减速锚点的去重半径平方（键宽单位）。
const PAUSE_ANCHOR_MERGE_RADIUS_SQ: f32 = 0.65 * 0.65;

/// 轨迹中段经去重后的蓄意停顿/减速锚点，供形状通道与位置通道共享同一停顿约束，避免 `t.min(s)` 抹平跳过停顿的罚分。
#[derive(Debug, Clone, Copy)]
pub(super) struct PauseAnchor {
    pub(super) x: f32,
    pub(super) y: f32,
    pub(super) penalty: f32,
}

/// 从重采样点收集去重后的中段停顿/减速锚点（无时间戳或匀速合成轨迹返回空列表，零开销）。
#[cfg_attr(not(test), allow(dead_code))]
pub(super) fn collect_pause_anchors(samples: &[Sample]) -> Vec<PauseAnchor> {
    collect_pause_anchors_scaled(samples, 1.0)
}

/// 从重采样点收集去重后的中段停顿锚点：`slow_valley_scale` 控制相对速度减速谷的权重缩放
/// （短/中轨迹为 `1.0`；超长多转折轨迹衰减，避免跨音节思考减速覆盖主几何与词频，同时保留真实 `dwell`）。
pub(super) fn collect_pause_anchors_scaled(
    samples: &[Sample],
    slow_valley_scale: f32,
) -> Vec<PauseAnchor> {
    let mut anchors: Vec<PauseAnchor> = Vec::new();
    for s in samples {
        let penalty = if s.dwell {
            SKIPPED_DWELL_COST
        } else if slow_valley_scale > 0.0 && s.slow_valley > 0.0 {
            s.slow_valley * SKIPPED_SLOW_VALLEY_COST * slow_valley_scale
        } else {
            0.0
        };
        if penalty <= 0.0 {
            continue;
        }
        if let Some(existing) = anchors.iter_mut().find(|a| {
            (a.x - s.x).powi(2) + (a.y - s.y).powi(2) <= PAUSE_ANCHOR_MERGE_RADIUS_SQ
        }) {
            if penalty > existing.penalty {
                existing.x = s.x;
                existing.y = s.y;
                existing.penalty = penalty;
            }
        } else {
            anchors.push(PauseAnchor {
                x: s.x,
                y: s.y,
                penalty,
            });
        }
    }
    anchors
}

/// 计算候选词模板键位 `coords` 在形状通道中未覆盖轨迹停顿/减速锚点时的总附加罚分。
#[inline]
pub(super) fn uncovered_pause_penalty(anchors: &[PauseAnchor], coords: &[(f32, f32)]) -> f32 {
    if anchors.is_empty() {
        return 0.0;
    }
    let mut total = 0.0f32;
    for anchor in anchors {
        let covered = coords.iter().any(|&(cx, cy)| {
            (cx - anchor.x).powi(2) + (cy - anchor.y).powi(2) <= PAUSE_ANCHOR_COVER_RADIUS_SQ
        });
        if !covered {
            total += anchor.penalty;
        }
    }
    total
}

/// 中段拐点对齐尺度放宽系数：`turn == 0`（直线）倍率 1.0，`turn == 0.5`（90°）倍率 `1.38`，`turn == 1.0`（180° 折返）倍率 `1.75`。
pub(super) const CORNER_ALIGN_RELAX: f32 = 0.75;
/// 判定中段急转拐点减速区的局部转角阈值（约 85° 折弯，与 `Decoder::limit_at` 一致）。
pub(super) const CORNER_BRAKING_TURN_THRESHOLD: f32 = 0.45;
/// 急转拐点减速区的采样半窗（±3 点 ≈ ±0.75 键宽），覆盖人手入弯制动到出弯加速区间。
const CORNER_BRAKING_WINDOW: usize = 3;

/// 判断采样点 `idx` 是否位于急转拐点减速区内：
/// 物理上人手在急转/折返处必然减速，且圆角切弯会把速度极小值内缩到偏离目标键 0.8–2.6 键的位置；
/// 仅在直线/平缓弧段上的减速或停留才是区分共线中段键的蓄意信号。
#[inline]
pub(super) fn in_corner_braking_zone(samples: &[Sample], idx: usize) -> bool {
    if samples.is_empty() || idx >= samples.len() {
        return false;
    }
    let lo = idx.saturating_sub(CORNER_BRAKING_WINDOW);
    let hi = (idx + CORNER_BRAKING_WINDOW).min(samples.len() - 1);
    samples[lo..=hi]
        .iter()
        .any(|s| s.turn >= CORNER_BRAKING_TURN_THRESHOLD)
}
/// 判定中段高速路过的相对速度门槛（相对整笔中位速度）。
pub(super) const FAST_PASS_SPEED_RATIO: f32 = 1.50;
/// 高速直线路过键位的对齐额外罚分系数（上界钳位到 `2.0 * FAST_PASS_ALIGN_PENALTY`）。
pub(super) const FAST_PASS_ALIGN_PENALTY: f32 = 0.28;
/// 计算采样点的高速直线路过罚分：拐点处按 `turn` 衰减至 `0.35`，直线段全额生效。
#[inline]
pub(super) fn fast_pass_penalty(sample: &Sample) -> f32 {
    if sample.rel_speed > FAST_PASS_SPEED_RATIO {
        let excess = (sample.rel_speed - FAST_PASS_SPEED_RATIO).min(2.0);
        cost_fast_pass(excess)
    } else {
        0.0
    }
}

#[inline]
fn cost_fast_pass(excess: f32) -> f32 {
    excess * FAST_PASS_ALIGN_PENALTY
}
/// 跳过中段蓄意减速谷（局部速度极小值且跨 1 键耗时达到门槛）时的最大附加罚分。
pub(super) const SKIPPED_SLOW_VALLEY_COST: f32 = 1.15;

/// 宽弦（`±4` 步，约 1 键）圆角拐点检测的余弦阈值（约 72°），捕获被切角或圆弧化的真实拐点。
const WIDE_CORNER_COS_THRESHOLD: f32 = 0.30;
/// 减速谷判定的相对速度上限（实录人手蓄意经过共线目标键通常在 `0.37–0.55×` 中位速度）。
const SLOW_VALLEY_SPEED_RATIO: f32 = 0.62;
/// 减速谷对应 `±2` 重采样窗（约 1 键）的最短经过耗时（毫秒），过滤短促手抖。
const SLOW_VALLEY_MIN_WINDOW_MS: f32 = 75.0;
/// 启动速度特征所需的整笔最短时长（毫秒）。
const SPEED_FEATURE_MIN_DURATION_MS: f32 = 100.0;

/// 为等距重采样点填充多尺度局部转角强度 `turn`（`0..=1`）并标记尖角/圆角拐点峰值。
pub(super) fn populate_turn_and_corners(samples: &mut [Sample]) {
    let n = samples.len();
    if n < 5 {
        return;
    }
    let mut wide_sharpness = vec![0.0f32; n];
    let mut sharp_peak = vec![0.0f32; n];
    for i in 2..(n - 2) {
        let mut max_turn = 0.0f32;
        if let Some(cos2) = chord_cos(samples, i, 2, 0.30) {
            max_turn = max_turn.max(((1.0 - cos2) * 0.5).clamp(0.0, 1.0));
        }
        if i >= 3 && i + 3 < n {
            if let Some(cos3) = chord_cos(samples, i, 3, 0.45) {
                max_turn = max_turn.max(((1.0 - cos3) * 0.5).clamp(0.0, 1.0));
                if cos3 <= CORNER_COS_THRESHOLD {
                    sharp_peak[i] = 1.0 - cos3;
                }
            }
        }
        if i >= 4 && i + 4 < n {
            if let Some(cos4) = chord_cos(samples, i, 4, 0.55) {
                let turn4 = ((1.0 - cos4) * 0.5).clamp(0.0, 1.0);
                max_turn = max_turn.max(turn4);
                if cos4 <= WIDE_CORNER_COS_THRESHOLD {
                    wide_sharpness[i] = 1.0 - cos4;
                }
            }
        }
        samples[i].turn = max_turn;
    }

    // 保留原有 ±3 尖角 NMS 峰值。
    for i in 3..n.saturating_sub(3) {
        let score = sharp_peak[i];
        if score <= 0.0 {
            continue;
        }
        let lo = i.saturating_sub(3);
        let hi = (i + 3).min(n - 1);
        let is_peak = (lo..=hi)
            .all(|j| j == i || sharp_peak[j] < score || (sharp_peak[j] == score && j > i));
        if is_peak {
            samples[i].corner = true;
        }
    }

    // 补充 ±4 宽弦圆角峰值（仅当附近 ±3 内尚未被尖角标记时生效，避免同一拐点重复计费）。
    for i in 4..n.saturating_sub(4) {
        let score = wide_sharpness[i];
        if score <= 0.0 {
            continue;
        }
        let lo = i.saturating_sub(4);
        let hi = (i + 4).min(n - 1);
        let is_peak = (lo..=hi).all(|j| {
            j == i || wide_sharpness[j] < score || (wide_sharpness[j] == score && j > i)
        });
        if !is_peak {
            continue;
        }
        let near_lo = i.saturating_sub(3);
        let near_hi = (i + 3).min(n - 1);
        if !(near_lo..=near_hi).any(|j| samples[j].corner) {
            samples[i].corner = true;
        }
    }
}

/// 根据重采样点插值得到的时间戳计算平滑相对速度 `rel_speed` 与蓄意减速谷强度 `slow_valley`。
/// 无时间戳、总时长不足或匀速合成轨迹会自动保持 `rel_speed = 1.0`、`slow_valley = 0.0`。
pub(super) fn populate_speed_profile(
    samples: &mut [Sample],
    sample_times_ms: &[Option<f32>],
    head: GlidePoint,
    tail: GlidePoint,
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

    // 预计算重采样弧长，确保速度计算与重采样步长无关。
    let mut arc = vec![0.0f32; n];
    for i in 1..n {
        let dx = samples[i].x - samples[i - 1].x;
        let dy = samples[i].y - samples[i - 1].y;
        arc[i] = arc[i - 1] + (dx * dx + dy * dy).sqrt();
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

    let exempt_sq = ENDPOINT_EXEMPT_RADIUS * ENDPOINT_EXEMPT_RADIUS;
    let mut valley_raw = vec![0.0f32; n];
    for i in 2..(n - 2) {
        let v = local_speed[i];
        if v <= 0.0 {
            continue;
        }
        let d_head = (samples[i].x - head.x).powi(2) + (samples[i].y - head.y).powi(2);
        let d_tail = (samples[i].x - tail.x).powi(2) + (samples[i].y - tail.y).powi(2);
        if d_head <= exempt_sq || d_tail <= exempt_sq {
            continue;
        }
        let ratio = (v / median).clamp(0.1, 4.0);
        samples[i].rel_speed = ratio;
        if !in_corner_braking_zone(samples, i)
            && ratio <= SLOW_VALLEY_SPEED_RATIO
            && window_dt[i] >= SLOW_VALLEY_MIN_WINDOW_MS
        {
            // `ratio` 从 0.62 降到 0.35 线性映射到强度 `0.25..=1.0`。
            let depth = ((SLOW_VALLEY_SPEED_RATIO - ratio) / (SLOW_VALLEY_SPEED_RATIO - 0.35))
                .clamp(0.0, 1.0);
            valley_raw[i] = 0.25 + 0.75 * depth;
        }
    }

    // 对减速谷做 ±4 采样点（约 1 键宽）非极大值抑制，每个蓄意减速键至多触发一个锚点，防止连续多点重复累加罚分。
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

/// 计算单采样点的中段对齐代价（含拐点尺度放宽与高速路过附加罚分）。
#[inline]
pub(super) fn interior_align_cost(dist_sq: f32, align_scale: f32, sample: &Sample) -> f32 {
    let corner_scale = 1.0 + CORNER_ALIGN_RELAX * sample.turn;
    dist_sq / (align_scale * corner_scale) + fast_pass_penalty(sample)
}

/// 切线方向转移分（对标 Gboard `TransitScore`）的角误差死区（弧度，约 29°）与权重。
/// 小于死区的自然圆弧与手抖偏移不计罚分，大角度偏航按角差平方递增，并在拐点处按 `turn` 自动衰减。
pub(super) const TRANSIT_ANGLE_DEADZONE: f32 = 0.50;
pub(super) const TRANSIT_ANGLE_WEIGHT: f32 = 0.14;

/// 将角度差归一化到 `[-π, π]` 区间，返回圆周最短有向夹角。
#[inline]
pub(super) fn wrap_angle_diff(a: f32, b: f32) -> f32 {
    let mut d = a - b;
    let pi = std::f32::consts::PI;
    let two_pi = std::f32::consts::TAU;
    if d > pi {
        d -= two_pi;
    } else if d < -pi {
        d += two_pi;
    }
    d
}

/// 冷启动瞬时共模拇指平移估计：
/// 当轨迹平滑（排除高频随机噪点）且起止采样点均落在各自最近键的清晰内部（`|dx|, |dy| <= 0.36`）且偏移同向时，
/// 提取保守共模平移 `sign * min(|d0|, |d1|)`（上限 `±0.24` 键格），居中轨迹为 `(0, 0)`（零影响），
/// 新用户冷启动或单手切换左右手时首笔即可消除系统性拇指偏移。
pub(super) fn compute_common_mode_shift(
    centers: &[(f32, f32); 26],
    samples: &[Sample],
) -> (f32, f32) {
    if samples.len() < 2 {
        return (0.0, 0.0);
    }
    // 检查相邻重采样步进的局部方向平滑度：真实人手与平滑轨迹在连续 0.25 键步长上方向连贯，
    // 而高频随机抖动轨迹（每点独立随机偏移）的相邻步进夹角均值显著偏高，不误当系统性共模平移。
    if samples.len() >= 6 {
        let mut roughness_sum = 0.0f32;
        let mut steps = 0usize;
        for win in samples.windows(3) {
            let ax = win[1].x - win[0].x;
            let ay = win[1].y - win[0].y;
            let bx = win[2].x - win[1].x;
            let by = win[2].y - win[1].y;
            let al = ax.hypot(ay);
            let bl = bx.hypot(by);
            if al > 1e-4 && bl > 1e-4 {
                let cos = ((ax * bx + ay * by) / (al * bl)).clamp(-1.0, 1.0);
                roughness_sum += 1.0 - cos;
                steps += 1;
            }
        }
        if steps >= 4 && roughness_sum / steps as f32 > 0.22 {
            return (0.0, 0.0);
        }
    }
    let nearest_delta = |pt: &Sample| -> (f32, f32) {
        let mut best_d2 = f32::INFINITY;
        let mut best = (0.0f32, 0.0f32);
        for &(cx, cy) in centers {
            let dx = pt.x - cx;
            let dy = pt.y - cy;
            let d2 = dx * dx + dy * dy;
            if d2 < best_d2 {
                best_d2 = d2;
                best = (dx, dy);
            }
        }
        best
    };
    let (dx0, dy0) = nearest_delta(&samples[0]);
    let (dx1, dy1) = nearest_delta(&samples[samples.len() - 1]);
    let shift_x = if dx0 * dx1 > 0.0 && dx0.abs() <= 0.36 && dx1.abs() <= 0.36 {
        dx0.signum() * dx0.abs().min(dx1.abs()).min(0.24)
    } else {
        0.0
    };
    let shift_y = if dy0 * dy1 > 0.0 && dy0.abs() <= 0.36 && dy1.abs() <= 0.36 {
        dy0.signum() * dy0.abs().min(dy1.abs()).min(0.24)
    } else {
        0.0
    };
    (shift_x, shift_y)
}

/// 预计算逐采样点的物理各向同性切线角，并在低速/小步段与前一帧切线平滑融合防抖（对标 Gboard `TouchSequence`）。
pub(super) fn compute_stabilized_tangents(
    samples: &[Sample],
    iso_x: f32,
    iso_y: f32,
) -> Vec<(f32, bool)> {
    let n = samples.len();
    let mut out = vec![(0.0f32, false); n];
    if n < 2 {
        return out;
    }
    let mut prev_dir: Option<(f32, f32)> = None;
    for i in 0..n {
        // 用 `±2` 采样点宽弦（约半个键宽）估测主行进切向，天然滤除高频采样噪声，同时保留真实转向方向。
        let lo = i.saturating_sub(2);
        let hi = (i + 2).min(n - 1);
        let (ax, ay, bx, by) = (samples[lo].x, samples[lo].y, samples[hi].x, samples[hi].y);
        let vx = (bx - ax) * iso_x;
        let vy = (by - ay) * iso_y;
        let len = vx.hypot(vy);
        if len <= 1e-4 {
            if let Some((px, py)) = prev_dir {
                out[i] = (py.atan2(px), true);
            }
            continue;
        }
        let mut ux = vx / len;
        let mut uy = vy / len;
        // 低速或微小步长下与前一帧切向按步长比例融合，抑制停顿和微抖导致的切线角跳变。
        let step_ratio = (len / 0.70).clamp(0.0, 1.0);
        if let Some((px, py)) = prev_dir {
            if step_ratio < 1.0 {
                let keep_prev = (1.0 - step_ratio) * 0.65;
                let mx = ux * (1.0 - keep_prev) + px * keep_prev;
                let my = uy * (1.0 - keep_prev) + py * keep_prev;
                let mlen = mx.hypot(my);
                if mlen > 1e-4 {
                    ux = mx / mlen;
                    uy = my / mlen;
                }
            }
        }
        prev_dir = Some((ux, uy));
        out[i] = (uy.atan2(ux), true);
    }
    out
}

fn chord_cos(samples: &[Sample], center: usize, span: usize, min_chord: f32) -> Option<f32> {
    let (ax, ay) = (
        samples[center].x - samples[center - span].x,
        samples[center].y - samples[center - span].y,
    );
    let (bx, by) = (
        samples[center + span].x - samples[center].x,
        samples[center + span].y - samples[center].y,
    );
    let a_len = (ax * ax + ay * ay).sqrt();
    let b_len = (bx * bx + by * by).sqrt();
    if a_len < min_chord || b_len < min_chord {
        return None;
    }
    Some(((ax * bx + ay * by) / (a_len * b_len)).clamp(-1.0, 1.0))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn sample(x: f32, y: f32) -> Sample {
        Sample {
            x,
            y,
            dwell: false,
            slow: false,
            corner: false,
            turn: 0.0,
            rel_speed: 1.0,
            slow_valley: 0.0,
        }
    }

    #[test]
    fn turn_and_corners_detect_beveled_right_angle_and_keep_straight_zero() {
        // 构造一条带圆角切弯的 115° 折返轨迹（水平右行后斜切圆角再向左下行），覆盖真实切弯几何
        let pts = [
            (0.0, 0.0),
            (0.25, 0.0),
            (0.50, 0.0),
            (0.75, 0.0),
            (1.00, 0.0),
            (1.25, 0.0),
            (1.40, 0.18),
            (1.42, 0.42),
            (1.30, 0.64),
            (1.18, 0.86),
            (1.06, 1.08),
            (0.94, 1.30),
            (0.82, 1.52),
        ];
        let mut samples: Vec<Sample> = pts.iter().map(|&(x, y)| sample(x, y)).collect();
        populate_turn_and_corners(&mut samples);
        assert!(samples[2].turn < 0.05, "直线段应几乎无转角");
        let peak_turn = samples[5..=8]
            .iter()
            .map(|s| s.turn)
            .fold(0.0f32, f32::max);
        assert!(peak_turn > 0.45, "圆角切弯处应检出明显转角，实测 {peak_turn}");
        assert!(samples.iter().any(|s| s.corner), "圆角切弯应至少触发一个拐点峰值");
    }

    #[test]
    fn speed_profile_stays_neutral_on_constant_speed_and_flags_deliberate_slow_valley() {
        // 匀速直线轨迹：rel_speed 保持 1.0 且不产生减速谷
        let mut uniform: Vec<Sample> = (0..21).map(|i| sample(i as f32 * 0.25, 0.0)).collect();
        let uniform_times: Vec<Option<f32>> = (0..21).map(|i| Some(i as f32 * 10.0)).collect();
        populate_speed_profile(
            &mut uniform,
            &uniform_times,
            GlidePoint { x: 0.0, y: 0.0, time_ms: Some(0) },
            GlidePoint { x: 5.0, y: 0.0, time_ms: Some(200) },
        );
        assert!(uniform.iter().all(|s| s.slow_valley == 0.0));
        assert!(uniform.iter().all(|s| (s.rel_speed - 1.0).abs() < 0.05));

        // 中段减速谷（第 9..12 点明显放慢，单步 45ms；其余快滑每步 10ms）
        let mut varied: Vec<Sample> = (0..21).map(|i| sample(i as f32 * 0.25, 0.0)).collect();
        let mut t = 0.0f32;
        let mut varied_times = Vec::with_capacity(21);
        for i in 0..21 {
            varied_times.push(Some(t));
            t += if (8..=12).contains(&i) { 45.0 } else { 10.0 };
        }
        populate_speed_profile(
            &mut varied,
            &varied_times,
            GlidePoint { x: 0.0, y: 0.0, time_ms: Some(0) },
            GlidePoint { x: 5.0, y: 0.0, time_ms: Some(t as u32) },
        );
        let valleys: Vec<usize> = varied
            .iter()
            .enumerate()
            .filter_map(|(i, s)| (s.slow_valley > 0.5).then_some(i))
            .collect();
        assert_eq!(valleys.len(), 1, "减速谷经 NMS 后应只保留单个锚点");
        assert!((8..=12).contains(&valleys[0]));

        // 对齐代价：拐点放宽，高速路过加罚
        let straight = sample(0.0, 0.0);
        let mut corner = sample(0.0, 0.0);
        corner.turn = 0.8;
        let mut fast = sample(0.0, 0.0);
        fast.rel_speed = 2.5;
        let base = interior_align_cost(0.25, 0.33, &straight);
        assert!(interior_align_cost(0.25, 0.33, &corner) < base);
        assert!(interior_align_cost(0.25, 0.33, &fast) > base);

        // 停顿/减速锚点去重与形状通道未覆盖惩罚
        let anchors = collect_pause_anchors(&varied);
        assert_eq!(anchors.len(), 1);
        let anchor = anchors[0];
        assert_eq!(uncovered_pause_penalty(&anchors, &[(anchor.x, anchor.y)]), 0.0);
        assert!(
            uncovered_pause_penalty(&anchors, &[(0.0, 0.0), (5.0, 0.0)]) > 0.5,
            "未覆盖减速锚点的候选词在形状通道也必须承担停顿惩罚"
        );
    }

    #[test]
    fn common_mode_shift_compensates_smooth_thumb_offset_and_rejects_jitter() {
        let mut centers = [(100.0f32, 100.0f32); 26];
        centers[0] = (0.0, 0.0);
        centers[1] = (4.0, 0.0);

        // 居中平滑轨迹应输出零平移
        let centered: Vec<Sample> = (0..17).map(|i| sample(i as f32 * 0.25, 0.0)).collect();
        let (sx, sy) = compute_common_mode_shift(&centers, &centered);
        assert!(sx.abs() < 1e-5 && sy.abs() < 1e-5, "居中轨迹不应触发平移");

        // 整段一致平移 (+0.18, +0.16) 应被完整捕捉
        let shifted: Vec<Sample> = (0..17)
            .map(|i| sample(i as f32 * 0.25 + 0.18, 0.16))
            .collect();
        let (sx, sy) = compute_common_mode_shift(&centers, &shifted);
        assert!((sx - 0.18).abs() < 1e-4, "平滑 X 共模偏移应被捕捉，实测 {sx}");
        assert!((sy - 0.16).abs() < 1e-4, "平滑 Y 共模偏移应被捕捉，实测 {sy}");

        // 高频锯齿抖动即使起终点同向偏移也必须被粗糙度门控拒绝
        let jittery: Vec<Sample> = (0..17)
            .map(|i| {
                let zig = if i == 0 || i == 16 {
                    0.18
                } else if i % 2 == 0 {
                    0.45
                } else {
                    -0.45
                };
                sample(i as f32 * 0.25 + 0.16, zig)
            })
            .collect();
        let (sx, sy) = compute_common_mode_shift(&centers, &jittery);
        assert_eq!((sx, sy), (0.0, 0.0), "高频锯齿噪点不得误判为共模偏移");
    }

    #[test]
    fn stabilized_tangents_and_angle_wrap_track_heading() {
        let pi = std::f32::consts::PI;
        assert!((wrap_angle_diff(pi - 0.1, -pi + 0.1).abs() - 0.2).abs() < 1e-4);
        assert!((wrap_angle_diff(-pi + 0.1, pi - 0.1) - 0.2).abs() < 1e-4);

        let samples: Vec<Sample> = (0..10).map(|i| sample(i as f32 * 0.25, 0.0)).collect();
        let tangents = compute_stabilized_tangents(&samples, 1.0, 1.0);
        assert!(tangents[4].1, "平滑直线切向角应有效");
        assert!(tangents[4].0.abs() < 1e-4, "水平向右轨迹切向角应为 0");
    }

    #[test]
    fn corner_braking_zone_suppresses_false_slow_valley_while_keeping_straight_valley() {
        // 构造带有 115° 圆角急转且弯道处明显减速的轨迹：拐点速度虽低，但属于正常制动区，不得生成伪停顿锚点。
        let pts = [
            (0.0, 0.0),
            (0.25, 0.0),
            (0.50, 0.0),
            (0.75, 0.0),
            (1.00, 0.0),
            (1.25, 0.0),
            (1.40, 0.18),
            (1.42, 0.42),
            (1.30, 0.64),
            (1.18, 0.86),
            (1.06, 1.08),
            (0.94, 1.30),
            (0.82, 1.52),
        ];
        let mut cornered: Vec<Sample> = pts.iter().map(|&(x, y)| sample(x, y)).collect();
        populate_turn_and_corners(&mut cornered);
        let mut t = 0.0f32;
        let mut times = Vec::with_capacity(pts.len());
        for i in 0..pts.len() {
            times.push(Some(t));
            t += if (5..=9).contains(&i) { 45.0 } else { 10.0 };
        }
        populate_speed_profile(
            &mut cornered,
            &times,
            GlidePoint { x: 0.0, y: 0.0, time_ms: Some(0) },
            GlidePoint { x: 0.82, y: 1.52, time_ms: Some(t as u32) },
        );
        assert!(
            in_corner_braking_zone(&cornered, 7),
            "急转拐点中段应判定在拐点制动区内"
        );
        assert!(
            cornered.iter().all(|s| s.slow_valley == 0.0),
            "急转拐点减速不得生成伪减速谷锚点: {:?}",
            cornered.iter().map(|s| s.slow_valley).collect::<Vec<_>>()
        );
    }

    #[test]
    fn collect_pause_anchors_scaled_halves_slow_valley_while_preserving_dwell() {
        let mut dwell_sample = sample(1.0, 0.0);
        dwell_sample.dwell = true;
        let mut valley_sample = sample(4.0, 0.0);
        valley_sample.slow_valley = 1.0;
        let samples = [dwell_sample, valley_sample];

        let full = collect_pause_anchors(&samples);
        let scaled = collect_pause_anchors_scaled(&samples, 0.5);
        assert_eq!(full.len(), 2);
        assert_eq!(scaled.len(), 2);
        assert_eq!(
            scaled[0].penalty.to_bits(),
            full[0].penalty.to_bits(),
            "真实 dwell 停顿锚点罚分不得被 slow_valley 缩放影响"
        );
        assert!(
            (scaled[1].penalty - full[1].penalty * 0.5).abs() < 1e-6,
            "slow_valley 锚点应精确按倍率缩放：full={} scaled={}",
            full[1].penalty,
            scaled[1].penalty
        );

        let dwell_only = collect_pause_anchors_scaled(&samples, 0.0);
        assert_eq!(dwell_only.len(), 1);
        assert_eq!(dwell_only[0].penalty.to_bits(), SKIPPED_DWELL_COST.to_bits());
    }
}
