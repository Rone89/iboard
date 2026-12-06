//! 隐私安全的九键真实滑行轨迹离线回放评测：
//! 读取移动端导出的 `nine-key-glide-traces.jsonl`（每条 `stroke` 按同文件 `stroke_id` 配对 `committed/selected` 的 `outcome`），
//! 仅输出聚合 Top1/Top3/Top10 命中率与延迟分位，不打印任何具体词条、读音或用户输入内容。
//!
//! 用法：
//! `cargo run --release -p msime-engine --example ninekey_trace_replay -- <EngineResources-dir> <trace1.jsonl> [trace2.jsonl ...]`

use std::collections::HashMap;
use std::fs::File;
use std::io::{BufRead, BufReader};
use std::time::Instant;

use msime_engine::host::{prepare_options, Command, Session};
use msime_engine::{GlideKeyboard, GlidePoint};
use serde::Deserialize;

#[derive(Deserialize)]
struct TraceEvent {
    kind: String,
    stroke_id: Option<u64>,
    #[serde(default)]
    grid: Option<u8>,
    #[serde(default)]
    had_prefix: bool,
    #[serde(default)]
    landscape: bool,
    #[serde(default)]
    width: f32,
    #[serde(default)]
    height: f32,
    #[serde(default)]
    keys: Vec<[f32; 2]>,
    #[serde(default)]
    points: Vec<Vec<f32>>,
    #[serde(default)]
    action: Option<String>,
    #[serde(default)]
    word: Option<String>,
}

fn percentile(sorted: &[f64], p: f64) -> f64 {
    if sorted.is_empty() {
        return 0.0;
    }
    let idx = (((sorted.len() - 1) as f64) * p).round() as usize;
    sorted[idx.min(sorted.len() - 1)]
}

fn main() -> Result<(), Box<dyn std::error::Error>> {
    let args: Vec<String> = std::env::args().collect();
    if args.len() < 3 {
        return Err("usage: ninekey_trace_replay <EngineResources-dir> <trace.jsonl> [...]".into());
    }
    let resources = std::fs::canonicalize(&args[1])?;
    let tmp = tempfile::tempdir()?;
    let mut opts = prepare_options(
        resources.to_str().ok_or("non-UTF-8 resource path")?,
        tmp.path().join("user").to_str().unwrap(),
        tmp.path().join("cache").to_str().unwrap(),
        "nine-key-trace-replay",
    )?;
    opts.helpcode_fallback_resources =
        Some(resources.to_str().ok_or("non-UTF-8 resource path")?.to_owned());
    opts.sentence_association.word_lattice = true;
    opts.sentence_association.neural_keyboard = true;
    opts.learning = false;

    let mut session = Session::new(&opts)?;
    session.set_nine_key_enabled(true)?;

    let mut total = 0usize;
    let mut top1 = 0usize;
    let mut top3 = 0usize;
    let mut top10 = 0usize;
    let mut unhandled = 0usize;
    let mut latencies_ms: Vec<f64> = Vec::new();
    let mut single_char_total = 0usize;
    let mut single_char_top1 = 0usize;
    let mut multi_char_total = 0usize;
    let mut multi_char_top1 = 0usize;

    for trace_path in &args[2..] {
        let file = File::open(trace_path)?;
        let reader = BufReader::new(file);
        let mut strokes: HashMap<u64, TraceEvent> = HashMap::new();
        let mut outcomes: HashMap<u64, String> = HashMap::new();
        let mut order: Vec<u64> = Vec::new();

        for line in reader.lines() {
            let line = line?;
            let trimmed = line.trim();
            if trimmed.is_empty() {
                continue;
            }
            let Ok(ev) = serde_json::from_str::<TraceEvent>(trimmed) else {
                continue;
            };
            let Some(sid) = ev.stroke_id else {
                continue;
            };
            if ev.kind == "stroke" {
                if ev.grid == Some(9) && !ev.had_prefix && ev.keys.len() == 26 && ev.points.len() >= 2 {
                    order.push(sid);
                    strokes.insert(sid, ev);
                }
            } else if ev.kind == "outcome" {
                if matches!(ev.action.as_deref(), Some("committed" | "selected")) {
                    if let Some(word) = ev.word.filter(|w| !w.is_empty()) {
                        outcomes.insert(sid, word);
                    }
                }
            }
        }

        for sid in order {
            let Some(target) = outcomes.get(&sid) else {
                continue;
            };
            let Some(st) = strokes.get(&sid) else {
                continue;
            };
            let mut centers = [(0.0f32, 0.0f32); 26];
            for (i, slot) in centers.iter_mut().enumerate() {
                *slot = (st.keys[i][0], st.keys[i][1]);
            }
            let keyboard = GlideKeyboard {
                centers,
                key_width: st.width,
                key_height: st.height,
                semicolon: None,
                landscape: st.landscape,
                posture: msime_engine::GlidePosture::from_landscape(st.landscape),
            };
            let pts: Vec<GlidePoint> = st
                .points
                .iter()
                .filter(|p| p.len() >= 2)
                .map(|p| GlidePoint {
                    x: p[0],
                    y: p[1],
                    time_ms: p.get(2).map(|&t| t.max(0.0).round() as u32),
                })
                .collect();
            if pts.len() < 2 {
                continue;
            }

            session.command(Command::Cancel)?;
            session.reset_context();
            session.set_rescoring_context("");
            let t0 = Instant::now();
            let res = session.glide(&keyboard, &pts)?;
            let dt_ms = t0.elapsed().as_secs_f64() * 1000.0;
            latencies_ms.push(dt_ms);
            total += 1;

            let is_single_char = target.chars().count() == 1;
            if is_single_char {
                single_char_total += 1;
            } else {
                multi_char_total += 1;
            }

            if !res.handled {
                unhandled += 1;
                continue;
            }
            let snap = session.snapshot()?;
            let rank = snap
                .candidates
                .iter()
                .position(|c| c == target.as_str());
            if rank == Some(0) {
                top1 += 1;
                if is_single_char {
                    single_char_top1 += 1;
                } else {
                    multi_char_top1 += 1;
                }
            }
            if rank.is_some_and(|r| r < 3) {
                top3 += 1;
            }
            if rank.is_some_and(|r| r < 10) {
                top10 += 1;
            }
        }
    }

    latencies_ms.sort_by(f64::total_cmp);
    let pct = |n: usize, d: usize| -> f64 {
        if d == 0 {
            0.0
        } else {
            (n as f64) * 100.0 / (d as f64)
        }
    };
    println!(
        "real-traces/{total:<3}  Top1={top1}/{total} ({:5.1}%)  Top3={top3}/{total} ({:5.1}%)  Top10={top10}/{total} ({:5.1}%)  unhandled={unhandled}  p50={:5.2}ms p95={:5.2}ms",
        pct(top1, total),
        pct(top3, total),
        pct(top10, total),
        percentile(&latencies_ms, 0.50),
        percentile(&latencies_ms, 0.95),
    );
    println!(
        "  breakdown: 1-char Top1={single_char_top1}/{single_char_total} ({:5.1}%) | 2+char Top1={multi_char_top1}/{multi_char_total} ({:5.1}%)",
        pct(single_char_top1, single_char_total),
        pct(multi_char_top1, multi_char_total),
    );
    Ok(())
}
