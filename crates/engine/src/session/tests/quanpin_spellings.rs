//! 26 键全拼候选拼音选择（滑行备选原地切换 + 点按前缀切分/易混音节替换）与面板临时单字/笔画筛选测试。

use super::*;
use crate::pinyin::glide::tests::{keyboard, stroke};

fn type_letters(session: &mut Session, letters: &str) {
    for b in letters.bytes() {
        assert!(session.character(b, false).handled, "letter {b}");
    }
}

#[test]
fn typed_quanpin_exposes_prefix_splits_and_confusable_variants() {
    let fixture = Fixture::new(
        "CREATE TABLE tbl_1_m(key TEXT, jp TEXT, value TEXT, weight INTEGER);\
         INSERT INTO tbl_1_m VALUES('mei','m','美',9000),('me','m','么',2000);\
         CREATE TABLE tbl_1_n(key TEXT, jp TEXT, value TEXT, weight INTEGER);\
         INSERT INTO tbl_1_n VALUES('nei','n','内',8000);\
         CREATE TABLE tbl_1_y(key TEXT, jp TEXT, value TEXT, weight INTEGER);\
         INSERT INTO tbl_1_y VALUES('you','y','有',9000);\
         CREATE TABLE tbl_1_x(key TEXT, jp TEXT, value TEXT, weight INTEGER);\
         INSERT INTO tbl_1_x VALUES('xian','x','先',9000),('xi','x','西',8000);\
         CREATE TABLE tbl_1_a(key TEXT, jp TEXT, value TEXT, weight INTEGER);\
         INSERT INTO tbl_1_a VALUES('an','a','安',8000);\
         CREATE TABLE tbl_2_m(key TEXT, jp TEXT, value TEXT, weight INTEGER);\
         INSERT INTO tbl_2_m VALUES('mei''you','my','没有',90000);\
         CREATE TABLE tbl_2_n(key TEXT, jp TEXT, value TEXT, weight INTEGER);\
         INSERT INTO tbl_2_n VALUES('nei''you','ny','内有',50000);\
         CREATE TABLE tbl_2_x(key TEXT, jp TEXT, value TEXT, weight INTEGER);\
         INSERT INTO tbl_2_x VALUES('xi''an','xa','西安',95000);",
    );
    let mut session = fixture.session();

    type_letters(&mut session, "meiyou");
    let snap = session.snapshot();
    assert!(snap.nine_key_spellings.contains(&"mei".to_owned()), "{:?}", snap.nine_key_spellings);
    assert!(
        !snap.nine_key_spellings.contains(&"me".to_owned()),
        "me 后剩余 iyou 非合法音节，不应露出无效切分: {:?}",
        snap.nine_key_spellings
    );
    assert!(snap.nine_key_spellings.contains(&"nei".to_owned()), "{:?}", snap.nine_key_spellings);

    let nei_idx = snap
        .nine_key_spellings
        .iter()
        .position(|s| s == "nei")
        .expect("nei variant");
    assert!(session.choose_nine_key_spelling(nei_idx).handled);
    let switched = session.snapshot();
    assert_eq!(switched.editing_text, "nei'you");
    assert!(switched.candidates.iter().any(|w| w.word == "内有"), "{:?}", switched.candidates);

    assert!(session.command(Command::Cancel).handled);
    type_letters(&mut session, "xian");
    let xian_snap = session.snapshot();
    assert!(xian_snap.nine_key_spellings.contains(&"xian".to_owned()), "{:?}", xian_snap.nine_key_spellings);
    assert!(xian_snap.nine_key_spellings.contains(&"xi".to_owned()), "{:?}", xian_snap.nine_key_spellings);
    let xi_idx = xian_snap
        .nine_key_spellings
        .iter()
        .position(|s| s == "xi")
        .expect("xi split");
    assert!(session.choose_nine_key_spelling(xi_idx).handled);
    let xi_an = session.snapshot();
    assert_eq!(xi_an.editing_text, "xi'an");
    assert!(xi_an.candidates.iter().any(|w| w.word == "西安"), "{:?}", xi_an.candidates);
}

#[test]
fn glide_quanpin_locks_single_syllable_and_undoes_on_backspace() {
    let fixture = Fixture::new(
        "CREATE TABLE tbl_1_w(key TEXT, jp TEXT, value TEXT, weight INTEGER);\
         INSERT INTO tbl_1_w VALUES('wo','w','我',9000);\
         CREATE TABLE tbl_1_m(key TEXT, jp TEXT, value TEXT, weight INTEGER);\
         INSERT INTO tbl_1_m VALUES('men','m','们',3000);\
         CREATE TABLE tbl_1_r(key TEXT, jp TEXT, value TEXT, weight INTEGER);\
         INSERT INTO tbl_1_r VALUES('ren','r','人',9000);\
         CREATE TABLE tbl_2_w(key TEXT, jp TEXT, value TEXT, weight INTEGER);\
         INSERT INTO tbl_2_w VALUES('wo''men','wm','我们',90000),('wo''ren','wr','我人',2000);",
    );
    let mut session = fixture.session();
    let kb = keyboard();
    assert!(session.glide(&kb, &stroke("wo", 0.0, &[])).handled);
    assert!(session
        .glide_with_readings(&kb, &stroke("men", 0.0, &[]), &["men".into(), "ren".into()])
        .handled);

    let before = session.snapshot();
    assert!(before.quanpin_glide_spelling_active);
    assert_eq!(before.quanpin_locked_spelling, "wo");
    assert_eq!(before.editing_text, "wo'men");
    assert!(
        before.nine_key_spellings.starts_with(&["men".to_owned(), "ren".to_owned()]),
        "{:?}",
        before.nine_key_spellings
    );

    // 点选 ren 锁进气泡并清空右侧待选列表。
    assert!(session.choose_nine_key_spelling(1).handled);
    let locked = session.snapshot();
    assert_eq!(locked.editing_text, "wo'ren");
    assert_eq!(locked.quanpin_locked_spelling, "wo'ren");
    assert!(locked.nine_key_spellings.is_empty(), "{:?}", locked.nine_key_spellings);
    assert!(locked.candidates.iter().any(|w| w.word == "我人"), "{:?}", locked.candidates);

    // 按一次退格解锁 ren，气泡退回 wo 并重新展开 men/ren；再退格弹出整笔 men 回到 wo。
    assert!(session.command(Command::Backspace).handled);
    let unlocked = session.snapshot();
    assert_eq!(unlocked.quanpin_locked_spelling, "wo");
    assert!(unlocked.nine_key_spellings.contains(&"men".to_owned()));
    assert!(unlocked.nine_key_spellings.contains(&"ren".to_owned()));

    assert!(session.pop_last_glide_stroke().is_some());
    let popped = session.snapshot();
    assert_eq!(popped.editing_text, "wo");
}

#[test]
fn glide_quanpin_locks_multisyllable_segments_and_backspaces_step_by_step() {
    let fixture = Fixture::new(
        "CREATE TABLE tbl_1_x(key TEXT, jp TEXT, value TEXT, weight INTEGER);\
         INSERT INTO tbl_1_x VALUES('xuan','x','轩',8000),('xiang','x','相',9000);\
         CREATE TABLE tbl_1_y(key TEXT, jp TEXT, value TEXT, weight INTEGER);\
         INSERT INTO tbl_1_y VALUES('yuan','y','辕',8000),('yu','y','于',9000);\
         CREATE TABLE tbl_1_g(key TEXT, jp TEXT, value TEXT, weight INTEGER);\
         INSERT INTO tbl_1_g VALUES('guan','g','关',9000);\
         CREATE TABLE tbl_2_x(key TEXT, jp TEXT, value TEXT, weight INTEGER);\
         INSERT INTO tbl_2_x VALUES('xuan''yuan','xy','轩辕',15000),('xiang''guan','xg','相关',90000);",
    );
    let mut session = fixture.session();
    let kb = keyboard();
    assert!(session
        .glide_with_readings(
            &kb,
            &stroke("xuanyuan", 0.0, &[]),
            &["xiangguan".into(), "xuanyuan".into(), "xuanyuyan".into()],
        )
        .handled);

    let initial = session.snapshot();
    assert!(initial.quanpin_glide_spelling_active);
    assert_eq!(initial.quanpin_locked_spelling, "");
    assert_eq!(initial.nine_key_spellings[0], "xiang");
    assert!(initial.nine_key_spellings.contains(&"xuan".to_owned()), "{:?}", initial.nine_key_spellings);

    // 原地浏览切到 xuan：不锁进气泡，列表保持不变。
    let xuan_idx = initial
        .nine_key_spellings
        .iter()
        .position(|s| s == "xuan")
        .expect("xuan");
    assert!(session.browse_nine_key_spelling(xuan_idx).handled);
    let browsed = session.snapshot();
    assert_eq!(browsed.quanpin_locked_spelling, "");
    assert_eq!(browsed.editing_text, "xuan'yuan");
    assert_eq!(browsed.nine_key_spellings, initial.nine_key_spellings);
    assert!(browsed.candidates.iter().any(|w| w.word == "轩辕"), "{:?}", browsed.candidates);

    // 确认锁定 xuan：进入左侧气泡，右侧切到第二段音节（yuan / yu）。
    assert!(session.choose_nine_key_spelling(xuan_idx).handled);
    let after_xuan = session.snapshot();
    assert_eq!(after_xuan.quanpin_locked_spelling, "xuan");
    assert_eq!(after_xuan.editing_text, "xuan'yuan");
    assert!(after_xuan.nine_key_spellings.contains(&"yuan".to_owned()), "{:?}", after_xuan.nine_key_spellings);

    // 锁定 yuan：合并进气泡 xuan'yuan，右侧清空。
    let yuan_idx = after_xuan
        .nine_key_spellings
        .iter()
        .position(|s| s == "yuan")
        .expect("yuan");
    assert!(session.choose_nine_key_spelling(yuan_idx).handled);
    let after_yuan = session.snapshot();
    assert_eq!(after_yuan.quanpin_locked_spelling, "xuan'yuan");
    assert!(after_yuan.nine_key_spellings.is_empty(), "{:?}", after_yuan.nine_key_spellings);

    // 按两次退格逐段解锁。
    assert!(session.pop_last_glide_stroke().is_some());
    assert_eq!(session.snapshot().quanpin_locked_spelling, "xuan");
    assert!(session.pop_last_glide_stroke().is_some());
    assert_eq!(session.snapshot().quanpin_locked_spelling, "");
    assert!(session.snapshot().nine_key_spellings.contains(&"xuan".to_owned()));
}

#[test]
fn quanpin_panel_filter_toggles_single_char_and_strokes_and_resets_on_cancel() {
    let fixture = Fixture::new(
        "CREATE TABLE tbl_1_m(key TEXT, jp TEXT, value TEXT, weight INTEGER);\
         INSERT INTO tbl_1_m VALUES('mei','m','美',9000),('mei','m','没',8000);\
         CREATE TABLE tbl_1_y(key TEXT, jp TEXT, value TEXT, weight INTEGER);\
         INSERT INTO tbl_1_y VALUES('you','y','有',9000);\
         CREATE TABLE tbl_2_m(key TEXT, jp TEXT, value TEXT, weight INTEGER);\
         INSERT INTO tbl_2_m VALUES('mei''you','my','没有',90000);",
    );
    let mut session = fixture.session_with(|options| {
        options.stroke_dictionary = stroke_dictionary(fixture.path());
    });
    type_letters(&mut session, "meiyou");
    let raw = session.snapshot();
    assert!(raw.candidates.iter().any(|w| w.word == "没有"));

    // 开启临时单字筛选：仅留单字，不改变全局 `single_character_only`。
    assert!(session.set_nine_key_filter(true, "").handled);
    let single = session.snapshot();
    assert!(single.nine_key_single_character);
    assert_eq!(single.nine_key_strokes, "");
    assert!(single.candidates.iter().all(|w| w.word.chars().count() == 1), "{:?}", single.candidates);

    // 关闭单字筛选：恢复整词候选。
    assert!(session.set_nine_key_filter(false, "").handled);
    let restored = session.snapshot();
    assert!(!restored.nine_key_single_character);
    assert!(restored.candidates.iter().any(|w| w.word == "没有"));

    // 组字期间开启后再取消，下一轮组字自动归零。
    assert!(session.set_nine_key_filter(true, "").handled);
    assert!(session.command(Command::Cancel).handled);
    let cleared = session.snapshot();
    assert!(!cleared.nine_key_single_character);
    assert_eq!(cleared.nine_key_strokes, "");
    type_letters(&mut session, "meiyou");
    assert!(session.snapshot().candidates.iter().any(|w| w.word == "没有"));
}

#[test]
fn quanpin_panel_filter_filters_glide_candidates_and_restores_them() {
    let fixture = Fixture::new(
        "CREATE TABLE tbl_1_w(key TEXT, jp TEXT, value TEXT, weight INTEGER);\
         INSERT INTO tbl_1_w VALUES('wo','w','我',9000);\
         CREATE TABLE tbl_1_m(key TEXT, jp TEXT, value TEXT, weight INTEGER);\
         INSERT INTO tbl_1_m VALUES('men','m','们',3000);\
         CREATE TABLE tbl_2_w(key TEXT, jp TEXT, value TEXT, weight INTEGER);\
         INSERT INTO tbl_2_w VALUES('wo''men','wm','我们',90000);",
    );
    let mut session = fixture.session();
    let kb = keyboard();
    assert!(session.glide(&kb, &stroke("wo", 0.0, &[])).handled);
    assert!(session
        .glide_with_readings(&kb, &stroke("men", 0.0, &[]), &["men".into(), "ren".into()])
        .handled);
    assert!(session.snapshot().candidates.iter().any(|w| w.word == "我们"));

    assert!(session.set_nine_key_filter(true, "").handled);
    let filtered = session.snapshot();
    assert!(filtered.candidates.iter().all(|w| w.word.chars().count() == 1), "{:?}", filtered.candidates);

    assert!(session.set_nine_key_filter(false, "").handled);
    let restored = session.snapshot();
    assert!(restored.candidates.iter().any(|w| w.word == "我们"), "{:?}", restored.candidates);
}

#[test]
fn typed_and_glide_quanpin_browse_spellings_round_trip_without_locking() {
    let fixture = Fixture::new(
        "CREATE TABLE tbl_1_m(key TEXT, jp TEXT, value TEXT, weight INTEGER);\
         INSERT INTO tbl_1_m VALUES('mei','m','美',9000);\
         CREATE TABLE tbl_1_n(key TEXT, jp TEXT, value TEXT, weight INTEGER);\
         INSERT INTO tbl_1_n VALUES('nei','n','内',8000);\
         CREATE TABLE tbl_1_y(key TEXT, jp TEXT, value TEXT, weight INTEGER);\
         INSERT INTO tbl_1_y VALUES('you','y','有',9000);\
         CREATE TABLE tbl_1_x(key TEXT, jp TEXT, value TEXT, weight INTEGER);\
         INSERT INTO tbl_1_x VALUES('xian','x','先',9000),('xi','x','西',8000);\
         CREATE TABLE tbl_1_a(key TEXT, jp TEXT, value TEXT, weight INTEGER);\
         INSERT INTO tbl_1_a VALUES('an','a','安',8000);\
         CREATE TABLE tbl_1_w(key TEXT, jp TEXT, value TEXT, weight INTEGER);\
         INSERT INTO tbl_1_w VALUES('wo','w','我',9000);\
         CREATE TABLE tbl_1_r(key TEXT, jp TEXT, value TEXT, weight INTEGER);\
         INSERT INTO tbl_1_r VALUES('ren','r','人',9000);\
         CREATE TABLE tbl_2_m(key TEXT, jp TEXT, value TEXT, weight INTEGER);\
         INSERT INTO tbl_2_m VALUES('mei''you','my','没有',90000);\
         CREATE TABLE tbl_2_n(key TEXT, jp TEXT, value TEXT, weight INTEGER);\
         INSERT INTO tbl_2_n VALUES('nei''you','ny','内有',50000);\
         CREATE TABLE tbl_2_x(key TEXT, jp TEXT, value TEXT, weight INTEGER);\
         INSERT INTO tbl_2_x VALUES('xi''an','xa','西安',95000);\
         CREATE TABLE tbl_2_w(key TEXT, jp TEXT, value TEXT, weight INTEGER);\
         INSERT INTO tbl_2_w VALUES('wo''men','wm','我们',90000),('wo''ren','wr','我人',2000);",
    );
    let mut session = fixture.session();

    // 点按 meiyou：browse 到 nei 再退回 mei，列表保持不变且不提前插入分隔符。
    type_letters(&mut session, "meiyou");
    let base = session.snapshot();
    let nei_idx = base.nine_key_spellings.iter().position(|s| s == "nei").expect("nei");
    assert!(session.browse_nine_key_spelling(nei_idx).handled);
    let browsed_nei = session.snapshot();
    assert_eq!(browsed_nei.editing_text, "nei'you");
    assert_eq!(browsed_nei.nine_key_spellings, base.nine_key_spellings);

    assert!(session.browse_nine_key_spelling(0).handled);
    let back_mei = session.snapshot();
    assert_eq!(back_mei.editing_text, "meiyou");
    assert_eq!(back_mei.nine_key_spellings, base.nine_key_spellings);

    // 浏览期间直接点选 confirm 到 nei，应退出浏览态并切到后段。
    assert!(session.choose_nine_key_spelling(nei_idx).handled);
    let confirmed = session.snapshot();
    assert_eq!(confirmed.editing_text, "nei'you");
    assert!(!confirmed.nine_key_spellings.contains(&"mei".to_owned()));

    // 点按 xian：往返 xian <-> xi 列表稳定。
    assert!(session.command(Command::Cancel).handled);
    type_letters(&mut session, "xian");
    let xian_base = session.snapshot();
    let xi_idx = xian_base.nine_key_spellings.iter().position(|s| s == "xi").expect("xi");
    assert!(session.browse_nine_key_spelling(xi_idx).handled);
    let browsed_xi = session.snapshot();
    assert_eq!(browsed_xi.editing_text, "xi'an");
    assert_eq!(browsed_xi.nine_key_spellings, xian_base.nine_key_spellings);
    assert!(session.browse_nine_key_spelling(0).handled);
    assert_eq!(session.snapshot().editing_text, "xian");

    // 滑行态：往返 browse 保留当前段音节列表，不提前锁定进气泡。
    assert!(session.command(Command::Cancel).handled);
    let kb = keyboard();
    assert!(session.glide(&kb, &stroke("wo", 0.0, &[])).handled);
    assert!(session
        .glide_with_readings(&kb, &stroke("men", 0.0, &[]), &["men".into(), "ren".into()])
        .handled);
    let g_base = session.snapshot();
    assert_eq!(g_base.quanpin_locked_spelling, "wo");
    assert!(session.browse_nine_key_spelling(1).handled);
    assert_eq!(session.snapshot().editing_text, "wo'ren");
    assert_eq!(session.snapshot().quanpin_locked_spelling, "wo");
    assert_eq!(session.snapshot().nine_key_spellings, g_base.nine_key_spellings);
    assert!(session.browse_nine_key_spelling(0).handled);
    assert_eq!(session.snapshot().editing_text, "wo'men");
    assert_eq!(session.snapshot().quanpin_locked_spelling, "wo");
}
