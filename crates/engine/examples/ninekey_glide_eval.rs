//! 九键滑行输入综合离线评测：在出货词库、`msime-glide.bin` 与键盘神经模型上量测：
//! 1. 48 词 × 4 档（中心、偏心、切角、切角+偏心）单笔准确率与 commit/preview 延迟；
//! 2. 20 组 3–4 字长词（中心与切角）召回与延迟；
//! 3. 24 组带前文语境的高歧义同路径成对消歧（验证 Bigram + `.gram` + 神经 LM）；
//! 4. 16 组 2–5 笔连续滑行跨笔合词与整句回溯；
//! 5. 10 组模糊音九键滑行专项；
//! 6. 48 组 2–6 键高频单字滑行防双字劫持与单字召回率。
//!
//! 用法：
//! `cargo run --release -p msime-engine --example ninekey_glide_eval -- target/ios/EngineResources`

use std::time::Instant;

use msime_engine::host::{prepare_options, Command, Session};
use msime_engine::{fuzzy_rule, GlideKeyboard, GlidePoint};

const KEYPAD: [u8; 26] = [
    b'2', b'2', b'2', b'3', b'3', b'3', b'4', b'4', b'4', b'5', b'5', b'5', b'6', b'6', b'6',
    b'7', b'7', b'7', b'7', b'8', b'8', b'8', b'9', b'9', b'9', b'9',
];

const DIGIT_REP_INDICES: [usize; 8] = [0, 3, 6, 9, 12, 15, 19, 22];

/// 48 词经典高频日常单笔词（去除纯单键 `baba = 2222`）。
const DAILY_WORDS: &[(&str, &str)] = &[
    ("ni'hao", "你好"),
    ("wo'men", "我们"),
    ("shen'me", "什么"),
    ("shi'jian", "时间"),
    ("jin'tian", "今天"),
    ("ming'tian", "明天"),
    ("xie'xie", "谢谢"),
    ("mei'you", "没有"),
    ("zhi'dao", "知道"),
    ("ke'yi", "可以"),
    ("xi'huan", "喜欢"),
    ("peng'you", "朋友"),
    ("dian'hua", "电话"),
    ("di'zhi", "地址"),
    ("yi'yuan", "医院"),
    ("lao'shi", "老师"),
    ("cao'mei", "草莓"),
    ("bao'zi", "包子"),
    ("xiang'jiao", "香蕉"),
    ("mi'fan", "米饭"),
    ("ji'dan", "鸡蛋"),
    ("shang'dian", "商店"),
    ("chao'shi", "超市"),
    ("wai'mai", "外卖"),
    ("kuai'di", "快递"),
    ("nai'cha", "奶茶"),
    ("wei'xin", "微信"),
    ("dian'ying", "电影"),
    ("shui'guo", "水果"),
    ("mi'ma", "密码"),
    ("shi'pin", "视频"),
    ("zi'ji", "自己"),
    ("yi'qi", "一起"),
    ("shao'deng", "稍等"),
    ("zhuan'zhang", "转账"),
    ("hua'xing", "滑行"),
    ("er'shou", "二手"),
    ("zhao'shang", "招商"),
    ("ping'jia", "评价"),
    ("pin'yin", "拼音"),
    ("dao'mei", "倒霉"),
    ("xi'zhuang", "西装"),
    ("jie'jie", "姐姐"),
    ("ye'ye", "爷爷"),
    ("ma'ma", "妈妈"),
    ("ge'ge", "哥哥"),
    ("di'di", "弟弟"),
    ("mei'mei", "妹妹"),
];

/// 20 组 3–4 字长词与难点词。
const LONG_WORDS: &[(&str, &str)] = &[
    ("zhao'shang'yin'hang", "招商银行"),
    ("a'li'ba'ba", "阿里巴巴"),
    ("gu'ge'you'xiang", "谷歌邮箱"),
    ("zhang'jing'yi", "张婧仪"),
    ("bu'hao'yi'si", "不好意思"),
    ("mei'guan'xi", "没关系"),
    ("shen'ti'jian'kang", "身体健康"),
    ("ren'gong'zhi'neng", "人工智能"),
    ("xie'xie'da'jia", "谢谢大家"),
    ("ming'tian'jian", "明天见"),
    ("zao'shang'hao", "早上好"),
    ("wan'shang'hao", "晚上好"),
    ("shi'pin'tong'hua", "视频通话"),
    ("kuai'di'dan'hao", "快递单号"),
    ("wei'xin'zhi'fu", "微信支付"),
    ("zhi'fu'bao", "支付宝"),
    ("bei'jing'da'xue", "北京大学"),
    ("shang'hai'shi", "上海市"),
    ("dian'zi'you'jian", "电子邮件"),
    ("shou'ji'hao'ma", "手机号码"),
];

/// 24 组带自然前文语境的高歧义同路径成对消歧测试：`(前文, 目标读音, 期望目标词)`。
const CONTEXT_PAIRS: &[(&str, &str, &str)] = &[
    ("把你的收货", "di'zhi", "地址"),
    ("这次比赛拿了", "di'yi", "第一"),
    ("身体不舒服去", "yi'yuan", "医院"),
    ("节约水电和自然", "zi'yuan", "资源"),
    ("这是我的语文", "lao'shi", "老师"),
    ("你怎么最近", "lao'shi", "老是"),
    ("下午买了新鲜的", "cao'mei", "草莓"),
    ("至少给自己留个", "bao'di", "保底"),
    ("周末一起去逛", "chao'shi", "超市"),
    ("大家纷纷赞同并", "biao'shi", "表示"),
    ("去楼下便利", "shang'dian", "商店"),
    ("会议上反复", "qiang'diao", "强调"),
    ("网上买了一台", "er'shou", "二手"),
    ("记得早些年", "de'shi'hou", "的时候"),
    ("去银行办张", "zhao'shang", "招商"),
    ("今天课程改在", "xian'shang", "线上"),
    ("早餐买了两个", "bao'zi", "包子"),
    ("水果摊买了一串", "xiang'jiao", "香蕉"),
    ("请大家稍微", "shao'deng", "稍等"),
    ("用手机扫描并", "zhuan'zhang", "转账"),
    ("九键也支持", "hua'xing", "滑行"),
    ("非常热烈地", "huan'ying", "欢迎"),
    ("昨天发生了一件", "shi'qing", "事情"),
    ("抓紧现在的宝贵", "shi'jian", "时间"),
];

/// 16 组 2–5 笔连续滑行：`(前文, 每笔读音序列, 期望完整汉字词/句)`。
const MULTI_STROKE_CASES: &[(&str, &[&str], &str)] = &[
    ("", &["cao", "mei"], "草莓"),
    ("", &["dao", "mei"], "倒霉"),
    ("", &["zhao", "shang"], "招商"),
    ("", &["pin", "yin"], "拼音"),
    ("", &["ni", "hao"], "你好"),
    ("", &["wo", "men"], "我们"),
    ("", &["bu", "hao", "yi'si"], "不好意思"),
    ("", &["mei", "you", "guan'xi"], "没有关系"),
    ("", &["ming'tian", "qu", "yi'yuan"], "明天去医院"),
    ("", &["wo", "xiang", "chi", "cao'mei"], "我想吃草莓"),
    ("", &["jin'tian", "tian'qi", "hen", "hao"], "今天天气很好"),
    ("", &["gei", "wo", "fa", "di'zhi"], "给我发地址"),
    ("", &["zhao", "wo'men", "lao'shi"], "找我们老师"),
    ("", &["qu", "chao'shi", "mai", "shui'guo"], "去超市买水果"),
    ("", &["dian", "yi'fen", "wai'mai"], "点一份外卖"),
    ("", &["qu", "lou'xia", "qu", "kuai'di"], "去楼下取快递"),
];

/// 10 组模糊音九键滑行测试：`(模糊音规则掩码, 实际滑行读音, 期望在 Top-3 内召回的词)`。
const FUZZY_CASES: &[(u32, &str, &str)] = &[
    (fuzzy_rule::Z_ZH, "zao'shang", "招商"),
    (fuzzy_rule::Z_ZH, "zi'dao", "知道"),
    (fuzzy_rule::C_CH | fuzzy_rule::S_SH, "cao'si", "超市"),
    (fuzzy_rule::S_SH, "si'jian", "时间"),
    (fuzzy_rule::S_SH, "sen'me", "什么"),
    (fuzzy_rule::N_L, "li'hao", "你好"),
    (fuzzy_rule::AN_ANG, "shan'dian", "商店"),
    (fuzzy_rule::IN_ING, "min'tian", "明天"),
    (fuzzy_rule::EN_ENG, "pen'you", "朋友"),
    (fuzzy_rule::F_H, "mi'han", "米饭"),
];

/// 48 组覆盖 2–6 键全折叠键长的日常高频单字滑行基准：`(单音节读音, 代表高频单字)`。
/// 同时统计：Top1 是否保持单字（未被双/多字词劫持），以及目标单字进入 Top1/Top5 的召回率。
const SINGLE_CHAR_CASES: &[(&str, &str)] = &[
    // 2–3 键高频单字
    ("hao", "好"),
    ("shi", "是"),
    ("zai", "在"),
    ("wo", "我"),
    ("jiu", "就"),
    ("dui", "对"),
    ("you", "有"),
    ("dan", "但"),
    ("ni", "你"),
    ("ta", "他"),
    ("ren", "人"),
    ("cong", "从"),
    ("deng", "等"),
    ("dou", "都"),
    ("qu", "去"),
    ("hui", "会"),
    ("zhe", "这"),
    ("dao", "到"),
    ("lai", "来"),
    ("bei", "被"),
    ("hou", "后"),
    ("yong", "用"),
    ("kan", "看"),
    ("hen", "很"),
    // 4–6 键单字（最易与同折叠路径双字词碰撞）
    ("zhong", "中"),
    ("nian", "年"),
    ("shang", "上"),
    ("shuo", "说"),
    ("neng", "能"),
    ("jiang", "将"),
    ("rang", "让"),
    ("dian", "点"),
    ("xiang", "想"),
    ("xiao", "小"),
    ("qian", "前"),
    ("yuan", "原"),
    ("tian", "天"),
    ("jian", "见"),
    ("zhen", "真"),
    ("shen", "深"),
    ("zheng", "正"),
    ("sheng", "生"),
    ("cheng", "成"),
    ("kuai", "快"),
    ("shui", "水"),
    ("huan", "换"),
    ("zhuang", "装"),
    ("shuang", "双"),
];

fn nine_key_keyboard() -> GlideKeyboard {
    // 真实 iPhone 竖屏九键几何（80×49pt，横向间距 6pt，纵向间距 7pt）
    let key_width = 80.0;
    let key_height = 49.0;
    let col_x = [130.0f32, 216.0, 302.0];
    let row_y = [28.0f32, 84.0, 140.0];
    let digit_center = |digit: u8| -> (f32, f32) {
        match digit {
            b'2' => (col_x[1], row_y[0]),
            b'3' => (col_x[2], row_y[0]),
            b'4' => (col_x[0], row_y[1]),
            b'5' => (col_x[1], row_y[1]),
            b'6' => (col_x[2], row_y[1]),
            b'7' => (col_x[0], row_y[2]),
            b'8' => (col_x[1], row_y[2]),
            b'9' => (col_x[2], row_y[2]),
            _ => (0.0, 0.0),
        }
    };
    let mut centers = [(0.0f32, 0.0f32); 26];
    for (i, &d) in KEYPAD.iter().enumerate() {
        centers[i] = digit_center(d);
    }
    GlideKeyboard {
        centers,
        key_width,
        key_height,
        semicolon: None,
        landscape: false,
        posture: msime_engine::GlidePosture::Portrait,
    }
}

fn reading_to_collapsed_digits(reading: &str) -> Vec<u8> {
    let mut out = Vec::new();
    for b in reading.bytes() {
        if !b.is_ascii_lowercase() {
            continue;
        }
        let d = KEYPAD[usize::from(b - b'a')];
        if out.last() != Some(&d) {
            out.push(d);
        }
    }
    out
}

#[derive(Clone, Copy)]
enum StrokeStyle {
    Center,
    Offset,
    Cut,
    CutOffset,
}

/// 生成符合人手物理特征的合成九键滑行轨迹（支持中心、拇指系统偏移、圆角切弯及复合失真）。
fn synth_stroke(kb: &GlideKeyboard, reading: &str, style: StrokeStyle) -> Vec<GlidePoint> {
    let digits = reading_to_collapsed_digits(reading);
    if digits.len() < 2 {
        return Vec::new();
    }
    let mut knots: Vec<(f32, f32)> = digits
        .iter()
        .map(|&d| kb.centers[DIGIT_REP_INDICES[usize::from(d - b'2')]])
        .collect();

    // 切角：内节点向相邻弦中点收缩 24%（模拟真实快滑圆角切弯）
    if matches!(style, StrokeStyle::Cut | StrokeStyle::CutOffset) && knots.len() >= 3 {
        let orig = knots.clone();
        for i in 1..(orig.len() - 1) {
            let prev = orig[i - 1];
            let next = orig[i + 1];
            // 180° 折返不截断，只轻度收缩 12%
            let is_rev = (prev.0 - next.0).abs() < 1.0 && (prev.1 - next.1).abs() < 1.0;
            let t = if is_rev { 0.12 } else { 0.24 };
            let mid_x = (prev.0 + next.0) * 0.5;
            let mid_y = (prev.1 + next.1) * 0.5;
            knots[i] = (
                orig[i].0 * (1.0 - t) + mid_x * t,
                orig[i].1 * (1.0 - t) + mid_y * t,
            );
        }
    }

    // 偏心：模拟右手拇指系统性右偏 + 下偏（约 +14pt, +9pt）
    if matches!(style, StrokeStyle::Offset | StrokeStyle::CutOffset) {
        for p in &mut knots {
            p.0 += kb.key_width * 0.18;
            p.1 += kb.key_height * 0.18;
        }
    }

    let mut points = Vec::new();
    let mut time_ms = 0u32;
    let steps_per_seg = 8usize;
    for (seg_idx, pair) in knots.windows(2).enumerate() {
        for step in 0..=steps_per_seg {
            if seg_idx > 0 && step == 0 {
                continue;
            }
            let t = step as f32 / steps_per_seg as f32;
            points.push(GlidePoint {
                x: pair[0].0 + (pair[1].0 - pair[0].0) * t,
                y: pair[0].1 + (pair[1].1 - pair[0].1) * t,
                time_ms: Some(time_ms),
            });
            time_ms += 14;
        }
    }
    points
}

fn percentile(sorted: &[f64], q: f64) -> f64 {
    if sorted.is_empty() {
        return 0.0;
    }
    let idx = (((sorted.len() - 1) as f64) * q).round() as usize;
    sorted[idx.min(sorted.len() - 1)]
}

fn run_single_set(
    session: &mut Session,
    kb: &GlideKeyboard,
    label: &str,
    items: &[(&str, &str)],
    style: StrokeStyle,
    measure_preview: bool,
) -> (usize, usize, usize, Vec<f64>, Vec<f64>) {
    let mut top1 = 0usize;
    let mut top3 = 0usize;
    let mut top10 = 0usize;
    let mut commit_ms = Vec::new();
    let mut preview_ms = Vec::new();
    let mut misses = Vec::new();

    let diag_filter = std::env::var("NK_DIAG_FILTER").ok();
    for &(reading, expected) in items {
        let pts = synth_stroke(kb, reading, style);
        if pts.len() < 2 {
            continue;
        }
        let diag_this = diag_filter
            .as_deref()
            .is_some_and(|f| f.split(',').any(|tok| !tok.is_empty() && expected.contains(tok)));
        session.set_nine_key_glide_diagnose(diag_this);
        if diag_this {
            eprintln!("\n>>> [DIAG {label}] reading={reading} expected={expected}");
        }
        session.command(Command::Cancel).unwrap();
        session.reset_context();
        session.set_rescoring_context("");

        if measure_preview && pts.len() >= 6 {
            let mid = (pts.len() * 3) / 4;
            let t0 = Instant::now();
            let _ = session.preview_glide(kb, &pts[..mid], &[]);
            preview_ms.push(t0.elapsed().as_secs_f64() * 1000.0);
        }

        let t0 = Instant::now();
        let _ = session.glide(kb, &pts);
        commit_ms.push(t0.elapsed().as_secs_f64() * 1000.0);
        if diag_this {
            session.set_nine_key_glide_diagnose(false);
        }

        let snap = session.snapshot().unwrap();
        let pos = snap
            .candidates
            .iter()
            .position(|c| c == expected);
        match pos {
            Some(0) => {
                top1 += 1;
                top3 += 1;
                top10 += 1;
            }
            Some(i) if i < 3 => {
                top3 += 1;
                top10 += 1;
                misses.push(format!(
                    "{expected}(#{}, got={})",
                    i + 1,
                    snap.candidates.first().map_or("-", String::as_str)
                ));
            }
            Some(i) if i < 10 => {
                top10 += 1;
                misses.push(format!(
                    "{expected}(#{}, got={})",
                    i + 1,
                    snap.candidates.first().map_or("-", String::as_str)
                ));
            }
            _ => {
                misses.push(format!(
                    "{expected}(MISS, got={})",
                    snap.candidates.first().map_or("-", String::as_str)
                ));
            }
        }
    }
    session.command(Command::Cancel).unwrap();

    commit_ms.sort_by(f64::total_cmp);
    preview_ms.sort_by(f64::total_cmp);
    let n = items.len();
    println!(
        "{label:<18} Top1={top1:2}/{n:<2} ({:5.1}%)  Top3={top3:2}/{n:<2} ({:5.1}%)  Top10={top10:2}/{n:<2} ({:5.1}%)  commit p50={:5.2}ms p95={:5.2}ms{}",
        top1 as f64 * 100.0 / n as f64,
        top3 as f64 * 100.0 / n as f64,
        top10 as f64 * 100.0 / n as f64,
        percentile(&commit_ms, 0.50),
        percentile(&commit_ms, 0.95),
        if preview_ms.is_empty() {
            String::new()
        } else {
            format!(
                "  preview p50={:5.2}ms p95={:5.2}ms",
                percentile(&preview_ms, 0.50),
                percentile(&preview_ms, 0.95)
            )
        }
    );
    if std::env::var("VERBOSE").as_deref() == Ok("1") && !misses.is_empty() {
        println!("  misses: {}", misses.join(", "));
    }
    (top1, top3, top10, commit_ms, preview_ms)
}

fn main() -> Result<(), Box<dyn std::error::Error>> {
    let resources = std::env::args_os()
        .nth(1)
        .ok_or("usage: ninekey_glide_eval <EngineResources-dir>")?;
    let resources = std::fs::canonicalize(resources)?;
    let state = tempfile::tempdir()?;
    let mut options = prepare_options(
        resources.to_str().ok_or("non-UTF-8 resource path")?,
        state.path().join("user").to_str().unwrap(),
        state.path().join("cache").to_str().unwrap(),
        "nine-key-glide-eval",
    )?;
    options.helpcode_fallback_resources = Some(resources.to_str().ok_or("non-UTF-8 resource path")?.to_owned());
    options.sentence_association.word_lattice = true;
    options.sentence_association.neural_keyboard = true;
    options.learning = false;
    let mut session = Session::new(&options)?;
    session.set_nine_key_enabled(true)?;

    let kb = nine_key_keyboard();
    // 预热词库、mmap 与神经模型
    let warmup = synth_stroke(&kb, "ni'hao", StrokeStyle::Center);
    let _ = session.glide(&kb, &warmup);
    session.command(Command::Cancel)?;

    println!("=== 1. 48 词日常单笔 × 4 档（冷启动零学习）===");
    run_single_set(&mut session, &kb, "daily/center", DAILY_WORDS, StrokeStyle::Center, true);
    run_single_set(&mut session, &kb, "daily/offset", DAILY_WORDS, StrokeStyle::Offset, false);
    run_single_set(&mut session, &kb, "daily/cut", DAILY_WORDS, StrokeStyle::Cut, false);
    run_single_set(&mut session, &kb, "daily/cut_offset", DAILY_WORDS, StrokeStyle::CutOffset, false);

    println!("\n=== 2. 20 组 3–4 字长词（中心 / 切角）===");
    run_single_set(&mut session, &kb, "long/center", LONG_WORDS, StrokeStyle::Center, true);
    run_single_set(&mut session, &kb, "long/cut", LONG_WORDS, StrokeStyle::Cut, false);

    println!("\n=== 3. 24 组带前文高歧义同路径成对消歧 ===");
    let mut ctx_top1 = 0usize;
    let mut ctx_top3 = 0usize;
    let mut ctx_ms = Vec::new();
    let mut ctx_misses = Vec::new();
    let diag_filter = std::env::var("NK_DIAG_FILTER").ok();
    for &(ctx, reading, expected) in CONTEXT_PAIRS {
        let pts = synth_stroke(&kb, reading, StrokeStyle::Center);
        let diag_this = diag_filter
            .as_deref()
            .is_some_and(|f| f.split(',').any(|tok| !tok.is_empty() && expected.contains(tok)));
        session.set_nine_key_glide_diagnose(diag_this);
        if diag_this {
            eprintln!("\n>>> [DIAG context] ctx={ctx} reading={reading} expected={expected}");
        }
        session.command(Command::Cancel)?;
        session.reset_context();
        session.set_rescoring_context(ctx);
        let t0 = Instant::now();
        let _ = session.glide(&kb, &pts);
        ctx_ms.push(t0.elapsed().as_secs_f64() * 1000.0);
        if diag_this {
            session.set_nine_key_glide_diagnose(false);
        }
        let snap = session.snapshot()?;
        let pos = snap.candidates.iter().position(|c| c == expected);
        match pos {
            Some(0) => {
                ctx_top1 += 1;
                ctx_top3 += 1;
            }
            Some(i) if i < 3 => {
                ctx_top3 += 1;
                ctx_misses.push(format!(
                    "{ctx}+{expected}(#{}, got={})",
                    i + 1,
                    snap.candidates.first().map_or("-", String::as_str)
                ));
            }
            _ => {
                ctx_misses.push(format!(
                    "{ctx}+{expected}(MISS, got={})",
                    snap.candidates.first().map_or("-", String::as_str)
                ));
            }
        }
    }
    session.command(Command::Cancel)?;
    session.set_rescoring_context("");
    ctx_ms.sort_by(f64::total_cmp);
    println!(
        "context/24         Top1={ctx_top1:2}/24 ({:5.1}%)  Top3={ctx_top3:2}/24 ({:5.1}%)  commit p50={:5.2}ms p95={:5.2}ms",
        ctx_top1 as f64 * 100.0 / 24.0,
        ctx_top3 as f64 * 100.0 / 24.0,
        percentile(&ctx_ms, 0.50),
        percentile(&ctx_ms, 0.95)
    );
    if !ctx_misses.is_empty() {
        println!("  context misses: {}", ctx_misses.join(" | "));
    }

    println!("\n=== 4. 16 组 2–5 笔连续滑行跨笔合词与整句 ===");
    let mut multi_top1 = 0usize;
    let mut multi_top3 = 0usize;
    let mut multi_ms = Vec::new();
    let mut multi_misses = Vec::new();
    let diag_filter = std::env::var("NK_DIAG_FILTER").ok();
    for &(ctx, strokes, expected) in MULTI_STROKE_CASES {
        let diag_this = diag_filter
            .as_deref()
            .is_some_and(|f| f.split(',').any(|tok| !tok.is_empty() && expected.contains(tok)));
        session.set_nine_key_glide_diagnose(diag_this);
        if diag_this {
            eprintln!("\n>>> [DIAG multi] ctx={ctx} strokes={strokes:?} expected={expected}");
        }
        session.command(Command::Cancel)?;
        session.reset_context();
        session.set_rescoring_context(ctx);
        let mut last_ms = 0.0;
        for &stroke_r in strokes {
            let pts = synth_stroke(&kb, stroke_r, StrokeStyle::Center);
            let t0 = Instant::now();
            let _ = session.glide(&kb, &pts);
            last_ms = t0.elapsed().as_secs_f64() * 1000.0;
        }
        if diag_this {
            session.set_nine_key_glide_diagnose(false);
        }
        multi_ms.push(last_ms);
        let snap = session.snapshot()?;
        let pos = snap.candidates.iter().position(|c| c == expected);
        match pos {
            Some(0) => {
                multi_top1 += 1;
                multi_top3 += 1;
            }
            Some(i) if i < 3 => {
                multi_top3 += 1;
                multi_misses.push(format!(
                    "{expected}(#{}, got={})",
                    i + 1,
                    snap.candidates.first().map_or("-", String::as_str)
                ));
            }
            _ => {
                multi_misses.push(format!(
                    "{expected}(MISS, got={})",
                    snap.candidates.first().map_or("-", String::as_str)
                ));
            }
        }
    }
    session.command(Command::Cancel)?;
    multi_ms.sort_by(f64::total_cmp);
    println!(
        "multi-stroke/16    Top1={multi_top1:2}/16 ({:5.1}%)  Top3={multi_top3:2}/16 ({:5.1}%)  last-stroke p50={:5.2}ms p95={:5.2}ms",
        multi_top1 as f64 * 100.0 / 16.0,
        multi_top3 as f64 * 100.0 / 16.0,
        percentile(&multi_ms, 0.50),
        percentile(&multi_ms, 0.95)
    );
    if !multi_misses.is_empty() {
        println!("  multi misses: {}", multi_misses.join(" | "));
    }

    println!("\n=== 5. 10 组模糊音九键滑行专项 ===");
    let mut fuzzy_top1 = 0usize;
    let mut fuzzy_top3 = 0usize;
    let mut fuzzy_top10 = 0usize;
    let mut fuzzy_misses = Vec::new();
    for &(rules, reading, expected) in FUZZY_CASES {
        let mut f_opts = options.clone();
        f_opts.fuzzy_pinyin_rules = rules;
        let mut f_sess = Session::new(&f_opts)?;
        f_sess.set_nine_key_enabled(true)?;
        let pts = synth_stroke(&kb, reading, StrokeStyle::Center);
        let _ = f_sess.glide(&kb, &pts);
        let snap = f_sess.snapshot()?;
        let pos = snap.candidates.iter().position(|c| c == expected);
        match pos {
            Some(0) => {
                fuzzy_top1 += 1;
                fuzzy_top3 += 1;
                fuzzy_top10 += 1;
            }
            Some(i) if i < 3 => {
                fuzzy_top3 += 1;
                fuzzy_top10 += 1;
            }
            Some(i) if i < 10 => {
                fuzzy_top10 += 1;
                fuzzy_misses.push(format!("{reading}->{expected}(#{})", i + 1));
            }
            _ => {
                fuzzy_misses.push(format!(
                    "{reading}->{expected}(MISS, got={})",
                    snap.candidates.first().map_or("-", String::as_str)
                ));
            }
        }
    }
    println!(
        "fuzzy/10           Top1={fuzzy_top1:2}/10 ({:5.1}%)  Top3={fuzzy_top3:2}/10 ({:5.1}%)  Top10={fuzzy_top10:2}/10 ({:5.1}%)",
        fuzzy_top1 as f64 * 100.0 / 10.0,
        fuzzy_top3 as f64 * 100.0 / 10.0,
        fuzzy_top10 as f64 * 100.0 / 10.0
    );
    if !fuzzy_misses.is_empty() {
        println!("  fuzzy misses: {}", fuzzy_misses.join(" | "));
    }

    println!("\n=== 6. 48 组 2–6 键日常高频单字滑行防双字劫持 ===");
    for (label, style) in [
        ("single/center", StrokeStyle::Center),
        ("single/offset", StrokeStyle::Offset),
        ("single/cut", StrokeStyle::Cut),
        ("single/cut_offset", StrokeStyle::CutOffset),
    ] {
        let mut single_lead = 0usize;
        let mut exact_top1 = 0usize;
        let mut exact_top5 = 0usize;
        let mut hijacks = Vec::new();
        for &(reading, expected) in SINGLE_CHAR_CASES {
            let pts = synth_stroke(&kb, reading, style);
            if pts.len() < 2 {
                continue;
            }
            session.command(Command::Cancel)?;
            session.reset_context();
            session.set_rescoring_context("");
            let _ = session.glide(&kb, &pts);
            let snap = session.snapshot()?;
            let top = snap.candidates.first().map_or("", String::as_str);
            let top_is_single = top.chars().count() == 1;
            if top_is_single {
                single_lead += 1;
            } else {
                let clen = reading_to_collapsed_digits(reading).len();
                hijacks.push(format!("{reading}/{expected}[{clen}k]->{top}"));
            }
            if let Some(pos) = snap.candidates.iter().position(|c| c == expected) {
                if pos == 0 {
                    exact_top1 += 1;
                }
                if pos < 5 {
                    exact_top5 += 1;
                }
            }
        }
        session.command(Command::Cancel)?;
        let n = SINGLE_CHAR_CASES.len();
        println!(
            "{label:<18} SingleTop1={single_lead:2}/{n:<2} ({:5.1}%)  CharTop1={exact_top1:2}/{n:<2} ({:5.1}%)  CharTop5={exact_top5:2}/{n:<2} ({:5.1}%)",
            single_lead as f64 * 100.0 / n as f64,
            exact_top1 as f64 * 100.0 / n as f64,
            exact_top5 as f64 * 100.0 / n as f64,
        );
        if std::env::var("VERBOSE").as_deref() == Ok("1") && !hijacks.is_empty() {
            println!("  hijacked by 2+char: {}", hijacks.join(", "));
        }
    }

    println!("\n=== 7. 九键纯英与中文九键中英混滑（含真实偏移/切角与真机默认参数） ===");
    const ENGLISH_CASES: &[&str] = &[
        "hello", "world", "apple", "thanks", "sorry", "good",
        "coffee", "google", "iphone", "email", "python", "github",
        "ok", "yes", "love", "time", "work", "test", "nice", "home",
    ];
    let mut en_opts = options.clone();
    en_opts.mixed_english = true;
    en_opts.mixed_candidates = true;
    let mut en_sess = Session::new(&en_opts)?;
    en_sess.set_nine_key_enabled(true)?;
    en_sess.set_dedicated_english(true)?;
    for (style_label, style) in [
        ("center", StrokeStyle::Center),
        ("offset", StrokeStyle::Offset),
        ("cut", StrokeStyle::Cut),
        ("cut_offset", StrokeStyle::CutOffset),
    ] {
        let mut ded_top1 = 0usize;
        let mut ded_top3 = 0usize;
        let mut ded_ms = Vec::new();
        let mut ded_misses = Vec::new();
        for &word in ENGLISH_CASES {
            en_sess.command(Command::Cancel)?;
            let pts = synth_stroke(&kb, word, style);
            let t0 = Instant::now();
            let _ = en_sess.glide(&kb, &pts);
            ded_ms.push(t0.elapsed().as_secs_f64() * 1000.0);
            let snap = en_sess.snapshot()?;
            let pos = snap
                .candidates
                .iter()
                .position(|c| c.eq_ignore_ascii_case(word));
            match pos {
                Some(0) => {
                    ded_top1 += 1;
                    ded_top3 += 1;
                }
                Some(i) if i < 3 => {
                    ded_top3 += 1;
                    ded_misses.push(format!(
                        "{word}(#{}, got={})",
                        i + 1,
                        snap.candidates.first().map_or("-", String::as_str)
                    ));
                }
                _ => {
                    ded_misses.push(format!(
                        "{word}(MISS, got={})",
                        snap.candidates.first().map_or("-", String::as_str)
                    ));
                }
            }
        }
        ded_ms.sort_by(f64::total_cmp);
        let n = ENGLISH_CASES.len();
        println!(
            "en-ded/{style_label:<10}  Top1={ded_top1:2}/{n} ({:5.1}%)  Top3={ded_top3:2}/{n} ({:5.1}%)  p50={:5.2}ms",
            ded_top1 as f64 * 100.0 / n as f64,
            ded_top3 as f64 * 100.0 / n as f64,
            percentile(&ded_ms, 0.50),
        );
        if style_label == "center" || style_label == "cut_offset" {
            println!("  misses: {}", ded_misses.join(" | "));
        }
    }

    en_sess.set_dedicated_english(false)?;
    for (style_label, style) in [
        ("center", StrokeStyle::Center),
        ("offset", StrokeStyle::Offset),
        ("cut", StrokeStyle::Cut),
        ("cut_offset", StrokeStyle::CutOffset),
    ] {
        let mut mix_top1 = 0usize;
        let mut mix_top5 = 0usize;
        let mut any_en_top5 = 0usize;
        let mut mix_ms = Vec::new();
        let mut mix_misses = Vec::new();
        for &word in ENGLISH_CASES {
            en_sess.command(Command::Cancel)?;
            let pts = synth_stroke(&kb, word, style);
            let t0 = Instant::now();
            let _ = en_sess.glide(&kb, &pts);
            mix_ms.push(t0.elapsed().as_secs_f64() * 1000.0);
            let snap = en_sess.snapshot()?;
            if snap.candidates.iter().take(5).any(|c| c.bytes().all(|b| b.is_ascii_alphabetic())) {
                any_en_top5 += 1;
            }
            let pos = snap
                .candidates
                .iter()
                .position(|c| c.eq_ignore_ascii_case(word));
            match pos {
                Some(0) => {
                    mix_top1 += 1;
                    mix_top5 += 1;
                }
                Some(i) if i < 5 => {
                    mix_top5 += 1;
                    mix_misses.push(format!(
                        "{word}(#{}, got={})",
                        i + 1,
                        snap.candidates.first().map_or("-", String::as_str)
                    ));
                }
                _ => {
                    let top5: Vec<&str> = snap.candidates.iter().take(5).map(String::as_str).collect();
                    mix_misses.push(format!("{word}(MISS, top5={top5:?})"));
                }
            }
        }
        mix_ms.sort_by(f64::total_cmp);
        let n = ENGLISH_CASES.len();
        println!(
            "en-mix/{style_label:<10}  Top1={mix_top1:2}/{n} ({:5.1}%)  Top5={mix_top5:2}/{n} ({:5.1}%)  anyEnTop5={any_en_top5:2}/{n}  p50={:5.2}ms",
            mix_top1 as f64 * 100.0 / n as f64,
            mix_top5 as f64 * 100.0 / n as f64,
            percentile(&mix_ms, 0.50),
        );
        if style_label == "center" || style_label == "cut" || style_label == "cut_offset" {
            println!("  misses: {}", mix_misses.join(" | "));
        }
    }

    // 显式双语滑行模式（bilingual = true，即使 mixed_english 关闭也生效）
    let mut bi_opts = options.clone();
    bi_opts.mixed_english = false;
    let mut bi_sess = Session::new(&bi_opts)?;
    bi_sess.set_nine_key_enabled(true)?;
    for (style_label, style) in [
        ("center", StrokeStyle::Center),
        ("cut_offset", StrokeStyle::CutOffset),
    ] {
        let mut bi_top1 = 0usize;
        let mut bi_top5 = 0usize;
        let mut bi_misses = Vec::new();
        for &word in ENGLISH_CASES {
            bi_sess.command(Command::Cancel)?;
            let pts = synth_stroke(&kb, word, style);
            let _ = bi_sess.bilingual_glide(&kb, &pts);
            let snap = bi_sess.snapshot()?;
            let pos = snap
                .candidates
                .iter()
                .position(|c| c.eq_ignore_ascii_case(word));
            match pos {
                Some(0) => {
                    bi_top1 += 1;
                    bi_top5 += 1;
                }
                Some(i) if i < 5 => {
                    bi_top5 += 1;
                    bi_misses.push(format!(
                        "{word}(#{}, got={})",
                        i + 1,
                        snap.candidates.first().map_or("-", String::as_str)
                    ));
                }
                _ => {
                    let top5: Vec<&str> = snap.candidates.iter().take(5).map(String::as_str).collect();
                    bi_misses.push(format!("{word}(MISS, top5={top5:?})"));
                }
            }
        }
        let n = ENGLISH_CASES.len();
        println!(
            "en-bi /{style_label:<10}  Top1={bi_top1:2}/{n} ({:5.1}%)  Top5={bi_top5:2}/{n} ({:5.1}%)",
            bi_top1 as f64 * 100.0 / n as f64,
            bi_top5 as f64 * 100.0 / n as f64,
        );
        println!("  misses: {}", bi_misses.join(" | "));
    }

    Ok(())
}
