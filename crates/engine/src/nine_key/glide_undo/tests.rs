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
