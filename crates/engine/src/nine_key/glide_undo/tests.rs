use super::super::glide::tests::{nine_key_keyboard, stroke_digits, test_session};
use super::super::glide_lattice::MAX_LATTICE_STROKES;
use std::sync::Arc;

const UNDO_SQL: &str = "CREATE TABLE tbl_1_z(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
         INSERT INTO tbl_1_z VALUES('zhou','z','周',329361),('zhou','z','洲',140000),('zhou','z','舟',60000);\
         CREATE TABLE tbl_1_y(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
         INSERT INTO tbl_1_y VALUES('yu','y','与',500000),('yu','y','雨',310000);\
         CREATE TABLE tbl_1_t(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
         INSERT INTO tbl_1_t VALUES('tong','t','同',500000);\
         CREATE TABLE tbl_2_z(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
         INSERT INTO tbl_2_z VALUES('zhou''yu','zy','周瑜',45963),('zhi''hou','zh','之后',7211254);\
         CREATE TABLE tbl_3_z(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
         INSERT INTO tbl_3_z VALUES('zhou''yu''tong','zyt','周雨彤',5630);";

struct HistoryModel;

impl crate::ordering::SentenceScorer for HistoryModel {
    fn log_probabilities(&self, context: &str, candidates: &[&str]) -> Vec<f32> {
        candidates
            .iter()
            .map(|w| {
                if context.ends_with('海') && w.starts_with('舟') {
                    -1.0
                } else {
                    -3.0
                }
            })
            .collect()
    }
}

#[test]
fn nine_key_snapshot_restores_full_pages_by_move_from_three_strokes() {
    let keyboard = nine_key_keyboard();
    for context in ["", "合成上文从海", "北面我们"] {
        let mut h = test_session(UNDO_SQL);
        let s = &mut h.session;
        s.set_sentence_scorer(Some(Arc::new(HistoryModel)));
        s.set_rescoring_context(context);
        let mut states = Vec::new();
        let mut allocations = Vec::new();
        for digits in ["9468", "98", "8664"] {
            assert!(
                s.glide(&keyboard, &stroke_digits(&keyboard, digits))
                    .handled
            );
            states.push(s.snapshot());
            allocations.push(s.candidates.as_ptr());
        }
        assert_eq!(s.glide_strokes.len(), 3);
        assert!(s
            .active_glide_stroke
            .as_ref()
            .is_some_and(|a| !a.sample_points.is_empty()));
        assert_eq!(s.glide_undo.as_ref().map(Vec::len), Some(2));
        assert_eq!(
            s.glide_undo.as_ref().map(Vec::capacity),
            Some(MAX_LATTICE_STROKES - 1)
        );
        // 同一份前文不应使健康的上一笔失效。
        s.set_rescoring_context(context);
        for i in [1, 0] {
            assert!(s
                .pop_last_glide_stroke()
                .is_some_and(|r| r.handled && r.commit.is_none()));
            assert_eq!(s.snapshot(), states[i], "{context} {i}");
            assert_eq!(s.candidates.as_ptr(), allocations[i]);
            assert!(s
                .active_glide_stroke
                .as_ref()
                .is_some_and(|a| a.sample_points.capacity() == 0));
        }
        assert!(s.glide(&keyboard, &stroke_digits(&keyboard, "98")).handled);
        assert_eq!(s.glide_strokes.len(), 2);
        assert!(s
            .pop_last_glide_stroke()
            .is_some_and(|r| r.handled && r.commit.is_none()));
        assert_eq!(s.snapshot(), states[0]);
        assert!(s.pop_last_glide_stroke().is_some());
        assert!(!s.active());
        assert!(s.glide_undo.is_none());
    }
}

#[test]
fn nine_key_snapshot_is_invalidated_by_active_model_context_and_requery() {
    let keyboard = nine_key_keyboard();
    for how in [
        "context", "model", "focus", "filter", "pressure", "tap", "commit", "cancel",
    ] {
        let mut h = test_session(UNDO_SQL);
        let s = &mut h.session;
        s.set_sentence_scorer(Some(Arc::new(HistoryModel)));
        s.set_rescoring_context("合成前文");
        for digits in ["9468", "98"] {
            assert!(
                s.glide(&keyboard, &stroke_digits(&keyboard, digits))
                    .handled
            );
        }
        assert_eq!(s.glide_undo.as_ref().map(Vec::len), Some(1));
        let before = s.snapshot();
        match how {
            "context" => s.set_rescoring_context("不同的合成前文"),
            "model" => s.set_sentence_scorer(Some(Arc::new(HistoryModel))),
            "focus" => s.clear_rejected_glide(),
            "filter" => assert!(s.set_filter(true, "").handled),
            "pressure" => s.trim_memory(1),
            "tap" => assert!(s.character(b'8').handled),
            "commit" => assert!(s.finish(0).commit.is_some()),
            "cancel" => assert!(s.command(crate::Command::Cancel).handled),
            _ => unreachable!(),
        }
        assert!(s.glide_undo.is_none(), "{how}");
        if how == "pressure" {
            assert_eq!(s.snapshot(), before);
            assert!(s
                .pop_last_glide_stroke()
                .is_some_and(|r| r.handled && r.commit.is_none()));
            assert!(s.active());
        }
        if matches!(how, "commit" | "cancel") {
            assert!(!s.active());
            assert!(s.glide_strokes.is_empty());
        }
    }
}

#[test]
fn nine_key_snapshot_refuses_over_budget_page_without_breaking_fallback() {
    let keyboard = nine_key_keyboard();
    let mut h = test_session(UNDO_SQL);
    let s = &mut h.session;
    assert!(
        s.glide(&keyboard, &stroke_digits(&keyboard, "9468"))
            .handled
    );
    s.candidates.reserve_exact(4_096);
    assert!(s.glide(&keyboard, &stroke_digits(&keyboard, "98")).handled);
    assert_eq!(s.glide_strokes.len(), 2);
    assert_eq!(s.glide_undo.as_ref().map(Vec::capacity), Some(0));
    assert!(s
        .pop_last_glide_stroke()
        .is_some_and(|r| r.handled && r.commit.is_none()));
    assert_eq!(s.glide_strokes.len(), 1);
    assert!(s.active());
    assert!(!s.candidates.is_empty());
}

#[test]
fn nine_key_snapshot_preserves_five_prior_pages_and_releases_them() {
    let keyboard = nine_key_keyboard();
    let mut h = test_session(UNDO_SQL);
    let s = &mut h.session;
    let mut states = Vec::new();
    for (i, digits) in ["9468", "98", "8664", "9468", "98", "8664"]
        .iter()
        .enumerate()
    {
        assert!(
            s.glide(&keyboard, &stroke_digits(&keyboard, digits))
                .handled
        );
        assert_eq!(s.glide_strokes.len(), i + 1, "{i}");
        assert_eq!(s.glide_undo.as_ref().map(Vec::len), Some(i));
        states.push(s.snapshot());
    }
    for i in (0..5).rev() {
        assert_eq!(
            s.pop_last_glide_with_order()
                .map(|(r, restored)| (r.handled, restored)),
            Some((true, true))
        );
        assert_eq!(s.snapshot(), states[i]);
    }
    assert_eq!(
        s.pop_last_glide_with_order()
            .map(|(r, restored)| (r.handled, restored)),
        Some((true, false))
    );
    assert!(!s.active());
    assert!(s.glide_undo.is_none());
}

#[test]
fn nine_key_snapshot_restored_glide_still_splits_following_tap() {
    let mut h = test_session(
        "CREATE TABLE tbl_1_j(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_1_j VALUES('ju','j','居',500000),('jue','j','绝',950000);\
             CREATE TABLE tbl_1_e(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_1_e VALUES('e','e','鹅',400000);\
             CREATE TABLE tbl_1_w(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_1_w VALUES('wo','w','我',500000);\
             CREATE TABLE tbl_2_j(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_2_j VALUES('ju''e','je','巨额',650000);",
    );
    let keyboard = nine_key_keyboard();
    let s = &mut h.session;
    assert!(s.glide(&keyboard, &stroke_digits(&keyboard, "58")).handled);
    assert_eq!(s.snapshot().nine_key_reading, "ju");
    assert!(s.glide(&keyboard, &stroke_digits(&keyboard, "96")).handled);
    assert_eq!(
        s.pop_last_glide_with_order()
            .map(|(r, flag)| (r.handled, flag)),
        Some((true, true))
    );
    assert!(s.character(b'3').handled);
    assert_eq!(s.snapshot().preedit, "58'3");
    assert_eq!(
        s.snapshot().candidates.first().map(|c| c.word.as_str()),
        Some("巨额")
    );
    assert!(s.glide_undo.is_none());
    assert!(s.command(crate::Command::Backspace).handled);
    assert_eq!(s.snapshot().preedit, "58");
}

#[test]
fn nine_key_step_back_two_to_six_strokes_verifies_full_state_and_locked_spelling() {
    let keyboard = nine_key_keyboard();
    let mut h = test_session(UNDO_SQL);
    let s = &mut h.session;

    #[derive(Clone, PartialEq, Debug)]
    struct StepState {
        preedit: String,
        editing_text: String,
        splits: Vec<usize>,
        reading: String,
        spellings: Vec<String>,
        caret: Option<usize>,
        words: Vec<(String, String, String)>,
    }

    let mut history = Vec::new();
    for digits in ["9468", "98", "8664", "9468", "98", "8664"] {
        assert!(
            s.glide(&keyboard, &stroke_digits(&keyboard, digits))
                .handled
        );
        let snap = s.snapshot();
        history.push(StepState {
            preedit: snap.preedit.clone(),
            editing_text: snap.editing_text.clone(),
            splits: s.splits.clone(),
            reading: snap.nine_key_reading.clone(),
            spellings: snap.nine_key_spellings.clone(),
            caret: s.caret,
            words: snap
                .candidates
                .iter()
                .map(|c| {
                    (
                        c.word.to_string(),
                        c.canonical_pinyin.to_string(),
                        c.pinyin.to_string(),
                    )
                })
                .collect(),
        });
    }

    // 从 6 笔逐次按笔退回至第 1 笔，核对每一步全部状态与候选身份完全还原。
    for expected in history[..5].iter().rev() {
        let res = s.pop_last_glide_stroke().expect("应可退回上一笔");
        assert!(res.handled && res.commit.is_none());
        let snap = s.snapshot();
        let actual = StepState {
            preedit: snap.preedit,
            editing_text: snap.editing_text,
            splits: s.splits.clone(),
            reading: snap.nine_key_reading,
            spellings: snap.nine_key_spellings,
            caret: s.caret,
            words: snap
                .candidates
                .iter()
                .map(|c| {
                    (
                        c.word.to_string(),
                        c.canonical_pinyin.to_string(),
                        c.pinyin.to_string(),
                    )
                })
                .collect(),
        };
        assert_eq!(&actual, expected);
    }

    // 锁音（选取左侧拼音）必须清空历史撤销页，防止跨过已确认锁音退回旧页。
    assert!(s.glide(&keyboard, &stroke_digits(&keyboard, "98")).handled);
    assert!(s.glide_undo.is_some());
    assert!(s.choose_spelling(0).handled);
    assert!(s.glide_undo.is_none(), "锁音后必须使历史滑行撤销页失效");
}

#[test]
fn nine_key_undo_last_learning_persists_rollback_across_restart_and_preserves_on_mismatch() {
    let harness = test_session(
        "CREATE TABLE tbl_2_d(key TEXT,jp TEXT,value TEXT,weight INTEGER);
         INSERT INTO tbl_2_d VALUES('di''yi','dy','第一',2500000),('di''zhi','dz','地址',600000);",
    );
    let paths = crate::paths::RuntimePaths {
        resources: harness.dir.clone(),
        user_data: harness.dir.clone(),
        cache: harness.dir.clone(),
        dictionaries: harness.dir.clone(),
    };
    let kb = nine_key_keyboard();
    let stroke = stroke_digits(&kb, "3494");

    let (before_bonus, before_ctx);
    {
        let mut s = super::super::NineKeySession::new(
            &paths,
            true,
            crate::types::FrequencyAdjustmentOptions::default(),
            crate::types::FuzzyPinyinOptions::default(),
            crate::types::EnglishInputOptions::default(),
            true,
            false,
        );
        s.personal_context = true;
        for _ in 0..3 {
            assert!(s.glide(&kb, &stroke).handled);
            let pos = s
                .snapshot()
                .candidates
                .iter()
                .position(|c| c.word.as_str() == "地址")
                .unwrap();
            assert_eq!(s.select(pos).commit.as_deref(), Some("地址"));
        }
        before_bonus = s.glide_calibrator.as_ref().unwrap().word_bonus("地址");
        let user_db = paths.user(crate::assets::USER_JOURNAL);
        before_ctx = crate::user_dictionary::ngram_store::PersonalNgramStore::for_journal(&user_db)
            .model()
            .word_count("地址");

        // 第 4 次触发落盘：先传错误期望词，不能消耗撤销机会；再传正确词，成功回滚。
        assert!(s.glide(&kb, &stroke).handled);
        let pos = s
            .snapshot()
            .candidates
            .iter()
            .position(|c| c.word.as_str() == "地址")
            .unwrap();
        assert_eq!(s.select(pos).commit.as_deref(), Some("地址"));
        assert!(!s.undo_last_learning("第一"));
        assert!(s.undo_last_learning("地址"));
        assert!(!s.undo_last_learning("地址"));
        let mem_after_ctx =
            crate::user_dictionary::ngram_store::PersonalNgramStore::for_journal(&user_db)
                .model()
                .word_count("地址");
        assert_eq!(
            mem_after_ctx, before_ctx,
            "内存中个人上下文计数应在 undo_last_learning 后立即回滚"
        );
    }

    // 模拟进程重启重建会话：核对磁盘校准文件与个人上下文计数精确回到第 3 次确认后的状态。
    let cal_disk = super::super::glide_adapt::NineKeyGlideCalibrator::load_or_default(
        &paths.user("nine_key_glide_calibration.json"),
    );
    assert!(
        (cal_disk.word_bonus("地址") - before_bonus).abs() < 1e-6,
        "磁盘校准文件必须回滚至第 3 次确认后状态"
    );
    let restarted = super::super::NineKeySession::new(
        &paths,
        true,
        crate::types::FrequencyAdjustmentOptions::default(),
        crate::types::FuzzyPinyinOptions::default(),
        crate::types::EnglishInputOptions::default(),
        true,
        false,
    );
    let _ = restarted;
    crate::user_dictionary::ngram_store::release_all();
    let user_db = paths.user(crate::assets::USER_JOURNAL);
    let after_ctx = crate::user_dictionary::ngram_store::PersonalNgramStore::for_journal(&user_db)
        .model()
        .word_count("地址");
    assert_eq!(after_ctx, before_ctx);
}
