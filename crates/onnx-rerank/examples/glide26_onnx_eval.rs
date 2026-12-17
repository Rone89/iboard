//! 在真机同款 iOS ONNX 模型（8×448 / 6×256）上实测 26 键滑行输入的准确率、上文消歧、多笔连滑与延迟。
//!
//! 用法：
//! `ORT_LIB_LOCATION="$PWD/target/onnxruntime/aarch64-apple-darwin" cargo run --release -p msime-onnx-rerank --features runtime --example glide26_onnx_eval -- target/ios/EngineResources target/ios/rerank-model-small`

use std::path::Path;
use std::sync::{Arc, Mutex};
use std::time::Instant;

use msime_engine::host::{prepare_options, Command, Session};
use msime_engine::ordering::CandidateScorer;
use msime_engine::{GlideKeyboard, GlidePoint};
use msime_onnx_rerank::{OnnxScorer, SharedOnnxScorer};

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

const CONTEXT_PAIRS: &[(&str, &str, &str, bool)] = &[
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
    ("给手机充电换块新", "dian'chi", "电池", true),
    ("点击下方链接", "dian'ci", "点此", true),
    ("明天上午要参加英语", "kao'shi", "考试", true),
    ("大家准备好了就", "kai'shi", "开始", true),
];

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

fn synth_stroke(kb: &GlideKeyboard, reading: &str, cut: bool) -> Vec<GlidePoint> {
    let mut raw: Vec<(f32, f32)> = Vec::new();
    for b in reading.bytes() {
        if b == b'\'' || !b.is_ascii_lowercase() {
            continue;
        }
        let center = kb.centers[usize::from(b - b'a')];
        if raw.last().copied() != Some(center) {
            raw.push(center);
        }
    }
    if raw.len() < 2 {
        return Vec::new();
    }
    let mut waypoints = Vec::new();
    if cut && raw.len() >= 3 {
        let cut_ratio = 0.23f32;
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
            waypoints.push(a);
            waypoints.push(((a.0 + b.0) * 0.5, (a.1 + b.1) * 0.5));
            waypoints.push(b);
        }
        waypoints.push(*raw.last().unwrap());
    } else {
        waypoints = raw;
    }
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
                x: ax + (bx - ax) * t,
                y: ay + (by - ay) * t,
                time_ms: Some(time_ms),
            });
            time_ms += 8;
        }
    }
    let last = *waypoints.last().unwrap();
    points.push(GlidePoint {
        x: last.0,
        y: last.1,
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

fn main() -> Result<(), Box<dyn std::error::Error>> {
    let mut args = std::env::args().skip(1);
    let resources = args
        .next()
        .ok_or("usage: glide26_onnx_eval <EngineResources-dir> <onnx-model-dir> [diagnose]")?;
    let model_dir = args
        .next()
        .ok_or("usage: glide26_onnx_eval <EngineResources-dir> <onnx-model-dir> [diagnose]")?;
    let mode = args.next();
    let diagnose = mode.as_deref() == Some("diagnose");
    msime_engine::set_glide_profile_enabled(diagnose);
    let resources = std::fs::canonicalize(resources)?;
    let state_dir = std::env::temp_dir().join(format!("glide26-onnx-eval-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&state_dir);
    std::fs::create_dir_all(&state_dir)?;

    let mut options = prepare_options(
        resources.to_str().ok_or("non-UTF-8 resource path")?,
        state_dir.join("user").to_str().unwrap(),
        state_dir.join("cache").to_str().unwrap(),
        "glide26-onnx-eval",
    )?;
    options.helpcode_fallback_resources =
        Some(resources.to_str().ok_or("non-UTF-8 resource path")?.to_owned());
    options.sentence_association.word_lattice = true;
    // 与真实 iOS 宿主完全一致：关闭引擎内置 safetensors 模型，仅经共享 `SentenceScorer` 复用 ONNX 模型。
    options.sentence_association.neural_keyboard = false;
    options.learning = false;

    let model_path = Path::new(&model_dir);
    let read = |name: &str| std::fs::read_to_string(model_path.join(name));
    let onnx = OnnxScorer::load_file(
        &model_path.join("lm_step.ort"),
        &read("model.json")?,
        &read("vocab.json")?,
        2,
        false,
    )?;
    let shared_inner = Arc::new(Mutex::new(onnx));
    let shared_scorer = SharedOnnxScorer::new(Arc::clone(&shared_inner));
    let sentence_scorer = shared_scorer.sentence_scorer().ok_or("no sentence_scorer")?;

    let mut session = Session::new(&options)?;
    session.set_sentence_scorer(Some(sentence_scorer));

    let kb = qwerty_keyboard();
    let warmup = synth_stroke(&kb, "ni'hao", false);
    let _ = session.glide(&kb, &warmup);
    session.command(Command::Cancel)?;

    println!("=== iOS ONNX 26 键滑行实测: model={model_dir} ===");
    println!("[provenance] {}", session.glide_runtime_provenance());

    // 1. daily/center
    let mut top1 = 0usize;
    let mut top3 = 0usize;
    let mut top10 = 0usize;
    let mut commit_ms = Vec::new();
    let mut preview_ms = Vec::new();
    let mut daily_errors = 0usize;
    let mut daily_unhandled = 0usize;
    let mut daily_empty = 0usize;
    let mut profile_rows: Vec<(String, f64, msime_engine::GlideProfileSample)> = Vec::new();
    let mut preview_profile_rows: Vec<(String, f64, msime_engine::GlideProfileSample)> = Vec::new();
    for &(reading, expected) in DAILY_WORDS {
        session.command(Command::Cancel)?;
        session.reset_context();
        session.set_rescoring_context("");
        let pts = synth_stroke(&kb, reading, false);
        let mid = (pts.len() * 3) / 4;
        if diagnose {
            msime_engine::reset_glide_profile();
        }
        let t0 = Instant::now();
        if session.preview_glide(&kb, &pts[..mid.max(2)], &[]).is_err() {
            daily_errors += 1;
        }
        let pv_ms = t0.elapsed().as_secs_f64() * 1000.0;
        preview_ms.push(pv_ms);
        if diagnose {
            let prof = msime_engine::take_glide_profile();
            preview_profile_rows.push((format!("preview:{reading}({expected})"), pv_ms, prof));
        }

        if diagnose {
            msime_engine::reset_glide_profile();
        }
        let t1 = Instant::now();
        match session.glide(&kb, &pts) {
            Ok(res) if !res.handled => daily_unhandled += 1,
            Err(_) => daily_errors += 1,
            _ => {}
        }
        let total_ms = t1.elapsed().as_secs_f64() * 1000.0;
        commit_ms.push(total_ms);
        if diagnose {
            let prof = msime_engine::take_glide_profile();
            profile_rows.push((format!("daily:{reading}({expected})"), total_ms, prof));
        }
        let snap = session.snapshot()?;
        if snap.candidates.is_empty() {
            daily_empty += 1;
        }
        let rank = snap.candidates.iter().position(|c| c == expected);
        if rank == Some(0) {
            top1 += 1;
        } else if diagnose {
            let top5: Vec<&str> = snap.candidates.iter().take(5).map(String::as_str).collect();
            println!(
                "  [S4.3 daily miss] {reading} ({expected}): preedit={} got={top5:?} rank={:?}",
                snap.preedit,
                rank.map(|r| r + 1)
            );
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

    // 2. context/24 primed
    let mut ctx_top1 = 0usize;
    let mut ctx_top3 = 0usize;
    let mut ctx_top10 = 0usize;
    let mut ctx_commit_ms = Vec::new();
    let mut ctx_preview_ms = Vec::new();
    let mut misses = Vec::new();
    let mut ctx_errors = 0usize;
    let mut ctx_unhandled = 0usize;
    let mut ctx_empty = 0usize;
    for &(ctx, reading, expected, cut) in CONTEXT_PAIRS {
        session.command(Command::Cancel)?;
        session.reset_context();
        session.set_rescoring_context(ctx);
        shared_inner.lock().unwrap().prime_context(ctx);

        let pts = synth_stroke(&kb, reading, cut);
        let mid = (pts.len() * 3) / 4;
        let t0 = Instant::now();
        if session.preview_glide(&kb, &pts[..mid.max(2)], &[]).is_err() {
            ctx_errors += 1;
        }
        ctx_preview_ms.push(t0.elapsed().as_secs_f64() * 1000.0);

        if diagnose {
            msime_engine::reset_glide_profile();
        }
        let t1 = Instant::now();
        match session.glide(&kb, &pts) {
            Ok(res) if !res.handled => ctx_unhandled += 1,
            Err(_) => ctx_errors += 1,
            _ => {}
        }
        let total_ms = t1.elapsed().as_secs_f64() * 1000.0;
        ctx_commit_ms.push(total_ms);
        if diagnose {
            let prof = msime_engine::take_glide_profile();
            profile_rows.push((format!("ctx:{reading}({expected})"), total_ms, prof));
        }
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

    // 3. multi-stroke/16 + pop_last_glide_stroke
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
            let pts = synth_stroke(&kb, reading, false);
            if diagnose && idx + 1 == strokes.len() {
                msime_engine::reset_glide_profile();
            }
            let t0 = Instant::now();
            match session.glide(&kb, &pts) {
                Ok(res) if !res.handled => ms_unhandled += 1,
                Err(_) => ms_errors += 1,
                _ => {}
            }
            let elapsed_ms = t0.elapsed().as_secs_f64() * 1000.0;
            if idx + 1 == strokes.len() {
                ms_last_ms.push(elapsed_ms);
                if diagnose {
                    let prof = msime_engine::take_glide_profile();
                    profile_rows.push((format!("ms:{expected}({reading})"), elapsed_ms, prof));
                }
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

    // 在原有计时和命中率统计结束后单独对照同音词，避免预热缓存改变基准。
    let contrasts = [
        ("这款工具非常", "实用"),
        ("这个软件很", "实用"),
        ("简单又", "实用"),
        ("请放心", "使用"),
        ("我经常", "使用"),
        ("可以直接", "使用"),
    ];
    let points = synth_stroke(&kb, "shi'yong", false);
    let mut hits = 0;
    for (ctx, expected) in contrasts {
        session.command(Command::Cancel)?;
        session.reset_context();
        session.set_rescoring_context(ctx);
        shared_inner.lock().unwrap().prime_context(ctx);
        session.glide(&kb, &points)?;
        let snapshot = session.snapshot()?;
        let first = snapshot.candidates.first().map(String::as_str);
        if first == Some(expected) {
            hits += 1;
        } else {
            println!("  同音词未命中 {ctx} + {expected}，首选 {first:?}");
        }
    }
    println!("[shi'yong] Top1={hits}/{}", contrasts.len());

    if diagnose {
        profile_rows.sort_by(|a, b| b.1.total_cmp(&a.1));
        println!("--- [S3.1 26键最慢笔画分段拆解 Top 12] ---");
        for (label, total_ms, p) in profile_rows.iter().take(12) {
            println!(
                "  {label}: total={total_ms:.2}ms | matcher={:.2}ms beam={:.2}ms(hurry={},hard={}) lex_reg={:.2}ms(buckets={},evals={},to={}) lex_long={:.2}ms(evals={},overlap={},to={}) comp={:.2}ms dict={:.2}ms post={:.2}ms rerank={:.2}ms",
                p.matcher_ms,
                p.beam_ms,
                p.beam_hit_hurry,
                p.beam_hit_hard,
                p.lex_regular_ms,
                p.lex_buckets,
                p.lex_regular_evals,
                p.lex_regular_timed_out,
                p.lex_long_ms,
                p.lex_long_evals,
                p.lex_long_overlap_evals,
                p.lex_long_timed_out,
                p.compositional_ms,
                p.dict_rank_ms,
                p.post_decode_ms,
                p.rerank_ms
            );
        }
        preview_profile_rows.sort_by(|a, b| b.1.total_cmp(&a.1));
        println!("--- [S2 日常预览最慢分段拆解 Top 8] ---");
        for (label, total_ms, p) in preview_profile_rows.iter().take(8) {
            println!(
                "  {label}: total={total_ms:.2}ms | matcher={:.2}ms beam={:.2}ms lex_reg={:.2}ms dict={:.2}ms rerank={:.2}ms",
                p.matcher_ms, p.beam_ms, p.lex_regular_ms, p.dict_rank_ms, p.rerank_ms
            );
        }
    }

    let _ = std::fs::remove_dir_all(&state_dir);
    Ok(())
}
