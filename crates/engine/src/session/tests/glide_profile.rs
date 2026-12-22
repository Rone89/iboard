//! 滑行候选处理互不重叠计时拆分（任务 E1）的会话级回归：
//! 验证单笔提交路径上每个候选处理段只归属一次，且有无二次重排（`head_changed`）两组用例分别覆盖。

use super::*;
use crate::pinyin::glide::tests::{keyboard, stroke};

const PROFILE_FIXTURE: &str = "CREATE TABLE tbl_2_n(key TEXT, jp TEXT, value TEXT, weight INTEGER);\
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

    // 批次收集与首轮重排各计一次（数量非零），无二次重排。
    assert!(sample.post_collect_batches_ms > 0.0, "批次收集耗时未记录: {sample:?}");
    assert!(sample.post_collect_readings >= 1, "读音条数未记录: {sample:?}");
    assert!(sample.post_collect_rows > 0, "候选总行数未记录: {sample:?}");
    assert!(sample.post_first_rerank_ms > 0.0, "首轮重排耗时未记录: {sample:?}");
    assert!(
        sample.post_first_rerank_candidates > 0,
        "首轮重排候选数未记录: {sample:?}"
    );
    assert!(!sample.post_second_rerank, "无 head_changed 时不得记二次重排");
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
    assert!(sample.post_second_rerank, "固定位改变头部应触发二次重排: {sample:?}");
    assert!(sample.post_second_rerank_ms > 0.0, "二次重排耗时未记录: {sample:?}");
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
    assert!(sample.beam_expansions > 0, "beam 扩展次数未记录: {sample:?}");
    assert!(sample.beam_states_peak > 0, "beam 活跃状态峰值未记录: {sample:?}");
    assert!(
        sample.beam_pruned > 0,
        "短轨迹应至少有被束/剪枝丢弃的候选: {sample:?}"
    );
}

