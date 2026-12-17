use super::*;
use lexicon::{banded_dtw_mse_bounded, SHAPE_POINTS};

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
