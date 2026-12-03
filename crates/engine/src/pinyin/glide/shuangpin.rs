//! 26 键双拼滑行解码：复用全拼轨迹预处理、SHARK2 圆角切弯+带状 DTW 与词典/二元语境重排，
//! 支持小鹤、自然码、手心/搜狗（手道）、微软（含 `;` 第 27 键）、智能 ABC 及用户自定义双拼方案。

use std::collections::{HashMap, HashSet};

use super::lexicon::{
    banded_dtw_mse_bounded, polyline_arc_len, resample_polyline, smooth_polyline_corners,
    LEXICON_ENDPOINT_NEAR, LEXICON_NEAR_DISTANCE, SHAPE_BASE_BIAS, SHAPE_LETTER_SCALE,
    SHAPE_POINTS, SHAPE_ROUNDED_BIAS,
};
use super::{
    resample, GlideDecodeMode, GlideHypothesis, GlideKeyboard, GlidePoint, Sample, ALIGN_SCALE,
    BACKTRACK_COST, BEAM, BOUNDARY_CONSONANT_REPEAT_COST, COMPOSITIONAL_SPLIT_PENALTY,
    DICTIONARY_WEIGHT, ENDPOINT_ALIGN_WEIGHT, ENDPOINT_NEAR_DISTANCE, LETTER_COST, LINE_SCALE,
    LONGER_WORD_MARGIN, MAX_GLIDE_LETTERS, MAX_SAMPLES, NEAR_DISTANCE, PREVIEW_BEAM,
    PREVIEW_TOKENS_PER_SAMPLE, SKIPPED_CORNER_COST, SKIPPED_DWELL_COST, SKIPPED_SLOW_COST,
    SYLLABLE_PRIOR_BASE, SYLLABLE_PRIOR_MAX_RARITY, SYLLABLE_PRIOR_SCALE, TOKENS_PER_SAMPLE,
    UNKNOWN_WORD_COST, WORD_SYLLABLE_BONUS,
};
use crate::pinyin::syllables::intact_pinyin_list;
use crate::shuangpin::query::normalize_input_with_delimiters;
use crate::shuangpin::utils::encode_pinyin;
use crate::shuangpin::ShuangpinProfile;

/// 26 个字母键 + 可选第 27 键 `;`（微软双拼 `ing` 或自定义双拼韵母）。
pub const SHUANGPIN_KEY_COUNT: usize = 27;
pub const SEMICOLON_KEY_INDEX: usize = 26;

/// 双拼单音节最多覆盖 8 音节（16 键）。
const MAX_SHUANGPIN_KEYS: usize = 16;
/// 同键双字母音节（如小鹤 `uu`=shu、`vv`=zhu、`ii`=chi、`aa`/`ee`/`oo`）在同采样点低价复对齐。
const SHUANGPIN_SAME_KEY_COST: f32 = 0.25;
/// 形状通道各分项权重（与 `lexicon.rs` 保持同一量纲）。
const SHAPE_MSE_SCALE: f32 = 34.0;
const LOC_MSE_SCALE: f32 = 4.2;
const LOC_PEAK_SCALE: f32 = 2.1;
const SHAPE_DIR_SCALE: f32 = 4.0;
const SHAPE_ARC_RATIO_SCALE: f32 = 5.0;
const DTW_BAND: usize = 2;

#[inline]
pub fn shuangpin_key_index(byte: u8) -> Option<usize> {
    if byte.is_ascii_lowercase() {
        Some(usize::from(byte - b'a'))
    } else if byte == b';' {
        Some(SEMICOLON_KEY_INDEX)
    } else {
        None
    }
}

#[inline]
pub fn shuangpin_key_byte(index: usize) -> u8 {
    if index == SEMICOLON_KEY_INDEX {
        b';'
    } else {
        b'a' + (index as u8)
    }
}

/// 词典高频词投影到当前双拼方案后的紧凑滑行索引条。
#[derive(Clone, Debug)]
pub struct ShuangpinGlideLexiconEntry {
    /// 纯双拼键序列（不含 `'`，例如小鹤 `"nihc"`、微软 `"m;tm"`）。
    pub code: Box<str>,
    /// 对应 `'` 分隔的标准全拼键（例如 `"ni'hao"`、`"ming'tian"`），供词典权重与语境重排直接查询。
    #[allow(dead_code)]
    pub quanpin_key: Box<str>,
    /// 经过的键位掩码（bit `0..26` 为 `a..z`，bit `26` 为 `;`）。
    pub key_mask: u32,
    pub last: u8,
}

impl ShuangpinGlideLexiconEntry {
    /// 将词典的 `'` 分隔全拼键按 `profile` 编码成紧凑双拼滑行条目。
    pub fn from_quanpin_key(quanpin_key: &str, profile: &ShuangpinProfile) -> Option<Self> {
        let encoded = encode_pinyin(quanpin_key, profile)?;
        let mut code = String::with_capacity(encoded.len());
        let mut mask = 0u32;
        for byte in encoded.bytes() {
            if byte == b'\'' {
                continue;
            }
            let idx = shuangpin_key_index(byte)?;
            mask |= 1u32 << idx;
            code.push(char::from(byte));
        }
        if !(2..=MAX_SHUANGPIN_KEYS).contains(&code.len()) || !code.len().is_multiple_of(2) {
            return None;
        }
        let last = shuangpin_key_index(code.as_bytes()[code.len() - 1])? as u8;
        Some(Self {
            code: code.into_boxed_str(),
            quanpin_key: quanpin_key.to_owned().into_boxed_str(),
            key_mask: mask,
            last,
        })
    }
}

/// 当前双拼方案的合法 2 键音节转换表与先验代价。
pub struct ShuangpinGlideTable {
    /// 每个首键 `0..26` 允许接的第二键掩码（bit `0..27`）。
    second_masks: [u32; 26],
    /// `(k1 * 27 + k2)` 对应的最优音节一元先验代价；非法组合为 `f32::INFINITY`。
    pair_prior: [f32; 26 * SHUANGPIN_KEY_COUNT],
    /// 首键 `0..26` 对应的全拼词库首字母集合（用于在 `PinyinDatabase` 中反查该双拼首键覆盖的词库分表）。
    quanpin_initials: [u32; 26],
}

impl ShuangpinGlideTable {
    pub fn build(profile: &ShuangpinProfile) -> Self {
        let mut freqs: HashMap<&'static str, u64> = HashMap::new();
        for line in crate::nine_key::SYLLABLE_FREQUENCY.lines() {
            let mut parts = line.split('\t');
            let (Some(syl), Some(weight)) = (parts.next(), parts.next()) else {
                continue;
            };
            if let Ok(w) = weight.parse::<u64>() {
                freqs.insert(syl, w);
            }
        }
        let max_freq = freqs.values().copied().max().unwrap_or(1).max(1) as f64;

        let mut second_masks = [0u32; 26];
        let mut pair_prior = [f32::INFINITY; 26 * SHUANGPIN_KEY_COUNT];
        let mut quanpin_initials = [0u32; 26];

        for &syllable in intact_pinyin_list() {
            let Some(code) = encode_pinyin(syllable, profile) else {
                continue;
            };
            let bytes = code.as_bytes();
            if bytes.len() != 2 {
                continue;
            }
            let (Some(k1), Some(k2)) = (shuangpin_key_index(bytes[0]), shuangpin_key_index(bytes[1]))
            else {
                continue;
            };
            if k1 >= 26 {
                continue;
            }
            let freq = freqs.get(syllable).copied().unwrap_or(1).max(1) as f64;
            let rarity = ((max_freq / freq).ln() as f32 * SYLLABLE_PRIOR_SCALE)
                .clamp(0.0, SYLLABLE_PRIOR_MAX_RARITY);
            let prior = SYLLABLE_PRIOR_BASE + rarity;
            second_masks[k1] |= 1u32 << k2;
            let slot = k1 * SHUANGPIN_KEY_COUNT + k2;
            pair_prior[slot] = pair_prior[slot].min(prior);
            if let Some(&first_qp) = syllable.as_bytes().first() {
                if first_qp.is_ascii_lowercase() {
                    quanpin_initials[k1] |= 1u32 << (first_qp - b'a');
                }
            }
        }

        Self {
            second_masks,
            pair_prior,
            quanpin_initials,
        }
    }

    /// 给定双拼起手键（`b'a'..=b'z'`），返回需要在 `PinyinDatabase` 中加载的全拼词库首字母列表。
    pub fn quanpin_initials_for_shuangpin_starts(&self, starts: &[u8]) -> Vec<u8> {
        let mut mask = 0u32;
        for &ch in starts {
            if ch.is_ascii_lowercase() {
                mask |= self.quanpin_initials[usize::from(ch - b'a')];
            }
        }
        (0..26u8)
            .filter(|&i| (mask & (1u32 << i)) != 0)
            .map(|i| b'a' + i)
            .collect()
    }
}

struct SpPrefix {
    keys: [u8; MAX_SHUANGPIN_KEYS],
    len: u8,
    costs: Vec<(usize, f32)>,
    prior: f32,
}

impl SpPrefix {
    fn empty() -> Self {
        Self {
            keys: [0; MAX_SHUANGPIN_KEYS],
            len: 0,
            costs: Vec::new(),
            prior: 0.0,
        }
    }

    #[inline]
    fn keys_slice(&self) -> &[u8] {
        &self.keys[..usize::from(self.len)]
    }
}

/// 27 键双拼滑行几何匹配与束搜索器（兼容 `;` 韵母键，双通道融合位置 DP + SHARK2 圆角/带状 DTW）。
pub struct ShuangpinGlideMatcher {
    centers: [Option<(f32, f32)>; SHUANGPIN_KEY_COUNT],
    align: [Option<Vec<f32>>; SHUANGPIN_KEY_COUNT],
    reach: [Vec<usize>; SHUANGPIN_KEY_COUNT],
    lines: Vec<Option<Vec<f32>>>,
    samples_xy: Vec<(f32, f32)>,
    count: usize,
    start_mask: u32,
    end_mask: u32,
    near_mask: u32,
    lex_start_mask: u32,
    lex_end_mask: u32,
    lex_near_mask: u32,
    stroke_raw: [(f32, f32); SHAPE_POINTS],
    stroke_norm: [(f32, f32); SHAPE_POINTS],
    stroke_dirs: [(f32, f32); SHAPE_POINTS - 1],
    stroke_arc_len: f32,
    start_point: (f32, f32),
    end_point: (f32, f32),
}

impl ShuangpinGlideMatcher {
    pub fn new(keyboard: &GlideKeyboard, points: &[GlidePoint]) -> Option<Self> {
        if !keyboard.is_valid()
            || points.len() < 2
            || points.iter().any(|p| !p.x.is_finite() || !p.y.is_finite())
        {
            return None;
        }
        let normalized: Vec<GlidePoint> = points
            .iter()
            .map(|p| GlidePoint {
                x: p.x / keyboard.key_width,
                y: p.y / keyboard.key_height,
                time_ms: p.time_ms,
            })
            .collect();
        let samples = resample(&normalized);
        if samples.len() < 2 {
            return None;
        }
        let letter_centers = keyboard.normalized_centers();
        let mut centers: [Option<(f32, f32)>; SHUANGPIN_KEY_COUNT] = [None; SHUANGPIN_KEY_COUNT];
        for i in 0..26 {
            centers[i] = Some(letter_centers[i]);
        }
        centers[SEMICOLON_KEY_INDEX] = keyboard.normalized_semicolon();

        let count = samples.len();
        let last = count - 1;
        let length: f32 = samples
            .windows(2)
            .map(|pair| ((pair[0].x - pair[1].x).powi(2) + (pair[0].y - pair[1].y).powi(2)).sqrt())
            .sum();
        let weight = length / (count - 1) as f32;
        let near = NEAR_DISTANCE * NEAR_DISTANCE;
        let endpoint_near = ENDPOINT_NEAR_DISTANCE * ENDPOINT_NEAR_DISTANCE;

        let squared: [Option<Vec<f32>>; SHUANGPIN_KEY_COUNT] = std::array::from_fn(|k| {
            centers[k].map(|(cx, cy)| {
                samples
                    .iter()
                    .map(|s| (s.x - cx).powi(2) + (s.y - cy).powi(2))
                    .collect()
            })
        });
        let start_limit = if (0..26).any(|k| squared[k].as_ref().is_some_and(|sq| sq[0] <= endpoint_near)) {
            endpoint_near
        } else {
            near
        };
        let end_limit = if (0..SHUANGPIN_KEY_COUNT)
            .any(|k| squared[k].as_ref().is_some_and(|sq| sq[last] <= endpoint_near))
        {
            endpoint_near
        } else {
            near
        };
        let reach: [Vec<usize>; SHUANGPIN_KEY_COUNT] = std::array::from_fn(|k| {
            let Some(sq) = squared[k].as_ref() else {
                return Vec::new();
            };
            (0..count)
                .filter(|&j| {
                    let limit = if j == 0 {
                        start_limit
                    } else if j == last {
                        end_limit
                    } else {
                        near
                    };
                    sq[j] <= limit
                })
                .collect()
        });
        let align: [Option<Vec<f32>>; SHUANGPIN_KEY_COUNT] = std::array::from_fn(|k| {
            let sq = squared[k].as_ref()?;
            (!reach[k].is_empty()).then(|| {
                sq.iter()
                    .enumerate()
                    .map(|(j, &d)| {
                        let base = d / ALIGN_SCALE;
                        if j == 0 || j == last {
                            base * ENDPOINT_ALIGN_WEIGHT
                        } else {
                            base
                        }
                    })
                    .collect()
            })
        });
        let mut lines = vec![None; SHUANGPIN_KEY_COUNT * SHUANGPIN_KEY_COUNT];
        for from in 0..SHUANGPIN_KEY_COUNT {
            let (Some(_), Some(a)) = (align[from].as_ref(), centers[from]) else {
                continue;
            };
            for to in 0..SHUANGPIN_KEY_COUNT {
                let (Some(_), Some(b)) = (align[to].as_ref(), centers[to]) else {
                    continue;
                };
                let (dx, dy) = (b.0 - a.0, b.1 - a.1);
                let span = dx * dx + dy * dy;
                let seg_len = span.sqrt();
                let mut total = 0.0f32;
                let mut previous: Option<&Sample> = None;
                lines[from * SHUANGPIN_KEY_COUNT + to] = Some(
                    samples
                        .iter()
                        .map(|s| {
                            if let Some(p) = previous.filter(|_| seg_len > 0.0) {
                                let along = ((s.x - p.x) * dx + (s.y - p.y) * dy) / seg_len;
                                total += (-along).max(0.0) * BACKTRACK_COST;
                            }
                            previous = Some(s);
                            let t = if span > 0.0 {
                                (((s.x - a.0) * dx + (s.y - a.1) * dy) / span).clamp(0.0, 1.0)
                            } else {
                                0.0
                            };
                            let off = (s.x - a.0 - dx * t).powi(2) + (s.y - a.1 - dy * t).powi(2);
                            total += off / LINE_SCALE * weight;
                            if s.dwell {
                                total += SKIPPED_DWELL_COST;
                            } else if s.slow {
                                total += SKIPPED_SLOW_COST;
                            }
                            if s.corner && !s.dwell {
                                total += SKIPPED_CORNER_COST;
                            }
                            total
                        })
                        .collect(),
                );
            }
        }

        let mut start_mask = 0u32;
        let mut end_mask = 0u32;
        let mut near_mask = 0u32;
        for k in 0..SHUANGPIN_KEY_COUNT {
            if !reach[k].is_empty() {
                near_mask |= 1u32 << k;
                if k < 26 && reach[k].first() == Some(&0) {
                    start_mask |= 1u32 << k;
                }
                if reach[k].last() == Some(&last) {
                    end_mask |= 1u32 << k;
                }
            }
        }
        let lex_near_sq = LEXICON_NEAR_DISTANCE * LEXICON_NEAR_DISTANCE;
        let lex_end_sq = LEXICON_ENDPOINT_NEAR * LEXICON_ENDPOINT_NEAR;
        let start_point = (samples[0].x, samples[0].y);
        let end_point = (samples[last].x, samples[last].y);
        let mut lex_start_mask = start_mask;
        let mut lex_end_mask = end_mask;
        let mut lex_near_mask = near_mask;
        for k in 0..SHUANGPIN_KEY_COUNT {
            let Some((cx, cy)) = centers[k] else {
                continue;
            };
            if k < 26 {
                let d0 = (start_point.0 - cx).powi(2) + (start_point.1 - cy).powi(2);
                if d0 <= lex_end_sq {
                    lex_start_mask |= 1u32 << k;
                }
            }
            let d1 = (end_point.0 - cx).powi(2) + (end_point.1 - cy).powi(2);
            if d1 <= lex_end_sq {
                lex_end_mask |= 1u32 << k;
            }
            if (lex_near_mask & (1u32 << k)) == 0
                && samples
                    .iter()
                    .any(|s| (s.x - cx).powi(2) + (s.y - cy).powi(2) <= lex_near_sq)
            {
                lex_near_mask |= 1u32 << k;
            }
        }
        let sample_coords: Vec<(f32, f32)> = samples.iter().map(|s| (s.x, s.y)).collect();
        let (stroke_raw, stroke_norm, stroke_dirs, stroke_arc_len) = resample_polyline(&sample_coords);
        Some(Self {
            centers,
            align,
            reach,
            lines,
            samples_xy: sample_coords,
            count,
            start_mask,
            end_mask,
            near_mask,
            lex_start_mask,
            lex_end_mask,
            lex_near_mask,
            stroke_raw,
            stroke_norm,
            stroke_dirs,
            stroke_arc_len,
            start_point,
            end_point,
        })
    }

    /// 供双拼词典直评查询的起手键（`b'a'..=b'z'`）。
    pub fn lexicon_starting_keys(&self) -> Vec<u8> {
        (0..26u8)
            .filter(|&k| (self.lex_start_mask & (1u32 << k)) != 0)
            .map(|k| b'a' + k)
            .collect()
    }

    /// 开放双拼 2 键音节束搜索：允许任意合法双拼 2 键序列（覆盖词库外新词、人名、长短语）。
    pub fn decode_beam(
        &self,
        table: &ShuangpinGlideTable,
        limit: usize,
        mode: GlideDecodeMode,
    ) -> Vec<GlideHypothesis> {
        if limit == 0 {
            return Vec::new();
        }
        let beam = match mode {
            GlideDecodeMode::Final => BEAM,
            GlideDecodeMode::Preview => PREVIEW_BEAM,
        };
        let tokens_per_sample = match mode {
            GlideDecodeMode::Final => TOKENS_PER_SAMPLE,
            GlideDecodeMode::Preview => PREVIEW_TOKENS_PER_SAMPLE,
        };
        let count = self.count;
        let last = count - 1;
        let near: Vec<u8> = (0..SHUANGPIN_KEY_COUNT as u8)
            .filter(|&k| self.align[usize::from(k)].is_some())
            .collect();

        let mut level: Vec<SpPrefix> = Vec::new();
        for &k1 in &near {
            if k1 >= 26 || table.second_masks[usize::from(k1)] == 0 {
                continue;
            }
            if self.reach[usize::from(k1)].first() != Some(&0) {
                continue;
            }
            let cost = self.align[usize::from(k1)].as_ref().expect("near")[0] + LETTER_COST;
            let mut prefix = SpPrefix::empty();
            prefix.keys[0] = k1;
            prefix.len = 1;
            prefix.costs.push((0, cost));
            prefix.prior = SYLLABLE_PRIOR_BASE;
            level.push(prefix);
        }

        let mut finals: Vec<GlideHypothesis> = Vec::new();
        let mut floors = vec![f32::INFINITY; count];
        let mut scratch_at: Vec<Vec<(f32, usize, usize)>> = (0..count).map(|_| Vec::new()).collect();
        let mut scratch_keep: Vec<Vec<bool>> = Vec::new();
        let mut recycled: Vec<SpPrefix> = Vec::new();

        for step_len in 2..=MAX_SHUANGPIN_KEYS {
            let completes_syllable = step_len % 2 == 0;
            floors.fill(f32::INFINITY);
            let mut next = Vec::new();

            for prefix in &level {
                let p_keys = prefix.keys_slice();
                let from = usize::from(*p_keys.last().expect("non-empty"));
                let earliest = prefix.costs[0].0;
                let allowed_mask = if completes_syllable {
                    if from >= 26 {
                        0
                    } else {
                        table.second_masks[from]
                    }
                } else {
                    (1u32 << 26) - 1
                };
                if allowed_mask == 0 {
                    continue;
                }
                for &key in &near {
                    if (allowed_mask & (1u32 << key)) == 0 {
                        continue;
                    }
                    let key_idx = usize::from(key);
                    let is_repeat = key_idx == from;
                    let last_reach = self.reach[key_idx].last();
                    if if is_repeat {
                        last_reach < Some(&earliest)
                    } else {
                        last_reach <= Some(&earliest)
                    } {
                        continue;
                    }
                    let line = self.lines[from * SHUANGPIN_KEY_COUNT + key_idx]
                        .as_deref()
                        .expect("lines filled for near keys");
                    let align = self.align[key_idx].as_deref().expect("near");
                    let same_point_repeat_cost = if completes_syllable {
                        SHUANGPIN_SAME_KEY_COST
                    } else {
                        BOUNDARY_CONSONANT_REPEAT_COST
                    };
                    let step_cost = if is_repeat {
                        LETTER_COST + same_point_repeat_cost
                    } else {
                        LETTER_COST
                    };
                    let added_prior = if completes_syllable {
                        let pair_cost = table.pair_prior[from * SHUANGPIN_KEY_COUNT + key_idx];
                        if !pair_cost.is_finite() {
                            continue;
                        }
                        pair_cost - SYLLABLE_PRIOR_BASE
                    } else {
                        SYLLABLE_PRIOR_BASE
                    };
                    let mut candidate = recycled.pop().unwrap_or_else(SpPrefix::empty);
                    candidate.keys[..p_keys.len()].copy_from_slice(p_keys);
                    candidate.keys[p_keys.len()] = key;
                    candidate.len = (p_keys.len() + 1) as u8;
                    candidate.prior = prefix.prior + added_prior;
                    candidate.costs.clear();

                    let mut best = f32::INFINITY;
                    let mut taken = 0usize;
                    for &j in &self.reach[key_idx] {
                        while taken < prefix.costs.len() && prefix.costs[taken].0 < j {
                            let (i, c) = prefix.costs[taken];
                            best = best.min(c - line[i]);
                            taken += 1;
                        }
                        let mut cost = if best.is_finite() {
                            best + line[j - 1] + align[j] + step_cost
                        } else {
                            f32::INFINITY
                        };
                        if is_repeat
                            && taken < prefix.costs.len()
                            && prefix.costs[taken].0 == j
                        {
                            cost = cost.min(prefix.costs[taken].1 + same_point_repeat_cost);
                        }
                        if !cost.is_finite() {
                            continue;
                        }
                        let ranked = cost + candidate.prior;
                        if ranked <= floors[j] + beam {
                            floors[j] = floors[j].min(ranked);
                            candidate.costs.push((j, cost));
                        }
                    }
                    if candidate.costs.is_empty() {
                        recycled.push(candidate);
                        continue;
                    }
                    next.push(candidate);
                }
            }

            recycled.append(&mut level);
            // 剪枝每个采样点保留前 `tokens_per_sample` 条前缀。
            for bucket in &mut scratch_at {
                bucket.clear();
            }
            for (p_idx, prefix) in next.iter().enumerate() {
                for (entry, &(j, cost)) in prefix.costs.iter().enumerate() {
                    scratch_at[j].push((cost + prefix.prior, p_idx, entry));
                }
            }
            scratch_keep.resize_with(next.len(), Vec::new);
            for (prefix, keep) in next.iter().zip(&mut scratch_keep) {
                keep.clear();
                keep.resize(prefix.costs.len(), false);
            }
            for tokens in &mut scratch_at {
                if tokens.len() > tokens_per_sample {
                    tokens.select_nth_unstable_by(tokens_per_sample - 1, |a, b| a.0.total_cmp(&b.0));
                    tokens.truncate(tokens_per_sample);
                }
                let floor = tokens.iter().map(|t| t.0).fold(f32::INFINITY, f32::min);
                for &(cost, p_idx, entry) in tokens.iter() {
                    if cost <= floor + beam {
                        scratch_keep[p_idx][entry] = true;
                    }
                }
            }
            for (prefix, keep) in next.iter_mut().zip(&scratch_keep) {
                let mut flags = keep.iter();
                prefix.costs.retain(|_| *flags.next().expect("flag"));
            }
            let current = std::mem::take(&mut next);
            next = Vec::with_capacity(current.len());
            for prefix in current {
                if prefix.costs.is_empty() {
                    recycled.push(prefix);
                } else {
                    next.push(prefix);
                }
            }

            if completes_syllable {
                for prefix in &next {
                    if let Some(&(at, cost)) = prefix.costs.last() {
                        if at == last {
                            let code: String = prefix
                                .keys_slice()
                                .iter()
                                .map(|&k| char::from(shuangpin_key_byte(usize::from(k))))
                                .collect();
                            finals.push(GlideHypothesis {
                                letters: code,
                                cost,
                            });
                        }
                    }
                }
                if finals.len() >= limit {
                    finals.select_nth_unstable_by(limit - 1, |a, b| a.cost.total_cmp(&b.cost));
                    finals.truncate(limit);
                    let ceiling = finals
                        .iter()
                        .map(|h| h.cost)
                        .fold(f32::NEG_INFINITY, f32::max)
                        + LONGER_WORD_MARGIN;
                    for prefix in &mut next {
                        prefix.costs.retain(|&(_, c)| c < ceiling);
                    }
                    let current = std::mem::take(&mut next);
                    next = current
                        .into_iter()
                        .filter_map(|prefix| {
                            if prefix.costs.is_empty() {
                                recycled.push(prefix);
                                None
                            } else {
                                Some(prefix)
                            }
                        })
                        .collect();
                }
            }
            if next.is_empty() {
                break;
            }
            level = next;
        }

        finals.sort_by(|a, b| {
            a.cost
                .total_cmp(&b.cost)
                .then_with(|| a.letters.cmp(&b.letters))
        });
        finals.truncate(limit);
        finals
    }

    /// 扫描双拼词典直评条目，结合 27 键严格位置 DP 与 SHARK2 锐角/Chaikin 圆角+带状 DTW 双通道计分。
    pub fn score_lexicon(
        &self,
        entries: &[ShuangpinGlideLexiconEntry],
        limit: usize,
        mode: GlideDecodeMode,
    ) -> Vec<GlideHypothesis> {
        if limit == 0 || entries.is_empty() {
            return Vec::new();
        }
        let mut results: Vec<GlideHypothesis> = Vec::with_capacity(limit.min(32));
        for entry in entries {
            if (self.lex_end_mask & (1u32 << entry.last)) == 0
                || (entry.key_mask & !self.lex_near_mask) != 0
            {
                continue;
            }
            if let Some(cost) = self.score_dual(&entry.code, mode) {
                results.push(GlideHypothesis {
                    letters: entry.code.as_ref().to_owned(),
                    cost,
                });
            }
        }
        if results.len() > limit {
            results.select_nth_unstable_by(limit - 1, |a, b| {
                a.cost
                    .total_cmp(&b.cost)
                    .then_with(|| a.letters.cmp(&b.letters))
            });
            results.truncate(limit);
        }
        results.sort_by(|a, b| {
            a.cost
                .total_cmp(&b.cost)
                .then_with(|| a.letters.cmp(&b.letters))
        });
        results
    }

    pub fn score_dual(&self, code: &str, mode: GlideDecodeMode) -> Option<f32> {
        const SHAPE_OUT_OF_REACH_PENALTY: f32 = 1.5;
        let tight = self.score_strict(code);
        let unique_len = code
            .as_bytes()
            .iter()
            .enumerate()
            .filter(|&(i, &b)| i == 0 || code.as_bytes()[i - 1] != b)
            .count();
        if let Some(t) = tight {
            if t <= SHAPE_BASE_BIAS + unique_len as f32 * SHAPE_LETTER_SCALE {
                return Some(t);
            }
            if unique_len < 4 && t < unique_len as f32 * 1.45 {
                return Some(t);
            }
            if let Some(s) = self.score_shape_channel(code, mode) {
                return Some(t.min(s));
            }
            return Some(t);
        }
        self.score_shape_channel(code, mode)
            .map(|s| s + SHAPE_OUT_OF_REACH_PENALTY)
    }

    fn score_strict(&self, code: &str) -> Option<f32> {
        let bytes = code.as_bytes();
        if !(2..=MAX_SHUANGPIN_KEYS).contains(&bytes.len()) {
            return None;
        }
        let first = shuangpin_key_index(bytes[0])?;
        let last = shuangpin_key_index(bytes[bytes.len() - 1])?;
        if (self.start_mask & (1u32 << first)) == 0 || (self.end_mask & (1u32 << last)) == 0 {
            return None;
        }
        let mut keys = [0usize; MAX_SHUANGPIN_KEYS];
        let mut len = 0usize;
        let mut repeats = 0usize;
        for &b in bytes {
            let idx = shuangpin_key_index(b)?;
            if (self.near_mask & (1u32 << idx)) == 0 {
                return None;
            }
            if len > 0 && keys[len - 1] == idx {
                repeats += 1;
                continue;
            }
            keys[len] = idx;
            len += 1;
        }
        let first_align = self.align[first].as_ref()?;
        if len == 1 {
            // 同键两字母单音节（如 `uu`/`vv`/`ii`/`aa`）：首尾都在同一键。
            let base = first_align[0] + first_align[self.count - 1] + LETTER_COST;
            return Some(base + repeats as f32 * SHUANGPIN_SAME_KEY_COST);
        }
        let mut costs = [f32::INFINITY; MAX_SAMPLES];
        costs[0] = first_align[0] + LETTER_COST;
        let mut from = first;
        for &to in &keys[1..len] {
            let line = self.lines[from * SHUANGPIN_KEY_COUNT + to].as_deref()?;
            let align = self.align[to].as_deref()?;
            let mut next = [f32::INFINITY; MAX_SAMPLES];
            let mut best = f32::INFINITY;
            let mut cursor = 0usize;
            for &at in &self.reach[to] {
                if at == 0 {
                    continue;
                }
                while cursor < at {
                    let c = costs[cursor];
                    if c.is_finite() {
                        best = best.min(c - line[cursor]);
                    }
                    cursor += 1;
                }
                if best.is_finite() {
                    next[at] = best + line[at - 1] + align[at] + LETTER_COST;
                }
            }
            costs = next;
            from = to;
        }
        let score = costs[self.count - 1];
        score
            .is_finite()
            .then_some(score + repeats as f32 * SHUANGPIN_SAME_KEY_COST)
    }

    fn eval_shape_template(
        &self,
        coords: &[(f32, f32)],
        first: usize,
        last: usize,
        unique_len: usize,
        repeats: usize,
        extra_bias: f32,
    ) -> Option<f32> {
        let stroke_len = self.stroke_arc_len.max(0.5);
        let approx_arc_len = polyline_arc_len(coords);
        let arc_ratio = approx_arc_len.max(0.5) / stroke_len;
        let max_arc_ratio = if stroke_len < 5.5 { 1.48 } else { 1.75 };
        if !(0.60..=max_arc_ratio).contains(&arc_ratio) {
            return None;
        }
        let (word_raw, word_norm, word_dirs, word_arc_len) = resample_polyline(coords);
        let arc_ratio = word_arc_len.max(0.5) / stroke_len;
        let arc_penalty = arc_ratio.ln().abs() * SHAPE_ARC_RATIO_SCALE;

        let shape_mse = banded_dtw_mse_bounded(&self.stroke_norm, &word_norm, 0.26);
        if shape_mse > 0.26 {
            return None;
        }
        let loc_mse = banded_dtw_mse_bounded(&self.stroke_raw, &word_raw, 3.2);
        if loc_mse > 3.2 {
            return None;
        }
        let mut peak_loc_d2 = 0.0f32;
        for i in 0..SHAPE_POINTS {
            let j_start = i.saturating_sub(DTW_BAND);
            let j_end = (i + DTW_BAND).min(SHAPE_POINTS - 1);
            let mut best_d2 = f32::INFINITY;
            for j in j_start..=j_end {
                let dx = self.stroke_raw[i].0 - word_raw[j].0;
                let dy = self.stroke_raw[i].1 - word_raw[j].1;
                best_d2 = best_d2.min(dx * dx + dy * dy);
            }
            peak_loc_d2 = peak_loc_d2.max(best_d2);
        }
        let peak_excess = (peak_loc_d2 - 0.50).max(0.0);
        let mut dir_mismatch = 0.0f32;
        for k in 0..(SHAPE_POINTS - 1) {
            let dot = self.stroke_dirs[k].0 * word_dirs[k].0
                + self.stroke_dirs[k].1 * word_dirs[k].1;
            dir_mismatch += (1.0 - dot).max(0.0);
        }
        let dir_mean = dir_mismatch / (SHAPE_POINTS - 1) as f32;

        let sc = self.centers[first]?;
        let ec = self.centers[last]?;
        let start_d2 = (self.start_point.0 - sc.0).powi(2) + (self.start_point.1 - sc.1).powi(2);
        let end_d2 = (self.end_point.0 - ec.0).powi(2) + (self.end_point.1 - ec.1).powi(2);
        let endpoint_cost = (start_d2 + end_d2) / ALIGN_SCALE * ENDPOINT_ALIGN_WEIGHT;

        let cost = SHAPE_BASE_BIAS
            + extra_bias
            + endpoint_cost
            + arc_penalty
            + shape_mse * SHAPE_MSE_SCALE
            + loc_mse * LOC_MSE_SCALE
            + peak_excess * LOC_PEAK_SCALE
            + dir_mean * SHAPE_DIR_SCALE
            + unique_len as f32 * SHAPE_LETTER_SCALE
            + repeats as f32 * SHUANGPIN_SAME_KEY_COST;
        cost.is_finite().then_some(cost)
    }

    fn score_shape_channel(&self, code: &str, mode: GlideDecodeMode) -> Option<f32> {
        let bytes = code.as_bytes();
        if !(3..=MAX_SHUANGPIN_KEYS).contains(&bytes.len()) {
            return None;
        }
        let first = shuangpin_key_index(bytes[0])?;
        let last = shuangpin_key_index(bytes[bytes.len() - 1])?;
        if (self.lex_start_mask & (1u32 << first)) == 0 || (self.lex_end_mask & (1u32 << last)) == 0 {
            return None;
        }
        let mut coords = [(0.0f32, 0.0f32); MAX_GLIDE_LETTERS];
        let mut len = 0usize;
        let mut repeats = 0usize;
        let mut prev_idx = usize::MAX;
        for &b in bytes {
            let idx = shuangpin_key_index(b)?;
            if (self.lex_near_mask & (1u32 << idx)) == 0 {
                return None;
            }
            if idx == prev_idx {
                repeats += 1;
                continue;
            }
            coords[len] = self.centers[idx]?;
            len += 1;
            prev_idx = idx;
        }
        if len < 3 {
            return None;
        }
        let sharp = self.eval_shape_template(&coords[..len], first, last, len, repeats, 0.0);
        if mode == GlideDecodeMode::Preview {
            return sharp;
        }
        let mut rounded_buf = [(0.0f32, 0.0f32); MAX_GLIDE_LETTERS * 2];
        let rlen = smooth_polyline_corners(&coords[..len], &mut rounded_buf);
        let rounded = self.eval_shape_template(
            &rounded_buf[..rlen],
            first,
            last,
            len,
            repeats,
            SHAPE_ROUNDED_BIAS,
        );
        match (sharp, rounded) {
            (Some(a), Some(b)) => Some(a.min(b)),
            (Some(a), None) => Some(a),
            (None, Some(b)) => Some(b),
            (None, None) => None,
        }
    }

    /// 反向对齐已确认上屏的双拼键序列到采样点（仅收集 `0..26` 字母键供 `GlideKeyCalibrator` 学习）。
    pub fn align_shuangpin_keys(&self, code: &str) -> Option<Vec<(usize, f32, f32)>> {
        let bytes = code.as_bytes();
        if !(2..=MAX_SHUANGPIN_KEYS).contains(&bytes.len()) {
            return None;
        }
        let mut keys = [0usize; MAX_SHUANGPIN_KEYS];
        let mut len = 0usize;
        for &b in bytes {
            if b == b'\'' {
                continue;
            }
            let idx = shuangpin_key_index(b)?;
            if (self.near_mask & (1u32 << idx)) == 0 {
                return None;
            }
            if len == 0 || keys[len - 1] != idx {
                if len >= MAX_SHUANGPIN_KEYS {
                    return None;
                }
                keys[len] = idx;
                len += 1;
            }
        }
        if len < 2 {
            return None;
        }
        let first = keys[0];
        let last = keys[len - 1];
        if (self.start_mask & (1u32 << first)) == 0 || (self.end_mask & (1u32 << last)) == 0 {
            return None;
        }
        let first_align = self.align[first].as_ref()?;
        let mut costs = [f32::INFINITY; MAX_SAMPLES];
        let mut back = [[0u8; MAX_SAMPLES]; MAX_SHUANGPIN_KEYS];
        costs[0] = first_align[0] + LETTER_COST;
        let mut from = first;
        for step in 1..len {
            let to = keys[step];
            let line = self.lines[from * SHUANGPIN_KEY_COUNT + to].as_deref()?;
            let align = self.align[to].as_deref()?;
            let mut next = [f32::INFINITY; MAX_SAMPLES];
            let mut best = f32::INFINITY;
            let mut best_prev = 0usize;
            let mut cursor = 0usize;
            for &at in &self.reach[to] {
                if at == 0 {
                    continue;
                }
                while cursor < at {
                    let c = costs[cursor];
                    if c.is_finite() {
                        let cand = c - line[cursor];
                        if cand < best {
                            best = cand;
                            best_prev = cursor;
                        }
                    }
                    cursor += 1;
                }
                if best.is_finite() {
                    next[at] = best + line[at - 1] + align[at] + LETTER_COST;
                    back[step][at] = best_prev as u8;
                }
            }
            costs = next;
            from = to;
        }
        if !costs[self.count - 1].is_finite() {
            return None;
        }
        let mut positions = [0usize; MAX_SHUANGPIN_KEYS];
        let mut cur = self.count - 1;
        for step in (0..len).rev() {
            positions[step] = cur;
            if step > 0 {
                cur = usize::from(back[step][cur]);
            }
        }
        let mut result = Vec::with_capacity(len);
        for step in 0..len {
            if keys[step] < 26 {
                let sample = self.samples_xy[positions[step]];
                result.push((keys[step], sample.0, sample.1));
            }
        }
        (!result.is_empty()).then_some(result)
    }
}

/// 按词典权重、2–6 音节多词组合 DP 与连续滑行跨笔前缀整词桥接，对双拼滑行假设进行联合重排。
pub fn rank_shuangpin_by_dictionary_with_prefix(
    hypotheses: Vec<GlideHypothesis>,
    profile: &ShuangpinProfile,
    prefix_quanpin_syllables: Option<&str>,
    weights: impl FnOnce(&[String]) -> HashMap<String, i64>,
) -> Vec<GlideHypothesis> {
    const MAX_COMP_SYLLABLES: usize = 6;
    let prefix_syllables = prefix_quanpin_syllables.filter(|p| !p.is_empty());
    let decoded_keys: Vec<String> = hypotheses
        .iter()
        .map(|h| normalize_input_with_delimiters(&h.letters, profile))
        .collect();
    let mut unique: HashSet<String> = HashSet::with_capacity(decoded_keys.len() * 4);
    let mut keys: Vec<String> = Vec::with_capacity(decoded_keys.len() * 4);
    for qp_key in &decoded_keys {
        if qp_key.is_empty() {
            continue;
        }
        if unique.insert(qp_key.clone()) {
            keys.push(qp_key.clone());
        }
        let parts: Vec<&str> = qp_key.split('\'').filter(|s| !s.is_empty()).collect();
        for &syl in &parts {
            if unique.insert(syl.to_owned()) {
                keys.push(syl.to_owned());
            }
        }
        if let Some(prefix) = prefix_syllables {
            let combined = format!("{prefix}'{qp_key}");
            if unique.insert(combined.clone()) {
                keys.push(combined);
            }
        }
        if (3..=MAX_COMP_SYLLABLES).contains(&parts.len()) {
            for start in 0..parts.len() {
                for span in 2..=3 {
                    let end = start + span;
                    if end > parts.len() || (start == 0 && end == parts.len()) {
                        continue;
                    }
                    let sub = parts[start..end].join("'");
                    if unique.insert(sub.clone()) {
                        keys.push(sub);
                    }
                }
            }
        }
    }
    let known = weights(&keys);
    let mut ranked: Vec<GlideHypothesis> = hypotheses
        .into_iter()
        .zip(decoded_keys)
        .map(|(hyp, qp_key)| {
            let parts: Vec<&str> = qp_key.split('\'').filter(|s| !s.is_empty()).collect();
            let k = parts.len();
            let mut best_word: Option<f32> = None;
            if k > 0 {
                if let Some(prefix) = prefix_syllables {
                    let combined = format!("{prefix}'{qp_key}");
                    if let Some(&cw) = known.get(&combined) {
                        let s = (cw.max(0) as f32).ln_1p() + WORD_SYLLABLE_BONUS * (k as f32);
                        best_word = Some(best_word.map_or(s, |b| b.max(s)));
                    }
                }
                if let Some(&w) = known.get(&qp_key) {
                    let s = (w.max(0) as f32).ln_1p() + WORD_SYLLABLE_BONUS * (k - 1) as f32;
                    best_word = Some(best_word.map_or(s, |b| b.max(s)));
                }
            }
            let dict_score = best_word.unwrap_or_else(|| {
                if (2..=MAX_COMP_SYLLABLES).contains(&k) {
                    let mut dp = [[(f32::NEG_INFINITY, f32::NEG_INFINITY); MAX_COMP_SYLLABLES + 1];
                        MAX_COMP_SYLLABLES + 1];
                    dp[0][0] = (f32::INFINITY, 0.0);
                    for start in 0..k {
                        for segs in 0..=start {
                            let (base_min, base_sum) = dp[start][segs];
                            if !base_sum.is_finite() {
                                continue;
                            }
                            for span in 1..=3.min(k - start) {
                                if start == 0 && span == k {
                                    continue;
                                }
                                let sub = if span == 1 {
                                    parts[start].to_owned()
                                } else {
                                    parts[start..start + span].join("'")
                                };
                                let Some(&w) = known.get(&sub) else {
                                    continue;
                                };
                                let ln_w = (w.max(0) as f32).ln_1p();
                                let next_min = base_min.min(ln_w);
                                let next_sum = base_sum + ln_w;
                                let next_metric =
                                    next_min * 0.65 + (next_sum / (segs + 1) as f32) * 0.35;
                                let (cur_min, cur_sum) = dp[start + span][segs + 1];
                                let cur_metric = if cur_sum.is_finite() {
                                    cur_min * 0.65 + (cur_sum / (segs + 1) as f32) * 0.35
                                } else {
                                    f32::NEG_INFINITY
                                };
                                if next_metric > cur_metric {
                                    dp[start + span][segs + 1] = (next_min, next_sum);
                                }
                            }
                        }
                    }
                    let mut best_comp: Option<f32> = None;
                    for segs in 2..=k {
                        let (min_w, sum) = dp[k][segs];
                        if sum.is_finite() {
                            let blended = min_w * 0.65 + (sum / segs as f32) * 0.35;
                            let s = blended
                                + WORD_SYLLABLE_BONUS * 0.5 * (k - segs) as f32
                                - COMPOSITIONAL_SPLIT_PENALTY * (segs - 1) as f32;
                            best_comp = Some(best_comp.map_or(s, |b| b.max(s)));
                        }
                    }
                    if let Some(s) = best_comp {
                        return s;
                    }
                }
                let min_syl = parts
                    .iter()
                    .map(|syl| {
                        known
                            .get(*syl)
                            .map(|&w| (w.max(0) as f32).ln_1p())
                            .unwrap_or(0.0)
                    })
                    .fold(f32::INFINITY, f32::min);
                (if min_syl.is_finite() { min_syl } else { 0.0 }) - UNKNOWN_WORD_COST
            });
            GlideHypothesis {
                cost: hyp.cost - DICTIONARY_WEIGHT * dict_score,
                ..hyp
            }
        })
        .collect();

    ranked.sort_by(|a, b| {
        a.cost
            .total_cmp(&b.cost)
            .then_with(|| a.letters.cmp(&b.letters))
    });
    ranked
}
