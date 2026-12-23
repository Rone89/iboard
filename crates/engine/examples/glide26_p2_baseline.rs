//! P2 26 键全拼滑行基线与 `anchor_dp` 几何重排离线对照（只跑指定开发集，不触碰保留集）。
//!
//! 1. 先跑内置 `session.glide` 基线，输出整体/分层 Top-1、Top-3、Top-5、Top-10、延迟 P50/P95 及首次失败层级；
//! 2. 对单笔样本（`strokes.len() == 1`）导出 `decode_quanpin_merged` 有界读音候选池，记录目标读音覆盖率与排名分布；
//! 3. 在同一批有界读音候选上比较内置 `geom_cost`、纯 `anchor_dp` 与融合 `cost - alpha * anchor_dp`
//!    经 `rank_by_dictionary_with_options` 后的读音排名与配对得失（`alpha = 0` 作为对照组）。
//!
//! 用法：
//! `cargo run --release -p msime-engine --example glide26_p2_baseline -- target/p2-eval-resources docs/measurements/2026-12-17-ios-glide/s4-dataset-v1/dev_26key.jsonl [alphas] [out-per-sample.jsonl]`
//!
//! 第 4 个参数给逐样本 JSONL（首行为 attestation，含实际编入的 `SHAPE_DIR_SCALE`、可执行文件与资源摘要、
//! 数据集摘要与样本 ID 去重结果），给不同版本固定独立输出路径，供 `scripts/compare_s4_runs.py` 校验后配对。

use std::collections::{BTreeMap, BTreeSet};
use std::fs::File;
use std::io::{BufRead, BufReader, BufWriter, Write};
use std::path::Path;
use std::time::Instant;

use msime_engine::host::{prepare_options, Command, Session};
use msime_engine::{GlideKeyboard, GlidePoint, GlidePosture};
use serde::Deserialize;

/// 评测程序自证：实际编入的权重、构建提交、可执行文件与资源摘要，杜绝“标签 4.0、二进制 10.0”错标归档。
mod attest {
    use sha2::{Digest, Sha256};
    use std::path::Path;

    pub fn file_sha256(path: &Path) -> Option<String> {
        use std::io::Read;
        let mut bytes = Vec::new();
        std::fs::File::open(path)
            .ok()?
            .read_to_end(&mut bytes)
            .ok()?;
        let mut hasher = Sha256::new();
        hasher.update(&bytes);
        Some(hex::encode(hasher.finalize()))
    }

    pub fn exe_sha256() -> Option<String> {
        std::env::current_exe().ok().and_then(|p| file_sha256(&p))
    }

    /// 首行 attestation JSON；`extra` 携带本程序特有的资源/模型摘要。
    pub fn line(
        program: &str,
        rerank_enabled: bool,
        dataset_path: &Path,
        extra: &[(String, String)],
    ) -> serde_json::Value {
        let mut resources = serde_json::Map::new();
        for (k, v) in extra {
            resources.insert(k.clone(), serde_json::Value::String(v.clone()));
        }
        serde_json::json!({
            "kind": "attestation",
            "program": program,
            "shape_dir_scale": msime_engine::compiled_shape_dir_scale(),
            "build_commit": option_env!("IBOARD_BUILD_COMMIT").unwrap_or("unknown"),
            "package_version": env!("CARGO_PKG_VERSION"),
            "rerank_enabled": rerank_enabled,
            "exe_sha256": exe_sha256(),
            "resources": resources,
            "dataset_path": dataset_path.display().to_string(),
            "dataset_sha256": file_sha256(dataset_path),
        })
    }
}

/// 预扫数据集：返回样本 ID 列表；出现重复 ID 时明确报错退出。
fn scan_dataset_ids(dataset_path: &Path) -> Result<Vec<String>, Box<dyn std::error::Error>> {
    let mut seen = BTreeSet::new();
    let mut ids = Vec::new();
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
        if !seen.insert(id.clone()) {
            return Err(format!("数据集存在重复样本 id: {id}（{dataset_path:?}）").into());
        }
        ids.push(id);
    }
    Ok(ids)
}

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
    #[serde(default)]
    split: String,
    #[serde(default)]
    mode: String,
    #[serde(default)]
    source_group: String,
    #[serde(default)]
    writer_id: String,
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

/// 把几何诊断 JSON 压成一行：对齐点数、转折附近位置/方向误差与模板分量。
fn summarize_geometry(g: &serde_json::Value) -> String {
    let num = |v: &serde_json::Value| {
        v.as_f64()
            .map(|x| format!("{x:.2}"))
            .unwrap_or_else(|| "n/a".to_owned())
    };
    let mode = |name: &str, t: &serde_json::Value| {
        if t.is_null() {
            format!("{name}=none")
        } else {
            format!(
                "{name}[cost={} base={} shape={} loc={} peak={} dir={} loc_turn={} peak_turn={} dir_turn={}]",
                num(&t["cost"]),
                num(&t["base_lb"]),
                num(&t["shape_mse"]),
                num(&t["loc_mse"]),
                num(&t["peak_excess"]),
                num(&t["dir_mean"]),
                num(&t["loc_turn_mse"]),
                num(&t["peak_turn_excess"]),
                num(&t["turn_dir_cost"]),
            )
        }
    };
    let align_count = g["align"].as_array().map_or(0, Vec::len);
    format!(
        "align={align_count} strict={} shape_best={} dual={} {} {}",
        num(&g["strict_dp"]),
        num(&g["shape_best"]),
        num(&g["dual_best"]),
        mode("sharp", &g["sharp"]),
        mode("rounded", &g["rounded"])
    )
}

fn percentile(sorted: &[f64], p: f64) -> f64 {
    if sorted.is_empty() {
        return 0.0;
    }
    let idx = ((sorted.len() - 1) as f64 * p).round() as usize;
    sorted[idx.min(sorted.len() - 1)]
}

/// 解析离线 H1 折减系数：未设置时沿用引擎默认值（0.0，原版几何）；
/// 显式设置时必须为非空、有限且位于 `[0, 1]` 内的数值，不做静默回落或夹取。
fn parse_turn_arc_discount(raw: Option<&str>, default: f32) -> Result<f32, String> {
    let Some(raw) = raw else {
        return Ok(default);
    };
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return Err("H1_TURN_ARC_DISCOUNT 不能为空".to_owned());
    }
    let value = trimmed
        .parse::<f32>()
        .map_err(|_| format!("H1_TURN_ARC_DISCOUNT 不是有效数值: {raw:?}"))?;
    if !value.is_finite() || !(0.0..=1.0).contains(&value) {
        return Err(format!(
            "H1_TURN_ARC_DISCOUNT 必须是 [0, 1] 内的有限数值: {raw:?}"
        ));
    }
    Ok(value)
}

fn resolve_turn_arc_discount(default: f32) -> Result<f32, String> {
    match std::env::var("H1_TURN_ARC_DISCOUNT") {
        Ok(raw) => parse_turn_arc_discount(Some(&raw), default),
        Err(std::env::VarError::NotPresent) => parse_turn_arc_discount(None, default),
        Err(std::env::VarError::NotUnicode(_)) => {
            Err("H1_TURN_ARC_DISCOUNT 不是有效的 UTF-8 文本".to_owned())
        }
    }
}

/// 解析离线 H1 计数模式：未设置时沿用引擎默认值（`raw`，原 H1）；显式仅接受 `raw` / `runs` / `multi`。
fn parse_turn_arc_mode(
    raw: Option<&str>,
    default: msime_engine::TurnArcMode,
) -> Result<msime_engine::TurnArcMode, String> {
    let Some(raw) = raw else {
        return Ok(default);
    };
    match raw.trim() {
        "raw" => Ok(msime_engine::TurnArcMode::Raw),
        "runs" => Ok(msime_engine::TurnArcMode::Runs),
        "multi" => Ok(msime_engine::TurnArcMode::Multi),
        _ => Err(format!(
            "H1_TURN_ARC_MODE 必须是 raw、runs 或 multi: {raw:?}"
        )),
    }
}

fn resolve_turn_arc_mode(
    default: msime_engine::TurnArcMode,
) -> Result<msime_engine::TurnArcMode, String> {
    match std::env::var("H1_TURN_ARC_MODE") {
        Ok(raw) => parse_turn_arc_mode(Some(&raw), default),
        Err(std::env::VarError::NotPresent) => parse_turn_arc_mode(None, default),
        Err(std::env::VarError::NotUnicode(_)) => {
            Err("H1_TURN_ARC_MODE 不是有效的 UTF-8 文本".to_owned())
        }
    }
}

/// 解析离线 H1 弧长罚分降幅上限：未设置时沿用引擎默认值（无上限）；
/// 显式设置时必须为非空、有限且非负的数值，0 表示不允许降分，不做静默回落或夹取。
fn parse_turn_arc_cap(
    raw: Option<&str>,
    default: Option<f32>,
) -> Result<Option<f32>, String> {
    let Some(raw) = raw else {
        return Ok(default);
    };
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return Err("H1_TURN_ARC_CAP 不能为空".to_owned());
    }
    let value = trimmed
        .parse::<f32>()
        .map_err(|_| format!("H1_TURN_ARC_CAP 不是有效数值: {raw:?}"))?;
    if !value.is_finite() || value < 0.0 {
        return Err(format!("H1_TURN_ARC_CAP 必须是有限非负数值: {raw:?}"));
    }
    // 非零尾数（如 1e-50、1e-400）舍入成 f32 零时必须拒绝，不能静默当成 cap=0；真零允许。
    if value == 0.0
        && trimmed
            .bytes()
            .take_while(|byte| *byte != b'e' && *byte != b'E')
            .any(|byte| matches!(byte, b'1'..=b'9'))
    {
        return Err(format!(
            "H1_TURN_ARC_CAP 非零数值下溢为 f32 零: {raw:?}"
        ));
    }
    Ok(Some(if value == 0.0 { 0.0 } else { value }))
}

fn resolve_turn_arc_cap(default: Option<f32>) -> Result<Option<f32>, String> {
    match std::env::var("H1_TURN_ARC_CAP") {
        Ok(raw) => parse_turn_arc_cap(Some(&raw), default),
        Err(std::env::VarError::NotPresent) => parse_turn_arc_cap(None, default),
        Err(std::env::VarError::NotUnicode(_)) => {
            Err("H1_TURN_ARC_CAP 不是有效的 UTF-8 文本".to_owned())
        }
    }
}

fn main() -> Result<(), Box<dyn std::error::Error>> {
    let args: Vec<String> = std::env::args().collect();
    if args.len() < 3 {
        eprintln!("用法：{} <resources-dir> <dataset.jsonl>", args[0]);
        std::process::exit(2);
    }
    let resources_dir = &args[1];
    let dataset_path = &args[2];
    let turn_arc_discount = match resolve_turn_arc_discount(msime_engine::glide_turn_arc_discount()) {
        Ok(value) => value,
        Err(message) => {
            eprintln!("{message}");
            std::process::exit(2);
        }
    };
    msime_engine::set_glide_turn_arc_discount(turn_arc_discount);
    let effective_turn_arc_discount = msime_engine::glide_turn_arc_discount();
    let turn_arc_mode = match resolve_turn_arc_mode(msime_engine::glide_turn_arc_mode()) {
        Ok(mode) => mode,
        Err(message) => {
            eprintln!("{message}");
            std::process::exit(2);
        }
    };
    msime_engine::set_glide_turn_arc_mode(turn_arc_mode);
    let effective_turn_arc_mode = msime_engine::glide_turn_arc_mode();
    let turn_arc_cap = match resolve_turn_arc_cap(msime_engine::glide_turn_arc_cap()) {
        Ok(cap) => cap,
        Err(message) => {
            eprintln!("{message}");
            std::process::exit(2);
        }
    };
    msime_engine::set_glide_turn_arc_cap(turn_arc_cap);
    let effective_turn_arc_cap = msime_engine::glide_turn_arc_cap();
    // 可选：`alphas` 逗号列表、逐样本 JSONL 输出路径（不同版本固定独立输出路径）。
    let per_sample_out = args.get(4).map(std::path::PathBuf::from);
    // 预扫样本 ID：重复即明确报错，保证配对比较两侧样本一一对应。
    let dataset_ids = scan_dataset_ids(Path::new(dataset_path))?;
    let mut sample_writer = match &per_sample_out {
        Some(path) => {
            let file = File::create(path)?;
            Some(BufWriter::new(file))
        }
        None => None,
    };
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
        &ProfileSpec {
            kind: "clean".into(),
            dx: 0.0,
            dy: 0.0,
            cut_ratio: 0.0,
            jitter: 0.0,
            seed: 0,
        },
    );
    let _ = session.glide(&kb, &warmup);
    session.command(Command::Cancel)?;
    let provenance = session.glide_runtime_provenance();
    println!("provenance: {provenance}");
    println!("dataset: {dataset_path}");

    // 自证：实际编入权重、构建提交、可执行文件与关键资源摘要、样本 ID 数。
    let rerank_enabled = provenance.contains("external_scorer=true");
    let resources_dir_path = std::path::Path::new(resources_dir);
    let mut resource_digests: Vec<(String, String)> = Vec::new();
    for name in ["msime-glide.bin", "msime-pinyin.db"] {
        let p = resources_dir_path.join(name);
        if p.exists() {
            resource_digests.push((
                name.to_owned(),
                attest::file_sha256(&p).unwrap_or_else(|| "unavailable".to_owned()),
            ));
        }
    }
    let mut attestation = attest::line(
        "glide26_p2_baseline",
        rerank_enabled,
        Path::new(dataset_path),
        &resource_digests,
    );
    attestation["dataset_rows"] = serde_json::json!(dataset_ids.len());
    attestation["dataset_unique_ids"] = serde_json::json!(dataset_ids.len());
    attestation["turn_arc_discount"] = serde_json::json!(effective_turn_arc_discount);
    attestation["turn_arc_mode"] = serde_json::json!(effective_turn_arc_mode.as_str());
    attestation["turn_arc_cap"] = match effective_turn_arc_cap {
        Some(cap) => serde_json::json!(cap),
        None => serde_json::Value::Null,
    };
    let attestation_line = serde_json::to_string(&attestation)?;
    println!("attestation: {attestation_line}");
    if let Some(writer) = sample_writer.as_mut() {
        writeln!(writer, "{attestation_line}")?;
    }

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
        let ignore_context = std::env::var("H1_IGNORE_CONTEXT").as_deref() == Ok("1");
        session.set_rescoring_context(if ignore_context { "" } else { &item.context });

        // 先做只读读音假设覆盖率与 anchor_dp 单因素重排对照（仅限单笔）
        let mut stroke_diag = None;
        let mut pool_features: Option<Vec<serde_json::Value>> = None;
        if item.strokes.len() == 1 {
            single_total += 1;
            let expected_reading: String = item.strokes[0]
                .bytes()
                .filter(|b| b.is_ascii_lowercase())
                .map(char::from)
                .collect();
            let pts = synth_stroke(&kb, &item.strokes[0], &item.profile);
            let diag = session.eval_quanpin_stroke_diagnostics(
                &kb,
                &pts,
                &item.expected,
                &expected_reading,
            );
            pool_features = (std::env::var("H1_POOL_FEATURES").as_deref() == Ok("1"))
                .then(|| session.eval_quanpin_pool_features(&kb, &pts));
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
                    missing_reading_ids.push(format!(
                        "{}:{}({})",
                        item.id, expected_reading, item.category
                    ));
                }
            }
            // 纯 anchor_dp 在同一候选池内排序
            let mut by_anchor = raw_pool.clone();
            by_anchor.sort_by(|a, b| b.2.total_cmp(&a.2).then_with(|| a.0.cmp(&b.0)));
            if let Some(p) = by_anchor
                .iter()
                .position(|(r, _, _)| r == &expected_reading)
            {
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
                        let g = raw_pool
                            .iter()
                            .find(|(x, _, _)| x == r)
                            .map_or(0.0, |v| v.1);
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
            if std::env::var("VERBOSE").as_deref() == Ok("1") {
                println!(
                    "  DIAG {} [{}] reading_rank={:?} target={} top1_reading={} pre_merge_hanzi_rank={:?} geom_gap={:?} dict_gap={:?} final_gap={:?} target_geom={} top1_geom={}",
                    item.id,
                    item.category,
                    diag["reading_rank"],
                    diag["expected_reading"],
                    diag["top1_reading"],
                    diag["pre_merge_hanzi_rank"],
                    diag["target_reading_row"]["geom_cost"].as_f64().zip(diag["top1_reading_row"]["geom_cost"].as_f64()).map(|(t, o)| t - o),
                    diag["target_reading_row"]["dict_discount"].as_f64().zip(diag["top1_reading_row"]["dict_discount"].as_f64()).map(|(t, o)| t - o),
                    diag["target_reading_row"]["ranked_cost"].as_f64().zip(diag["top1_reading_row"]["ranked_cost"].as_f64()).map(|(t, o)| t - o),
                    summarize_geometry(&diag["target_geometry"]),
                    summarize_geometry(&diag["top1_reading_geometry"]),
                );
            }
            stroke_diag = Some(diag);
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
        let rank = snap
            .candidates
            .iter()
            .position(|c| c == &item.expected)
            .map(|i| i + 1);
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
        // 逐样本行与 s4_blind_eval 的 ResultEntry 同构，供 compare_s4_runs.py 直接配对校验。
        if let Some(diag) = stroke_diag.as_mut() {
            diag["post_merge_hanzi_rank"] = serde_json::json!(rank);
            diag["post_merge_words"] =
                serde_json::json!(snap.candidates.iter().take(8).cloned().collect::<Vec<_>>());
        }
        if let (Some(writer), Some(latency)) = (sample_writer.as_mut(), lats.last()) {
            let row = serde_json::json!({
                "id": item.id,
                "split": item.split,
                "mode": if item.mode.is_empty() { "26key" } else { item.mode.as_str() },
                "category": item.category,
                "source_group": item.source_group,
                "writer_id": item.writer_id,
                "expected": item.expected,
                "rank": rank,
                "top1": rank == Some(1),
                "top3": rank.is_some_and(|r| r <= 3),
                "top10": rank.is_some_and(|r| r <= 10),
                "handled": handled,
                "preedit": snap.preedit,
                "top5": snap.candidates.iter().take(5).cloned().collect::<Vec<_>>(),
                "latency_ms": *latency,
                "first_failure_stage": stage,
                "reading_rank": stroke_diag
                    .as_ref()
                    .and_then(|d| d["reading_rank"].as_u64()),
                "pre_merge_hanzi_rank": stroke_diag
                    .as_ref()
                    .and_then(|d| d["pre_merge_hanzi_rank"].as_u64()),
                "post_merge_hanzi_rank": rank,
                "stroke_diag": stroke_diag,
                "pool_features": pool_features,
            });
            writeln!(writer, "{row}")?;
        }
        *stages.entry(stage).or_insert(0) += 1;
    }
    if let Some(writer) = sample_writer.as_mut() {
        writer.flush()?;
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
            missing_reading_ids
                .iter()
                .take(15)
                .cloned()
                .collect::<Vec<_>>()
                .join(", ")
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

#[cfg(test)]
mod tests {
    use super::{parse_turn_arc_cap, parse_turn_arc_discount, parse_turn_arc_mode};
    use msime_engine::TurnArcMode;

    #[test]
    fn turn_arc_mode_param_defaults_raw_and_rejects_invalid_values() {
        assert_eq!(parse_turn_arc_mode(None, TurnArcMode::Raw).unwrap(), TurnArcMode::Raw);
        assert_eq!(parse_turn_arc_mode(Some("raw"), TurnArcMode::Raw).unwrap(), TurnArcMode::Raw);
        assert_eq!(
            parse_turn_arc_mode(Some(" runs "), TurnArcMode::Raw).unwrap(),
            TurnArcMode::Runs
        );
        assert_eq!(
            parse_turn_arc_mode(Some("multi"), TurnArcMode::Raw).unwrap(),
            TurnArcMode::Multi
        );
        for bad in ["", "   ", "RAW", "merge", "raw,runs", "0"] {
            assert!(
                parse_turn_arc_mode(Some(bad), TurnArcMode::Raw).is_err(),
                "非法 H1_TURN_ARC_MODE={bad:?} 必须报错"
            );
        }
    }

    #[test]
    fn turn_arc_discount_param_defaults_off_and_rejects_invalid_explicit_values() {
        // 未设置环境变量时沿用引擎默认值（0.0，原版几何）。
        assert_eq!(parse_turn_arc_discount(None, 0.0).unwrap(), 0.0);
        // 显式合法值原样生效，不静默夹取。
        assert_eq!(parse_turn_arc_discount(Some("0.35"), 0.0).unwrap(), 0.35);
        assert_eq!(parse_turn_arc_discount(Some(" 0 "), 0.0).unwrap(), 0.0);
        assert_eq!(parse_turn_arc_discount(Some("1"), 0.0).unwrap(), 1.0);
        // 显式空、非数值、NaN/Inf、负数或 >1 一律报错退出，不回落也不夹取。
        for bad in [
            "",
            "   ",
            "abc",
            "0.35x",
            "NaN",
            "nan",
            "inf",
            "-inf",
            "Infinity",
            "-0.01",
            "1.01",
            "2",
        ] {
            assert!(
                parse_turn_arc_discount(Some(bad), 0.0).is_err(),
                "非法 H1_TURN_ARC_DISCOUNT={bad:?} 必须报错"
            );
        }
    }

    #[test]
    fn turn_arc_cap_param_defaults_unbounded_and_handles_numeric_boundaries() {
        // 未设置环境变量时沿用引擎默认值（None，无上限）。
        assert_eq!(parse_turn_arc_cap(None, None).unwrap(), None);
        assert_eq!(parse_turn_arc_cap(None, Some(0.25)).unwrap(), Some(0.25));
        // 显式合法值原样生效：0 不允许降分，小数、整数与 f32 边界有限值均可表示。
        assert_eq!(parse_turn_arc_cap(Some("0"), None).unwrap(), Some(0.0));
        assert_eq!(parse_turn_arc_cap(Some(" -0 "), None).unwrap(), Some(0.0));
        assert_eq!(parse_turn_arc_cap(Some("+0"), None).unwrap(), Some(0.0));
        assert_eq!(parse_turn_arc_cap(Some("0e10"), None).unwrap(), Some(0.0));
        assert_eq!(parse_turn_arc_cap(Some("0.000e-400"), None).unwrap(), Some(0.0));
        assert_eq!(parse_turn_arc_cap(Some("0.35"), None).unwrap(), Some(0.35));
        assert_eq!(parse_turn_arc_cap(Some(" 1e-30 "), None).unwrap(), Some(1e-30));
        assert_eq!(parse_turn_arc_cap(Some("2"), None).unwrap(), Some(2.0));
        let max = f32::MAX.to_string();
        assert_eq!(parse_turn_arc_cap(Some(&max), None).unwrap(), Some(f32::MAX));
        // 显式空、非数值、NaN/Inf 或负数一律报错退出，不回落也不夹取。
        // 非零尾数下溢成 f32 零同样拒绝，不能与真零混淆。
        for bad in [
            "",
            "   ",
            "abc",
            "0.35x",
            "null",
            "NaN",
            "nan",
            "inf",
            "infinity",
            "-inf",
            "Infinity",
            "-0.01",
            "-1",
            "-1e-30",
            "1e-50",
            "-1e-50",
            "1e-46",
            "1e-400",
            "-1e-400",
            "9e-400",
        ] {
            assert!(
                parse_turn_arc_cap(Some(bad), None).is_err(),
                "非法 H1_TURN_ARC_CAP={bad:?} 必须报错"
            );
        }
    }
}
