use super::*;
use msime_engine::ordering::{
    rerank_needs_model, rerank_pick, ParallelOrderRows, CONTEST_NONE, CONTEST_RECENCY,
    CONTEST_RUNNER_UP,
};

/// 两行都是回答整个按键的词典命中（来源 0），第一行是可信首选。
fn dictionary_rows(texts: &[&str]) -> (Vec<String>, Vec<u8>, Vec<bool>, Vec<bool>) {
    (
        texts.iter().map(|text| text.to_string()).collect(),
        vec![0; texts.len()],
        vec![true; texts.len()],
        vec![false; texts.len()],
    )
}

fn model(favoured: &[char]) -> Reranker {
    Reranker::new(std::sync::Arc::new(favouring_model(
        &['甲', '乙', '丙'],
        favoured,
    )))
}

#[test]
fn a_trusted_leader_without_a_contest_is_left_alone() {
    let (texts, sources, answers, corrected) = dictionary_rows(&["甲", "乙"]);
    let rows = ParallelOrderRows::new(&texts, &sources, &answers, &corrected);
    assert!(!rerank_needs_model(0, false, &rows));
    assert_eq!(rerank_pick(&mut model(&['乙']), "", 0, false, &rows), None);
}

#[test]
fn a_recency_contest_lets_the_model_seat_the_dictionary_leader() {
    let (texts, sources, answers, corrected) = dictionary_rows(&["甲", "乙", "丙"]);
    let contests = [CONTEST_RECENCY, CONTEST_RECENCY, CONTEST_NONE];
    let rows =
        ParallelOrderRows::new(&texts, &sources, &answers, &corrected).with_contests(&contests);
    assert!(rerank_needs_model(0, false, &rows));
    assert_eq!(
        rerank_pick(&mut model(&['乙']), "", 0, false, &rows),
        Some(1)
    );
    // 只比被标出的两行：模型更喜欢没有标记的 丙 也不把它提上来。
    assert_eq!(rerank_pick(&mut model(&['丙']), "", 0, false, &rows), None);
    // 模型站在最近选择一边，或者两行打平（差距不过 margin）时，最近选择留在首位。
    assert_eq!(rerank_pick(&mut model(&['甲']), "", 0, false, &rows), None);
    assert_eq!(
        rerank_pick(&mut model(&['甲', '乙']), "", 0, false, &rows),
        None
    );
}

#[test]
fn a_contest_needs_the_leader_marked_and_two_rows_that_answer_the_key() {
    let (texts, sources, mut answers, corrected) = dictionary_rows(&["甲", "乙"]);
    let rival_only = [CONTEST_NONE, CONTEST_RECENCY];
    let rows =
        ParallelOrderRows::new(&texts, &sources, &answers, &corrected).with_contests(&rival_only);
    assert_eq!(rerank_pick(&mut model(&['乙']), "", 0, false, &rows), None);

    answers[1] = false;
    let both = [CONTEST_RECENCY, CONTEST_RECENCY];
    let rows = ParallelOrderRows::new(&texts, &sources, &answers, &corrected).with_contests(&both);
    assert!(!rerank_needs_model(0, false, &rows));
    assert_eq!(rerank_pick(&mut model(&['乙']), "", 0, false, &rows), None);
}

#[test]
fn contest_marks_of_the_wrong_length_are_ignored() {
    let (texts, sources, answers, corrected) = dictionary_rows(&["甲", "乙"]);
    let short = [CONTEST_RECENCY];
    let rows = ParallelOrderRows::new(&texts, &sources, &answers, &corrected).with_contests(&short);
    assert_eq!(rerank_pick(&mut model(&['乙']), "", 0, false, &rows), None);
}

/// 韩文汉字表这类不重排的方案，标记也不起作用。
#[test]
fn a_contest_respects_the_schemes_that_never_reorder() {
    let (texts, sources, answers, corrected) = dictionary_rows(&["甲", "乙"]);
    let both = [CONTEST_RECENCY, CONTEST_RECENCY];
    let rows = ParallelOrderRows::new(&texts, &sources, &answers, &corrected).with_contests(&both);
    let hanja = (0..=u8::MAX)
        .find(|&scheme| !msime_engine::ordering::reorders_candidates(scheme))
        .expect("some scheme never reorders its candidates");
    assert_eq!(
        rerank_pick(&mut model(&['乙']), "", hanja, false, &rows),
        None
    );
}

/// 两种裁决点互不混比：首行标的是哪一种，就只和同种标记的行比。
#[test]
fn a_contest_compares_only_rows_of_the_leaders_kind() {
    let (texts, sources, answers, corrected) = dictionary_rows(&["甲", "乙", "丙"]);
    let contests = [CONTEST_RUNNER_UP, CONTEST_RECENCY, CONTEST_RUNNER_UP];
    let rows =
        ParallelOrderRows::new(&texts, &sources, &answers, &corrected).with_contests(&contests);
    assert_eq!(rerank_pick(&mut model(&['乙']), "", 0, false, &rows), None);
    assert_eq!(
        rerank_pick(&mut model(&['丙']), "", 0, false, &rows),
        Some(2)
    );
}

/// 裁决标记只交给逐键模型。同一个更喜欢 乙 的模型挂成逐键模型时 乙 坐上首位；只挂成落定模型时，停顿重排照旧不越过可信的词典首选，也不为它把模型移出会话线程：裁决点的 margin 是在随包的键盘模型上调的，落定那一层没有量过。
#[test]
fn only_the_keystroke_model_settles_a_contest() {
    let typed = |keystroke: bool| {
        let mut runtime = Runtime::new(
            Fixture {
                local_mode: "none".into(),
                words: vec!["甲".into(), "乙".into()],
                codes: vec!["k".into(), "k".into()],
                contests: vec![CONTEST_RECENCY, CONTEST_RECENCY],
                ..Fixture::default()
            },
            5,
        )
        .unwrap();
        if keystroke {
            runtime.set_reranker(Some(model(&['乙'])));
        } else {
            runtime.set_settled_reranker(Some(model(&['乙'])));
            runtime.set_settled_rerank_enabled(true);
        }
        runtime.focus(true).unwrap();
        runtime
            .dispatch(Action::Character {
                value: b'k',
                shift: false,
            })
            .unwrap();
        runtime
    };
    let texts = |runtime: &Runtime<Fixture>| -> Vec<String> {
        runtime
            .view()
            .candidates
            .iter()
            .map(|candidate| candidate.text.clone())
            .collect()
    };
    assert_eq!(texts(&typed(true)), ["乙", "甲"]);

    let mut settled = typed(false);
    assert_eq!(texts(&settled), ["甲", "乙"]);
    assert!(settled.begin_settled_rerank().is_none());
    settled.rerank_settled();
    assert_eq!(texts(&settled), ["甲", "乙"]);
}

/// 真引擎的九宫格，「增强」挂着一个偏爱 恁 的逐键模型：自动记下的最近选择 能 照旧让模型把首位还给 恁；用户手动置顶（置顶、固定到第 1 位）的 能 不交给模型，留在首位。
#[test]
fn a_manual_pin_stays_first_when_the_keystroke_model_prefers_another_word() {
    type Engine = msime_engine::host::Session;
    let id_of = |runtime: &Runtime<Engine>, text: &str| {
        runtime
            .view()
            .candidates
            .iter()
            .find(|candidate| candidate.text == text)
            .unwrap_or_else(|| panic!("{text} is on the first page"))
            .id
    };
    let leader_after = |manage: &dyn Fn(&mut Runtime<Engine>, CandidateId)| -> String {
        let directory = tempfile::tempdir().unwrap();
        let mut options = real_engine_options(directory.path());
        options.learning = true;
        let database = std::path::Path::new(&options.dictionaries).join("msime-pinyin.db");
        rusqlite::Connection::open(database)
            .unwrap()
            .execute_batch(
                "CREATE TABLE tbl_1_n(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
                 INSERT INTO tbl_1_n VALUES('neng','n','能',1),('neng','n','恁',100),('neng','n','嫩',90);",
            )
            .unwrap();
        let mut runtime = Runtime::new(Engine::new(&options).unwrap(), 5).unwrap();
        runtime.set_reranker(Some(Reranker::new(std::sync::Arc::new(favouring_model(
            &['能', '恁', '嫩'],
            &['恁'],
        )))));
        runtime.set_key_grid(Some(KeyGrid::NineKey)).unwrap();
        runtime.focus(true).unwrap();
        type_characters(&mut runtime, "6364");
        assert_eq!(runtime.view().candidates[0].text, "恁");
        let id = id_of(&runtime, "能");
        manage(&mut runtime, id);
        runtime.dispatch(Action::Command(Command::Cancel)).unwrap();
        type_characters(&mut runtime, "6364");
        runtime.view().candidates[0].text.clone()
    };

    let select = |runtime: &mut Runtime<Engine>, id| {
        let selected = runtime.dispatch(Action::Select(id)).unwrap();
        assert_eq!(selected.commit.as_deref(), Some("能"));
    };
    assert_eq!(leader_after(&select), "恁");

    let pin = |runtime: &mut Runtime<Engine>, id| {
        runtime.dispatch(Action::PinCandidate(id)).unwrap();
        assert_eq!(runtime.view().candidates[0].text, "能");
    };
    assert_eq!(leader_after(&pin), "能");

    let fix = |runtime: &mut Runtime<Engine>, id| {
        runtime
            .dispatch(Action::FixCandidatePosition(id, 1))
            .unwrap();
        assert_eq!(runtime.view().candidates[0].text, "能");
    };
    assert_eq!(leader_after(&fix), "能");
}

/// 当逐键重排模型把九键非首位的另一读音候选（如同数字串下的「香蕉」）提升至首位时，
/// 视图的 `nine_key_reading` 与 `nine_key_spellings[0]` 必须跟随新首候选同步切换，不能残留旧首候选读音。
#[test]
fn nine_key_presentation_reorder_syncs_reading_and_spellings_to_new_leader() {
    type Engine = msime_engine::host::Session;
    let setup = |with_model: bool| {
        let directory = tempfile::tempdir().unwrap();
        let options = real_engine_options(directory.path());
        let database = std::path::Path::new(&options.dictionaries).join("msime-pinyin.db");
        rusqlite::Connection::open(database)
            .unwrap()
            .execute_batch(
                "CREATE TABLE tbl_2_z(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
                 INSERT INTO tbl_2_z VALUES('zhang''liao','zl','张辽',1000);\
                 CREATE TABLE tbl_2_x(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
                 INSERT INTO tbl_2_x VALUES('xiang''jiao','xj','香蕉',950);",
            )
            .unwrap();
        let mut runtime = Runtime::new(Engine::new(&options).unwrap(), 5).unwrap();
        if with_model {
            runtime.set_reranker(Some(Reranker::new(std::sync::Arc::new(favouring_model(
                &['张', '辽', '香', '蕉'],
                &['香', '蕉'],
            )))));
        }
        runtime.set_key_grid(Some(KeyGrid::NineKey)).unwrap();
        runtime.focus(true).unwrap();
        type_characters(&mut runtime, "942645426");
        runtime.view()
    };

    let without_model = setup(false);
    assert_eq!(without_model.candidates[0].text, "张辽");
    assert_eq!(without_model.nine_key_reading, "zhang'liao");
    assert_eq!(
        without_model.nine_key_spellings.first().map(String::as_str),
        Some("zhang")
    );

    let reordered = setup(true);
    assert_eq!(reordered.candidates[0].text, "香蕉");
    assert_eq!(reordered.nine_key_reading, "xiang'jiao");
    assert_eq!(
        reordered.nine_key_spellings.first().map(String::as_str),
        Some("xiang")
    );
}

/// 回归测试：运行时重排将另一读音旋转到 `nine_key_spellings[0]` 后，
/// 点选第 1 个（index 0）与第 2 个（index 1）候选拼音，以及原地浏览（`BrowseNineKeySpelling`），
/// 都必须按 `nine_key_spelling_engine_order` 映射到引擎真实下标，绝不能把点第 1 项误选成旋转前的第 0 项（即当前显示的第 2 项）。
#[test]
fn nine_key_presentation_reorder_maps_choose_and_browse_spelling_to_engine_index() {
    type Engine = msime_engine::host::Session;
    let build_reordered = || {
        let directory = tempfile::tempdir().unwrap();
        let options = real_engine_options(directory.path());
        let database = std::path::Path::new(&options.dictionaries).join("msime-pinyin.db");
        rusqlite::Connection::open(database)
            .unwrap()
            .execute_batch(
                "CREATE TABLE tbl_2_z(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
                 INSERT INTO tbl_2_z VALUES('zhang''liao','zl','张辽',1000);\
                 CREATE TABLE tbl_2_x(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
                 INSERT INTO tbl_2_x VALUES('xiang''jiao','xj','香蕉',950);",
            )
            .unwrap();
        let mut runtime = Runtime::new(Engine::new(&options).unwrap(), 5).unwrap();
        runtime.set_reranker(Some(Reranker::new(std::sync::Arc::new(favouring_model(
            &['张', '辽', '香', '蕉'],
            &['香', '蕉'],
        )))));
        runtime.set_key_grid(Some(KeyGrid::NineKey)).unwrap();
        runtime.focus(true).unwrap();
        type_characters(&mut runtime, "942645426");
        (directory, runtime)
    };

    // 1. 点选重排后显示在第 0 位的 `xiang`：必须真正锁定 `xiang` 而非引擎原第 0 位的 `zhang`。
    let (_dir0, mut rt0) = build_reordered();
    let view0 = rt0.view();
    assert_eq!(view0.nine_key_spellings[0], "xiang");
    assert_eq!(view0.nine_key_spellings[1], "zhang");
    let chosen0 = rt0
        .dispatch(Action::ChooseNineKeySpelling(NineKeySpellingId {
            session: view0.session,
            generation: view0.generation,
            index: 0,
        }))
        .unwrap();
    assert!(chosen0.handled);
    assert!(
        chosen0.view.preedit.starts_with("xiang'"),
        "点选第 1 个候选拼音应锁定 xiang，实际 preedit={}",
        chosen0.view.preedit
    );
    assert_eq!(chosen0.view.candidates[0].text, "香蕉");

    // 2. 点选重排后显示在第 1 位的 `zhang`：必须真正锁定 `zhang` 而非 `xiang`。
    let (_dir1, mut rt1) = build_reordered();
    let view1 = rt1.view();
    let chosen1 = rt1
        .dispatch(Action::ChooseNineKeySpelling(NineKeySpellingId {
            session: view1.session,
            generation: view1.generation,
            index: 1,
        }))
        .unwrap();
    assert!(chosen1.handled);
    assert!(
        chosen1.view.preedit.starts_with("zhang'"),
        "点选第 2 个候选拼音应锁定 zhang，实际 preedit={}",
        chosen1.view.preedit
    );
    assert_eq!(chosen1.view.candidates[0].text, "张辽");

    // 3. 原地浏览 `BrowseNineKeySpelling(0)` 与 `(1)` 同样应按映射后的引擎下标生效。
    let (_dir2, mut rt2) = build_reordered();
    let view2 = rt2.view();
    let browsed0 = rt2
        .dispatch(Action::BrowseNineKeySpelling(NineKeySpellingId {
            session: view2.session,
            generation: view2.generation,
            index: 0,
        }))
        .unwrap();
    assert!(browsed0.handled);
    assert!(
        browsed0.view.preedit.starts_with("xiang'"),
        "浏览第 1 个候选拼音应落在 xiang，实际 preedit={}",
        browsed0.view.preedit
    );
    let (_dir3, mut rt3) = build_reordered();
    let view3 = rt3.view();
    let browsed1 = rt3
        .dispatch(Action::BrowseNineKeySpelling(NineKeySpellingId {
            session: view3.session,
            generation: view3.generation,
            index: 1,
        }))
        .unwrap();
    assert!(browsed1.handled);
    assert!(
        browsed1.view.preedit.starts_with("zhang'"),
        "浏览第 2 个候选拼音应落在 zhang，实际 preedit={}",
        browsed1.view.preedit
    );
    // 进入浏览态后新快照的拼写栏已回到引擎顺序，再次按展示下标浏览仍应准确命中。
    let xiang_index = browsed1
        .view
        .nine_key_spellings
        .iter()
        .position(|s| s == "xiang")
        .expect("浏览态应保留 xiang 选项");
    let browsed_back = rt3
        .dispatch(Action::BrowseNineKeySpelling(NineKeySpellingId {
            session: browsed1.view.session,
            generation: browsed1.view.generation,
            index: xiang_index,
        }))
        .unwrap();
    assert!(browsed_back.handled);
    assert!(
        browsed_back.view.preedit.starts_with("xiang'"),
        "浏览态二次切回 xiang 应准确命中，实际 preedit={}",
        browsed_back.view.preedit
    );
}

/// 连续多次调用 `sync_nine_key_presentation_leader`（如逐键重排后再触发行提升）时，
/// `nine_key_spelling_engine_order` 必须复合保持每个展示位到原始引擎下标的精确逆映射。
#[test]
fn repeated_nine_key_spelling_rotations_preserve_exact_engine_index_mapping() {
    let mut snapshot = EngineSnapshot {
        nine_key: true,
        key_grid: Some(KeyGrid::NineKey),
        candidates: vec!["词A".into(), "词B".into(), "词C".into()],
        nine_key_spellings: vec!["zhang".into(), "xiang".into(), "wang".into()],
        nine_key_candidate_readings: vec!["zhang".into(), "xiang".into(), "wang".into()],
        nine_key_candidate_spellings: vec!["xiang".into(), "zhang".into(), "wang".into()],
        ..Default::default()
    };
    let mut order = Vec::new();
    // 第一次旋转：`xiang`（原 1）旋至首位 -> ["xiang", "zhang", "wang"]，映射 [1, 0, 2]
    crate::runtime::sync_nine_key_presentation_leader(&mut snapshot, &mut order);
    assert_eq!(snapshot.nine_key_spellings, ["xiang", "zhang", "wang"]);
    assert_eq!(order, [1, 0, 2]);

    // 第二次旋转：`wang`（原 2）旋至首位 -> ["wang", "xiang", "zhang"]，映射 [2, 1, 0]
    snapshot.nine_key_candidate_spellings[0] = "wang".into();
    crate::runtime::sync_nine_key_presentation_leader(&mut snapshot, &mut order);
    assert_eq!(snapshot.nine_key_spellings, ["wang", "xiang", "zhang"]);
    assert_eq!(order, [2, 1, 0]);

    // 第三次旋转：再把 `zhang`（原 0）旋回首位 -> ["zhang", "wang", "xiang"]，映射 [0, 2, 1]
    snapshot.nine_key_candidate_spellings[0] = "zhang".into();
    crate::runtime::sync_nine_key_presentation_leader(&mut snapshot, &mut order);
    assert_eq!(snapshot.nine_key_spellings, ["zhang", "wang", "xiang"]);
    assert_eq!(order, [0, 2, 1]);
}
