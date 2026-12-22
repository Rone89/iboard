//! 预览与正式提交的逐笔阶段计时隔离（P0 任务 A）。
//!
//! `msime_client_glide` 入口对同一线程先清零累计样本，之后每笔只在请求结束时经
//! `msime_client_take_glide_profile` 读一次：预览紧接提交时，提交样本不得包含预览的
//! 词典评估；解析失败与诊断开关切换也不得污染下一笔。断言只做前缀内的等值比较
//! （同一前缀下“直接提交”对比“先取走预览样本再提交”），不固定任何绝对次数——
//! 评估次数随词库资源变化，换词库后测试依旧成立。

#![allow(unsafe_code)]

use msime_client_core::preferences::{DefaultImeMode, Preferences};
use msime_host_api::{
    msime_client_command, msime_client_create, msime_client_destroy, msime_client_focus,
    msime_client_glide, msime_client_set_glide_profile, msime_client_string_free,
    msime_client_take_glide_profile,
};
use serde_json::{json, Value};
use std::{
    ffi::{c_char, CStr},
    path::PathBuf,
};

fn read(raw: *mut c_char) -> Value {
    assert!(!raw.is_null());
    // 安全：字符串来自同一 C ABI，同步读取后只释放一次。
    unsafe {
        let result = serde_json::from_slice(CStr::from_ptr(raw).to_bytes());
        msime_client_string_free(raw);
        result.unwrap()
    }
}

/// 确定性计数器：词典评估次数、访问桶数与长短档评估数。耗时字段（`*_ms`）两次运行天然有微秒差，不参与比较。
const DETERMINISTIC_COUNTERS: [&str; 4] = [
    "lex_regular_evals",
    "lex_buckets",
    "lex_long_evals",
    "lex_long_overlap_evals",
];

/// 任务 F1c：E1/E2 的确定性计数与标志也属于“同一前缀下应完全一致”的样本内容
/// （提交样本不得因预览/取消/开关切换而多出批次、候选行或 Beam 计数）。
const EXTRA_DETERMINISTIC_COUNTERS: [&str; 13] = [
    "post_collect_readings",
    "post_collect_rows",
    "post_first_rerank_candidates",
    "post_second_rerank_candidates",
    "post_merge_candidates",
    "post_second_rerank",
    "beam_expand_attempts",
    "beam_reach_filtered",
    "beam_trie_filtered",
    "beam_prefixes_dropped_geometry",
    "beam_prefixes_dropped_prune",
    "beam_prefixes_kept",
    "compositional_hits",
];

fn take_sample(handle: u64) -> Value {
    let mut value = read(unsafe { msime_client_take_glide_profile(handle) });
    assert_eq!(value["ok"], true, "{value}");
    value["value"].take()
}

fn counters(sample: &Value) -> Vec<u64> {
    DETERMINISTIC_COUNTERS
        .iter()
        .map(|key| sample[key].as_u64().unwrap_or(0))
        .collect()
}

/// F1c：同一前缀下，E1/E2 的确定性计数与标志也必须一致（预览/取消/开关切换不得改变它们）。
/// 用 `as_u64`（布尔 true → 1, false/缺失 → 0），缺失不应被当成 0 以外的东西；
/// 这里只比较两侧相等，不判断绝对值。
fn extra_counters(sample: &Value) -> Vec<u64> {
    EXTRA_DETERMINISTIC_COUNTERS
        .iter()
        .map(|key| sample[key].as_u64().unwrap_or(0))
        .collect()
}

fn assert_extra_counters_match(raw: &[u64], cleared: &[u64]) {
    assert_eq!(
        raw, cleared,
        "同一前缀下，E1/E2 确定性计数与标志不应因预览/取消/开关切换而不同"
    );
}

struct Fixture {
    _directory: tempfile::TempDir,
    root: PathBuf,
}

impl Fixture {
    /// 小词库 + 关闭学习的会话；现场编译 `msime-glide.bin`（资源目录的兄弟 `glide-lexicon/`），
    /// 保证滑行走真词库评估、样本计数非零。
    fn new() -> Self {
        let directory = tempfile::tempdir().unwrap();
        let root = directory.path().canonicalize().unwrap();
        let resources = root.join("resources");
        let dictionaries = root.join("dictionaries");
        for dir in [&resources, &dictionaries, &root.join("user"), &root.join("cache")] {
            std::fs::create_dir_all(dir).unwrap();
        }
        rusqlite::Connection::open(resources.join("msime-pinyin.db"))
            .unwrap()
            .execute_batch(
                "CREATE TABLE tbl_1_n(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
                 INSERT INTO tbl_1_n VALUES('ni','n','你',900000);\
                 CREATE TABLE tbl_2_n(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
                 INSERT INTO tbl_2_n VALUES('ni''hao','nh','你好',500000);\
                 INSERT INTO tbl_2_n VALUES('ni''hao','nh','拟好',1000);\
                 CREATE TABLE tbl_2_w(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
                 INSERT INTO tbl_2_w VALUES('wo''yao','wy','我要',400000);",
            )
            .unwrap();
        rusqlite::Connection::open(resources.join("msime-english.db"))
            .unwrap()
            .execute_batch(
                "CREATE TABLE english_words(word TEXT COLLATE BINARY NOT NULL,display TEXT NOT NULL,weight INTEGER NOT NULL DEFAULT 0,PRIMARY KEY(word,display)) WITHOUT ROWID;\
                 INSERT INTO english_words VALUES('hello','hello',611054034);",
            )
            .unwrap();
        for name in ["msime-pinyin.db", "msime-english.db"] {
            std::fs::copy(resources.join(name), dictionaries.join(name)).unwrap();
        }
        let glide_bin = root.join("glide-lexicon").join("msime-glide.bin");
        std::fs::create_dir_all(glide_bin.parent().unwrap()).unwrap();
        msime_engine::build_glide_lexicon_bin(
            &resources.join("msime-pinyin.db"),
            Some(&resources.join("msime-english.db")),
            &glide_bin,
        )
        .unwrap();
        Self {
            _directory: directory,
            root,
        }
    }

    fn session(&self) -> u64 {
        let path = |name: &str| self.root.join(name).to_str().unwrap().to_owned();
        let preferences = Preferences {
            default_ime_mode: DefaultImeMode::Chinese,
            learning: false,
            ..Preferences::default()
        };
        let options = serde_json::to_vec(&json!({
            "api_version": 1,
            "resources": path("resources"),
            "user_data": path("user"),
            "cache": path("cache"),
            "dictionaries": path("dictionaries"),
            "preferences": preferences,
        }))
        .unwrap();
        // 安全：选项缓冲区在同步调用期间有效。
        let created = read(unsafe { msime_client_create(options.as_ptr(), options.len()) });
        assert_eq!(created["ok"], true, "{created}");
        let handle = created["value"]["session"].as_u64().unwrap();
        assert_eq!(read(msime_client_focus(handle, true))["ok"], true);
        assert_eq!(read(unsafe { msime_client_set_glide_profile(handle, true) })["ok"], true);
        handle
    }
}

/// QWERTY 键心（与引擎 `glide26` 评测同一几何：三行错位、39/50 步距、33×42 键面）。
fn qwerty_centers() -> [[f32; 2]; 26] {
    let rows: [(&str, f32); 3] = [("qwertyuiop", 0.0), ("asdfghjkl", 0.5), ("zxcvbnm", 1.5)];
    let mut centers = [[0.0f32; 2]; 26];
    for (row_idx, (letters, indent)) in rows.iter().enumerate() {
        for (col_idx, letter) in letters.bytes().enumerate() {
            centers[usize::from(letter - b'a')] = [
                (col_idx as f32 + indent) * 39.0 + 33.0 * 0.5,
                row_idx as f32 * 50.0 + 42.0 * 0.5,
            ];
        }
    }
    centers
}

/// 沿键心连线插值的合成轨迹（每段 4 个子点、每点 +12 ms），读什么滑什么。
fn stroke_points(reading: &str) -> Vec<[f32; 3]> {
    let centers = qwerty_centers();
    let mut raw: Vec<[f32; 2]> = Vec::new();
    for letter in reading.bytes() {
        let center = centers[usize::from(letter - b'a')];
        if raw.last().copied() != Some(center) {
            raw.push(center);
        }
    }
    let mut points = Vec::new();
    let mut milliseconds = 0u32;
    for (index, window) in raw.windows(2).enumerate() {
        let [x0, y0] = window[0];
        let [x1, y1] = window[1];
        for step in 0..4 {
            let t = step as f32 / 4.0;
            points.push([
                x0 + (x1 - x0) * t,
                y0 + (y1 - y0) * t,
                milliseconds as f32 + t * 48.0,
            ]);
            if index + 1 == raw.len() - 1 && step == 3 {
                points.push([x1, y1, milliseconds as f32 + 60.0]);
            }
        }
        milliseconds += 48;
    }
    points
}

fn glide_request(reading: &str, preview: bool) -> Vec<u8> {
    let mut body = json!({
        "keys": qwerty_centers(),
        "key_width": 33.0,
        "key_height": 42.0,
        "points": stroke_points(reading),
    });
    if preview {
        body["preview"] = json!(true);
    }
    serde_json::to_vec(&body).unwrap()
}

fn call_glide(handle: u64, request: &[u8]) -> Value {
    // 安全：请求缓冲区在同步调用期间有效。
    read(unsafe { msime_client_glide(handle, request.as_ptr(), request.len()) })
}

fn preview(handle: u64, reading: &str) -> Value {
    let value = call_glide(handle, &glide_request(reading, true));
    assert_eq!(value["ok"], true, "{value}");
    value
}

fn commit(handle: u64, reading: &str) -> Value {
    let value = call_glide(handle, &glide_request(reading, false));
    assert_eq!(value["ok"], true, "{value}");
    value
}

/// 同一前缀跑两遍（各自全新会话）：一遍直接提交，一遍先取走前缀样本再提交。
/// 两遍提交样本的确定性计数器必须一致——这就是“提交不多算预览评估”的隔离性质。
/// 返回：(raw_counters, cleared_counters, prefix_counters, raw_extra, cleared_extra)。
fn paired_commit_counters(prefix: impl Fn(u64)) -> (Vec<u64>, Vec<u64>, Vec<u64>, Vec<u64>, Vec<u64>) {
    let raw = Fixture::new();
    let raw_handle = raw.session();
    prefix(raw_handle);
    let commit_value = commit(raw_handle, "nihao");
    assert_eq!(commit_value["value"]["handled"], true, "{commit_value}");
    let raw_sample = take_sample(raw_handle);
    let raw_counters = counters(&raw_sample);
    let raw_extra = extra_counters(&raw_sample);
    assert!(raw_counters[0] > 0, "提交样本应有非零词典评估: {raw_sample}");
    unsafe { msime_client_destroy(raw_handle) };

    let cleared = Fixture::new();
    let cleared_handle = cleared.session();
    prefix(cleared_handle);
    let prefix_sample = take_sample(cleared_handle);
    let commit_value = commit(cleared_handle, "nihao");
    assert_eq!(commit_value["value"]["handled"], true, "{commit_value}");
    let cleared_sample = take_sample(cleared_handle);
    let cleared_counters = counters(&cleared_sample);
    let cleared_extra = extra_counters(&cleared_sample);
    unsafe { msime_client_destroy(cleared_handle) };
    (
        raw_counters,
        cleared_counters,
        counters(&prefix_sample),
        raw_extra,
        cleared_extra,
    )
}

fn assert_commit_counters_match(raw: Vec<u64>, cleared: Vec<u64>) {
    assert_eq!(
        raw, cleared,
        "同一前缀下，提交样本不应因“是否提前取走预览样本”而不同"
    );
}

#[test]
fn commit_sample_excludes_preceding_preview_evaluations() {
    // 前缀为空：两遍都只有提交本身，先验证比较基准非退化。
    let (raw, cleared, _, raw_extra, cleared_extra) = paired_commit_counters(|_| {});
    assert_commit_counters_match(raw, cleared);
    assert_extra_counters_match(&raw_extra, &cleared_extra);
    // 提交样本的 E1/E2 计数应来自真实执行（批次收集/重排/Beam 有非零量），否则隔离断言无意义。
    assert!(
        raw_extra[0] > 0 && raw_extra[1] > 0,
        "提交样本应有非零 E1 收集读数/行数: {raw_extra:?}"
    );

    // 一次预览紧接提交：提交样本必须等于“预览后先取走”的对照，预览自己的评估不得计入。
    // 预览是否给出候选不关键（评估照常发生），污染源性质由下面的非零断言保证。
    let (raw, cleared, prefix_sample, raw_extra, cleared_extra) = paired_commit_counters(|handle| {
        preview(handle, "ni");
    });
    assert!(
        prefix_sample[0] > 0,
        "预览本身应产生非零词典评估，否则本测试不构成污染源: {prefix_sample:?}"
    );
    assert_commit_counters_match(raw, cleared);
    assert_extra_counters_match(&raw_extra, &cleared_extra);

    // 四次不同长度的预览紧接提交。
    let (raw, cleared, _, raw_extra, cleared_extra) = paired_commit_counters(|handle| {
        for reading in ["ni", "hao", "woyao", "nihao"] {
            preview(handle, reading);
        }
    });
    assert_commit_counters_match(raw, cleared);
    assert_extra_counters_match(&raw_extra, &cleared_extra);

    // 预览与提交之间穿插诊断开关关闭再打开：切换不得残留计数。
    let (raw, cleared, _, raw_extra, cleared_extra) = paired_commit_counters(|handle| {
        preview(handle, "nihao");
        assert_eq!(read(unsafe { msime_client_set_glide_profile(handle, false) })["ok"], true);
        assert_eq!(read(unsafe { msime_client_set_glide_profile(handle, true) })["ok"], true);
    });
    assert_commit_counters_match(raw, cleared);
    assert_extra_counters_match(&raw_extra, &cleared_extra);
}

#[test]
fn cancel_between_preview_and_commit_keeps_commit_sample_clean() {
    // 预览后取消（宿主抬手前丢弃预览的同款路径，`msime_client_command(3)`）再提交。
    let (raw, cleared, _, raw_extra, cleared_extra) = paired_commit_counters(|handle| {
        preview(handle, "nihao");
        let cancelled = read(msime_client_command(handle, 3));
        assert_eq!(cancelled["ok"], true, "{cancelled}");
    });
    assert_commit_counters_match(raw, cleared);
    assert_extra_counters_match(&raw_extra, &cleared_extra);
}

#[test]
fn a_failed_glide_request_leaves_no_residue_in_the_next_commit_sample() {
    // ① 预览自身产生非零计数：先证明污染源存在。
    let source = Fixture::new();
    let source_handle = source.session();
    preview(source_handle, "ni");
    let preview_counters = counters(&take_sample(source_handle));
    assert!(
        preview_counters[0] > 0,
        "预览应产生非零词典评估，否则本测试不构成污染源: {preview_counters:?}"
    );
    unsafe { msime_client_destroy(source_handle) };

    // ② 紧随的解析失败请求把这笔预览的计数一并丢弃：残留必须为全零。
    let residue = Fixture::new();
    let residue_handle = residue.session();
    preview(residue_handle, "ni");
    let broken = call_glide(residue_handle, b"{\"keys\":[");
    assert_eq!(broken["ok"], false, "坏请求应被拒绝: {broken}");
    let leftover = take_sample(residue_handle);
    assert_eq!(
        counters(&leftover),
        vec![0; DETERMINISTIC_COUNTERS.len()],
        "失败请求不得让之前的预览计数残留: {leftover}"
    );
    unsafe { msime_client_destroy(residue_handle) };

    // ③ 失败之后的提交样本，与“同前缀先手动清零再提交”完全一致。
    let (raw, cleared, _, raw_extra, cleared_extra) = paired_commit_counters(|handle| {
        preview(handle, "ni");
        let broken = call_glide(handle, b"{\"keys\":[");
        assert_eq!(broken["ok"], false, "坏请求应被拒绝: {broken}");
    });
    assert_commit_counters_match(raw, cleared);
    assert_extra_counters_match(&raw_extra, &cleared_extra);
}
