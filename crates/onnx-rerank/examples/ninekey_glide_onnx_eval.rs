//! 在真机同款 iOS ONNX 模型（8×448 / 6×256）上实测九键滑行输入的准确率与延迟。
//!
//! 用法：
//! `ORT_LIB_LOCATION="$(python3 scripts/fetch_onnxruntime.py --target aarch64-apple-darwin)" cargo run --release -p msime-onnx-rerank --features runtime --example ninekey_glide_onnx_eval -- target/ios/EngineResources target/ios/rerank-model`

//! 追加 `cycle` 可连续拒绝首选，统计四次滑行中出现重复首选的轨迹数。
//! 末尾追加 `retry` 可在关闭学习时回放首次误选后退回一笔、原轨迹重滑。
//! 末尾可追加 `confirm` 或 `undo`，用隔离的学习目录对比连续四轮确认或立即撤销后第五轮的首选。

use std::path::Path;
use std::sync::{Arc, Mutex};
use std::time::Instant;

use msime_engine::host::{prepare_options, Command, Session};
use msime_engine::ordering::CandidateScorer;
use msime_engine::{GlideKeyboard, GlidePoint};
use msime_onnx_rerank::{OnnxScorer, SharedOnnxScorer};

const KEYPAD: [u8; 26] = [
    b'2', b'2', b'2', b'3', b'3', b'3', b'4', b'4', b'4', b'5', b'5', b'5', b'6', b'6', b'6',
    b'7', b'7', b'7', b'7', b'8', b'8', b'8', b'9', b'9', b'9', b'9',
];

const DIGIT_REP_INDICES: [usize; 8] = [0, 3, 6, 9, 12, 15, 19, 22];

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

fn nine_key_keyboard() -> GlideKeyboard {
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

fn synth_stroke(kb: &GlideKeyboard, reading: &str) -> Vec<GlidePoint> {
    let mut digits = Vec::new();
    for b in reading.bytes() {
        if !b.is_ascii_lowercase() {
            continue;
        }
        let d = KEYPAD[usize::from(b - b'a')];
        if digits.last() != Some(&d) {
            digits.push(d);
        }
    }
    let knots: Vec<(f32, f32)> = digits
        .iter()
        .map(|&d| kb.centers[DIGIT_REP_INDICES[usize::from(d - b'2')]])
        .collect();
    let mut points = Vec::new();
    let mut time_ms = 0u32;
    for (seg_idx, pair) in knots.windows(2).enumerate() {
        for step in 0..=8usize {
            if seg_idx > 0 && step == 0 {
                continue;
            }
            let t = step as f32 / 8.0;
            points.push(GlidePoint {
                x: pair[0].0 + (pair[1].0 - pair[0].0) * t,
                y: pair[0].1 + (pair[1].1 - pair[0].1) * t,
                time_ms: Some(time_ms),
            });
            time_ms += 10;
        }
    }
    points
}

fn percentile(sorted: &[f64], p: f64) -> f64 {
    if sorted.is_empty() {
        return 0.0;
    }
    let idx = ((sorted.len() - 1) as f64 * p).round() as usize;
    sorted[idx.min(sorted.len() - 1)]
}

/// 压力测试中即使命中目标也继续拒绝首选，重复数不代表误选率。
fn replay_cycle(
    session: &mut Session,
    kb: &GlideKeyboard,
) -> Result<(), Box<dyn std::error::Error>> {
    let mut repeated = 0;
    for &(reading, _) in DAILY_WORDS {
        session.command(Command::Cancel)?;
        session.reset_context();
        session.set_rescoring_context("");
        let points = synth_stroke(kb, reading);
        let mut leaders = Vec::new();
        for attempt in 0..4 {
            if attempt > 0 {
                session.pop_last_glide_stroke()?.ok_or("无法退回上一笔")?;
            }
            session.glide(kb, &points)?;
            let leader = session.snapshot()?.candidates.into_iter().next().ok_or("滑行无候选")?;
            leaders.push(leader);
        }
        if leaders.iter().enumerate().any(|(i, word)| leaders[..i].contains(word)) {
            repeated += 1;
        }
        println!("{reading}: {}", leaders.join(" -> "));
    }
    println!("[cycle] repeated={repeated}/{}", DAILY_WORDS.len());
    Ok(())
}

/// 仅对首次误选的轨迹重试一次，两笔之间保留拒绝记忆。
fn replay_retry(
    session: &mut Session,
    kb: &GlideKeyboard,
) -> Result<(), Box<dyn std::error::Error>> {
    let mut misses = 0;
    let mut recovered = 0;
    let mut top2 = 0;
    for &(reading, expected) in DAILY_WORDS {
        session.command(Command::Cancel)?;
        session.reset_context();
        session.set_rescoring_context("");
        let points = synth_stroke(kb, reading);
        session.glide(kb, &points)?;
        let first = session.snapshot()?;
        let leader = first.candidates.first().ok_or("首滑无候选")?;
        if leader == expected {
            continue;
        }
        misses += 1;
        session.pop_last_glide_stroke()?.ok_or("无法退回首滑")?;
        session.glide(kb, &points)?;
        let retry = session.snapshot()?;
        let next = retry.candidates.first().ok_or("重滑无候选")?;
        recovered += usize::from(next == expected);
        let rank = retry.candidates.iter().position(|w| w == expected).map(|i| i + 1);
        top2 += usize::from(rank.is_some_and(|r| r <= 2));
        println!("{reading} ({expected}): {leader} -> {next} rank={rank:?}");
    }
    println!(
        "[retry] first={}/{} recovered={recovered}/{misses} top2={top2}/{misses}",
        DAILY_WORDS.len() - misses,
        DAILY_WORDS.len()
    );
    Ok(())
}

/// 每次开始前清空前文，只保留本次回放中产生的个人学习。最后一轮只计分。
fn replay_learning(
    session: &mut Session,
    kb: &GlideKeyboard,
    undo: bool,
) -> Result<(), Box<dyn std::error::Error>> {
    let mut initial = Vec::new();
    for round in 0..=4 {
        let mut correct = 0;
        let mut changed = 0;
        let mut restored = 0;
        for (index, &(reading, expected)) in DAILY_WORDS.iter().enumerate() {
            session.command(Command::Cancel)?;
            session.reset_context();
            session.set_rescoring_context("");
            session.glide(kb, &synth_stroke(kb, reading))?;
            let snapshot = session.snapshot()?;
            let leader = snapshot.candidates.first().ok_or("滑行没有返回候选")?;
            if round == 0 {
                initial.push(leader.clone());
            }
            changed += usize::from(leader != &initial[index]);
            correct += usize::from(leader == expected);
            if round == 4 {
                continue;
            }
            let rank = snapshot.candidates.iter().position(|c| c == expected)
                .ok_or_else(|| format!("第 {index} 条缺少目标候选，无法确认"))?;
            let result = session.select(rank)?;
            if result.commit != expected {
                return Err(format!("第 {index} 条实际提交与选中候选不同").into());
            }
            if undo {
                if !session.undo_last_learning(expected) {
                    return Err(format!("第 {index} 条撤销未生效").into());
                }
                restored += 1;
            }
        }
        println!("round={round} top1={correct}/{} changed={changed} undone={restored}", DAILY_WORDS.len());
    }
    Ok(())
}

fn main() -> Result<(), Box<dyn std::error::Error>> {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let resources_dir = args
        .first()
        .map(String::as_str)
        .unwrap_or("target/ios/EngineResources");
    let model_dir = args
        .get(1)
        .map(String::as_str)
        .unwrap_or("target/ios/rerank-model");

    let model_path = Path::new(model_dir);
    let read = |name: &str| std::fs::read_to_string(model_path.join(name));
    let raw_scorer = OnnxScorer::load_file(
        &model_path.join("lm_step.ort"),
        &read("model.json")?,
        &read("vocab.json")?,
        2,
        false,
    )?;
    let shared_inner = Arc::new(Mutex::new(raw_scorer));
    let shared = SharedOnnxScorer::new(Arc::clone(&shared_inner));

    let resources = std::fs::canonicalize(resources_dir)?;
    let state_dir = std::env::temp_dir().join(format!(
        "msime-nk-onnx-eval-{}",
        std::process::id()
    ));
    let _ = std::fs::create_dir_all(&state_dir);
    let mut options = prepare_options(
        resources.to_str().ok_or("non-UTF-8 resource path")?,
        state_dir.join("user").to_str().unwrap(),
        state_dir.join("cache").to_str().unwrap(),
        "nine-key-glide-onnx-eval",
    )?;
    options.sentence_association.word_lattice = true;
    options.sentence_association.neural_keyboard = true;
    let replay = args.get(2).map(String::as_str);
    options.learning = matches!(replay, Some("confirm" | "undo"));

    let mut session = Session::new(&options)?;
    session.set_nine_key_enabled(true)?;
    session.set_sentence_scorer(shared.sentence_scorer());

    let kb = nine_key_keyboard();
    // 预热词库、mmap 与 ONNX 图
    let warmup = synth_stroke(&kb, "ni'hao");
    let _ = session.glide(&kb, &warmup);
    session.command(Command::Cancel)?;

    println!("=== iOS ONNX 九键滑行实测: model={model_dir} ===");
    println!("[provenance] {}", session.glide_runtime_provenance());

    if let Some(mode) = replay {
        let result = match mode {
            "cycle" => replay_cycle(&mut session, &kb),
            "retry" => replay_retry(&mut session, &kb),
            "confirm" | "undo" => replay_learning(&mut session, &kb, mode == "undo"),
            "diagnose" => {
                session.set_nine_key_glide_diagnose(true);
                println!("--- [S4.1 单笔日常 16 误选只读诊断] ---");
                for &(reading, expected) in DAILY_WORDS {
                    session.command(Command::Cancel)?;
                    session.reset_context();
                    session.set_rescoring_context("");
                    let pts = synth_stroke(&kb, reading);
                    let res = session.glide(&kb, &pts)?;
                    let snap = session.snapshot()?;
                    let rank = snap.candidates.iter().position(|c| c == expected).map(|i| i + 1);
                    if rank != Some(1) {
                        println!(
                            "[S4.1_CASE] reading={reading} expected={expected} handled={} rank={rank:?} top5={:?}",
                            res.handled,
                            snap.candidates.iter().take(5).collect::<Vec<_>>()
                        );
                    }
                }
                println!("--- [S4.2 多笔非首选样例只读诊断] ---");
                for &(ctx, strokes, expected) in MULTI_STROKE_CASES {
                    session.command(Command::Cancel)?;
                    session.reset_context();
                    session.set_rescoring_context(ctx);
                    let mut steps = Vec::new();
                    for (idx, &reading) in strokes.iter().enumerate() {
                        let pts = synth_stroke(&kb, reading);
                        let res = session.glide(&kb, &pts)?;
                        let snap = session.snapshot()?;
                        steps.push((idx + 1, reading, res.handled, snap.preedit, snap.candidates.clone()));
                    }
                    let final_rank = steps
                        .last()
                        .and_then(|(_, _, _, _, cands)| cands.iter().position(|c| c == expected).map(|i| i + 1));
                    if final_rank != Some(1) || matches!(expected, "招商" | "给我发地址") {
                        println!("[S4.2_CASE] expected={expected} final_rank={final_rank:?} strokes={strokes:?}");
                        for (step, reading, handled, preedit, cands) in steps {
                            println!(
                                "  step={step} reading={reading} handled={handled} preedit={preedit} top5={:?}",
                                cands.iter().take(5).collect::<Vec<_>>()
                            );
                        }
                    }
                }
                session.set_nine_key_glide_diagnose(false);
                Ok(())
            }
            _ => Err("回放模式仅支持 cycle、retry、confirm 或 undo".into()),
        };
        drop(session);
        let _ = std::fs::remove_dir_all(state_dir);
        return result;
    }

    // 1. Daily center (空上文)
    let mut top1 = 0usize;
    let mut top3 = 0usize;
    let mut top10 = 0usize;
    let mut commit_ms = Vec::new();
    let mut preview_ms = Vec::new();
    let print_daily_misses = std::env::var_os("PRINT_DAILY_MISSES").is_some();
    let mut daily_misses = Vec::new();
    let mut daily_errors = 0usize;
    let mut daily_unhandled = 0usize;
    let mut daily_empty = 0usize;
    for &(reading, expected) in DAILY_WORDS {
        session.command(Command::Cancel)?;
        session.reset_context();
        session.set_rescoring_context("");
        let pts = synth_stroke(&kb, reading);
        let mid = (pts.len() * 3) / 4;
        let t0 = Instant::now();
        if session.preview_glide(&kb, &pts[..mid], &[]).is_err() {
            daily_errors += 1;
        }
        preview_ms.push(t0.elapsed().as_secs_f64() * 1000.0);

        let t1 = Instant::now();
        match session.glide(&kb, &pts) {
            Ok(res) if !res.handled => daily_unhandled += 1,
            Err(_) => daily_errors += 1,
            _ => {}
        }
        commit_ms.push(t1.elapsed().as_secs_f64() * 1000.0);
        let snap = session.snapshot()?;
        if snap.candidates.is_empty() {
            daily_empty += 1;
        }
        let rank = snap.candidates.iter().position(|c| c == expected);
        if rank == Some(0) {
            top1 += 1;
        } else if print_daily_misses {
            let top5: Vec<&str> = snap.candidates.iter().take(5).map(String::as_str).collect();
            daily_misses.push(format!("{reading} ({expected}): got={top5:?} (rank={rank:?})"));
        }
        if rank.is_some_and(|r| r < 3) {
            top3 += 1;
        }
        if rank.is_some_and(|r| r < 10) {
            top10 += 1;
        }
    }
    commit_ms.sort_by(f64::total_cmp);
    preview_ms.sort_by(f64::total_cmp);
    println!(
        "[daily/center]       Top1={top1:2}/{} ({:5.1}%) Top3={top3:2}/{} ({:5.1}%) Top10={top10:2}/{} ({:5.1}%) | commit p50={:5.2}ms p95={:5.2}ms | preview p50={:5.2}ms p95={:5.2}ms | errors={daily_errors} unhandled={daily_unhandled} empty={daily_empty}",
        DAILY_WORDS.len(), top1 as f64 * 100.0 / DAILY_WORDS.len() as f64,
        DAILY_WORDS.len(), top3 as f64 * 100.0 / DAILY_WORDS.len() as f64,
        DAILY_WORDS.len(), top10 as f64 * 100.0 / DAILY_WORDS.len() as f64,
        percentile(&commit_ms, 0.50), percentile(&commit_ms, 0.95),
        percentile(&preview_ms, 0.50), percentile(&preview_ms, 0.95),
    );
    for m in &daily_misses {
        println!("  daily miss: {m}");
    }

    // 2. Context/24 (模拟 iOS onBegan 预热上文 KV-cache)
    let mut ctx_top1 = 0usize;
    let mut ctx_top3 = 0usize;
    let mut ctx_top10 = 0usize;
    let mut ctx_commit_ms = Vec::new();
    let mut ctx_preview_ms = Vec::new();
    let mut misses = Vec::new();
    let mut ctx_errors = 0usize;
    let mut ctx_unhandled = 0usize;
    let mut ctx_empty = 0usize;
    for &(ctx, reading, expected) in CONTEXT_PAIRS {
        session.command(Command::Cancel)?;
        session.reset_context();
        session.set_rescoring_context(ctx);
        shared_inner.lock().unwrap().prime_context(ctx);

        let pts = synth_stroke(&kb, reading);
        let mid = (pts.len() * 3) / 4;
        let t0 = Instant::now();
        if session.preview_glide(&kb, &pts[..mid], &[]).is_err() {
            ctx_errors += 1;
        }
        ctx_preview_ms.push(t0.elapsed().as_secs_f64() * 1000.0);

        let t1 = Instant::now();
        match session.glide(&kb, &pts) {
            Ok(res) if !res.handled => ctx_unhandled += 1,
            Err(_) => ctx_errors += 1,
            _ => {}
        }
        ctx_commit_ms.push(t1.elapsed().as_secs_f64() * 1000.0);
        let snap = session.snapshot()?;
        if snap.candidates.is_empty() {
            ctx_empty += 1;
        }
        let rank = snap.candidates.iter().position(|c| c == expected);
        if rank == Some(0) {
            ctx_top1 += 1;
        } else {
            let top3_str: Vec<&str> = snap.candidates.iter().take(3).map(String::as_str).collect();
            misses.push(format!("{ctx}+{expected}: got={top3_str:?} (rank={rank:?})"));
        }
        if rank.is_some_and(|r| r < 3) {
            ctx_top3 += 1;
        }
        if rank.is_some_and(|r| r < 10) {
            ctx_top10 += 1;
        }
    }
    ctx_commit_ms.sort_by(f64::total_cmp);
    ctx_preview_ms.sort_by(f64::total_cmp);
    println!(
        "[context/24 primed]  Top1={ctx_top1:2}/{} ({:5.1}%) Top3={ctx_top3:2}/{} ({:5.1}%) Top10={ctx_top10:2}/{} ({:5.1}%) | commit p50={:5.2}ms p95={:5.2}ms | preview p50={:5.2}ms p95={:5.2}ms | errors={ctx_errors} unhandled={ctx_unhandled} empty={ctx_empty}",
        CONTEXT_PAIRS.len(), ctx_top1 as f64 * 100.0 / CONTEXT_PAIRS.len() as f64,
        CONTEXT_PAIRS.len(), ctx_top3 as f64 * 100.0 / CONTEXT_PAIRS.len() as f64,
        CONTEXT_PAIRS.len(), ctx_top10 as f64 * 100.0 / CONTEXT_PAIRS.len() as f64,
        percentile(&ctx_commit_ms, 0.50), percentile(&ctx_commit_ms, 0.95),
        percentile(&ctx_preview_ms, 0.50), percentile(&ctx_preview_ms, 0.95),
    );
    for m in &misses {
        println!("  ctx miss: {m}");
    }

    // 3. Multi-stroke/16 + pop_last_glide_stroke 验证
    let mut ms_top1 = 0usize;
    let mut ms_top3 = 0usize;
    let mut ms_top10 = 0usize;
    let mut ms_last_ms = Vec::new();
    let mut ms_misses = Vec::new();
    let mut pop_ok = 0usize;
    let mut ms_errors = 0usize;
    let mut ms_unhandled = 0usize;
    let mut ms_empty = 0usize;
    for &(ctx, strokes, expected) in MULTI_STROKE_CASES {
        session.command(Command::Cancel)?;
        session.reset_context();
        session.set_rescoring_context(ctx);
        let mut prev_top = String::new();
        for (idx, &reading) in strokes.iter().enumerate() {
            let pts = synth_stroke(&kb, reading);
            let t0 = Instant::now();
            match session.glide(&kb, &pts) {
                Ok(res) if !res.handled => ms_unhandled += 1,
                Err(_) => ms_errors += 1,
                _ => {}
            }
            if idx + 1 == strokes.len() {
                ms_last_ms.push(t0.elapsed().as_secs_f64() * 1000.0);
            } else if idx + 2 == strokes.len() {
                prev_top = session
                    .snapshot()?
                    .candidates
                    .first()
                    .cloned()
                    .unwrap_or_default();
            }
        }
        let snap = session.snapshot()?;
        if snap.candidates.is_empty() {
            ms_empty += 1;
        }
        let rank = snap.candidates.iter().position(|c| c == expected);
        if rank == Some(0) {
            ms_top1 += 1;
        } else {
            let top3_str: Vec<&str> = snap.candidates.iter().take(3).map(String::as_str).collect();
            ms_misses.push(format!("{expected}: got={top3_str:?} (rank={rank:?})"));
        }
        if rank.is_some_and(|r| r < 3) {
            ms_top3 += 1;
        }
        if rank.is_some_and(|r| r < 10) {
            ms_top10 += 1;
        }
        if session.pop_last_glide_stroke()?.is_some() {
            let restored = session
                .snapshot()?
                .candidates
                .first()
                .cloned()
                .unwrap_or_default();
            if !restored.is_empty() && restored == prev_top {
                pop_ok += 1;
            }
        }
    }
    ms_last_ms.sort_by(f64::total_cmp);
    println!(
        "[multi-stroke/16]    Top1={ms_top1:2}/{} ({:5.1}%) Top3={ms_top3:2}/{} ({:5.1}%) Top10={ms_top10:2}/{} ({:5.1}%) | last-stroke p50={:5.2}ms p95={:5.2}ms | pop-undo={pop_ok}/{} | errors={ms_errors} unhandled={ms_unhandled} empty={ms_empty}",
        MULTI_STROKE_CASES.len(), ms_top1 as f64 * 100.0 / MULTI_STROKE_CASES.len() as f64,
        MULTI_STROKE_CASES.len(), ms_top3 as f64 * 100.0 / MULTI_STROKE_CASES.len() as f64,
        MULTI_STROKE_CASES.len(), ms_top10 as f64 * 100.0 / MULTI_STROKE_CASES.len() as f64,
        percentile(&ms_last_ms, 0.50), percentile(&ms_last_ms, 0.95),
        MULTI_STROKE_CASES.len(),
    );
    for m in &ms_misses {
        println!("  ms miss: {m}");
    }

    let _ = std::fs::remove_dir_all(&state_dir);
    Ok(())
}
