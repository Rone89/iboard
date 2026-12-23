use super::*;
use crate::pinyin::glide::geometry;
use lexicon::{
    banded_dtw_lb_keogh_exceeds, banded_dtw_loc_with_peak_and_rem_lb, banded_dtw_mse_bounded,
    banded_dtw_mse_with_rem_lb, banded_dtw_wide, banded_dtw_wide_with_warp, compute_dtw_envelope_n,
    lb_box_dist, normalize_shape_and_lb_keogh, normalize_shape_and_lb_keogh_n,
    normalize_shape_points, resample_polyline_hd48, resample_raw_and_lb_keogh,
    resample_raw_and_lb_keogh_n, resample_raw_with_seg_lens, slow_valley_scale_for_arc,
    LONG_DTW_BAND, LONG_SHAPE_ARC_THRESHOLD, LONG_SHAPE_POINTS, LONG_SLOW_VALLEY_ARC_END,
    LONG_SLOW_VALLEY_ARC_START, LONG_SLOW_VALLEY_SCALE, SHAPE_POINTS,
};

#[test]
fn rolling_dtw_matches_full_matrix_at_band_edges_and_cutoffs() {
    const N: usize = SHAPE_POINTS;
    for shift in 0..N {
        let a = std::array::from_fn(|i| ((i % 5) as f32, i as f32 / 7.0));
        let b = std::array::from_fn(|i| a[(i + shift) % N]);
        for cap in [0.0, 0.26, 3.2, 8.0, f32::INFINITY] {
            let mut table = [[f32::INFINITY; N + 1]; N + 1];
            table[0][0] = 0.0;
            for i in 1..=N {
                let mut min = f32::INFINITY;
                for j in 1..=N {
                    if i.abs_diff(j) > 2 {
                        continue;
                    }
                    let d = (a[i - 1].0 - b[j - 1].0).powi(2) + (a[i - 1].1 - b[j - 1].1).powi(2);
                    table[i][j] = d + table[i - 1][j]
                        .min(table[i - 1][j - 1])
                        .min(table[i][j - 1]);
                    min = min.min(table[i][j]);
                }
                if min > cap * N as f32 {
                    table[N][N] = f32::INFINITY;
                    break;
                }
            }
            assert_eq!(banded_dtw_mse_bounded(&a, &b, cap), table[N][N] / N as f32);
        }
    }
}

#[test]
fn bounded_lexicon_matches_exhaustive_order_and_costs() {
    let mut entries = Vec::new();
    for first in ["shi", "si", "shu", "shui", "shang", "shou", "shen", "shi"] {
        for last in [
            "yong", "ying", "yang", "yuan", "yan", "yun", "you", "yi", "yin",
        ] {
            entries.push(GlideLexiconEntry::from_key(&format!("{first}'{last}")).unwrap());
        }
    }
    for word in ["shiyong", "shuiying", "shangyang", "shenyou"] {
        for pts in [
            stroke(word, 0.0, &[]),
            human_curved_stroke(word, 0.45, 0.20, 0.15),
        ] {
            let matcher = GlideMatcher::new(&keyboard(), &pts).unwrap();
            for mode in [GlideDecodeMode::Preview, GlideDecodeMode::Final] {
                let mut full: Vec<_> = entries
                    .iter()
                    .filter(|e| matcher.matches_lexicon_masks(e.letter_mask, e.last))
                    .filter_map(|e| {
                        matcher
                            .score_pinyin_dual_with_mode(&e.letters, mode)
                            .map(|cost| (e.letters.as_ref(), cost))
                    })
                    .collect();
                full.sort_by(|a, b| a.1.total_cmp(&b.1).then_with(|| a.0.cmp(b.0)));
                assert!(!full.is_empty());
                for limit in [0, 1, 2, 5, 20, 48, usize::MAX] {
                    let hits = matcher.score_lexicon_with_mode(&entries, limit, mode);
                    assert_eq!(hits.len(), full.len().min(limit));
                    for (hit, expected) in hits.iter().zip(&full) {
                        assert_eq!((hit.letters.as_str(), hit.cost), *expected);
                    }
                }
            }
        }
        entries.reverse();
    }
}

#[test]
fn binary_lexicon_reuses_exact_long_scores_without_caching_bounded_prunes() {
    let dir = tempfile::tempdir().expect("tempdir");
    let py_path = dir.path().join("pinyin.db");
    let bin_path = dir.path().join("msime-glide.bin");
    {
        let conn = rusqlite::Connection::open(&py_path).expect("open sqlite");
        conn.execute_batch(
            "CREATE TABLE tbl_2_z (key TEXT, jp TEXT, value TEXT, weight INTEGER);
             CREATE TABLE tbl_3_z (key TEXT, jp TEXT, value TEXT, weight INTEGER);
             CREATE TABLE tbl_4_z (key TEXT, jp TEXT, value TEXT, weight INTEGER);
             INSERT INTO tbl_2_z VALUES ('zhao''shang', 'zs', '招商', 500000);
             INSERT INTO tbl_2_z VALUES ('zhang''shao', 'zs', '张韶', 450000);
             INSERT INTO tbl_3_z VALUES ('zhao''shang''hao', 'zsh', '招商好', 320000);
             INSERT INTO tbl_3_z VALUES ('zhao''shang''ju', 'zsj', '招商局', 300000);
             INSERT INTO tbl_4_z VALUES ('zhao''shang''yin''hang', 'zsyh', '招商银行', 290000);",
        )
        .expect("seed sqlite");
    }
    build_glide_lexicon_bin(&py_path, None, &bin_path).expect("build glide bin");
    let bin = GlideLexiconBin::load(&bin_path).expect("load glide bin");

    // 构造弧长 >= 27.5 键的复合长笔画（覆盖 `zhaoshangyinhang`），同时让较短的 `zhaoshang` 先把常规通道的 `cutoff` 收紧，
    // 验证即使长词在常规通道被紧 `cutoff` 剪掉，也会在 `lex_long` 宽松上界下正常召回且分数与无界计分精确相等。
    let pts = human_curved_stroke("zhaoshangyinhang", 0.35, 0.15, 0.10);
    let matcher = GlideMatcher::new(&keyboard(), &pts).expect("matcher");
    assert!(matcher.stroke_arc_len >= 27.5, "需要触发长词补扫弧长门槛");

    for limit in [1, 2, 5] {
        let hits = matcher.score_binary_lexicon(&bin, limit, GlideDecodeMode::Final);
        assert!(!hits.is_empty());
        for hit in &hits {
            let exact = matcher
                .score_pinyin_dual_with_mode(&hit.letters, GlideDecodeMode::Final)
                .expect("命中的词条必须能通过无界计分");
            assert_eq!(hit.cost.to_bits(), exact.to_bits());
        }
        // `limit=1` 时，`zhaoshang` / `zhangshao` 在常规通道收紧后可能把长词剪掉，但 `lex_long` 必须能独立召回或保留。
        if limit == 1 {
            assert!(
                hits.iter().any(|h| h.letters == "zhaoshangyinhang"),
                "被常规紧 cutoff 剪掉的长词绝不能被错误缓存成永不命中：{hits:?}"
            );
        }
    }
}

#[test]
fn lb_keogh_and_deferred_dirs_match_unbounded_shape_scoring() {
    let words = [
        "shiyong",
        "shuiying",
        "shangyang",
        "shenyou",
        "zhaoshang",
        "shaodeng",
        "xiangjiao",
        "gugeyouxiang",
    ];
    for target in ["shiyong", "zhaoshang", "gugeyouxiang"] {
        for pts in [
            stroke(target, 0.0, &[]),
            human_curved_stroke(target, 0.45, 0.20, 0.15),
        ] {
            let matcher = GlideMatcher::new(&keyboard(), &pts).expect("matcher");
            for mode in [GlideDecodeMode::Preview, GlideDecodeMode::Final] {
                for &word in &words {
                    let exact = matcher.score_pinyin_dual_with_mode(word, mode);
                    for cap in [6.0f32, 10.0, 16.0, 24.0, f32::INFINITY] {
                        let bounded = matcher.score_pinyin_dual_bounded(word, mode, cap);
                        match (exact, bounded) {
                            (Some(e), Some(b)) => {
                                if e < cap - 1e-4 || b < cap - 1e-4 {
                                    assert!(
                                        (e - b).abs() <= 1e-5,
                                        "有界与无界分数不一致: {word} cap={cap} exact={e} bounded={b}"
                                    );
                                }
                            }
                            (Some(e), None) => {
                                assert!(
                                    e >= cap - 1e-4,
                                    "LB_Keogh 发生了假阴性淘汰: {word} cap={cap} exact={e}"
                                );
                            }
                            (None, Some(b)) => panic!("无界落空但有界命中: {word} -> {b}"),
                            (None, None) => {}
                        }
                    }
                }
            }
        }
    }
}

fn next_unit(state: &mut u64) -> f32 {
    *state = state
        .wrapping_mul(6_364_136_223_846_793_005)
        .wrapping_add(1_442_695_040_888_963_407);
    ((*state >> 11) as f64 / (1u64 << 53) as f64) as f32
}

fn random_shape(state: &mut u64) -> [(f32, f32); SHAPE_POINTS] {
    std::array::from_fn(|_| {
        (
            next_unit(state) * 8.0 - 4.0,
            next_unit(state) * 8.0 - 4.0,
        )
    })
}

fn perturbed_shape(state: &mut u64, base: &[(f32, f32); SHAPE_POINTS], scale: f32) -> [(f32, f32); SHAPE_POINTS] {
    std::array::from_fn(|i| {
        (
            base[i].0 + (next_unit(state) * 2.0 - 1.0) * scale,
            base[i].1 + (next_unit(state) * 2.0 - 1.0) * scale,
        )
    })
}

fn envelope(seq: &[(f32, f32); SHAPE_POINTS]) -> ([(f32, f32); SHAPE_POINTS], [(f32, f32); SHAPE_POINTS]) {
    let mut min_env = [(0.0f32, 0.0f32); SHAPE_POINTS];
    let mut max_env = [(0.0f32, 0.0f32); SHAPE_POINTS];
    for j in 0..SHAPE_POINTS {
        let lo = j.saturating_sub(2);
        let hi = (j + 2).min(SHAPE_POINTS - 1);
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
        min_env[j] = (min_x, min_y);
        max_env[j] = (max_x, max_y);
    }
    (min_env, max_env)
}

fn stats_of(raw: &[(f32, f32); SHAPE_POINTS]) -> (f32, f32, f32, f32, f32, f32) {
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
    (sum_x, sum_y, min_x, max_x, min_y, max_y)
}

fn reference_peak_d2(
    a: &[(f32, f32); SHAPE_POINTS],
    b: &[(f32, f32); SHAPE_POINTS],
) -> f32 {
    let mut peak = 0.0f32;
    for i in 0..SHAPE_POINTS {
        let j_start = i.saturating_sub(2);
        let j_end = (i + 2).min(SHAPE_POINTS - 1);
        let mut best = f32::INFINITY;
        for j in j_start..=j_end {
            let dx = a[i].0 - b[j].0;
            let dy = a[i].1 - b[j].1;
            best = best.min(dx * dx + dy * dy);
        }
        peak = peak.max(best);
    }
    peak
}

fn thresholds_around_signal(signal: f32) -> [f32; 8] {
    let boundary = if signal > 1e-5 {
        ((signal - 1e-6) / (1.0 + 1e-5)).max(0.0)
    } else {
        signal / (1.0 + 1e-5)
    };
    [
        boundary * 0.9,
        (boundary - 1e-5).max(0.0),
        boundary,
        boundary + 1e-5,
        boundary + 1e-3,
        signal,
        signal * 1.2 + 1e-4,
        f32::INFINITY,
    ]
}

#[test]
fn branchless_lb_box_dist_matches_piecewise_boundaries_bit_exact() {
    let mut state = 0x0bad_f00d_dead_beefu64;
    for case in 0..500 {
        let a = next_unit(&mut state) * 6.0 - 3.0;
        let b = next_unit(&mut state) * 6.0 - 3.0;
        let min_x = a.min(b);
        let max_x = a.max(b);
        let c = next_unit(&mut state) * 6.0 - 3.0;
        let d = next_unit(&mut state) * 6.0 - 3.0;
        let min_y = c.min(d);
        let max_y = c.max(d);
        let candidates_x = [min_x - 1.0, min_x, (min_x + max_x) * 0.5, max_x, max_x + 1.0, -0.0, 0.0];
        let candidates_y = [min_y - 1.0, min_y, (min_y + max_y) * 0.5, max_y, max_y + 1.0, -0.0, 0.0];
        let env_min = (min_x, min_y);
        let env_max = (max_x, max_y);
        for &x in &candidates_x {
            for &y in &candidates_y {
                let old_dx = if x < min_x {
                    min_x - x
                } else if x > max_x {
                    x - max_x
                } else {
                    0.0
                };
                let old_dy = if y < min_y {
                    min_y - y
                } else if y > max_y {
                    y - max_y
                } else {
                    0.0
                };
                let old = old_dx * old_dx + old_dy * old_dy;
                let new = lb_box_dist((x, y), env_min, env_max);
                assert_eq!(new.to_bits(), old.to_bits(), "case={case} x={x} y={y}");
            }
        }
    }
}

#[test]
fn fused_resample_and_normalize_match_reference_bits_and_abort_edges() {
    let mut state = 0x1234_5678_9abc_def1u64;
    for case in 0..160 {
        let point_count = 2 + (case % 9);
        let mut points: Vec<(f32, f32)> = Vec::with_capacity(point_count);
        let mut x = next_unit(&mut state) * 3.0;
        let mut y = next_unit(&mut state) * 3.0;
        for _ in 0..point_count {
            points.push((x, y));
            x += (next_unit(&mut state) - 0.5) * 1.7;
            y += (next_unit(&mut state) - 0.5) * 1.7;
        }
        if case % 17 == 0 {
            for p in &mut points {
                *p = (1.25, -0.5);
            }
        }
        let seg_lens: Vec<f32> = points
            .windows(2)
            .map(|p| ((p[1].0 - p[0].0).powi(2) + (p[1].1 - p[0].1).powi(2)).sqrt())
            .collect();
        let total_len: f32 = seg_lens.iter().sum();
        let old_raw = resample_raw_with_seg_lens(&points, &seg_lens, total_len);
        let (raw_env_min, raw_env_max) = envelope(&random_shape(&mut state));
        let raw_sum: f32 = (0..SHAPE_POINTS)
            .map(|k| lb_box_dist(old_raw[k], raw_env_min[k], raw_env_max[k]))
            .sum();
        let (norm_env_min, norm_env_max) = envelope(&random_shape(&mut state));
        let old_norm = normalize_shape_points(&old_raw);
        let norm_sum: f32 = (0..SHAPE_POINTS)
            .map(|k| lb_box_dist(old_norm[k], norm_env_min[k], norm_env_max[k]))
            .sum();

        let mut raw_out = [(0.0f32, 0.0f32); SHAPE_POINTS];
        let mut lb_raw = [0.0f32; SHAPE_POINTS];
        for max_total in thresholds_around_signal(raw_sum) {
            let old_exceeds =
                banded_dtw_lb_keogh_exceeds(&old_raw, &raw_env_min, &raw_env_max, max_total);
            let new_stats = resample_raw_and_lb_keogh(
                &points,
                &seg_lens,
                total_len,
                &raw_env_min,
                &raw_env_max,
                max_total,
                &mut raw_out,
                &mut lb_raw,
            );
            if old_exceeds {
                assert!(new_stats.is_none(), "case={case} max_total={max_total}: 假阳性淘汰");
                continue;
            }
            let stats = new_stats.expect("旧实现未超界时新实现必须精确保留");
            for k in 0..SHAPE_POINTS {
                assert_eq!(raw_out[k].0.to_bits(), old_raw[k].0.to_bits());
                assert_eq!(raw_out[k].1.to_bits(), old_raw[k].1.to_bits());
                let lb = lb_box_dist(old_raw[k], raw_env_min[k], raw_env_max[k]);
                assert_eq!(lb_raw[k].to_bits(), lb.to_bits());
            }
            let (sx, sy, min_x, max_x, min_y, max_y) = stats_of(&old_raw);
            assert_eq!(stats.sum_x.to_bits(), sx.to_bits());
            assert_eq!(stats.sum_y.to_bits(), sy.to_bits());
            assert_eq!(stats.min_x.to_bits(), min_x.to_bits());
            assert_eq!(stats.max_x.to_bits(), max_x.to_bits());
            assert_eq!(stats.min_y.to_bits(), min_y.to_bits());
            assert_eq!(stats.max_y.to_bits(), max_y.to_bits());

            let mut norm_out = [(0.0f32, 0.0f32); SHAPE_POINTS];
            let mut lb_norm = [0.0f32; SHAPE_POINTS];
            for shape_max in thresholds_around_signal(norm_sum) {
                let old_norm_exceeds =
                    banded_dtw_lb_keogh_exceeds(&old_norm, &norm_env_min, &norm_env_max, shape_max);
                let new_norm_ok = normalize_shape_and_lb_keogh(
                    &raw_out,
                    &stats,
                    &norm_env_min,
                    &norm_env_max,
                    shape_max,
                    &mut norm_out,
                    &mut lb_norm,
                );
                if old_norm_exceeds {
                    assert!(!new_norm_ok, "case={case} shape_max={shape_max}");
                    continue;
                }
                assert!(new_norm_ok, "归一化空间不得假淘汰");
                for k in 0..SHAPE_POINTS {
                    assert_eq!(norm_out[k].0.to_bits(), old_norm[k].0.to_bits());
                    assert_eq!(norm_out[k].1.to_bits(), old_norm[k].1.to_bits());
                    let lb = lb_box_dist(old_norm[k], norm_env_min[k], norm_env_max[k]);
                    assert_eq!(lb_norm[k].to_bits(), lb.to_bits());
                }
            }
        }
    }
}

#[test]
fn banded_dtw_rem_lb_and_fused_peak_match_reference_bits_and_boundaries() {
    let mut state = 0xfedc_ba98_7654_3210u64;
    for case in 0..220 {
        let a = random_shape(&mut state);
        let b = if case % 2 == 0 {
            let scale = 0.35 + next_unit(&mut state) * 0.8;
            perturbed_shape(&mut state, &a, scale)
        } else {
            random_shape(&mut state)
        };
        let (env_min, env_max) = envelope(&a);
        let lb: [f32; SHAPE_POINTS] =
            std::array::from_fn(|k| lb_box_dist(b[k], env_min[k], env_max[k]));
        let exact = banded_dtw_mse_bounded(&a, &b, f32::INFINITY);
        let peak_ref = reference_peak_d2(&a, &b);
        let mse_candidates = [
            0.0,
            (exact * 0.8).max(0.0),
            (exact - 1e-4).max(0.0),
            exact,
            exact + 1e-4,
            exact * 1.2 + 1e-3,
            0.26,
            3.2,
            f32::INFINITY,
        ];
        for max_mse in mse_candidates {
            let old = banded_dtw_mse_bounded(&a, &b, max_mse);
            let new = banded_dtw_mse_with_rem_lb(&a, &b, max_mse, &lb);
            if new.is_finite() {
                assert_eq!(
                    new.to_bits(),
                    old.to_bits(),
                    "case={case} max_mse={max_mse} exact={exact}: 有限结果必须逐位一致"
                );
            }
            let old_accept = old.is_finite() && old <= max_mse;
            let new_accept = new.is_finite() && new <= max_mse;
            assert_eq!(
                new_accept, old_accept,
                "case={case} max_mse={max_mse} old={old} new={new}: 接受区间必须完全一致"
            );
            for peak_upper in [
                (peak_ref - 1e-4).max(0.0),
                peak_ref,
                peak_ref + 1e-4,
                peak_ref + 0.5,
                1e6,
            ] {
                let fused =
                    banded_dtw_loc_with_peak_and_rem_lb(&a, &b, max_mse, &lb, peak_upper);
                if let Some((loc, peak)) = fused {
                    assert!(old.is_finite(), "融合实现不得在旧 DTW 失败时返回成功");
                    assert_eq!(
                        loc.to_bits(),
                        old.to_bits(),
                        "case={case} max_mse={max_mse}: loc_mse 必须逐位一致"
                    );
                    assert_eq!(
                        peak.to_bits(),
                        peak_ref.to_bits(),
                        "case={case}: 融合峰值必须逐位一致"
                    );
                }
                if old_accept && peak_ref <= peak_upper + 1e-4 {
                    let (loc, peak) = fused.expect("未触碰任何早退阈值时融合实现必须成功");
                    assert_eq!(loc.to_bits(), old.to_bits());
                    assert_eq!(peak.to_bits(), peak_ref.to_bits());
                }
                if peak_ref > peak_upper + 1e-4 {
                    assert!(fused.is_none(), "实时峰值上界超限必须早退");
                }
            }
        }
    }
}

#[test]
fn pause_anchor_masks_repeat_costs_and_fused_shape_pipeline_match_reference() {
    let long_words = [
        "gugeyouxiang",
        "kuaididanhao",
        "zhaoshangyinhang",
        "diannao",
        "daan",
        "shuangpin",
    ];
    for target in long_words {
        for pts in [
            stroke(target, 0.0, &[]),
            stroke(target, 0.2, &[0, 2, 4]),
            human_curved_stroke(target, 0.45, 0.20, 0.15),
        ] {
            let matcher = GlideMatcher::new(&keyboard(), &pts).expect("matcher");
            let anchors = matcher.pause_anchors_for_test();
            let masks = matcher.pause_anchor_masks_for_test();
            assert_eq!(masks.len(), anchors.len());
            let fast_mask = matcher.fast_pass_mask_for_test();
            let mut expected_fast_mask = 0u32;
            for (letter, &pen) in matcher.key_min_fast_pass_for_test().iter().enumerate() {
                if pen > 0.0 {
                    expected_fast_mask |= 1u32 << letter;
                }
            }
            assert_eq!(fast_mask, expected_fast_mask);
            for (anchor, &(mask, penalty)) in anchors.iter().zip(masks) {
                let mut expected = 0u32;
                for letter in 0..26usize {
                    let (cx, cy) = matcher.centers[letter];
                    if (cx - anchor.x).powi(2) + (cy - anchor.y).powi(2)
                        <= geometry::PAUSE_ANCHOR_COVER_RADIUS_SQ
                    {
                        expected |= 1u32 << letter;
                    }
                }
                assert_eq!(mask, expected);
                assert_eq!(penalty.to_bits(), anchor.penalty.to_bits());
            }
            // 掩码罚分与基于坐标的参考实现逐位一致（含多锚点累计顺序）。
            for word in ["guge", "youxiang", "daan", "diannao", "zhaoshang", "aaaa", "abc"] {
                let mut coords = Vec::new();
                let mut mask = 0u32;
                let mut prev = usize::MAX;
                for &b in word.as_bytes() {
                    if !b.is_ascii_lowercase() {
                        continue;
                    }
                    let idx = usize::from(b - b'a');
                    if idx != prev {
                        coords.push(matcher.centers[idx]);
                        mask |= 1u32 << idx;
                        prev = idx;
                    }
                }
                let expected = geometry::uncovered_pause_penalty(anchors, &coords);
                let got = matcher.uncovered_pause_penalty_mask_for_test(mask);
                assert_eq!(got.to_bits(), expected.to_bits());
            }
            let table = matcher.repeat_letter_cost_for_test();
            for (letter, &cost) in table.iter().enumerate() {
                let b = b'a' + letter as u8;
                if matches!(b, b'a' | b'e' | b'i' | b'o' | b'u') {
                    assert!(
                        cost.to_bits() == LETTER_COST.to_bits()
                            || cost.to_bits() == (LETTER_COST + REPEAT_COST).to_bits(),
                        "元音重复代价只能为两档之一: {b} -> {cost}"
                    );
                } else {
                    assert_eq!(cost.to_bits(), BOUNDARY_CONSONANT_REPEAT_COST.to_bits());
                }
            }
            for word in ["daan", "diannao", "zhongguo", "aa", "eeoo", "hello", "nihaoma"] {
                let mut expected = 0.0f32;
                let bytes = word.as_bytes();
                for i in 1..bytes.len() {
                    if bytes[i] == bytes[i - 1] {
                        expected += if bytes[i].is_ascii_lowercase() {
                            matcher.repeat_letter_cost_for_test()[usize::from(bytes[i] - b'a')]
                        } else {
                            BOUNDARY_CONSONANT_REPEAT_COST
                        };
                    }
                }
                assert_eq!(
                    matcher.chinese_repeat_cost_for_test(word).to_bits(),
                    expected.to_bits()
                );
            }
            // 全链路：字节入口与非字节入口逐位一致，覆盖末步直算、重复代价与融合形状通道。
            for &word in &[
                "gugeyouxiang",
                "kuaididanhao",
                "zhaoshang",
                "diannao",
                "daan",
                "shaodeng",
                "xiangjiao",
                "nihao",
                "ta",
                "zqxzqx",
                "gugeyouxiangguge",
            ] {
                for mode in [GlideDecodeMode::Preview, GlideDecodeMode::Final] {
                    for cap in [4.0f32, 8.0, 12.0, 20.0, f32::INFINITY] {
                        let str_path = matcher.score_pinyin_dual_bounded(word, mode, cap);
                        let bytes_path =
                            matcher.score_pinyin_dual_bytes_for_test(word.as_bytes(), mode, cap);
                        match (str_path, bytes_path) {
                            (Some(a), Some(b)) => assert_eq!(a.to_bits(), b.to_bits()),
                            (None, None) => {}
                            _ => panic!("word={word} mode={mode:?} cap={cap}: 路径结果不一致"),
                        }
                    }
                    let exact = matcher.score_pinyin_dual_with_mode(word, mode);
                    let bytes_exact =
                        matcher.score_pinyin_dual_bytes_for_test(word.as_bytes(), mode, f32::INFINITY);
                    match (exact, bytes_exact) {
                        (Some(a), Some(b)) => assert_eq!(a.to_bits(), b.to_bits()),
                        (None, None) => {}
                        _ => panic!("word={word}: 无界字节路径不一致"),
                    }
                }
            }
        }
    }
    // 停留点预判：显式在 `a` 键停留应把元音重复代价降为 LETTER_COST。
    let dwell_pts = stroke("dan", 0.0, &[1]);
    let dwell_matcher = GlideMatcher::new(&keyboard(), &dwell_pts).expect("matcher");
    assert_eq!(
        dwell_matcher.repeat_letter_cost_for_test()[0].to_bits(),
        LETTER_COST.to_bits()
    );
    let no_dwell_matcher =
        GlideMatcher::new(&keyboard(), &stroke("dan", 0.0, &[])).expect("matcher");
    assert_eq!(
        no_dwell_matcher.repeat_letter_cost_for_test()[0].to_bits(),
        (LETTER_COST + REPEAT_COST).to_bits()
    );
}

#[test]
fn strict_dense_reference_and_binary_bytes_buckets_match_full_paths() {
    // 独立稠密严格 DP 参考：与生产严格位置通道（末步直算+掩码预检）逐位对比。
    fn dense_strict(matcher: &GlideMatcher, word: &str) -> Option<f32> {
        let bytes = word.as_bytes();
        if !(2..=MAX_GLIDE_LETTERS).contains(&bytes.len()) {
            return None;
        }
        let first_b = bytes[0];
        let last_b = bytes[bytes.len() - 1];
        if !first_b.is_ascii_lowercase() || !last_b.is_ascii_lowercase() {
            return None;
        }
        let first = usize::from(first_b - b'a');
        let last = usize::from(last_b - b'a');
        let decoder = &matcher.decoder;
        let final_sample = decoder.count - 1;
        if decoder.reach[first].first() != Some(&0)
            || decoder.reach[last].last() != Some(&final_sample)
        {
            return None;
        }
        let mut keys: Vec<usize> = Vec::new();
        for &b in bytes {
            if !b.is_ascii_lowercase() {
                return None;
            }
            let idx = usize::from(b - b'a');
            if decoder.reach[idx].is_empty() {
                return None;
            }
            if keys.last().copied() != Some(idx) {
                keys.push(idx);
            }
        }
        if keys.len() < 2 || !decoder.reach[keys[0]].contains(&0) {
            return None;
        }
        let mut costs = vec![f32::INFINITY; decoder.count];
        costs[0] = decoder.align[keys[0]].as_ref()?[0] + LETTER_COST;
        for pair in keys.windows(2) {
            let line = decoder.line(pair[0], pair[1])?;
            let align = decoder.align[pair[1]].as_ref()?;
            let mut next = vec![f32::INFINITY; decoder.count];
            let prior = &decoder.reach[pair[0]];
            for &at in &decoder.reach[pair[1]] {
                let mut best = f32::INFINITY;
                for &idx in prior {
                    if idx >= at || !costs[idx].is_finite() {
                        continue;
                    }
                    best = best.min(costs[idx] - line[idx]);
                }
                if best.is_finite() {
                    next[at] = best + line[at - 1] + align[at] + LETTER_COST;
                }
            }
            costs = next;
        }
        let score = costs[decoder.count - 1];
        score.is_finite().then_some(score)
    }

    let kb = keyboard();
    let words = [
        "nihao", "nihaoa", "nihaoo", "diannao", "zhongguo", "zhaoshang", "gugeyouxiang",
        "gugeyouxiangg", "shuangpin", "xianzai", "zaoshang", "ta", "de", "aa", "qwerty",
        "hello", "meeting", "daan", "diannao", "a", "ba", "abc",
    ];
    for trace in ["gugeyouxiang", "zhaoshangyinhang", "diannao", "shuangpin", "nihao", "hello"] {
        for pts in [
            stroke(trace, 0.0, &[]),
            stroke(trace, 0.18, &[1, 3]),
            human_curved_stroke(trace, 0.4, 0.18, 0.12),
        ] {
            let matcher = GlideMatcher::new(&kb, &pts).expect("matcher");
            for &word in &words {
                assert_eq!(
                    matcher.score(word).map(f32::to_bits),
                    dense_strict(&matcher, word).map(f32::to_bits),
                    "trace={trace} word={word}: 严格位置通道末步直算必须与稠密参考逐位一致"
                );
            }
        }
    }

    // 构造小型二进制词库，对比旧 `&str` 桶遍历、字节桶遍历与整词双通道计分路径。
    let dir = tempfile::tempdir().expect("tempdir");
    let py_path = dir.path().join("pinyin.db");
    let bin_path = dir.path().join("msime-glide.bin");
    {
        let conn = rusqlite::Connection::open(&py_path).expect("open sqlite");
        conn.execute_batch(
            "CREATE TABLE tbl_2_g (key TEXT, jp TEXT, value TEXT, weight INTEGER);
             CREATE TABLE tbl_2_y (key TEXT, jp TEXT, value TEXT, weight INTEGER);
             CREATE TABLE tbl_4_g (key TEXT, jp TEXT, value TEXT, weight INTEGER);
             INSERT INTO tbl_2_g VALUES ('gu''ge', 'gg', '谷歌', 9000000);
             INSERT INTO tbl_2_g VALUES ('gu''he', 'gh', '顾和', 80000);
             INSERT INTO tbl_2_g VALUES ('gu''ye', 'gy', '古也', 60000);
             INSERT INTO tbl_2_y VALUES ('you''xiang', 'yx', '邮箱', 9000000);
             INSERT INTO tbl_2_y VALUES ('you''xian', 'yx', '有限', 700000);
             INSERT INTO tbl_4_g VALUES ('gu''ge''you''xiang', 'ggyx', '谷歌邮箱', 3000000);",
        )
        .expect("seed sqlite");
    }
    build_glide_lexicon_bin(&py_path, None, &bin_path).expect("build glide bin");
    let bin = GlideLexiconBin::load(&bin_path).expect("load glide bin");
    let all_mask = (1u32 << 26) - 1;

    let mut str_filtered = Vec::new();
    let mut max_len = MAX_GLIDE_LETTERS;
    let keep = bin.for_each_quanpin_bucket_len_filtered_budgeted(
        usize::from(b'g' - b'a'),
        usize::from(b'e' - b'a'),
        all_mask,
        2,
        &mut max_len,
        0,
        |letters, _| {
            str_filtered.push(letters.to_owned());
            true
        },
    );
    assert!(keep);
    let mut bytes_filtered = Vec::new();
    let mut max_len = MAX_GLIDE_LETTERS;
    let keep = bin.for_each_quanpin_bucket_len_filtered_budgeted_bytes(
        usize::from(b'g' - b'a'),
        usize::from(b'e' - b'a'),
        all_mask,
        2,
        &mut max_len,
        0,
        |letters, _| {
            bytes_filtered.push(std::str::from_utf8(letters).unwrap().to_owned());
            true
        },
    );
    assert!(keep);
    assert_eq!(str_filtered, bytes_filtered);

    let mut str_long = Vec::new();
    let mut max_len = MAX_GLIDE_LETTERS;
    bin.for_each_quanpin_bucket_long_words(
        usize::from(b'g' - b'a'),
        usize::from(b'e' - b'a'),
        all_mask,
        3,
        9,
        &mut max_len,
        0,
        |letters, _| {
            str_long.push(letters.to_owned());
            true
        },
    );
    let mut bytes_long = Vec::new();
    let mut max_len = MAX_GLIDE_LETTERS;
    bin.for_each_quanpin_bucket_long_words_bytes(
        usize::from(b'g' - b'a'),
        usize::from(b'e' - b'a'),
        all_mask,
        3,
        9,
        &mut max_len,
        0,
        |letters, _| {
            bytes_long.push(std::str::from_utf8(letters).unwrap().to_owned());
            true
        },
    );
    assert_eq!(str_long, bytes_long);

    let mut str_syms = Vec::new();
    bin.for_each_quanpin_bucket_by_syms(
        usize::from(b'g' - b'a'),
        usize::from(b'e' - b'a'),
        all_mask,
        2,
        0,
        0,
        |letters, weight, syms| str_syms.push((letters.to_owned(), weight, syms)),
    );
    let mut bytes_syms = Vec::new();
    bin.for_each_quanpin_bucket_by_syms_bytes(
        usize::from(b'g' - b'a'),
        usize::from(b'e' - b'a'),
        all_mask,
        2,
        0,
        0,
        |letters, weight, syms| {
            bytes_syms.push((std::str::from_utf8(letters).unwrap().to_owned(), weight, syms))
        },
    );
    assert_eq!(str_syms, bytes_syms);

    let pts = stroke("gugeyouxiang", 0.0, &[]);
    let matcher = GlideMatcher::new(&kb, &pts).expect("matcher");
    let entries = [
        GlideLexiconEntry::from_key("gu'ge").unwrap(),
        GlideLexiconEntry::from_key("gu'he").unwrap(),
        GlideLexiconEntry::from_key("gu'ye").unwrap(),
        GlideLexiconEntry::from_key("you'xiang").unwrap(),
        GlideLexiconEntry::from_key("you'xian").unwrap(),
        GlideLexiconEntry::from_key("gu'ge'you'xiang").unwrap(),
    ];
    for mode in [GlideDecodeMode::Preview, GlideDecodeMode::Final] {
        let lex = matcher.score_lexicon_with_mode(&entries, 8, mode);
        let binary = matcher.score_binary_lexicon(&bin, 8, mode);
        for hit in &binary {
            let direct = matcher
                .score_pinyin_dual_with_mode(&hit.letters, mode)
                .expect("二进制命中必须可通过整词双通道");
            assert_eq!(hit.cost.to_bits(), direct.to_bits());
        }
        assert!(!lex.is_empty());
        assert!(!binary.is_empty());
        assert_eq!(lex.len(), binary.len(), "mode={mode:?}: 词条集合应一致");
        for (a, b) in lex.iter().zip(&binary) {
            assert_eq!(a.letters, b.letters, "mode={mode:?}: 排序字母不一致");
            assert_eq!(a.cost.to_bits(), b.cost.to_bits(), "mode={mode:?}: 分数必须逐位一致");
        }
    }
}


/// 构造词的锐角形状模板输入：去重连续字母键心坐标、段长、总弧长与端点对齐代价。
fn sharp_template_inputs(
    matcher: &GlideMatcher,
    word: &str,
) -> (Vec<(f32, f32)>, Vec<f32>, f32, f32) {
    let mut coords = Vec::new();
    let mut seg_lens = Vec::new();
    let mut letters = Vec::new();
    let mut prev = usize::MAX;
    for &b in word.as_bytes() {
        let idx = usize::from(b - b'a');
        if idx == prev {
            continue;
        }
        if !letters.is_empty() {
            let seg = matcher.key_dist[prev * 26 + idx];
            seg_lens.push(seg);
        }
        coords.push(matcher.centers[idx]);
        letters.push(idx);
        prev = idx;
    }
    let arc_len: f32 = seg_lens.iter().sum();
    let first = letters[0];
    let last = *letters.last().unwrap();
    let sc = matcher.centers[first];
    let ec = matcher.centers[last];
    let start_d2 =
        (matcher.start_point.0 - sc.0).powi(2) + (matcher.start_point.1 - sc.1).powi(2);
    let end_d2 = (matcher.end_point.0 - ec.0).powi(2) + (matcher.end_point.1 - ec.1).powi(2);
    let endpoint_cost = (start_d2 + end_d2) / ALIGN_SCALE * ENDPOINT_ALIGN_WEIGHT;
    (coords, seg_lens, arc_len, endpoint_cost)
}

/// 独立参考：按等弧长把折线重采样成 `N` 个点（与生产实现保持相同插值顺序，仅用于校验）。
fn reference_resample_hd48(points: &[(f32, f32)]) -> [(f32, f32); LONG_SHAPE_POINTS] {
    const N: usize = LONG_SHAPE_POINTS;
    let mut raw = [(0.0f32, 0.0f32); N];
    if points.is_empty() {
        return raw;
    }
    if points.len() == 1 {
        raw.fill(points[0]);
        return raw;
    }
    let total_len: f32 = points
        .windows(2)
        .map(|pair| {
            ((pair[1].0 - pair[0].0).powi(2) + (pair[1].1 - pair[0].1).powi(2)).sqrt()
        })
        .sum();
    if total_len <= 1e-5 {
        raw.fill(points[0]);
        return raw;
    }
    raw[0] = points[0];
    raw[N - 1] = points[points.len() - 1];
    let step = total_len / (N - 1) as f32;
    let mut seg_idx = 0usize;
    let mut seg_start_arc = 0.0f32;
    let mut seg_len = ((points[1].0 - points[0].0).powi(2)
        + (points[1].1 - points[0].1).powi(2))
    .sqrt();
    for k in 1..(N - 1) {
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
    raw
}

/// 独立参考：48 点 `±LONG_DTW_BAND` 带状 DTW 全矩阵（不早退、不使用 `LB_Keogh`）。
fn reference_wide_dtw(
    a: &[(f32, f32); LONG_SHAPE_POINTS],
    b: &[(f32, f32); LONG_SHAPE_POINTS],
) -> f32 {
    const N: usize = LONG_SHAPE_POINTS;
    const BAND: usize = LONG_DTW_BAND;
    let mut table = [[f32::INFINITY; N]; N];
    for i in 0..N {
        let j_lo = i.saturating_sub(BAND);
        let j_hi = (i + BAND).min(N - 1);
        for j in j_lo..=j_hi {
            let dx = a[i].0 - b[j].0;
            let dy = a[i].1 - b[j].1;
            let d = dx * dx + dy * dy;
            table[i][j] = if i == 0 && j == 0 {
                d
            } else {
                let above = if i > 0 { table[i - 1][j] } else { f32::INFINITY };
                let diag = if i > 0 && j > 0 {
                    table[i - 1][j - 1]
                } else {
                    f32::INFINITY
                };
                let left = if j > 0 && j - 1 >= j_lo {
                    table[i][j - 1]
                } else {
                    f32::INFINITY
                };
                d + above.min(diag).min(left)
            };
        }
    }
    table[N - 1][N - 1]
}

/// 独立参考：48 点 `±LONG_DTW_BAND` 窗口内的逐行最小距离峰值。
fn reference_wide_peak(
    a: &[(f32, f32); LONG_SHAPE_POINTS],
    b: &[(f32, f32); LONG_SHAPE_POINTS],
) -> f32 {
    const N: usize = LONG_SHAPE_POINTS;
    const BAND: usize = LONG_DTW_BAND;
    let mut peak = 0.0f32;
    for i in 0..N {
        let mut best = f32::INFINITY;
        for j in i.saturating_sub(BAND)..=(i + BAND).min(N - 1) {
            let dx = a[i].0 - b[j].0;
            let dy = a[i].1 - b[j].1;
            best = best.min(dx * dx + dy * dy);
        }
        peak = peak.max(best);
    }
    peak
}

#[test]
fn short_and_medium_strokes_skip_long_shape_and_hd48_match_dual_bits() {
    let kb = keyboard();
    let cases: Vec<(&str, Vec<GlidePoint>, &[&str])> = vec![
        ("nihao", stroke("nihao", 0.0, &[]), &["nihao", "niyao"]),
        ("guge", stroke("guge", 0.2, &[]), &["guge", "guhe"]),
        (
            "niao_fast",
            timed_stroke_segments(&[("ni", 2.0), ("ia", 0.45), ("ao", 1.8)], 12.0),
            &["niao", "niyao", "nihao"],
        ),
    ];
    for (label, pts, words) in cases {
        let matcher = GlideMatcher::new(&kb, &pts).expect("matcher");
        assert!(
            matcher.stroke_arc_len < LONG_SHAPE_ARC_THRESHOLD,
            "{label}: 短/中轨迹不应达到 48 点阈值，arc={}",
            matcher.stroke_arc_len
        );
        assert!(
            !matcher.has_long_shape(),
            "{label}: 短/中轨迹不应构造 48 点高分辨率数据"
        );
        for &word in words {
            for mode in [GlideDecodeMode::Preview, GlideDecodeMode::Final] {
                let dual = matcher.score_pinyin_dual_with_mode(word, mode);
                let hd48 = matcher.score_pinyin_dual_hd48(word, mode);
                match (dual, hd48) {
                    (Some(a), Some(b)) => assert_eq!(
                        a.to_bits(),
                        b.to_bits(),
                        "{label} word={word} mode={mode:?}: 短轨迹 hd48 入口必须回退到 24 点逐位一致"
                    ),
                    (None, None) => {}
                    _ => panic!(
                        "{label} word={word} mode={mode:?}: 短轨迹两入口结果不一致 dual={dual:?} hd48={hd48:?}"
                    ),
                }
            }
        }
    }
}

#[test]
fn long_multi_turn_timed_stroke_skips_fast_pass_and_hd48_discriminates_bounded() {
    let kb = keyboard();
    let pts = timed_stroke_segments(
        &[
            ("gu", 2.2),
            ("ug", 2.2),
            ("ge", 0.5),
            ("ey", 1.8),
            ("yo", 1.8),
            ("ou", 0.5),
            ("ux", 2.0),
            ("xi", 0.5),
            ("ia", 2.0),
            ("an", 0.55),
            ("ng", 1.8),
        ],
        12.0,
    );
    let matcher = GlideMatcher::new(&kb, &pts).expect("matcher");
    assert!(
        matcher.stroke_arc_len >= LONG_SHAPE_ARC_THRESHOLD,
        "四字长词变速轨迹应达到超长阈值，arc={}",
        matcher.stroke_arc_len
    );
    assert!(matcher.has_long_shape(), "超长轨迹必须构造 48 点高分辨率通道");
    assert_eq!(
        matcher.fast_pass_mask_for_test(),
        0,
        "超长轨迹应豁免共线高速掠过罚分位掩码"
    );
    assert!(
        matcher
            .key_min_fast_pass_for_test()
            .iter()
            .all(|&penalty| penalty == 0.0),
        "超长轨迹应保持 key_min_fast_pass 全 0.0"
    );

    // H2 入口与 24 点通道都应把真实长词排在错字竞品之前。
    let real24 = matcher
        .score_pinyin_dual_with_mode("gugeyouxiang", GlideDecodeMode::Final)
        .expect("真实长词 24 点计分");
    let real48 = matcher
        .score_pinyin_dual_hd48("gugeyouxiang", GlideDecodeMode::Final)
        .expect("真实长词 hd48 计分");
    let typo1_48 = matcher
        .score_pinyin_dual_hd48("gugepuxiang", GlideDecodeMode::Final)
        .expect("错字竞品 gugepuxiang hd48 计分");
    let typo2_48 = matcher
        .score_pinyin_dual_hd48("guigepuxiang", GlideDecodeMode::Final)
        .expect("错字竞品 guigepuxiang hd48 计分");
    let typo1_24 = matcher
        .score_pinyin_dual_with_mode("gugepuxiang", GlideDecodeMode::Final)
        .expect("错字竞品 gugepuxiang 24 点计分");
    assert!(
        real48 + 1.8 < typo1_48,
        "hd48 真实长词 ({real48:.3}) 应明显优于近邻错字 gugepuxiang ({typo1_48:.3})"
    );
    assert!(
        typo1_48 + 2.0 < typo2_48,
        "hd48 近邻错字 ({typo1_48:.3}) 应明显优于远邻错字 guigepuxiang ({typo2_48:.3})"
    );
    assert!(
        real24 + 1.8 < typo1_24,
        "24 点通道真实长词 ({real24:.3}) 应保持对错字 ({typo1_24:.3}) 的区分"
    );

    // 48 点形状模板本身也应对真实长词与错字给出清晰几何区分，并验证有界早退与无界结果一致。
    let (real_coords, real_segs, real_arc, real_endpoint) =
        sharp_template_inputs(&matcher, "gugeyouxiang");
    let real_template = matcher
        .eval_shape_template_hd48_bounded_for_test(
            &real_coords,
            Some((&real_segs, real_arc)),
            real_endpoint,
            real_coords.len(),
            0.0,
            0.0,
            f32::INFINITY,
        )
        .expect("真实长词 48 点模板应可评估");
    let (typo_coords, typo_segs, typo_arc, typo_endpoint) =
        sharp_template_inputs(&matcher, "gugepuxiang");
    let typo_template = matcher
        .eval_shape_template_hd48_bounded_for_test(
            &typo_coords,
            Some((&typo_segs, typo_arc)),
            typo_endpoint,
            typo_coords.len(),
            0.0,
            0.0,
            f32::INFINITY,
        )
        .expect("错字竞品 48 点模板应可评估");
    assert!(
        real_template + 0.5 < typo_template,
        "48 点模板真实长词 ({real_template:.3}) 应低于错字竞品 ({typo_template:.3})"
    );

    let bounded_below = matcher.eval_shape_template_hd48_bounded_for_test(
        &real_coords,
        Some((&real_segs, real_arc)),
        real_endpoint,
        real_coords.len(),
        0.0,
        0.0,
        real_template - 1e-3,
    );
    assert!(
        bounded_below.is_none(),
        "紧上界低于模板代价时必须有界早退返回 None"
    );
    for cap in [
        real_template + 1e-4,
        real_template + 1e-3,
        real_template + 0.5,
    ] {
        let bounded = matcher
            .eval_shape_template_hd48_bounded_for_test(
                &real_coords,
                Some((&real_segs, real_arc)),
                real_endpoint,
                real_coords.len(),
                0.0,
                0.0,
                cap,
            )
            .unwrap_or_else(|| panic!("cap={cap} 高于模板代价时不应早退"));
        assert_eq!(
            bounded.to_bits(),
            real_template.to_bits(),
            "cap={cap} 有界与无界返回必须逐位一致"
        );
    }
    // 恰好等于代价时生产函数要求 `cost < max_cost`，应落空。
    let at_exact = matcher.eval_shape_template_hd48_bounded_for_test(
        &real_coords,
        Some((&real_segs, real_arc)),
        real_endpoint,
        real_coords.len(),
        0.0,
        0.0,
        real_template,
    );
    assert!(
        at_exact.is_none(),
        "max_cost 恰等于代价时严格 `<` 判定应返回 None"
    );
}

#[test]
fn hd48_resample_envelope_and_banded_dtw_wide_match_reference_bits_and_boundaries() {
    const N: usize = LONG_SHAPE_POINTS;
    const BAND: usize = LONG_DTW_BAND;
    assert_eq!(N, 48);
    assert_eq!(BAND, 3);
    let mut state = 0x48d7_48b3_6c5a_91e7u64;
    for case in 0..96 {
        let point_count = 8 + (case % 25);
        let mut points = Vec::with_capacity(point_count);
        let mut x = next_unit(&mut state) * 2.0;
        let mut y = next_unit(&mut state) * 2.0;
        for _ in 0..point_count {
            points.push((x, y));
            x += (next_unit(&mut state) - 0.5) * 1.8;
            y += (next_unit(&mut state) - 0.5) * 1.8;
        }
        if case % 19 == 0 {
            for p in &mut points {
                *p = (0.75, -0.5);
            }
        }
        let template_count = 6 + (case % 17);
        let mut template_points = Vec::with_capacity(template_count);
        let mut tx = next_unit(&mut state) * 2.0;
        let mut ty = next_unit(&mut state) * 2.0;
        for _ in 0..template_count {
            template_points.push((tx, ty));
            tx += (next_unit(&mut state) - 0.5) * 1.6;
            ty += (next_unit(&mut state) - 0.5) * 1.6;
        }

        // 48 点重采样与独立参考一致，并验证首尾端点。
        let (l_raw, l_norm, _dirs, total_len) = resample_polyline_hd48(&points);
        let expected_raw = reference_resample_hd48(&points);
        for k in 0..N {
            assert!(
                (l_raw[k].0 - expected_raw[k].0).abs() <= 1e-5
                    && (l_raw[k].1 - expected_raw[k].1).abs() <= 1e-5,
                "case={case} k={k}: 48 点重采样偏移 {} vs {}",
                l_raw[k].0,
                expected_raw[k].0
            );
        }
        assert_eq!(l_raw[0], points[0], "case={case}: 首点必须保持原起点");
        assert_eq!(
            l_raw[N - 1],
            *points.last().unwrap(),
            "case={case}: 尾点必须保持原终点"
        );
        assert!(total_len >= 0.0);

        // ±3 包络必须与暴力窗口最小/最大逐位一致。
        let (raw_env_min, raw_env_max) = compute_dtw_envelope_n::<N, BAND>(&l_raw);
        for j in 0..N {
            let mut min_x = f32::INFINITY;
            let mut min_y = f32::INFINITY;
            let mut max_x = f32::NEG_INFINITY;
            let mut max_y = f32::NEG_INFINITY;
            for &(px, py) in &l_raw[j.saturating_sub(BAND)..=(j + BAND).min(N - 1)] {
                min_x = min_x.min(px);
                min_y = min_y.min(py);
                max_x = max_x.max(px);
                max_y = max_y.max(py);
            }
            assert_eq!(raw_env_min[j].0.to_bits(), min_x.to_bits(), "case={case} j={j}");
            assert_eq!(raw_env_min[j].1.to_bits(), min_y.to_bits(), "case={case} j={j}");
            assert_eq!(raw_env_max[j].0.to_bits(), max_x.to_bits(), "case={case} j={j}");
            assert_eq!(raw_env_max[j].1.to_bits(), max_y.to_bits(), "case={case} j={j}");
        }

        // 模板侧 48 点重采样 + LB_Keogh 下界与归一化。
        let seg_lens: Vec<f32> = template_points
            .windows(2)
            .map(|pair| {
                ((pair[1].0 - pair[0].0).powi(2) + (pair[1].1 - pair[0].1).powi(2)).sqrt()
            })
            .collect();
        let template_total: f32 = seg_lens.iter().sum();
        let mut word_raw = [(0.0f32, 0.0f32); N];
        let mut lb_raw = [0.0f32; N];
        let stats = resample_raw_and_lb_keogh_n::<N>(
            &template_points,
            &seg_lens,
            template_total,
            &raw_env_min,
            &raw_env_max,
            f32::INFINITY,
            &mut word_raw,
            &mut lb_raw,
        )
        .expect("无穷上界下重采样不应早退");
        for k in 0..N {
            let lb = lb_box_dist(word_raw[k], raw_env_min[k], raw_env_max[k]);
            assert_eq!(lb_raw[k].to_bits(), lb.to_bits(), "case={case} k={k}");
        }
        let (norm_env_min, norm_env_max) = compute_dtw_envelope_n::<N, BAND>(&l_norm);
        let mut word_norm = [(0.0f32, 0.0f32); N];
        let mut lb_norm = [0.0f32; N];
        assert!(normalize_shape_and_lb_keogh_n::<N>(
            &word_raw,
            &stats,
            &norm_env_min,
            &norm_env_max,
            f32::INFINITY,
            &mut word_norm,
            &mut lb_norm,
        ));

        let exact_shape = reference_wide_dtw(&l_norm, &word_norm);
        let exact_loc = reference_wide_dtw(&l_raw, &word_raw);
        let peak_ref = reference_wide_peak(&l_raw, &word_raw);
        let zero_lb = [0.0f32; N];

        let (plain_shape, _) =
            banded_dtw_wide::<N, false, false>(&l_norm, &word_norm, f32::INFINITY, &zero_lb, 0.0);
        let (plain_loc, _) =
            banded_dtw_wide::<N, false, false>(&l_raw, &word_raw, f32::INFINITY, &zero_lb, 0.0);
        assert_eq!(
            plain_shape.to_bits(),
            exact_shape.to_bits(),
            "case={case}: 无早退 48 点形状 DTW 必须与参考全矩阵逐位一致"
        );
        assert_eq!(
            plain_loc.to_bits(),
            exact_loc.to_bits(),
            "case={case}: 无早退 48 点位置 DTW 必须与参考全矩阵逐位一致"
        );

        let mut total_candidates = vec![
            0.0,
            (exact_shape * 0.85).max(0.0),
            (exact_shape - 1e-3).max(0.0),
            exact_shape,
            exact_shape + 1e-3,
            exact_shape * 1.25 + 1e-2,
            0.26 * N as f32,
            3.2 * N as f32,
            f32::INFINITY,
        ];
        if case % 3 == 0 {
            total_candidates.push((exact_shape * 0.9999).max(0.0));
        }
        for max_total in total_candidates {
            let (shape_total, _) = banded_dtw_wide::<N, true, false>(
                &l_norm,
                &word_norm,
                max_total,
                &lb_norm,
                0.0,
            );
            if shape_total.is_finite() {
                assert_eq!(
                    shape_total.to_bits(),
                    exact_shape.to_bits(),
                    "case={case} max_total={max_total}: 带 LB 早退的有限结果不得偏移"
                );
            }
            if exact_shape <= max_total {
                assert!(
                    shape_total.is_finite(),
                    "case={case} max_total={max_total}: 实际总误差未超上界时不得假早退"
                );
            }
            if !shape_total.is_finite() {
                assert!(
                    exact_shape > max_total,
                    "case={case} max_total={max_total}: 未超上界不得早退"
                );
            }

            let peak_uppers = [
                (peak_ref - 1e-4).max(0.0),
                peak_ref,
                peak_ref + 1e-4,
                peak_ref + 0.5,
                1.0e6,
            ];
            for peak_upper in peak_uppers {
                let (loc_total, peak) = banded_dtw_wide::<N, true, true>(
                    &l_raw,
                    &word_raw,
                    max_total,
                    &lb_raw,
                    peak_upper,
                );
                if loc_total.is_finite() {
                    assert_eq!(
                        loc_total.to_bits(),
                        exact_loc.to_bits(),
                        "case={case} max_total={max_total} peak_upper={peak_upper}: loc 总误差必须逐位一致"
                    );
                    assert_eq!(
                        peak.to_bits(),
                        peak_ref.to_bits(),
                        "case={case} max_total={max_total} peak_upper={peak_upper}: 融合峰值必须逐位一致"
                    );
                }
                if exact_loc <= max_total && peak_ref <= peak_upper + 1e-4 {
                    assert!(
                        loc_total.is_finite(),
                        "case={case} max_total={max_total} peak_upper={peak_upper}: 未触界时不得假早退"
                    );
                }
                if peak_ref > peak_upper + 1e-4 {
                    assert!(
                        !loc_total.is_finite(),
                        "case={case} max_total={max_total} peak_upper={peak_upper}: 峰值超界必须早退"
                    );
                }
            }
        }
    }
}

#[test]
fn hd48_banded_dtw_wide_with_warp_matches_total_peak_and_monotonic_band_path() {
    const N: usize = LONG_SHAPE_POINTS;
    let mut state = 0x51a7_9e23_c41d_88b3u64;
    let mut next_f32 = || -> f32 {
        state = state.wrapping_mul(6364136223846793005).wrapping_add(1442695040888963407);
        let bits = (state >> 40) as u32;
        bits as f32 / ((1u32 << 24) as f32)
    };
    for case in 0..32usize {
        let mut a = [(0.0f32, 0.0f32); N];
        let mut b = [(0.0f32, 0.0f32); N];
        for i in 0..N {
            let t = i as f32 / (N - 1) as f32;
            a[i] = (t * 9.0 + (t * 11.0).sin() * 1.4, (t * 7.0).cos() * 1.5);
            // 构造轻微局部相位偏移（±1.5 步）+ 噪声，覆盖真实发卡弯偏移
            let shifted = (t + 0.025 * (t * std::f32::consts::PI).sin()).clamp(0.0, 1.0);
            b[i] = (
                shifted * 9.0 + (shifted * 11.0).sin() * 1.4 + (next_f32() - 0.5) * 0.35,
                (shifted * 7.0).cos() * 1.5 + (next_f32() - 0.5) * 0.35,
            );
        }
        let (env_min, env_max) = compute_dtw_envelope_n::<N, LONG_DTW_BAND>(&a);
        let mut lb = [0.0f32; N];
        for i in 0..N {
            lb[i] = lb_box_dist(b[i], env_min[i], env_max[i]);
        }
        let (ref_total, ref_peak) =
            banded_dtw_wide::<N, true, true>(&a, &b, f32::INFINITY, &lb, 1.0e6);
        let (warp_total, warp_peak, warp_j) =
            banded_dtw_wide_with_warp::<N, true, true>(&a, &b, f32::INFINITY, &lb, 1.0e6);
        assert_eq!(
            warp_total.to_bits(),
            ref_total.to_bits(),
            "case={case}: banded_dtw_wide_with_warp 总误差必须与 banded_dtw_wide 逐位一致"
        );
        assert_eq!(
            warp_peak.to_bits(),
            ref_peak.to_bits(),
            "case={case}: banded_dtw_wide_with_warp 峰值误差必须与 banded_dtw_wide 逐位一致"
        );
        for i in 0..N {
            let j = usize::from(warp_j[i]);
            assert!(
                j < N && j.abs_diff(i) <= LONG_DTW_BAND,
                "case={case} i={i} j={j}: 对齐路径必须严格落在 Sakoe-Chiba 带宽 ±{LONG_DTW_BAND} 内"
            );
            if i > 0 {
                assert!(
                    warp_j[i] >= warp_j[i - 1],
                    "case={case} i={i}: DTW 回溯路径必须单调不减 ({} < {})",
                    warp_j[i],
                    warp_j[i - 1]
                );
            }
        }
        // 早退一致性：低于精确总误差或低于峰值上界时两者必须同时返回 INF
        let tight_total = (ref_total * 0.85).max(0.0);
        let (r_cut, _) = banded_dtw_wide::<N, true, true>(&a, &b, tight_total, &lb, 1.0e6);
        let (w_cut, _, _) =
            banded_dtw_wide_with_warp::<N, true, true>(&a, &b, tight_total, &lb, 1.0e6);
        assert_eq!(r_cut.is_finite(), w_cut.is_finite());
        let tight_peak = (ref_peak - 1e-2).max(0.0);
        let (r_pk, _) = banded_dtw_wide::<N, true, true>(&a, &b, f32::INFINITY, &lb, tight_peak);
        let (w_pk, _, _) =
            banded_dtw_wide_with_warp::<N, true, true>(&a, &b, f32::INFINITY, &lb, tight_peak);
        assert_eq!(r_pk.is_finite(), w_pk.is_finite());
    }
    assert!((LONG_SLOW_VALLEY_SCALE - 0.5).abs() < 1e-6);
    assert!((LONG_SLOW_VALLEY_ARC_START - 40.0).abs() < 1e-6);
    assert!((LONG_SLOW_VALLEY_ARC_END - 48.0).abs() < 1e-6);
    assert!((slow_valley_scale_for_arc(28.0) - 1.0).abs() < 1e-6);
    assert!((slow_valley_scale_for_arc(40.0) - 1.0).abs() < 1e-6);
    assert!((slow_valley_scale_for_arc(44.0) - 0.75).abs() < 1e-6);
    assert!((slow_valley_scale_for_arc(48.0) - 0.5).abs() < 1e-6);
    assert!((slow_valley_scale_for_arc(64.0) - 0.5).abs() < 1e-6);
    let mut prev = 1.0f32;
    for step in 38..=52 {
        let cur = slow_valley_scale_for_arc(step as f32);
        assert!(cur <= prev + 1e-6 && cur >= LONG_SLOW_VALLEY_SCALE - 1e-6);
        prev = cur;
    }
}

#[test]
fn hd48_dual_bounded_matches_unbounded_and_respects_cutoff() {
    let kb = keyboard();
    // 构造弧长 >= 28 键的超长笔画，确保启用 48 点高分辨率通道
    let points = stroke("kuaididanhao", 0.0, &[]);
    let matcher = GlideMatcher::new(&kb, &points).unwrap();
    assert!(
        matcher.has_long_shape(),
        "kuaididanhao 轨迹应启用 48 点高分辨率通道"
    );
    let exact = matcher
        .score_pinyin_dual_hd48("kuaididanhao", GlideDecodeMode::Final)
        .expect("48 点无界评分应命中目标词");
    let loose = matcher
        .score_pinyin_dual_hd48_bounded("kuaididanhao", GlideDecodeMode::Final, exact + 0.5)
        .expect("宽松上界必须与无界结果一致");
    assert_eq!(
        loose.to_bits(),
        exact.to_bits(),
        "48 点有界评分在未触界时必须与无界评分逐位一致"
    );
    let tight = matcher.score_pinyin_dual_hd48_bounded(
        "kuaididanhao",
        GlideDecodeMode::Final,
        (exact - 0.25).max(0.0),
    );
    assert!(
        tight.is_none(),
        "48 点有界评分在目标代价不低于上界时必须严格返回 None"
    );
}
