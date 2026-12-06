//! 26 键滑行输入综合离线评测：在出货词库、`msime-glide.bin` 与键盘神经模型上量测：
//! 1. 48 词 × 5 档（中心、冷启动偏心、15% 切角、23% 切角、23% 切角+偏心）单笔准确率与 commit/preview 延迟；
//! 2. 20 组 3–4 字长词（中心与 23% 切角）召回与延迟；
//! 3. 24 组带自然前文语境的高歧义同音/近路径成对消歧（验证 Bigram + `.gram` + 神经 LM PMI）；
//! 4. 16 组 2–5 笔连续滑行跨笔合词与整句全局回溯；
//! 5. 16 组中英混滑英文词准确率。
//!
//! 用法：
//! `cargo run --release -p msime-engine --example glide26_eval -- target/ios/EngineResources`

use std::time::Instant;

use msime_engine::host::{prepare_options, Command, Session};
use msime_engine::{GlideKeyboard, GlidePoint};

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

/// 24 组带自然前文语境的高歧义同音/近路径成对消歧：`(前文, 目标滑行拼音, 期望词, 是否切角)`。
const CONTEXT_PAIRS: &[(&str, &str, &str, bool)] = &[
    // 同音高频 vs 次高频语境翻转对
    ("这个工具非常方便", "shi'yong", "实用", false),
    ("请按照说明书正确", "shi'yong", "使用", false),
    ("把这件事做到", "ji'zhi", "极致", false),
    ("我们需要完善反馈", "ji'zhi", "机制", false),
    ("这个方案下周开始", "shi'shi", "实施", false),
    ("尊重客观历史", "shi'shi", "事实", false),
    ("帮我把这些资料全部", "shou'ji", "收集", false),
    ("出门忘记带", "shou'ji", "手机", false),
    ("昨天发生了一起突发", "shi'jian", "事件", false),
    ("抓紧现在的宝贵", "shi'jian", "时间", false),
    ("你有什么好的", "zhu'yi", "主意", false),
    ("过马路一定要", "zhu'yi", "注意", false),
    ("每天坚持口语", "lian'xi", "练习", false),
    ("有事随时跟我", "lian'xi", "联系", false),
    ("这是我的语文", "lao'shi", "老师", false),
    ("你怎么最近", "lao'shi", "老是", false),
    ("去医院做了详细", "jian'cha", "检查", false),
    ("工作要讲究方法", "xiao'lv", "效率", false),
    ("今年年底发了双倍", "gong'zi", "工资", false),
    ("推导出这个数学", "gong'shi", "公式", false),
    // 23% 切角跨读音近路径消歧对（几何接近时依赖语境拉回目标读音）
    ("给手机充电换块新", "dian'chi", "电池", true),
    ("点击下方链接", "dian'ci", "点此", true),
    ("明天上午要参加英语", "kao'shi", "考试", true),
    ("大家准备好了就", "kai'shi", "开始", true),
];

/// 16 组 2–5 笔连续滑行：`(前文, 每笔读音序列, 期望完整汉字词/句)`。
const MULTI_STROKE_CASES: &[(&str, &[&str], &str)] = &[
    ("", &["cao", "mei"], "草莓"),
    ("", &["dao", "mei"], "倒霉"),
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
    ("", &["huan", "yi", "kuai", "dian'chi"], "换一块电池"),
];

const BILINGUAL_EN_WORDS: &[&str] = &[
    "hello",
    "good",
    "thanks",
    "sorry",
    "apple",
    "google",
    "wifi",
    "email",
    "python",
    "github",
    "coffee",
    "tomorrow",
    "meeting",
    "project",
    "message",
    "iphone",
];

#[derive(Clone, Copy)]
enum StrokeStyle {
    Center,
    Offset,
    Cut15,
    Cut23,
    CutOffset,
}

/// iPhone 26 键标准物理布局（33×42pt 键面、39pt 列距、50pt 行距，第二行缩进 0.5 键、第三行缩进 1.5 键）。
fn qwerty_keyboard() -> GlideKeyboard {
    let rows: [(&str, f32); 3] = [("qwertyuiop", 0.0), ("asdfghjkl", 0.5), ("zxcvbnm", 1.5)];
    let key_width = 33.0f32;
    let key_height = 42.0f32;
    let pitch_x = 39.0f32;
    let pitch_y = 50.0f32;
    let mut centers = [(0.0f32, 0.0f32); 26];
    for (row_idx, (letters, indent)) in rows.iter().enumerate() {
        for (col_idx, ch) in letters.bytes().enumerate() {
            let idx = usize::from(ch - b'a');
            let cx = (col_idx as f32 + *indent) * pitch_x + key_width * 0.5;
            let cy = row_idx as f32 * pitch_y + key_height * 0.5;
            centers[idx] = (cx, cy);
        }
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

fn synth_stroke(kb: &GlideKeyboard, reading: &str, style: StrokeStyle) -> Vec<GlidePoint> {
    let mut raw: Vec<(f32, f32)> = Vec::new();
    for b in reading.bytes() {
        if b == b'\'' {
            continue;
        }
        if !b.is_ascii_lowercase() {
            continue;
        }
        let idx = usize::from(b - b'a');
        let center = kb.centers[idx];
        if raw.last().copied() != Some(center) {
            raw.push(center);
        }
    }
    if raw.len() < 2 {
        return Vec::new();
    }

    let cut_ratio = match style {
        StrokeStyle::Cut15 => 0.15f32,
        StrokeStyle::Cut23 | StrokeStyle::CutOffset => 0.23f32,
        StrokeStyle::Center | StrokeStyle::Offset => 0.0f32,
    };

    let mut waypoints: Vec<(f32, f32)> = Vec::new();
    if cut_ratio > 0.0 && raw.len() >= 3 {
        waypoints.push(raw[0]);
        for i in 1..(raw.len() - 1) {
            let prev = raw[i - 1];
            let cur = raw[i];
            let next = raw[i + 1];
            let a = (
                cur.0 + (prev.0 - cur.0) * cut_ratio,
                cur.1 + (prev.1 - cur.1) * cut_ratio,
            );
            let b = (
                cur.0 + (next.0 - cur.0) * cut_ratio,
                cur.1 + (next.1 - cur.1) * cut_ratio,
            );
            // 经过圆弧中点模拟拇指自然圆角切弯。
            let mid = ((a.0 + b.0) * 0.5, (a.1 + b.1) * 0.5);
            waypoints.push(a);
            waypoints.push(mid);
            waypoints.push(b);
        }
        waypoints.push(*raw.last().unwrap());
    } else {
        waypoints = raw;
    }

    let (ox, oy) = match style {
        StrokeStyle::Offset => (kb.key_width * 0.22, kb.key_height * 0.20),
        StrokeStyle::CutOffset => (kb.key_width * 0.20, kb.key_height * 0.18),
        _ => (0.0, 0.0),
    };

    let mut points = Vec::new();
    let mut time_ms = 0u32;
    for pair in waypoints.windows(2) {
        let (ax, ay) = pair[0];
        let (bx, by) = pair[1];
        let dist = (bx - ax).hypot(by - ay);
        let steps = ((dist / 7.0).ceil() as usize).max(1);
        for s in 0..steps {
            let t = s as f32 / steps as f32;
            points.push(GlidePoint {
                x: ax + (bx - ax) * t + ox,
                y: ay + (by - ay) * t + oy,
                time_ms: Some(time_ms),
            });
            time_ms += 8;
        }
    }
    let last = *waypoints.last().unwrap();
    points.push(GlidePoint {
        x: last.0 + ox,
        y: last.1 + oy,
        time_ms: Some(time_ms),
    });
    points
}

fn percentile(sorted: &[f64], p: f64) -> f64 {
    if sorted.is_empty() {
        return 0.0;
    }
    let idx = ((sorted.len() as f64 - 1.0) * p).round() as usize;
    sorted[idx.min(sorted.len() - 1)]
}

fn run_single_set(
    session: &mut Session,
    kb: &GlideKeyboard,
    label: &str,
    cases: &[(&str, &str)],
    style: StrokeStyle,
    measure_preview: bool,
) {
    let mut top1 = 0usize;
    let mut top3 = 0usize;
    let mut top10 = 0usize;
    let mut commit_ms = Vec::with_capacity(cases.len());
    let mut preview_ms = Vec::new();
    let mut misses = Vec::new();

    for &(reading, expected) in cases {
        let pts = synth_stroke(kb, reading, style);
        if pts.len() < 2 {
            continue;
        }
        session.command(Command::Cancel).unwrap();
        session.reset_context();
        session.set_rescoring_context("");

        if measure_preview {
            let mid = (pts.len() * 3) / 4;
            let t0 = Instant::now();
            let _ = session.preview_glide(kb, &pts[..mid.max(2)], &[]);
            preview_ms.push(t0.elapsed().as_secs_f64() * 1000.0);
        }

        let t0 = Instant::now();
        let _ = session.glide(kb, &pts);
        commit_ms.push(t0.elapsed().as_secs_f64() * 1000.0);

        let snap = session.snapshot().unwrap();
        let pos = snap.candidates.iter().position(|c| c == expected);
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
    let n = cases.len();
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
}

fn main() -> Result<(), Box<dyn std::error::Error>> {
    let resources = std::env::args_os()
        .nth(1)
        .ok_or("usage: glide26_eval <EngineResources-dir>")?;
    let resources = std::fs::canonicalize(resources)?;
    let state = tempfile::tempdir()?;
    let mut options = prepare_options(
        resources.to_str().ok_or("non-UTF-8 resource path")?,
        state.path().join("user").to_str().unwrap(),
        state.path().join("cache").to_str().unwrap(),
        "glide26-eval",
    )?;
    options.helpcode_fallback_resources =
        Some(resources.to_str().ok_or("non-UTF-8 resource path")?.to_owned());
    options.sentence_association.word_lattice = true;
    options.sentence_association.neural_keyboard = true;
    options.learning = false;
    let mut session = Session::new(&options)?;

    let kb = qwerty_keyboard();
    let warmup = synth_stroke(&kb, "ni'hao", StrokeStyle::Center);
    let _ = session.glide(&kb, &warmup);
    session.command(Command::Cancel)?;

    println!("=== 1. 48 词日常单笔 × 5 档（冷启动零学习）===");
    run_single_set(&mut session, &kb, "daily/center", DAILY_WORDS, StrokeStyle::Center, true);
    run_single_set(&mut session, &kb, "daily/offset", DAILY_WORDS, StrokeStyle::Offset, false);
    run_single_set(&mut session, &kb, "daily/cut15", DAILY_WORDS, StrokeStyle::Cut15, false);
    run_single_set(&mut session, &kb, "daily/cut23", DAILY_WORDS, StrokeStyle::Cut23, false);
    run_single_set(&mut session, &kb, "daily/cut_offset", DAILY_WORDS, StrokeStyle::CutOffset, false);

    println!("\n=== 2. 20 组 3–4 字长词（中心 / 23% 切角）===");
    run_single_set(&mut session, &kb, "long/center", LONG_WORDS, StrokeStyle::Center, true);
    run_single_set(&mut session, &kb, "long/cut23", LONG_WORDS, StrokeStyle::Cut23, false);

    println!("\n=== 3. 24 组带前文高歧义同音/跨读音成对消歧 ===");
    let mut ctx_top1 = 0usize;
    let mut ctx_top3 = 0usize;
    let mut ctx_ms = Vec::new();
    let mut ctx_misses = Vec::new();
    for &(ctx, reading, expected, cut) in CONTEXT_PAIRS {
        let style = if cut {
            StrokeStyle::Cut23
        } else {
            StrokeStyle::Center
        };
        let pts = synth_stroke(&kb, reading, style);
        session.command(Command::Cancel)?;
        session.reset_context();
        session.set_rescoring_context(ctx);
        let t0 = Instant::now();
        let _ = session.glide(&kb, &pts);
        ctx_ms.push(t0.elapsed().as_secs_f64() * 1000.0);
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
    for &(ctx, strokes, expected) in MULTI_STROKE_CASES {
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

    println!("\n=== 5. 16 组 26 键中英混滑（英文词）===");
    let mut bi_top1 = 0usize;
    let mut bi_top3 = 0usize;
    let mut bi_ms = Vec::new();
    let mut bi_misses = Vec::new();
    for &word in BILINGUAL_EN_WORDS {
        session.command(Command::Cancel)?;
        session.reset_context();
        session.set_rescoring_context("");
        let pts = synth_stroke(&kb, word, StrokeStyle::Center);
        let t0 = Instant::now();
        let _ = session.bilingual_glide(&kb, &pts);
        bi_ms.push(t0.elapsed().as_secs_f64() * 1000.0);
        let snap = session.snapshot()?;
        let pos = snap
            .candidates
            .iter()
            .position(|c| c.eq_ignore_ascii_case(word));
        match pos {
            Some(0) => {
                bi_top1 += 1;
                bi_top3 += 1;
            }
            Some(i) if i < 3 => {
                bi_top3 += 1;
                bi_misses.push(format!(
                    "{word}(#{}, got={})",
                    i + 1,
                    snap.candidates.first().map_or("-", String::as_str)
                ));
            }
            _ => {
                bi_misses.push(format!(
                    "{word}(MISS, got={})",
                    snap.candidates.first().map_or("-", String::as_str)
                ));
            }
        }
    }
    session.command(Command::Cancel)?;
    bi_ms.sort_by(f64::total_cmp);
    println!(
        "bilingual-en/16    Top1={bi_top1:2}/16 ({:5.1}%)  Top3={bi_top3:2}/16 ({:5.1}%)  commit p50={:5.2}ms p95={:5.2}ms",
        bi_top1 as f64 * 100.0 / 16.0,
        bi_top3 as f64 * 100.0 / 16.0,
        percentile(&bi_ms, 0.50),
        percentile(&bi_ms, 0.95)
    );
    if !bi_misses.is_empty() {
        println!("  bilingual misses: {}", bi_misses.join(" | "));
    }

    Ok(())
}
