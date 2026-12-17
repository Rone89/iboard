use std::time::Duration;

use super::*;

#[test]
fn incremental_preview_matches_full_preview_across_truncations_bit_exact() {
    let kb = keyboard();
    let dir = tempfile::tempdir().expect("tempdir");
    let py_path = dir.path().join("pinyin.db");
    let bin_path = dir.path().join("msime-glide.bin");
    {
        let conn = rusqlite::Connection::open(&py_path).expect("open sqlite");
        conn.execute_batch(
            "CREATE TABLE tbl_2_n (key TEXT, jp TEXT, value TEXT, weight INTEGER);
             CREATE TABLE tbl_2_z (key TEXT, jp TEXT, value TEXT, weight INTEGER);
             CREATE TABLE tbl_2_x (key TEXT, jp TEXT, value TEXT, weight INTEGER);
             CREATE TABLE tbl_2_s (key TEXT, jp TEXT, value TEXT, weight INTEGER);
             CREATE TABLE tbl_4_g (key TEXT, jp TEXT, value TEXT, weight INTEGER);
             INSERT INTO tbl_2_n VALUES ('ni''hao', 'nh', '你好', 900000);
             INSERT INTO tbl_2_z VALUES ('zhao''shang', 'zs', '招商', 600000);
             INSERT INTO tbl_2_x VALUES ('xiang''jiao', 'xj', '香蕉', 400000);
             INSERT INTO tbl_2_s VALUES ('shi''yong', 'sy', '使用', 500000);
             INSERT INTO tbl_4_g VALUES ('gu''ge''you''xiang', 'ggyx', '谷歌邮箱', 300000);",
        )
        .expect("seed sqlite");
    }
    build_glide_lexicon_bin(&py_path, None, &bin_path).expect("build glide bin");
    let bin = GlideLexiconBin::load(&bin_path).expect("load glide bin");
    let kb_fp = stream_cache::keyboard_fingerprint(&kb);

    for word in ["nihao", "zhaoshang", "xiangjiao", "shiyong", "gugeyouxiang"] {
        let pts = human_curved_stroke(word, 0.35, 0.15, 0.10);
        let total = pts.len();
        // 覆盖 25%、50%、75%、100% 以及转角前后截断点。
        let cuts = [
            (total / 4).max(2),
            (total * 2 / 5).max(2),
            (total / 2).max(2),
            (total * 3 / 5).max(2),
            (total * 3 / 4).max(2),
            total,
        ];
        let mut prev_state: Option<stream_cache::IncrementalDecoderState> = None;
        for &cut in &cuts {
            let slice = &pts[..cut];
            let full_matcher = GlideMatcher::new(&kb, slice).expect("full matcher");
            let (inc_matcher, _reused) =
                GlideMatcher::new_with_incremental(&kb, slice, kb_fp, prev_state.as_ref())
                    .expect("inc matcher");

            let full_beam = full_matcher.decoder.run_with_mode_and_budget(
                16,
                GlideDecodeMode::Preview,
                Some(&bin),
                Duration::from_secs(60),
                Duration::from_secs(60),
            );
            let inc_beam = inc_matcher.decoder.run_with_mode_and_budget(
                16,
                GlideDecodeMode::Preview,
                Some(&bin),
                Duration::from_secs(60),
                Duration::from_secs(60),
            );
            assert_eq!(
                inc_beam.len(),
                full_beam.len(),
                "{word} cut={cut}: 增量预览束搜索长度不一致"
            );
            for (i, (a, b)) in inc_beam.iter().zip(&full_beam).enumerate() {
                assert_eq!(a.letters, b.letters, "{word} cut={cut} idx={i}: 读音不同");
                assert_eq!(
                    a.cost.to_bits(),
                    b.cost.to_bits(),
                    "{word} cut={cut} idx={i}: 几何分必须位级相等"
                );
            }

            let full_lex = full_matcher.score_binary_lexicon(&bin, 16, GlideDecodeMode::Preview);
            let inc_lex = inc_matcher.score_binary_lexicon(&bin, 16, GlideDecodeMode::Preview);
            assert_eq!(inc_lex.len(), full_lex.len(), "{word} cut={cut}: 词典直评长度不同");
            for (i, (a, b)) in inc_lex.iter().zip(&full_lex).enumerate() {
                assert_eq!(a.letters, b.letters, "{word} cut={cut} idx={i}");
                assert_eq!(a.cost.to_bits(), b.cost.to_bits());
            }

            prev_state = Some(inc_matcher.export_incremental_state(kb_fp));
        }
    }
}

#[test]
fn session_preview_clears_cache_and_runs_final_on_commit() {
    let kb = keyboard();
    let dir = tempfile::tempdir().expect("tempdir");
    let py_path = dir.path().join("pinyin.db");
    {
        let conn = rusqlite::Connection::open(&py_path).expect("open sqlite");
        conn.execute_batch(
            "CREATE TABLE tbl_2_n (key TEXT, jp TEXT, value TEXT, weight INTEGER);
             INSERT INTO tbl_2_n VALUES ('ni''hao', 'nh', '你好', 900000);
             INSERT INTO tbl_2_n VALUES ('ni''hao''ma', 'nhm', '你好吗', 120000);",
        )
        .expect("seed sqlite");
    }
    let en_path = dir.path().join("en.db");
    crate::ensure_english_schema(&en_path).expect("english schema");
    let res_dir = dir.path().join("res");
    std::fs::create_dir_all(&res_dir).expect("mkdir");
    std::fs::copy(&py_path, res_dir.join(crate::assets::MAIN_DICTIONARY)).expect("copy py");
    std::fs::copy(&en_path, res_dir.join(crate::assets::ENGLISH_DICTIONARY)).expect("copy en");

    let cache_dir = dir.path().join("cache");
    std::fs::create_dir_all(&cache_dir).expect("mkdir cache");
    let paths = crate::RuntimePaths {
        resources: res_dir.clone(),
        user_data: dir.path().to_path_buf(),
        cache: cache_dir,
        dictionaries: res_dir.clone(),
    };
    let options = crate::SessionOptions::new(paths);
    let mut session = crate::session::Session::new(options).expect("session");
    let pts = stroke("nihao", 0.0, &[]);
    // 先预览完整音节覆盖的整段轨迹（触发缓存写入与增量状态保存），再测试静止悬停命中流式缓存。
    assert!(session.preview_glide(&kb, &pts, &[]).is_some());
    let mut hover = pts.clone();
    let last_pt = *hover.last().unwrap();
    hover.push(GlidePoint {
        x: last_pt.x + 1.0,
        y: last_pt.y,
        time_ms: last_pt.time_ms.map(|t| t + 30),
    });
    assert!(session.preview_glide(&kb, &hover, &[]).is_some());
    let stats_before_commit = session.glide_preview_cache_stats();
    assert!(stats_before_commit.hits >= 1, "悬停应命中缓存: {stats_before_commit:?}");

    // 抬手提交必须清空预览缓存并运行 Final 解码。
    let committed = session.glide(&kb, &pts);
    assert!(committed.handled);
    let snap = session.snapshot();
    assert_eq!(snap.candidates.first().map(|c| c.word.as_str()), Some("你好"));
    assert!(session.preview_glide(&kb, &pts, &[]).is_some());
    assert_eq!(
        session.glide_preview_cache_stats().hits,
        stats_before_commit.hits,
        "抬手已清空缓存，不能把上一次预览当作新笔命中"
    );
}

#[test]
fn compositional_and_shape_channel_preserve_exact_results_on_curved_long_words() {
    let kb = keyboard();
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
             INSERT INTO tbl_2_y VALUES ('you''xiang', 'yx', '邮箱', 9000000);
             INSERT INTO tbl_4_g VALUES ('gu''ge''you''xiang', 'ggyx', '谷歌邮箱', 3000000);",
        )
        .expect("seed sqlite");
    }
    build_glide_lexicon_bin(&py_path, None, &bin_path).expect("build glide bin");
    let bin = GlideLexiconBin::load(&bin_path).expect("load glide bin");
    let pts = stroke("gugeyouxiang", 0.0, &[]);
    let matcher = GlideMatcher::new(&kb, &pts).expect("matcher");
    let comp = matcher.score_compositional_two_part(&bin, 16, GlideDecodeMode::Final, 1e6);
    assert!(
        comp.iter().any(|h| h.letters == "gugeyouxiang"),
        "双段组合词应召回 gugeyouxiang: {comp:?}"
    );
    let curved_pts = human_curved_stroke("gugeyouxiang", 0.35, 0.12, 0.10);
    let curved_matcher = GlideMatcher::new(&kb, &curved_pts).expect("curved matcher");
    let dual = curved_matcher.score_pinyin_dual_bounded("gugeyouxiang", GlideDecodeMode::Final, 1e6);
    assert!(dual.is_some(), "双通道应成功评分圆角长词");
}
