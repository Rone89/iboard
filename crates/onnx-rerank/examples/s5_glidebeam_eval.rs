//! S5.2 GlideBeam 26 键全拼受控对照评测（A 内置 / B 外部读音 / C 低置信度内置补召回）。
//!
//! 固定数据集（`s4-dataset-v1`）、合成轨迹参数、汉字词库与 ONNX 神经重排，
//! 仅替换输入给会话的滑行路径（A 内置 vs B GlideBeam vs C 低置信度补召回）。

use std::collections::{BTreeMap, HashMap};
use std::fs::File;
use std::io::{BufRead, BufReader};
use std::path::Path;
use std::sync::{Arc, Mutex};
use std::time::Instant;

use msime_engine::host::{prepare_options, Command, Session};
use msime_engine::ordering::CandidateScorer;
use msime_engine::{GlideKeyboard, GlidePoint, GlidePosture};
use msime_onnx_rerank::{OnnxScorer, SharedOnnxScorer};
use serde::Deserialize;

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
    category: String,
    context: String,
    strokes: Vec<String>,
    expected: String,
    profile: ProfileSpec,
}

#[derive(Debug, Deserialize)]
struct SimExport {
    strokes: Vec<SimStroke>,
}

#[derive(Debug, Deserialize)]
struct SimStroke {
    id: String,
    stroke_idx: usize,
    readings: Vec<String>,
    scores: Vec<f32>,
    gb_decode_ms: f64,
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum Arm {
    BuiltinA,
    GlideBeamB,
    SupplementC,
}

struct SampleOutcome {
    category: String,
    top1: bool,
    top3: bool,
    top10: bool,
    reading_top1: bool,
    reading_top5: bool,
    rust_ms: f64,
    gb_ms: f64,
    e2e_ms: f64,
    gb_empty: bool,
    supp_triggered: bool,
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

fn lcg_signed(state: &mut u64) -> f32 {
    *state = state
        .wrapping_mul(6364136223846793005)
        .wrapping_add(1442695040888963407);
    let unit = ((*state >> 32) as u32) as f32 / (u32::MAX as f32);
    unit * 2.0 - 1.0
}

fn synth_stroke(kb: &GlideKeyboard, reading: &str, profile: &ProfileSpec) -> Vec<GlidePoint> {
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

    let mut rng = profile.seed ^ 0x9e3779b97f4a7c15;
    let dx_px = profile.dx * kb.key_width;
    let dy_px = profile.dy * kb.key_height;
    let jx_px = profile.jitter * kb.key_width;
    let jy_px = profile.jitter * kb.key_height;

    let mut points = Vec::new();
    let mut time_ms = 0u32;
    let steps = 6usize;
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

fn flat_ascii(s: &str) -> String {
    s.bytes()
        .filter(|b| b.is_ascii_lowercase())
        .map(char::from)
        .collect()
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

/// 精确双侧 McNemar p 值（基于二项分布概率质量之和）。
fn exact_mcnemar_p(wins: usize, losses: usize) -> f64 {
    let n = wins + losses;
    if n == 0 {
        return 1.0;
    }
    let k = wins.min(losses);
    let mut cdf = 0.0f64;
    // 用对数伽马或递推二项系数避免溢出。
    let mut comb = 1.0f64;
    let pow_half = 0.5f64.powi(n as i32);
    for i in 0..=k {
        if i > 0 {
            comb *= (n - i + 1) as f64 / i as f64;
        }
        cdf += comb * pow_half;
    }
    (2.0 * cdf).min(1.0)
}

fn is_low_confidence(readings: &[String], scores: &[f32], margin_tau: f32) -> bool {
    if readings.is_empty() {
        return true;
    }
    if scores.len() >= 2 && (scores[0] - scores[1]) < margin_tau {
        return true;
    }
    false
}

fn evaluate_arm(
    arm: Arm,
    entries: &[DatasetEntry],
    sim_map: &HashMap<(String, usize), &SimStroke>,
    session: &mut Session,
    shared_inner: &Arc<Mutex<OnnxScorer>>,
    kb: &GlideKeyboard,
    margin_tau: f32,
) -> Result<Vec<SampleOutcome>, Box<dyn std::error::Error>> {
    let mut outcomes = Vec::with_capacity(entries.len());
    for item in entries {
        session.command(Command::Cancel)?;
        session.reset_context();
        session.set_rescoring_context(&item.context);
        if !item.context.is_empty() {
            shared_inner.lock().unwrap().prime_context(&item.context);
        }

        let mut last_rust_ms = 0.0;
        let mut last_gb_ms = 0.0;
        let mut all_gb_top1 = true;
        let mut all_gb_top5 = true;
        let mut last_gb_empty = false;
        let mut last_supp = false;

        for (idx, stroke_reading) in item.strokes.iter().enumerate() {
            let pts = synth_stroke(kb, stroke_reading, &item.profile);
            let sim = sim_map
                .get(&(item.id.clone(), idx))
                .ok_or_else(|| format!("missing sim export for {} stroke {}", item.id, idx))?;
            let target_flat = flat_ascii(stroke_reading);
            let hit1 = sim
                .readings
                .first()
                .is_some_and(|r| flat_ascii(r) == target_flat);
            let hit5 = sim
                .readings
                .iter()
                .take(5)
                .any(|r| flat_ascii(r) == target_flat);
            all_gb_top1 &= hit1;
            all_gb_top5 &= hit5;

            let t0 = Instant::now();
            let (gb_used_ms, supp_now) = match arm {
                Arm::BuiltinA => {
                    let _ = session.glide(kb, &pts)?;
                    (0.0, false)
                }
                Arm::GlideBeamB => {
                    let _ = session.glide_with_readings_and_scores(
                        kb,
                        &pts,
                        &sim.readings,
                        &sim.scores,
                    )?;
                    (sim.gb_decode_ms, false)
                }
                Arm::SupplementC => {
                    if is_low_confidence(&sim.readings, &sim.scores, margin_tau) {
                        // 外部读音低置信度时直接交由内置几何路径单次接管，不再二次解码。
                        let _ = session.glide(kb, &pts)?;
                        (sim.gb_decode_ms, true)
                    } else {
                        let _ = session.glide_with_readings_and_scores(
                            kb,
                            &pts,
                            &sim.readings,
                            &sim.scores,
                        )?;
                        (sim.gb_decode_ms, false)
                    }
                }
            };
            let rust_ms = t0.elapsed().as_secs_f64() * 1000.0;
            if idx + 1 == item.strokes.len() {
                last_rust_ms = rust_ms;
                last_gb_ms = gb_used_ms;
                last_gb_empty = sim.readings.is_empty();
                last_supp = supp_now;
            }
        }

        let snap = session.snapshot()?;
        let rank = snap
            .candidates
            .iter()
            .position(|c| c == &item.expected)
            .map(|i| i + 1);
        let expected_flat: String = item.strokes.iter().map(|s| flat_ascii(s)).collect();
        let pre_flat = flat_ascii(&snap.preedit);
        let (reading_top1, reading_top5) = match arm {
            Arm::BuiltinA => {
                let hit = !expected_flat.is_empty() && pre_flat == expected_flat;
                (hit, hit)
            }
            Arm::GlideBeamB | Arm::SupplementC => (all_gb_top1, all_gb_top5),
        };
        outcomes.push(SampleOutcome {
            category: item.category.clone(),
            top1: rank == Some(1),
            top3: rank.is_some_and(|r| r <= 3),
            top10: rank.is_some_and(|r| r <= 10),
            reading_top1,
            reading_top5,
            rust_ms: last_rust_ms,
            gb_ms: last_gb_ms,
            e2e_ms: last_rust_ms + last_gb_ms,
            gb_empty: last_gb_empty,
            supp_triggered: last_supp,
        });
    }
    Ok(outcomes)
}

fn summarize(label: &str, outcomes: &[SampleOutcome], baseline: Option<&[SampleOutcome]>) {
    let n = outcomes.len();
    let t1 = outcomes.iter().filter(|o| o.top1).count();
    let t3 = outcomes.iter().filter(|o| o.top3).count();
    let t10 = outcomes.iter().filter(|o| o.top10).count();
    let r1 = outcomes.iter().filter(|o| o.reading_top1).count();
    let r5 = outcomes.iter().filter(|o| o.reading_top5).count();
    let (p1, lo1, hi1) = wilson_95(t1, n);
    let mut rust_l: Vec<f64> = outcomes.iter().map(|o| o.rust_ms).collect();
    let mut gb_l: Vec<f64> = outcomes.iter().map(|o| o.gb_ms).collect();
    let mut e2e_l: Vec<f64> = outcomes.iter().map(|o| o.e2e_ms).collect();
    rust_l.sort_by(f64::total_cmp);
    gb_l.sort_by(f64::total_cmp);
    e2e_l.sort_by(f64::total_cmp);
    let gb_empty_cnt = outcomes.iter().filter(|o| o.gb_empty).count();
    let supp_cnt = outcomes.iter().filter(|o| o.supp_triggered).count();

    let pair_str = if let Some(base) = baseline {
        let mut wins = 0usize;
        let mut losses = 0usize;
        for (a, b) in base.iter().zip(outcomes.iter()) {
            match (a.top1, b.top1) {
                (false, true) => wins += 1,
                (true, false) => losses += 1,
                _ => {}
            }
        }
        format!(
            " | vsA +{wins}/-{losses} McNemar p={:.4}",
            exact_mcnemar_p(wins, losses)
        )
    } else {
        String::new()
    };

    println!(
        "[{label}] n={n} Top1={t1}/{n} ({:.2}%, CI=[{:.2}%, {:.2}%]) Top3={t3}/{n} ({:.2}%) Top10={t10}/{n} ({:.2}%) | Reading1={r1}/{n} ({:.2}%) Reading5={r5}/{n} ({:.2}%) | rust(p50={:.2},p95={:.2}) gb(p50={:.2},p95={:.2}) e2e(p50={:.2},p95={:.2},first={:.2})ms | gb_empty={gb_empty_cnt} supp={supp_cnt}{pair_str}",
        p1 * 100.0,
        lo1 * 100.0,
        hi1 * 100.0,
        t3 as f64 * 100.0 / n.max(1) as f64,
        t10 as f64 * 100.0 / n.max(1) as f64,
        r1 as f64 * 100.0 / n.max(1) as f64,
        r5 as f64 * 100.0 / n.max(1) as f64,
        percentile(&rust_l, 0.50),
        percentile(&rust_l, 0.95),
        percentile(&gb_l, 0.50),
        percentile(&gb_l, 0.95),
        percentile(&e2e_l, 0.50),
        percentile(&e2e_l, 0.95),
        outcomes.first().map_or(0.0, |o| o.e2e_ms),
    );
}

fn summarize_by_category(label: &str, outcomes: &[SampleOutcome]) {
    let mut by_cat: BTreeMap<&str, Vec<&SampleOutcome>> = BTreeMap::new();
    for o in outcomes {
        by_cat.entry(o.category.as_str()).or_default().push(o);
    }
    for (cat, list) in by_cat {
        let n = list.len();
        let t1 = list.iter().filter(|o| o.top1).count();
        let t3 = list.iter().filter(|o| o.top3).count();
        let r5 = list.iter().filter(|o| o.reading_top5).count();
        let mut e2e: Vec<f64> = list.iter().map(|o| o.e2e_ms).collect();
        e2e.sort_by(f64::total_cmp);
        println!(
            "  [{label}::{cat:16}] n={n:3} Top1={t1:3}/{n:3} ({:5.2}%) Top3={t3:3}/{n:3} R5={r5:3}/{n:3} e2e_p50={:5.2} p95={:5.2}ms",
            t1 as f64 * 100.0 / n.max(1) as f64,
            percentile(&e2e, 0.50),
            percentile(&e2e, 0.95),
        );
    }
}

fn load_entries(path: &Path) -> Result<Vec<DatasetEntry>, Box<dyn std::error::Error>> {
    let reader = BufReader::new(File::open(path)?);
    let mut entries = Vec::new();
    for line in reader.lines() {
        let line = line?;
        if line.trim().is_empty() {
            continue;
        }
        entries.push(serde_json::from_str(&line)?);
    }
    Ok(entries)
}

fn main() -> Result<(), Box<dyn std::error::Error>> {
    let args: Vec<String> = std::env::args().skip(1).collect();
    if args.len() < 4 {
        eprintln!(
            "用法: s5_glidebeam_eval <dataset.jsonl> <sim_export.json> <resources_dir> <model_dir> [--margin <tau>]"
        );
        std::process::exit(2);
    }
    let dataset_path = Path::new(&args[0]);
    let sim_export_path = Path::new(&args[1]);
    let resources = std::fs::canonicalize(&args[2])?;
    let model_path = Path::new(&args[3]);
    let mut margin_tau = 1.0f32;
    let mut i = 4usize;
    while i + 1 < args.len() {
        if args[i] == "--margin" {
            margin_tau = args[i + 1].parse()?;
            i += 2;
        } else {
            i += 1;
        }
    }

    let sim_raw = std::fs::read_to_string(sim_export_path)?;
    let sim_export: SimExport = serde_json::from_str(&sim_raw)?;
    let mut sim_map: HashMap<(String, usize), &SimStroke> = HashMap::new();
    for s in &sim_export.strokes {
        sim_map.insert((s.id.clone(), s.stroke_idx), s);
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

    let state_dir = std::env::temp_dir().join(format!("msime-s5-eval-{}", std::process::id()));
    let _ = std::fs::create_dir_all(&state_dir);
    let mut options = prepare_options(
        resources.to_str().ok_or("non-UTF-8 resource path")?,
        state_dir.join("user").to_str().unwrap(),
        state_dir.join("cache").to_str().unwrap(),
        "s5-glidebeam-eval",
    )?;
    options.sentence_association.word_lattice = true;
    options.sentence_association.neural_keyboard = true;
    options.learning = false;

    let mut session = Session::new(&options)?;
    session.set_nine_key_enabled(false)?;
    session.set_sentence_scorer(shared.sentence_scorer());

    let kb = qwerty_keyboard();
    let warmup = synth_stroke(
        &kb,
        "ni'hao",
        &ProfileSpec {
            kind: "clean".to_owned(),
            dx: 0.0,
            dy: 0.0,
            cut_ratio: 0.0,
            jitter: 0.0,
            seed: 0,
        },
    );
    let _ = session.glide(&kb, &warmup);
    session.command(Command::Cancel)?;

    let entries = load_entries(dataset_path)?;
    println!(
        "=== S5.2 26 键对照评测: dataset={} n={} margin_tau={margin_tau} ===",
        dataset_path.display(),
        entries.len()
    );
    println!("[provenance] {}", session.glide_runtime_provenance());

    let res_a = evaluate_arm(
        Arm::BuiltinA,
        &entries,
        &sim_map,
        &mut session,
        &shared_inner,
        &kb,
        margin_tau,
    )?;
    let res_b = evaluate_arm(
        Arm::GlideBeamB,
        &entries,
        &sim_map,
        &mut session,
        &shared_inner,
        &kb,
        margin_tau,
    )?;
    let res_c = evaluate_arm(
        Arm::SupplementC,
        &entries,
        &sim_map,
        &mut session,
        &shared_inner,
        &kb,
        margin_tau,
    )?;

    summarize("A_Builtin", &res_a, None);
    summarize("B_GlideBeam", &res_b, Some(&res_a));
    summarize("C_Supplement", &res_c, Some(&res_a));
    summarize_by_category("A", &res_a);
    summarize_by_category("B", &res_b);
    summarize_by_category("C", &res_c);

    let _ = std::fs::remove_dir_all(&state_dir);
    Ok(())
}
