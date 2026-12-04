//! 26 键全拼多笔连续滑行全局词网格解码器（对标水杉九键 `glide_lattice.rs` 与 Gboard HMM Word Lattice）。
//!
//! 解决旧版 `resolve_cross_stroke_backtrack` 仅做相邻 2 笔 `4×4` 贪心回溯的上限：
//! - 支持连续 `2..=6` 笔全拼滑行，在 `0..=m` 笔段边界构造包含单段边 `[i, i+1)` 与跨 2–3 笔整词边 `[i, i+2)`、`[i, i+3)` 的词网格 DAG；
//! - 有 `msime-glide.bin` 词前缀树时对跨笔整词零拷贝预剪枝，单次 `quanpin_exact_rows_for_keys` 批量查词；
//! - 执行 K-Best Viterbi（`BEAM = 32`）融合几何相对代价、清洗先验、跨笔整词奖励与零 SQL 语境转移（Bigram / Trigram / `.gram` / 个人转移）；
//! - 终态 Top-12 / Top-20 整句经共享 `GlideLmBackend`（iOS ONNX / 内置键盘神经模型）做整句流畅度终审，
//!   胜出整句可一次性回溯修正前 1–5 笔中的错判读音（如 `我想次草莓 → 我想吃草莓`、`换衣快点吃 → 换一块电池`、`去喽下去快递 → 去楼下取快递`）。

use std::collections::{HashMap, HashSet};

use crate::glide_lm::{score_neural_penalties, GlideLmBackend};
use crate::dictionary::DictRow;
use crate::pinyin::glide::{quanpin_syllable_keys, GlideLexiconBin};
use crate::shared_string::SharedString;
use crate::types::{CandidateSource, SchemeType, WordItem};

/// 26 键多笔词网格最多支持的连续全拼笔段数。
pub(super) const MAX_QUANPIN_LATTICE_STROKES: usize = 6;
/// 每笔保留参与词网格的最多备选读音条数。
const MAX_OPTIONS_PER_STROKE: usize = 8;
/// 词网格每层 Viterbi 束宽。
const LATTICE_BEAM_WIDTH: usize = 32;
/// 跨 2–3 笔整词奖励系数（每多合并一笔给予整词优势，抑制高频单字把真实跨笔整词拆散）。
const CROSS_SPAN_WHOLE_BONUS: f32 = 1.05;
/// 多词段拆分的边界代价（第 2 段起每多拆一个词段施加轻度代价）。
const SPAN_BREAK_COST: f32 = 0.42;
/// 词网格内零 SQL 语境转移权重。
const LATTICE_CONTEXT_WEIGHT: f32 = 0.95;
/// 被用户刚退格/取消拒绝的读音或跨笔组合罚分。
const REJECTED_EDGE_PENALTY: f32 = 2.20;
/// 多笔整句神经终审的几何护栏与分数竞争窗口：
/// 26 键上单字母差异（如 `chi` vs `ci`、`lou` vs `lo`）的几何差约 `0.6–1.4`，放宽至 `1.85` 可确保正确整句稳定进池。
const NEURAL_MULTI_GEOM_GUARD: f32 = 1.85;
const NEURAL_SCORE_WINDOW: f32 = 4.60;

/// 26 键单笔滑行中的一条高优读音选项。
#[derive(Debug, Clone)]
pub(super) struct QuanpinStrokeOption {
    /// 不带 `'` 的原始全拼字母串（用于回写 `editing_text` 与 `GlideStrokeNode`）。
    pub raw_spelling: String,
    /// 带 `'` 的规范全拼词典键（如 `"cao'mei"`、`"chi"`）。
    pub canonical_key: String,
    /// 相对本笔最优读音的纯几何代价差（`>= 0.0`）。
    pub rel_geom_cost: f32,
}

/// 26 键单笔滑行的紧凑词网格段节点。
#[derive(Debug, Clone)]
pub(super) struct QuanpinStrokeSegment {
    pub options: Vec<QuanpinStrokeOption>,
}

/// 26 键多笔词网格解出的一条完整候选路径。
#[derive(Debug, Clone)]
pub(super) struct QuanpinLatticeResult {
    pub row: WordItem,
    /// 该路径在 `0..m` 每一笔上对应的原始全拼字母串（用于自动回溯改写前序错判笔段）。
    pub stroke_spellings: Vec<String>,
    pub geom_cost: f32,
    pub score: f32,
}

/// 从单笔 `(spelling, geom_cost)` 备选列表构造紧凑的 `QuanpinStrokeSegment`（按几何代价归一化并去重）。
pub(super) fn build_quanpin_stroke_segment(
    alternatives: &[(String, f32)],
) -> QuanpinStrokeSegment {
    let min_geom = alternatives
        .iter()
        .map(|(_, g)| *g)
        .filter(|g| g.is_finite())
        .fold(f32::INFINITY, f32::min);
    let anchor = if min_geom.is_finite() { min_geom } else { 0.0 };
    let mut seen: HashSet<String> = HashSet::with_capacity(MAX_OPTIONS_PER_STROKE * 2);
    let mut options: Vec<QuanpinStrokeOption> = Vec::with_capacity(MAX_OPTIONS_PER_STROKE);
    for (raw, geom) in alternatives.iter().take(MAX_OPTIONS_PER_STROKE) {
        if raw.is_empty() || !raw.bytes().all(|b| b.is_ascii_lowercase()) {
            continue;
        }
        let rel = if geom.is_finite() {
            (*geom - anchor).max(0.0)
        } else {
            0.0
        };
        let keys = quanpin_syllable_keys(raw, 2);
        for key in keys {
            if key.is_empty() || !seen.insert(key.clone()) {
                continue;
            }
            options.push(QuanpinStrokeOption {
                raw_spelling: raw.clone(),
                canonical_key: key,
                rel_geom_cost: rel,
            });
            if options.len() >= MAX_OPTIONS_PER_STROKE {
                break;
            }
        }
        if options.len() >= MAX_OPTIONS_PER_STROKE {
            break;
        }
    }
    QuanpinStrokeSegment { options }
}

struct SpanEdgeSpec {
    start: usize,
    end: usize,
    canonical_key: String,
    stroke_spellings: Vec<String>,
    geom_cost: f32,
}

#[derive(Clone)]
struct BeamPath {
    word: String,
    canonical_pinyin: String,
    stroke_spellings: Vec<String>,
    geom_cost: f32,
    score: f32,
    min_weight: i64,
    span_count: usize,
}

/// 在 `segments`（`2..=MAX_QUANPIN_LATTICE_STROKES` 笔）上执行 26 键全局多笔词网格 K-Best Viterbi 解码，
/// 并可选调用共享神经 LM（iOS ONNX / 内置键盘模型）做整句终审重排。
#[allow(clippy::too_many_arguments)]
pub(super) fn decode_quanpin_multi_stroke_lattice<FExact, FContext>(
    segments: &[QuanpinStrokeSegment],
    glide_bin: Option<&GlideLexiconBin>,
    rescoring_context: &str,
    rejected_readings: Option<&[String]>,
    mut lm_backend: Option<GlideLmBackend<'_>>,
    uncond_cache: &mut HashMap<String, f32>,
    limit: usize,
    exact_rows_fn: FExact,
    context_bonuses_fn: FContext,
) -> Vec<QuanpinLatticeResult>
where
    FExact: FnOnce(&[String], usize) -> HashMap<String, Vec<DictRow>>,
    FContext: Fn(&[&str], Option<&str>) -> Vec<f32>,
{
    let m = segments.len();
    if m < 2 || limit == 0 || segments.iter().any(|s| s.options.is_empty()) {
        return Vec::new();
    }
    let has_trie = glide_bin.is_some_and(GlideLexiconBin::has_word_trie);

    // 1) 生成全部合法跨度边 `[start, end)`（1 笔单段 + 2..=3 笔跨段整词），有 `WordTrie` 时对跨段整词零拷贝预剪枝。
    let mut edges_by_start: Vec<Vec<SpanEdgeSpec>> = (0..m).map(|_| Vec::new()).collect();
    let mut unique_keys: HashSet<String> = HashSet::with_capacity(m * 16);
    let mut query_keys: Vec<String> = Vec::with_capacity(m * 16);
    let mut push_query = |key: &str| {
        if unique_keys.insert(key.to_owned()) {
            query_keys.push(key.to_owned());
        }
    };

    for i in 0..m {
        for opt in &segments[i].options {
            push_query(&opt.canonical_key);
            edges_by_start[i].push(SpanEdgeSpec {
                start: i,
                end: i + 1,
                canonical_key: opt.canonical_key.clone(),
                stroke_spellings: vec![opt.raw_spelling.clone()],
                geom_cost: opt.rel_geom_cost,
            });
        }
        // 跨 2 笔整词边 `[i, i+2)`
        if i + 2 <= m {
            let cap0 = segments[i].options.len().min(6);
            let cap1 = segments[i + 1].options.len().min(6);
            for o0 in &segments[i].options[..cap0] {
                let s0 = o0.canonical_key.bytes().filter(|&b| b == b'\'').count() + 1;
                if s0 >= 4 {
                    continue;
                }
                for o1 in &segments[i + 1].options[..cap1] {
                    let s1 = o1.canonical_key.bytes().filter(|&b| b == b'\'').count() + 1;
                    if s0 + s1 > 4 {
                        continue;
                    }
                    let combined = format!("{}'{}", o0.canonical_key, o1.canonical_key);
                    if has_trie
                        && glide_bin
                            .expect("checked has_word_trie")
                            .word_trie_reading_cost(&combined)
                            .is_none()
                    {
                        continue;
                    }
                    push_query(&combined);
                    edges_by_start[i].push(SpanEdgeSpec {
                        start: i,
                        end: i + 2,
                        canonical_key: combined,
                        stroke_spellings: vec![o0.raw_spelling.clone(), o1.raw_spelling.clone()],
                        geom_cost: o0.rel_geom_cost + o1.rel_geom_cost,
                    });
                }
            }
        }
        // 跨 3 笔整词边 `[i, i+3)`
        if i + 3 <= m {
            let cap0 = segments[i].options.len().min(if has_trie { 5 } else { 4 });
            let cap1 = segments[i + 1].options.len().min(if has_trie { 5 } else { 4 });
            let cap2 = segments[i + 2].options.len().min(if has_trie { 5 } else { 3 });
            for o0 in &segments[i].options[..cap0] {
                let s0 = o0.canonical_key.bytes().filter(|&b| b == b'\'').count() + 1;
                if s0 >= 3 {
                    continue;
                }
                for o1 in &segments[i + 1].options[..cap1] {
                    let s1 = o1.canonical_key.bytes().filter(|&b| b == b'\'').count() + 1;
                    if s0 + s1 >= 4 {
                        continue;
                    }
                    for o2 in &segments[i + 2].options[..cap2] {
                        let s2 = o2.canonical_key.bytes().filter(|&b| b == b'\'').count() + 1;
                        if s0 + s1 + s2 > 4 {
                            continue;
                        }
                        let combined = format!(
                            "{}'{}'{}",
                            o0.canonical_key, o1.canonical_key, o2.canonical_key
                        );
                        if has_trie
                            && glide_bin
                                .expect("checked has_word_trie")
                                .word_trie_reading_cost(&combined)
                                .is_none()
                        {
                            continue;
                        }
                        push_query(&combined);
                        edges_by_start[i].push(SpanEdgeSpec {
                            start: i,
                            end: i + 3,
                            canonical_key: combined,
                            stroke_spellings: vec![
                                o0.raw_spelling.clone(),
                                o1.raw_spelling.clone(),
                                o2.raw_spelling.clone(),
                            ],
                            geom_cost: o0.rel_geom_cost + o1.rel_geom_cost + o2.rel_geom_cost,
                        });
                    }
                }
            }
        }
    }

    if query_keys.is_empty() {
        return Vec::new();
    }

    // 2) 单次批量查词：每个跨度读音取前 4 条高频真实词典词（同时保留高频同音字如「去/取」「吃/次」「块/快」）。
    let exact_map = exact_rows_fn(&query_keys, 4);

    let mut layer_max_weight: HashMap<(usize, usize), f64> = HashMap::new();
    let mut layer_min_trie: HashMap<(usize, usize), f32> = HashMap::new();
    for i in 0..m {
        for edge in &edges_by_start[i] {
            if let Some(rows) = exact_map.get(&edge.canonical_key) {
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
                        .word_trie_reading_cost(&edge.canonical_key)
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

    // 3) K-Best Viterbi 逐层推进 `pos = 0..m`。
    let mut beams: Vec<Vec<BeamPath>> = (0..=m).map(|_| Vec::new()).collect();
    beams[0].push(BeamPath {
        word: String::new(),
        canonical_pinyin: String::new(),
        stroke_spellings: Vec::with_capacity(m),
        geom_cost: 0.0,
        score: 0.0,
        min_weight: i64::MAX,
        span_count: 0,
    });

    for pos in 0..m {
        if beams[pos].is_empty() {
            continue;
        }
        let current_beam = std::mem::take(&mut beams[pos]);
        let mut edge_candidates: Vec<(&SpanEdgeSpec, &str, &str, i64, f32)> = Vec::new();
        for edge in &edges_by_start[pos] {
            let Some(rows) = exact_map.get(&edge.canonical_key) else {
                continue;
            };
            let span_len = edge.end - edge.start;
            let key = (edge.start, edge.end);
            let max_w = layer_max_weight.get(&key).copied().unwrap_or(1.0).max(1.0);
            let min_tc = layer_min_trie.get(&key).copied();
            let reading_max = rows.first().map_or(1, |r| r.weight.max(1)) as f64;
            let trie_cost = if has_trie {
                glide_bin
                    .expect("checked has_word_trie")
                    .word_trie_reading_cost(&edge.canonical_key)
            } else {
                None
            };
            let whole_bonus = if span_len >= 2 {
                CROSS_SPAN_WHOLE_BONUS * (span_len - 1) as f32
            } else {
                0.0
            };
            let mut reject_pen = 0.0f32;
            if let Some(rej) = rejected_readings {
                let raw_joined = edge.stroke_spellings.join("'");
                if rej
                    .iter()
                    .any(|r| r == &raw_joined || r == &edge.canonical_key)
                {
                    reject_pen = REJECTED_EDGE_PENALTY;
                }
            }
            for row in rows {
                let sqlite_rel =
                    ((max_w / row.weight.max(1) as f64).ln() as f32 * 0.42).clamp(0.0, 3.8);
                let rel_freq = if let Some(min_t) = min_tc {
                    if let Some(tc) = trie_cost {
                        let within_rel = ((reading_max / row.weight.max(1) as f64).ln() as f32
                            * 0.42)
                            .clamp(0.0, 3.5);
                        let trie_rel = ((tc - min_t) * (0.42 / 0.22)).clamp(0.0, 3.2);
                        (sqlite_rel * 0.25 + (trie_rel + within_rel * 0.72) * 0.75).clamp(0.0, 4.2)
                    } else {
                        (sqlite_rel + 0.65).clamp(0.0, 4.2)
                    }
                } else {
                    sqlite_rel
                };
                // 单笔双音节及以上整词给予温和多音节对齐补偿，防止单音节百万级词频吞掉双字词。
                let syl_count = edge.canonical_key.bytes().filter(|&b| b == b'\'').count() + 1;
                let single_span_bonus = if span_len == 1 && syl_count >= 2 {
                    match syl_count {
                        2 => 0.75,
                        3 => 1.05,
                        _ => 1.25,
                    }
                } else {
                    0.0
                };
                let edge_base_cost =
                    edge.geom_cost + rel_freq - whole_bonus - single_span_bonus + reject_pen;
                edge_candidates.push((
                    edge,
                    row.value.as_str(),
                    row.key.as_str(),
                    row.weight,
                    edge_base_cost,
                ));
            }
        }
        if edge_candidates.is_empty() {
            continue;
        }

        let unique_edge_words: Vec<&str> = {
            let mut seen_w: HashSet<&str> = HashSet::with_capacity(edge_candidates.len());
            let mut list = Vec::with_capacity(edge_candidates.len());
            for &(_, w, _, _, _) in &edge_candidates {
                if seen_w.insert(w) {
                    list.push(w);
                }
            }
            list
        };
        let word_idx_map: HashMap<&str, usize> = unique_edge_words
            .iter()
            .enumerate()
            .map(|(idx, &w)| (w, idx))
            .collect();

        let mut ctx_cache: HashMap<String, Vec<f32>> = HashMap::new();
        for state in &current_beam {
            let extra_ctx = (!state.word.is_empty()).then_some(state.word.as_str());
            let ctx_key = state.word.as_str();
            if !ctx_cache.contains_key(ctx_key) {
                let bonuses = if !rescoring_context.is_empty() || extra_ctx.is_some() {
                    context_bonuses_fn(&unique_edge_words, extra_ctx)
                } else {
                    vec![0.0; unique_edge_words.len()]
                };
                ctx_cache.insert(ctx_key.to_owned(), bonuses);
            }
            let bonuses = &ctx_cache[ctx_key];
            let break_pen = if state.span_count > 0 {
                SPAN_BREAK_COST
            } else {
                0.0
            };

            for &(edge, word, canonical, weight, edge_base_cost) in &edge_candidates {
                let ctx_gain = word_idx_map
                    .get(word)
                    .and_then(|&idx| bonuses.get(idx).copied())
                    .unwrap_or(0.0)
                    .clamp(0.0, 4.5)
                    * LATTICE_CONTEXT_WEIGHT;
                let mut pair_reject_pen = 0.0f32;
                if let (Some(rej), Some(prev_sp)) = (rejected_readings, state.stroke_spellings.last())
                {
                    if let Some(first_sp) = edge.stroke_spellings.first() {
                        let pair = format!("{prev_sp}'{first_sp}");
                        if rej.iter().any(|r| r == &pair) {
                            pair_reject_pen = REJECTED_EDGE_PENALTY;
                        }
                    }
                }
                let next_score = state.score + edge_base_cost + break_pen - ctx_gain + pair_reject_pen;
                let next_geom = state.geom_cost + edge.geom_cost;

                let mut next_word = String::with_capacity(state.word.len() + word.len());
                next_word.push_str(&state.word);
                next_word.push_str(word);

                let mut next_py =
                    String::with_capacity(state.canonical_pinyin.len() + 1 + canonical.len());
                if !state.canonical_pinyin.is_empty() {
                    next_py.push_str(&state.canonical_pinyin);
                    next_py.push('\'');
                }
                next_py.push_str(canonical);

                let mut next_spellings = state.stroke_spellings.clone();
                next_spellings.extend(edge.stroke_spellings.iter().cloned());

                beams[edge.end].push(BeamPath {
                    word: next_word,
                    canonical_pinyin: next_py,
                    stroke_spellings: next_spellings,
                    geom_cost: next_geom,
                    score: next_score,
                    min_weight: state.min_weight.min(weight.max(1)),
                    span_count: state.span_count + 1,
                });
            }
        }

        // 每层结束按整句汉字去重并保留前 `LATTICE_BEAM_WIDTH` 条最优状态。
        for next_pos in (pos + 1)..=m {
            let layer = &mut beams[next_pos];
            if layer.len() <= 1 {
                continue;
            }
            layer.sort_by(|a, b| {
                a.score
                    .total_cmp(&b.score)
                    .then_with(|| a.geom_cost.total_cmp(&b.geom_cost))
                    .then_with(|| a.word.cmp(&b.word))
            });
            let mut seen_words: HashSet<String> = HashSet::with_capacity(LATTICE_BEAM_WIDTH * 2);
            layer.retain(|item| seen_words.insert(item.word.clone()));
            if next_pos < m {
                layer.truncate(LATTICE_BEAM_WIDTH);
            } else {
                layer.truncate(LATTICE_BEAM_WIDTH.max(limit * 2));
            }
        }
    }

    let final_beam = std::mem::take(&mut beams[m]);
    if final_beam.is_empty() {
        return Vec::new();
    }

    let mut results: Vec<QuanpinLatticeResult> = final_beam
        .into_iter()
        .map(|path| {
            let raw_pinyin = path.stroke_spellings.join("'");
            let is_single_whole = path.span_count == 1;
            let row = WordItem {
                pinyin: SharedString::from(raw_pinyin.as_str()),
                canonical_pinyin: SharedString::from(path.canonical_pinyin.as_str()),
                word: SharedString::from(path.word.as_str()),
                weight: if path.min_weight == i64::MAX {
                    1
                } else {
                    path.min_weight
                },
                source: if is_single_whole {
                    CandidateSource::Database
                } else {
                    CandidateSource::Generated
                },
                scheme: SchemeType::Quanpin,
                fixed_position: 0,
                fuzzy: false,
                corrected_from: SharedString::default(),
                sentence_association: false,
                sentence_words: Vec::new(),
                touch_supported: false,
                confident_correction: false,
            };
            QuanpinLatticeResult {
                row,
                stroke_spellings: path.stroke_spellings,
                geom_cost: path.geom_cost,
                score: path.score,
            }
        })
        .collect();

    // 4) 终态整句神经流畅度终审（复用共享 ONNX / 键盘神经模型 + 前缀多样性选池）。
    if let Some(ref mut backend) = lm_backend {
        if results.len() >= 2 {
            let leader_geom = results[0].geom_cost;
            let leader_score = results[0].score;
            let pool_cap = backend.pool_limit();
            let mut eligible: Vec<usize> = Vec::with_capacity(pool_cap * 2);
            for (idx, item) in results.iter().enumerate() {
                if item.row.word.is_empty() || item.row.word.is_ascii() {
                    continue;
                }
                let geom_ok = idx == 0 || item.geom_cost <= leader_geom + NEURAL_MULTI_GEOM_GUARD;
                let score_ok = idx == 0 || item.score <= leader_score + NEURAL_SCORE_WINDOW;
                if geom_ok && score_ok {
                    eligible.push(idx);
                }
            }
            let pool: Vec<usize> = if eligible.len() <= pool_cap {
                eligible
            } else {
                let mut picked = Vec::with_capacity(pool_cap);
                let mut deferred = Vec::new();
                let mut prefix_counts: HashMap<String, usize> = HashMap::with_capacity(16);
                for idx in eligible {
                    let w = results[idx].row.word.as_ref();
                    let n_chars = w.chars().count();
                    let prefix_len = n_chars.saturating_sub(2).max(2);
                    let prefix: String = w.chars().take(prefix_len).collect();
                    let cnt = prefix_counts.entry(prefix).or_insert(0);
                    if *cnt < 2 && picked.len() < pool_cap {
                        *cnt += 1;
                        picked.push(idx);
                    } else {
                        deferred.push(idx);
                    }
                }
                for idx in deferred {
                    if picked.len() >= pool_cap {
                        break;
                    }
                    picked.push(idx);
                }
                picked
            };
            if pool.len() >= 2 {
                let words: Vec<&str> = pool
                    .iter()
                    .map(|&idx| results[idx].row.word.as_ref())
                    .collect();
                if let Some((penalties, tail_bump)) =
                    score_neural_penalties(&words, rescoring_context, true, backend, uncond_cache)
                {
                    let mut in_pool = vec![false; results.len()];
                    for (&res_idx, &pen) in pool.iter().zip(penalties.iter()) {
                        results[res_idx].score += pen;
                        in_pool[res_idx] = true;
                    }
                    for (idx, item) in results.iter_mut().enumerate() {
                        if !in_pool[idx] {
                            item.score += tail_bump;
                        }
                    }
                    results.sort_by(|a, b| {
                        a.score
                            .total_cmp(&b.score)
                            .then_with(|| a.geom_cost.total_cmp(&b.geom_cost))
                            .then_with(|| b.row.weight.cmp(&a.row.weight))
                            .then_with(|| a.row.word.cmp(&b.row.word))
                    });
                }
            }
        }
    }

    results.truncate(limit);
    results
}

#[cfg(test)]
mod tests {
    use super::*;

    fn row(key: &str, value: &str, weight: i64) -> DictRow {
        DictRow {
            key: key.to_owned(),
            value: value.to_owned(),
            weight,
        }
    }

    #[test]
    fn quanpin_multi_stroke_lattice_backtracks_earlier_stroke_via_neural_lm() {
        // 模拟 4 笔连续 26 键滑行：第 3 笔几何略偏向 `ci`（次），但整句「我想吃草莓」在神经 LM 下显著胜出并自动回溯第 3 笔为 `chi`。
        let segments = vec![
            build_quanpin_stroke_segment(&[("wo".into(), 0.0)]),
            build_quanpin_stroke_segment(&[("xiang".into(), 0.0)]),
            build_quanpin_stroke_segment(&[("ci".into(), 0.0), ("chi".into(), 0.65)]),
            build_quanpin_stroke_segment(&[("caomei".into(), 0.0)]),
        ];
        struct MockScorer;
        impl crate::ordering::SentenceScorer for MockScorer {
            fn log_probabilities(&self, _context: &str, candidates: &[&str]) -> Vec<f32> {
                candidates
                    .iter()
                    .map(|&w| match w {
                        "我想吃草莓" => -1.4,
                        "我想次草莓" => -4.8,
                        _ => -6.0,
                    })
                    .collect()
            }
        }
        let scorer = MockScorer;
        let mut cache = HashMap::new();
        let results = decode_quanpin_multi_stroke_lattice(
            &segments,
            None,
            "",
            None,
            Some(GlideLmBackend::Scorer(&scorer)),
            &mut cache,
            8,
            |keys, _| {
                let mut map = HashMap::new();
                for k in keys {
                    match k.as_str() {
                        "wo" => {
                            map.insert(k.clone(), vec![row("wo", "我", 5_000_000)]);
                        }
                        "xiang" => {
                            map.insert(k.clone(), vec![row("xiang", "想", 3_000_000)]);
                        }
                        "ci" => {
                            map.insert(k.clone(), vec![row("ci", "次", 2_000_000)]);
                        }
                        "chi" => {
                            map.insert(k.clone(), vec![row("chi", "吃", 1_800_000)]);
                        }
                        "cao'mei" => {
                            map.insert(k.clone(), vec![row("cao'mei", "草莓", 600_000)]);
                        }
                        _ => {}
                    }
                }
                map
            },
            |words, _| vec![0.0; words.len()],
        );
        let best = results.first().expect("lattice result");
        assert_eq!(best.row.word.as_ref(), "我想吃草莓");
        assert_eq!(best.stroke_spellings, vec!["wo", "xiang", "chi", "caomei"]);
    }
}
