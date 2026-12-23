//! 全拼滑行尾部反向折返的几何切点检测。
//!
//! 只处理清晰的一次尾部折返：长主路径末端滑到某个合法全拼尾键附近后，
//! 反向直线滑出 1–3.2 键，最终抬手落在不能作为全拼尾字母的键附近，折后耗时
//! 150–500ms 且只占整笔一小段。不依赖词面数据，只返回包含折返点的切片上界、
//! 起点键与折点键。

use crate::pinyin::glide::{GlideKeyboard, GlidePoint};

/// 主路径至少要有约 10 键长，排除短误滑。
const MIN_MAIN_PATH_KEYS: f32 = 9.5;
/// 起点、折点和最终落点离各自最近键心的最大距离（键宽/键高单位）。
const MAX_ANCHOR_DISTANCE: f32 = 0.8;
/// 折后端点位移范围（键单位）。
const MIN_TAIL_DISPLACEMENT: f32 = 1.0;
const MAX_TAIL_DISPLACEMENT: f32 = 3.2;
/// 折后持续时间范围（毫秒）。
const MIN_TAIL_MS: u32 = 150;
const MAX_TAIL_MS: u32 = 500;
/// 折后弧长占整笔弧长的上限（严格小于 20%）。
const MAX_TAIL_FRACTION: f32 = 0.20;
/// 折后弦长与弧长之比的下限，要求折后接近直线。
const MIN_TAIL_STRAIGHTNESS: f32 = 0.88;
/// 平滑方向窗口（键单位）：取折点前后各约 1 键的切线来抗抖。
const SMOOTH_WINDOW_KEYS: f32 = 1.0;
/// 入射方向与出射方向夹角的余弦上限，约 152° 以上视为近 180° 折返。
const MAX_REVERSAL_COS: f32 = -0.88;

/// 这些字母的键可以作为合法的全拼尾字母，折点键必须落在其中。
fn is_valid_pinyin_tail(key: u8) -> bool {
    matches!(
        key,
        b'a' | b'e' | b'i' | b'o' | b'u' | b'v' | b'n' | b'g' | b'r' | b'm'
    )
}

fn nearest_key(centers: &[(f32, f32); 26], x: f32, y: f32) -> (u8, f32) {
    let mut best_index = 0usize;
    let mut best_dist_sq = f32::INFINITY;
    for (index, &(cx, cy)) in centers.iter().enumerate() {
        let dx = x - cx;
        let dy = y - cy;
        let dist_sq = dx * dx + dy * dy;
        if dist_sq < best_dist_sq {
            best_dist_sq = dist_sq;
            best_index = index;
        }
    }
    (b'a' + best_index as u8, best_dist_sq.sqrt())
}

/// 按弧长从折线取点；`cursor` 随目标弧长单调前移，保证整趟扫描为 O(n)。
fn point_at_arc(points: &[(f32, f32)], arc: &[f32], target: f32, cursor: &mut usize) -> (f32, f32) {
    while *cursor + 1 < arc.len() && arc[*cursor + 1] <= target {
        *cursor += 1;
    }
    let index = *cursor;
    if index + 1 >= arc.len() {
        return points[index];
    }
    let segment = arc[index + 1] - arc[index];
    if segment <= 0.0 {
        return points[index];
    }
    let t = ((target - arc[index]) / segment).clamp(0.0, 1.0);
    (
        points[index].0 + (points[index + 1].0 - points[index].0) * t,
        points[index].1 + (points[index + 1].1 - points[index].1) * t,
    )
}

/// 检测一次清晰的尾部反向折返，返回 `(end, 起键, 折点键)`。
///
/// `end` 作为 `points[..end]` 的上界，切片保留折返点；两个键都是小写 ASCII。
/// 折点键须是合法全拼尾字母，最终落点键须不是；起键、折点键和最终落点键
/// 都要靠近各自键心。缺少时间、时间倒序、非有限坐标、非法键盘尺寸、短误滑、
/// 折点不是合法尾键、最终落点是合法尾键、过远、短促、强弯或折后不直均返回 `None`。
pub(super) fn recovery_cut(
    keyboard: &GlideKeyboard,
    points: &[GlidePoint],
) -> Option<(usize, u8, u8)> {
    if !keyboard.is_valid() || points.len() < 3 {
        return None;
    }

    let key_width = keyboard.key_width;
    let key_height = keyboard.key_height;
    let mut normalized_points = Vec::with_capacity(points.len());
    let mut times = Vec::with_capacity(points.len());
    let mut previous_time: Option<u32> = None;
    for point in points {
        if !point.x.is_finite() || !point.y.is_finite() {
            return None;
        }
        let x = point.x / key_width;
        let y = point.y / key_height;
        if !x.is_finite() || !y.is_finite() {
            return None;
        }
        let time = point.time_ms?;
        if let Some(previous) = previous_time {
            if time < previous {
                return None;
            }
        }
        previous_time = Some(time);
        normalized_points.push((x, y));
        times.push(time);
    }

    let first_time = times[0];
    let last_time = *times.last()?;
    if last_time <= first_time {
        return None;
    }

    let centers = keyboard
        .centers
        .map(|(x, y)| (x / key_width, y / key_height));
    if centers
        .iter()
        .any(|(x, y)| !x.is_finite() || !y.is_finite())
    {
        return None;
    }

    let mut arc = Vec::with_capacity(normalized_points.len());
    let mut total = 0.0f32;
    arc.push(0.0);
    for index in 1..normalized_points.len() {
        let dx = normalized_points[index].0 - normalized_points[index - 1].0;
        let dy = normalized_points[index].1 - normalized_points[index - 1].1;
        total += (dx * dx + dy * dy).sqrt();
        if !total.is_finite() {
            return None;
        }
        arc.push(total);
    }
    if total < MIN_MAIN_PATH_KEYS + MIN_TAIL_DISPLACEMENT {
        return None;
    }

    let (start_key, start_distance) =
        nearest_key(&centers, normalized_points[0].0, normalized_points[0].1);
    if start_distance > MAX_ANCHOR_DISTANCE {
        return None;
    }
    let end_point = normalized_points[normalized_points.len() - 1];
    let (end_key, end_distance) = nearest_key(&centers, end_point.0, end_point.1);
    if end_distance > MAX_ANCHOR_DISTANCE || is_valid_pinyin_tail(end_key) {
        return None;
    }

    let mut best: Option<(usize, f32, u8)> = None;
    let mut before_cursor = 0usize;
    let mut after_cursor = 0usize;

    for index in 0..normalized_points.len() {
        let prefix_arc = arc[index];
        let target_before = prefix_arc - SMOOTH_WINDOW_KEYS;
        let target_after = prefix_arc + SMOOTH_WINDOW_KEYS;
        let before = if target_before >= 0.0 {
            Some(point_at_arc(
                &normalized_points,
                &arc,
                target_before,
                &mut before_cursor,
            ))
        } else {
            None
        };
        let after = if target_after <= total + 1e-4 {
            Some(point_at_arc(
                &normalized_points,
                &arc,
                target_after.min(total),
                &mut after_cursor,
            ))
        } else {
            None
        };
        let (Some(before), Some(after)) = (before, after) else {
            continue;
        };
        if prefix_arc < MIN_MAIN_PATH_KEYS {
            continue;
        }
        let tail_arc = total - prefix_arc;
        if tail_arc <= 0.0 || tail_arc / total >= MAX_TAIL_FRACTION {
            continue;
        }
        let Some(tail_ms) = last_time.checked_sub(times[index]) else {
            continue;
        };
        if !(MIN_TAIL_MS..=MAX_TAIL_MS).contains(&tail_ms) {
            continue;
        }
        let fold = normalized_points[index];
        let tail_dx = end_point.0 - fold.0;
        let tail_dy = end_point.1 - fold.1;
        let displacement_sq = tail_dx * tail_dx + tail_dy * tail_dy;
        let displacement = displacement_sq.sqrt();
        if index > 0 {
            let prev_dx = end_point.0 - normalized_points[index - 1].0;
            let prev_dy = end_point.1 - normalized_points[index - 1].1;
            if prev_dx * prev_dx + prev_dy * prev_dy > displacement_sq {
                continue;
            }
        }
        if index + 1 < normalized_points.len() {
            let next_dx = end_point.0 - normalized_points[index + 1].0;
            let next_dy = end_point.1 - normalized_points[index + 1].1;
            if next_dx * next_dx + next_dy * next_dy > displacement_sq {
                continue;
            }
        }
        if !(MIN_TAIL_DISPLACEMENT..=MAX_TAIL_DISPLACEMENT).contains(&displacement) {
            continue;
        }
        if displacement / tail_arc < MIN_TAIL_STRAIGHTNESS {
            continue;
        }
        let (fold_key, fold_distance) = nearest_key(&centers, fold.0, fold.1);
        if fold_distance > MAX_ANCHOR_DISTANCE || !is_valid_pinyin_tail(fold_key) {
            continue;
        }
        let in_x = fold.0 - before.0;
        let in_y = fold.1 - before.1;
        let out_x = after.0 - fold.0;
        let out_y = after.1 - fold.1;
        let in_len = (in_x * in_x + in_y * in_y).sqrt();
        let out_len = (out_x * out_x + out_y * out_y).sqrt();
        if in_len <= 1e-4 || out_len <= 1e-4 {
            continue;
        }
        let cos = (in_x * out_x + in_y * out_y) / (in_len * out_len);
        if !cos.is_finite() || cos > MAX_REVERSAL_COS {
            continue;
        }
        // 折返顶点是尾段里离终点最远的合格点；并列时取更早的点以稳定切界。
        let replace = match best {
            None => true,
            Some((best_index, best_displacement, _)) => {
                displacement > best_displacement + 1e-4
                    || ((displacement - best_displacement).abs() <= 1e-4 && index < best_index)
            }
        };
        if replace {
            best = Some((index, displacement, fold_key));
        }
    }

    let (fold_index, _, fold_key) = best?;
    Some((fold_index + 1, start_key, fold_key))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::pinyin::glide::{
        glide_tail_recovery_enabled, with_glide_tail_recovery, GlidePosture,
    };

    const KEY_W: f32 = 37.0;
    const KEY_H: f32 = 45.0;

    fn test_keyboard() -> GlideKeyboard {
        let mut centers = [(0.0f32, 0.0f32); 26];
        let rows: [(&str, f32, f32); 3] = [
            ("qwertyuiop", 0.0, 1.0),
            ("asdfghjkl", 0.5, 2.0),
            ("zxcvbnm", 1.0, 3.0),
        ];
        for (letters, offset, row) in rows {
            for (col, letter) in letters.bytes().enumerate() {
                centers[(letter - b'a') as usize] =
                    ((col as f32 + offset + 0.5) * KEY_W, row * KEY_H);
            }
        }
        GlideKeyboard {
            centers,
            key_width: KEY_W,
            key_height: KEY_H,
            semicolon: None,
            landscape: false,
            posture: GlidePosture::Portrait,
        }
    }

    /// 构造一条长主路径，最后 4 键从右向左到达 `(fold_x, fold_y)`。
    fn default_waypoints(fold_x: f32, fold_y: f32) -> Vec<(f32, f32)> {
        vec![
            (0.95, 1.0),
            (6.0, 1.0),
            (6.0, 4.0),
            (1.0, 4.0),
            (1.0, 6.0),
            (fold_x + 8.0, 6.0),
            (fold_x + 4.0, fold_y),
            (fold_x, fold_y),
        ]
    }

    /// 让最后 4 键逆着折后方向直行撞到 `fold`，保证折角接近 180°。
    fn stroke_to_end(fold: (f32, f32), end: (f32, f32), tail_ms: u32) -> (Vec<GlidePoint>, usize) {
        let dx = end.0 - fold.0;
        let dy = end.1 - fold.1;
        let length = (dx * dx + dy * dy).sqrt();
        let dir = (dx / length, dy / length);
        let approach = (fold.0 + dir.0 * 4.0, fold.1 + dir.1 * 4.0);
        let waypoints = vec![
            (0.95, 1.0),
            (6.0, 1.0),
            (6.0, 4.0),
            (1.0, 4.0),
            (1.0, 6.0),
            approach,
            fold,
        ];
        build_stroke(&waypoints, end, tail_ms)
    }

    fn build_stroke(
        pre_fold: &[(f32, f32)],
        tail_end: (f32, f32),
        tail_ms: u32,
    ) -> (Vec<GlidePoint>, usize) {
        const PRE_MS_PER_KEY: f32 = 30.0;
        const STEP: f32 = 0.1;

        let start = pre_fold[0];
        let mut pre: Vec<(f32, f32, f32)> = vec![(start.0, start.1, 0.0)];
        let mut arc = 0.0f32;
        for pair in pre_fold.windows(2) {
            let from = pair[0];
            let to = pair[1];
            let dx = to.0 - from.0;
            let dy = to.1 - from.1;
            let length = (dx * dx + dy * dy).sqrt();
            if length <= 0.0 {
                continue;
            }
            let steps = ((length / STEP).ceil() as usize).max(1);
            let base = arc;
            for k in 1..=steps {
                let fraction = k as f32 / steps as f32;
                pre.push((
                    from.0 + dx * fraction,
                    from.1 + dy * fraction,
                    base + length * fraction,
                ));
            }
            arc = base + length;
        }

        let fold_index = pre.len() - 1;
        let fold = (pre[fold_index].0, pre[fold_index].1);
        let fold_time = (pre[fold_index].2 * PRE_MS_PER_KEY).round() as u32;
        let mut raw: Vec<((f32, f32), u32)> = pre
            .iter()
            .map(|&(x, y, distance)| ((x, y), (distance * PRE_MS_PER_KEY).round() as u32))
            .collect();

        let dx = tail_end.0 - fold.0;
        let dy = tail_end.1 - fold.1;
        let length = (dx * dx + dy * dy).sqrt();
        let steps = ((length / STEP).ceil() as usize).max(1);
        for k in 1..=steps {
            let fraction = k as f32 / steps as f32;
            raw.push((
                (fold.0 + dx * fraction, fold.1 + dy * fraction),
                fold_time + (tail_ms as f32 * fraction).round() as u32,
            ));
        }

        let points = raw
            .into_iter()
            .map(|((x, y), time)| GlidePoint {
                x: x * KEY_W,
                y: y * KEY_H,
                time_ms: Some(time),
            })
            .collect();
        (points, fold_index)
    }

    fn default_stroke() -> (GlideKeyboard, Vec<GlidePoint>, usize) {
        let keyboard = test_keyboard();
        let fold = (1.0, 2.4);
        let (points, fold_index) = build_stroke(
            &default_waypoints(fold.0, fold.1),
            (fold.0 + 2.2, fold.1),
            370,
        );
        (keyboard, points, fold_index)
    }

    fn key_center(keyboard: &GlideKeyboard, letter: u8) -> (f32, f32) {
        let (x, y) = keyboard.centers[(letter - b'a') as usize];
        (x / KEY_W, y / KEY_H)
    }

    #[test]
    fn cuts_clear_tail_reversal_ending_at_d() {
        let (keyboard, points, fold_index) = default_stroke();
        assert_eq!(
            recovery_cut(&keyboard, &points),
            Some((fold_index + 1, b'q', b'a'))
        );
    }

    #[test]
    fn rejects_original_invalid_fold_key_sample() {
        let keyboard = test_keyboard();
        let fold = (4.0, 2.4);
        let (points, _) = build_stroke(
            &default_waypoints(fold.0, fold.1),
            (fold.0 + 2.8, fold.1),
            370,
        );
        assert_eq!(recovery_cut(&keyboard, &points), None);
    }

    #[test]
    fn rejects_when_final_lift_lands_on_valid_tail_key() {
        let keyboard = test_keyboard();
        let pairs: [(u8, u8); 10] = [
            (b'a', b'e'),
            (b'e', b'a'),
            (b'i', b'u'),
            (b'o', b'i'),
            (b'u', b'i'),
            (b'v', b'n'),
            (b'n', b'm'),
            (b'g', b'v'),
            (b'r', b'e'),
            (b'm', b'n'),
        ];
        for (target, fold_letter) in pairs {
            let (fx, fy) = key_center(&keyboard, fold_letter);
            let fold = (fx, fy + 0.4);
            let end = key_center(&keyboard, target);
            let (points, _) = stroke_to_end(fold, end, 370);
            assert_eq!(
                recovery_cut(&keyboard, &points),
                None,
                "最终抬手在合法尾键 {} 不应被切掉",
                target as char
            );
        }
    }

    #[test]
    fn rejects_fold_too_far_from_any_key() {
        let keyboard = test_keyboard();
        let fold = (4.0, -1.5);
        let (points, _) = build_stroke(
            &default_waypoints(fold.0, fold.1),
            (fold.0 + 2.2, fold.1),
            370,
        );
        assert_eq!(recovery_cut(&keyboard, &points), None);
    }

    #[test]
    fn rejects_start_or_end_too_far_from_key_center() {
        let keyboard = test_keyboard();

        let mut waypoints = default_waypoints(1.0, 2.4);
        waypoints[0] = (0.95, -0.5);
        let (far_start, _) = build_stroke(&waypoints, (3.2, 2.4), 370);
        assert_eq!(recovery_cut(&keyboard, &far_start), None);

        let (far_end, _) = stroke_to_end((1.0, 2.4), (-0.5, 2.4), 370);
        assert_eq!(recovery_cut(&keyboard, &far_end), None);
    }

    #[test]
    fn rejects_short_or_long_tail_duration_and_bad_displacement() {
        let keyboard = test_keyboard();

        let (short_ms, _) = build_stroke(&default_waypoints(1.0, 2.4), (3.2, 2.4), 80);
        assert_eq!(recovery_cut(&keyboard, &short_ms), None);

        let (long_ms, _) = build_stroke(&default_waypoints(1.0, 2.4), (3.2, 2.4), 650);
        assert_eq!(recovery_cut(&keyboard, &long_ms), None);

        let (too_short, _) = build_stroke(&default_waypoints(1.0, 2.4), (1.5, 2.4), 370);
        assert_eq!(recovery_cut(&keyboard, &too_short), None);

        let (too_far, _) = build_stroke(&default_waypoints(1.0, 2.4), (4.4, 2.4), 370);
        assert_eq!(recovery_cut(&keyboard, &too_far), None);
    }

    #[test]
    fn rejects_strong_bend_and_curved_tail() {
        let keyboard = test_keyboard();

        let (bent, _) = build_stroke(
            &[
                (0.95, 1.0),
                (6.0, 1.0),
                (6.0, 4.0),
                (1.0, 4.0),
                (1.0, 6.0),
                (1.0, -1.6),
                (1.0, 2.4),
            ],
            (3.0, 2.0),
            370,
        );
        assert_eq!(recovery_cut(&keyboard, &bent), None);

        let (_, mut curved, fold_index) = default_stroke();
        let tail_count = curved.len() - 1 - fold_index;
        for step in 1..tail_count {
            let offset = if step % 2 == 1 { 0.6 } else { -0.6 };
            curved[fold_index + step].y += offset * KEY_H;
        }
        assert_eq!(recovery_cut(&keyboard, &curved), None);
    }

    #[test]
    fn rejects_bad_timestamps_dimensions_coordinates_and_short_swipes() {
        let (keyboard, points, _) = default_stroke();

        let mut missing_time = points.clone();
        missing_time[4].time_ms = None;
        assert_eq!(recovery_cut(&keyboard, &missing_time), None);

        let mut reversed_time = points.clone();
        let previous = reversed_time[4].time_ms.unwrap();
        reversed_time[5].time_ms = Some(previous.saturating_sub(1));
        assert_eq!(recovery_cut(&keyboard, &reversed_time), None);

        let mut same_time = points.clone();
        for point in &mut same_time {
            point.time_ms = Some(0);
        }
        assert_eq!(recovery_cut(&keyboard, &same_time), None);

        let mut plateau_time = points.clone();
        let earlier = plateau_time[1].time_ms.unwrap();
        plateau_time[2].time_ms = Some(earlier);
        let (_, _, fold_index) = default_stroke();
        assert!(recovery_cut(&keyboard, &plateau_time).is_some());
        assert_eq!(
            recovery_cut(&keyboard, &plateau_time).map(|cut| cut.0),
            Some(fold_index + 1)
        );

        let mut non_finite = points.clone();
        non_finite[10].x = f32::NAN;
        assert_eq!(recovery_cut(&keyboard, &non_finite), None);

        let mut bad_keyboard = keyboard.clone();
        bad_keyboard.key_width = 0.0;
        assert_eq!(recovery_cut(&bad_keyboard, &points), None);

        let (short_swipe, _) = build_stroke(&[(2.2, 2.4), (1.0, 2.4)], (3.2, 2.4), 370);
        assert_eq!(recovery_cut(&keyboard, &short_swipe), None);

        let (long_tail_fraction, _) = build_stroke(
            &[(0.95, 1.0), (6.0, 1.0), (6.0, 2.4), (1.0, 2.4)],
            (4.0, 2.4),
            370,
        );
        assert_eq!(recovery_cut(&keyboard, &long_tail_fraction), None);
    }

    #[test]
    fn tail_recovery_scope_is_nested_and_unwinds_on_panic() {
        assert!(!glide_tail_recovery_enabled());
        with_glide_tail_recovery(|| {
            assert!(glide_tail_recovery_enabled());
            with_glide_tail_recovery(|| {
                assert!(glide_tail_recovery_enabled());
            });
            assert!(glide_tail_recovery_enabled());
        });
        assert!(!glide_tail_recovery_enabled());

        let result = std::panic::catch_unwind(|| {
            with_glide_tail_recovery(|| {
                assert!(glide_tail_recovery_enabled());
                panic!("测试 panic 展开");
            })
        });
        assert!(result.is_err());
        assert!(!glide_tail_recovery_enabled());
    }

    #[test]
    fn tail_recovery_scope_is_thread_local() {
        assert!(!glide_tail_recovery_enabled());
        with_glide_tail_recovery(|| {
            assert!(glide_tail_recovery_enabled());
            let child = std::thread::spawn(|| {
                assert!(!glide_tail_recovery_enabled());
                with_glide_tail_recovery(|| {
                    assert!(glide_tail_recovery_enabled());
                });
                assert!(!glide_tail_recovery_enabled());
            });
            child.join().expect("子线程不应 panic");
            assert!(glide_tail_recovery_enabled());
        });
        assert!(!glide_tail_recovery_enabled());
    }
}
