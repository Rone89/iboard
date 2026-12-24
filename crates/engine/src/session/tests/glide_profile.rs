//! 滑行候选处理互不重叠计时拆分（任务 E1 / F1）的会话级回归：
//! 验证单笔提交路径上每个候选处理段只归属一次、有无二次重排（`head_changed`）两组用例、
//! 字段版本/执行标记/路径标记，以及续滑路径不执行单笔四段但单独计时。

use super::*;
use crate::pinyin::glide::tests::{keyboard, stroke};

const PROFILE_FIXTURE: &str =
    "CREATE TABLE tbl_2_n(key TEXT, jp TEXT, value TEXT, weight INTEGER);\
INSERT INTO tbl_2_n VALUES('ni''hao', 'nh', '你好', 200),('ni''hao', 'nh', '拟好', 100);";

fn take_sample() -> crate::GlideProfileSample {
    crate::take_glide_profile()
}

#[test]
fn glide_profile_splits_candidate_processing_without_second_rerank() {
    let _profile_guard = crate::pinyin::glide::lock_glide_profile_for_test();
    let fixture = Fixture::new(PROFILE_FIXTURE);
    let mut session = fixture.session();
    let kb = keyboard();

    crate::set_glide_profile_enabled(true);
    crate::reset_glide_profile();
    assert!(session.glide(&kb, &stroke("nihao", 0.0, &[])).handled);
    let sample = take_sample();
    crate::set_glide_profile_enabled(false);

    // 字段版本与路径/执行标记（F1）：单笔路径四段均标记执行，schema 为当前版本。
    assert_eq!(
        sample.profile_schema,
        crate::pinyin::glide::GLIDE_PROFILE_SCHEMA
    );
    assert_eq!(sample.post_path, "single_stroke");
    assert!(sample.post_collect_executed);
    assert!(sample.post_first_rerank_executed);
    assert!(
        !sample.post_second_rerank_executed,
        "无二次重排时不得标执行"
    );
    assert!(sample.post_merge_executed, "单笔有候选合并路径");
    // 精确 Beam 计数（F2）必须同单位守恒：尝试 = 可达滤 + 字典滤 + 进入几何。
    assert!(
        sample.beam_expand_attempts > 0,
        "Beam 尝试未记录: {sample:?}"
    );
    assert_eq!(
        sample.beam_expand_attempts,
        sample.beam_reach_filtered + sample.beam_trie_filtered + sample.beam_candidate_prefixes,
        "Beam 尝试应等于各过滤后进入几何之和: {sample:?}"
    );

    // 批次收集与首轮重排各计一次（数量非零），无二次重排。
    assert!(
        sample.post_collect_batches_ms > 0.0,
        "批次收集耗时未记录: {sample:?}"
    );
    assert!(
        sample.post_collect_readings >= 1,
        "读音条数未记录: {sample:?}"
    );
    assert!(sample.post_collect_rows > 0, "候选总行数未记录: {sample:?}");
    assert!(
        sample.post_first_rerank_ms > 0.0,
        "首轮重排耗时未记录: {sample:?}"
    );
    assert!(
        sample.post_first_rerank_candidates > 0,
        "首轮重排候选数未记录: {sample:?}"
    );
    assert!(
        !sample.post_second_rerank,
        "无 head_changed 时不得记二次重排"
    );
    assert_eq!(sample.post_second_rerank_ms, 0.0);
    assert_eq!(sample.post_second_rerank_candidates, 0);

    // `post_decode_ms` 仍是总耗时（含上面两段），残差只应有正负噪声；`rerank_ms` 等于首轮时长。
    let split_sum = sample.post_collect_batches_ms + sample.post_first_rerank_ms;
    assert!(
        (sample.post_decode_ms - split_sum).abs() < 0.5,
        "post_decode_ms 应约等于收集+首轮之和: post_decode={} split={}",
        sample.post_decode_ms,
        split_sum
    );
    assert!(
        sample.rerank_ms + 0.05 >= sample.post_first_rerank_ms,
        "rerank_ms 应包含首轮重排: rerank={} first={}",
        sample.rerank_ms,
        sample.post_first_rerank_ms
    );
}

#[test]
fn glide_profile_records_second_rerank_when_head_changes() {
    let _profile_guard = crate::pinyin::glide::lock_glide_profile_for_test();
    let fixture = Fixture::new(PROFILE_FIXTURE);
    let mut session = fixture.session();
    let kb = keyboard();

    // 先滑一次 `nihao` 得到组字候选，把「拟好」固定到第 1 位（属同读音 `ni'hao` 的固定位）。
    assert!(session.glide(&kb, &stroke("nihao", 0.0, &[])).handled);
    let fixed = session.fix_position(index_of(&session, "拟好"), 1);
    assert!(fixed.handled && fixed.diagnostic.is_none(), "{fixed:?}");
    assert_eq!(words(&session).first().map(String::as_str), Some("拟好"));
    assert!(session.command(Command::Cancel).handled);

    crate::set_glide_profile_enabled(true);
    crate::reset_glide_profile();
    assert!(session.glide(&kb, &stroke("nihao", 0.0, &[])).handled);
    let sample = take_sample();
    crate::set_glide_profile_enabled(false);

    // 固定位让权威头部改变 → `head_changed` → 二次重排被记录（数量与耗时均非零）。
    assert!(
        sample.post_second_rerank,
        "固定位改变头部应触发二次重排: {sample:?}"
    );
    assert!(
        sample.post_second_rerank_executed,
        "二次重排执行标记未置位: {sample:?}"
    );
    assert!(
        sample.post_second_rerank_ms > 0.0,
        "二次重排耗时未记录: {sample:?}"
    );
    assert!(
        sample.post_second_rerank_candidates > 0,
        "二次重排候选数未记录: {sample:?}"
    );
    // 旧 `rerank_ms` 是总耗时：不应小于首轮与二次之和（允许微小计时差）。
    let both = sample.post_first_rerank_ms + sample.post_second_rerank_ms;
    assert!(
        sample.rerank_ms + 0.05 >= both,
        "rerank_ms 应包含两次重排: rerank={} first+second={both}",
        sample.rerank_ms
    );
    // 二次重排完成后候选合并耗时也被记录（若走到 set_glide_candidates）。
    assert!(sample.post_merge_ms >= 0.0);
    // F1c：候选合并候选数应为合并结果总数（含追加的权威候选），非零。
    assert!(
        sample.post_merge_candidates > 0,
        "合并候选数未记录: {sample:?}"
    );
}

#[test]
fn glide_profile_records_beam_search_scale() {
    let _profile_guard = crate::pinyin::glide::lock_glide_profile_for_test();
    let fixture = Fixture::new(PROFILE_FIXTURE);
    let mut session = fixture.session();
    let kb = keyboard();

    crate::set_glide_profile_enabled(true);
    crate::reset_glide_profile();
    assert!(session.glide(&kb, &stroke("nihao", 0.0, &[])).handled);
    let sample = take_sample();
    crate::set_glide_profile_enabled(false);

    // Beam 规模统计（任务 E2）：扩展次数与活跃状态峰值必须非零，剪枝数在长轨迹上通常非零。
    assert!(
        sample.beam_expansions > 0,
        "beam 扩展次数未记录: {sample:?}"
    );
    assert!(
        sample.beam_states_peak > 0,
        "beam 活跃状态峰值未记录: {sample:?}"
    );
    assert!(
        sample.beam_pruned > 0,
        "短轨迹应至少有被束/剪枝丢弃的候选: {sample:?}"
    );
    // F2：单位守恒——扩展尝试 = 可达滤 + 字典滤 + 进入几何。
    assert_eq!(
        sample.beam_expand_attempts,
        sample.beam_reach_filtered + sample.beam_trie_filtered + sample.beam_candidate_prefixes,
        "Beam 尝试守恒失败: {sample:?}"
    );
    // F2：前缀淘汰分类互补：进入几何前缀 = 几何淘汰 + 先验淘汰 + prune 淘汰 + 上界淘汰 + 保留。
    let dropped_prefixes = sample.beam_prefixes_dropped_geometry
        + sample.beam_prefixes_dropped_prior
        + sample.beam_prefixes_dropped_prune
        + sample.beam_prefixes_dropped_ceiling;
    assert_eq!(
        sample.beam_candidate_prefixes,
        dropped_prefixes + sample.beam_prefixes_kept,
        "Beam 前缀淘汰守恒失败: {sample:?}"
    );
}

#[test]
fn glide_profile_continuation_skips_single_stroke_timings_but_records_path() {
    let _profile_guard = crate::pinyin::glide::lock_glide_profile_for_test();
    let fixture = Fixture::new(PROFILE_FIXTURE);
    let mut session = fixture.session();
    let kb = keyboard();

    // 第一笔建立组字；第二笔在已有组字上续滑 → 走续滑路径（`had_composition`）。
    assert!(session.glide(&kb, &stroke("nihao", 0.0, &[])).handled);
    crate::set_glide_profile_enabled(true);
    crate::reset_glide_profile();
    assert!(session.glide(&kb, &stroke("nihao", 0.0, &[])).handled);
    let sample = take_sample();
    crate::set_glide_profile_enabled(false);

    assert!(
        sample.post_path.starts_with("continuation"),
        "续滑应标 continuation（续滑可走词网格/回溯）: {sample:?}"
    );
    assert_eq!(
        sample.post_path, "continuation_lattice",
        "两笔全拼续滑应走词网格: {sample:?}"
    );
    // G2：续滑词网格与回溯有独立执行标记（词网格可能跑空再回溯，两段可同笔触发）。
    assert!(
        sample.post_multi_lattice_executed,
        "续滑词网格应标执行: {sample:?}"
    );
    assert!(
        !sample.post_backtrack_executed,
        "词网格命中时不应标回溯执行: {sample:?}"
    );
    assert!(!sample.post_collect_executed, "续滑不得执行单笔批次收集");
    assert!(
        !sample.post_first_rerank_executed,
        "续滑不得执行单笔首轮重排"
    );
    assert!(!sample.post_second_rerank_executed);
    assert!(!sample.post_merge_executed);
    assert_eq!(sample.post_collect_batches_ms, 0.0);
    assert_eq!(sample.post_first_rerank_ms, 0.0);
    // 续滑路径应记录词网格/回溯计时（至少一个非零或路径标记为 continuation_*）。
    assert!(
        sample.post_multi_lattice_ms > 0.0
            || sample.post_backtrack_ms > 0.0
            || sample.post_path.starts_with("continuation"),
        "续滑应记录多笔路径耗时或路径标记: {sample:?}"
    );
}

#[test]
fn glide_profile_lattice_executed_then_backtrack_executed_flags_are_independent() {
    let _profile_guard = crate::pinyin::glide::lock_glide_profile_for_test();
    // 第一笔进入组字；第二笔在合成小词库里无任何成词组合，词网格先跑空、随后回溯执行。
    let fixture = Fixture::new(PROFILE_FIXTURE);
    let mut session = fixture.session();
    let kb = keyboard();

    assert!(session.glide(&kb, &stroke("nihao", 0.0, &[])).handled);
    crate::set_glide_profile_enabled(true);
    crate::reset_glide_profile();
    assert!(session.glide(&kb, &stroke("zaowan", 0.0, &[])).handled);
    let sample = take_sample();
    crate::set_glide_profile_enabled(false);

    // 词网格与回溯是两个独立执行标记：词网格空结果后回溯可以同笔执行，路径归为 continuation_other。
    assert!(
        sample.post_multi_lattice_executed,
        "词网格执行标记未置位: {sample:?}"
    );
    assert!(
        sample.post_backtrack_executed,
        "回溯执行标记未置位: {sample:?}"
    );
    assert_eq!(sample.post_path, "continuation_other", "{sample:?}");
    assert!(sample.post_multi_lattice_ms >= 0.0);
    assert!(sample.post_backtrack_ms >= 0.0);
}

#[test]
fn quanpin_diagnostics_separate_reading_and_hanzi_ranks() {
    let fixture = Fixture::new(PROFILE_FIXTURE);
    let mut session = fixture.session();
    let kb = keyboard();
    let points = stroke("nihao", 0.0, &[]);
    let diag = session.eval_quanpin_stroke_diagnostics(&kb, &points, "你好", "nihao");
    assert_eq!(diag["expected_word"], "你好");
    assert_eq!(diag["expected_reading"], "nihao");
    assert_eq!(diag["reading_rank"], 1, "{diag:?}");
    assert_eq!(diag["pre_merge_hanzi_rank"], 1, "{diag:?}");
    assert!(diag["target_geometry"]["dual_best"].is_number(), "{diag:?}");
    let pool = session.eval_quanpin_pool_features(&kb, &points);
    assert!(!pool.is_empty());
    assert!(pool.iter().any(|row| row["reading"] == "nihao"));
}

#[test]
fn nine_key_glide_records_single_and_continuation_stage_timings() {
    let _profile_guard = crate::pinyin::glide::lock_glide_profile_for_test();
    let fixture = Fixture::new(PROFILE_FIXTURE);
    let mut session = fixture.session();
    session.set_key_grid(Some(crate::KeyGrid::NineKey));

    // 构造 3×3 九键几何（映射到 26 字母键位，兼容 GlideKeyboard）。
    let digit_centers: [(f32, f32); 8] = [
        (180.0, 60.0),  // 2: abc
        (280.0, 60.0),  // 3: def
        (80.0, 120.0),  // 4: ghi
        (180.0, 120.0), // 5: jkl
        (280.0, 120.0), // 6: mno
        (80.0, 180.0),  // 7: pqrs
        (180.0, 180.0), // 8: tuv
        (280.0, 180.0), // 9: wxyz
    ];
    let letter_to_digit = [
        0usize, 0, 0, 1, 1, 1, 2, 2, 2, 3, 3, 3, 4, 4, 4, 5, 5, 5, 5, 6, 6, 6, 7, 7, 7, 7,
    ];
    let mut centers = [(0.0f32, 0.0f32); 26];
    for (idx, &d) in letter_to_digit.iter().enumerate() {
        centers[idx] = digit_centers[d];
    }
    let kb = crate::pinyin::glide::GlideKeyboard {
        centers,
        semicolon: None,
        key_width: 80.0,
        key_height: 48.0,
        landscape: false,
        posture: crate::pinyin::glide::GlidePosture::default(),
    };
    let make_stroke = |letters: &str| -> Vec<crate::pinyin::glide::GlidePoint> {
        let mut pts = Vec::new();
        let bytes: Vec<usize> = letters.bytes().map(|b| usize::from(b - b'a')).collect();
        let mut t = 0u32;
        for pair in bytes.windows(2) {
            let (x0, y0) = centers[pair[0]];
            let (x1, y1) = centers[pair[1]];
            for s in 0..5 {
                let f = s as f32 / 5.0;
                pts.push(crate::pinyin::glide::GlidePoint {
                    x: x0 + (x1 - x0) * f,
                    y: y0 + (y1 - y0) * f,
                    time_ms: Some(t),
                });
                t += 16;
            }
        }
        if let Some(&last) = bytes.last() {
            pts.push(crate::pinyin::glide::GlidePoint {
                x: centers[last].0,
                y: centers[last].1,
                time_ms: Some(t),
            });
        }
        pts
    };

    crate::set_glide_profile_enabled(true);
    crate::reset_glide_profile();
    let first = session.glide(&kb, &make_stroke("nihao"));
    let sample1 = take_sample();
    assert!(first.handled, "九键首笔滑行应被处理");
    assert_eq!(sample1.post_path, "single_stroke", "{sample1:?}");
    assert!(sample1.post_collect_executed, "{sample1:?}");
    assert!(sample1.matcher_ms >= 0.0 && sample1.beam_ms >= 0.0);

    // 连续第二笔九键滑行应记录续滑词网格路径。
    crate::reset_glide_profile();
    let second = session.glide(&kb, &make_stroke("nihao"));
    let sample2 = take_sample();
    crate::set_glide_profile_enabled(false);
    assert!(second.handled, "九键续滑应被处理");
    assert_eq!(sample2.post_path, "continuation_lattice", "{sample2:?}");
    assert!(sample2.post_multi_lattice_executed, "{sample2:?}");
}
