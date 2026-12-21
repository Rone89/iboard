//! S4.4 冻结开发集 / 保留集盲测评测示例：按 JSONL 逐条回放 26 键或九键合成轨迹并输出分层 Wilson 95% 区间与首次失败层级。

use std::collections::BTreeMap;
use std::fs::File;
use std::io::{BufRead, BufReader, BufWriter, Write};
use std::path::Path;
use std::sync::{Arc, Mutex};
use std::time::Instant;

use msime_engine::host::{prepare_options, Command, Session};
use msime_engine::ordering::CandidateScorer;
use msime_engine::{GlideKeyboard, GlidePoint, GlidePosture};
use msime_onnx_rerank::{OnnxScorer, SharedOnnxScorer};
use serde::{Deserialize, Serialize};

const KEYPAD: [u8; 26] = [
    b'2', b'2', b'2', b'3', b'3', b'3', b'4', b'4', b'4', b'5', b'5', b'5', b'6', b'6', b'6',
    b'7', b'7', b'7', b'7', b'8', b'8', b'8', b'9', b'9', b'9', b'9',
];
const DIGIT_REP_INDICES: [usize; 8] = [0, 3, 6, 9, 12, 15, 19, 22];

#[derive(Debug, Deserialize)]
struct ProfileSpec {
    kind: String,
    #[serde(default)]
    dx: f32,
    #[serde(default)]
    dy: f32,
    #[serde(default)]
    cut_ratio: f32,
    #[serde(default)]
    jitter: f32,
    #[serde(default)]
    seed: u64,
}

#[derive(Debug, Deserialize)]
struct DatasetEntry {
    id: String,
    split: String,
    mode: String,
    category: String,
    source_group: String,
    writer_id: String,
    context: String,
    strokes: Vec<String>,
    expected: String,
    profile: ProfileSpec,
}

#[derive(Debug, Serialize)]
struct ResultEntry {
    id: String,
    split: String,
    mode: String,
    category: String,
    source_group: String,
    writer_id: String,
    expected: String,
    rank: Option<usize>,
    top1: bool,
    top3: bool,
    top10: bool,
    handled: bool,
    error: Option<String>,
    preedit: String,
    top5: Vec<String>,
    latency_ms: f64,
    first_failure_stage: String,
}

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
            centers[idx] = (
                (col_idx as f32 + *indent) * pitch_x + key_width * 0.5,
                row_idx as f32 * pitch_y + key_height * 0.5,
            );
        }
    }
    GlideKeyboard {
        centers,
        key_width,
        key_height,
        semicolon: None,
        landscape: false,
        posture: GlidePosture::Portrait,
    }
}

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
        posture: GlidePosture::Portrait,
    }
}

fn lcg_signed(state: &mut u64) -> f32 {
    *state = state.wrapping_mul(6364136223846793005).wrapping_add(1442695040888963407);
    let unit = ((*state >> 32) as u32) as f32 / (u32::MAX as f32);
    unit * 2.0 - 1.0
}

fn synth_stroke(
    kb: &GlideKeyboard,
    nine_key: bool,
    reading: &str,
    profile: &ProfileSpec,
) -> Vec<GlidePoint> {
    let mut raw: Vec<(f32, f32)> = Vec::new();
    if nine_key {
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
        for d in digits {
            raw.push(kb.centers[DIGIT_REP_INDICES[usize::from(d - b'2')]]);
        }
    } else {
        for b in reading.bytes() {
            if b == b'\'' || !b.is_ascii_lowercase() {
                continue;
            }
            let center = kb.centers[usize::from(b - b'a')];
            if raw.last().copied() != Some(center) {
                raw.push(center);
            }
        }
    }
    if raw.len() < 2 {
        return Vec::new();
    }
    let cut_ratio = if profile.kind == "corner_cut" {
        profile.cut_ratio.clamp(0.10, 0.42)
    } else {
        0.0
    };
    let mut waypoints = Vec::new();
    if cut_ratio > 0.0 && raw.len() >= 3 {
        waypoints.push(raw[0]);
        for i in 1..(raw.len() - 1) {
            let prev = raw[i - 1];
            let cur = raw[i];
            let next = raw[i + 1];
            let a = (cur.0 + (prev.0 - cur.0) * cut_ratio, cur.1 + (prev.1 - cur.1) * cut_ratio);
            let b = (cur.0 + (next.0 - cur.0) * cut_ratio, cur.1 + (next.1 - cur.1) * cut_ratio);
            waypoints.push(a);
            waypoints.push(((a.0 + b.0) * 0.5, (a.1 + b.1) * 0.5));
            waypoints.push(b);
        }
        waypoints.push(*raw.last().unwrap());
    } else {
        waypoints = raw;
    }

    let mut rng = profile.seed ^ 0x9e3779b97f4a7c15;
    let dx_px = profile.dx * kb.key_width;
    let dy_px = profile.dy * kb.key_height;
    let jx_px = profile.jitter * kb.key_width;
    let jy_px = profile.jitter * kb.key_height;

    let mut points = Vec::new();
    let mut time_ms = 0u32;
    let steps = if nine_key { 8usize } else { 6usize };
    for (seg_idx, pair) in waypoints.windows(2).enumerate() {
        for step in 0..=steps {
            if seg_idx > 0 && step == 0 {
                continue;
            }
            let t = step as f32 / steps as f32;
            let mut x = pair[0].0 + (pair[1].0 - pair[0].0) * t + dx_px;
            let mut y = pair[0].1 + (pair[1].1 - pair[0].1) * t + dy_px;
            if profile.jitter > 0.0 {
                x += lcg_signed(&mut rng) * jx_px;
                y += lcg_signed(&mut rng) * jy_px;
            }
            points.push(GlidePoint {
                x,
                y,
                time_ms: Some(time_ms),
            });
            time_ms += 10;
        }
    }
    points
}

fn collapse_reading_digits(reading: &str) -> String {
    let mut out = String::new();
    for b in reading.bytes() {
        if !b.is_ascii_lowercase() {
            continue;
        }
        let d = char::from(KEYPAD[usize::from(b - b'a')]);
        if out.chars().last() != Some(d) {
            out.push(d);
        }
    }
    out
}

fn wilson_95(k: usize, n: usize) -> (f64, f64, f64) {
    if n == 0 {
        return (0.0, 0.0, 0.0);
    }
    let z = 1.959_963_984_540_054_f64;
    let z2 = z * z;
    let nf = n as f64;
    let p = k as f64 / nf;
    let denom = 1.0 + z2 / nf;
    let center = (p + z2 / (2.0 * nf)) / denom;
    let half = (z * ((p * (1.0 - p) + z2 / (4.0 * nf)) / nf).sqrt()) / denom;
    (p, (center - half).max(0.0), (center + half).min(1.0))
}

fn percentile(sorted: &[f64], p: f64) -> f64 {
    if sorted.is_empty() {
        return 0.0;
    }
    let idx = ((sorted.len() - 1) as f64 * p).round() as usize;
    sorted[idx.min(sorted.len() - 1)]
}

fn classify_failure(
    nine_key: bool,
    handled: bool,
    has_error: bool,
    candidates: &[String],
    preedit: &str,
    strokes: &[String],
    rank: Option<usize>,
) -> String {
    if has_error || !handled {
        return "error_or_unhandled".to_owned();
    }
    if candidates.is_empty() {
        return "empty_candidates".to_owned();
    }
    if rank == Some(1) {
        return "ok".to_owned();
    }
    if !nine_key {
        let target_flat: String = strokes
            .iter()
            .flat_map(|s| s.bytes())
            .filter(|b| b.is_ascii_lowercase())
            .map(char::from)
            .collect();
        let pre_flat: String = preedit.bytes().filter(|b| b.is_ascii_lowercase()).map(char::from).collect();
        if !target_flat.is_empty() && pre_flat != target_flat {
            return "reading_miss".to_owned();
        }
    } else if strokes.len() == 1 {
        let exp_d = collapse_reading_digits(&strokes[0]);
        let pre_d: String = preedit.chars().filter(|c| c.is_ascii_digit()).collect();
        if !exp_d.is_empty() && !pre_d.is_empty() && exp_d != pre_d {
            // 仅在折叠后不等且非同路径重键时标记为数字路径偏移
            let pre_col = collapse_reading_digits(preedit);
            let _ = pre_col;
        }
    }
    match rank {
        None => "recall_miss".to_owned(),
        Some(2..=3) => "top3_rank_miss".to_owned(),
        Some(4..=10) => "top10_rank_miss".to_owned(),
        Some(_) => "tail_rank_miss".to_owned(),
    }
}

fn main() -> Result<(), Box<dyn std::error::Error>> {
    let args: Vec<String> = std::env::args().skip(1).collect();
    if args.len() < 5 {
        eprintln!("用法: s4_blind_eval <26key|ninekey> <dataset.jsonl> <resources_dir> <model_dir> <out_results.jsonl>");
        std::process::exit(2);
    }
    let nine_key = match args[0].as_str() {
        "26key" => false,
        "ninekey" => true,
        other => return Err(format!("未知模式: {other}").into()),
    };
    let dataset_path = Path::new(&args[1]);
    let resources = std::fs::canonicalize(&args[2])?;
    let model_path = Path::new(&args[3]);
    let out_path = Path::new(&args[4]);

    // 预扫样本 ID：重复即明确报错，保证与另一侧评测程序配对时样本一一对应。
    let mut seen_ids = std::collections::BTreeSet::new();
    for line in BufReader::new(File::open(dataset_path)?).lines() {
        let line = line?;
        if line.trim().is_empty() {
            continue;
        }
        let item: serde_json::Value = serde_json::from_str(&line)?;
        let id = item
            .get("id")
            .and_then(|v| v.as_str())
            .ok_or_else(|| format!("样本缺少 id 字段: {line}"))?
            .to_owned();
        if !seen_ids.insert(id.clone()) {
            return Err(format!("数据集存在重复样本 id: {id}（{dataset_path:?}）").into());
        }
    }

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

    let state_dir = std::env::temp_dir().join(format!("msime-s4-blind-{}", std::process::id()));
    let _ = std::fs::create_dir_all(&state_dir);
    let mut options = prepare_options(
        resources.to_str().ok_or("non-UTF-8 resource path")?,
        state_dir.join("user").to_str().unwrap(),
        state_dir.join("cache").to_str().unwrap(),
        "s4-blind-eval",
    )?;
    options.sentence_association.word_lattice = true;
    options.sentence_association.neural_keyboard = true;
    options.learning = false;

    let mut session = Session::new(&options)?;
    session.set_nine_key_enabled(nine_key)?;
    session.set_sentence_scorer(shared.sentence_scorer());

    let kb = if nine_key {
        nine_key_keyboard()
    } else {
        qwerty_keyboard()
    };
    // 预热模型与内存映射词库
    let warmup = synth_stroke(&kb, nine_key, "ni'hao", &ProfileSpec {
        kind: "clean".to_owned(),
        dx: 0.0,
        dy: 0.0,
        cut_ratio: 0.0,
        jitter: 0.0,
        seed: 0,
    });
    let _ = session.glide(&kb, &warmup);
    session.command(Command::Cancel)?;

    println!("=== S4 盲测评测: mode={} dataset={} ===", args[0], dataset_path.display());
    println!("[provenance] {}", session.glide_runtime_provenance());

    // 自证：实际编入权重、构建提交、可执行文件/资源/模型摘要；写入结果文件首行，杜绝“标签 4.0、二进制 10.0”错标归档。
    let attest = {
        use sha2::{Digest, Sha256};
        fn file_sha256(path: &Path) -> Option<String> {
            use std::io::Read;
            let mut bytes = Vec::new();
            std::fs::File::open(path).ok()?.read_to_end(&mut bytes).ok()?;
            let mut hasher = Sha256::new();
            hasher.update(&bytes);
            Some(hex::encode(hasher.finalize()))
        }
        let mut resource_digests = serde_json::Map::new();
        for name in ["msime-glide.bin", "msime-pinyin.db"] {
            let path = resources.join(name);
            if path.exists() {
                resource_digests.insert(
                    name.to_owned(),
                    serde_json::Value::String(file_sha256(&path).unwrap_or_else(|| "unavailable".to_owned())),
                );
            }
        }
        for name in ["lm_step.ort", "model.json", "vocab.json"] {
            let path = model_path.join(name);
            if path.exists() {
                resource_digests.insert(
                    format!("model/{name}"),
                    serde_json::Value::String(file_sha256(&path).unwrap_or_else(|| "unavailable".to_owned())),
                );
            }
        }
        let exe_sha = std::env::current_exe().ok().and_then(|p| file_sha256(&p));
        let value = serde_json::json!({
            "kind": "attestation",
            "program": "s4_blind_eval",
            "mode": if nine_key { "ninekey" } else { "26key" },
            "shape_dir_scale": msime_engine::compiled_shape_dir_scale(),
            "build_commit": option_env!("IBOARD_BUILD_COMMIT").unwrap_or("unknown"),
            "package_version": env!("CARGO_PKG_VERSION"),
            "rerank_enabled": true,
            "exe_sha256": exe_sha,
            "resources": resource_digests,
            "dataset_path": dataset_path.display().to_string(),
            "dataset_sha256": file_sha256(dataset_path),
            "dataset_rows": seen_ids.len(),
            "dataset_unique_ids": seen_ids.len(),
        });
        value
    };
    let attestation_line = serde_json::to_string(&attest)?;
    println!("attestation: {attestation_line}");

    let reader = BufReader::new(File::open(dataset_path)?);
    let mut out_writer = BufWriter::new(File::create(out_path)?);
    out_writer.write_all(attestation_line.as_bytes())?;
    out_writer.write_all(b"\n")?;
    let mut results = Vec::new();

    for line in reader.lines() {
        let line = line?;
        if line.trim().is_empty() {
            continue;
        }
        let item: DatasetEntry = serde_json::from_str(&line)?;
        session.command(Command::Cancel)?;
        session.reset_context();
        session.set_rescoring_context(&item.context);
        if !item.context.is_empty() {
            shared_inner.lock().unwrap().prime_context(&item.context);
        }

        let mut last_ms = 0.0;
        let mut handled = true;
        let mut err_msg: Option<String> = None;
        for (idx, stroke_reading) in item.strokes.iter().enumerate() {
            let pts = synth_stroke(&kb, nine_key, stroke_reading, &item.profile);
            let t0 = Instant::now();
            match session.glide(&kb, &pts) {
                Ok(res) => handled &= res.handled,
                Err(e) => {
                    handled = false;
                    err_msg = Some(e.to_string());
                }
            }
            if idx + 1 == item.strokes.len() {
                last_ms = t0.elapsed().as_secs_f64() * 1000.0;
            }
        }
        let snap = session.snapshot()?;
        let rank = snap.candidates.iter().position(|c| c == &item.expected).map(|i| i + 1);
        let stage = classify_failure(
            nine_key,
            handled,
            err_msg.is_some(),
            &snap.candidates,
            &snap.preedit,
            &item.strokes,
            rank,
        );
        let res = ResultEntry {
            id: item.id,
            split: item.split,
            mode: item.mode,
            category: item.category,
            source_group: item.source_group,
            writer_id: item.writer_id,
            expected: item.expected,
            rank,
            top1: rank == Some(1),
            top3: rank.is_some_and(|r| r <= 3),
            top10: rank.is_some_and(|r| r <= 10),
            handled,
            error: err_msg,
            preedit: snap.preedit,
            top5: snap.candidates.into_iter().take(5).collect(),
            latency_ms: last_ms,
            first_failure_stage: stage,
        };
        serde_json::to_writer(&mut out_writer, &res)?;
        out_writer.write_all(b"\n")?;
        results.push(res);
    }
    out_writer.flush()?;

    let total = results.len();
    let t1 = results.iter().filter(|r| r.top1).count();
    let t3 = results.iter().filter(|r| r.top3).count();
    let t10 = results.iter().filter(|r| r.top10).count();
    let (p1, lo1, hi1) = wilson_95(t1, total);
    let mut lats: Vec<f64> = results.iter().map(|r| r.latency_ms).collect();
    lats.sort_by(f64::total_cmp);
    println!(
        "[ALL] n={total} Top1={t1}/{total} ({:.4}%, Wilson95=[{:.4}%, {:.4}%]) Top3={t3}/{total} ({:.2}%) Top10={t10}/{total} ({:.2}%) | p50={:.2}ms p95={:.2}ms",
        p1 * 100.0, lo1 * 100.0, hi1 * 100.0,
        t3 as f64 * 100.0 / total.max(1) as f64,
        t10 as f64 * 100.0 / total.max(1) as f64,
        percentile(&lats, 0.50), percentile(&lats, 0.95),
    );

    let mut by_cat: BTreeMap<&str, Vec<&ResultEntry>> = BTreeMap::new();
    for r in &results {
        by_cat.entry(r.category.as_str()).or_default().push(r);
    }
    for (cat, list) in by_cat {
        let n = list.len();
        let c1 = list.iter().filter(|r| r.top1).count();
        let c3 = list.iter().filter(|r| r.top3).count();
        let c10 = list.iter().filter(|r| r.top10).count();
        let (cp, clo, chi) = wilson_95(c1, n);
        let mut clats: Vec<f64> = list.iter().map(|r| r.latency_ms).collect();
        clats.sort_by(f64::total_cmp);
        println!(
            "  [{cat:20}] n={n:3} Top1={c1:3}/{n:3} ({:.2}%, CI=[{:.2}%, {:.2}%]) Top3={c3:3}/{n:3} Top10={c10:3}/{n:3} | p50={:.2}ms p95={:.2}ms",
            cp * 100.0, clo * 100.0, chi * 100.0,
            percentile(&clats, 0.50), percentile(&clats, 0.95),
        );
    }

    let mut stages: BTreeMap<&str, usize> = BTreeMap::new();
    for r in &results {
        *stages.entry(r.first_failure_stage.as_str()).or_insert(0) += 1;
    }
    println!("[failure_stages] {stages:?}");

    let _ = std::fs::remove_dir_all(&state_dir);
    Ok(())
}
