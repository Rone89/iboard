//! 连续滑行语境重排、续滑次优候选合并与拇指落点偏移自适应校准的会话级回归。

use super::*;
use crate::pinyin::glide::tests::{keyboard, stroke};

#[test]
fn continuous_glide_bridges_prefix_phrase_and_merges_secondary_combined_candidates() {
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

    // 第一笔先滑 `wo` 进入活跃组字
    assert!(session.glide(&kb, &stroke("wo", 0.0, &[])).handled);
    assert_eq!(session.snapshot().editing_text, "wo");

    // 第二笔外部候选把高频单字 `ren` 排在第 0 位、`men` 排在第 1 位；
    // 借助当前前缀 `wo` 查跨笔整词 `wo'men`（我们），应反超孤立 `ren`，并把次优组合整词 `我人` 并进前排候选。
    let men_points = stroke("men", 0.0, &[]);
    assert!(
        session
            .glide_with_readings(&kb, &men_points, &["ren".into(), "men".into()])
            .handled
    );
    assert_eq!(session.snapshot().editing_text, "wo'men");
    let list = words(&session);
    assert_eq!(list.first().map(String::as_str), Some("我们"), "{list:?}");
    let alt_pos = list
        .iter()
        .position(|w| w == "我人")
        .unwrap_or_else(|| panic!("expected merged continuous secondary candidate 我人 in {list:?}"));
    assert!(
        alt_pos <= 2,
        "secondary continuous candidate should be surfaced on first page, got pos {alt_pos} in {list:?}"
    );

    // 点选合并进来的续滑次优整词应直接完整上屏并清空组字
    let committed = session.input.select_candidate(alt_pos);
    assert_eq!(committed.commit.as_deref(), Some("我人"));
    assert!(!session.input.has_composition());
}

#[test]
fn confirmed_glide_updates_calibrator_persists_and_respects_learning_and_edits() {
    let fixture = Fixture::new(
        "CREATE TABLE tbl_1_n(key TEXT, jp TEXT, value TEXT, weight INTEGER);\
         INSERT INTO tbl_1_n VALUES('ni','n','你',5000);\
         CREATE TABLE tbl_1_h(key TEXT, jp TEXT, value TEXT, weight INTEGER);\
         INSERT INTO tbl_1_h VALUES('hao','h','好',5000);\
         CREATE TABLE tbl_2_n(key TEXT, jp TEXT, value TEXT, weight INTEGER);\
         INSERT INTO tbl_2_n VALUES('ni''hao','nh','你好',90000);\
         CREATE TABLE tbl_1_r(key TEXT, jp TEXT, value TEXT, weight INTEGER);\
         INSERT INTO tbl_1_r VALUES('ri','r','日',5000),('rui','r','瑞',1000);",
    );
    let kb = keyboard();
    let shifted_nihao = || {
        let mut pts = stroke("nihao", 0.0, &[]);
        for p in &mut pts {
            p.x += kb.key_width * 0.25;
        }
        pts
    };

    // 1. 学习开启时，普通单笔滑行上屏与次优候选点选（走 `glide_candidates` 分支）都会记录校准样本，并在会话释放时自动落盘。
    {
        let mut session = fixture.session_with(|options| {
            options.learning = true;
        });
        assert_eq!(session.input.glide_calibrator.total_observations(), 0);
        assert!(session.glide(&kb, &shifted_nihao()).handled);
        let commit1 = session.input.select_candidate(0);
        assert_eq!(commit1.commit.as_deref(), Some("你好"));
        assert_eq!(session.input.glide_calibrator.total_observations(), 1);

        // 共线次优候选自纠（命中 `glide_candidates` 早退分支）同样应反向对齐选中词读音并累计校准样本
        assert!(session.glide(&kb, &stroke("rui", 0.0, &[])).handled);
        let rui_idx = words(&session)
            .iter()
            .position(|w| w == "瑞")
            .expect("secondary candidate 瑞");
        let commit2 = session.input.select_candidate(rui_idx);
        assert_eq!(commit2.commit.as_deref(), Some("瑞"));
        assert_eq!(session.input.glide_calibrator.total_observations(), 2);
    }

    // 2. 重建会话自动从 `glide_calibration.json` 恢复已学习的偏移状态；
    //    滑行后若用户退格改字再上屏，待校准轨迹快照自动作废，不污染统计。
    {
        let mut session = fixture.session_with(|options| {
            options.learning = true;
        });
        assert_eq!(session.input.glide_calibrator.total_observations(), 2);

        assert!(session.glide(&kb, &shifted_nihao()).handled);
        assert!(session.input.handle_command(Command::Backspace).handled);
        let _ = session.input.select_candidate(0);
        assert_eq!(
            session.input.glide_calibrator.total_observations(),
            2,
            "manual backspace after glide must invalidate pending calibration"
        );
    }

    // 3. 关闭学习开关（`options.learning = false`）时，确认上屏绝不写入新校准样本。
    {
        let mut session = fixture.session_with(|options| {
            options.learning = false;
        });
        assert_eq!(session.input.glide_calibrator.total_observations(), 2);
        assert!(session.glide(&kb, &shifted_nihao()).handled);
        assert_eq!(
            session.input.select_candidate(0).commit.as_deref(),
            Some("你好")
        );
        assert_eq!(
            session.input.glide_calibrator.total_observations(),
            2,
            "learning = false must skip glide key calibration"
        );
    }
}

#[test]
fn pure_chinese_glide_with_secondary_candidates_commits_on_punctuation_and_learns_frequency_and_context() {
    let fixture = Fixture::new(
        "CREATE TABLE tbl_1_r(key TEXT, jp TEXT, value TEXT, weight INTEGER);\
         INSERT INTO tbl_1_r VALUES('ri','r','日',5000),('rui','r','瑞',4000);\
         CREATE TABLE tbl_1_s(key TEXT, jp TEXT, value TEXT, weight INTEGER);\
         INSERT INTO tbl_1_s VALUES('shi','s','是',50000),('shi','s','时',20000),('shui','s','谁',45000);",
    );
    let kb = keyboard();
    let mut session = fixture.session_with(|options| {
        options.learning = true;
        options.personal_context = true;
        options.frequency.mode = crate::types::FrequencyAdjustmentMode::Pin;
    });

    // 1. 纯中文滑行合并次优候选（`ri`/`rui`）后不进入强制选词门禁，按标点直接顶字上屏。
    assert!(session.glide(&kb, &stroke("rui", 0.0, &[])).handled);
    assert!(session.input.glide_candidates.is_some());
    assert!(
        !session.requires_candidate_selection(),
        "pure-Chinese glide should not block punctuation top-commit"
    );
    let punct = session.punctuation(b',');
    assert_eq!(punct.commit.as_deref(), Some("日，"), "{punct:?}");
    assert!(!session.input.has_composition());

    // 2. 从合并次优候选的 `glide_candidates` 中选非首词（`shi` 选「时」）应触发个人词频调频与个人二元上下文记录。
    assert!(session.glide(&kb, &stroke("shi", 0.0, &[])).handled);
    assert!(session.input.glide_candidates.is_some());
    let list = words(&session);
    assert_eq!(list.first().map(String::as_str), Some("是"), "{list:?}");
    let shi_time_idx = list
        .iter()
        .position(|w| w == "时")
        .unwrap_or_else(|| panic!("expected 时 in {list:?}"));
    let committed = session.select(shi_time_idx);
    assert_eq!(committed.commit.as_deref(), Some("时"));
    assert!(
        session.input.personal_context.model().word_count("时") > 0,
        "committing Chinese glide candidate must record personal context"
    );

    // 再次滑行 `shi`，已调频的「时」应升至首位。
    assert!(session.glide(&kb, &stroke("shi", 0.0, &[])).handled);
    assert_eq!(
        words(&session).first().map(String::as_str),
        Some("时"),
        "dynamic frequency adjustment must take effect on subsequent glides: {:?}",
        words(&session)
    );
}

#[test]
fn mixed_tap_and_swipe_preserves_stroke_calibration_and_per_stroke_backspace_undoes_cleanly() {
    let fixture = Fixture::new(
        "CREATE TABLE tbl_1_w(key TEXT, jp TEXT, value TEXT, weight INTEGER);\
         INSERT INTO tbl_1_w VALUES('wo','w','我',90000);\
         CREATE TABLE tbl_1_m(key TEXT, jp TEXT, value TEXT, weight INTEGER);\
         INSERT INTO tbl_1_m VALUES('men','m','们',50000);\
         CREATE TABLE tbl_2_w(key TEXT, jp TEXT, value TEXT, weight INTEGER);\
         INSERT INTO tbl_2_w VALUES('wo''men','wm','我们',500000);\
         CREATE TABLE tbl_1_q(key TEXT, jp TEXT, value TEXT, weight INTEGER);\
         INSERT INTO tbl_1_q VALUES('qu','q','去',60000);\
         CREATE TABLE tbl_1_r(key TEXT, jp TEXT, value TEXT, weight INTEGER);\
         INSERT INTO tbl_1_r VALUES('ri','r','日',50000),('rui','r','瑞',42000);",
    );
    let kb = keyboard();
    let mut session = fixture.session_with(|options| {
        options.learning = true;
    });

    // 1. 先点按 `wo`，再滑行 `men`：形成 `[Typed("wo"), Stroke("men")]`，确认上屏「我们」后仍校准滑行段并累计个人滑行词频。
    assert!(session.character(b'w', false).handled);
    assert!(session.character(b'o', false).handled);
    assert!(session.glide(&kb, &stroke("men", 0.0, &[])).handled);
    assert_eq!(session.snapshot().editing_text, "wo'men");
    assert_eq!(session.select(0).commit.as_deref(), Some("我们"));
    assert_eq!(
        session.input.glide_calibrator.total_observations(),
        1,
        "tap-then-swipe commit should still calibrate the swiped stroke"
    );
    assert!(
        session.input.glide_calibrator.learned_word_count("wo'men") >= 1
            && session.input.glide_calibrator.learned_word_count("men") >= 1,
        "confirmed glide should record personal glide word counts"
    );

    // 2. 先滑行 `wo`，再点按 `m e n`（自动插入隔音符切出新音节段）：回删 `n` 不破坏前方滑行段；再敲回 `n` 并上屏仍校准 `wo`。
    assert!(session.glide(&kb, &stroke("wo", 0.0, &[])).handled);
    for ch in [b'm', b'e', b'n'] {
        assert!(session.character(ch, false).handled);
    }
    assert_eq!(session.snapshot().editing_text, "wo'men");
    // 末尾是点按段，`pop_last_glide_stroke` 应交还常规退格，不误删整段。
    assert!(session.pop_last_glide_stroke().is_none());
    assert!(session.command(Command::Backspace).handled);
    assert_eq!(session.snapshot().editing_text, "wo'me");
    assert!(session.character(b'n', false).handled);
    assert_eq!(session.select(0).commit.as_deref(), Some("我们"));
    assert_eq!(
        session.input.glide_calibrator.total_observations(),
        2,
        "swipe-then-tap with typed backspace must preserve the swiped stroke calibration"
    );

    // 3. 多笔连滑（`wo` + `ri`/`rui`）：`pop_last_glide_stroke` 仅弹出最后一笔、保留 `wo`，并把被弹出的读音记入拒绝列表，紧随重滑翻盘。
    assert!(session.glide(&kb, &stroke("wo", 0.0, &[])).handled);
    assert!(session.glide(&kb, &stroke("rui", 0.0, &[])).handled);
    let first_tail = session
        .snapshot()
        .editing_text
        .rsplit('\'')
        .next()
        .unwrap()
        .to_owned();
    assert!(first_tail == "ri" || first_tail == "rui");
    let popped = session
        .pop_last_glide_stroke()
        .expect("trailing glide stroke should pop cleanly");
    assert!(popped.handled);
    assert_eq!(session.snapshot().editing_text, "wo");

    // 立即重滑同一轨迹，被拒读音受罚，应翻到另一候补读音。
    assert!(session.glide(&kb, &stroke("rui", 0.0, &[])).handled);
    let second_tail = session
        .snapshot()
        .editing_text
        .rsplit('\'')
        .next()
        .unwrap()
        .to_owned();
    assert_ne!(
        second_tail, first_tail,
        "re-gliding immediately after per-stroke undo should flip away from rejected {first_tail}"
    );
}

#[test]
fn fuzzy_pinyin_glide_and_user_dictionary_custom_word_and_committed_context() {
    use crate::types::{fuzzy_rule, FuzzyPinyinOptions};

    let fixture = Fixture::new(
        "CREATE TABLE tbl_2_z(key TEXT, jp TEXT, value TEXT, weight INTEGER);\
         INSERT INTO tbl_2_z VALUES('zhong''guo','zg','中国',5000000),('zong''gu','zg','总顾',2000);\
         CREATE TABLE tbl_1_z(key TEXT, jp TEXT, value TEXT, weight INTEGER);\
         INSERT INTO tbl_1_z VALUES('zong','z','总',100000),('zhong','z','中',200000);\
         CREATE TABLE tbl_1_g(key TEXT, jp TEXT, value TEXT, weight INTEGER);\
         INSERT INTO tbl_1_g VALUES('guo','g','国',300000),('gu','g','顾',50000);\
         CREATE TABLE tbl_2_s(key TEXT, jp TEXT, value TEXT, weight INTEGER);\
         INSERT INTO tbl_2_s VALUES('shui''shan','ss','水杉',1);",
    );
    let kb = keyboard();

    // 1. 开启 `Z_ZH` 模糊音时，直接滑 `zongguo` 可精准出「中国」（完整覆盖校验放行模糊音）。
    let mut fuzzy_session = fixture.session_with(|options| {
        options.fuzzy_pinyin = FuzzyPinyinOptions {
            rules: fuzzy_rule::Z_ZH,
        };
    });
    assert!(fuzzy_session.glide(&kb, &stroke("zongguo", 0.0, &[])).handled);
    let list = words(&fuzzy_session);
    assert!(
        list.iter().any(|w| w == "中国"),
        "fuzzy Z_ZH glide `zongguo` should surface 中国, got {list:?}"
    );

    // 2. 写入个人词库自定义词条（例如人名 `lin'mo` -> 「林墨」），即使不在离线 `msime-glide.bin` 中也能被滑行精准命中。
    {
        let main_db = fixture.paths().dictionary(crate::assets::MAIN_DICTIONARY);
        let conn = rusqlite::Connection::open(&main_db).expect("open fixture pinyin db");
        conn.execute_batch(
            "CREATE TABLE IF NOT EXISTS tbl_2_l(key TEXT, jp TEXT, value TEXT, weight INTEGER);\
             INSERT INTO tbl_2_l VALUES('lin''mo','lm','林墨',800000);",
        )
        .expect("insert custom word into fixture db");
    }
    crate::user_dictionary::journal::record_user_insert(
        &fixture.journal(),
        crate::types::PersonalDictionaryKind::Pinyin,
        "lin'mo",
        "林墨",
        800_000,
        "",
    )
    .expect("record custom user word");
    let mut user_session = fixture.session();
    assert!(user_session.glide(&kb, &stroke("linmo", 0.0, &[])).handled);
    assert_eq!(user_session.snapshot().editing_text, "linmo");
    let user_words = words(&user_session);
    assert!(
        user_words.iter().any(|w| w == "林墨"),
        "custom user dictionary word 林墨 should be swipeable, got {user_words:?}"
    );
}

#[test]
fn external_scored_readings_preserve_spatial_lead_without_double_counting_frequency() {
    // 复现真实录制案例：GlideBeam 给出 `rili(4.57)` 显著领先 `duli(3.54)`，
    // 但水杉词典里「独立」静态词频远高于「日历」。外部读音不应二次放大静态词频把空间第 1 名翻盘。
    let fixture = Fixture::new(
        "CREATE TABLE tbl_2_r(key TEXT, jp TEXT, value TEXT, weight INTEGER);\
         INSERT INTO tbl_2_r VALUES('ri''li','rl','日历',30000),('rui''li','rl','瑞丽',25000);\
         CREATE TABLE tbl_2_d(key TEXT, jp TEXT, value TEXT, weight INTEGER);\
         INSERT INTO tbl_2_d VALUES('du''li','dl','独立',900000);\
         CREATE TABLE tbl_1_m(key TEXT, jp TEXT, value TEXT, weight INTEGER);\
         INSERT INTO tbl_1_m VALUES('mian','m','面',120000);\
         CREATE TABLE tbl_1_n(key TEXT, jp TEXT, value TEXT, weight INTEGER);\
         INSERT INTO tbl_1_n VALUES('nian','n','年',3600000);",
    );
    let mut session = fixture.session();
    let kb = keyboard();

    let rili_pts = stroke("rili", 0.0, &[]);
    assert!(
        session
            .glide_with_readings_and_scores(
                &kb,
                &rili_pts,
                &["rili".into(), "ruili".into(), "duli".into()],
                &[4.57, 4.354, 3.544],
            )
            .handled
    );
    assert_eq!(session.snapshot().editing_text, "rili");
    assert_eq!(words(&session).first().map(String::as_str), Some("日历"));

    session.command(Command::Cancel);
    session.reset_context();

    let mian_pts = stroke("mian", 0.0, &[]);
    assert!(
        session
            .glide_with_readings_and_scores(
                &kb,
                &mian_pts,
                &["mian".into(), "nian".into()],
                &[4.675, 2.383],
            )
            .handled
    );
    assert_eq!(session.snapshot().editing_text, "mian");
    assert_eq!(words(&session).first().map(String::as_str), Some("面"));
}

#[test]
fn cross_pinyin_context_rerank_lifts_battery_over_click_here_and_matches_preview() {
    // 成对前文测试：无前文时 `dianci(点此)` 因更高静态词频与略高外部分数排前；
    // 有个人二元前文「换个 → 电池」时，跨拼音联合重排应将「电池」抬到首位并同步切换组字为 `dianchi`，
    // 同时实时预览与抬手落字首选完全一致。
    let fixture = Fixture::new(
        "CREATE TABLE tbl_2_d(key TEXT, jp TEXT, value TEXT, weight INTEGER);\
         INSERT INTO tbl_2_d VALUES\
           ('dian''ci','dc','点此',500000),\
           ('dian''ci','dc','电磁',150000),\
           ('dian''chi','dc','电池',350000),\
           ('dian''chi','dc','滇池',40000);\
         CREATE TABLE tbl_2_h(key TEXT, jp TEXT, value TEXT, weight INTEGER);\
         INSERT INTO tbl_2_h VALUES('huan''ge','hg','换个',200000);",
    );
    let mut session = fixture.session_with(|options| {
        options.learning = true;
        options.personal_context = true;
    });
    let kb = keyboard();
    let pts = stroke("dianchi", 0.0, &[]);
    let readings = vec!["dianci".to_owned(), "dianchi".to_owned()];
    // `dianci` 领先 0.85，足以在无前文时压过「电池」单次个人词频；
    // 叠加「换个 → 电池」二元语境后，「电池」才应跨读音翻盘升至首位。
    let scores = vec![2.85f32, 2.00f32];

    // 先建立「换个 → 电池」的真实个人二元语境（不改静态词典权重，单靠语境消歧）。
    assert!(session.glide(&kb, &stroke("huange", 0.0, &[])).handled);
    assert_eq!(session.select(0).commit.as_deref(), Some("换个"));
    assert!(
        session
            .glide_with_readings_and_scores(&kb, &pts, &["dianchi".into()], &[])
            .handled
    );
    assert_eq!(session.select(0).commit.as_deref(), Some("电池"));
    session.reset_context();

    // 1. 无前文对照：`dianci`（分数略高且静态词频更高）排首位，「电池」保留在前排。
    let preview_plain = session
        .preview_glide_with_scores(&kb, &pts, &readings, &scores)
        .expect("preview without context");
    assert_eq!(preview_plain.1.first().map(String::as_str), Some("点此"));
    assert!(
        session
            .glide_with_readings_and_scores(&kb, &pts, &readings, &scores)
            .handled
    );
    let plain_words = words(&session);
    assert_eq!(plain_words.first().map(String::as_str), Some("点此"));
    assert!(plain_words.iter().take(3).any(|w| w == "电池"));
    session.command(Command::Cancel);
    session.reset_context();

    // 2. 带前文「给手机充电，换个」：预览与抬手均应由「电池」反超「点此」，且组字同步切为 `dianchi`。
    session.set_rescoring_context("给手机充电，换个");
    let preview_ctx = session
        .preview_glide_with_scores(&kb, &pts, &readings, &scores)
        .expect("preview with context");
    assert_eq!(
        preview_ctx.1.first().map(String::as_str),
        Some("电池"),
        "preview with context should rank 电池 first, got {:?}",
        preview_ctx.1
    );
    assert!(
        session
            .glide_with_readings_and_scores(&kb, &pts, &readings, &scores)
            .handled
    );
    assert_eq!(session.snapshot().editing_text, "dianchi");
    let ctx_words = words(&session);
    assert_eq!(
        ctx_words.first().map(String::as_str),
        Some("电池"),
        "commit with context should rank 电池 first, got {ctx_words:?}"
    );
    assert!(ctx_words.iter().take(4).any(|w| w == "点此"));
}

#[test]
fn reset_context_clears_rejected_glide_readings_across_field_switches() {
    let fixture = Fixture::new(
        "CREATE TABLE tbl_1_z(key TEXT, jp TEXT, value TEXT, weight INTEGER);\
         INSERT INTO tbl_1_z VALUES('zui','z','最',900000),('zi','z','自',700000);",
    );
    let kb = keyboard();
    let mut session = fixture.session();
    let pts = stroke("zui", 0.0, &[]);

    assert!(session.glide(&kb, &pts).handled);
    assert_eq!(session.snapshot().editing_text, "zui");

    // 取消后切输入框（宿主调用 `reset_context`），短期拒绝记录必须清零，不能污染下一个输入框的滑行。
    assert!(session.command(Command::Cancel).handled);
    session.reset_context();
    assert!(session.glide(&kb, &pts).handled);
    assert_eq!(
        session.snapshot().editing_text,
        "zui",
        "reset_context must clear rejected glide readings"
    );
}

#[test]
fn tap_after_glide_separates_syllable_and_single_backspace_restores_glide() {
    let fixture = Fixture::new(
        "CREATE TABLE tbl_1_j(key TEXT, jp TEXT, value TEXT, weight INTEGER);\
         INSERT INTO tbl_1_j VALUES('ju','j','居',500000),('jue','j','绝',900000);\
         CREATE TABLE tbl_1_e(key TEXT, jp TEXT, value TEXT, weight INTEGER);\
         INSERT INTO tbl_1_e VALUES('e','e','鹅',400000);\
         CREATE TABLE tbl_2_j(key TEXT, jp TEXT, value TEXT, weight INTEGER);\
         INSERT INTO tbl_2_j VALUES('ju''e','je','巨额',600000);",
    )
    .with_english("INSERT INTO english_words VALUES('work','work',5000),('works','works',4000);");
    let kb = keyboard();

    // 1. 26 键全拼滑行 `ju` 后点按 `e`：自动插入 `'` 切为 `ju'e`（出「巨额」，不并入 `jue`「绝」），单次退格一并清掉自动插入的 `'`。
    let mut session = fixture.session();
    assert!(session.glide(&kb, &stroke("ju", 0.0, &[])).handled);
    assert_eq!(session.snapshot().editing_text, "ju");
    assert!(session.character(b'e', false).handled);
    assert_eq!(session.snapshot().editing_text, "ju'e");
    assert_eq!(words(&session).first().map(String::as_str), Some("巨额"));
    assert!(session.command(Command::Backspace).handled);
    assert_eq!(session.snapshot().editing_text, "ju");
    assert_eq!(words(&session).first().map(String::as_str), Some("居"));

    // 2. 同笔中英混滑：中文滑行 `ju` 后点按 `e` 同样切为 `ju'e`；英文滑行 `work` 后点按 `s` 保持 `works` 不误插 `'`。
    let mut bi_session = fixture.session();
    assert!(bi_session.bilingual_glide(&kb, &stroke("ju", 0.0, &[])).handled);
    assert!(bi_session.character(b'e', false).handled);
    assert_eq!(bi_session.input.editing_text(), "ju'e");
    assert!(bi_session.command(Command::Backspace).handled);
    assert_eq!(bi_session.input.editing_text(), "ju");
    bi_session.command(Command::Cancel);

    assert!(bi_session.bilingual_glide(&kb, &stroke("work", 0.0, &[])).handled);
    assert!(bi_session.character(b's', false).handled);
    assert_eq!(bi_session.input.editing_text(), "works");

    // 3. 双拼模式：2 字母滑行后第 3 键为直接辅码，不插入 `'`。
    let mut sp_session = fixture.session_with(|options| {
        options.scheme = SchemeType::Shuangpin;
        options.shuangpin_profile = ShuangpinProfileKind::Xiaohe;
    });
    assert!(sp_session.glide(&kb, &stroke("ju", 0.0, &[])).handled);
    assert!(sp_session.character(b'e', false).handled);
    assert!(!sp_session.snapshot().editing_text.contains('\''));
}

#[test]
fn quanpin_multi_stroke_two_to_six_step_back_verifies_state_and_learning_disabled_isolation() {
    let fixture = Fixture::new(
        "CREATE TABLE tbl_1_w(key TEXT, jp TEXT, value TEXT, weight INTEGER);\
         INSERT INTO tbl_1_w VALUES('wo','w','我',90000);\
         CREATE TABLE tbl_1_m(key TEXT, jp TEXT, value TEXT, weight INTEGER);\
         INSERT INTO tbl_1_m VALUES('men','m','们',50000);\
         CREATE TABLE tbl_1_j(key TEXT, jp TEXT, value TEXT, weight INTEGER);\
         INSERT INTO tbl_1_j VALUES('jin','j','今',60000);\
         CREATE TABLE tbl_1_t(key TEXT, jp TEXT, value TEXT, weight INTEGER);\
         INSERT INTO tbl_1_t VALUES('tian','t','天',70000);\
         CREATE TABLE tbl_1_q(key TEXT, jp TEXT, value TEXT, weight INTEGER);\
         INSERT INTO tbl_1_q VALUES('qu','q','去',80000);\
         CREATE TABLE tbl_1_k(key TEXT, jp TEXT, value TEXT, weight INTEGER);\
         INSERT INTO tbl_1_k VALUES('kan','k','看',40000);\
         CREATE TABLE tbl_2_w(key TEXT, jp TEXT, value TEXT, weight INTEGER);\
         INSERT INTO tbl_2_w VALUES('wo''men','wm','我们',500000);\
         CREATE TABLE tbl_2_j(key TEXT, jp TEXT, value TEXT, weight INTEGER);\
         INSERT INTO tbl_2_j VALUES('jin''tian','jt','今天',600000);",
    );
    let kb = keyboard();
    let mut session = fixture.session_with(|options| {
        options.learning = false;
    });
    let mut snapshots = Vec::new();
    for syl in ["wo", "men", "jin", "tian", "qu", "kan"] {
        assert!(session.glide(&kb, &stroke(syl, 0.0, &[])).handled);
        let snap = session.snapshot();
        snapshots.push((
            snap.editing_text.clone(),
            snap.preedit.clone(),
            words(&session),
        ));
    }

    for i in (0..5).rev() {
        let popped = session
            .pop_last_glide_stroke()
            .expect("连续 2-6 笔滑行应可逐笔退回");
        assert!(popped.handled);
        assert_eq!(session.snapshot().editing_text, snapshots[i].0);
        assert_eq!(session.snapshot().preedit, snapshots[i].1);
        assert_eq!(
            session.input.caret_position(),
            session.input.editing_text_len()
        );
        assert!(session.input.lattice_matches_active_tail());
        assert!(!words(&session).is_empty());
        assert!(!session.input.glide_calibrator.is_dirty());
        assert_eq!(
            session
                .input
                .glide_calibrator
                .adaptive_lm_scale_for_posture(crate::pinyin::glide::GlidePosture::Portrait),
            1.0
        );
    }

    let last_pop = session
        .pop_last_glide_stroke()
        .expect("最后一笔退回后应清空组字");
    assert!(last_pop.handled);
    assert!(!session.input.has_composition());
    assert!(!session.input.glide_calibrator.is_dirty());
}

#[test]
fn quanpin_glide_undo_last_learning_reverts_calibration_evicted_words_context_and_disk_restart() {
    let fixture = Fixture::new(
        "CREATE TABLE tbl_2_z(key TEXT, jp TEXT, value TEXT, weight INTEGER);\
         INSERT INTO tbl_2_z VALUES('zhe''bu','zb','这不',900000);\
         CREATE TABLE tbl_2_n(key TEXT, jp TEXT, value TEXT, weight INTEGER);\
         INSERT INTO tbl_2_n VALUES('ni''hao','nh','你好',800000);\
         CREATE TABLE tbl_2_r(key TEXT, jp TEXT, value TEXT, weight INTEGER);\
         INSERT INTO tbl_2_r VALUES('ri''li','rl','日历',30000),('rui''li','rl','瑞丽',25000);",
    );
    let kb = keyboard();
    let shifted_nihao = || {
        let mut pts = stroke("nihao", 0.0, &[]);
        for p in &mut pts {
            p.x += kb.key_width * 0.25;
        }
        pts
    };

    let (before_obs, before_bonus, before_ctx);
    {
        let mut session = fixture.session_with(|options| {
            options.learning = true;
            options.personal_context = true;
        });
        // 先确认 3 次累积基线并停留在下次即触发落盘的状态。
        for _ in 0..3 {
            assert!(session.glide(&kb, &shifted_nihao()).handled);
            assert_eq!(session.select(0).commit.as_deref(), Some("你好"));
        }
        session.input.glide_calibrator.save(&fixture.paths().user("glide_calibration.json"));
        before_obs = session.input.glide_calibrator.total_observations();
        before_bonus = session.input.glide_calibrator.word_bonus("zhe'bu");
        before_ctx = session.input.personal_context.model().word_count("这不");

        // 第 4 次确认 `这不`，触发落盘；先传错词不消耗，再传对词完整回滚。
        assert!(session.glide(&kb, &stroke("zhebu", 0.0, &[])).handled);
        assert_eq!(session.select(0).commit.as_deref(), Some("这不"));
        assert!(!session.undo_last_learning("你好"));
        assert!(session.input.glide_calibrator.word_bonus("zhe'bu") > before_bonus);
        assert!(session.undo_last_learning("这不"));
        assert!(!session.undo_last_learning("这不"));
        assert_eq!(session.input.glide_calibrator.total_observations(), before_obs);
        assert_eq!(session.input.glide_calibrator.word_bonus("zhe'bu"), before_bonus);
        assert_eq!(
            session.input.personal_context.model().word_count("这不"),
            before_ctx,
            "内存中个人上下文计数应在 undo_last_learning 后立即回滚"
        );
        assert!(
            session
                .input
                .rejected_glide_readings
                .as_deref()
                .is_some_and(|r| r.iter().any(|x| x == "zhebu")),
            "撤销上屏滑行后应把被拒读音写入短期避重列表"
        );
    }

    // 释放全局 store 后模拟进程重启重建会话：核对磁盘恢复的校准文件与个人上下文均已彻底回滚。
    crate::user_dictionary::ngram_store::release_all();
    let restarted = fixture.session_with(|options| {
        options.learning = true;
        options.personal_context = true;
    });
    assert_eq!(
        restarted.input.glide_calibrator.total_observations(),
        before_obs
    );
    assert_eq!(
        restarted.input.glide_calibrator.word_bonus("zhe'bu"),
        before_bonus
    );
    assert_eq!(
        restarted.input.personal_context.model().word_count("这不"),
        before_ctx
    );
}

#[test]
fn external_glide_fallback_takes_over_builtin_at_most_once_and_preserves_composition() {
    let fixture = Fixture::new(
        "CREATE TABLE tbl_1_x(key TEXT, jp TEXT, value TEXT, weight INTEGER);\
         INSERT INTO tbl_1_x VALUES('xi','x','西',50000);\
         CREATE TABLE tbl_1_a(key TEXT, jp TEXT, value TEXT, weight INTEGER);\
         INSERT INTO tbl_1_a VALUES('an','a','安',40000);\
         CREATE TABLE tbl_2_x(key TEXT, jp TEXT, value TEXT, weight INTEGER);\
         INSERT INTO tbl_2_x VALUES('xi''an','xa','西安',500000);",
    );
    let kb = keyboard();
    let an_pts = stroke("an", 0.0, &[]);

    // 1. 已有前缀 `xi` 时传入全无词典命中的外部读音（`vvv`/`iii` 非有效拼音声母），内置几何路径单次接管并保留既有组字生成 `xi'an` 与「西安」。
    let mut fallback_session = fixture.session();
    type_text(&mut fallback_session, "xi");
    let res_fallback = fallback_session.glide_with_readings_and_scores(
        &kb,
        &an_pts,
        &["vvv".to_owned(), "iii".to_owned()],
        &[0.0, -1.0],
    );
    assert!(res_fallback.handled);
    assert_eq!(fallback_session.snapshot().editing_text, "xi'an");
    assert_eq!(words(&fallback_session), {
        let mut builtin_session = fixture.session();
        type_text(&mut builtin_session, "xi");
        assert!(builtin_session.glide(&kb, &an_pts).handled);
        assert_eq!(builtin_session.snapshot().editing_text, "xi'an");
        words(&builtin_session)
    });

    // 2. 中英混滑传入全无词典命中的外部读音，同样保留既有组字且与纯内置路径一致。
    let mut bi_fallback = fixture.session();
    type_text(&mut bi_fallback, "xi");
    assert!(
        bi_fallback
            .bilingual_glide_with_readings_and_scores(
                &kb,
                &an_pts,
                &["vvv".to_owned()],
                &[0.0],
            )
            .handled
    );
    assert_eq!(bi_fallback.snapshot().editing_text, "xi'an");
    assert_eq!(words(&bi_fallback).first().map(String::as_str), Some("西安"));
}

#[test]
fn glide_partial_prefix_selection_keeps_remaining_syllables_and_creates_phrase() {
    let fixture = Fixture::new(
        "CREATE TABLE tbl_1_p(key TEXT, jp TEXT, value TEXT, weight INTEGER);\
         INSERT INTO tbl_1_p VALUES('pin','p','拼',50000);\
         CREATE TABLE tbl_1_y(key TEXT, jp TEXT, value TEXT, weight INTEGER);\
         INSERT INTO tbl_1_y VALUES('yin','y','音',60000),('yin','y','因',40000);\
         CREATE TABLE tbl_2_p(key TEXT, jp TEXT, value TEXT, weight INTEGER);\
         INSERT INTO tbl_2_p VALUES('ping''yin','py','评音',30000);",
    );
    let kb = keyboard();
    let mut session = fixture.session_with(|options| {
        options.learning = true;
        options.personal_context = true;
    });

    // 1. 单笔滑行 `pinyin` 触发次优 `ping'yin` 进入 `glide_candidates`，但词库不含整词「拼音」，尾部追加前缀字「拼」。
    assert!(session.glide(&kb, &stroke("pinyin", 0.0, &[])).handled);
    assert!(session.input.glide_candidates.is_some());
    let list = words(&session);
    let pin_idx = list
        .iter()
        .position(|w| w == "拼")
        .unwrap_or_else(|| panic!("expected partial prefix 拼 in {list:?}"));
    assert!(
        !session.snapshot().candidate_answers_key[pin_idx],
        "partial prefix candidate 拼 must not claim full coverage of pinyin"
    );

    // 2. 选中前缀字「拼」：上屏「拼」，剩余 `yin` 保留在组字中并刷新候选，且不触发整笔校准。
    let first_commit = session.select(pin_idx);
    assert_eq!(first_commit.commit.as_deref(), Some("拼"));
    assert!(session.input.has_composition());
    assert!(session.input.glide_candidates.is_none());
    assert_eq!(session.snapshot().editing_text, "yin");
    assert_eq!(session.input.glide_calibrator.total_observations(), 0);
    let remaining_list = words(&session);
    assert!(
        remaining_list.contains(&"音".to_owned()),
        "expected 音 in remaining candidates: {remaining_list:?}"
    );

    // 3. 接着选中「音」：结束组字，并完成联词造词（后续再次滑行 `pinyin` 可直接出「拼音」）。
    let yin_idx = remaining_list
        .iter()
        .position(|w| w == "音")
        .expect("音 in remaining candidates");
    let second_commit = session.select(yin_idx);
    assert_eq!(second_commit.commit.as_deref(), Some("音"));
    assert!(!session.input.has_composition());

    assert!(session.glide(&kb, &stroke("pinyin", 0.0, &[])).handled);
    assert!(
        words(&session).contains(&"拼音".to_owned()),
        "expected learned phrase 拼音 in {:?}",
        words(&session)
    );
}

#[test]
fn glide_partial_prefix_finish_commits_remaining_syllables_without_looping() {
    let fixture = Fixture::new(
        "CREATE TABLE tbl_1_p(key TEXT, jp TEXT, value TEXT, weight INTEGER);\
         INSERT INTO tbl_1_p VALUES('pin','p','拼',50000);\
         CREATE TABLE tbl_1_y(key TEXT, jp TEXT, value TEXT, weight INTEGER);\
         INSERT INTO tbl_1_y VALUES('yin','y','音',60000);\
         CREATE TABLE tbl_2_p(key TEXT, jp TEXT, value TEXT, weight INTEGER);\
         INSERT INTO tbl_2_p VALUES('ping''yin','py','评音',30000);",
    );
    let kb = keyboard();
    let mut session = fixture.session();

    assert!(session.glide(&kb, &stroke("pinyin", 0.0, &[])).handled);
    assert!(session.input.glide_candidates.is_some());
    let pin_idx = words(&session)
        .iter()
        .position(|w| w == "拼")
        .expect("partial prefix 拼");

    // 选中前缀索引触发 finish：应先提交「拼」，再继续把剩余 `yin` 上屏为「音」，不死循环也不丢字。
    let finished = session.finish(pin_idx);
    assert!(finished.handled);
    assert_eq!(finished.commit.as_deref(), Some("拼音"));
    assert!(!session.input.has_composition());
}

#[test]
fn glide_short_secondary_complete_reading_finishes_composition_without_leaving_tail() {
    let fixture = Fixture::new(
        "CREATE TABLE tbl_1_p(key TEXT, jp TEXT, value TEXT, weight INTEGER);\
         INSERT INTO tbl_1_p VALUES('ping','p','平',50000),('pin','p','拼',45000);",
    );
    let kb = keyboard();
    let mut session = fixture.session();

    // 主读音为 `ping`（「平」），次优完整读音为 `pin`（「拼」），落在 `glide_complete_range` 内。
    assert!(
        session
            .glide_with_readings_and_scores(
                &kb,
                &stroke("ping", 0.0, &[]),
                &["ping".to_owned(), "pin".to_owned()],
                &[0.0, -0.5],
            )
            .handled
    );
    assert!(session.input.glide_candidates.is_some());
    let list = words(&session);
    let pin_idx = list
        .iter()
        .position(|w| w == "拼")
        .unwrap_or_else(|| panic!("expected secondary complete candidate 拼 in {list:?}"));
    assert!(
        session.snapshot().candidate_answers_key[pin_idx],
        "secondary complete candidate 拼 must answer the whole stroke"
    );

    let committed = session.select(pin_idx);
    assert_eq!(committed.commit.as_deref(), Some("拼"));
    assert!(
        !session.input.has_composition(),
        "selecting secondary complete reading pin must not leave trailing 'g' in preedit"
    );
}
