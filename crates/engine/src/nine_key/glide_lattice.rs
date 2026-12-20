//! 多笔连续九键滑行词网格解码器（对标 Gboard Multi-Stroke Word Lattice）。
//!
//! 解决旧版 `build_joint_consecutive_candidates_for_batch` 把前序滑行焊死为单一 `prefix_word` 的结构性上限：
//! - 每笔滑行仅保留一个轻量 `GlideStrokeSegment`（至多 12 条 `(reading, digits, geom_cost)`）；
//! - 连续滑行 `m >= 2` 笔（未锁定、光标在末尾）时，在 `0..=m` 笔段边界上构造小型词网格 DAG：
//!   1. 单段边 `[i, i+1)` 覆盖该笔所有高优读音（含同路径重键变体如 `2→4` 的 `ai/bi/ci/cai/chi/bai`）；
//!   2. 跨段整词边 `[i, i+2)`、`[i, i+3)` 优先经零拷贝 `WordTrie` 剪枝只保留真实词典整词（如 `草+莓 -> 草莓`、`不+好+意思 -> 不好意思`）；
//!   3. 单次批量查词后执行 K-Best Viterbi（`BEAM = 18`），叠加词频、清洗先验、跨笔整词奖励与零 SQL 语境转移（静态 Bigram + `.gram` + 个人模型）；
//!   4. 终态 Top-10 完整候选句交由键盘神经 LM（`sentence-model.safetensors`）做整句语义终审，
//!      胜出句自动回溯修正前几笔的错判数字串（如 `我想爱报废 -> 我想吃草莓`、`去楼下去快递 -> 去楼下取快递`、`普遍是买水果 -> 去超市买水果`）。

use std::collections::{HashMap, HashSet};

use super::glide_adapt::NineKeyGlideCalibrator;
use super::glide_lexicon::JointNineKeyCandidate;
use super::glide_lm::{rerank_joint_candidates_with_neural_lm, GlideLmBackend};
use crate::pinyin::glide::GlideLexiconBin;
use crate::quanpin::dictionary::QuanpinDictionary;

/// 多笔词网格最多保留的连续笔段数（覆盖 6 笔长句，兼顾延迟与内存）。
pub(super) const MAX_LATTICE_STROKES: usize = 6;
/// 每笔保留的最多备选读音条数。
const MAX_OPTIONS_PER_STROKE: usize = 14;
/// 同一首音节在第一轮入网中的最大槽数，防高频首音节长变体挤掉其他首音节读音。
const MAX_OPTIONS_PER_FIRST_SYLLABLE: usize = 3;
/// 词网格每层 Viterbi 束宽。
const LATTICE_BEAM_WIDTH: usize = 32;
/// 单次跨 2–3 笔合词奖励系数（配合跨段归一化下界锚定，既保住高频/中频真实跨笔整词，又防止低频偶合词碾压高频多段短语）。
const CROSS_SPAN_WHOLE_BONUS: f32 = 0.82;
/// 跨段整词权重归一化的绝对封顶参考（再与构成单笔段最小 `max_w` 取 min，兼顾真实大库与微型单测的尺度不变性）。
const CROSS_SPAN_WEIGHT_FLOOR: f64 = 220_000.0;
/// `1+1` 跨 2 笔纯单字合双字词（如 `内+屏 -> 内屏`、`威+化 -> 威化`）的温和下界，避免误伤中低频日常双字词，同时不放开 `1+2`/`2+1` 偶合词。
const CROSS_SPAN_2SYL_WEIGHT_FLOOR: f64 = 45_000.0;
/// `1+1+1` 跨 3 笔纯单字合三字整词（如 `威+化+饼 -> 威化饼`、`野+菊+花 -> 野菊花`）的温和下界。
const CROSS_SPAN_3SYL_WEIGHT_FLOOR: f64 = 12_000.0;
/// 多词段拆分的边界代价（第 2 段起每多拆一个独立词段施加轻度代价，使真实跨笔整词稳定胜过同音单字拼接）。
const SPAN_BREAK_COST: f32 = 0.42;
/// 单笔内同折叠路径借助隐藏重键把单字硬拆成双/多音节词时的几何护栏罚分：
/// 当同一单笔内已有等长/更长合法单音节且纯几何领先 `> 0.15`（如 `找 9426` 领先 `一般 94226` 达 `0.32`）时，
/// 防止超高频双字词凭神经 LM 逐字均值优势在多笔连滑中劫持干净单字路径，同时不阻挡语义优势压倒性的真实跨词整句（如「点一份外卖」）。
const HIDDEN_REPEAT_OVER_SPLIT_PENALTY: f32 = 0.58;

/// 词网格内零 SQL 语境转移权重（静态 Bigram + Trigram + `.gram` + 个人转移）。
const LATTICE_CONTEXT_WEIGHT: f32 = 0.95;

/// 单笔滑行中的一条高优读音选项。
#[derive(Debug, Clone)]
pub(super) struct GlideStrokeOption {
    pub reading: String,
    pub digits: String,
    pub geom_cost: f32,
}

/// 一笔九键滑行的紧凑网格段节点。
#[derive(Debug, Clone)]
pub(super) struct GlideStrokeSegment {
    pub options: Vec<GlideStrokeOption>,
}

/// 词网格解出的一条完整多笔候选路径（携带完整回溯数字串与笔段切分点）。
#[derive(Debug, Clone)]
pub(super) struct MultiStrokeLatticeResult {
    pub candidate: JointNineKeyCandidate,
    /// 该路径覆盖全 `m` 笔的完整数字串（可能已自动回溯修正前几笔数字）。
    pub full_digits: String,
    /// 各笔段对应的数字切分偏移（不含 `0` 与末尾），用于回写 `NineKeySession.splits`。
    pub split_offsets: Vec<usize>,
    /// 该路径是否由单个词典整词覆盖全部 `m` 笔（用于设置 `CandidateSource::Database`）。
    pub is_single_whole_word: bool,
}

/// 从单笔排序结果构造紧凑的 `GlideStrokeSegment`（按几何与词典综合优先级保留至多 14 条去重读音）。
pub(super) fn build_stroke_segment(
    candidates: impl IntoIterator<Item = (String, String, f32, f32)>,
) -> GlideStrokeSegment {
    // 输入元组：`(reading, digits, geom_cost, rank_score)`
    let mut best_by_reading: HashMap<String, (String, f32, f32)> = HashMap::with_capacity(24);
    for (reading, digits, geom_cost, rank_score) in candidates {
        if reading.is_empty() || digits.is_empty() {
            continue;
        }
        match best_by_reading.get_mut(&reading) {
            Some(entry) => {
                if rank_score < entry.2 {
                    entry.0 = digits;
                    entry.1 = geom_cost;
                    entry.2 = rank_score;
                }
            }
            None => {
                best_by_reading.insert(reading, (digits, geom_cost, rank_score));
            }
        }
    }
    let mut list: Vec<(String, String, f32, f32)> = best_by_reading
        .into_iter()
        .map(|(r, (d, g, s))| (r, d, g, s))
        .collect();
    list.sort_by(|a, b| a.3.total_cmp(&b.3).then_with(|| a.2.total_cmp(&b.2)).then_with(|| a.0.cmp(&b.0)));
    // 第一轮对 3+ 音节组合选项设 4 槽上限，并对同层级同一首音节设 3 槽上限，防止生僻多音节或单一高频首音节长变体挤掉其他读音；不足 14 槽时由延后池补齐。
    let mut kept: Vec<(String, String, f32, f32)> = Vec::with_capacity(MAX_OPTIONS_PER_STROKE);
    let mut deferred: Vec<(String, String, f32, f32)> = Vec::new();
    let mut long_syl_count = 0usize;
    let mut short_first_syl_counts: HashMap<String, usize> = HashMap::new();
    let mut long_first_syl_counts: HashMap<String, usize> = HashMap::new();
    for item in list {
        let syl_n = item.0.bytes().filter(|&b| b == b'\'').count() + 1;
        let is_long = syl_n >= 3;
        let first_syl = item.0.split('\'').next().unwrap_or(&item.0);
        let first_counts = if is_long {
            &mut long_first_syl_counts
        } else {
            &mut short_first_syl_counts
        };
        let first_count = first_counts.get(first_syl).copied().unwrap_or(0);
        if kept.len() < MAX_OPTIONS_PER_STROKE
            && (!is_long || long_syl_count < 4)
            && first_count < MAX_OPTIONS_PER_FIRST_SYLLABLE
        {
            if is_long {
                long_syl_count += 1;
            }
            *first_counts.entry(first_syl.to_owned()).or_insert(0) += 1;
            kept.push(item);
        } else {
            deferred.push(item);
        }
    }
    for item in deferred {
        if kept.len() >= MAX_OPTIONS_PER_STROKE {
            break;
        }
        kept.push(item);
    }
    let options = kept
        .into_iter()
        .map(|(reading, digits, geom_cost, _)| GlideStrokeOption {
            reading,
            digits,
            geom_cost,
        })
        .collect();
    GlideStrokeSegment { options }
}

struct SpanEdgeSpec {
    start: usize,
    end: usize,
    reading: String,
    digits: String,
    geom_cost: f32,
    /// 各原始笔段的数字长度，用于计算回写切分点。
    seg_digit_lens: Vec<usize>,
}

#[derive(Clone)]
struct BeamPath {
    word: String,
    canonical_pinyin: String,
    digits: String,
    split_offsets: Vec<usize>,
    last_word: String,
    geom_cost: f32,
    score: f32,
    min_weight: i64,
    span_count: usize,
}

/// 在 `segments`（`2..=MAX_LATTICE_STROKES` 笔）上执行多笔词网格 K-Best Viterbi 解码，
/// 并可选调用随包键盘神经 LM 对终态整句做语义终审重排。
#[allow(clippy::too_many_arguments)]
pub(super) fn decode_multi_stroke_lattice(
    segments: &[GlideStrokeSegment],
    dictionary: &QuanpinDictionary,
    glide_bin: Option<&GlideLexiconBin>,
    rescoring_context: &str,
    calibrator: Option<&NineKeyGlideCalibrator>,
    user_words_cache: Option<&super::glide_user_words::NineKeyUserGlideCache>,
    rejected_words: &[String],
    rejected_readings: &[String],
    mut lm_backend: Option<GlideLmBackend<'_>>,
    uncond_cache: &mut HashMap<String, f32>,
    limit: usize,
) -> Vec<MultiStrokeLatticeResult> {
    let m = segments.len();
    if m < 2 || limit == 0 || segments.iter().any(|s| s.options.is_empty()) {
        return Vec::new();
    }
    let has_trie = glide_bin.is_some_and(GlideLexiconBin::has_word_trie);

    // 1) 生成全部合法跨度边 `[start, end)`（1 笔单段 + 2..=3 笔跨段整词），并用 `WordTrie` 零拷贝预剪枝跨段整词。
    let mut edges_by_start: Vec<Vec<SpanEdgeSpec>> = (0..m).map(|_| Vec::new()).collect();
    let mut unique_keys: HashSet<String> = HashSet::with_capacity(m * 16);
    let mut query_keys: Vec<String> = Vec::with_capacity(m * 16);
    let mut push_query = |key: &str| {
        if unique_keys.insert(key.to_owned()) {
            query_keys.push(key.to_owned());
        }
    };

    for i in 0..m {
        // 单段边 `[i, i+1)`
        for opt in &segments[i].options {
            push_query(&opt.reading);
            edges_by_start[i].push(SpanEdgeSpec {
                start: i,
                end: i + 1,
                reading: opt.reading.clone(),
                digits: opt.digits.clone(),
                geom_cost: opt.geom_cost,
                seg_digit_lens: vec![opt.digits.len()],
            });
        }
        // 跨 2 段整词边 `[i, i+2)`
        if i + 2 <= m {
            let cap0 = segments[i].options.len().min(7);
            let cap1 = segments[i + 1].options.len().min(7);
            for (i0, o0) in segments[i].options[..cap0].iter().enumerate() {
                let s0 = o0.reading.bytes().filter(|&b| b == b'\'').count() + 1;
                if s0 >= 4 {
                    continue;
                }
                for (i1, o1) in segments[i + 1].options[..cap1].iter().enumerate() {
                    let s1 = o1.reading.bytes().filter(|&b| b == b'\'').count() + 1;
                    if s0 + s1 > 4 {
                        continue;
                    }
                    let combined = format!("{}'{}", o0.reading, o1.reading);
                    let in_trie = !has_trie
                        || glide_bin
                            .expect("checked has_word_trie")
                            .word_trie_reading_cost(&combined)
                            .is_some();
                    if !in_trie {
                        let is_top_pair = i0 < 2 && i1 < 2;
                        let is_user_or_supp =
                            user_words_cache.is_some_and(|u| u.contains_key(&combined))
                                || crate::dictionary::supplement::contains_key(&combined);
                        if !is_top_pair && !is_user_or_supp {
                            continue;
                        }
                    }
                    push_query(&combined);
                    edges_by_start[i].push(SpanEdgeSpec {
                        start: i,
                        end: i + 2,
                        reading: combined,
                        digits: format!("{}{}", o0.digits, o1.digits),
                        geom_cost: o0.geom_cost + o1.geom_cost,
                        seg_digit_lens: vec![o0.digits.len(), o1.digits.len()],
                    });
                }
            }
        }
        // 跨 3 段整词边 `[i, i+3)`：有 `WordTrie` 时零拷贝剪枝覆盖 5×5×5；无 `.bin`（单测/离线兜底）时取紧凑 4×4×3，
        // 保证如 `周+雨+彤`、`不+好+意思`、`没+有+关系` 无论是否随包带 `.bin` 都能稳定跨 3 笔回溯命中。
        if i + 3 <= m {
            let cap0 = segments[i].options.len().min(if has_trie { 5 } else { 4 });
            let cap1 = segments[i + 1].options.len().min(if has_trie { 5 } else { 4 });
            let cap2 = segments[i + 2].options.len().min(if has_trie { 5 } else { 3 });
            for (i0, o0) in segments[i].options[..cap0].iter().enumerate() {
                let s0 = o0.reading.bytes().filter(|&b| b == b'\'').count() + 1;
                if s0 >= 3 {
                    continue;
                }
                for (i1, o1) in segments[i + 1].options[..cap1].iter().enumerate() {
                    let s1 = o1.reading.bytes().filter(|&b| b == b'\'').count() + 1;
                    if s0 + s1 >= 4 {
                        continue;
                    }
                    for (i2, o2) in segments[i + 2].options[..cap2].iter().enumerate() {
                        let s2 = o2.reading.bytes().filter(|&b| b == b'\'').count() + 1;
                        if s0 + s1 + s2 > 4 {
                            continue;
                        }
                        let combined = format!("{}'{}'{}", o0.reading, o1.reading, o2.reading);
                        let in_trie = !has_trie
                            || glide_bin
                                .expect("checked has_word_trie")
                                .word_trie_reading_cost(&combined)
                                .is_some();
                        if !in_trie {
                            let is_top_triple = i0 < 2 && i1 < 2 && i2 < 2;
                            let is_user_or_supp =
                                user_words_cache.is_some_and(|u| u.contains_key(&combined))
                                    || crate::dictionary::supplement::contains_key(&combined);
                            if !is_top_triple && !is_user_or_supp {
                                continue;
                            }
                        }
                        push_query(&combined);
                        edges_by_start[i].push(SpanEdgeSpec {
                            start: i,
                            end: i + 3,
                            reading: combined,
                            digits: format!("{}{}{}", o0.digits, o1.digits, o2.digits),
                            geom_cost: o0.geom_cost + o1.geom_cost + o2.geom_cost,
                            seg_digit_lens: vec![
                                o0.digits.len(),
                                o1.digits.len(),
                                o2.digits.len(),
                            ],
                        });
                    }
                }
            }
        }
    }

    if query_keys.is_empty() {
        return Vec::new();
    }

    // 2) 单次批量查词：每个跨度读音取前 6 个高频真实词典词（覆盖常见第 5–6 号同音单字与高频多音词）。
    let exact_map = dictionary.exact_rows_for_keys(&query_keys, 6);

    // 预计算每个跨度 `(start, end)` 的最大权重与最小 `word_trie` 代价；
    // 对 `span_len >= 2` 的跨段整词层，保留原始层最大值与单笔段参考下界（`min_seg_w` / `avg_seg_tc`），
    // 在评分阶段按 `(span_len, syl_n)` 分层锚定（`1+1` 用 `45_000`、`1+1+1` 用 `25_000`、`1+2`/`2+1` 仍保持 `220_000`），
    // 既让 `内屏`/`威化`/`威化饼`/`野菊花` 不被压死，又继续拦住低频偶合词（如 `普遍是`/`卖水果`）。
    let mut layer_max_weight: HashMap<(usize, usize), f64> = HashMap::new();
    let mut layer_min_trie: HashMap<(usize, usize), f32> = HashMap::new();
    let mut span_min_seg_w: HashMap<(usize, usize), f64> = HashMap::new();
    let mut span_avg_seg_tc: HashMap<(usize, usize), f32> = HashMap::new();
    for i in 0..m {
        for edge in &edges_by_start[i] {
            if let Some(rows) = exact_map.get(&edge.reading) {
                let key = (edge.start, edge.end);
                for row in rows {
                    let w = row.weight.max(1) as f64;
                    let entry = layer_max_weight.entry(key).or_insert(1.0);
                    if w > *entry {
                        *entry = w;
                    }
                }
                if has_trie {
                    if let Some(tc) = glide_bin
                        .expect("checked has_word_trie")
                        .word_trie_reading_cost(&edge.reading)
                    {
                        let entry = layer_min_trie.entry(key).or_insert(tc);
                        if tc < *entry {
                            *entry = tc;
                        }
                    }
                }
            }
        }
    }
    let span_keys: Vec<(usize, usize)> = layer_max_weight
        .keys()
        .copied()
        .filter(|&(s, e)| e - s >= 2)
        .collect();
    for (start, end) in span_keys {
        let mut min_seg_w = f64::INFINITY;
        let mut sum_seg_tc = 0.0f32;
        let mut cnt_seg_tc = 0usize;
        for j in start..end {
            if let Some(&sw) = layer_max_weight.get(&(j, j + 1)) {
                min_seg_w = min_seg_w.min(sw);
            }
            if let Some(&stc) = layer_min_trie.get(&(j, j + 1)) {
                sum_seg_tc += stc;
                cnt_seg_tc += 1;
            }
        }
        if min_seg_w.is_finite() {
            span_min_seg_w.insert((start, end), min_seg_w);
        }
        if cnt_seg_tc > 0 {
            span_avg_seg_tc.insert((start, end), sum_seg_tc / cnt_seg_tc as f32);
        }
    }

    // 3) K-Best Viterbi 逐层推进 `pos = 0..m`。
    let mut beams: Vec<Vec<BeamPath>> = (0..=m).map(|_| Vec::new()).collect();
    beams[0].push(BeamPath {
        word: String::new(),
        canonical_pinyin: String::new(),
        digits: String::new(),
        split_offsets: Vec::new(),
        last_word: String::new(),
        geom_cost: 0.0,
        score: 0.0,
        min_weight: i64::MAX,
        span_count: 0,
    });

    let final_width = limit.max(LATTICE_BEAM_WIDTH).max(48);
    for pos in 0..m {
        if beams[pos].is_empty() {
            continue;
        }
        // 取当前层按 `score` 排序的前 `LATTICE_BEAM_WIDTH` 条去重前缀状态。
        let current_beam = std::mem::take(&mut beams[pos]);
        // 收集当前层全部合法出边词面，按唯一 `extra_context` 批量算零 SQL 语境加成。
        let mut edge_candidates: Vec<(&SpanEdgeSpec, &str, &str, i64, f32)> = Vec::new();
        // 计算当前单段 `segments[pos]` 内合法单音节覆盖的最大折叠键数与最小几何代价，
        // 使不存在等长单音节解释的 4+ 键词段（如 `9636 我们` 对捷径 `936 问`）保住整词加分，而等长单字段（如 `9426 找/一般`）仍优先单字。
        let mut seg_best_single_geom = f32::INFINITY;
        let mut seg_best_single_from_len = [f32::INFINITY; 17];
        for opt in &segments[pos].options {
            if !opt.reading.contains('\'') {
                seg_best_single_geom = seg_best_single_geom.min(opt.geom_cost);
                let clen = super::glide_lexicon::collapsed_digit_len(&opt.digits).min(16);
                seg_best_single_from_len[clen] =
                    seg_best_single_from_len[clen].min(opt.geom_cost);
            }
        }
        for k in (0..16).rev() {
            seg_best_single_from_len[k] =
                seg_best_single_from_len[k].min(seg_best_single_from_len[k + 1]);
        }
        for edge in &edges_by_start[pos] {
            let Some(rows) = exact_map.get(&edge.reading) else {
                continue;
            };
            let span_len = edge.end - edge.start;
            let key = (edge.start, edge.end);
            let edge_syl_n = edge.reading.bytes().filter(|&b| b == b'\'').count() + 1;
            let (eff_floor, trie_offset) = cross_span_floor_and_trie_offset(span_len, edge_syl_n);
            let raw_max_w = layer_max_weight.get(&key).copied().unwrap_or(1.0).max(1.0);
            let max_w = if span_len >= 2 {
                span_min_seg_w
                    .get(&key)
                    .copied()
                    .map_or(raw_max_w, |sw| raw_max_w.max(sw.min(eff_floor)))
            } else {
                raw_max_w
            };
            let min_tc = layer_min_trie.get(&key).copied().map(|layer_tc| {
                if span_len >= 2 {
                    span_avg_seg_tc
                        .get(&key)
                        .copied()
                        .map_or(layer_tc, |avg_tc| layer_tc.min(avg_tc + trie_offset))
                } else {
                    layer_tc
                }
            });
            let reading_max = rows.first().map_or(1, |r| r.weight.max(1)) as f64;
            let trie_cost = if has_trie {
                glide_bin
                    .expect("checked has_word_trie")
                    .word_trie_reading_cost(&edge.reading)
            } else {
                None
            };
            let whole_bonus = if span_len >= 2 {
                CROSS_SPAN_WHOLE_BONUS * (span_len - 1) as f32
            } else {
                0.0
            };
            for row in rows {
                let is_user_word = user_words_cache
                    .is_some_and(|u| u.contains_word(&row.key, &row.value));
                let is_supplement_word =
                    crate::dictionary::supplement::contains_word(&row.key, &row.value);
                let sqlite_rel =
                    ((max_w / row.weight.max(1) as f64).ln() as f32 * 0.42).clamp(0.0, 3.8);
                let rel_freq = if is_user_word {
                    sqlite_rel.min(1.15)
                } else if is_supplement_word {
                    sqlite_rel
                } else if let Some(min_t) = min_tc {
                    if let Some(tc) = trie_cost {
                        let within_rel = ((reading_max / row.weight.max(1) as f64).ln() as f32
                            * 0.42)
                            .clamp(0.0, 3.8);
                        let raw_trie_rel =
                            ((tc - min_t) * (0.42 / 0.22) + within_rel).clamp(0.0, 3.8);
                        let trie_rel = if span_len == 3 && edge_syl_n == 3 {
                            raw_trie_rel.min(sqlite_rel)
                        } else {
                            raw_trie_rel
                        };
                        sqlite_rel * 0.25 + trie_rel * 0.75
                    } else {
                        (sqlite_rel + 0.65).clamp(0.0, 3.8)
                    }
                } else {
                    sqlite_rel
                };
                let syl_n = row.key.bytes().filter(|&b| b == b'\'').count() + 1;
                let collapsed_len = super::glide_lexicon::collapsed_digit_len(&edge.digits);
                let (phrase_bonus, hidden_repeat_over_split_pen) = single_stroke_phrase_terms(
                    span_len,
                    syl_n,
                    collapsed_len,
                    edge.digits.len(),
                    edge.geom_cost,
                    seg_best_single_geom,
                    &seg_best_single_from_len,
                );
                let collapsed = super::glide_prune::collapsed_digits(&edge.digits);
                let personal_bonus = calibrator.map_or(0.0, |c| {
                    let base = c.word_bonus_for_path(&collapsed, &row.value);
                    if span_len >= 2 && base > 0.0 && (row.weight as f64) < eff_floor {
                        // 个人已确认的低频跨笔整词（如定制人名/专名）在跨段权重下界抬高基线时给予温和封顶补偿（<= 0.65），不放开未学过的低频偶合词。
                        let gap = ((eff_floor / row.weight.max(1) as f64).ln() as f32 * 0.25)
                            .clamp(0.0, 0.65);
                        base + gap
                    } else {
                        base
                    }
                });
                let edge_base = edge.geom_cost
                    + rel_freq
                    + hidden_repeat_over_split_pen
                    - phrase_bonus
                    - whole_bonus
                    - personal_bonus;
                edge_candidates.push((edge, row.value.as_str(), row.key.as_str(), row.weight, edge_base));
            }
        }
        if edge_candidates.is_empty() {
            continue;
        }
        let edge_words: Vec<&str> = edge_candidates.iter().map(|e| e.1).collect();

        // 按完整前缀 `state.word` 缓存当前层的 `context_log_bonuses`，同时解锁 Bigram + Trigram + `.gram` 4-gram 语境转移。
        let mut ctx_cache: HashMap<String, Vec<f32>> = HashMap::with_capacity(current_beam.len());
        for state in &current_beam {
            let ctx_key = state.word.clone();
            let bonuses = ctx_cache.entry(ctx_key).or_insert_with(|| {
                let extra = (!state.word.is_empty()).then_some(state.word.as_str());
                if !rescoring_context.is_empty() || extra.is_some() {
                    dictionary.context_log_bonuses(&edge_words, extra)
                } else {
                    vec![0.0; edge_words.len()]
                }
            });

            for (e_idx, &(edge, word, canonical, weight, edge_base)) in
                edge_candidates.iter().enumerate()
            {
                let ctx_bonus = bonuses.get(e_idx).copied().unwrap_or(0.0) * LATTICE_CONTEXT_WEIGHT;
                let mut next_word = String::with_capacity(state.word.len() + word.len());
                next_word.push_str(&state.word);
                next_word.push_str(word);

                let mut next_py =
                    String::with_capacity(state.canonical_pinyin.len() + canonical.len() + 1);
                if !state.canonical_pinyin.is_empty() {
                    next_py.push_str(&state.canonical_pinyin);
                    next_py.push('\'');
                }
                next_py.push_str(canonical);

                let mut next_digits = String::with_capacity(state.digits.len() + edge.digits.len());
                next_digits.push_str(&state.digits);
                let mut next_splits = state.split_offsets.clone();
                let mut cursor = state.digits.len();
                for &seg_len in &edge.seg_digit_lens {
                    if cursor > 0 && !next_splits.contains(&cursor) {
                        next_splits.push(cursor);
                    }
                    cursor += seg_len;
                }
                next_digits.push_str(&edge.digits);

                let break_cost = if state.span_count > 0 {
                    SPAN_BREAK_COST
                } else {
                    0.0
                };
                let next_score = state.score + edge_base + break_cost - ctx_bonus;
                let next_geom = state.geom_cost + edge.geom_cost;
                beams[edge.end].push(BeamPath {
                    word: next_word,
                    canonical_pinyin: next_py,
                    digits: next_digits,
                    split_offsets: next_splits,
                    last_word: word.to_owned(),
                    geom_cost: next_geom,
                    score: next_score,
                    min_weight: state.min_weight.min(weight),
                    span_count: state.span_count + 1,
                });
            }
        }

        // 仅对中间层即时去重剪枝，避免状态数指数爆炸；终层保留全部可达路径供循环外统一去重与多样性剪枝，
        // 避免前序跨段边提前挤掉更晚层产出的高优整句（如「去超市买水果」）。
        for target_pos in (pos + 1)..m {
            if beams[target_pos].len() > LATTICE_BEAM_WIDTH * 2 {
                prune_lattice_beam(&mut beams[target_pos], LATTICE_BEAM_WIDTH);
            }
        }
    }

    let mut finals = std::mem::take(&mut beams[m]);
    if finals.is_empty() {
        return Vec::new();
    }
    // 终层放宽同一尾词上限至 16（与 `final_width / 3` 对齐），避免高频尾词（如 `老师`）被多个弱前缀占满后挤掉「找我们老师」。
    prune_lattice_beam_with_tail_cap(&mut finals, final_width.max(48), 16);

    // 4) 转为联合候选结构，应用误滑拒绝罚分，并用键盘神经 LM 做整句终审重排。
    let mut meta_by_word: HashMap<String, (String, Vec<usize>, bool)> =
        HashMap::with_capacity(finals.len());
    let mut joint_list: Vec<JointNineKeyCandidate> = Vec::with_capacity(finals.len());
    for path in finals {
        let rejected_pen = if rejected_words.iter().any(|w| w == &path.word)
            || rejected_readings.iter().any(|r| r == &path.canonical_pinyin)
        {
            super::glide_lexicon::REJECTED_GLIDE_PENALTY
        } else {
            0.0
        };
        let is_single_whole = path.span_count == 1;
        let final_score = path.score + rejected_pen;
        meta_by_word.insert(
            path.word.clone(),
            (path.digits.clone(), path.split_offsets, is_single_whole),
        );
        joint_list.push(JointNineKeyCandidate {
            word: path.word,
            canonical_pinyin: path.canonical_pinyin,
            digits: path.digits,
            weight: if path.min_weight == i64::MAX {
                1
            } else {
                path.min_weight
            },
            geom_cost: path.geom_cost,
            joint_score: final_score,
            fuzzy: false,
            is_oov_synthesized: false,
        });
    }
    joint_list.sort_by(|a, b| {
        a.joint_score
            .total_cmp(&b.joint_score)
            .then_with(|| b.weight.cmp(&a.weight))
            .then_with(|| a.word.cmp(&b.word))
    });

    if let Some(ref mut backend) = lm_backend {
        rerank_joint_candidates_with_neural_lm(
            &mut joint_list,
            rescoring_context,
            true,
            backend,
            uncond_cache,
        );
    }

    joint_list.truncate(limit);
    joint_list
        .into_iter()
        .filter_map(|cand| {
            let (full_digits, split_offsets, is_single_whole_word) =
                meta_by_word.remove(&cand.word)?;
            Some(MultiStrokeLatticeResult {
                candidate: cand,
                full_digits,
                split_offsets,
                is_single_whole_word,
            })
        })
        .collect()
}

/// 按跨段数与总音节数返回 `(权重归一化下界, word_trie 平均代价放宽偏移)`：
/// - `1+1` 双字整词与 `1+1+1` 三字整词采用温和下界以保留中低频日常词（如 `内屏`/`威化`/`威化饼`/`野菊花`）；
/// - `1+2`/`2+1` 等跨段长合并仍保留 `220_000.0` 严格下界防偶合词误并（如 `去+超市 -> 普遍是`）。
#[inline]
fn cross_span_floor_and_trie_offset(span_len: usize, syl_n: usize) -> (f64, f32) {
    if span_len == 2 && syl_n == 2 {
        (CROSS_SPAN_2SYL_WEIGHT_FLOOR, 0.55)
    } else if span_len == 3 && syl_n == 3 {
        (CROSS_SPAN_3SYL_WEIGHT_FLOOR, 1.25)
    } else {
        (CROSS_SPAN_WEIGHT_FLOOR, 0.38)
    }
}

/// 计算单笔段内多音节边的 `(phrase_bonus, hidden_repeat_over_split_pen)`：
/// - 若该单笔内已有等长/更长合法单音节且纯几何领先 `> 0.15`（`single_geom_dominant`），取消多音节结构加分；
/// - 若该多音节边还借助隐藏重键（`collapsed_len < raw_digit_len`）把同一单字折叠路径拆长，再施加 `HIDDEN_REPEAT_OVER_SPLIT_PENALTY`；
/// - 真正跨越更长折叠路径（无等长单音节解释，如 `9636 我们` 对 `936 问`）的多音节词保留完整加分且零罚分。
fn single_stroke_phrase_terms(
    span_len: usize,
    syl_n: usize,
    collapsed_len: usize,
    raw_digit_len: usize,
    edge_geom: f32,
    seg_best_single_geom: f32,
    seg_best_single_from_len: &[f32; 17],
) -> (f32, f32) {
    let long_single_competing = span_len == 1
        && syl_n >= 2
        && collapsed_len >= 6
        && seg_best_single_from_len[5].is_finite()
        && edge_geom > seg_best_single_geom + 0.10;
    let span_margin =
        if syl_n == 2 && collapsed_len == 4 && seg_best_single_from_len[3].is_finite() {
            0.16
        } else {
            0.45
        };
    let single_span_exceeds = span_len == 1
        && !long_single_competing
        && collapsed_len >= 4
        && edge_geom + 0.05 < seg_best_single_from_len[collapsed_len.min(16)]
        && edge_geom <= seg_best_single_geom + span_margin;
    let single_geom_dominant = span_len == 1
        && syl_n >= 2
        && !single_span_exceeds
        && edge_geom > seg_best_single_geom + 0.15;
    let hidden_repeat_pen = if single_geom_dominant
        && collapsed_len < raw_digit_len
        && seg_best_single_from_len[collapsed_len.min(16)] + 0.15 < edge_geom
    {
        HIDDEN_REPEAT_OVER_SPLIT_PENALTY
    } else {
        0.0
    };
    let phrase_bonus = if long_single_competing || single_geom_dominant {
        0.0
    } else {
        match syl_n {
            0 | 1 => 0.0,
            2 if span_len == 1 => {
                if single_span_exceeds {
                    0.78
                } else {
                    match collapsed_len {
                        0..=3 => 0.10,
                        4..=6 => 0.14,
                        _ => 0.78,
                    }
                }
            }
            2 => 0.85,
            3 => 0.92,
            _ => 1.15,
        }
    };
    (phrase_bonus, hidden_repeat_pen)
}

fn prune_lattice_beam(list: &mut Vec<BeamPath>, width: usize) {
    let per_tail_cap = (width / 3).max(4);
    prune_lattice_beam_with_tail_cap(list, width, per_tail_cap);
}

fn prune_lattice_beam_with_tail_cap(
    list: &mut Vec<BeamPath>,
    width: usize,
    per_tail_cap: usize,
) {
    list.sort_by(|a, b| {
        a.score
            .total_cmp(&b.score)
            .then_with(|| a.span_count.cmp(&b.span_count))
            .then_with(|| b.min_weight.cmp(&a.min_weight))
    });
    let mut seen: HashSet<String> = HashSet::with_capacity(width * 2);
    let mut kept: Vec<BeamPath> = Vec::with_capacity(width);
    let mut deferred: Vec<BeamPath> = Vec::new();
    // 限制单一尾词的槽位占比，为同前缀的次高频同音续字与跨路径尾词（如「找我们+老师」「我想吃+草莓」）留出存活席位，
    // 使其能够进入下一笔或神经 LM 终审挽救翻盘。
    let mut tail_counts: HashMap<String, usize> = HashMap::with_capacity(width);
    for path in list.drain(..) {
        if !seen.insert(path.word.clone()) {
            continue;
        }
        let tc = tail_counts.entry(path.last_word.clone()).or_insert(0);
        if *tc < per_tail_cap && kept.len() < width {
            *tc += 1;
            kept.push(path);
        } else if deferred.len() < width {
            deferred.push(path);
        }
    }
    for path in deferred {
        if kept.len() >= width {
            break;
        }
        kept.push(path);
    }
    kept.sort_by(|a, b| {
        a.score
            .total_cmp(&b.score)
            .then_with(|| a.span_count.cmp(&b.span_count))
            .then_with(|| b.min_weight.cmp(&a.min_weight))
    });
    *list = kept;
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn build_stroke_segment_dedupes_and_caps_options() {
        let seg = build_stroke_segment(vec![
            ("chi".to_string(), "244".to_string(), 0.5, 1.0),
            ("chi".to_string(), "244".to_string(), 0.4, 0.8),
            ("ai".to_string(), "24".to_string(), 0.45, 0.9),
        ]);
        assert_eq!(seg.options.len(), 2);
        assert_eq!(seg.options[0].reading, "chi");
        assert!((seg.options[0].geom_cost - 0.4).abs() < 1e-5);
        assert_eq!(seg.options[1].reading, "ai");
    }

    #[test]
    fn build_stroke_segment_caps_long_syllable_noise_to_preserve_short_options() {
        // 模拟 10 条高排位 3 音节组合噪声试图占满 12 槽时，首轮 3+ 音节最多占 4 槽，确保 1–2 音节真词不被挤出窗口。
        let mut items = Vec::new();
        for i in 0..10 {
            items.push((
                format!("yi'de'f{i}"),
                "9433336".to_string(),
                1.10,
                0.10 + i as f32 * 0.01,
            ));
        }
        items.push(("zhen".to_string(), "9436".to_string(), 0.44, 0.50));
        items.push(("yi'fen".to_string(), "94336".to_string(), 0.76, 0.55));
        let seg = build_stroke_segment(items);
        let readings: Vec<&str> = seg.options.iter().map(|o| o.reading.as_str()).collect();
        assert!(readings.contains(&"zhen"), "单音节真词不应被 3 音节噪声挤出，实际={readings:?}");
        assert!(readings.contains(&"yi'fen"), "双音节真词不应被 3 音节噪声挤出，实际={readings:?}");
        let top6 = &readings[..6];
        assert!(
            top6.contains(&"zhen") && top6.contains(&"yi'fen"),
            "1–2 音节真词应位于前 6 槽（供跨段边覆盖），实际前 6 槽={top6:?}"
        );
    }

    #[test]
    fn single_stroke_hidden_repeat_over_split_guard_penalizes_only_inferior_hidden_repeat() {
        let mut from_len = [f32::INFINITY; 17];
        // 模拟单笔 4 键单字（如 `zhao 9426`，折叠长 4、几何 0.40）
        for slot in from_len.iter_mut().take(5) {
            *slot = 0.40;
        }
        // 1) 同折叠路径 + 隐藏重键拆成双字词（如 `yi'ban 94226`，折叠长 4、原始长 5、几何 0.72）：取消加分并加过切罚分。
        let (bonus_hr, pen_hr) = single_stroke_phrase_terms(1, 2, 4, 5, 0.72, 0.40, &from_len);
        assert_eq!(bonus_hr, 0.0);
        assert!((pen_hr - HIDDEN_REPEAT_OVER_SPLIT_PENALTY).abs() < 1e-5);

        // 2) 无隐藏重键、真实跨越更长折叠路径的双字词（如 `wo'men 9636` 对 3 键单字 `wen 936`）：
        //    几何差在 `<= 0.16` 内保留高加分且零罚分；过路偏航 `> 0.16` 时不再授予 `+0.78` 劫持奖励。
        let mut from_len_3 = [f32::INFINITY; 17];
        for slot in from_len_3.iter_mut().take(4) {
            *slot = 0.50;
        }
        let (bonus_span, pen_span) = single_stroke_phrase_terms(1, 2, 4, 4, 0.64, 0.50, &from_len_3);
        assert_eq!(bonus_span, 0.78);
        assert_eq!(pen_span, 0.0);
        let (bonus_pass, pen_pass) = single_stroke_phrase_terms(1, 2, 4, 4, 0.72, 0.50, &from_len_3);
        assert_eq!(bonus_pass, 0.0);
        assert_eq!(pen_pass, 0.0);

        // 3) 跨段整词边（span_len >= 2）不受单笔隐藏重键护栏影响。
        let (bonus_cross, pen_cross) = single_stroke_phrase_terms(2, 2, 4, 5, 0.72, 0.40, &from_len);
        assert_eq!(bonus_cross, 0.85);
        assert_eq!(pen_cross, 0.0);
    }

    #[test]
    fn prune_lattice_beam_prevents_three_tail_words_from_starving_fourth_tail() {
        // 模拟 3 个高频尾词（老是/考试/看似）各配 10 个不同前缀占满前 30 槽，第 4 个尾词（老师）配主前缀「找我们」排在第 31+：
        // 终态多笔剪枝必须保护足够多不同尾词进入终审，避免第 4 尾词在进神经 LM 前就被截断丢失。
        let mut finals = Vec::new();
        let prefixes = [
            "找我们", "小我们", "先我们", "展我们", "一我们",
            "招我们", "照我们", "早我们", "造我们", "站我们",
        ];
        for (t_idx, tail) in ["老是", "考试", "看似"].iter().enumerate() {
            for (p_idx, pref) in prefixes.iter().enumerate() {
                finals.push(BeamPath {
                    word: format!("{pref}{tail}"),
                    canonical_pinyin: "zhao'wo'men'lao'shi".to_string(),
                    digits: "942696636526744".to_string(),
                    split_offsets: vec![4, 9],
                    last_word: (*tail).to_string(),
                    geom_cost: 2.0,
                    score: -0.5 + (p_idx * 3 + t_idx) as f32 * 0.04,
                    min_weight: 500_000,
                    span_count: 3,
                });
            }
        }
        finals.push(BeamPath {
            word: "找我们老师".to_string(),
            canonical_pinyin: "zhao'wo'men'lao'shi".to_string(),
            digits: "942696636526744".to_string(),
            split_offsets: vec![4, 9],
            last_word: "老师".to_string(),
            geom_cost: 2.0,
            score: 1.25,
            min_weight: 99_000,
            span_count: 3,
        });
        let final_width = 16usize.max(LATTICE_BEAM_WIDTH).max(48);
        prune_lattice_beam_with_tail_cap(&mut finals, final_width, 5);
        assert!(
            finals.iter().any(|p| p.word == "找我们老师"),
            "终态剪枝不应让 3 个尾词占满槽位并饿死第 4 个尾词「找我们老师」"
        );
    }

    #[test]
    fn build_stroke_segment_protects_first_syllable_diversity() {
        let mut items = vec![
            ("wo".to_string(), "96".to_string(), 0.20, 0.20),
            ("wo'men".to_string(), "96636".to_string(), 0.22, 0.22),
            ("wo'de".to_string(), "9633".to_string(), 0.24, 0.24),
            ("wo'yao".to_string(), "96926".to_string(), 0.26, 0.26),
            ("wo'qu".to_string(), "9678".to_string(), 0.28, 0.28),
            ("wo'lai".to_string(), "96524".to_string(), 0.30, 0.30),
        ];
        // 填充 9 个不同首音节候选，确保第一轮能占满 14 槽中的剩余 11 槽并把多余的 `wo'*` 延后。
        for (i, reading) in [
            "zhen", "zhao", "yi'fen", "ni", "hao", "ta", "zhi", "shi", "kan", "qu", "lai",
        ]
        .iter()
        .enumerate()
        {
            items.push((
                (*reading).to_string(),
                format!("2{}", i % 8 + 2),
                0.40 + i as f32 * 0.02,
                0.40 + i as f32 * 0.02,
            ));
        }
        let seg = build_stroke_segment(items);
        assert_eq!(seg.options.len(), MAX_OPTIONS_PER_STROKE);
        let wo_count = seg
            .options
            .iter()
            .filter(|o| o.reading.split('\'').next() == Some("wo"))
            .count();
        assert_eq!(
            wo_count, MAX_OPTIONS_PER_FIRST_SYLLABLE,
            "第一轮入网应将同一首音节 `wo` 限制为 {MAX_OPTIONS_PER_FIRST_SYLLABLE} 槽，实际={:?}",
            seg.options.iter().map(|o| &o.reading).collect::<Vec<_>>()
        );
        for required in ["zhen", "zhao", "yi'fen", "kan", "qu", "lai"] {
            assert!(
                seg.options.iter().any(|o| o.reading == required),
                "不同首音节候选 `{required}` 不应被 `wo` 变体挤出，实际={:?}",
                seg.options.iter().map(|o| &o.reading).collect::<Vec<_>>()
            );
        }
    }

    #[test]
    fn cross_span_floor_distinguishes_single_char_merges_from_mixed_merges() {
        assert_eq!(
            cross_span_floor_and_trie_offset(2, 2),
            (CROSS_SPAN_2SYL_WEIGHT_FLOOR, 0.55)
        );
        assert_eq!(
            cross_span_floor_and_trie_offset(3, 3),
            (CROSS_SPAN_3SYL_WEIGHT_FLOOR, 1.25)
        );
        assert_eq!(
            cross_span_floor_and_trie_offset(2, 3),
            (CROSS_SPAN_WEIGHT_FLOOR, 0.38)
        );
    }

    #[test]
    fn lattice_tail_cap_16_keeps_target_behind_ten_shared_tail_prefixes() {
        // 模拟 10 个高频弱前缀都接同一尾词 `老师` 排在前面，第 11 条 `找我们老师` 仍应被终层 `per_tail_cap = 16` 保留。
        let mut finals = Vec::new();
        for idx in 0..10 {
            finals.push(BeamPath {
                word: format!("前缀{idx}老师"),
                canonical_pinyin: "zhao'wo'men'lao'shi".to_string(),
                digits: "942696636526744".to_string(),
                split_offsets: vec![4, 9],
                last_word: "老师".to_string(),
                geom_cost: 1.8,
                score: -0.2 + idx as f32 * 0.03,
                min_weight: 200_000,
                span_count: 3,
            });
        }
        finals.push(BeamPath {
            word: "找我们老师".to_string(),
            canonical_pinyin: "zhao'wo'men'lao'shi".to_string(),
            digits: "942696636526744".to_string(),
            split_offsets: vec![4, 9],
            last_word: "老师".to_string(),
            geom_cost: 1.9,
            score: 0.30,
            min_weight: 99_000,
            span_count: 3,
        });
        prune_lattice_beam_with_tail_cap(&mut finals, 48, 16);
        assert!(finals.iter().any(|p| p.word == "找我们老师"));
    }

    #[test]
    fn decode_multi_stroke_lattice_keeps_top_pair_and_triple_missing_from_word_trie() {
        let dir = tempfile::tempdir().expect("tempdir");
        let db_path = dir.path().join(crate::assets::MAIN_DICTIONARY);
        let bin_path = dir.path().join("glide.bin");
        {
            let conn = rusqlite::Connection::open(&db_path).expect("open db");
            conn.execute_batch(
                "CREATE TABLE metadata(name TEXT, value TEXT);\
                 CREATE TABLE tbl_1_w(key TEXT, jp TEXT, value TEXT, weight INTEGER);\
                 CREATE TABLE tbl_1_h(key TEXT, jp TEXT, value TEXT, weight INTEGER);\
                 CREATE TABLE tbl_1_b(key TEXT, jp TEXT, value TEXT, weight INTEGER);\
                 CREATE TABLE tbl_2_z(key TEXT, jp TEXT, value TEXT, weight INTEGER);\
                 CREATE TABLE tbl_3_w(key TEXT, jp TEXT, value TEXT, weight INTEGER);\
                 INSERT INTO tbl_1_w VALUES('wei','w','为',900000);\
                 INSERT INTO tbl_1_h VALUES('hua','h','话',800000);\
                 INSERT INTO tbl_1_b VALUES('bing','b','并',700000);\
                 INSERT INTO tbl_2_z VALUES('zi''zhuang','zz','自装',500000);\
                 INSERT INTO tbl_3_w VALUES('wei''hua''bing','whb','威化饼',1200);",
            )
            .expect("seed db");
        }
        // 生成不含 `wei'hua'bing` 的旧版结构 `.bin`（仅含 `zi'zhuang`），验证格网仍保留 top 2×2×2 组合而不硬剪死。
        let tiny_db = dir.path().join("tiny.db");
        {
            let conn = rusqlite::Connection::open(&tiny_db).expect("open tiny");
            conn.execute_batch(
                "CREATE TABLE tbl_2_z(key TEXT, jp TEXT, value TEXT, weight INTEGER);\
                 INSERT INTO tbl_2_z VALUES('zi''zhuang','zz','自装',500000);",
            )
            .expect("seed tiny");
        }
        crate::pinyin::glide::build_glide_lexicon_bin(&tiny_db, None, &bin_path)
            .expect("build bin");
        let bin = GlideLexiconBin::load(&bin_path).expect("load bin");
        assert!(bin.word_trie_reading_cost("wei'hua'bing").is_none());

        let runtime_paths = crate::paths::RuntimePaths {
            resources: dir.path().to_path_buf(),
            user_data: dir.path().to_path_buf(),
            cache: dir.path().to_path_buf(),
            dictionaries: dir.path().to_path_buf(),
        };
        let dict = QuanpinDictionary::new(&runtime_paths);
        let segs = vec![
            GlideStrokeSegment {
                options: vec![GlideStrokeOption {
                    reading: "wei".to_string(),
                    digits: "934".to_string(),
                    geom_cost: 0.30,
                }],
            },
            GlideStrokeSegment {
                options: vec![GlideStrokeOption {
                    reading: "hua".to_string(),
                    digits: "482".to_string(),
                    geom_cost: 0.30,
                }],
            },
            GlideStrokeSegment {
                options: vec![GlideStrokeOption {
                    reading: "bing".to_string(),
                    digits: "2464".to_string(),
                    geom_cost: 0.30,
                }],
            },
        ];
        let mut cache = HashMap::new();
        let results = decode_multi_stroke_lattice(
            &segs,
            &dict,
            Some(&bin),
            "",
            None,
            None,
            &[],
            &[],
            None,
            &mut cache,
            10,
        );
        assert!(
            results.iter().any(|r| r.candidate.word == "威化饼"),
            "即使旧 `.bin` 缺失 `wei'hua'bing`，top 2×2×2 组合仍应召回「威化饼」，实际={:?}",
            results.iter().map(|r| &r.candidate.word).collect::<Vec<_>>()
        );
    }
}
