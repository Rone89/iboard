//! P2 26 键全拼滑行基线与 `anchor_dp` 几何重排离线对照（只跑指定开发集，不触碰保留集）。
//!
//! 1. 先跑内置 `session.glide` 基线，输出整体/分层 Top-1、Top-3、Top-5、Top-10、延迟 P50/P95 及首次失败层级；
//! 2. 对单笔样本（`strokes.len() == 1`）导出 `decode_quanpin_merged` 有界读音候选池，记录目标读音覆盖率与排名分布；
//! 3. 在同一批有界读音候选上比较内置 `geom_cost`、纯 `anchor_dp` 与融合 `cost - alpha * anchor_dp`
//!    经 `rank_by_dictionary_with_options` 后的读音排名与配对得失（`alpha = 0` 作为对照组）。
//!
//! 用法：
//! `cargo run --release -p msime-engine --example glide26_p2_baseline -- target/p2-eval-resources docs/measurements/2026-12-17-ios-glide/s4-dataset-v1/dev_26key.jsonl`

use std::collections::BTreeMap;
use std::fs::File;
use std::io::{BufRead, BufReader};
use std::time::Instant;

use msime_engine::host::{prepare_options, Command, Session};
use msime_engine::{GlideKeyboard, GlidePoint, GlidePosture};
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
    *state = state.wrapping_mul(6364136223846793005).wrapping_add(1442695040888963407);
    let val = ((*state >> 33) as u32) as f32 / (u32::MAX as f32 * 0.5);
    val * 2.0 - 1.0
}

fn synth_stroke(kb: &GlideKeyboard, reading: &str, profile: &ProfileSpec) -> Vec<GlidePoint> {
    let mut raw = Vec::new();
    for b in reading.bytes() {
        if !b.is_ascii_lowercase() {
            continue;
        }
        let c = kb.centers[usize::from(b - b'a')];
        if raw.last().copied() != Some(c) {
            raw.push(c);
        }
    }
    if raw.len() < 2 {
        return Vec::new();
    }
    let cut_ratio = if profile.kind.contains("cut") {
        profile.cut_ratio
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

fn percentile(sorted: &[f64], p: f64) -> f64 {
    if sorted.is_empty() {
        return 0.0;
    }
    let idx = ((sorted.len() - 1) as f64 * p).round() as usize;
    sorted[idx.min(sorted.len() - 1)]
}

fn main() -> Result<(), Box<dyn std::error::Error>> {
    let args: Vec<String> = std::env::args().collect();
    if args.len() < 3 {
        eprintln!("用法：{} <resources-dir> <dataset.jsonl>", args[0]);
        std::process::exit(2);
    }
    let resources_dir = &args[1];
    let dataset_path = &args[2];
    let state_dir = std::env::temp_dir().join(format!("msime-p2-baseline-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&state_dir);
    std::fs::create_dir_all(&state_dir)?;

    let resources_canon = std::fs::canonicalize(resources_dir)?;
    let resources_str = resources_canon.to_str().ok_or("non-UTF-8 resource path")?;
    let mut opts = prepare_options(
        resources_str,
        state_dir.join("user").to_str().unwrap(),
        state_dir.join("cache").to_str().unwrap(),
        "glide26-p2-baseline",
    )?;
    opts.helpcode_fallback_resources = Some(resources_str.to_owned());
    opts.sentence_association.word_lattice = true;
    opts.sentence_association.neural_keyboard = true;
    opts.learning = false;
    let mut session = Session::new(&opts)?;
    let kb = qwerty_keyboard();
    let warmup = synth_stroke(
        &kb,
        "ni'hao",
        &ProfileSpec { kind: "clean".into(), dx: 0.0, dy: 0.0, cut_ratio: 0.0, jitter: 0.0, seed: 0 },
    );
    let _ = session.glide(&kb, &warmup);
    session.command(Command::Cancel)?;
    let provenance = session.glide_runtime_provenance();
    println!("provenance: {provenance}");
    println!("dataset: {dataset_path}");

    let alphas: Vec<f32> = if let Some(raw) = args.get(3) {
        raw.split(',')
            .filter_map(|s| s.trim().parse::<f32>().ok())
            .collect()
    } else {
        vec![0.0, 4.0, 8.0]
    };
    let mut total = 0usize;
    let mut top1 = 0usize;
    let mut top3 = 0usize;
    let mut top5 = 0usize;
    let mut top10 = 0usize;
    let mut lats = Vec::new();
    let mut cat_stats: BTreeMap<String, (usize, usize, usize, usize)> = BTreeMap::new();
    let mut stages: BTreeMap<&'static str, usize> = BTreeMap::new();
    let mut single_total = 0usize;
    let mut pool_hit = 0usize;
    let mut pool_top1 = 0usize;
    let mut pool_top5 = 0usize;
    let mut pool_top16 = 0usize;
    let mut pure_anchor_top1 = 0usize;
    let mut pure_anchor_top5 = 0usize;
    let mut alpha_top1 = vec![0usize; alphas.len()];
    let mut alpha_top5 = vec![0usize; alphas.len()];
    let mut alpha_gained = vec![0usize; alphas.len()];
    let mut alpha_lost = vec![0usize; alphas.len()];
    let mut alpha_gain_ids: Vec<Vec<String>> = vec![Vec::new(); alphas.len()];
    let mut alpha_loss_ids: Vec<Vec<String>> = vec![Vec::new(); alphas.len()];
    let mut missing_reading_ids = Vec::new();

    for line in BufReader::new(File::open(dataset_path)?).lines() {
        let line = line?;
        if line.trim().is_empty() {
            continue;
        }
        let item: DatasetEntry = serde_json::from_str(&line)?;
        total += 1;
        session.command(Command::Cancel)?;
        session.reset_context();
        session.set_rescoring_context(&item.context);

        // 先做只读读音假设覆盖率与 anchor_dp 单因素重排对照（仅限单笔）
        if item.strokes.len() == 1 {
            single_total += 1;
            let expected_reading: String = item.strokes[0]
                .bytes()
                .filter(|b| b.is_ascii_lowercase())
                .map(char::from)
                .collect();
            let pts = synth_stroke(&kb, &item.strokes[0], &item.profile);
            let t_adp = Instant::now();
            let (raw_pool, per_alpha) = session.eval_quanpin_anchor_dp_rerank(&kb, &pts, &alphas);
            let _ = t_adp.elapsed();
            let pool_pos = raw_pool.iter().position(|(r, _, _)| r == &expected_reading);
            match pool_pos {
                Some(idx) => {
                    pool_hit += 1;
                    if idx == 0 {
                        pool_top1 += 1;
                    }
                    if idx < 5 {
                        pool_top5 += 1;
                    }
                    if idx < 16 {
                        pool_top16 += 1;
                    }
                }
                None => {
                    missing_reading_ids.push(format!("{}:{}({})", item.id, expected_reading, item.category));
                }
            }
            // 纯 anchor_dp 在同一候选池内排序
            let mut by_anchor = raw_pool.clone();
            by_anchor.sort_by(|a, b| b.2.total_cmp(&a.2).then_with(|| a.0.cmp(&b.0)));
            if let Some(p) = by_anchor.iter().position(|(r, _, _)| r == &expected_reading) {
                if p == 0 {
                    pure_anchor_top1 += 1;
                }
                if p < 5 {
                    pure_anchor_top5 += 1;
                }
            }
            let base_pos = per_alpha[0]
                .1
                .iter()
                .position(|(r, _)| r == &expected_reading);
            if std::env::var("VERBOSE").as_deref() == Ok("1") && base_pos != Some(0) {
                let top_r: Vec<String> = per_alpha[0]
                    .1
                    .iter()
                    .take(5)
                    .map(|(r, c)| {
                        let g = raw_pool.iter().find(|(x, _, _)| x == r).map_or(0.0, |v| v.1);
                        format!("{r}(g={g:.2},r={c:.2})")
                    })
                    .collect();
                let exp_g = raw_pool
                    .iter()
                    .find(|(x, _, _)| x == &expected_reading)
                    .map_or(f32::NAN, |v| v.1);
                let exp_r = per_alpha[0]
                    .1
                    .iter()
                    .find(|(x, _)| x == &expected_reading)
                    .map_or(f32::NAN, |v| v.1);
                println!(
                    "  READING_MISS {} [{}] exp={expected_reading}(pos={:?},g={exp_g:.2},r={exp_r:.2}) top={}",
                    item.id,
                    item.category,
                    base_pos.map(|p| p + 1),
                    top_r.join(" ")
                );
            }
            let base_t1 = base_pos == Some(0);
            for (ai, (_alpha, ranked)) in per_alpha.iter().enumerate() {
                let pos = ranked.iter().position(|(r, _)| r == &expected_reading);
                let is_t1 = pos == Some(0);
                if is_t1 {
                    alpha_top1[ai] += 1;
                }
                if pos.is_some_and(|p| p < 5) {
                    alpha_top5[ai] += 1;
                }
                if !base_t1 && is_t1 {
                    alpha_gained[ai] += 1;
                    alpha_gain_ids[ai].push(item.id.clone());
                } else if base_t1 && !is_t1 {
                    alpha_lost[ai] += 1;
                    alpha_loss_ids[ai].push(item.id.clone());
                }
            }
        }

        // 运行完整内置 `session.glide` 基线
        let mut last_ms = 0.0;
        let mut handled = true;
        for (idx, stroke_r) in item.strokes.iter().enumerate() {
            let pts = synth_stroke(&kb, stroke_r, &item.profile);
            let t0 = Instant::now();
            handled &= session.glide(&kb, &pts)?.handled;
            if idx + 1 == item.strokes.len() {
                last_ms = t0.elapsed().as_secs_f64() * 1000.0;
            }
        }
        lats.push(last_ms);
        let snap = session.snapshot()?;
        let rank = snap.candidates.iter().position(|c| c == &item.expected).map(|i| i + 1);
        let entry = cat_stats.entry(item.category.clone()).or_default();
        entry.0 += 1;
        if rank == Some(1) {
            top1 += 1;
            entry.1 += 1;
        }
        if rank.is_some_and(|r| r <= 3) {
            top3 += 1;
        }
        if rank.is_some_and(|r| r <= 5) {
            top5 += 1;
            entry.2 += 1;
        }
        if rank.is_some_and(|r| r <= 10) {
            top10 += 1;
            entry.3 += 1;
        }
        let target_reading_joined: String = item
            .strokes
            .iter()
            .flat_map(|s| s.bytes().filter(|b| b.is_ascii_lowercase()))
            .map(char::from)
            .collect();
        let preedit_clean: String = snap
            .preedit
            .bytes()
            .filter(|b| b.is_ascii_lowercase())
            .map(char::from)
            .collect();
        let stage = if !handled {
            "unhandled"
        } else if rank == Some(1) {
            "hit_top1"
        } else if preedit_clean != target_reading_joined {
            "reading_rank_miss"
        } else if rank.is_some() {
            "hanzi_rank_miss"
        } else {
            "hanzi_missing"
        };
        if stage != "hit_top1" && std::env::var("VERBOSE").as_deref() == Ok("1") {
            let top5: Vec<String> = snap.candidates.iter().take(5).cloned().collect();
            println!(
                "  MISS {} [{}] stage={} ctx={:?} strokes={:?} expected={} rank={:?} preedit={} top5={:?} profile={}",
                item.id,
                item.category,
                stage,
                item.context,
                item.strokes,
                item.expected,
                rank,
                snap.preedit,
                top5,
                item.profile.kind
            );
        }
        *stages.entry(stage).or_insert(0) += 1;
    }

    lats.sort_by(f64::total_cmp);
    println!("\n=== 1. 内置 26 键 Rust 基线（无 ONNX，关闭学习）===");
    println!(
        "ALL n={total}: Top1={top1}/{total} ({:.2}%) Top3={top3}/{total} ({:.2}%) Top5={top5}/{total} ({:.2}%) Top10={top10}/{total} ({:.2}%) | p50={:.2}ms p95={:.2}ms",
        top1 as f64 * 100.0 / total as f64,
        top3 as f64 * 100.0 / total as f64,
        top5 as f64 * 100.0 / total as f64,
        top10 as f64 * 100.0 / total as f64,
        percentile(&lats, 0.50),
        percentile(&lats, 0.95),
    );
    for (cat, (n, c1, c5, c10)) in cat_stats {
        println!("  [{cat:20}] n={n:3} Top1={c1:3}/{n:3} Top5={c5:3}/{n:3} Top10={c10:3}/{n:3}");
    }
    println!("failure_stages: {stages:?}");

    println!("\n=== 2. 单笔目标读音覆盖率（decode_quanpin_merged 候选池，n={single_total}）===");
    println!(
        "池内命中={pool_hit}/{single_total} ({:.2}%) | 纯几何 Top1={pool_top1} Top5={pool_top5} Top16={pool_top16}",
        pool_hit as f64 * 100.0 / single_total.max(1) as f64
    );
    println!(
        "同池纯 anchor_dp 读音排序: Top1={pure_anchor_top1}/{single_total} Top5={pure_anchor_top5}/{single_total}"
    );
    if !missing_reading_ids.is_empty() {
        println!(
            "未进入候选池示例 ({}): {}",
            missing_reading_ids.len(),
            missing_reading_ids.iter().take(15).cloned().collect::<Vec<_>>().join(", ")
        );
    }

    println!("\n=== 3. 同池读音重排单因素消融（cost - alpha * anchor_dp，经 rank_by_dictionary_with_options）===");
    for (ai, &alpha) in alphas.iter().enumerate() {
        println!(
            "  alpha={alpha:4.1}: reading Top1={:3}/{single_total} Top5={:3}/{single_total} | 较 alpha=0: +{} / -{} (gain={:?}, loss={:?})",
            alpha_top1[ai],
            alpha_top5[ai],
            alpha_gained[ai],
            alpha_lost[ai],
            alpha_gain_ids[ai].iter().take(8).collect::<Vec<_>>(),
            alpha_loss_ids[ai].iter().take(8).collect::<Vec<_>>(),
        );
    }

    let _ = std::fs::remove_dir_all(&state_dir);
    Ok(())
}
