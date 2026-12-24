//! 九键（T9）滑行输入解码：基于 2–9 八个键位的几何轨迹，在有效九键拼音音节表上做束搜索，
//! 天然支持音节边界同键连字（如 `ni'hao = 64|426` 滑 `6→4→2→6`、`wo'men = 96|636` 滑 `9→6→3→6`）
//! 以及音节内重复数字（如 `shi = 744` 滑 `7→4`、`zhong = 94664` 滑 `9→4→6→4`），再经全拼词库按词频择优写入 `NineKeySession`。

use std::collections::{HashMap, HashSet};
use std::sync::{Arc, OnceLock};

use super::glide_adapt::{ActiveNineKeyGlideStroke, NineKeyGlideCalibrator};
use super::glide_compositional::{
    non_whole_comp_stitch_penalty, score_nine_key_compositional, NineKeyCompositionalPair,
    SYNTH_COMP_WEIGHT_MAX, SYNTH_COMP_WEIGHT_MIN,
};
use super::glide_english::{
    english_should_lead_mixed, select_secondary_mixed_english, EnglishGlideMode,
    NineKeyEnglishCache, NineKeyEnglishHit,
};
pub(crate) static NK_DIAGNOSE_ENABLED: std::sync::atomic::AtomicBool =
    std::sync::atomic::AtomicBool::new(false);

pub fn set_nine_key_glide_diagnose_enabled(enabled: bool) {
    NK_DIAGNOSE_ENABLED.store(enabled, std::sync::atomic::Ordering::Relaxed);
}

/// 空前文因 2+2 组合触发 ONNX 重排后，保持非组合整词彼此之间的原始相对顺序不变，
/// 同时保留所有 2+2 组合词经 ONNX 评定的精确排位。
fn preserve_non_compositional_order(
    ranked: &mut [JointNineKeyCandidate],
    comp_words: &HashSet<String>,
    pre_non_comp: Vec<JointNineKeyCandidate>,
) {
    let mut non_comp_iter = pre_non_comp.into_iter();
    for slot in ranked.iter_mut() {
        if !comp_words.contains(&slot.word) {
            if let Some(orig) = non_comp_iter.next() {
                *slot = orig;
            }
        }
    }
}

#[inline]
pub(super) fn nk_diagnose_enabled() -> bool {
    NK_DIAGNOSE_ENABLED.load(std::sync::atomic::Ordering::Relaxed)
}

pub(super) fn nk_diag_log(line: &str) {
    use std::io::Write;
    let _ = writeln!(std::io::stderr(), "{line}");
}

use super::glide_lattice::{
    build_stroke_segment, decode_multi_stroke_lattice, GlideStrokeSegment, MultiStrokeLatticeResult,
    MAX_LATTICE_STROKES,
};
use super::glide_lexicon::{
    collapsed_arc_mismatch_penalty, demote_prefix_completions, nine_key_phrase_bonus,
    populate_nine_key_speed_profile, populate_nine_key_turn_and_corners,
    rank_joint_nine_key_candidates, score_nine_key_binary_lexicon, JointCandidateInput,
    JointNineKeyCandidate, JointRankingExtras, NineKeyLexiconHit, NINE_KEY_CORNER_ALIGN_RELAX,
    NINE_KEY_ENDPOINT_ALIGN_WEIGHT, NINE_KEY_FAST_PASS_ALIGN_PENALTY,
    NINE_KEY_FAST_PASS_SPEED_RATIO, NINE_KEY_SKIPPED_SLOW_VALLEY_COST, REJECTED_GLIDE_PENALTY,
};
use super::glide_lm::{
    expand_fuzzy_glide_readings, rerank_joint_candidates_with_neural_lm, GlideLmBackend,
};
use super::glide_prune::{
    expand_pinyin_sequences_with_trie_options, rerank_same_digit_candidates_by_context,
    select_diverse_hypotheses, ExpandedSequence, SlotReadings,
};
use super::glide_user_words::NineKeyUserGlideCache;
use super::{open_dictionary, KeyGrid, NineKeySession, DIGIT_LIMIT, KEYPAD, SYLLABLE_FREQUENCY};
use crate::assets;
use crate::diagnostics;
use crate::dictionary::english::EnglishDictionary;
use crate::pinyin::glide::{GlideKeyboard, GlideLexiconBin, GlidePoint};
use crate::pinyin::syllables::intact_pinyin_list;
use crate::types::{CandidateSource, KeyResult, SchemeType, SharedString, WordItem};

/// 2–9 八个数字键在 `GlideKeyboard.centers`（a..z 26 槽）中的代表下标：`a,d,g,j,m,p,t,w`。
const DIGIT_REP_INDICES: [usize; 8] = [0, 3, 6, 9, 12, 15, 19, 22];

/// 判断 `GlideKeyboard` 的 26 槽坐标是否由九键 2–9 展开而来：同一数字键上的所有字母共享同一中心点。
/// 这样即使 `Session.key_grid` 因残留偏好或外接键盘仍停在 `NineKey`，26 键 QWERTY 轨迹也绝不会被误路由进九键解码器。
pub(crate) fn is_nine_key_geometry(keyboard: &GlideKeyboard) -> bool {
    if !keyboard.is_valid() {
        return false;
    }
    for (i, &digit) in KEYPAD.iter().enumerate() {
        let rep = DIGIT_REP_INDICES[usize::from(digit - b'2')];
        let (x, y) = keyboard.centers[i];
        let (rx, ry) = keyboard.centers[rep];
        if (x - rx).abs() > 0.5 || (y - ry).abs() > 0.5 {
            return false;
        }
    }
    true
}

/// 九键相邻键中心相距 ~1.08–1.14 个键宽/高，1.04 严格小于相邻键心距（防站在键心误泄入邻键产生幻觉键，如 `7→4→6→9→4→6` 误插 `3` 变「深圳」），
/// 同时保留大幅切角与偏心轨迹可达性，配合键外凸对齐罚分抑制未进入邻键；起止键保持 0.85。
const REACH: f32 = 1.04;
const ENDPOINT_REACH: f32 = 0.85;
const STEP: f32 = 0.25;
const MAX_SAMPLES: usize = 96;
const MAX_SYLLABLES: usize = 6;
const TOKENS_PER_SAMPLE: usize = 8;
const BEAM_WIDTH: usize = 256;
/// 较长多字滑行（如 3–4 字词含多次边界/音节内重键）在纯几何排序里容易被无重键假切分排到前面，放宽到 64 条交由单次批量词典查权裁决。
const HYPOTHESIS_LIMIT: usize = 64;
const EXPAND_OUTPUT_LIMIT: usize = 32;

/// 实时预览档位参数：搭配位掩码剪枝与零分配 DP，保证高频拖动预览流畅且与抬手结果一致。
#[derive(Clone, Copy)]
struct DecodeConfig {
    beam_width: usize,
    tokens_per_sample: usize,
    hypothesis_limit: usize,
    expand_output_limit: usize,
    is_preview: bool,
}

impl DecodeConfig {
    const FULL: Self = Self {
        beam_width: BEAM_WIDTH,
        tokens_per_sample: TOKENS_PER_SAMPLE,
        hypothesis_limit: HYPOTHESIS_LIMIT,
        expand_output_limit: EXPAND_OUTPUT_LIMIT,
        is_preview: false,
    };

    const PREVIEW: Self = Self {
        beam_width: 120,
        tokens_per_sample: 6,
        hypothesis_limit: 28,
        expand_output_limit: 20,
        is_preview: true,
    };
}

const DWELL_MS: u32 = 115;
/// 原始轨迹停顿判定半径（各向同性键格单位）：九键单键 `80×49pt` 等效边长 `62.6pt`，`0.20` 对应 ~`12.5pt`
///（与 26 键 ~`11.5pt` 物理停留半径一致），防止 24% 切角短边匀速滑过误触发 `s.dwell` 带来 `+1.60` 跳过停顿罚分；
/// 下方 `DWELL_RADIUS = 0.35` 仅保留用于将已判定的停顿中心投影到最近内点采样。
const DWELL_DETECT_RADIUS: f32 = 0.20;
const DWELL_RADIUS: f32 = 0.35;
pub(super) const SLOW_WINDOW_MS: u32 = 55;
const SLOW_SPEED_RATIO: f32 = 0.30;
pub(super) const ENDPOINT_EXEMPT_RADIUS: f32 = 0.55;
pub(super) const CORNER_COS: f32 = 0.1736; // cos(80°)
pub(super) const LINE_WEIGHT: f32 = 0.55;
/// 线段垂直偏离的二次凸惩罚系数：小偏移温和，刻意跨弯走直线捷径（如「水果」→「说」）按平方迅速抬升代价。
pub(super) const LINE_QUAD_WEIGHT: f32 = 0.55;
pub(super) const SKIPPED_DWELL_COST: f32 = 1.6;
pub(super) const SKIPPED_SLOW_COST: f32 = 0.40;
pub(super) const SKIPPED_CORNER_COST: f32 = 0.45;
pub(super) const BACKTRACK_COST: f32 = 1.2;
const ALIGN_WEIGHT: f32 = 1.4;
const SYLLABLE_COST: f32 = 0.32;
/// 物理轨迹上边界同键（如 `caomei = 226|634`）与音节内重键（如 `baozi = 226|94`、`dizhi = 34|944`）共享同一几何曲线，
/// 仅保留极轻微平局微调，绝不压过真实词频与整词匹配。
const BOUNDARY_REPEAT_COST: f32 = 0.02;
const INTRA_REPEAT_COST: f32 = 0.02;
const COMPOSITIONAL_BREAK_COST: f32 = 0.60;
const COMPOSITIONAL_BIGRAM_BONUS: f32 = 0.35;
const CROSS_STROKE_MAX_BONUS: f32 = 1.35;
const CROSS_STROKE_MIN_BONUS: f32 = 0.35;
const SECONDARY_SCORE_MARGIN: f32 = 2.2;
const SECONDARY_CLOSE_TIE_MARGIN: f32 = 0.7;
/// 同路径次优拼音注入「选拼音」栏的代价容忍窗口，覆盖 `24/224/244`、`26/226`、`74/744`、`94/944` 等重键折叠组合。
const ALT_SPELLING_MARGIN: f32 = 3.0;
const ALT_SPELLING_LIMIT: usize = 10;
/// 起手键上出现明显原地回环/折返（如刻意在 `2` 上微晃 `c→a` 再滑向 `6`）时，给首键重复音节（`226`/`224`/`334` 等）的几何加权。
pub(super) const START_REPEAT_LOOP_BONUS: f32 = 0.90;
/// 末键上出现明显原地回环/折返（如刻意滑 `2→4` 后在 `4` 上画小环打 `chi = 244`，或 `7→4` 尾环打 `shi = 744`）时，给尾键重复音节的几何加权。
pub(super) const END_REPEAT_LOOP_BONUS: f32 = 0.95;
/// 中段真实停留或蓄意减速谷对同键重键音节/边界重键的温和几何奖励。
pub(super) const MID_REPEAT_DWELL_BONUS: f32 = 0.28;

#[derive(Clone, Copy)]
pub(super) struct Sample {
    pub(super) x: f32,
    pub(super) y: f32,
    pub(super) slow: bool,
    pub(super) dwell: bool,
    pub(super) corner: bool,
    pub(super) turn: f32,
    /// 平滑各向同性相对速度（`1.0` 为整笔中位速度，无时间戳或匀速轨迹保持 `1.0`）。
    pub(super) rel_speed: f32,
    /// 蓄意减速谷强度（`0.0..=1.0`，非极大值抑制后每个停顿键至多触发 1 处）。
    pub(super) slow_valley: f32,
}

struct DigitSyllable {
    /// 完整九键数字串，如 `b"744"`（`shi`）、`b"94664"`（`zhong`）。
    digits: Vec<u8>,
    /// 折叠相邻重复数字后的键位下标序列（`0..8` 对应数字 `2..=9`），如 `744 -> [5, 2]`。
    keys: Vec<u8>,
    /// 该音节经过的全部键位掩码（bit `k` 对应数字 `2 + k`），用于束搜索 O(1) 剪枝。
    key_mask: u8,
    /// 去掉首键后的后续键位掩码，用于音节边界同键续接时 O(1) 剪枝。
    tail_key_mask: u8,
    /// 音节内部是否包含相邻重复数字（如 `shi = 744`、`zhong = 94664`、`de = 33`）。
    has_repeat: bool,
    /// 首两位是否同键（如 `cai = 224`、`bao = 226`）。
    starts_with_repeat: bool,
    /// 末两位是否同键（如 `shi = 744`、`chi = 244`、`zhi = 944`、`de = 33`）。
    ends_with_repeat: bool,
    /// 音节内部出现相邻同键重复的键位掩码（bit `k` 对应数字 `2 + k`）。
    repeat_key_mask: u8,
    /// 该数字串对应的按频度降序排列的前若干个合法全拼读音（用于词库查权）。
    readings: Vec<&'static str>,
    /// 与 `readings` 一一对应的 `intact_pinyin_list` 音节下标，供零拷贝词前缀树 O(log deg) 步进。
    reading_syl_ids: Vec<u16>,
    /// 音节先验惩罚（高频音节接近 0，生僻音节略高）。
    prior_penalty: f32,
}

struct DigitSyllableTable {
    syllables: Vec<DigitSyllable>,
    by_first_key: [Vec<u16>; 8],
}

fn syllable_table() -> &'static DigitSyllableTable {
    static TABLE: OnceLock<DigitSyllableTable> = OnceLock::new();
    TABLE.get_or_init(build_syllable_table)
}

fn build_syllable_table() -> DigitSyllableTable {
    let mut freqs: HashMap<&'static str, u64> = HashMap::new();
    for line in SYLLABLE_FREQUENCY.lines() {
        let mut parts = line.split('\t');
        let (Some(syl), Some(weight)) = (parts.next(), parts.next()) else {
            continue;
        };
        if let Ok(w) = weight.parse::<u64>() {
            freqs.insert(syl, w);
        }
    }
    let max_freq = freqs.values().copied().max().unwrap_or(1).max(1) as f64;

    let mut grouped: HashMap<Vec<u8>, Vec<(&'static str, u16, u64)>> = HashMap::new();
    for (syl_idx, &syl) in intact_pinyin_list().iter().enumerate() {
        let mut digits = Vec::with_capacity(syl.len());
        let mut valid = true;
        for &b in syl.as_bytes() {
            if !b.is_ascii_lowercase() {
                valid = false;
                break;
            }
            digits.push(KEYPAD[usize::from(b - b'a')]);
        }
        if !valid || digits.is_empty() {
            continue;
        }
        let weight = freqs.get(syl).copied().unwrap_or(1).max(1);
        grouped
            .entry(digits)
            .or_default()
            .push((syl, syl_idx as u16, weight));
    }

    let mut entries: Vec<(Vec<u8>, Vec<(&'static str, u16, u64)>)> = grouped.into_iter().collect();
    entries.sort_by(|a, b| a.0.cmp(&b.0));

    let mut syllables = Vec::with_capacity(entries.len());
    let mut by_first_key: [Vec<u16>; 8] = Default::default();

    for (digits, mut readings) in entries {
        readings.sort_by(|a, b| b.2.cmp(&a.2).then_with(|| a.0.cmp(b.0)));
        let total_weight = readings.iter().map(|(_, _, w)| *w).sum::<u64>().max(1) as f64;
        // 单键单字母元音音节（`a`/`e`/`o`）在多字词中间极少单独成音节，增加轻微先验惩罚，防止在束剪枝里挤掉真实双键音节（如 `me`/`de`）。
        let single_vowel_penalty = if digits.len() == 1 { 0.35 } else { 0.0 };
        let prior_penalty =
            ((max_freq / total_weight).ln() * 0.12).clamp(0.0, 0.9) as f32 + single_vowel_penalty;

        let mut keys = Vec::with_capacity(digits.len());
        let mut key_mask = 0u8;
        let mut tail_key_mask = 0u8;
        let mut repeat_key_mask = 0u8;
        for &d in &digits {
            let k = d - b'2';
            if keys.last() != Some(&k) {
                if !keys.is_empty() {
                    tail_key_mask |= 1u8 << k;
                }
                keys.push(k);
                key_mask |= 1u8 << k;
            } else {
                repeat_key_mask |= 1u8 << k;
            }
        }
        let has_repeat = digits.len() > keys.len();
        let starts_with_repeat = digits.len() >= 2 && digits[0] == digits[1];
        let ends_with_repeat =
            digits.len() >= 2 && digits[digits.len() - 1] == digits[digits.len() - 2];
        // 保留前 8 个读音，覆盖高密度九键数字串（如 `74`/`94`/`926`/`7426`）里的全部常用音节。
        let top_pairs: Vec<(&'static str, u16)> = readings
            .into_iter()
            .take(8)
            .map(|(r, syl_id, _)| (r, syl_id))
            .collect();
        let top_readings: Vec<&'static str> = top_pairs.iter().map(|&(r, _)| r).collect();
        let reading_syl_ids: Vec<u16> = top_pairs.iter().map(|&(_, id)| id).collect();
        let id = syllables.len() as u16;
        let first = usize::from(keys[0]);
        syllables.push(DigitSyllable {
            digits,
            keys,
            key_mask,
            tail_key_mask,
            has_repeat,
            starts_with_repeat,
            ends_with_repeat,
            repeat_key_mask,
            readings: top_readings,
            reading_syl_ids,
            prior_penalty,
        });
        by_first_key[first].push(id);
    }

    DigitSyllableTable {
        syllables,
        by_first_key,
    }
}

/// 将归一化格子坐标 `(x/W, y/H)` 映射回物理各向同性比例（以 `sqrt(W * H)` 为单位），
/// 消除宽扁九键（`80×49pt`，纵横比 ~1.63）在夹角、拐点、回勾与原地回环检测里的纵向拉伸畸变。
#[inline]
fn iso_scales(keyboard: &GlideKeyboard) -> (f32, f32) {
    let aspect = (keyboard.key_width / keyboard.key_height).clamp(0.5, 2.5);
    let sx = aspect.sqrt();
    (sx, 1.0 / sx)
}

#[inline]
pub(super) fn iso_distance_xy(ax: f32, ay: f32, bx: f32, by: f32, iso_x: f32, iso_y: f32) -> f32 {
    ((bx - ax) * iso_x).hypot((by - ay) * iso_y)
}

#[inline]
fn point_iso_distance(a: GlidePoint, b: GlidePoint, iso_x: f32, iso_y: f32) -> f32 {
    iso_distance_xy(a.x, a.y, b.x, b.y, iso_x, iso_y)
}

/// 过滤抬手最后 18ms 内因拇指离屏产生的短距反向回勾（在物理各向同性尺度下计算真实转向角与回勾长度）。
fn trim_liftoff_hook(points: &[GlidePoint], iso_x: f32, iso_y: f32) -> &[GlidePoint] {
    if points.len() < 6 {
        return points;
    }
    let (Some(last_time), Some(first_time)) = (points[points.len() - 1].time_ms, points[0].time_ms)
    else {
        return points;
    };
    if last_time.saturating_sub(first_time) < 80 {
        return points;
    }
    let mut end = points.len();
    for _ in 0..2 {
        if end < 5 {
            break;
        }
        let tail = points[end - 1];
        let prev = points[end - 2];
        let (Some(tail_ms), Some(prev_ms)) = (tail.time_ms, prev.time_ms) else {
            break;
        };
        if last_time.saturating_sub(prev_ms) > 18 || tail_ms.saturating_sub(prev_ms) > 18 {
            break;
        }
        let tx = (tail.x - prev.x) * iso_x;
        let ty = (tail.y - prev.y) * iso_y;
        let tail_len = tx.hypot(ty);
        if tail_len <= 0.02 || tail_len > 0.45 {
            break;
        }
        let mut anchor = end - 2;
        while anchor > 0 && point_iso_distance(prev, points[anchor], iso_x, iso_y) < 0.25 {
            anchor -= 1;
        }
        let px = (prev.x - points[anchor].x) * iso_x;
        let py = (prev.y - points[anchor].y) * iso_y;
        let prev_len = px.hypot(py);
        if prev_len <= 0.02 {
            break;
        }
        let cos_angle = (tx * px + ty * py) / (tail_len * prev_len);
        if cos_angle < -0.5 {
            end -= 1;
        } else {
            break;
        }
    }
    &points[..end]
}

/// 折叠手指静止或起止点附近的微小电容抖动，避免在末键停顿产生虚假折返。
fn collapse_stationary_jitter(points: &[GlidePoint], iso_x: f32, iso_y: f32) -> Vec<GlidePoint> {
    if points.len() < 3 {
        return points.to_vec();
    }
    let mut cleaned = Vec::with_capacity(points.len());
    cleaned.push(points[0]);
    for &point in &points[1..] {
        let last = cleaned.last_mut().unwrap();
        let dist = point_iso_distance(point, *last, iso_x, iso_y);
        if dist < 0.18 {
            last.time_ms = point.time_ms;
        } else {
            cleaned.push(point);
        }
    }
    if cleaned.len() >= 3 {
        let last = *cleaned.last().unwrap();
        while cleaned.len() >= 3 {
            let prev = cleaned[cleaned.len() - 2];
            if point_iso_distance(last, prev, iso_x, iso_y) < 0.30 {
                let idx = cleaned.len() - 2;
                cleaned[idx].time_ms = last.time_ms;
                cleaned.pop();
            } else {
                break;
            }
        }
    }
    cleaned
}

/// 在未折叠的原始轨迹上找出停留中心（在物理各向同性半径 `DWELL_DETECT_RADIUS` 内停满 `DWELL_MS`），避免抖动折叠后时间跨段涂抹。
fn dwell_locations(points: &[GlidePoint], iso_x: f32, iso_y: f32) -> Vec<(f32, f32)> {
    let mut dwells = Vec::new();
    let mut start = 0;
    while start < points.len() {
        let Some(begin) = points[start].time_ms else {
            start += 1;
            continue;
        };
        let mut end = start;
        while end + 1 < points.len()
            && point_iso_distance(points[start], points[end + 1], iso_x, iso_y) <= DWELL_DETECT_RADIUS
        {
            end += 1;
        }
        let rested = points[end]
            .time_ms
            .is_some_and(|stop| stop.saturating_sub(begin) >= DWELL_MS);
        if rested {
            let count = (end - start + 1) as f32;
            let (sx, sy) = points[start..=end]
                .iter()
                .fold((0.0f32, 0.0f32), |(ax, ay), p| (ax + p.x, ay + p.y));
            dwells.push((sx / count, sy / count));
            start = end + 1;
        } else {
            start += 1;
        }
    }
    dwells
}

/// 在未折叠的原始轨迹上找出相对整笔中位物理速度跌落到 `SLOW_SPEED_RATIO` 以下的减速谷空间中心。
fn slow_locations(points: &[GlidePoint], iso_x: f32, iso_y: f32) -> Vec<(f32, f32)> {
    if points.len() < 6 {
        return Vec::new();
    }
    let (Some(first_ms), Some(last_ms)) = (points[0].time_ms, points[points.len() - 1].time_ms)
    else {
        return Vec::new();
    };
    if last_ms.saturating_sub(first_ms) < 100 {
        return Vec::new();
    }
    let mut speeds = Vec::with_capacity(points.len());
    for i in 1..points.len() {
        let (Some(t0), Some(t1)) = (points[i - 1].time_ms, points[i].time_ms) else {
            continue;
        };
        let dt = t1.saturating_sub(t0);
        if dt > 0 {
            speeds.push(point_iso_distance(points[i - 1], points[i], iso_x, iso_y) / dt as f32);
        }
    }
    if speeds.len() < 4 {
        return Vec::new();
    }
    speeds.sort_by(f32::total_cmp);
    let threshold = speeds[speeds.len() / 2] * SLOW_SPEED_RATIO;
    if threshold <= 1e-6 {
        return Vec::new();
    }
    let mut slows = Vec::new();
    let mut start = 1;
    while start + 1 < points.len() {
        let Some(begin_ms) = points[start].time_ms else {
            start += 1;
            continue;
        };
        let mut end = start;
        while end + 2 < points.len() {
            let (Some(t0), Some(t1)) = (points[end].time_ms, points[end + 1].time_ms) else {
                break;
            };
            let dt = t1.saturating_sub(t0);
            let ds = point_iso_distance(points[end], points[end + 1], iso_x, iso_y);
            if dt > 0 && (ds / dt as f32) <= threshold {
                end += 1;
            } else {
                break;
            }
        }
        let duration = points[end]
            .time_ms
            .map_or(0, |stop| stop.saturating_sub(begin_ms));
        if end > start && duration >= SLOW_WINDOW_MS && duration < DWELL_MS {
            let count = (end - start + 1) as f32;
            let (sx, sy) = points[start..=end]
                .iter()
                .fold((0.0f32, 0.0f32), |(ax, ay), p| (ax + p.x, ay + p.y));
            slows.push((sx / count, sy / count));
            start = end + 1;
        } else {
            start += 1;
        }
    }
    slows
}

fn resample(trimmed: &[GlidePoint], iso_x: f32, iso_y: f32) -> Vec<Sample> {
    let collapsed = collapse_stationary_jitter(trimmed, iso_x, iso_y);
    if collapsed.len() < 2 {
        return Vec::new();
    }
    let mut cumulative = Vec::with_capacity(collapsed.len());
    cumulative.push(0.0f32);
    for pair in collapsed.windows(2) {
        let step = point_iso_distance(pair[0], pair[1], iso_x, iso_y);
        cumulative.push(cumulative.last().copied().unwrap_or(0.0) + step);
    }
    let total = *cumulative.last().unwrap_or(&0.0);
    if total < 0.35 {
        return Vec::new();
    }
    let count = ((total / STEP).ceil() as usize + 1).clamp(2, MAX_SAMPLES);
    let mut samples = Vec::with_capacity(count);
    let mut sample_times_ms: Vec<Option<f32>> = Vec::with_capacity(count);
    let mut seg = 0usize;
    for i in 0..count {
        let target = total * (i as f32) / ((count - 1) as f32);
        while seg + 1 < cumulative.len() - 1 && cumulative[seg + 1] < target {
            seg += 1;
        }
        let d0 = cumulative[seg];
        let d1 = cumulative[seg + 1];
        let t = if d1 > d0 {
            ((target - d0) / (d1 - d0)).clamp(0.0, 1.0)
        } else {
            0.0
        };
        let p0 = collapsed[seg];
        let p1 = collapsed[seg + 1];
        let x = p0.x + (p1.x - p0.x) * t;
        let y = p0.y + (p1.y - p0.y) * t;
        let time_ms = match (p0.time_ms, p1.time_ms) {
            (Some(t0), Some(t1)) => Some(t0 as f32 + (t1 as f32 - t0 as f32) * t),
            _ => None,
        };
        sample_times_ms.push(time_ms);
        samples.push(Sample {
            x,
            y,
            slow: false,
            dwell: false,
            corner: false,
            turn: 0.0,
            rel_speed: 1.0,
            slow_valley: 0.0,
        });
    }

    if count >= 5 {
        let head = (collapsed[0].x, collapsed[0].y);
        let tail = (
            collapsed[collapsed.len() - 1].x,
            collapsed[collapsed.len() - 1].y,
        );
        let max_interior = count - 3;
        let nearest_interior = |x: f32, y: f32, list: &[Sample]| -> Option<usize> {
            let d_head = iso_distance_xy(x, y, head.0, head.1, iso_x, iso_y);
            let d_tail = iso_distance_xy(x, y, tail.0, tail.1, iso_x, iso_y);
            if d_head <= ENDPOINT_EXEMPT_RADIUS || d_tail <= ENDPOINT_EXEMPT_RADIUS {
                return None;
            }
            (2..=max_interior)
                .map(|i| (i, iso_distance_xy(list[i].x, list[i].y, x, y, iso_x, iso_y)))
                .min_by(|a, b| a.1.total_cmp(&b.1))
                .filter(|&(_, dist)| dist <= DWELL_RADIUS)
                .map(|(i, _)| i)
        };
        // 按物理坐标把原始停留与减速谷投射到最近内部采样点，首尾豁免半径内不触发虚假重键。
        for (dx, dy) in dwell_locations(trimmed, iso_x, iso_y) {
            if let Some(idx) = nearest_interior(dx, dy, &samples) {
                samples[idx].dwell = true;
            }
        }
        for (sx, sy) in slow_locations(trimmed, iso_x, iso_y) {
            if let Some(idx) = nearest_interior(sx, sy, &samples) {
                samples[idx].slow = true;
            }
        }
        populate_nine_key_turn_and_corners(&mut samples, iso_x, iso_y);
        populate_nine_key_speed_profile(&mut samples, &sample_times_ms, head, tail, iso_x, iso_y);
    }
    samples
}

/// 检测起手键上是否出现主动回环/往复动作（物理弧长明显大于径向离起距离，排除直线滑过与微小电容抖动），
/// 用于区分用户刻意在首键上重键起滑（如 `2(回环)→4` 打 `cai`）与直接直线滑行（`2→4`）。
fn detect_start_key_repeat(trimmed: &[GlidePoint], iso_x: f32, iso_y: f32) -> bool {
    if trimmed.len() < 4 {
        return false;
    }
    let head = trimmed[0];
    let mut local_arc = 0.0f32;
    let mut max_r = 0.0f32;
    let mut prev = head;
    for &p in &trimmed[1..] {
        let r = point_iso_distance(head, p, iso_x, iso_y);
        if r > 0.55 {
            break;
        }
        let seg = point_iso_distance(prev, p, iso_x, iso_y);
        if seg >= 0.12 {
            local_arc += seg;
            prev = p;
        }
        if r > max_r {
            max_r = r;
        }
    }
    max_r >= 0.13 && local_arc >= 0.34 && local_arc >= max_r * 1.65
}

/// 检测末键上是否出现主动回环/往复动作（如 `2→4` 在 `4` 上描小环打 `chi = 244`）：
/// 仅统计手指真正进入末键核心区之后的局部轨迹，排除从前一键滑入末键的正常入射段与离屏瞬时回勾，
/// 防止滑行 `yijie(94543)` 等词收尾减速微勾时误触发尾键重键变成 `945433`。
fn detect_end_key_repeat(
    points: &[GlidePoint],
    end_center: (f32, f32),
    iso_x: f32,
    iso_y: f32,
) -> bool {
    if points.len() < 5 {
        return false;
    }
    let tail = points[points.len() - 1];
    let mut entry_idx = points.len() - 1;
    while entry_idx > 0 {
        let p = points[entry_idx - 1];
        let r_tail = point_iso_distance(tail, p, iso_x, iso_y);
        let r_center = iso_distance_xy(p.x, p.y, end_center.0, end_center.1, iso_x, iso_y);
        if r_tail > 0.58 || r_center > 0.62 {
            break;
        }
        entry_idx -= 1;
    }
    // 跳过从上一键滑向末键中心的单调入射接近段，只保留首次抵达末键最近中心点之后的轨迹。
    let mut core_arrival_idx = entry_idx;
    while core_arrival_idx + 1 < points.len() {
        let cur = points[core_arrival_idx];
        let next = points[core_arrival_idx + 1];
        let d_cur = iso_distance_xy(cur.x, cur.y, end_center.0, end_center.1, iso_x, iso_y);
        if d_cur <= 0.22 {
            break;
        }
        let d_next = iso_distance_xy(next.x, next.y, end_center.0, end_center.1, iso_x, iso_y);
        if d_next <= d_cur - 0.015 {
            core_arrival_idx += 1;
        } else {
            break;
        }
    }
    let mut post = &points[core_arrival_idx..];
    if post.len() < 4 {
        return false;
    }
    // 若抵达末键后尚未形成多段回环（前缀有效步数 < 3），且最后一小段是 <=24ms 的离屏反向回勾，先剥离该回勾点。
    if post.len() >= 4 {
        let mut pre_steps = 0usize;
        let mut cur_prev = post[0];
        for &p in &post[1..post.len() - 1] {
            if point_iso_distance(cur_prev, p, iso_x, iso_y) >= 0.18 {
                pre_steps += 1;
                cur_prev = p;
            }
        }
        if pre_steps < 3 {
            let last_pt = post[post.len() - 1];
            let prev_pt = post[post.len() - 2];
            if let (Some(last_ms), Some(prev_ms)) = (last_pt.time_ms, prev_pt.time_ms) {
                if last_ms.saturating_sub(prev_ms) <= 24 {
                    let tx = (last_pt.x - prev_pt.x) * iso_x;
                    let ty = (last_pt.y - prev_pt.y) * iso_y;
                    let tail_len = tx.hypot(ty);
                    let anchor_pt = post[0];
                    let px = (prev_pt.x - anchor_pt.x) * iso_x;
                    let py = (prev_pt.y - anchor_pt.y) * iso_y;
                    let prev_len = px.hypot(py);
                    if tail_len > 0.02
                        && tail_len <= 0.42
                        && prev_len > 0.05
                        && (tx * px + ty * py) / (tail_len * prev_len) < -0.5
                    {
                        post = &post[..post.len() - 1];
                    }
                }
            }
        }
    }
    if post.len() < 4 {
        return false;
    }
    let post_tail = post[post.len() - 1];
    let mut local_arc = 0.0f32;
    let mut max_span = 0.0f32;
    let mut prev = post[0];
    let mut steps = 0usize;
    for (i, &p) in post.iter().enumerate().skip(1) {
        let seg = point_iso_distance(prev, p, iso_x, iso_y);
        if seg >= 0.18 {
            local_arc += seg;
            prev = p;
            steps += 1;
        }
        let d_start = point_iso_distance(post[0], p, iso_x, iso_y);
        let d_tail = point_iso_distance(post_tail, p, iso_x, iso_y);
        max_span = max_span.max(d_start).max(d_tail);
        for &earlier in &post[..i] {
            let span = point_iso_distance(earlier, p, iso_x, iso_y);
            if span > max_span {
                max_span = span;
            }
        }
    }
    steps >= 3 && max_span >= 0.22 && local_arc >= 0.72 && local_arc >= max_span * 1.90
}

/// 音节 DP 复用缓冲：整笔束搜索共用一份，消除内层循环数万次堆分配。
struct MatchScratch {
    dp: [f32; MAX_SAMPLES],
    next_dp: [f32; MAX_SAMPLES],
    active: Vec<usize>,
    next_active: Vec<usize>,
    results: Vec<(usize, f32)>,
}

impl MatchScratch {
    fn new() -> Self {
        Self {
            dp: [f32::INFINITY; MAX_SAMPLES],
            next_dp: [f32::INFINITY; MAX_SAMPLES],
            active: Vec::with_capacity(24),
            next_active: Vec::with_capacity(24),
            results: Vec::with_capacity(24),
        }
    }
}

pub(super) struct NineKeyDecoder {
    pub(super) count: usize,
    pub(super) samples: Vec<Sample>,
    pub(super) align: [Vec<f32>; 8],
    pub(super) reach: [Vec<usize>; 8],
    /// 各键可达的最后采样点下标，O(1) 排除已过期的后续键。
    max_reach: [Option<usize>; 8],
    /// 整笔轨迹可达的全部键位掩码。
    pub(super) present_mask: u8,
    /// `future_mask[t]` 为在采样点 `> t` 上仍可达的键位掩码，供束搜索 O(1) 跳过不可达音节。
    future_mask: Vec<u8>,
    /// 起点（sample 0）与终点（last_sample）的收紧可达掩码，避免正中起滑时误扩散到四邻键。
    pub(super) start_mask: u8,
    pub(super) end_mask: u8,
    /// 中段采样点在某键中心附近（`cell_d <= 0.58`）出现真实停留或减速谷（`dwell / slow_valley / slow`）的键位掩码，
    /// 供 O(1) 区分「在中键 `5` 蓄意停顿分音节」与「沿 `6↔4`/`8↔2`/`7↔3` 共线无停顿直掠穿过中键 `5`」。
    pub(super) key_paused_mask: u8,
    /// 各键在中段采样点上的连续驻留/减速谷重键证据（`0.0..=1.0`，无时间戳匀速轨迹严格为 `0.0`）。
    pub(super) key_mid_repeat_evidence: [f32; 8],
    /// 起手键上检测到主动回环/折返手势时为真，偏好首两位同键音节（如 `224`/`226`/`334`）。
    pub(super) has_start_repeat: bool,
    /// 末键上检测到主动回环/折返手势时为真，偏好末两位同键音节（如 `244`/`744`/`944`/`33`）。
    pub(super) has_end_repeat: bool,
    /// 整笔重采样轨迹的各向同性总弧长，供防单字/过短捷径护栏计算路径覆盖比。
    pub(super) arc_length: f32,
    /// 各向同性键心坐标，供整词与束搜索共享路径长度计算。
    pub(super) iso_centers: [(f32, f32); 8],
    /// 预计算的各向同性采样点坐标，供 `segment_cost` O(1) 检查有向位移。
    iso_samples: Vec<(f32, f32)>,
    /// 预计算的 `from -> to` 单位方向与段长 `(ux, uy, len)`，防零步假折返（如 `7→4` 交界处偷塞 `4→7→4`）。
    seg_dir: [(f32, f32, f32); 64],
    /// `lines[from * 8 + to]` 存从 `from` 到 `to` 线段的前缀代价和（长度 `count`）。
    pub(super) lines: Vec<Vec<f32>>,
}

impl NineKeyDecoder {
    fn new(
        endpoint_centers: [(f32, f32); 8],
        mid_centers: [(f32, f32); 8],
        samples: Vec<Sample>,
        iso_x: f32,
        iso_y: f32,
        has_start_repeat: bool,
        has_end_repeat: bool,
    ) -> Self {
        let count = samples.len();
        let last = count - 1;
        // 冷启动瞬时共模拇指平移补偿（对标 Gboard Spatial Translation Invariance）：
        // 若起止两点均落在各自最近键的清晰内部（|dx|, |dy| <= 0.34）且偏移同向，则提取保守共模偏移
        // `0.85 * min(|d0|, |d1|)`（上限 ±0.20 键格）作用于本次解码的几何对齐，
        // 居中轨迹偏移为 0（零影响），且调用方已预先拷贝原始 `sample_points` 供离线校准器学习真实手型。
        let mut samples = samples;
        if count >= 2 {
            let nearest_delta = |pt: &Sample| -> (f32, f32) {
                let mut best_d2 = f32::INFINITY;
                let mut best = (0.0f32, 0.0f32);
                for &(cx, cy) in &endpoint_centers {
                    let dx = pt.x - cx;
                    let dy = pt.y - cy;
                    let d2 = dx * dx + dy * dy;
                    if d2 < best_d2 {
                        best_d2 = d2;
                        best = (dx, dy);
                    }
                }
                best
            };
            let (dx0, dy0) = nearest_delta(&samples[0]);
            let (dx1, dy1) = nearest_delta(&samples[last]);
            let shift_x = if dx0 * dx1 > 0.0 && dx0.abs() <= 0.34 && dx1.abs() <= 0.34 {
                dx0.signum() * dx0.abs().min(dx1.abs()).min(0.24)
            } else {
                0.0
            };
            let shift_y = if dy0 * dy1 > 0.0 && dy0.abs() <= 0.34 && dy1.abs() <= 0.34 {
                dy0.signum() * dy0.abs().min(dy1.abs()).min(0.24)
            } else {
                0.0
            };
            if shift_x != 0.0 || shift_y != 0.0 {
                for s in &mut samples {
                    s.x -= shift_x;
                    s.y -= shift_y;
                }
            }
        }
        let iso_centers = mid_centers.map(|(x, y)| (x * iso_x, y * iso_y));
        let iso_samples: Vec<(f32, f32)> = samples
            .iter()
            .map(|s| (s.x * iso_x, s.y * iso_y))
            .collect();
        let aspect = (iso_x / iso_y).max(1.0);
        // 宽扁九键（`80×49pt`）纵向略窄，对 `align` 纵向偏心给温和阻尼（约 0.84），避免 49pt 键高上的微抖惩罚过重，同时保持相邻行中心判别力。
        let y_align_scale = (1.0 / aspect.powf(0.35)).clamp(0.82, 1.0);
        let mut align: [Vec<f32>; 8] = Default::default();
        let mut reach: [Vec<usize>; 8] = Default::default();
        let mut max_reach = [None; 8];
        let mut present_mask = 0u8;
        let mut start_mask = 0u8;
        let mut end_mask = 0u8;
        let mut key_paused_mask = 0u8;
        let mut key_mid_repeat_evidence = [0.0f32; 8];
        for k in 0..8 {
            let (ep_cx, ep_cy) = endpoint_centers[k];
            let (mid_cx, mid_cy) = mid_centers[k];
            let mut a = Vec::with_capacity(count);
            let mut r = Vec::new();
            let mut mid_ev = 0.0f32;
            for (i, s) in samples.iter().enumerate() {
                let (cx, cy) = if i == 0 || i == last {
                    (ep_cx, ep_cy)
                } else {
                    (mid_cx, mid_cy)
                };
                let dx = s.x - cx;
                let dy = s.y - cy;
                let cell_d = dx.hypot(dy);
                if i > 1 && i + 2 < count {
                    if cell_d <= 0.58 && (s.dwell || s.slow_valley > 0.15 || s.slow) {
                        key_paused_mask |= 1u8 << k;
                    }
                    // 仅响应真实物理停留（`s.dwell`，>= 115ms）或深度急减速（`s.slow`，<= 30% 中位速度且 55..115ms），
                    // 避免宽扁九键（`80×49pt`）下短边与长对角线的自然速度比（0.48–0.55）误触发重键幻觉。
                    if cell_d <= 0.45 {
                        if s.dwell {
                            mid_ev = mid_ev.max(1.0);
                        } else if s.slow {
                            let ev = if s.slow_valley > 0.0 {
                                (0.75 + 0.15 * s.slow_valley.clamp(0.0, 1.0)).min(0.90)
                            } else {
                                0.75
                            };
                            mid_ev = mid_ev.max(ev);
                        }
                    }
                }
                let align_d_sq = if cell_d > 0.65 {
                    cell_d * cell_d
                } else {
                    dx * dx + (dy * y_align_scale) * (dy * y_align_scale)
                };
                let align_cost = if i == 0 || i == last {
                    align_d_sq * ALIGN_WEIGHT * NINE_KEY_ENDPOINT_ALIGN_WEIGHT
                } else {
                    let corner_relax = if cell_d > 0.80 {
                        1.0
                    } else {
                        1.0 + NINE_KEY_CORNER_ALIGN_RELAX * s.turn
                    };
                    let mut c = align_d_sq * (ALIGN_WEIGHT / corner_relax);
                    // 键体半宽为 0.50；平直掠过（`s.turn < 0.16`）显著超出键外（> 0.65）的未进入邻键维持严厉二次凸惩罚（18.0）防白嫖邻键；
                    // 真实拐弯与快滑圆角（`s.turn ∈ [0.16, 0.30]`）平滑过渡放宽切角门槛与权重，消除 `0.25` 阶跃把快滑圆角目标键罚死。
                    let corner_blend = ((s.turn - 0.16) / 0.14).clamp(0.0, 1.0);
                    let out_threshold = 0.65 + (0.22 * s.turn.min(0.85)) * corner_blend;
                    if cell_d > out_threshold {
                        let out = cell_d - out_threshold;
                        let out_weight = 18.0 - 8.5 * corner_blend;
                        c += out * out * out_weight;
                    }
                    if s.rel_speed > NINE_KEY_FAST_PASS_SPEED_RATIO && s.turn < 0.18 {
                        let excess = (s.rel_speed - NINE_KEY_FAST_PASS_SPEED_RATIO).min(2.0);
                        c += excess * NINE_KEY_FAST_PASS_ALIGN_PENALTY;
                    }
                    c
                };
                a.push(align_cost);
                if cell_d <= REACH {
                    r.push(i);
                }
                if i == 0 && cell_d <= ENDPOINT_REACH {
                    start_mask |= 1u8 << k;
                }
                if i == last && cell_d <= ENDPOINT_REACH {
                    end_mask |= 1u8 << k;
                }
            }
            key_mid_repeat_evidence[k] = mid_ev.clamp(0.0, 1.0);
            if let Some(&last_t) = r.last() {
                max_reach[k] = Some(last_t);
                present_mask |= 1u8 << k;
            }
            align[k] = a;
            reach[k] = r;
        }
        // 起止点落在键缝较远处时自动回退到宽松半径 `REACH`。
        if start_mask == 0 {
            for k in 0..8 {
                if reach[k].first() == Some(&0) {
                    start_mask |= 1u8 << k;
                }
            }
        }
        if end_mask == 0 {
            for k in 0..8 {
                if reach[k].last() == Some(&last) {
                    end_mask |= 1u8 << k;
                }
            }
        }
        // 九键上 `5(jkl)`（bit 3）与 `9(wxyz)`（bit 7）没有任何中文全拼合法韵尾字母：
        // 若抬手点仅落在 5/9 键上（例如想落 6/8 键时略微滑过头进 9 键），保留原 5/9 位（不影响英文混输），
        // 同时将 `REACH` 内可达终点（或最近 1 个）拥有合法中文韵尾的邻键（2/3/4/6/7/8）补入 `end_mask`，
        // 避免整笔中文滑行全部通道无命中返回空候选。
        const VALID_FINAL_DIGIT_MASK: u8 = !((1u8 << 3) | (1u8 << 7));
        if (end_mask & VALID_FINAL_DIGIT_MASK) == 0 {
            let mut added_valid = false;
            for k in 0..8 {
                if (VALID_FINAL_DIGIT_MASK & (1u8 << k)) != 0 && reach[k].last() == Some(&last) {
                    end_mask |= 1u8 << k;
                    added_valid = true;
                }
            }
            if !added_valid {
                let mut best_k = None;
                let mut best_d = f32::INFINITY;
                let end_s = samples[last];
                for k in 0..8 {
                    if (VALID_FINAL_DIGIT_MASK & (1u8 << k)) == 0 {
                        continue;
                    }
                    let (cx, cy) = endpoint_centers[k];
                    let d = (end_s.x - cx).hypot(end_s.y - cy);
                    if d < best_d {
                        best_d = d;
                        best_k = Some(k);
                    }
                }
                if let Some(k) = best_k {
                    end_mask |= 1u8 << k;
                    if reach[k].last() != Some(&last) {
                        reach[k].push(last);
                        max_reach[k] = Some(last);
                        present_mask |= 1u8 << k;
                    }
                }
            }
        }

        let mut future_mask = vec![0u8; count];
        for (t, slot) in future_mask.iter_mut().enumerate() {
            let mut mask = 0u8;
            for (k, &mr) in max_reach.iter().enumerate() {
                if mr.is_some_and(|max_t| max_t > t) {
                    mask |= 1u8 << k;
                }
            }
            *slot = mask;
        }

        // 按物理各向同性实际步长归一化连线代价，确保超长轨迹触及 MAX_SAMPLES 抽稀时几何尺度不变。
        let arc_length: f32 = samples
            .windows(2)
            .map(|pair| iso_distance_xy(pair[0].x, pair[0].y, pair[1].x, pair[1].y, iso_x, iso_y))
            .sum();
        let line_scale = if count > 1 && arc_length > 0.0 {
            (arc_length / (count - 1) as f32 / STEP).max(0.5)
        } else {
            1.0
        };
        let mut lines = vec![Vec::new(); 64];
        let mut seg_dir = [(0.0f32, 0.0f32, 0.0f32); 64];
        for from in 0..8 {
            if reach[from].is_empty() {
                continue;
            }
            for to in 0..8 {
                if from == to || reach[to].is_empty() {
                    continue;
                }
                let (ax, ay) = mid_centers[from];
                let (bx, by) = mid_centers[to];
                let dx = (bx - ax) * iso_x;
                let dy = (by - ay) * iso_y;
                let len_sq = (dx * dx + dy * dy).max(1e-6);
                let len = len_sq.sqrt();
                seg_dir[from * 8 + to] = (dx / len, dy / len, len);
                let mut prefix = Vec::with_capacity(count);
                let mut acc = 0.0f32;
                let mut prev_proj = 0.0f32;
                for (i, s) in samples.iter().enumerate() {
                    let vx = (s.x - ax) * iso_x;
                    let vy = (s.y - ay) * iso_y;
                    let proj = ((vx * dx + vy * dy) / len_sq).clamp(0.0, 1.0);
                    let perp_x = vx - dx * proj;
                    let perp_y = vy - dy * proj;
                    let dist = perp_x.hypot(perp_y);
                    // 凸型垂直偏离代价：小幅贴近保持温和，大偏离跳过拐点走捷径按平方迅速抬升，遏制高频单字劫持多字词。
                    let mut step_cost =
                        dist * (LINE_WEIGHT + LINE_QUAD_WEIGHT * dist) * line_scale;
                    if i > 0 {
                        let backtrack = (prev_proj - proj).max(0.0) * len;
                        step_cost += backtrack * BACKTRACK_COST;
                    }
                    prev_proj = proj;
                    // 仅在真正出现停顿/减速/拐点事件时才检查是否远离起止键（键格平方距离，零开方）：
                    // 宽扁九键（`80×49pt`）下横向 `iso_x ≈ 1.28`，改用键格半径 `0.62`（远小于邻键距 `1.0`）
                    // 既能严防跳过其他键拐点，又避免将落在目标键边缘的 24% 自然切角拐点误罚。
                    if s.dwell || s.slow_valley > 0.0 || s.slow || s.corner {
                        let d_from_sq = (s.x - ax).powi(2) + (s.y - ay).powi(2);
                        let d_to_sq = (s.x - bx).powi(2) + (s.y - by).powi(2);
                        const ENDPOINT_NEAR_CELL_SQ: f32 = 0.62 * 0.62;
                        if d_from_sq > ENDPOINT_NEAR_CELL_SQ && d_to_sq > ENDPOINT_NEAR_CELL_SQ {
                            if s.dwell {
                                step_cost += SKIPPED_DWELL_COST;
                            } else if s.slow_valley > 0.0 {
                                step_cost += s.slow_valley * NINE_KEY_SKIPPED_SLOW_VALLEY_COST;
                            } else if s.slow {
                                step_cost += SKIPPED_SLOW_COST;
                            }
                            if s.corner {
                                step_cost += SKIPPED_CORNER_COST;
                            }
                        }
                    }
                    acc += step_cost;
                    prefix.push(acc);
                }
                lines[from * 8 + to] = prefix;
            }
        }

        Self {
            count,
            samples,
            align,
            reach,
            max_reach,
            present_mask,
            future_mask,
            start_mask,
            end_mask,
            key_paused_mask,
            key_mid_repeat_evidence,
            has_start_repeat,
            has_end_repeat,
            arc_length,
            iso_centers,
            iso_samples,
            seg_dir,
            lines,
        }
    }

    #[inline]
    pub(super) fn segment_cost(&self, from: usize, to: usize, a: usize, b: usize) -> f32 {
        if a >= b {
            return 0.0;
        }
        let line = &self.lines[from * 8 + to];
        let line_cost = if line.is_empty() || b <= a + 1 {
            0.0
        } else {
            (line[b - 1] - line[a]).max(0.0)
        };
        // 有向位移护栏：即便 `b == a + 1`（相邻采样点，无中间点），若手指实际运动方向与 `from -> to` 相反
        // （如直线 `7→4→6` 在 `7|4` 交界偷塞 `4→7` 变「视频」、直线 `9→4` 偷塞 `4→5` 变「自己」），施加明确回退罚分。
        let (ux, uy, len) = self.seg_dir[from * 8 + to];
        if len <= 0.0 {
            return line_cost;
        }
        let pa = self.iso_samples[a];
        let pb = self.iso_samples[b];
        let progress = (pb.0 - pa.0) * ux + (pb.1 - pa.1) * uy;
        let min_progress = (len * 0.20).min(0.25);
        if progress < min_progress {
            line_cost + (min_progress + 0.40 - progress) * 2.6
        } else {
            line_cost
        }
    }

    /// 计算从状态 `(prev_key, start_at)` 匹配整个音节 `syl` 到各可达末采样点的最优增量代价。
    /// 全程复用 `scratch` 零堆分配，返回至多 3 条 `(end_sample, delta_cost)` 及其有效条数。
    /// `max_delta` 为数学无损分支定界上界（传入 `f32::INFINITY` 表示不剪枝）；结合 `lines` 前缀和单调性，
    /// 外层与倒序内层均可在必败位置提前 `break`，与全量 DP 数学完全等价。
    fn match_syllable(
        &self,
        syl: &DigitSyllable,
        prev_key: Option<usize>,
        start_at: usize,
        max_delta: f32,
        scratch: &mut MatchScratch,
    ) -> ([(usize, f32); 3], usize) {
        let mut kept = [(0usize, 0.0f32); 3];
        let first_key = usize::from(syl.keys[0]);
        let start_repeat_bonus =
            if prev_key.is_none() && self.has_start_repeat && syl.starts_with_repeat {
                START_REPEAT_LOOP_BONUS
            } else {
                0.0
            };
        // 边界同键驻留奖励仅对多键续接音节且边界点确有停顿/深减速时生效；同时与音节内中段驻留奖励严格互斥（取 `.max()`），
        // 确保单音节总中段重键加成不超过 `MID_REPEAT_DWELL_BONUS (0.28) < SYLLABLE_COST (0.32)`，彻底根除负成本连字重复环。
        let boundary_mid_ev = if prev_key == Some(first_key)
            && start_at > 1
            && start_at + 2 < self.count
            && syl.keys.len() > 1
            && (self.samples[start_at].dwell || self.samples[start_at].slow)
        {
            self.key_mid_repeat_evidence[first_key]
        } else {
            0.0
        };
        let boundary_repeat_bonus = boundary_mid_ev * MID_REPEAT_DWELL_BONUS;
        let intra_mid_repeat_ev = if syl.has_repeat && !(prev_key == Some(first_key) && syl.keys.len() == 1) {
            let mut best = 0.0f32;
            for k in 0..8 {
                if (syl.repeat_key_mask & (1u8 << k)) != 0
                    && !(start_repeat_bonus > 0.0 && k == first_key)
                {
                    best = best.max(self.key_mid_repeat_evidence[k]);
                }
            }
            best
        } else {
            0.0
        };
        let intra_mid_repeat_bonus = intra_mid_repeat_ev * MID_REPEAT_DWELL_BONUS;
        let same_key_single_key_syl =
            prev_key.is_some_and(|pk| syl.keys.iter().all(|&k| usize::from(k) == pk));
        let dp_ceiling = if max_delta.is_finite() {
            let end_repeat_slack =
                if self.has_end_repeat && syl.ends_with_repeat && !same_key_single_key_syl {
                    END_REPEAT_LOOP_BONUS
                } else {
                    0.0
                };
            let bonus_slack = start_repeat_bonus
                + end_repeat_slack.max(boundary_repeat_bonus.max(intra_mid_repeat_bonus));
            let c = max_delta + bonus_slack - SYLLABLE_COST;
            if c <= 0.0 {
                return (kept, 0);
            }
            c
        } else {
            f32::INFINITY
        };
        scratch.active.clear();

        match prev_key {
            None => {
                // 笔画起点必须从 sample 0 开始。
                if self.reach[first_key].first() != Some(&0) {
                    return (kept, 0);
                }
                let c0 = self.align[first_key][0];
                if c0 >= dp_ceiling {
                    return (kept, 0);
                }
                scratch.dp[0] = c0;
                scratch.active.push(0);
            }
            Some(pk) if pk == first_key => {
                // 音节边界同键连字（如 `ni|hao = 64|426`）：允许停在同一采样点零位移续接。
                let repeat_cost = if self.samples[start_at].dwell || boundary_mid_ev >= 0.45 {
                    0.0
                } else {
                    BOUNDARY_REPEAT_COST * (1.0 - boundary_mid_ev)
                };
                if repeat_cost >= dp_ceiling {
                    return (kept, 0);
                }
                scratch.dp[start_at] = repeat_cost;
                scratch.active.push(start_at);
            }
            Some(pk) => {
                let first_reach = &self.reach[first_key];
                let start_idx = first_reach.partition_point(|&t| t <= start_at);
                let line = &self.lines[pk * 8 + first_key];
                let line_at_start = if line.is_empty() { 0.0 } else { line[start_at] };
                for &t in &first_reach[start_idx..] {
                    if !line.is_empty() && t > start_at + 1 && line[t - 1] - line_at_start >= dp_ceiling {
                        break;
                    }
                    let align_t = self.align[first_key][t];
                    if align_t >= dp_ceiling {
                        continue;
                    }
                    let cost = self.segment_cost(pk, first_key, start_at, t) + align_t;
                    if cost < dp_ceiling && cost < scratch.dp[t] {
                        scratch.dp[t] = cost;
                        scratch.active.push(t);
                    }
                }
            }
        }

        if scratch.active.is_empty() {
            return (kept, 0);
        }

        let mut from_key = first_key;
        let mut prefix_min_dp = [f32::INFINITY; MAX_SAMPLES];
        for &next_key_u8 in &syl.keys[1..] {
            let to_key = usize::from(next_key_u8);
            scratch.next_active.clear();
            let active_len = scratch.active.len();
            let mut run_min = f32::INFINITY;
            for (j, &p) in scratch.active.iter().enumerate() {
                let c = scratch.dp[p];
                if c < run_min {
                    run_min = c;
                }
                prefix_min_dp[j] = run_min;
            }
            let min_prev = scratch.active[0];
            let max_prev = scratch.active[active_len - 1];
            let line = &self.lines[from_key * 8 + to_key];
            let line_at_max_prev = if line.is_empty() { 0.0 } else { line[max_prev] };
            let to_reach = &self.reach[to_key];
            let reach_start = to_reach.partition_point(|&t| t <= min_prev);
            let mut hi = 0usize;
            for &t in &to_reach[reach_start..] {
                if !line.is_empty()
                    && t > max_prev + 1
                    && run_min + (line[t - 1] - line_at_max_prev) >= dp_ceiling
                {
                    break;
                }
                let align_t = self.align[to_key][t];
                if run_min + align_t >= dp_ceiling {
                    continue;
                }
                while hi < active_len && scratch.active[hi] < t {
                    hi += 1;
                }
                let mut best = dp_ceiling;
                let line_tm1 = if line.is_empty() || t == 0 { 0.0 } else { line[t - 1] };
                // 倒序遍历 `prev_t < t`：越远离 `t`，`line[t-1] - line[prev_t]` 单调不降，结合 `prefix_min_dp` 可无损提前 `break`。
                for j in (0..hi).rev() {
                    let prev_t = scratch.active[j];
                    if !line.is_empty() && t > prev_t + 1 {
                        let min_possible = prefix_min_dp[j] + align_t + (line_tm1 - line[prev_t]);
                        if min_possible >= best {
                            break;
                        }
                    }
                    let base = scratch.dp[prev_t] + align_t;
                    if base >= best {
                        continue;
                    }
                    let cand = base + self.segment_cost(from_key, to_key, prev_t, t);
                    if cand < best {
                        best = cand;
                    }
                }
                if best < dp_ceiling {
                    scratch.next_dp[t] = best;
                    scratch.next_active.push(t);
                }
            }
            for &idx in &scratch.active {
                scratch.dp[idx] = f32::INFINITY;
            }
            std::mem::swap(&mut scratch.dp, &mut scratch.next_dp);
            std::mem::swap(&mut scratch.active, &mut scratch.next_active);
            if scratch.active.is_empty() {
                return (kept, 0);
            }
            from_key = to_key;
        }

        let repeat_penalty = if syl.has_repeat {
            let had_dwell = scratch
                .active
                .iter()
                .any(|&t| self.samples[t].dwell || self.samples[t].slow);
            if had_dwell || intra_mid_repeat_ev >= 0.35 {
                0.0
            } else {
                INTRA_REPEAT_COST
            }
        } else {
            0.0
        };
        let allow_end_repeat_bonus = self.has_end_repeat
            && syl.ends_with_repeat
            && !same_key_single_key_syl
            && !(prev_key.is_none() && syl.keys.len() == 1 && self.has_start_repeat);
        // 音节频率先验 `syl.prior_penalty` 仅用于 `prune_beam` 剪枝排序，不写入纯几何代价 `delta`，
        // 彻底消除与词典整词权重双重计权（防止高频 `de(33)` 让「道德感」「得给」在几何阶段反超「饭店」「弟弟」）。
        let extra = SYLLABLE_COST + repeat_penalty - start_repeat_bonus;

        let last_sample = self.count - 1;
        scratch.results.clear();
        for &t in &scratch.active {
            let c = scratch.dp[t];
            scratch.dp[t] = f32::INFINITY;
            if c.is_finite() {
                let end_bonus = if allow_end_repeat_bonus && t == last_sample {
                    END_REPEAT_LOOP_BONUS
                } else {
                    0.0
                };
                // 尾键主动回环奖励与中段驻留重键奖励严格互斥，边界与音节内中段驻留奖励亦取 `.max()` 互斥，杜绝负成本重复环。
                let eff_mid_bonus = if end_bonus > 0.0 {
                    0.0
                } else {
                    boundary_repeat_bonus.max(intra_mid_repeat_bonus)
                };
                let final_cost = c + extra - end_bonus - eff_mid_bonus;
                if final_cost < max_delta {
                    scratch.results.push((t, final_cost));
                }
            }
        }
        // 总是保留落在终点的项，再按代价取前 2 个中间转移点，避免同一音节在相邻采样点产生冗余重复状态。
        scratch.results.sort_by(|a, b| a.1.total_cmp(&b.1));
        let mut kept_len = 0usize;
        let mut non_terminal = 0usize;
        for &(t, cost) in &scratch.results {
            if kept_len == 3 {
                break;
            }
            if kept[..kept_len].iter().any(|&(existing, _)| existing == t) {
                continue;
            }
            if t == last_sample {
                kept[kept_len] = (t, cost);
                kept_len += 1;
            } else if non_terminal < 2 {
                kept[kept_len] = (t, cost);
                kept_len += 1;
                non_terminal += 1;
            }
        }
        (kept, kept_len)
    }
}

#[derive(Clone)]
struct NineKeyHypothesis {
    digits: String,
    syllable_ids: Vec<u16>,
    geom_cost: f32,
    /// 仅作几何代价平局时的音节频率先验排序，不参与最终词典打分。
    prior: f32,
}

#[derive(Clone, Copy)]
struct BeamState {
    syllable_ids: [u16; MAX_SYLLABLES],
    len: u8,
    last_key: usize,
    sample_at: usize,
    cost: f32,
    /// 仅用于 `prune_beam` 排序的累计音节频率先验，不进入最终几何代价 `cost`。
    prior: f32,
}

impl BeamState {
    #[inline]
    fn from_first(syl_id: u16, last_key: usize, sample_at: usize, cost: f32, prior: f32) -> Self {
        let mut syllable_ids = [0u16; MAX_SYLLABLES];
        syllable_ids[0] = syl_id;
        Self {
            syllable_ids,
            len: 1,
            last_key,
            sample_at,
            cost,
            prior,
        }
    }

    #[inline]
    fn extended(
        &self,
        syl_id: u16,
        last_key: usize,
        sample_at: usize,
        cost: f32,
        prior: f32,
    ) -> Self {
        let mut syllable_ids = self.syllable_ids;
        let idx = usize::from(self.len);
        syllable_ids[idx] = syl_id;
        Self {
            syllable_ids,
            len: self.len + 1,
            last_key,
            sample_at,
            cost,
            prior,
        }
    }

    #[inline]
    fn ranked_cost(&self) -> f32 {
        self.cost + self.prior
    }

    #[inline]
    fn ids(&self) -> &[u16] {
        &self.syllable_ids[..usize::from(self.len)]
    }
}

/// 从 `GlideKeyboard` 的 26 字母槽还原九键 2–9 八个数字键的归一化中心坐标。
fn extract_nine_key_centers(keyboard: &GlideKeyboard) -> Option<[(f32, f32); 8]> {
    if !keyboard.is_valid() {
        return None;
    }
    let mut centers = [(0.0f32, 0.0f32); 8];
    for (i, &rep) in DIGIT_REP_INDICES.iter().enumerate() {
        let (x, y) = keyboard.centers[rep];
        centers[i] = (x / keyboard.key_width, y / keyboard.key_height);
    }
    // 确认至少存在两个明显分离的数字键中心，避免误把未初始化或退化键盘送进解码。
    let mut min_x = f32::INFINITY;
    let mut max_x = f32::NEG_INFINITY;
    let mut min_y = f32::INFINITY;
    let mut max_y = f32::NEG_INFINITY;
    for &(x, y) in &centers {
        min_x = min_x.min(x);
        max_x = max_x.max(x);
        min_y = min_y.min(y);
        max_y = max_y.max(y);
    }
    if (max_x - min_x) < 1.0 && (max_y - min_y) < 1.0 {
        return None;
    }
    Some(centers)
}

struct DecodedNineKeyStroke {
    hypotheses: Vec<NineKeyHypothesis>,
    lexicon_hits: Vec<NineKeyLexiconHit>,
    compositional_pairs: Vec<NineKeyCompositionalPair>,
    english_hits: Vec<NineKeyEnglishHit>,
    raw_centers: [(f32, f32); 8],
    sample_points: Vec<(f32, f32)>,
}

struct PreparedNineKeyDecoder {
    decoder: NineKeyDecoder,
    centers: [(f32, f32); 8],
    raw_centers: [(f32, f32); 8],
    iso_x: f32,
    iso_y: f32,
    sample_points: Vec<(f32, f32)>,
}

fn build_nine_key_decoder(
    keyboard: &GlideKeyboard,
    points: &[GlidePoint],
    is_preview: bool,
    calibrator: Option<&NineKeyGlideCalibrator>,
) -> Option<PreparedNineKeyDecoder> {
    if points.len() < 2
        || points
            .iter()
            .any(|p| !p.x.is_finite() || !p.y.is_finite())
    {
        return None;
    }
    let raw_centers = extract_nine_key_centers(keyboard)?;
    let (endpoint_centers, mid_centers) = calibrator.map_or((raw_centers, raw_centers), |cal| {
        cal.apply_role_centers_for_posture(raw_centers, keyboard.resolved_posture())
    });
    let centers = calibrator.map_or(raw_centers, |cal| {
        cal.apply_centers_for_posture(raw_centers, keyboard.resolved_posture())
    });
    let (iso_x, iso_y) = iso_scales(keyboard);
    let normalized_points: Vec<GlidePoint> = points
        .iter()
        .map(|p| GlidePoint {
            x: p.x / keyboard.key_width,
            y: p.y / keyboard.key_height,
            time_ms: p.time_ms,
        })
        .collect();
    // 先在未裁回勾的轨迹上识别末键主动回环（避免 `trim_liftoff_hook` 把回环收口误当离屏回勾裁掉）；
    // 确认无末键回环后再做离屏回勾裁剪。
    let tail_pt = normalized_points[normalized_points.len() - 1];
    let end_center = endpoint_centers
        .iter()
        .copied()
        .min_by(|a, b| {
            let da = iso_distance_xy(tail_pt.x, tail_pt.y, a.0, a.1, iso_x, iso_y);
            let db = iso_distance_xy(tail_pt.x, tail_pt.y, b.0, b.1, iso_x, iso_y);
            da.total_cmp(&db)
        })
        .unwrap_or((tail_pt.x, tail_pt.y));
    let has_end_repeat = detect_end_key_repeat(&normalized_points, end_center, iso_x, iso_y);
    let trimmed = if has_end_repeat {
        normalized_points.as_slice()
    } else {
        trim_liftoff_hook(&normalized_points, iso_x, iso_y)
    };
    let has_start_repeat = detect_start_key_repeat(trimmed, iso_x, iso_y);
    let samples = resample(trimmed, iso_x, iso_y);
    if samples.len() < 2 {
        return None;
    }
    let sample_points: Vec<(f32, f32)> = if is_preview {
        Vec::new()
    } else {
        samples.iter().map(|s| (s.x, s.y)).collect()
    };
    let decoder = NineKeyDecoder::new(
        endpoint_centers,
        mid_centers,
        samples,
        iso_x,
        iso_y,
        has_start_repeat,
        has_end_repeat,
    );
    Some(PreparedNineKeyDecoder {
        decoder,
        centers,
        raw_centers,
        iso_x,
        iso_y,
        sample_points,
    })
}

#[allow(clippy::too_many_arguments)]
fn decode_nine_key_hypotheses(
    keyboard: &GlideKeyboard,
    points: &[GlidePoint],
    config: DecodeConfig,
    bin: Option<&GlideLexiconBin>,
    calibrator: Option<&NineKeyGlideCalibrator>,
    user_words_cache: &mut NineKeyUserGlideCache,
    journal_path: &std::path::Path,
    english_cache: &mut NineKeyEnglishCache,
    mixed_english: Option<(Option<&EnglishDictionary>, usize)>,
) -> Option<DecodedNineKeyStroke> {
    let prof_on = !config.is_preview && crate::pinyin::glide::glide_profile_enabled();
    let t_matcher = prof_on.then(std::time::Instant::now);
    let PreparedNineKeyDecoder {
        decoder,
        centers,
        raw_centers,
        iso_x,
        iso_y,
        sample_points,
    } = build_nine_key_decoder(keyboard, points, config.is_preview, calibrator)?;
    if let Some(t0) = t_matcher {
        let ms = t0.elapsed().as_secs_f64() * 1000.0;
        crate::pinyin::glide::with_glide_profile_mut(|p| p.matcher_ms = ms);
    }
    // 整词直评通道（`msime-glide.bin` 存在时数毫秒直达真实整词 + SHARK2 圆角兜底），
    // 同时合并个人词库直评命中，并在有整词通道时收紧音节束预算（仅作组合词/跨笔/生僻词兜底），同步提准降延迟。
    let t_lex = prof_on.then(std::time::Instant::now);
    let mut lexicon_hits = if let Some(b) = bin {
        let lex_limit = if config.is_preview { 24 } else { 48 };
        score_nine_key_binary_lexicon(b, &decoder, centers, iso_x, iso_y, lex_limit, config.is_preview)
    } else {
        Vec::new()
    };
    let lex_bin_ms = t_lex.map_or(0.0, |t0| t0.elapsed().as_secs_f64() * 1000.0);
    // 超长四字轨迹（`!is_preview && arc_length >= 13.5`）在尚未命中高置信 3–4 字整词时，
    // 启动 2+2 双段组合直评；早退阈值随物理弧长自适应标定（真机 18–26 键轨迹允许按弧长比例放宽），
    // 让高置信真实整词 0.0 ms 跳过以保真机 <50ms 时延并杜绝反杀整词。
    let best_whole_34_lex_geom = lexicon_hits
        .iter()
        .filter(|h| h.syl_count >= 3)
        .map(|h| h.geom_cost)
        .fold(f32::INFINITY, f32::min);
    let whole_skip_limit = (decoder.arc_length * 0.25).max(3.6);
    let t_comp = prof_on.then(std::time::Instant::now);
    let compositional_pairs = if best_whole_34_lex_geom <= whole_skip_limit {
        Vec::new()
    } else if let Some(b) = bin {
        score_nine_key_compositional(b, &decoder, centers, iso_x, iso_y, config.is_preview)
    } else {
        Vec::new()
    };
    if let Some(t0) = t_comp {
        let ms = t0.elapsed().as_secs_f64() * 1000.0;
        let hits = compositional_pairs.len();
        crate::pinyin::glide::with_glide_profile_mut(|p| {
            p.compositional_ms = ms;
            p.compositional_hits = hits;
        });
    }
    let t_lex_extra = prof_on.then(std::time::Instant::now);
    let user_hits = user_words_cache.score_entries(
        journal_path,
        &decoder,
        centers,
        iso_x,
        iso_y,
        config.is_preview,
    );
    for uh in user_hits {
        if let Some(existing) = lexicon_hits
            .iter_mut()
            .find(|h| h.pinyin_key == uh.pinyin_key)
        {
            if uh.geom_cost < existing.geom_cost {
                existing.geom_cost = uh.geom_cost;
            }
        } else {
            lexicon_hits.push(uh);
        }
    }
    let english_hits = if let Some((en_dict, min_letters)) = mixed_english {
        if decoder.arc_length >= 0.85 {
            english_cache.score(
                bin,
                en_dict,
                &decoder,
                centers,
                iso_x,
                iso_y,
                EnglishGlideMode::Mixed,
                min_letters,
                if config.is_preview { 6 } else { 8 },
                config.is_preview,
            )
        } else {
            Vec::new()
        }
    } else {
        Vec::new()
    };
    if let Some(t0) = t_lex_extra {
        let extra_ms = t0.elapsed().as_secs_f64() * 1000.0;
        crate::pinyin::glide::with_glide_profile_mut(|p| {
            p.lex_regular_ms = lex_bin_ms + extra_ms;
        });
    }
    let t_beam = prof_on.then(std::time::Instant::now);
    let effective_config = if !lexicon_hits.is_empty() {
        // `MSGL` v3 九键折叠路径索引已全量直评 1–5 音节词库时，音节束搜索只需作组合词/跨笔/生僻词兜底；
        // 对超长 4 字轨迹（`arc_length > 14.0`，如词表外生僻 4 字词「谷歌邮箱」）保持 `144` 束宽防漏召回，
        // 搭配下方步内 `(last_key, sample_at)` 分组去重仍可保持极低耗时。
        let has_v3 = bin.is_some_and(GlideLexiconBin::has_nine_key_index);
        let is_long = decoder.arc_length > 11.0;
        DecodeConfig {
            beam_width: if config.is_preview {
                if has_v3 { 48 } else { 84 }
            } else if is_long || !has_v3 {
                144
            } else {
                64
            },
            tokens_per_sample: if config.is_preview {
                4
            } else if is_long {
                6
            } else if has_v3 {
                4
            } else {
                5
            },
            hypothesis_limit: if config.is_preview {
                18
            } else if is_long {
                40
            } else if has_v3 {
                24
            } else {
                32
            },
            expand_output_limit: config.expand_output_limit,
            is_preview: config.is_preview,
        }
    } else {
        config
    };

    let last_sample = decoder.count - 1;
    let table = syllable_table();
    let has_syl_bigram = bin.is_some_and(GlideLexiconBin::has_syllable_bigram);
    let mut scratch = MatchScratch::new();

    let mut beam: Vec<BeamState> = Vec::with_capacity(effective_config.beam_width);
    let mut next_beam: Vec<BeamState> = Vec::with_capacity(effective_config.beam_width);
    let mut completed: Vec<NineKeyHypothesis> = Vec::new();

    // 第 1 个音节：只从 sample 0 可达的键位起滑，并用 `present_mask` O(1) 跳过轨迹未触达的音节。
    let present_mask = decoder.present_mask;
    for first_key in 0..8 {
        if (decoder.start_mask & (1u8 << first_key)) == 0 {
            continue;
        }
        for &syl_id in &table.by_first_key[first_key] {
            let syl = &table.syllables[usize::from(syl_id)];
            if (syl.key_mask & !present_mask) != 0 {
                continue;
            }
            // 单键单音节（如 a=2, e=3）不能仅靠起手就消费整笔长滑动，除非笔画真停在该键或后续继续延伸。
            let end_key = usize::from(*syl.keys.last().unwrap());
            let (matches, match_count) =
                decoder.match_syllable(syl, None, 0, f32::INFINITY, &mut scratch);
            for &(end_at, cost) in &matches[..match_count] {
                if end_at == last_sample {
                    // 单笔必须至少跨过两个键或匹配带重键的多位数字音节，且末键在收紧终点半径内。
                    if (syl.keys.len() >= 2 || syl.digits.len() >= 2)
                        && (decoder.end_mask & (1u8 << end_key)) != 0
                    {
                        let arc_pen = collapsed_arc_mismatch_penalty(&syl.keys, 1, &decoder);
                        completed.push(NineKeyHypothesis {
                            digits: String::from_utf8_lossy(&syl.digits).into_owned(),
                            syllable_ids: vec![syl_id],
                            geom_cost: cost + arc_pen,
                            prior: syl.prior_penalty,
                        });
                    }
                } else {
                    beam.push(BeamState::from_first(
                        syl_id,
                        end_key,
                        end_at,
                        cost,
                        syl.prior_penalty,
                    ));
                }
            }
        }
    }

    prune_beam(&mut beam, decoder.count, effective_config);

    let mut state_groups: HashMap<(usize, usize), Vec<BeamState>> = HashMap::with_capacity(64);
    let mut best_completed_geom = completed
        .iter()
        .map(|h| h.geom_cost)
        .fold(f32::INFINITY, f32::min);
    // `lexicon_hits` 已在束搜索之前完成全词库直评；若已有清晰整词命中，将其几何下界加宽裕安全裕量作为初始剪枝上界，
    // 让长笔画在前几步即可安全裁剪掉明显必败的偏航状态，同时在每次 `state_groups` 遍历前固定一次以守住确定性。
    let lex_ceiling = if lexicon_hits.len() >= 4 {
        lexicon_hits
            .iter()
            .map(|h| h.geom_cost)
            .fold(f32::INFINITY, f32::min)
            + 7.0
    } else {
        f32::INFINITY
    };
    for _step in 1..MAX_SYLLABLES {
        if beam.is_empty() {
            break;
        }
        next_beam.clear();
        // 按 `(last_key, sample_at)` 分组：`match_syllable` 仅依赖 `(syl_id, last_key, sample_at)`，
        // 同组内多条不同历史前缀共享一次 DP 结果，数学完全等价、长轨迹计算量直降 8–12×。
        state_groups.clear();
        let completed_ceiling = if completed.len() >= 12 {
            best_completed_geom + 9.0
        } else {
            f32::INFINITY
        };
        let step_ceiling = completed_ceiling.min(lex_ceiling);
        for &state in &beam {
            if state.cost <= step_ceiling {
                state_groups
                    .entry((state.last_key, state.sample_at))
                    .or_default()
                    .push(state);
            }
        }
        for (&(last_key, sample_at), states) in &state_groups {
            let live_ceiling = step_ceiling;
            let min_group_cost = states
                .iter()
                .map(|s| s.cost)
                .fold(f32::INFINITY, f32::min);
            if min_group_cost > live_ceiling {
                continue;
            }
            let max_delta = if live_ceiling.is_finite() {
                live_ceiling - min_group_cost
            } else {
                f32::INFINITY
            };
            let future_mask = decoder.future_mask[sample_at];
            for next_first in 0..8 {
                let same_key = next_first == last_key;
                if !same_key
                    && decoder.max_reach[next_first].is_none_or(|max_t| max_t <= sample_at)
                {
                    continue;
                }
                for &syl_id in &table.by_first_key[next_first] {
                    let syl = &table.syllables[usize::from(syl_id)];
                    // 连续两个 1 键单字母音节（如 `e'e`）几乎不构成真实词组，跳过减噪。
                    if syl.keys.len() == 1 && same_key {
                        continue;
                    }
                    let needed_mask = if same_key {
                        syl.tail_key_mask
                    } else {
                        syl.key_mask
                    };
                    if (needed_mask & !future_mask) != 0 {
                        continue;
                    }
                    let end_key = usize::from(*syl.keys.last().unwrap());
                    let (matches, match_count) = decoder.match_syllable(
                        syl,
                        Some(last_key),
                        sample_at,
                        max_delta,
                        &mut scratch,
                    );
                    if match_count == 0 {
                        continue;
                    }
                    let min_delta = matches[..match_count]
                        .iter()
                        .map(|&(_, d)| d)
                        .fold(f32::INFINITY, f32::min);
                    if min_group_cost + min_delta > live_ceiling {
                        continue;
                    }
                    for &state in states {
                        if state.cost + min_delta > live_ceiling {
                            continue;
                        }
                        // 在束搜索剪枝阶段前移 `421×421` 音节 Bigram 转移先验（仅作用于 `prior`，不污染纯几何代价 `cost`），
                        // 尽早压低不合汉语声韵组合的碎音节假路径，为真实多音节词腾出束宽。
                        let bigram_prior = if has_syl_bigram {
                            let b = bin.expect("checked has_syllable_bigram");
                            let prev_syl = &table.syllables[usize::from(
                                state.syllable_ids[usize::from(state.len - 1)],
                            )];
                            let mut best_bg = f32::INFINITY;
                            for &p_id in prev_syl.reading_syl_ids.iter().take(5) {
                                for &c_id in syl.reading_syl_ids.iter().take(5) {
                                    let p = b.syllable_bigram_penalty(
                                        usize::from(p_id),
                                        usize::from(c_id),
                                    );
                                    if p < best_bg {
                                        best_bg = p;
                                    }
                                }
                            }
                            if best_bg.is_finite() {
                                best_bg * 0.45
                            } else {
                                0.0
                            }
                        } else {
                            0.0
                        };
                        for &(end_at, delta) in &matches[..match_count] {
                            let total_cost = state.cost + delta;
                            if total_cost > live_ceiling {
                                continue;
                            }
                            let total_prior = state.prior + syl.prior_penalty + bigram_prior;
                            let extended =
                                state.extended(syl_id, end_key, end_at, total_cost, total_prior);
                            if end_at == last_sample {
                                if (decoder.end_mask & (1u8 << end_key)) == 0 {
                                    continue;
                                }
                                let ids = extended.ids();
                                let mut digits = String::with_capacity(ids.len() * 4);
                                let mut collapsed_keys = [0u8; 24];
                                let mut collapsed_len = 0usize;
                                for &id in ids {
                                    let entry = &table.syllables[usize::from(id)];
                                    digits.push_str(
                                        std::str::from_utf8(&entry.digits).unwrap_or(""),
                                    );
                                    for &k in &entry.keys {
                                        if collapsed_len == 0
                                            || collapsed_keys[collapsed_len - 1] != k
                                        {
                                            if collapsed_len < collapsed_keys.len() {
                                                collapsed_keys[collapsed_len] = k;
                                                collapsed_len += 1;
                                            }
                                        }
                                    }
                                }
                                let arc_pen = collapsed_arc_mismatch_penalty(
                                    &collapsed_keys[..collapsed_len],
                                    ids.len(),
                                    &decoder,
                                );
                                let final_geom = total_cost + arc_pen;
                                if final_geom < best_completed_geom {
                                    best_completed_geom = final_geom;
                                }
                                completed.push(NineKeyHypothesis {
                                    digits,
                                    syllable_ids: ids.to_vec(),
                                    geom_cost: final_geom,
                                    prior: total_prior,
                                });
                            } else if end_at > sample_at {
                                next_beam.push(extended);
                            }
                        }
                    }
                }
            }
        }
        prune_beam(&mut next_beam, decoder.count, effective_config);
        std::mem::swap(&mut beam, &mut next_beam);
    }

    completed.sort_by(|a, b| {
        (a.geom_cost + a.prior * 0.08)
            .total_cmp(&(b.geom_cost + b.prior * 0.08))
            .then_with(|| a.geom_cost.total_cmp(&b.geom_cost))
            .then_with(|| a.digits.cmp(&b.digits))
    });
    let hypotheses = select_diverse_hypotheses(
        completed,
        effective_config.hypothesis_limit,
        |hyp| hyp.digits.as_str(),
        |hyp| hyp.syllable_ids.clone(),
    );
    if let Some(t0) = t_beam {
        let ms = t0.elapsed().as_secs_f64() * 1000.0;
        crate::pinyin::glide::with_glide_profile_mut(|p| p.beam_ms = ms);
    }
    if nk_diagnose_enabled() {
        let lex_top: Vec<String> = lexicon_hits
            .iter()
            .take(10)
            .map(|h| format!("{}:{:.2}", h.pinyin_key, h.geom_cost))
            .collect();
        let comp_top: Vec<String> = compositional_pairs
            .iter()
            .take(10)
            .map(|p| format!("{}:{:.2}", p.full_pinyin, p.geom_cost))
            .collect();
        let beam_top: Vec<String> = hypotheses
            .iter()
            .take(8)
            .map(|h| format!("{}:{:.2}(p={:.2})", h.digits, h.geom_cost, h.prior))
            .collect();
        nk_diag_log(&format!(
            "[NK_DIAG_DECODE] arc={:.2} samples={} whole34_g={:.2} skip_lim={:.2} lex({})={lex_top:?} comp({})={comp_top:?} beam({})={beam_top:?}",
            decoder.arc_length,
            decoder.count,
            best_whole_34_lex_geom,
            whole_skip_limit,
            lexicon_hits.len(),
            compositional_pairs.len(),
            hypotheses.len(),
        ));
    }
    if hypotheses.is_empty() && lexicon_hits.is_empty() && english_hits.is_empty() {
        return None;
    }
    Some(DecodedNineKeyStroke {
        hypotheses,
        lexicon_hits,
        compositional_pairs,
        english_hits,
        raw_centers,
        sample_points,
    })
}

/// 先按 `(last_key, len, syllable_ids)` 零分配全局去重（同一音节串只保留最优采样落点），再按采样进度 `sample_at` 分桶剪枝，
/// 避免同一音节串在相邻采样点占满多个桶，也避免短音节挤掉走得更远的长音节（如 `shen`/`shang`/`zhong`）。
fn prune_beam(beam: &mut Vec<BeamState>, sample_count: usize, config: DecodeConfig) {
    if beam.is_empty() {
        return;
    }
    beam.sort_by(|a, b| {
        a.ranked_cost()
            .total_cmp(&b.ranked_cost())
            .then_with(|| a.len.cmp(&b.len))
            .then_with(|| a.syllable_ids.cmp(&b.syllable_ids))
    });
    let mut best_by_path: HashSet<(usize, u8, [u16; MAX_SYLLABLES])> =
        HashSet::with_capacity(beam.len().min(config.beam_width * 2));
    let mut buckets: Vec<Vec<BeamState>> = (0..sample_count).map(|_| Vec::new()).collect();
    for state in beam.drain(..) {
        if state.sample_at < sample_count
            && best_by_path.insert((state.last_key, state.len, state.syllable_ids))
        {
            buckets[state.sample_at].push(state);
        }
    }
    for bucket in &mut buckets {
        if bucket.is_empty() {
            continue;
        }
        let floor = bucket[0].ranked_cost();
        bucket.retain(|state| state.ranked_cost() <= floor + 6.0);
        bucket.truncate(config.tokens_per_sample);
    }
    // 逆向从高进度采样桶往回轮询，优先保住已经推进更远的多音节前缀（如 3–4 字词），避免早期短采样桶吃光配额。
    let mut kept = Vec::with_capacity(config.beam_width);
    for rank in 0..config.tokens_per_sample {
        for bucket in buckets.iter().rev() {
            if rank < bucket.len() {
                kept.push(bucket[rank]);
                if kept.len() == config.beam_width {
                    *beam = kept;
                    return;
                }
            }
        }
    }
    *beam = kept;
}

/// 为每条数字假设展开高频音节序列（上限 `output_limit` 条），供词典单次批量查权与组合词分段打分：
/// 存在零拷贝 `msime-glide.bin` 词前缀树时优先保留真实词前缀与完整词，并预留有限离线兜底席位；缺失时退回按名次和升序展开。
fn expand_pinyin_sequences(
    syllable_ids: &[u16],
    table: &DigitSyllableTable,
    output_limit: usize,
    bin: Option<&GlideLexiconBin>,
    preserve_off_trie: bool,
) -> Vec<ExpandedSequence> {
    let slots: Vec<SlotReadings<'_>> = syllable_ids
        .iter()
        .map(|&id| {
            let syl = &table.syllables[usize::from(id)];
            SlotReadings {
                readings: &syl.readings,
                syl_ids: &syl.reading_syl_ids,
            }
        })
        .collect();
    expand_pinyin_sequences_with_trie_options(&slots, output_limit, bin, preserve_off_trie)
}

/// 评估一条音节序列的词典匹配惩罚：
/// - 整词命中词典时按批内相对对数权重计分，并按音节数给予温和多音节整词加分；
/// - 连续滑行存在未确认前缀音节时，若「前缀 + 本笔音节」构成词库高频整词（如 `wo` + `men` -> `我们`、`bu` + `zhi'dao` -> `不知道`），给予跨笔整词加分；
/// - 未命中整词的多音节组合短语（如 `wo'qu`「我去」、`ni'chi`「你吃」）改用二元/单音节最优分段 DP 打分，避免被 3.5 的生僻词悬崖误杀。
#[allow(clippy::too_many_arguments)]
fn score_sequence_dictionary(
    seq: &[&str],
    collapsed_len: usize,
    item_geom: f32,
    best_single_geom: f32,
    best_single_from_len: &[f32; 17],
    weights: &HashMap<String, i64>,
    max_weight: f64,
    prefix_tails: &[String],
    trie_priors: Option<(&GlideLexiconBin, f32)>,
) -> (f32, Option<String>, i64) {
    let n = seq.len();
    let full_key = seq.join("'");

    // 若存在连滑前缀音节，先检查跨笔整词权重，供整词命中与分段路径共同享用。
    let mut best_cross_weight = 0i64;
    if !prefix_tails.is_empty() && n <= 3 {
        for tail in prefix_tails {
            let tail_syls = tail.bytes().filter(|&b| b == b'\'').count() + 1;
            if tail_syls + n > 4 {
                continue;
            }
            let combined = format!("{tail}'{full_key}");
            if let Some(&w) = weights.get(&combined) {
                if w > best_cross_weight {
                    best_cross_weight = w;
                }
            }
        }
    }

    let apply_cross_bonus = |base_pen: f32| -> f32 {
        if best_cross_weight <= 0 {
            return base_pen;
        }
        let combined_rel =
            ((max_weight / best_cross_weight as f64).ln() as f32 * 0.42).clamp(0.0, 3.5);
        let bonus = (CROSS_STROKE_MAX_BONUS - combined_rel * 0.28)
            .clamp(CROSS_STROKE_MIN_BONUS, CROSS_STROKE_MAX_BONUS);
        (base_pen - bonus).min(combined_rel - 1.05)
    };

    if let Some(&w) = weights.get(&full_key) {
        if w > 0 {
            let sqlite_rel = ((max_weight / w as f64).ln() as f32 * 0.42).clamp(0.0, 3.5);
            let rel = if let Some((bin, min_trie_cost)) = trie_priors {
                if let Some(trie_cost) = bin.word_trie_reading_cost(&full_key) {
                    let trie_rel =
                        ((trie_cost - min_trie_cost) * (0.42 / 0.22)).clamp(0.0, 3.5);
                    sqlite_rel * 0.25 + trie_rel * 0.75
                } else if full_key.len() >= 2 {
                    (sqlite_rel + 0.75).clamp(0.0, 3.5)
                } else {
                    sqlite_rel
                }
            } else {
                sqlite_rel
            };
            let phrase_bonus = nine_key_phrase_bonus(
                n,
                collapsed_len,
                item_geom,
                best_single_geom,
                best_single_from_len,
                false,
                trie_priors.is_some(),
            );
            let eff_w = w.max(best_cross_weight);
            return (apply_cross_bonus(rel - phrase_bonus), Some(full_key), eff_w);
        }
    }
    if n < 2 {
        if best_cross_weight > 0 {
            return (apply_cross_bonus(3.5), Some(full_key), best_cross_weight);
        }
        return (3.5, None, 0);
    }
    // 组合词分段 DP（每步可取单音节或相邻二元词组）。
    let mut dp = vec![f32::INFINITY; n + 1];
    dp[0] = 0.0;
    let inv_n = 1.0 / n as f32;
    for pos in 0..n {
        if !dp[pos].is_finite() {
            continue;
        }
        let break_pen = if pos > 0 {
            COMPOSITIONAL_BREAK_COST
        } else {
            0.0
        };
        if let Some(&w) = weights.get(seq[pos]) {
            if w > 0 {
                let rel = ((max_weight / w as f64).ln() as f32 * 0.42).clamp(0.0, 3.5);
                let cand = dp[pos] + rel * inv_n + break_pen;
                if cand < dp[pos + 1] {
                    dp[pos + 1] = cand;
                }
            }
        }
        if pos + 2 <= n {
            let bigram = format!("{}'{}", seq[pos], seq[pos + 1]);
            if let Some(&w) = weights.get(&bigram) {
                if w > 0 {
                    let rel = ((max_weight / w as f64).ln() as f32 * 0.42).clamp(0.0, 3.5);
                    let cand =
                        dp[pos] + rel * (2.0 * inv_n) + break_pen - COMPOSITIONAL_BIGRAM_BONUS;
                    if cand < dp[pos + 2] {
                        dp[pos + 2] = cand;
                    }
                }
            }
        }
    }
    let base_pen = if dp[n].is_finite() { dp[n] } else { 3.5 };
    let pen = apply_cross_bonus(base_pen);
    if best_cross_weight > 0 {
        (pen, Some(full_key), best_cross_weight)
    } else {
        (pen, None, 0)
    }
}

struct ScoredNineKeyHypothesis {
    digits: String,
    syllable_ids: Vec<u16>,
    /// 纯几何代价（不含词频与音节先验），供跨数字串联合中文重排统一计分。
    geom_cost: f32,
    score: f32,
    /// 该假设命中的整词拼音键、权重及其自身纯几何代价 `(pinyin_key, weight, reading_geom_cost)`，
    /// 保留单音节与双音节读音各自独立的 `geom_cost`（防止同数字串下 `5824 据此` 白嫖单音节 `快` 的几何代价）。
    top_full_keys: Vec<(String, i64, f32)>,
    /// 该假设展开后的首条拼音序列（用于在无整词命中时回退作组合词预览读音）。
    fallback_reading: Option<String>,
}

/// 连续九键滑行时从当前未上屏组字提取的上下文：
/// - `extra_context`：当前首选中文词（传给 `best_weights_with_context` 触发二元语法/个人语境加权）；
/// - `prefix_tails`：末尾 1–2 个拼音音节（用于跨笔整词查权，如 `wo` + `men` -> `wo'men`）；
/// - `full_prefix_reading` / `prefix_word`：仅当当前首选完整覆盖已打数字时非空，供续滑次优整词安全合成与完整消费。
struct ActiveNineKeyContext {
    extra_context: Option<String>,
    prefix_tails: Vec<String>,
    full_prefix_reading: Option<String>,
    prefix_word: Option<String>,
}

struct ScoredGlideBatch {
    scored: Vec<ScoredNineKeyHypothesis>,
    /// 主通道整词直评（`score_collapsed_path_dual` 同量纲）命中的 3–4 音节读音键，用于区分同量纲整词与 Beam 跨量纲整词。
    lexicon_34_keys: HashSet<String>,
    /// 超长四字轨迹双段组合发现的 2+2 读音对，供 `build_joint_candidates_for_batch` 零额外 SQL 合成 4 字候选。
    compositional_pairs: Vec<NineKeyCompositionalPair>,
    /// 开启模糊音时由几何前排读音展开出的 `(fuzzy_reading, source_digits, adjusted_geom_cost)`。
    fuzzy_readings: Vec<(String, String, f32)>,
    /// 中英混滑开启时同轨迹匹配到的高频英文候选（纯几何 + 词频升序）。
    english_hits: Vec<NineKeyEnglishHit>,
    weights: HashMap<String, i64>,
    max_weight: f64,
    context: ActiveNineKeyContext,
    raw_centers: [(f32, f32); 8],
    sample_points: Vec<(f32, f32)>,
    posture: crate::pinyin::glide::GlidePosture,
}

fn is_valid_pinyin_reading(s: &str) -> bool {
    !s.is_empty()
        && s.bytes()
            .all(|b| b.is_ascii_lowercase() || b == b'\'')
        && !s.starts_with('\'')
        && !s.ends_with('\'')
}

/// 校验全拼读音 `reading`（可含 `'`）映射出的九键数字串是否与 `digits` 逐位一致，
/// 用于连续两笔滑行跨笔前缀回溯时过滤首字母/数字项与半截音节。
fn reading_matches_digits(reading: &str, digits: &str) -> bool {
    if reading.is_empty() || digits.is_empty() {
        return false;
    }
    let mut di = digits.bytes();
    for b in reading.bytes() {
        if b == b'\'' {
            continue;
        }
        if !b.is_ascii_lowercase() {
            return false;
        }
        if di.next() != Some(KEYPAD[usize::from(b - b'a')]) {
            return false;
        }
    }
    di.next().is_none()
}

/// 从已排序的假设列表里筛出同路径相近次优读音键，供 `preview_glide` 与 `glide` 共用，保证拖动预览与抬手候选同序一致。
fn collect_secondary_runners(
    scored: &[ScoredNineKeyHypothesis],
    best_digits: &str,
    best_score: f32,
    max_weight: f64,
    limit: usize,
) -> Vec<(String, f32, f32)> {
    let mut runners: Vec<(String, f32, f32)> = Vec::new();
    for alt in scored.iter().skip(1) {
        if alt.digits == best_digits || alt.score > best_score + SECONDARY_SCORE_MARGIN {
            continue;
        }
        for (key, weight, _) in &alt.top_full_keys {
            let w = (*weight).max(1) as f64;
            let eff = alt.score + ((max_weight / w).ln() as f32 * 0.25).clamp(0.0, 2.0);
            if let Some(existing) = runners.iter_mut().find(|(k, _, _)| k == key) {
                if eff < existing.1 {
                    existing.1 = eff;
                    existing.2 = alt.score;
                }
            } else {
                runners.push((key.clone(), eff, alt.score));
            }
        }
    }
    runners.sort_by(|a, b| a.1.total_cmp(&b.1).then_with(|| a.0.cmp(&b.0)));
    runners.truncate(limit);
    runners
}

impl NineKeySession {
    /// 当前活跃九键组字是否正处于英文滑行领跑态（无中文锁段与中文连滑轨迹，首候选来自英文词典）。
    #[inline]
    fn is_active_english_glide(&self) -> bool {
        self.active()
            && self.locked.is_empty()
            && self.glide_strokes.is_empty()
            && self
                .candidates
                .first()
                .is_some_and(|c| c.source == CandidateSource::EnglishDictionary)
    }

    fn active_glide_context(&self) -> ActiveNineKeyContext {
        if !self.active()
            || self.caret_position() != self.digits.len()
            || self.is_active_english_glide()
        {
            return ActiveNineKeyContext {
                extra_context: None,
                prefix_tails: Vec::new(),
                full_prefix_reading: None,
                prefix_word: None,
            };
        }
        let first = self.candidates.first();
        let extra_context = first
            .map(|c| c.word.as_str())
            .filter(|w| !w.is_empty() && !w.is_ascii())
            .map(str::to_owned);

        let full_covered = first.is_some_and(|c| c.pinyin.len() == self.digits.len());
        let raw_reading = if is_valid_pinyin_reading(&self.reading) {
            Some(self.reading.clone())
        } else if let Some(cand) = first.filter(|c| is_valid_pinyin_reading(c.canonical_pinyin.as_str()))
        {
            Some(cand.canonical_pinyin.to_string())
        } else if !self.locked.is_empty() {
            let joined = self.locked.join("'");
            is_valid_pinyin_reading(&joined).then_some(joined)
        } else {
            None
        };

        let mut prefix_tails = Vec::with_capacity(2);
        if let Some(ref reading) = raw_reading {
            let syls: Vec<&str> = reading.split('\'').filter(|s| !s.is_empty()).collect();
            if syls.len() >= 2 {
                prefix_tails.push(format!("{}'{}", syls[syls.len() - 2], syls[syls.len() - 1]));
            }
            if let Some(&last) = syls.last() {
                prefix_tails.push(last.to_owned());
            }
        }

        let full_prefix_reading = if full_covered { raw_reading } else { None };
        let prefix_word = if full_covered {
            extra_context.clone()
        } else {
            None
        };
        ActiveNineKeyContext {
            extra_context,
            prefix_tails,
            full_prefix_reading,
            prefix_word,
        }
    }

    /// 懒加载进程共享的零拷贝 `msime-glide.bin`（含音节词前缀树与音节二元表），缺失时返回 `None` 优雅退回名次展开。
    fn glide_lexicon_bin(&mut self) -> Option<Arc<GlideLexiconBin>> {
        if let Some(cached) = &self.glide_bin {
            return cached.clone();
        }
        let resolved =
            GlideLexiconBin::resolve(&self.paths, self.helpcode_fallback_resources.as_deref());
        self.glide_bin = Some(resolved.clone());
        resolved
    }

    /// 批量查询候选全拼读音在清洗词前缀树中的量化稀疏度代价；无前缀树时返回空切片由调用方按 SQLite 权重排序。
    fn word_trie_reading_costs<'a>(
        &mut self,
        readings: impl Iterator<Item = &'a str>,
    ) -> Vec<Option<f32>> {
        let Some(bin) = self.glide_lexicon_bin() else {
            return Vec::new();
        };
        if !bin.has_word_trie() {
            return Vec::new();
        }
        readings
            .map(|reading| bin.word_trie_reading_cost(reading))
            .collect()
    }

    /// 懒加载九键 8 键拇指偏移自适应校准器（仅在 `self.learning` 开启时生效）。
    fn ensure_glide_calibrator(&mut self) {
        if self.learning && self.glide_calibrator.is_none() {
            let path = self.paths.user("nine_key_glide_calibration.json");
            self.glide_calibrator = Some(NineKeyGlideCalibrator::load_or_default(&path));
        }
    }

    /// 统一执行「校准键心 + 整词双通道直评 + 几何束搜索 + 词前缀引导展开拼音 + 含上下文/跨笔整词批量查权 + 假设打分排序」，供实时预览与抬手提交共用。
    fn score_glide_hypotheses(
        &mut self,
        keyboard: &GlideKeyboard,
        points: &[GlidePoint],
        config: DecodeConfig,
        bilingual: bool,
    ) -> Option<ScoredGlideBatch> {
        let context = self.active_glide_context();
        let glide_bin = self.glide_lexicon_bin();
        self.ensure_glide_calibrator();
        let prev_is_english_glide = self.is_active_english_glide();
        // 仅在显式开启「中英混合滑行」（`bilingual == true`）时才并行解码英文，与 26 键滑行开关语义一致；
        // 关闭中英混合滑行后，即便「中英混输」开着也不再在九键滑行里混出英文候选（包括 65 → OK）。
        // 完整词滑行不复用逐键前缀补全的 `english_options.minimum_prefix`（iOS 默认 5），
        // 避免把 `good`/`home`/`love`/`time`/`work`/`test`/`nice`/`yes`/`ok` 等 2–4 字母高频完整英文词全部截断。
        let allow_mixed_en = !self.english_only
            && self.pinyin
            && (!self.active() || prev_is_english_glide)
            && self.locked.is_empty()
            && self.grid.spells_english()
            && bilingual;
        if allow_mixed_en && glide_bin.as_deref().is_none_or(|b| b.english_entry_count() == 0) {
            let _ = self.open_english();
        }
        let journal_path = self.paths.user(assets::USER_JOURNAL);
        let cal_ref = if self.learning {
            self.glide_calibrator.as_ref()
        } else {
            None
        };
        let min_en_letters = if bilingual { 2 } else { 3 };
        let mixed_english = allow_mixed_en.then(|| (self.english.as_ref(), min_en_letters));
        let decoded = decode_nine_key_hypotheses(
            keyboard,
            points,
            config,
            glide_bin.as_deref(),
            cal_ref,
            &mut self.glide_user_words,
            &journal_path,
            &mut self.glide_english_cache,
            mixed_english,
        )?;
        let hypotheses = decoded.hypotheses;
        let lexicon_hits = decoded.lexicon_hits;
        let lexicon_34_keys: HashSet<String> = lexicon_hits
            .iter()
            .filter(|h| h.syl_count >= 3)
            .map(|h| h.pinyin_key.clone())
            .collect();
        let compositional_pairs = decoded.compositional_pairs;
        let english_hits = decoded.english_hits;
        let raw_centers = decoded.raw_centers;
        let sample_points = decoded.sample_points;
        if hypotheses.is_empty() && lexicon_hits.is_empty() && compositional_pairs.is_empty() {
            return Some(ScoredGlideBatch {
                scored: Vec::new(),
                lexicon_34_keys: HashSet::new(),
                compositional_pairs: Vec::new(),
                fuzzy_readings: Vec::new(),
                english_hits,
                weights: HashMap::new(),
                max_weight: 1.0,
                context,
                raw_centers,
                sample_points,
                posture: keyboard.resolved_posture(),
            });
        }
        let table = syllable_table();
        let mut seqs_per_hyp: Vec<Vec<ExpandedSequence>> = Vec::with_capacity(hypotheses.len());
        let mut all_keys: Vec<String> = Vec::new();
        let mut unique_keys: HashSet<String> = HashSet::new();
        let mut push_key = |key: String| {
            if unique_keys.insert(key.clone()) {
                all_keys.push(key);
            }
        };
        let mut fuzzy_seeds: Vec<(String, String, f32)> = Vec::new();
        let fuzzy_enabled = self.fuzzy.rules != 0;
        for (h_idx, hyp) in hypotheses.iter().enumerate() {
            let seqs = expand_pinyin_sequences(
                &hyp.syllable_ids,
                table,
                config.expand_output_limit,
                glide_bin.as_deref(),
                fuzzy_enabled,
            );
            for (s_idx, item) in seqs.iter().enumerate() {
                let seq = &item.seq;
                let full_key = seq.join("'");
                if fuzzy_enabled && h_idx < 28 && s_idx < 8 {
                    fuzzy_seeds.push((full_key.clone(), hyp.digits.clone(), hyp.geom_cost));
                }
                if !context.prefix_tails.is_empty() && seq.len() <= 3 {
                    for tail in &context.prefix_tails {
                        let tail_syls = tail.bytes().filter(|&b| b == b'\'').count() + 1;
                        if tail_syls + seq.len() <= 4 {
                            push_key(format!("{tail}'{full_key}"));
                        }
                    }
                }
                push_key(full_key);
                // 已由零拷贝词前缀树确认为完整词典词的序列，必定在 `weights` 命中整词，无需追加组合拆词子键；
                // 在存在 `MSGL` 整词直评与词前缀树时，仅对前排高几何优先假设展开树外拆词子键，把 4 字长滑 SQLite 查词量压低 ~3×。
                let allow_subkeys = !item.on_word_trie
                    && seq.len() >= 2
                    && (lexicon_hits.is_empty()
                        || !glide_bin.as_deref().is_some_and(GlideLexiconBin::has_word_trie)
                        || (h_idx < 16 && s_idx < 6));
                if allow_subkeys {
                    for &syl in seq {
                        push_key(syl.to_owned());
                    }
                    if seq.len() >= 3 {
                        for pair in seq.windows(2) {
                            push_key(format!("{}'{}", pair[0], pair[1]));
                        }
                    }
                }
            }
            seqs_per_hyp.push(seqs);
        }
        // 把整词直评通道命中的全拼键直接并入同一批次查权（覆盖切角、偏心与边界重键折叠词）。
        for (hit_idx, hit) in lexicon_hits.iter().enumerate() {
            if fuzzy_enabled && hit_idx < 12 {
                fuzzy_seeds.push((hit.pinyin_key.clone(), hit.digits.clone(), hit.geom_cost));
            }
            if !context.prefix_tails.is_empty() && hit.syl_count <= 3 {
                for tail in &context.prefix_tails {
                    let tail_syls = tail.bytes().filter(|&b| b == b'\'').count() + 1;
                    if tail_syls + hit.syl_count <= 4 {
                        push_key(format!("{tail}'{}", hit.pinyin_key));
                    }
                }
            }
            push_key(hit.pinyin_key.clone());
        }
        drop(push_key);
        let fuzzy_readings = if fuzzy_enabled {
            let expanded = expand_fuzzy_glide_readings(
                &fuzzy_seeds,
                self.fuzzy,
                8,
                if config.is_preview { 24 } else { 56 },
            );
            for (fk, _, _) in &expanded {
                if unique_keys.insert(fk.clone()) {
                    all_keys.push(fk.clone());
                }
            }
            expanded
        } else {
            Vec::new()
        };

        let options = self.dictionary_options();
        let paths = &self.paths;
        let rescoring_context = &self.rescoring_context;
        let dictionary = self
            .dictionary
            .get_or_insert_with(|| open_dictionary(paths, options));
        dictionary.set_rescoring_context(rescoring_context);
        let t_dict_rank =
            (!config.is_preview && crate::pinyin::glide::glide_profile_enabled()).then(std::time::Instant::now);
        let weights =
            dictionary.best_weights_with_context(&all_keys, context.extra_context.as_deref());
        if let Some(t0) = t_dict_rank {
            let ms = t0.elapsed().as_secs_f64() * 1000.0;
            crate::pinyin::glide::with_glide_profile_mut(|p| p.dict_rank_ms = ms);
        }
        let max_weight = weights.values().copied().max().unwrap_or(0).max(1) as f64;
        let trie_priors = glide_bin
            .as_deref()
            .filter(|bin| bin.has_word_trie())
            .and_then(|bin| {
                let min_cost = weights
                    .iter()
                    .filter(|(_, &w)| w > 0)
                    .filter_map(|(k, _)| bin.word_trie_reading_cost(k))
                    .reduce(f32::min)?;
                Some((bin, min_cost))
            });

        let mut best_single_hyp_geom = f32::INFINITY;
        let mut best_single_from_len = [f32::INFINITY; 17];
        for h in &hypotheses {
            if h.syllable_ids.len() == 1 {
                best_single_hyp_geom = best_single_hyp_geom.min(h.geom_cost);
                let clen = super::glide_lexicon::collapsed_digit_len(&h.digits).min(16);
                best_single_from_len[clen] = best_single_from_len[clen].min(h.geom_cost);
            }
        }
        for h in &lexicon_hits {
            if h.syl_count == 1 {
                best_single_hyp_geom = best_single_hyp_geom.min(h.geom_cost);
                let clen = super::glide_lexicon::collapsed_digit_len(&h.digits).min(16);
                best_single_from_len[clen] = best_single_from_len[clen].min(h.geom_cost);
            }
        }
        for k in (0..16).rev() {
            best_single_from_len[k] = best_single_from_len[k].min(best_single_from_len[k + 1]);
        }

        let mut scored: Vec<ScoredNineKeyHypothesis> =
            Vec::with_capacity(hypotheses.len() + lexicon_hits.len());
        let mut by_digits: HashMap<String, usize> =
            HashMap::with_capacity(hypotheses.len() + lexicon_hits.len());
        for (i, hyp) in hypotheses.into_iter().enumerate() {
            let hyp_collapsed_len = super::glide_lexicon::collapsed_digit_len(&hyp.digits);
            let mut best_dict_pen = 3.5f32;
            let mut top_full_keys: Vec<(String, i64, f32)> = Vec::new();
            for item in &seqs_per_hyp[i] {
                let (pen, full_key, full_w) = score_sequence_dictionary(
                    &item.seq,
                    hyp_collapsed_len,
                    hyp.geom_cost,
                    best_single_hyp_geom,
                    &best_single_from_len,
                    &weights,
                    max_weight,
                    &context.prefix_tails,
                    trie_priors,
                );
                if pen < best_dict_pen {
                    best_dict_pen = pen;
                }
                if let Some(key) = full_key {
                    if let Some(existing) = top_full_keys.iter_mut().find(|(k, _, _)| k == &key) {
                        if full_w > existing.1 {
                            existing.1 = full_w;
                        }
                        if hyp.geom_cost < existing.2 {
                            existing.2 = hyp.geom_cost;
                        }
                    } else {
                        top_full_keys.push((key, full_w, hyp.geom_cost));
                    }
                }
            }
            top_full_keys.sort_by(|a, b| b.1.cmp(&a.1).then_with(|| a.0.cmp(&b.0)));
            top_full_keys.truncate(10);
            let fallback_reading = seqs_per_hyp[i].first().map(|item| item.seq.join("'"));
            let cand_score = hyp.geom_cost + best_dict_pen;
            if let Some(&idx) = by_digits.get(&hyp.digits) {
                let entry = &mut scored[idx];
                if hyp.geom_cost < entry.geom_cost {
                    entry.geom_cost = hyp.geom_cost;
                }
                if cand_score < entry.score {
                    entry.score = cand_score;
                    entry.syllable_ids = hyp.syllable_ids;
                    if fallback_reading.is_some() {
                        entry.fallback_reading = fallback_reading;
                    }
                }
                for (key, full_w, key_geom) in top_full_keys {
                    if let Some(existing) = entry.top_full_keys.iter_mut().find(|(k, _, _)| k == &key) {
                        if full_w > existing.1 {
                            existing.1 = full_w;
                        }
                        if key_geom < existing.2 {
                            existing.2 = key_geom;
                        }
                    } else {
                        entry.top_full_keys.push((key, full_w, key_geom));
                    }
                }
                entry
                    .top_full_keys
                    .sort_by(|a, b| b.1.cmp(&a.1).then_with(|| a.0.cmp(&b.0)));
                entry.top_full_keys.truncate(10);
            } else {
                by_digits.insert(hyp.digits.clone(), scored.len());
                scored.push(ScoredNineKeyHypothesis {
                    digits: hyp.digits,
                    syllable_ids: hyp.syllable_ids,
                    geom_cost: hyp.geom_cost,
                    score: cand_score,
                    top_full_keys,
                    fallback_reading,
                });
            }
        }
        // 将整词直评命中项并入 `scored`：同数字串取更优纯几何代价并合并全拼键（每条读音保留自身几何代价），新数字串直接加入竞争。
        for hit in lexicon_hits {
            let hit_collapsed_len = super::glide_lexicon::collapsed_digit_len(&hit.digits);
            let seq: Vec<&str> = hit.pinyin_key.split('\'').collect();
            let (pen, full_key, full_w) = score_sequence_dictionary(
                &seq,
                hit_collapsed_len,
                hit.geom_cost,
                best_single_hyp_geom,
                &best_single_from_len,
                &weights,
                max_weight,
                &context.prefix_tails,
                trie_priors,
            );
            let Some(key) = full_key else {
                continue;
            };
            let cand_score = hit.geom_cost + pen;
            if let Some(&idx) = by_digits.get(&hit.digits) {
                let entry = &mut scored[idx];
                if hit.geom_cost < entry.geom_cost {
                    entry.geom_cost = hit.geom_cost;
                }
                if cand_score < entry.score {
                    entry.score = cand_score;
                }
                if let Some(existing) = entry.top_full_keys.iter_mut().find(|(k, _, _)| k == &key) {
                    if full_w > existing.1 {
                        existing.1 = full_w;
                    }
                    if hit.geom_cost < existing.2 {
                        existing.2 = hit.geom_cost;
                    }
                } else {
                    entry.top_full_keys.push((key, full_w, hit.geom_cost));
                    entry
                        .top_full_keys
                        .sort_by(|a, b| b.1.cmp(&a.1).then_with(|| a.0.cmp(&b.0)));
                    entry.top_full_keys.truncate(10);
                }
            } else {
                by_digits.insert(hit.digits.clone(), scored.len());
                scored.push(ScoredNineKeyHypothesis {
                    digits: hit.digits,
                    syllable_ids: Vec::new(),
                    geom_cost: hit.geom_cost,
                    score: cand_score,
                    top_full_keys: vec![(key, full_w, hit.geom_cost)],
                    fallback_reading: Some(hit.pinyin_key),
                });
            }
        }
        // 若该假设已知的全部完整读音都被当前尝试拒绝，在假设层同样施压，防止回退路径仍输出被拒读音。
        if !self.rejected_glide.readings.is_empty() {
            for hyp in &mut scored {
                let all_rejected = if !hyp.top_full_keys.is_empty() {
                    hyp.top_full_keys
                        .iter()
                        .all(|(k, _, _)| self.rejected_glide.readings.iter().any(|r| r == k))
                } else {
                    hyp.fallback_reading
                        .as_deref()
                        .is_some_and(|r| self.rejected_glide.readings.iter().any(|x| x == r))
                };
                if all_rejected {
                    hyp.score += REJECTED_GLIDE_PENALTY;
                }
            }
        }
        scored.sort_by(|a, b| {
            a.score
                .total_cmp(&b.score)
                .then_with(|| a.digits.cmp(&b.digits))
        });

        Some(ScoredGlideBatch {
            scored,
            lexicon_34_keys,
            compositional_pairs,
            fuzzy_readings,
            english_hits,
            weights,
            max_weight,
            context,
            raw_centers,
            sample_points,
            posture: keyboard.resolved_posture(),
        })
    }

    /// 跨数字串联合中文候选重排（空态起滑）：从所有几何相近的数字串假设中汇总全拼键（含开启模糊音时的等价读音），
    /// 一次批量取词并叠加零 SQL 语境加成、个人滑行词频加分、误滑拒绝避重罚分与键盘神经 LM 语义消歧，
    /// 保证 `preview_glide` 与 `glide` 给出完全一致的中文候选顺序。
    fn build_joint_candidates_for_batch(
        &mut self,
        batch: &ScoredGlideBatch,
        limit: usize,
        allow_oov_synthesis: bool,
    ) -> Vec<JointNineKeyCandidate> {
        let Some(best) = batch.scored.first() else {
            return Vec::new();
        };
        let best_score = best.score;
        // value: `(digits, geom_cost, is_fuzzy)`
        let mut key_meta: HashMap<String, (String, f32, bool)> = HashMap::with_capacity(60);
        let mut query_keys: Vec<String> = Vec::with_capacity(60);
        for (rank, hyp) in batch.scored.iter().enumerate() {
            if rank > 0 && hyp.score > best_score + 3.5 {
                break;
            }
            let in_secondary = rank == 0 || hyp.score <= best_score + SECONDARY_SCORE_MARGIN;
            let in_alt_same_path = hyp.score <= best_score + ALT_SPELLING_MARGIN
                && super::glide_lexicon::collapsed_digits_eq(&hyp.digits, &best.digits);
            for (key, _, reading_geom) in &hyp.top_full_keys {
                let is_user_key = self.glide_user_words.contains_key(key)
                    || crate::dictionary::supplement::contains_key(key);
                if !in_secondary && !in_alt_same_path && !is_user_key {
                    continue;
                }
                let cap = if is_user_key {
                    60
                } else if in_secondary {
                    48
                } else {
                    56
                };
                if let Some(existing) = key_meta.get_mut(key) {
                    if *reading_geom < existing.1 {
                        existing.0 = hyp.digits.clone();
                        existing.1 = *reading_geom;
                        existing.2 = false;
                    }
                } else if query_keys.len() < cap {
                    key_meta.insert(key.clone(), (hyp.digits.clone(), *reading_geom, false));
                    query_keys.push(key.clone());
                }
            }
            if query_keys.len() >= 60 {
                break;
            }
        }
        // 开启模糊音时把已命中词典的模糊等价读音并入同一批次查词（若绕路精确键代价更高则以低代价模糊键覆盖）。
        for (fuzzy_key, source_digits, fuzzy_geom) in &batch.fuzzy_readings {
            if batch.weights.get(fuzzy_key).copied().unwrap_or(0) <= 0 {
                continue;
            }
            if let Some(existing) = key_meta.get_mut(fuzzy_key) {
                if *fuzzy_geom < existing.1 {
                    existing.0 = source_digits.clone();
                    existing.1 = *fuzzy_geom;
                    existing.2 = true;
                }
            } else if query_keys.len() < 72 {
                key_meta.insert(
                    fuzzy_key.clone(),
                    (source_digits.clone(), *fuzzy_geom, true),
                );
                query_keys.push(fuzzy_key.clone());
            }
        }
        if query_keys.is_empty() && batch.compositional_pairs.is_empty() {
            return Vec::new();
        }
        let options = self.dictionary_options();
        let paths = &self.paths;
        let rescoring_context = &self.rescoring_context;
        let dictionary = self
            .dictionary
            .get_or_insert_with(|| open_dictionary(paths, options));
        dictionary.set_rescoring_context(rescoring_context);
        // 将几何护栏内的 2+2 双段组合左右读音并入同一次 `exact_rows_for_keys` 批量查词（零额外 SQL 往返）。
        let best_geom_for_comp = query_keys
            .iter()
            .filter_map(|k| key_meta.get(k).map(|m| m.1))
            .fold(f32::INFINITY, f32::min);
        let active_comp_pairs: Vec<&NineKeyCompositionalPair> = batch
            .compositional_pairs
            .iter()
            .filter(|p| !best_geom_for_comp.is_finite() || p.geom_cost <= best_geom_for_comp + 2.8)
            .collect();
        let mut batch_lookup_keys = query_keys.clone();
        if !active_comp_pairs.is_empty() {
            let mut seen_lookup: HashSet<&str> =
                batch_lookup_keys.iter().map(String::as_str).collect();
            let mut extra_keys: Vec<String> = Vec::with_capacity(active_comp_pairs.len() * 3);
            for pair in &active_comp_pairs {
                if seen_lookup.insert(pair.left_pinyin.as_str()) {
                    extra_keys.push(pair.left_pinyin.clone());
                }
                if seen_lookup.insert(pair.right_pinyin.as_str()) {
                    extra_keys.push(pair.right_pinyin.clone());
                }
                if seen_lookup.insert(pair.full_pinyin.as_str()) {
                    extra_keys.push(pair.full_pinyin.clone());
                }
            }
            batch_lookup_keys.extend(extra_keys);
        }
        let prof_on = allow_oov_synthesis && crate::pinyin::glide::glide_profile_enabled();
        let t_collect = prof_on.then(std::time::Instant::now);
        let exact_map = dictionary.exact_rows_for_keys(&batch_lookup_keys, 5);
        if let Some(t0) = t_collect {
            let ms = t0.elapsed().as_secs_f64() * 1000.0;
            let n_readings = batch_lookup_keys.len();
            let n_rows: usize = exact_map.values().map(Vec::len).sum();
            crate::pinyin::glide::with_glide_profile_mut(|p| {
                p.post_path = "single_stroke";
                p.sqlite_or_fallback_ms = ms;
                p.post_collect_batches_ms = ms;
                p.post_collect_executed = true;
                p.post_collect_readings = n_readings;
                p.post_collect_rows = n_rows;
                p.post_decode_ms = ms;
            });
        }

        let mut owned_rows: Vec<(String, String, String, i64, f32, bool)> = Vec::new();
        for key in &query_keys {
            let Some((digits, geom_cost, is_fuzzy)) = key_meta.get(key) else {
                continue;
            };
            if let Some(rows) = exact_map.get(key) {
                for row in rows {
                    owned_rows.push((
                        row.value.clone(),
                        row.key.clone(),
                        digits.clone(),
                        row.weight,
                        *geom_cost,
                        *is_fuzzy,
                    ));
                }
            }
        }
        // 由 2+2 双段组合合成 4 字高频候选（如 `微信+消息 -> 微信消息`、`谷歌+邮箱 -> 谷歌邮箱`、`腾讯+会议 -> 腾讯会议`）：
        // - 若合成词本身在主通道已有（`owned_rows`），严格保留其真实 SQLite 4 字语料词频与非组合身份；
        // - 若合成词在词典整词表中但未被主通道召回（如深桶 `谷歌邮箱`/`中华人民`），仅在不明显劣于已有整词时以零拼接罚分救回；
        // - 若为词库外自由 2+2（OOV）拼接，执行全量程相对几何护栏：
        //   只要主通道已存在任何真实 3–4 字词典整词（`best_whole_34_geom.is_finite()`，不设合成绝对上限，覆盖真机高噪声轨迹），
        //   自由 OOV 2+2 必须在全轨迹几何上严格领先至少 `0.50` 分才可入池，彻底杜绝同码/弱码伪组合反杀「张婧仪」「谷歌邮箱」「快递单号」「高德导航」；
        //   否则（主通道仅 Beam 碎片或单字，无 3–4 字整词命中）施加 `+0.85` 温和拼接代价放行交由 ONNX 终审。
        const NON_WHOLE_COMP_LEAD_MARGIN: f32 = 0.50;
        // 4 音节组合词在 `geom_cost` 中已比 3 字整词多计入 `1 * LEX_SYLLABLE_COST (+0.32)`；
        // 准入护栏对 3/4 字整词统一维持严格 `0.50` 领先门槛（守护「张婧仪」等 3 字词零被劫持），
        // 仅对已通过严格 `0.50` 准入的强势 4 字 OOV 在相对 3 字整词计算拼接减免时补偿 `0.28` 音节税。
        const NON_WHOLE_COMP_3CHAR_RELIEF_OFFSET: f32 = 0.28;
        const NON_WHOLE_COMP_STITCH_PENALTY: f32 = 0.85;
        const DICT_WHOLE_COMP_MAX_LAG: f32 = 0.35;
        let mut best_whole_3_lex_geom = owned_rows
            .iter()
            .filter(|r| !r.5 && r.0.chars().count() == 3 && batch.lexicon_34_keys.contains(&r.1))
            .map(|r| r.4)
            .fold(f32::INFINITY, f32::min);
        let mut best_whole_4_lex_geom = owned_rows
            .iter()
            .filter(|r| !r.5 && r.0.chars().count() >= 4 && batch.lexicon_34_keys.contains(&r.1))
            .map(|r| r.4)
            .fold(f32::INFINITY, f32::min);
        let mut best_whole_34_lex_geom = best_whole_3_lex_geom.min(best_whole_4_lex_geom);
        let has_beam_whole_34 = owned_rows
            .iter()
            .any(|r| !r.5 && r.0.chars().count() >= 3 && !batch.lexicon_34_keys.contains(&r.1));
        let mut comp_words: HashSet<String> = HashSet::new();
        if !active_comp_pairs.is_empty() {
            // value: `(full_pinyin, digits, synth_weight, geom_cost, dict_whole_weight)`
            let mut comp_best: HashMap<String, (String, String, i64, f32, Option<i64>)> =
                HashMap::with_capacity(active_comp_pairs.len() * 4);
            for pair in &active_comp_pairs {
                let (Some(l_rows), Some(r_rows)) = (
                    exact_map.get(&pair.left_pinyin),
                    exact_map.get(&pair.right_pinyin),
                ) else {
                    continue;
                };
                let full_dict_rows = exact_map.get(&pair.full_pinyin);
                for l_row in l_rows
                    .iter()
                    .filter(|r| r.weight >= 1000 && r.value.chars().count() == 2)
                    .take(2)
                {
                    for r_row in r_rows
                        .iter()
                        .filter(|r| r.weight >= 1000 && r.value.chars().count() == 2)
                        .take(2)
                    {
                        let mut word = String::with_capacity(l_row.value.len() + r_row.value.len());
                        word.push_str(&l_row.value);
                        word.push_str(&r_row.value);
                        let dict_whole_w = full_dict_rows.and_then(|rows| {
                            rows.iter()
                                .filter(|r| r.value == word)
                                .map(|r| r.weight)
                                .max()
                        });
                        // 2 字半词词频在 10^5–10^6 量级，而 4 字整词常规在 10^3–10^4 量级；
                        // 将新增 2+2 组合词的合成权重校准至 [1000, 5000] 真实 4 字词量纲。
                        let synth_w = (((l_row.weight as f64) * (r_row.weight as f64)).sqrt() * 0.025)
                            .round()
                            .clamp(
                                SYNTH_COMP_WEIGHT_MIN as f64,
                                SYNTH_COMP_WEIGHT_MAX as f64,
                            ) as i64;
                        match comp_best.get_mut(&word) {
                            Some(entry) => {
                                if pair.geom_cost < entry.3 {
                                    entry.0 = pair.full_pinyin.clone();
                                    entry.1 = pair.digits.clone();
                                    entry.3 = pair.geom_cost;
                                }
                                if synth_w > entry.2 {
                                    entry.2 = synth_w;
                                }
                                if let Some(w) = dict_whole_w {
                                    entry.4 = Some(entry.4.map_or(w, |cur| cur.max(w)));
                                }
                            }
                            None => {
                                comp_best.insert(
                                    word,
                                    (
                                        pair.full_pinyin.clone(),
                                        pair.digits.clone(),
                                        synth_w,
                                        pair.geom_cost,
                                        dict_whole_w,
                                    ),
                                );
                            }
                        }
                    }
                }
            }
            // 先将主通道已有整词（可能来自高基准的 Beam）同步到 `score_collapsed_path_dual` 同量纲几何，
            // 保持其真实 SQLite 词频与非组合身份不变，确保同码 OOV 2+2（如「快递蛋糕」「贵的邮箱」）无法靠量纲差反杀。
            for (word, (_, _, _, geom_cost, _)) in &comp_best {
                if let Some(existing) = owned_rows.iter_mut().find(|r| r.0 == *word) {
                    if *geom_cost < existing.4 {
                        existing.4 = *geom_cost;
                    }
                    if !existing.5 && existing.0.chars().count() >= 3 {
                        if existing.0.chars().count() == 3 {
                            best_whole_3_lex_geom = best_whole_3_lex_geom.min(*geom_cost);
                        } else {
                            best_whole_4_lex_geom = best_whole_4_lex_geom.min(*geom_cost);
                        }
                        best_whole_34_lex_geom = best_whole_34_lex_geom.min(*geom_cost);
                    }
                }
            }
            // 统一 OOV 防劫持准入与拼接减免比较基准：
            // 纳入所有通过 `DICT_WHOLE_COMP_MAX_LAG` 准入的 2+2 救回真实 4 字词典整词（如「高德导航」「谷歌邮箱」），
            // 确保同码/弱码 OOV 2+2（如「好的导航」「回复头像」）在准入阶段即被拦下，不得反杀真实词典整词。
            let oov_whole_4_baseline = comp_best
                .values()
                .filter_map(|(_, _, _, cost, weight)| {
                    if weight.is_some()
                        && (!best_whole_34_lex_geom.is_finite()
                            || *cost <= best_whole_34_lex_geom + DICT_WHOLE_COMP_MAX_LAG)
                    {
                        Some(*cost)
                    } else {
                        None
                    }
                })
                .fold(best_whole_4_lex_geom, f32::min);
            // 准入护栏保持对 3/4 字词典整词统一的严格 `0.50` 领先门槛；
            // 仅在拼接减免计算时对 3 字整词补偿 `+0.28` 音节税，避免已大幅领先的 4 字真词（如「微信消息」）被双重扣税。
            let oov_whole_baseline = oov_whole_4_baseline.min(best_whole_3_lex_geom);
            let oov_relief_baseline = oov_whole_4_baseline
                .min(best_whole_3_lex_geom + NON_WHOLE_COMP_3CHAR_RELIEF_OFFSET);
            for (word, (full_py, digits, synth_w, geom_cost, dict_whole_w)) in comp_best {
                if let Some(existing) = owned_rows.iter_mut().find(|r| r.0 == word) {
                    // 若该 4 字真实词典整词此前仅由 Beam 以极低静态词频（如「谷歌邮箱」`w=100`）且未进 `word_trie`
                    // 写入 `owned_rows`，而 2+2 双段组合确认其左右高频半词合成权重更高且几何在护栏内，
                    // 则补升其有效词频并标记 `comp_words` 豁免 `+0.80` 树外罚分，避免被 2 字切角高词频词（如「观众」）淹没。
                    if dict_whole_w.is_some()
                        && !batch.lexicon_34_keys.contains(&existing.1)
                        && (!best_whole_34_lex_geom.is_finite()
                            || geom_cost <= best_whole_34_lex_geom + DICT_WHOLE_COMP_MAX_LAG)
                    {
                        if synth_w > existing.3 {
                            existing.3 = synth_w;
                        }
                        comp_words.insert(word);
                    }
                    continue;
                } else if let Some(real_w) = dict_whole_w {
                    if best_whole_34_lex_geom.is_finite()
                        && geom_cost > best_whole_34_lex_geom + DICT_WHOLE_COMP_MAX_LAG
                    {
                        continue;
                    }
                    let effective_w = real_w.max(synth_w);
                    comp_words.insert(word.clone());
                    owned_rows.push((word, full_py, digits, effective_w, geom_cost, false));
                } else {
                    if oov_whole_baseline.is_finite() {
                        if geom_cost > oov_whole_baseline - NON_WHOLE_COMP_LEAD_MARGIN {
                            continue;
                        }
                    } else if has_beam_whole_34 {
                        // 主通道 Beam 已从 SQLite 命中真实 3–4 字词典整词（如「快递单号」「张婧仪」），
                        // 跨量纲 OOV 2+2 禁止反杀该真实整词。
                        continue;
                    }
                    comp_words.insert(word.clone());
                    let stitch_penalty = non_whole_comp_stitch_penalty(
                        synth_w,
                        geom_cost,
                        oov_relief_baseline,
                        NON_WHOLE_COMP_LEAD_MARGIN,
                        NON_WHOLE_COMP_STITCH_PENALTY,
                    );
                    owned_rows.push((
                        word,
                        full_py,
                        digits,
                        synth_w,
                        geom_cost + stitch_penalty,
                        false,
                    ));
                }
            }
        }
        let has_compositional_4char = !comp_words.is_empty();
        if owned_rows.is_empty() {
            return Vec::new();
        }
        let ctx_bonuses = if !self.rescoring_context.is_empty()
            || batch.context.extra_context.is_some()
        {
            let words: Vec<&str> = owned_rows.iter().map(|r| r.0.as_str()).collect();
            dictionary.context_log_bonuses(&words, batch.context.extra_context.as_deref())
        } else {
            Vec::new()
        };
        let has_context = !self.rescoring_context.trim().is_empty()
            || batch.context.extra_context.is_some();
        let personal_bonuses: Vec<f32> = if self.learning {
            if let Some(cal) = self.glide_calibrator.as_ref() {
                owned_rows
                    .iter()
                    .map(|r| {
                        let collapsed = super::glide_prune::collapsed_digits(&r.2);
                        let b = cal.word_bonus_for_path(&collapsed, &r.0);
                        if has_context {
                            (b * 0.30).min(0.45)
                        } else {
                            b
                        }
                    })
                    .collect()
            } else {
                Vec::new()
            }
        } else {
            Vec::new()
        };
        let glide_trie_costs =
            self.word_trie_reading_costs(owned_rows.iter().map(|r| r.1.as_str()));
        let fuzzy_flags: Vec<bool> = owned_rows.iter().map(|r| r.5).collect();
        let user_words: Vec<bool> = owned_rows
            .iter()
            .map(|r| self.glide_user_words.contains_word(&r.1, &r.0))
            .collect();
        let exempt_trie_miss_penalty: Vec<bool> = owned_rows
            .iter()
            .map(|r| {
                comp_words.contains(&r.0)
                    || (!r.5
                        && r.1.bytes().filter(|&b| b == b'\'').count() == 3
                        && batch.lexicon_34_keys.contains(&r.1))
            })
            .collect();
        let inputs: Vec<JointCandidateInput<'_>> = owned_rows
            .iter()
            .map(|(word, canonical, digits, weight, geom_cost, _)| JointCandidateInput {
                word: word.as_str(),
                canonical_pinyin: canonical.as_str(),
                digits: digits.as_str(),
                weight: *weight,
                geom_cost: *geom_cost,
            })
            .collect();
        let lm_scale = self
            .glide_calibrator
            .as_ref()
            .map_or(1.0, |c| c.adaptive_lm_scale_for_posture(batch.posture));
        let extras = JointRankingExtras {
            rejected_words: &self.rejected_glide.words,
            rejected_readings: &self.rejected_glide.readings,
            personal_bonuses: &personal_bonuses,
            glide_trie_costs: &glide_trie_costs,
            combo_stitches: &[],
            fuzzy_flags: &fuzzy_flags,
            user_words: &user_words,
            exempt_trie_miss_penalty: &exempt_trie_miss_penalty,
            lm_scale,
        };
        let mut ranked = rank_joint_nine_key_candidates(&inputs, &ctx_bonuses, &extras, limit);
        if nk_diagnose_enabled() {
            let paths: Vec<String> = batch
                .scored
                .iter()
                .take(10)
                .map(|h| {
                    let keys: Vec<&str> = h.top_full_keys.iter().take(3).map(|(k, _, _)| k.as_str()).collect();
                    format!("{}(s={:.2},g={:.2},keys={keys:?})", h.digits, h.score, h.geom_cost)
                })
                .collect();
            let pre_lm: Vec<String> = ranked
                .iter()
                .take(12)
                .map(|c| format!("{}:{}:{:.2}(g={:.2},w={})", c.word, c.canonical_pinyin, c.joint_score, c.geom_cost, c.weight))
                .collect();
            eprintln!("[NK_DIAG_SINGLE] paths={paths:?} query_keys={} pre_lm={pre_lm:?}", query_keys.len());
        }

        // 当存在明确前文语境且已挂载键盘神经模型（宿主共享 `SentenceScorer` 或内置 `neural_keyboard`）时，
        // 对几何护栏内的同路径竞争候选执行贝叶斯 PMI 语义消歧，打破同路径高频词静态词频死锁。
        let has_lm =
            self.sentence_scorer.0.is_some() || self.sentence_association.neural_keyboard;
        if has_lm && ranked.len() >= 2 {
            let mut combined_ctx = String::new();
            if !self.rescoring_context.is_empty() {
                combined_ctx.push_str(&self.rescoring_context);
            }
            if let Some(extra) = batch.context.extra_context.as_deref() {
                combined_ctx.push_str(extra);
            }
            let t_rerank = prof_on.then(std::time::Instant::now);
            let mut ran_neural_rerank = false;
            if !combined_ctx.trim().is_empty() {
                let oov_seeds: Vec<(String, String, f32)> = if allow_oov_synthesis {
                    key_meta
                        .iter()
                        .filter(|(_, (_, _, is_fuzzy))| !*is_fuzzy)
                        .map(|(py, (digits, geom, _))| (py.clone(), digits.clone(), *geom))
                        .collect()
                } else {
                    Vec::new()
                };
                if let Some(scorer) = self.sentence_scorer.0.as_deref() {
                    let mut backend = GlideLmBackend::Scorer(scorer);
                    ran_neural_rerank = rerank_joint_candidates_with_neural_lm(
                        &mut ranked,
                        &combined_ctx,
                        false,
                        &mut backend,
                        &mut self.glide_lm_uncond_cache,
                    );
                    if allow_oov_synthesis && !oov_seeds.is_empty() {
                        if let Some(dict) = self.dictionary.as_ref() {
                            super::glide_oov::synthesize_contextual_oov_for_glide(
                                &mut ranked,
                                &oov_seeds,
                                dict,
                                &combined_ctx,
                                &mut backend,
                                &mut self.glide_lm_uncond_cache,
                            );
                        }
                    }
                } else {
                    let paths = &self.paths;
                    let keyboard = self.keyboard.get_or_insert_with(|| {
                        super::shared_sentence_model(
                            &paths.resource(crate::assets::NEURAL_MODEL_KEYBOARD),
                        )
                        .map(|model| {
                            super::NeuralReranker::new(CandidateSource::NeuralKeyboard, model)
                        })
                    });
                    if let Some(reranker) = keyboard.as_mut() {
                        let mut backend = GlideLmBackend::Reranker(reranker);
                        ran_neural_rerank = rerank_joint_candidates_with_neural_lm(
                            &mut ranked,
                            &combined_ctx,
                            false,
                            &mut backend,
                            &mut self.glide_lm_uncond_cache,
                        );
                        if allow_oov_synthesis && !oov_seeds.is_empty() {
                            if let Some(dict) = self.dictionary.as_ref() {
                                super::glide_oov::synthesize_contextual_oov_for_glide(
                                    &mut ranked,
                                    &oov_seeds,
                                    dict,
                                    &combined_ctx,
                                    &mut backend,
                                    &mut self.glide_lm_uncond_cache,
                                );
                            }
                        }
                    }
                }
            } else if has_compositional_4char
                && ranked.iter().take(12).any(|c| comp_words.contains(&c.word))
            {
                // 超长单笔触发 2+2 双段组合且无前文时，复用多笔整句流畅度 ONNX 终审（含 BOS 去偏），
                // 精准区分自然 4 字组合词（如「微信消息」「谷歌邮箱」「腾讯会议」）与同路径偶合 2+2 组合；
                // 同时保持原有非组合整词彼此之间的相对顺序不变，杜绝空前文通用先验翻转既有整词（如「软件大小」）。
                let pre_non_comp: Vec<JointNineKeyCandidate> = ranked
                    .iter()
                    .filter(|c| !comp_words.contains(&c.word))
                    .cloned()
                    .collect();
                let mut ran_onnx = false;
                if let Some(scorer) = self.sentence_scorer.0.as_deref() {
                    let mut backend = GlideLmBackend::Scorer(scorer);
                    rerank_joint_candidates_with_neural_lm(
                        &mut ranked,
                        "",
                        true,
                        &mut backend,
                        &mut self.glide_lm_uncond_cache,
                    );
                    ran_onnx = true;
                } else {
                    let paths = &self.paths;
                    let keyboard = self.keyboard.get_or_insert_with(|| {
                        super::shared_sentence_model(
                            &paths.resource(crate::assets::NEURAL_MODEL_KEYBOARD),
                        )
                        .map(|model| {
                            super::NeuralReranker::new(CandidateSource::NeuralKeyboard, model)
                        })
                    });
                    if let Some(reranker) = keyboard.as_mut() {
                        let mut backend = GlideLmBackend::Reranker(reranker);
                        rerank_joint_candidates_with_neural_lm(
                            &mut ranked,
                            "",
                            true,
                            &mut backend,
                            &mut self.glide_lm_uncond_cache,
                        );
                        ran_onnx = true;
                    }
                }
                if ran_onnx {
                    ran_neural_rerank = true;
                    preserve_non_compositional_order(&mut ranked, &comp_words, pre_non_comp);
                }
            }
            if let Some(t0) = t_rerank {
                if ran_neural_rerank {
                    let ms = t0.elapsed().as_secs_f64() * 1000.0;
                    let n_cands = ranked.len();
                    crate::pinyin::glide::with_glide_profile_mut(|p| {
                        p.rerank_ms = ms;
                        p.post_first_rerank_ms = ms;
                        p.post_first_rerank_executed = true;
                        p.post_first_rerank_candidates = n_cands;
                        p.post_decode_ms = p.post_collect_batches_ms + ms;
                    });
                }
            }
        }
        self.rejected_glide.promote_unseen_alternative(&mut ranked);
        if !has_context && !self.rejected_glide.words.is_empty() {
            self.rejected_glide.diversify_retry_choices(&mut ranked, &inputs);
        }
        if nk_diagnose_enabled() {
            let post_lm: Vec<String> = ranked
                .iter()
                .take(12)
                .map(|c| format!("{}:{}:{:.2}", c.word, c.canonical_pinyin, c.joint_score))
                .collect();
            eprintln!("[NK_DIAG_SINGLE_POST] post_lm={post_lm:?}");
        }
        ranked
    }

    /// 连续多笔九键滑行联合重排（`had_composition == true`）：
    /// 同步查询「已有前缀（含同码/上一笔备选读音回溯）+ 本笔读音」的跨笔整词与本笔独立词，并用 `rescoring_context + prefix_word`
    /// 完整上下文统一竞争排序，返回 `(JointNineKeyCandidate, is_whole_dict_word, stroke_digits, replacement_prefix_digits)` 列表，
    /// 供 `preview_glide` 与 `glide` 共用。
    fn build_joint_consecutive_candidates_for_batch(
        &mut self,
        batch: &ScoredGlideBatch,
        prefix_reading: &str,
        prefix_word: Option<&str>,
        limit: usize,
    ) -> Vec<(JointNineKeyCandidate, bool, String, Option<String>)> {
        let Some(best) = batch.scored.first() else {
            return Vec::new();
        };
        let best_score = best.score;
        let mut key_meta: HashMap<String, (String, f32)> = HashMap::with_capacity(18);
        let mut stroke_keys: Vec<String> = Vec::with_capacity(18);
        for (rank, hyp) in batch.scored.iter().enumerate() {
            if rank > 0 && hyp.score > best_score + SECONDARY_SCORE_MARGIN {
                break;
            }
            for (key, _, reading_geom) in &hyp.top_full_keys {
                if let Some(existing) = key_meta.get_mut(key) {
                    if *reading_geom < existing.1 {
                        existing.0 = hyp.digits.clone();
                        existing.1 = *reading_geom;
                    }
                } else if stroke_keys.len() < 16 {
                    key_meta.insert(key.clone(), (hyp.digits.clone(), *reading_geom));
                    stroke_keys.push(key.clone());
                }
            }
            if stroke_keys.len() >= 16 {
                break;
            }
        }
        if stroke_keys.is_empty() {
            return Vec::new();
        }

        // 收集前缀读音候选 `(reading, replacement_prefix_digits, alt_pen)`：
        // 1) 当前首候选前缀读音（零代价）；
        // 2) 同数字串其他完整读音（如 `226` 下的 `cao`/`bao`/`can`，`326` 下的 `fan`/`dao`，`486` 下的 `huo`）；
        // 3) 若未锁定且上一笔为单段整笔滑行，纳入 `glide_alt_spellings` 中的跨数字串备选单音节（如 `26` -> `cao(226)`、`94226` -> `zhao(9426)`），
        //    实现类似 Gboard 的跨笔词网格回溯。
        let mut prefix_alts: Vec<(String, Option<String>, f32)> = Vec::with_capacity(14);
        prefix_alts.push((prefix_reading.to_owned(), None, 0.0));
        if self.locked.is_empty() {
            if self.splits.is_empty() {
                for sp in &self.spellings {
                    if prefix_alts.len() >= 6 {
                        break;
                    }
                    let s = sp.as_str();
                    if reading_matches_digits(s, &self.digits)
                        && !prefix_alts.iter().any(|(r, _, _)| r == s)
                    {
                        prefix_alts.push((s.to_owned(), None, 0.05));
                    }
                }
                if self.caret_position() == self.digits.len()
                    && self.glide_alt_offset == 0
                    && self.glide_alt_base_digits == self.digits
                {
                    for (sp, repl_digits) in &self.glide_alt_spellings {
                        if prefix_alts.len() >= 11 {
                            break;
                        }
                        if reading_matches_digits(sp, repl_digits)
                            && !prefix_alts.iter().any(|(r, _, _)| r == sp)
                        {
                            let repl = (repl_digits != &self.digits).then(|| repl_digits.clone());
                            let pen = if repl.is_some() { 0.12 } else { 0.05 };
                            prefix_alts.push((sp.clone(), repl, pen));
                        }
                    }
                }
            }
            if self.caret_position() == self.digits.len() {
                for (pr, full_d) in &self.glide_prefix_alts {
                    if prefix_alts.len() >= 14 {
                        break;
                    }
                    if reading_matches_digits(pr, full_d)
                        && !prefix_alts.iter().any(|(r, _, _)| r == pr)
                    {
                        let repl = (full_d != &self.digits).then(|| full_d.clone());
                        let pen = if repl.is_some() { 0.12 } else { 0.05 };
                        prefix_alts.push((pr.clone(), repl, pen));
                    }
                }
            }
        }

        let mut query_keys: Vec<String> =
            Vec::with_capacity(stroke_keys.len() * (prefix_alts.len() + 1));
        for key in &stroke_keys {
            for (pr, _, _) in &prefix_alts {
                query_keys.push(format!("{pr}'{key}"));
            }
            query_keys.push(key.clone());
        }
        let options = self.dictionary_options();
        let paths = &self.paths;
        let rescoring_context = &self.rescoring_context;
        let dictionary = self
            .dictionary
            .get_or_insert_with(|| open_dictionary(paths, options));
        dictionary.set_rescoring_context(rescoring_context);
        let exact_map = dictionary.exact_rows_for_keys(&query_keys, 3);

        // 收集跨笔整词与组合词（`prefix_word + stroke_word`），分别按合适上下文求二元/三元加成。
        // `(word, canonical, combined_digits, stroke_digits, repl_prefix_digits, weight, geom_cost)`
        let mut whole_rows: Vec<(String, String, String, String, Option<String>, i64, f32)> =
            Vec::new();
        // `(combined_word, tail_word, canonical, stroke_digits, weight, geom_cost)`
        let mut combo_rows: Vec<(String, String, String, String, i64, f32)> = Vec::new();
        for key in &stroke_keys {
            let Some((digits, geom_cost)) = key_meta.get(key) else {
                continue;
            };
            for (pr, repl_prefix, alt_pen) in &prefix_alts {
                let combined_key = format!("{pr}'{key}");
                if let Some(rows) = exact_map.get(&combined_key) {
                    let eff_prefix_digits = repl_prefix.as_deref().unwrap_or(&self.digits);
                    let combined_digits = format!("{eff_prefix_digits}{digits}");
                    for row in rows {
                        whole_rows.push((
                            row.value.clone(),
                            row.key.clone(),
                            combined_digits.clone(),
                            digits.clone(),
                            repl_prefix.clone(),
                            row.weight,
                            (*geom_cost + *alt_pen - 0.85).max(0.0),
                        ));
                    }
                }
            }
            if let (Some(pw), Some(rows)) = (prefix_word, exact_map.get(key)) {
                for row in rows {
                    // 合成词（如「到+没」「找+上」「品+新」）施加跨笔拆词代价，并不盗用整词 `word_trie` / `phrase_bonus`，
                    // 避免单字千万级词频压死真实跨笔整词（如「倒霉」「招商」「拼音」「草莓」），
                    // 同时在无整词命中的场景（如「去+医院」vs「去+资源」）下仍公平按语境竞争。
                    combo_rows.push((
                        format!("{pw}{}", row.value),
                        row.value.clone(),
                        format!("{prefix_reading}'{}", row.key),
                        digits.clone(),
                        row.weight,
                        *geom_cost + 1.65,
                    ));
                }
            }
        }
        if whole_rows.is_empty() && combo_rows.is_empty() {
            return Vec::new();
        }
        let has_whole = !whole_rows.is_empty();

        let whole_ctx = if !self.rescoring_context.is_empty() && has_whole {
            let words: Vec<&str> = whole_rows.iter().map(|r| r.0.as_str()).collect();
            dictionary.context_log_bonuses(&words, None)
        } else {
            vec![0.0; whole_rows.len()]
        };
        let combo_ctx = if (!self.rescoring_context.is_empty() || prefix_word.is_some())
            && !combo_rows.is_empty()
        {
            // 对本笔词部分用 `rescoring_context + prefix_word` 打语境分（如 `"明天" + "去"` → `"医院"` 胜 `"资源"`）。
            let tail_words: Vec<&str> = combo_rows.iter().map(|r| r.1.as_str()).collect();
            dictionary.context_log_bonuses(&tail_words, prefix_word)
        } else {
            vec![0.0; combo_rows.len()]
        };

        // `(word, canonical, score_digits, stroke_digits, repl_prefix, weight, geom_cost, is_whole, personal_tail)`
        let mut all_owned: Vec<(
            String,
            String,
            String,
            String,
            Option<String>,
            i64,
            f32,
            bool,
            String,
        )> = Vec::with_capacity(whole_rows.len() + combo_rows.len());
        let mut ctx_bonuses: Vec<f32> = Vec::with_capacity(whole_rows.len() + combo_rows.len());
        let mut combo_stitches: Vec<bool> = Vec::with_capacity(whole_rows.len() + combo_rows.len());
        for (idx, (word, canonical, combined_digits, stroke_digits, repl_prefix, weight, geom_cost))
            in whole_rows.into_iter().enumerate()
        {
            ctx_bonuses.push(whole_ctx.get(idx).copied().unwrap_or(0.0));
            combo_stitches.push(false);
            all_owned.push((
                word.clone(),
                canonical,
                combined_digits,
                stroke_digits,
                repl_prefix,
                weight,
                geom_cost,
                true,
                word,
            ));
        }
        for (idx, (combined_word, tail_word, canonical, stroke_digits, raw_weight, geom_cost)) in
            combo_rows.into_iter().enumerate()
        {
            // 存在真实跨笔整词时，将单字尾词的千万级字频按 1/30 归一化，避免与二字词词频量级错位。
            let norm_weight = if has_whole && tail_word.chars().count() == 1 {
                (raw_weight / 30).max(1)
            } else {
                raw_weight
            };
            ctx_bonuses.push(combo_ctx.get(idx).copied().unwrap_or(0.0));
            combo_stitches.push(true);
            all_owned.push((
                combined_word,
                canonical,
                stroke_digits.clone(),
                stroke_digits,
                None,
                norm_weight,
                geom_cost,
                false,
                tail_word,
            ));
        }

        let personal_bonuses: Vec<f32> = if self.learning {
            if let Some(cal) = self.glide_calibrator.as_ref() {
                all_owned
                    .iter()
                    .map(|r| {
                        let collapsed = super::glide_prune::collapsed_digits(&r.3);
                        let whole_collapsed = super::glide_prune::collapsed_digits(&r.2);
                        cal.word_bonus_for_path(&whole_collapsed, &r.0)
                            .max(cal.word_bonus_for_path(&collapsed, &r.8))
                    })
                    .collect()
            } else {
                Vec::new()
            }
        } else {
            Vec::new()
        };
        // 按最终选中词记录最佳 `(is_whole, stroke_digits, repl_prefix, geom_cost)`，供调用方写回 `digits`。
        let mut word_meta: HashMap<String, (bool, String, Option<String>, f32)> =
            HashMap::with_capacity(all_owned.len());
        for row in &all_owned {
            let entry = word_meta.entry(row.0.clone()).or_insert_with(|| {
                (row.7, row.3.clone(), row.4.clone(), row.6)
            });
            // 整词优先于同字面拼词；同类别取几何更优者。
            if (row.7 && !entry.0) || (row.7 == entry.0 && row.6 < entry.3) {
                *entry = (row.7, row.3.clone(), row.4.clone(), row.6);
            }
        }
        // 仅对真实跨笔整词查 `word_trie`，拼词置 `None`，防止「到没」盗用「倒霉」的前缀树读音先验。
        let whole_trie_costs = self.word_trie_reading_costs(
            all_owned
                .iter()
                .filter(|r| r.7)
                .map(|r| r.1.as_str()),
        );
        let mut glide_trie_costs: Vec<Option<f32>> = Vec::with_capacity(all_owned.len());
        if !whole_trie_costs.is_empty() {
            let mut wi = 0usize;
            for r in &all_owned {
                if r.7 {
                    glide_trie_costs.push(whole_trie_costs.get(wi).copied().flatten());
                    wi += 1;
                } else {
                    glide_trie_costs.push(None);
                }
            }
        }
        let inputs: Vec<JointCandidateInput<'_>> = all_owned
            .iter()
            .map(
                |(word, canonical, score_digits, _, _, weight, geom_cost, _, _)| {
                    JointCandidateInput {
                        word: word.as_str(),
                        canonical_pinyin: canonical.as_str(),
                        digits: score_digits.as_str(),
                        weight: *weight,
                        geom_cost: *geom_cost,
                    }
                },
            )
            .collect();
        let lm_scale = self
            .glide_calibrator
            .as_ref()
            .map_or(1.0, |c| c.adaptive_lm_scale_for_posture(batch.posture));
        let user_words: Vec<bool> = all_owned
            .iter()
            .map(|r| self.glide_user_words.contains_word(&r.1, &r.0))
            .collect();
        let extras = JointRankingExtras {
            rejected_words: &self.rejected_glide.words,
            rejected_readings: &self.rejected_glide.readings,
            personal_bonuses: &personal_bonuses,
            glide_trie_costs: &glide_trie_costs,
            combo_stitches: &combo_stitches,
            fuzzy_flags: &[],
            user_words: &user_words,
            exempt_trie_miss_penalty: &[],
            lm_scale,
        };
        let mut ranked = rank_joint_nine_key_candidates(&inputs, &ctx_bonuses, &extras, limit);
        let has_lm =
            self.sentence_scorer.0.is_some() || self.sentence_association.neural_keyboard;
        if has_lm && ranked.len() >= 2 {
            if let Some(scorer) = self.sentence_scorer.0.as_deref() {
                let mut backend = GlideLmBackend::Scorer(scorer);
                rerank_joint_candidates_with_neural_lm(
                    &mut ranked,
                    &self.rescoring_context,
                    true,
                    &mut backend,
                    &mut self.glide_lm_uncond_cache,
                );
            } else {
                let paths = &self.paths;
                let keyboard = self.keyboard.get_or_insert_with(|| {
                    super::shared_sentence_model(
                        &paths.resource(crate::assets::NEURAL_MODEL_KEYBOARD),
                    )
                    .map(|model| {
                        super::NeuralReranker::new(CandidateSource::NeuralKeyboard, model)
                    })
                });
                if let Some(reranker) = keyboard.as_mut() {
                    let mut backend = GlideLmBackend::Reranker(reranker);
                    rerank_joint_candidates_with_neural_lm(
                        &mut ranked,
                        &self.rescoring_context,
                        true,
                        &mut backend,
                        &mut self.glide_lm_uncond_cache,
                    );
                }
            }
        }
        ranked
            .into_iter()
            .map(|cand| {
                let (is_whole, stroke_digits, repl_prefix) = word_meta
                    .get(&cand.word)
                    .map(|(w, sd, rp, _)| (*w, sd.clone(), rp.clone()))
                    .unwrap_or_else(|| (false, cand.digits.clone(), None));
                (cand, is_whole, stroke_digits, repl_prefix)
            })
            .collect()
    }

    /// 从单笔排序结果提取紧凑的词网格笔段节点（保留同路径高频与重键读音，供后续连滑多笔词网格回溯）。
    /// 直接按各读音自身纯几何代价与 `word_trie`/词典先验排序，避免高 `phrase_bonus` 的 3 音节生僻/组合垃圾霸占前排槽位。
    fn extract_stroke_segment(&mut self, batch: &ScoredGlideBatch) -> GlideStrokeSegment {
        let Some(best) = batch.scored.first() else {
            return GlideStrokeSegment {
                options: Vec::new(),
            };
        };
        let best_score = best.score;
        let max_w = batch.max_weight.max(1.0);
        let trie_bin = self
            .glide_lexicon_bin()
            .filter(|b| b.has_word_trie());
        let mut raw_entries: Vec<(String, String, f32, i64, Option<f32>)> =
            Vec::with_capacity(32);
        let mut min_trie = f32::INFINITY;
        for (rank, hyp) in batch.scored.iter().enumerate() {
            if rank > 0 && hyp.score > best_score + 2.8 {
                break;
            }
            if !hyp.top_full_keys.is_empty() {
                for (key, w, reading_geom) in &hyp.top_full_keys {
                    let tc = trie_bin
                        .as_deref()
                        .and_then(|b| b.word_trie_reading_cost(key));
                    if let Some(c) = tc {
                        if c < min_trie {
                            min_trie = c;
                        }
                    }
                    raw_entries.push((key.clone(), hyp.digits.clone(), *reading_geom, *w, tc));
                }
            } else if let Some(ref fb) = hyp.fallback_reading {
                let tc = trie_bin
                    .as_deref()
                    .and_then(|b| b.word_trie_reading_cost(fb));
                if let Some(c) = tc {
                    if c < min_trie {
                        min_trie = c;
                    }
                }
                raw_entries.push((fb.clone(), hyp.digits.clone(), hyp.geom_cost + 0.35, 1, tc));
            }
        }
        let has_trie = min_trie.is_finite();
        let mut items: Vec<(String, String, f32, f32)> = Vec::with_capacity(raw_entries.len());
        for (key, digits, reading_geom, w, tc) in raw_entries {
            let syl_n = key.bytes().filter(|&b| b == b'\'').count() + 1;
            let sqlite_rel = ((max_w / w.max(1) as f64).ln() as f32 * 0.25).clamp(0.0, 2.2);
            let freq_pen = if has_trie {
                if let Some(c) = tc {
                    let trie_rel = ((c - min_trie) * (0.25 / 0.22)).clamp(0.0, 2.2);
                    sqlite_rel * 0.30 + trie_rel * 0.70
                } else if syl_n >= 2 {
                    (sqlite_rel + 0.85).clamp(0.0, 2.8)
                } else {
                    sqlite_rel
                }
            } else {
                sqlite_rel
            };
            // 温和补偿真实整词双/三音节的 `SYLLABLE_COST`，防止 3 音节组合垃圾凭高 `phrase_bonus` 挤走 1–2 音节读音。
            let mild_syl_credit = match syl_n {
                0 | 1 => 0.0,
                2 => 0.18,
                _ => 0.22,
            };
            items.push((key, digits, reading_geom, reading_geom + freq_pen - mild_syl_credit));
        }
        build_stroke_segment(items)
    }

    /// 按笔退格：当九键当前组字为连续滑行产出且光标在末尾、未锁定时，一次原子弹出一整笔并记入短期避重列表：
    /// - 单笔滑行：清空组字并将被拒首词/读音写入 `rejected_glide`；
    /// - 多笔滑行（`2..=6` 笔）：弹出最后一笔、将末尾被拒词写入 `rejected_glide`，并以单次调用恢复前 `m-1` 笔的最优组字，
    ///   完整保留前序 `glide_strokes` 供用户紧随重滑最后一笔时继续跨笔回溯。
    pub(crate) fn pop_last_glide_stroke(&mut self) -> Option<KeyResult> {
        self.pop_last_glide_with_order().map(|(result, _)| result)
    }

    pub(crate) fn pop_last_glide_with_order(&mut self) -> Option<(KeyResult, bool)> {
        if !self.active()
            || self.grid != KeyGrid::NineKey
            || self.caret_position() != self.digits.len()
            || !self.locked.is_empty()
            || self.browse_spelling.is_some()
            || self.initial.is_some()
            || self.glide_strokes.is_empty()
        {
            return None;
        }
        self.glide_preview_cache.clear();
        if let Some(stroke) = self.active_glide_stroke.take() {
            if !stroke.top_word.is_empty() || !stroke.top_reading.is_empty() {
                self.rejected_glide
                    .record(&stroke.top_word, &stroke.top_reading);
            }
        }
        if self.glide_strokes.len() <= 1 {
            self.clear_composition();
            return Some((KeyResult::handled(), false));
        }

        if self.glide_undo.as_ref().is_some_and(|pages| !pages.is_empty()) {
            if let Some(popped) = self.glide_strokes.pop() {
                if let Some(first) = popped.options.first() {
                    self.rejected_glide.record("", &first.reading);
                }
            }
            self.restore_glide_undo_page();
            return Some((KeyResult::handled(), true));
        }

        let mut remaining = self.glide_strokes.clone();
        if let Some(popped_seg) = remaining.pop() {
            if let Some(first_opt) = popped_seg.options.first() {
                self.rejected_glide.record("", &first_opt.reading);
            }
        }

        if remaining.len() >= 2 {
            let lattice = self.decode_lattice_for_batch(&remaining, 16, true);
            if let Some(best_lat) = lattice.first() {
                let full_digits = best_lat.full_digits.clone();
                let split_offsets = best_lat.split_offsets.clone();
                let joint_cands: Vec<(JointNineKeyCandidate, bool)> = lattice
                    .into_iter()
                    .map(|r| (r.candidate, r.is_single_whole_word))
                    .collect();
                let result = self.push_glide_lattice_fast(
                    &full_digits,
                    split_offsets,
                    joint_cands,
                    remaining,
                );
                if result.handled {
                    return Some((result, false));
                }
            }
        } else if let Some(first_seg) = remaining.first() {
            let query_keys: Vec<String> = first_seg
                .options
                .iter()
                .map(|o| o.reading.clone())
                .collect();
            if !query_keys.is_empty() {
                let options = self.dictionary_options();
                let paths = &self.paths;
                let rescoring_context = self.rescoring_context.clone();
                let dictionary = self
                    .dictionary
                    .get_or_insert_with(|| open_dictionary(paths, options));
                dictionary.set_rescoring_context(&rescoring_context);
                let exact_map = dictionary.exact_rows_for_keys(&query_keys, 4);
                let mut owned_rows: Vec<(String, String, String, i64, f32)> = Vec::new();
                for opt in &first_seg.options {
                    if let Some(rows) = exact_map.get(&opt.reading) {
                        for row in rows {
                            owned_rows.push((
                                row.value.clone(),
                                row.key.clone(),
                                opt.digits.clone(),
                                row.weight,
                                opt.geom_cost,
                            ));
                        }
                    }
                }
                if !owned_rows.is_empty() {
                    let ctx_bonuses = if !rescoring_context.is_empty() {
                        let words: Vec<&str> = owned_rows.iter().map(|r| r.0.as_str()).collect();
                        dictionary.context_log_bonuses(&words, None)
                    } else {
                        Vec::new()
                    };
                    let personal_bonuses: Vec<f32> = if self.learning {
                        if let Some(cal) = self.glide_calibrator.as_ref() {
                            owned_rows
                                .iter()
                                .map(|r| {
                                    let collapsed = super::glide_prune::collapsed_digits(&r.2);
                                    cal.word_bonus_for_path(&collapsed, &r.0)
                                })
                                .collect()
                        } else {
                            Vec::new()
                        }
                    } else {
                        Vec::new()
                    };
                    let glide_trie_costs =
                        self.word_trie_reading_costs(owned_rows.iter().map(|r| r.1.as_str()));
                    let inputs: Vec<JointCandidateInput<'_>> = owned_rows
                        .iter()
                        .map(|(w, py, d, wt, g)| JointCandidateInput {
                            word: w.as_str(),
                            canonical_pinyin: py.as_str(),
                            digits: d.as_str(),
                            weight: *wt,
                            geom_cost: *g,
                        })
                        .collect();
                    let user_words: Vec<bool> = owned_rows
                        .iter()
                        .map(|r| self.glide_user_words.contains_word(&r.1, &r.0))
                        .collect();
                    let extras = JointRankingExtras {
                        rejected_words: &[],
                        rejected_readings: &[],
                        personal_bonuses: &personal_bonuses,
                        glide_trie_costs: &glide_trie_costs,
                        combo_stitches: &[],
                        fuzzy_flags: &[],
                        user_words: &user_words,
                        exempt_trie_miss_penalty: &[],
                        lm_scale: 1.0,
                    };
                    let ranked = rank_joint_nine_key_candidates(&inputs, &ctx_bonuses, &extras, 24);
                    if let Some(leader) = ranked.first() {
                        let top_digits = leader.digits.clone();
                        let joint_cands: Vec<(JointNineKeyCandidate, bool)> =
                            ranked.into_iter().map(|c| (c, true)).collect();
                        self.digits.clear();
                        self.splits.clear();
                        self.caret = None;
                        let result =
                            self.push_glide_digits_fast(&top_digits, Vec::new(), joint_cands);
                        if result.handled {
                            self.glide_strokes = remaining;
                            return Some((result, false));
                        }
                    }
                }
            }
        }

        self.clear_composition();
        Some((KeyResult::handled(), false))
    }

    /// 连续 2–6 笔九键滑行词网格解码：将已有笔段与本笔拼成跨笔 DAG，统一执行 K-Best Viterbi + 键盘神经 LM 整句终审。
    fn decode_lattice_for_batch(
        &mut self,
        trial_segments: &[GlideStrokeSegment],
        limit: usize,
        use_neural_lm: bool,
    ) -> Vec<MultiStrokeLatticeResult> {
        let glide_bin = self.glide_lexicon_bin();
        let options = self.dictionary_options();
        let paths = &self.paths;
        let rescoring_context = self.rescoring_context.clone();
        let dictionary = self
            .dictionary
            .get_or_insert_with(|| open_dictionary(paths, options));
        dictionary.set_rescoring_context(&rescoring_context);
        let cal_ref = if self.learning {
            self.glide_calibrator.as_ref()
        } else {
            None
        };
        let lm_backend = if !use_neural_lm {
            None
        } else if let Some(scorer) = self.sentence_scorer.0.as_deref() {
            Some(GlideLmBackend::Scorer(scorer))
        } else if self.sentence_association.neural_keyboard {
            let paths = &self.paths;
            self.keyboard
                .get_or_insert_with(|| {
                    super::shared_sentence_model(
                        &paths.resource(crate::assets::NEURAL_MODEL_KEYBOARD),
                    )
                    .map(|model| {
                        super::NeuralReranker::new(CandidateSource::NeuralKeyboard, model)
                    })
                })
                .as_mut()
                .map(GlideLmBackend::Reranker)
        } else {
            None
        };
        let dictionary = self
            .dictionary
            .as_ref()
            .expect("dictionary opened above");
        decode_multi_stroke_lattice(
            trial_segments,
            dictionary,
            glide_bin.as_deref(),
            &rescoring_context,
            cal_ref,
            Some(&self.glide_user_words),
            &self.rejected_glide.words,
            &self.rejected_glide.readings,
            lm_backend,
            &mut self.glide_lm_uncond_cache,
            limit,
        )
    }

    /// 专用英文九键（`english_only` 或关闭全拼）滑行解码：复用校准器、零拷贝 `msime-glide.bin` 与 `EnglishDictionary` 回退。
    fn decode_dedicated_english_glide(
        &mut self,
        keyboard: &GlideKeyboard,
        points: &[GlidePoint],
        is_preview: bool,
    ) -> Vec<NineKeyEnglishHit> {
        if !self.grid.spells_english() {
            return Vec::new();
        }
        let glide_bin = self.glide_lexicon_bin();
        if glide_bin.as_deref().is_none_or(|b| b.english_entry_count() == 0) {
            let _ = self.open_english();
        }
        self.ensure_glide_calibrator();
        let cal_ref = if self.learning {
            self.glide_calibrator.as_ref()
        } else {
            None
        };
        let Some(prep) = build_nine_key_decoder(keyboard, points, is_preview, cal_ref) else {
            return Vec::new();
        };
        let limit = if is_preview { 9 } else { 16 };
        self.glide_english_cache.score(
            glide_bin.as_deref(),
            self.english.as_ref(),
            &prep.decoder,
            prep.centers,
            prep.iso_x,
            prep.iso_y,
            EnglishGlideMode::Dedicated,
            2,
            limit,
            is_preview,
        )
    }

    /// 只读纯英文九键滑行解码（供宿主 `english_only: true` 请求在九键几何下直出英文词与备选）。
    pub fn english_glide(
        &mut self,
        keyboard: &GlideKeyboard,
        points: &[GlidePoint],
        preview: bool,
    ) -> Option<(String, Vec<String>)> {
        let hits = self.decode_dedicated_english_glide(keyboard, points, preview);
        let top = hits.first()?;
        let reading = top.display.clone();
        let words: Vec<String> = hits.into_iter().map(|h| h.display).collect();
        Some((reading, words))
    }

    /// 英文领跑九键滑行快速提交（纯英文或连续英文混滑自动上屏上一词并加空格；中英混滑附带次位中文候选）。
    fn push_glide_english_fast(
        &mut self,
        hits: Vec<NineKeyEnglishHit>,
        trailing_cn: &[(JointNineKeyCandidate, bool)],
    ) -> KeyResult {
        let Some(top) = hits.first() else {
            return KeyResult::unhandled();
        };
        if top.digits.is_empty()
            || top.digits.len() > DIGIT_LIMIT
            || !top.digits.bytes().all(|b| self.grid.is_code(b))
        {
            return KeyResult::unhandled();
        }
        let committed_prefix = if self.active()
            && (self.english_only || !self.pinyin || self.is_active_english_glide())
        {
            self.candidates
                .first()
                .map(|c| format!("{} ", c.word))
        } else {
            None
        };
        let top_display = top.display.clone();
        self.clear_composition();
        self.digits = top.digits.clone();
        self.set_caret(self.digits.len());
        let full_digits = SharedString::from(self.digits.as_str());
        let mut candidates: Vec<WordItem> = Vec::with_capacity(hits.len() + trailing_cn.len());
        let mut seen: HashSet<String> = HashSet::with_capacity(hits.len() + trailing_cn.len());
        for hit in hits {
            if !seen.insert(hit.display.clone()) {
                continue;
            }
            candidates.push(WordItem {
                pinyin: full_digits.clone(),
                canonical_pinyin: SharedString::default(),
                word: SharedString::from(hit.display.as_str()),
                weight: hit.weight,
                source: CandidateSource::EnglishDictionary,
                scheme: SchemeType::Quanpin,
                fixed_position: 0,
                fuzzy: false,
                corrected_from: SharedString::default(),
                sentence_association: false,
                sentence_words: Vec::new(),
                touch_supported: false,
                confident_correction: false,
            });
        }
        for (cand, is_dict_word) in trailing_cn {
            if !seen.insert(cand.word.clone()) {
                continue;
            }
            candidates.push(WordItem {
                pinyin: full_digits.clone(),
                canonical_pinyin: SharedString::from(cand.canonical_pinyin.as_str()),
                word: SharedString::from(cand.word.as_str()),
                weight: cand.weight,
                source: if *is_dict_word {
                    CandidateSource::Database
                } else {
                    CandidateSource::Generated
                },
                scheme: SchemeType::Quanpin,
                fixed_position: 0,
                fuzzy: cand.fuzzy,
                corrected_from: SharedString::default(),
                sentence_association: false,
                sentence_words: Vec::new(),
                touch_supported: false,
                confident_correction: false,
            });
        }
        self.candidates = candidates;
        self.contests.clear();
        self.spellings.clear();
        // 对齐宿主契约：首选为英文词时读音栏展示英文词形而非原始数字串。
        self.reading = top_display;
        match committed_prefix {
            Some(text) => KeyResult::committed(text),
            None => KeyResult::handled(),
        }
    }

    /// 将通过门控的次位混滑英文候选插入已有中文候选（普通混输从第 4 位起保护中文 Top1–Top3；显式双语从第 2 位起）。
    fn splice_secondary_mixed_english(
        &mut self,
        secondary: &[&NineKeyEnglishHit],
        insert_slot: usize,
    ) {
        if secondary.is_empty() || self.candidates.is_empty() {
            return;
        }
        let full_digits = SharedString::from(self.digits.as_str());
        let keep_contests = self.contests.len() == self.candidates.len();
        let mut insert_at = self.candidates.len().min(insert_slot);
        for &hit in secondary {
            if self
                .candidates
                .iter()
                .any(|c| c.word.as_ref().eq_ignore_ascii_case(&hit.display))
            {
                continue;
            }
            let item = WordItem {
                pinyin: full_digits.clone(),
                canonical_pinyin: SharedString::default(),
                word: SharedString::from(hit.display.as_str()),
                weight: hit.weight,
                source: CandidateSource::EnglishDictionary,
                scheme: SchemeType::Quanpin,
                fixed_position: 0,
                fuzzy: false,
                corrected_from: SharedString::default(),
                sentence_association: false,
                sentence_words: Vec::new(),
                touch_supported: false,
                confident_correction: false,
            };
            self.candidates.insert(insert_at, item);
            if keep_contests {
                self.contests.insert(insert_at, 0);
            }
            insert_at += 1;
        }
    }

    /// 只读实时预览九键滑行：解出最佳拼音串与前若干个中文候选，绝不改动当前正在进行的九键组字与锁定前缀。
    /// 与 `glide()` 共享上下文查权与同路径次优合并逻辑，确保拖动预览与抬手落字前排候选一致无跳变。
    #[allow(dead_code)]
    pub fn preview_glide(
        &mut self,
        keyboard: &GlideKeyboard,
        points: &[GlidePoint],
    ) -> Option<(String, Vec<String>)> {
        self.preview_glide_with_bilingual(keyboard, points, false)
    }

    /// 支持显式双语标志（`bilingual`）的只读实时九键滑行预览。
    pub fn preview_glide_with_bilingual(
        &mut self,
        keyboard: &GlideKeyboard,
        points: &[GlidePoint],
        bilingual: bool,
    ) -> Option<(String, Vec<String>)> {
        if self.grid != KeyGrid::NineKey || self.helpcode.is_some() {
            return None;
        }
        let ctx_fp = super::glide_stream::context_fingerprint(
            &self.digits,
            &self.rescoring_context,
            bilingual,
            self.english_only || !self.pinyin,
            &self.rejected_glide.words,
            &self.rejected_glide.readings,
        );
        if let Some(hit) = self.glide_preview_cache.lookup(keyboard, points, ctx_fp) {
            return Some(hit);
        }
        let computed = self.preview_glide_with_bilingual_uncached(keyboard, points, bilingual);
        if let Some(ref ans) = computed {
            self.glide_preview_cache.store(keyboard, points, ctx_fp, ans);
        }
        computed
    }

    fn preview_glide_with_bilingual_uncached(
        &mut self,
        keyboard: &GlideKeyboard,
        points: &[GlidePoint],
        bilingual: bool,
    ) -> Option<(String, Vec<String>)> {
        if self.english_only || !self.pinyin {
            return self.english_glide(keyboard, points, true);
        }
        let batch = self.score_glide_hypotheses(keyboard, points, DecodeConfig::PREVIEW, bilingual)?;
        const PREVIEW_LIMIT: usize = 9;
        if self.active()
            && !self.is_active_english_glide()
            && self.locked.is_empty()
            && self.caret_position() == self.digits.len()
            && !self.glide_strokes.is_empty()
            && self.glide_strokes.len() < MAX_LATTICE_STROKES
        {
            let seg = self.extract_stroke_segment(&batch);
            if !seg.options.is_empty() {
                let mut trial = self.glide_strokes.clone();
                trial.push(seg);
                let lattice = self.decode_lattice_for_batch(&trial, PREVIEW_LIMIT, false);
                if !lattice.is_empty() {
                    let reading = lattice[0].candidate.canonical_pinyin.clone();
                    let words: Vec<String> =
                        lattice.into_iter().map(|r| r.candidate.word).collect();
                    return Some((reading, words));
                }
            }
        }
        if let Some(prefix_r) = batch.context.full_prefix_reading.clone() {
            let prefix_w = batch.context.prefix_word.clone();
            let joint = self.build_joint_consecutive_candidates_for_batch(
                &batch,
                &prefix_r,
                prefix_w.as_deref(),
                PREVIEW_LIMIT,
            );
            if !joint.is_empty() {
                let reading = joint[0].0.canonical_pinyin.clone();
                let words: Vec<String> = joint.into_iter().map(|(c, _, _, _)| c.word).collect();
                return Some((reading, words));
            }
        } else {
            let joint = self.build_joint_candidates_for_batch(&batch, PREVIEW_LIMIT, false);
            if let Some(best_en) = batch.english_hits.first() {
                let best_cn_geom = joint.first().map(|c| c.geom_cost);
                if english_should_lead_mixed(best_en, best_cn_geom, !joint.is_empty(), bilingual) {
                    let reading = best_en.display.clone();
                    let mut words: Vec<String> = batch
                        .english_hits
                        .iter()
                        .map(|h| h.display.clone())
                        .collect();
                    for c in joint {
                        if words.len() >= PREVIEW_LIMIT {
                            break;
                        }
                        if !words.iter().any(|w| w == &c.word) {
                            words.push(c.word);
                        }
                    }
                    words.truncate(PREVIEW_LIMIT);
                    return Some((reading, words));
                }
            }
            if !joint.is_empty() {
                let reading = joint[0].canonical_pinyin.clone();
                let best_cn_geom = joint[0].geom_cost;
                let best_cn_score = joint[0].joint_score;
                let mut words: Vec<String> = joint.into_iter().map(|c| c.word).collect();
                if !batch.english_hits.is_empty() {
                    let secondary = select_secondary_mixed_english(
                        &batch.english_hits,
                        best_cn_geom,
                        best_cn_score,
                        bilingual,
                    );
                    let insert_slot = if bilingual { 1 } else { 3 };
                    let mut insert_at = words.len().min(insert_slot);
                    for en in secondary {
                        if !words.iter().any(|w| w.eq_ignore_ascii_case(&en.display)) {
                            words.insert(insert_at, en.display.clone());
                            insert_at += 1;
                        }
                    }
                    words.truncate(PREVIEW_LIMIT);
                }
                return Some((reading, words));
            }
        }
        let best = batch.scored.first()?;
        let reading = best
            .top_full_keys
            .first()
            .map(|(k, _, _)| k.clone())
            .or_else(|| best.fallback_reading.clone())?;
        let runners = collect_secondary_runners(
            &batch.scored,
            &best.digits,
            best.score,
            batch.max_weight,
            3,
        );
        let prefix_reading = batch.context.full_prefix_reading.as_deref();
        let prefix_word = batch.context.prefix_word.as_deref();

        let mut query_keys: Vec<String> = Vec::new();
        let mut push_query = |key: String| {
            if !query_keys.iter().any(|existing| existing == &key) {
                query_keys.push(key);
            }
        };
        if let Some(prefix_r) = prefix_reading {
            push_query(format!("{prefix_r}'{reading}"));
            for (k, _, _) in &best.top_full_keys {
                push_query(format!("{prefix_r}'{k}"));
            }
            for (k, _, _) in &runners {
                push_query(format!("{prefix_r}'{k}"));
            }
        }
        if best.top_full_keys.len() > 1 {
            for (k, _, _) in &best.top_full_keys {
                push_query(k.clone());
            }
        }
        for (k, _, _) in &runners {
            push_query(k.clone());
        }

        let options = self.dictionary_options();
        let paths = &self.paths;
        let dictionary = self
            .dictionary
            .get_or_insert_with(|| open_dictionary(paths, options));
        let exact_map = if query_keys.is_empty() {
            HashMap::new()
        } else {
            dictionary.exact_rows_for_keys(&query_keys, 3)
        };

        // 先构造本笔滑行自身的主/次优词表，再按是否处于连续滑行态无缝拼接前缀整词或组合词，确保拖动预览与抬手落字零跳变。
        let mut stroke_words = Vec::with_capacity(PREVIEW_LIMIT);
        if best.top_full_keys.len() > 1 {
            // 同一数字串含多读音时（如 `24` -> `bi/ci/ai`），按词频合并展示，与 `NineKeySession::refresh` 首屏一致。
            let mut primary_rows = Vec::new();
            for (k, _, _) in &best.top_full_keys {
                if let Some(rows) = exact_map.get(k) {
                    primary_rows.extend(rows.iter());
                }
            }
            primary_rows.sort_by(|a, b| b.weight.cmp(&a.weight).then_with(|| a.value.cmp(&b.value)));
            for row in primary_rows {
                if !stroke_words.iter().any(|w: &String| w == &row.value) {
                    stroke_words.push(row.value.clone());
                    if stroke_words.len() >= PREVIEW_LIMIT {
                        break;
                    }
                }
            }
        }
        if stroke_words.len() < PREVIEW_LIMIT {
            let span: Vec<String> = reading.split('\'').map(str::to_owned).collect();
            let rows = dictionary.conversion_rows(&span, PREVIEW_LIMIT);
            for row in rows {
                if !stroke_words.iter().any(|w: &String| w == &row.value) {
                    stroke_words.push(row.value);
                    if stroke_words.len() >= PREVIEW_LIMIT {
                        break;
                    }
                }
            }
        }

        if let Some(prefix_r) = prefix_reading {
            let mut combined_words = Vec::with_capacity(PREVIEW_LIMIT);
            let mut push_word = |word: String| {
                if !combined_words.iter().any(|existing| existing == &word)
                    && combined_words.len() < PREVIEW_LIMIT
                {
                    combined_words.push(word);
                }
            };
            // 1) 优先放「已有前缀 + 本笔读音」命中的跨笔整词（如 `wo` + `men` -> `我们`）。
            let mut primary_combined_rows = Vec::new();
            let best_combined_key = format!("{prefix_r}'{reading}");
            if let Some(rows) = exact_map.get(&best_combined_key) {
                primary_combined_rows.extend(rows.iter());
            }
            for (k, _, _) in &best.top_full_keys {
                let ck = format!("{prefix_r}'{k}");
                if ck != best_combined_key {
                    if let Some(rows) = exact_map.get(&ck) {
                        primary_combined_rows.extend(rows.iter());
                    }
                }
            }
            primary_combined_rows
                .sort_by(|a, b| b.weight.cmp(&a.weight).then_with(|| a.value.cmp(&b.value)));
            for row in primary_combined_rows {
                push_word(row.value.clone());
            }
            // 2) 并入相近次优跨笔整词（与 `glide()` 续滑逻辑同序）。
            for (key, _, alt_score) in &runners {
                let close_tie = *alt_score <= best.score + SECONDARY_CLOSE_TIE_MARGIN;
                let take_limit = if close_tie { 2 } else { 1 };
                let ck = format!("{prefix_r}'{key}");
                if let Some(rows) = exact_map.get(&ck) {
                    for row in rows.iter().take(take_limit) {
                        push_word(row.value.clone());
                    }
                } else if let (Some(pw), Some(rows)) = (prefix_word, exact_map.get(key)) {
                    if let Some(row) = rows.first() {
                        push_word(format!("{pw}{}", row.value));
                    }
                }
            }
            // 3) 用「已有前缀词 + 本笔词」兜底补齐整页预览（如 `我们` + `去` -> `我们去`）。
            if let Some(pw) = prefix_word {
                for word in stroke_words {
                    push_word(format!("{pw}{word}"));
                }
            } else {
                for word in stroke_words {
                    push_word(word);
                }
            }
            return Some((format!("{prefix_r}'{reading}"), combined_words));
        }

        let mut words = stroke_words;
        if !runners.is_empty() && !words.is_empty() {
            let mut insert_at = words.len().min(2);
            for (key, _, alt_score) in runners {
                let close_tie = alt_score <= best.score + SECONDARY_CLOSE_TIE_MARGIN;
                if close_tie && insert_at > 1 {
                    insert_at = words.len().min(1);
                }
                let take_limit = if close_tie { 3 } else { 2 };
                if let Some(rows) = exact_map.get(&key) {
                    for row in rows.iter().take(take_limit) {
                        if words.iter().any(|w| w == &row.value) {
                            continue;
                        }
                        words.insert(insert_at, row.value.clone());
                        insert_at += 1;
                    }
                }
            }
            words.truncate(PREVIEW_LIMIT);
        }

        Some((reading, words))
    }

    /// 九键滑行一笔：先按轨迹与有效九键拼音音节表解出候选数字串，再经全拼词典（含连滑上下文、跨笔整词与组合词分段 DP）排序，
    /// 把最优数字串整体写入当前九键会话（已有未确认数字时自动加 `'` 分隔），并在空态与连滑态下均并入相近同路径次优候选。
    pub fn glide(&mut self, keyboard: &GlideKeyboard, points: &[GlidePoint]) -> KeyResult {
        self.glide_with_bilingual(keyboard, points, false)
    }

    /// 支持显式双语标志（`bilingual`）的九键滑行提交：
    /// `bilingual == true` 时即便设置里关闭了「中英混输」仍启用九键中英混滑并提升英文候选顺位。
    pub fn glide_with_bilingual(
        &mut self,
        keyboard: &GlideKeyboard,
        points: &[GlidePoint],
        bilingual: bool,
    ) -> KeyResult {
        self.glide_preview_cache.clear();
        self.tap_neighbors.clear();
        if self.grid != KeyGrid::NineKey || self.helpcode.is_some() {
            return KeyResult::unhandled();
        }
        if self.english_only || !self.pinyin {
            let hits = self.decode_dedicated_english_glide(keyboard, points, false);
            return self.push_glide_english_fast(hits, &[]);
        }
        let prev_is_english_glide = self.is_active_english_glide();
        let had_composition = self.active() && !prev_is_english_glide;
        let caret_at_end_before = self.caret_position() == self.digits.len();
        let Some(batch) = self.score_glide_hypotheses(keyboard, points, DecodeConfig::FULL, bilingual)
        else {
            return KeyResult::unhandled();
        };
        let current_stroke_seg = self.extract_stroke_segment(&batch);

        // 连续 2–6 笔九键滑行词网格快速路径：在全部历史笔段上执行 K-Best Viterbi + 键盘神经 LM 整句终审，
        // 支持任意前序笔段的自动回溯改写（如「我想爱报废 -> 我想吃草莓」「去楼下去快递 -> 去楼下取快递」「普遍是买水果 -> 去超市买水果」）。
        if had_composition
            && caret_at_end_before
            && self.locked.is_empty()
            && self.initial.is_none()
            && !self.single_character
            && !self.single_character_only
            && self.strokes.is_empty()
            && self.browse_spelling.is_none()
            && !self.glide_strokes.is_empty()
            && self.glide_strokes.len() < MAX_LATTICE_STROKES
            && !current_stroke_seg.options.is_empty()
        {
            let mut trial = self.glide_strokes.clone();
            trial.push(current_stroke_seg.clone());
            let t_lat = crate::pinyin::glide::glide_profile_enabled().then(std::time::Instant::now);
            let lattice = self.decode_lattice_for_batch(&trial, 16, true);
            if let Some(t0) = t_lat {
                let ms = t0.elapsed().as_secs_f64() * 1000.0;
                let n_cands = lattice.len();
                crate::pinyin::glide::with_glide_profile_mut(|p| {
                    p.post_path = "continuation_lattice";
                    p.post_multi_lattice_ms = ms;
                    p.post_multi_lattice_executed = true;
                    p.post_multi_lattice_candidates = n_cands;
                    p.post_decode_ms = ms;
                });
            }
            if nk_diagnose_enabled() {
                let seg_opts: Vec<String> = current_stroke_seg
                    .options
                    .iter()
                    .map(|o| format!("{}:{}:{:.2}", o.digits, o.reading, o.geom_cost))
                    .collect();
                let lat_top: Vec<String> = lattice
                    .iter()
                    .take(10)
                    .map(|r| format!("{}:{}:{:.2}", r.candidate.word, r.full_digits, r.candidate.joint_score))
                    .collect();
                eprintln!("[NK_DIAG_MULTI] step={} seg_opts={seg_opts:?} lattice={lat_top:?}", trial.len());
            }
            if let Some(best_lat) = lattice.first() {
                if !best_lat.full_digits.is_empty()
                    && best_lat.full_digits.len() <= DIGIT_LIMIT
                    && best_lat
                        .full_digits
                        .bytes()
                        .all(|b| self.grid.is_code(b))
                {
                    let full_digits = best_lat.full_digits.clone();
                    let split_offsets = best_lat.split_offsets.clone();
                    let joint_cands: Vec<(JointNineKeyCandidate, bool)> = lattice
                        .into_iter()
                        .map(|r| (r.candidate, r.is_single_whole_word))
                        .collect();
                    let digits_before = self.digits.len();
                    let undo = self.take_glide_undo_page();
                    let result = self.push_glide_lattice_fast(
                        &full_digits,
                        split_offsets,
                        joint_cands,
                        trial,
                    );
                    if result.handled && self.active() {
                        self.glide_undo = Some(undo);
                        let (top_word, top_reading) = self
                            .candidates
                            .first()
                            .map(|c| (c.word.to_string(), c.canonical_pinyin.to_string()))
                            .unwrap_or_default();
                        self.active_glide_stroke = Some(ActiveNineKeyGlideStroke {
                            raw_centers: batch.raw_centers,
                            sample_points: batch.sample_points,
                            posture: batch.posture,
                            top_word,
                            top_reading,
                            digits_offset: digits_before.min(self.digits.len()),
                        });
                    }
                    return result;
                }
            }
        }

        let mut joint_prefix_replacement: Option<String> = None;
        let mut joint_stroke_digits: Option<String> = None;
        let mut next_prefix_alts: Vec<(String, String)> = Vec::new();
        let joint_candidates: Vec<(JointNineKeyCandidate, bool)> = if !had_composition {
            self.build_joint_candidates_for_batch(&batch, 32, true)
                .into_iter()
                .map(|c| (c, true))
                .collect()
        } else if let Some(prefix_r) = batch.context.full_prefix_reading.clone() {
            let prefix_w = batch.context.prefix_word.clone();
            let consec = self.build_joint_consecutive_candidates_for_batch(
                &batch,
                &prefix_r,
                prefix_w.as_deref(),
                16,
            );
            if let Some((_, _, stroke_d, repl_p)) = consec.first() {
                joint_stroke_digits = Some(stroke_d.clone());
                joint_prefix_replacement = repl_p.clone();
            }
            if self.locked.is_empty() && caret_at_end_before {
                let leader_reading = consec.first().map(|(c, _, _, _)| c.canonical_pinyin.as_str());
                // 第一遍优先保留跨笔整词（如 `周瑜 zhou'yu`、`周五 zhou'wu`），防止被拼词（如 `之后+与`）占满。
                for pass in 0..2 {
                    for (c, is_whole, _, _) in &consec {
                        if next_prefix_alts.len() >= 5 {
                            break;
                        }
                        if (pass == 0 && !*is_whole) || (pass == 1 && *is_whole) {
                            continue;
                        }
                        if Some(c.canonical_pinyin.as_str()) != leader_reading
                            && reading_matches_digits(&c.canonical_pinyin, &c.digits)
                            && !next_prefix_alts.iter().any(|(r, _)| r == &c.canonical_pinyin)
                        {
                            next_prefix_alts.push((c.canonical_pinyin.clone(), c.digits.clone()));
                        }
                    }
                }
            }
            consec
                .into_iter()
                .map(|(c, is_whole, _, _)| (c, is_whole))
                .collect()
        } else {
            Vec::new()
        };
        let scored = batch.scored;
        let english_hits = batch.english_hits;
        let weights = batch.weights;
        let max_weight = batch.max_weight;
        let context = batch.context;
        let raw_centers = batch.raw_centers;
        let sample_points = batch.sample_points;
        let posture = batch.posture;
        let table = syllable_table();

        // 中文九键空态（或紧接上一笔英文滑行）起滑开启中英混滑时：若英文相对中文具备清晰几何优势，由英文领跑首位（连滑英文自动加空格上屏上一词）。
        if !had_composition && self.locked.is_empty() && !english_hits.is_empty() {
            let best_cn_geom = joint_candidates.first().map(|(c, _)| c.geom_cost);
            if english_should_lead_mixed(
                &english_hits[0],
                best_cn_geom,
                !joint_candidates.is_empty(),
                bilingual,
            ) {
                return self.push_glide_english_fast(english_hits, &joint_candidates);
            }
        }

        let Some(best) = scored.first() else {
            return KeyResult::unhandled();
        };
        // 若上一笔停留在未确认英文滑行态、本笔转向中文，则先自然上屏上一英文词再以全新空态承接中文滑行，避免把英文数字串拼进中文。
        let auto_committed_prev_english = if prev_is_english_glide {
            let word = self.candidates.first().map(|c| c.word.to_string());
            self.clear_composition();
            word
        } else {
            None
        };
        let best_cn_geom_and_score = joint_candidates
            .first()
            .map(|(c, _)| (c.geom_cost, c.joint_score));
        let best_digits = joint_stroke_digits
            .or_else(|| joint_candidates.first().map(|(c, _)| c.digits.clone()))
            .unwrap_or_else(|| best.digits.clone());
        let best_score = best.score;
        let best_first_digit = best_digits.as_bytes().first().copied();

        // 收集同路径因重键折叠而落选的合法首音节拼音（如 `2→4` 选了 `24` 后附带 `cai`/`bai` -> `224`、`chi` -> `244`），
        // 写入 `glide_alt_spellings` 供「选拼音」栏直接展示并一键无损切换数字串。
        // 严禁把 `best_digits` 本身已能拼出的首音节（如 `9436` 已含 `zhen`/`zhe`）误绑定到更长的末键重键串
        // （如 `943666 zhen'mo` / `94366 zhe'mo`），否则点选 `zhen` 时会把 `9436` 篡改为 `zhen'mo`/`zhen'o`；
        // 仅允许在 `best_digits` 更长且 `alt.digits` 恰好等于该单音节编码时作为缩短回退（如 `94366 -> 9436`）。
        let grid = self.grid;
        let has_only_same_key_tail = |digits: &str, prefix_len: usize| -> bool {
            let bytes = digits.as_bytes();
            if prefix_len == 0 || bytes.len() <= prefix_len {
                return false;
            }
            let last_prefix = bytes[prefix_len - 1];
            bytes[prefix_len..].iter().all(|&b| b == last_prefix)
        };
        let can_register_alt_spelling = |reading: &str, alt_digits: &str| -> bool {
            let code = grid.encode(reading);
            if code.is_empty()
                || !alt_digits.starts_with(&code)
                || has_only_same_key_tail(alt_digits, code.len())
            {
                return false;
            }
            if best_digits.starts_with(&code) {
                alt_digits.len() < best_digits.len()
            } else {
                true
            }
        };
        let mut alt_spellings_scored: Vec<(String, String, f32)> = Vec::new();
        for alt in scored.iter() {
            if alt.digits == best_digits
                || alt.score > best_score + ALT_SPELLING_MARGIN
                || alt.digits.as_bytes().first().copied() != best_first_digit
            {
                continue;
            }
            if let Some(&first_syl_id) = alt.syllable_ids.first() {
                let syl = &table.syllables[usize::from(first_syl_id)];
                for (r_idx, &reading) in syl.readings.iter().enumerate() {
                    if !can_register_alt_spelling(reading, &alt.digits) {
                        continue;
                    }
                    let dict_bonus = weights
                        .get(reading)
                        .copied()
                        .filter(|&w| w > 0)
                        .map_or(0.35, |w| {
                            ((max_weight / w as f64).ln() as f32 * 0.12).clamp(0.0, 0.35)
                        });
                    let rank_cost = alt.score + r_idx as f32 * 0.14 + dict_bonus;
                    if let Some(existing) = alt_spellings_scored
                        .iter_mut()
                        .find(|(s, _, _)| s == reading)
                    {
                        if rank_cost < existing.2 {
                            existing.1 = alt.digits.clone();
                            existing.2 = rank_cost;
                        }
                    } else {
                        alt_spellings_scored
                            .push((reading.to_owned(), alt.digits.clone(), rank_cost));
                    }
                }
            } else if let Some((first_key, _, _)) = alt.top_full_keys.first() {
                if let Some(first_reading) = first_key.split('\'').next().filter(|s| !s.is_empty()) {
                    if !can_register_alt_spelling(first_reading, &alt.digits) {
                        continue;
                    }
                    let rank_cost = alt.score + 0.10;
                    if let Some(existing) = alt_spellings_scored
                        .iter_mut()
                        .find(|(s, _, _)| s == first_reading)
                    {
                        if rank_cost < existing.2 {
                            existing.1 = alt.digits.clone();
                            existing.2 = rank_cost;
                        }
                    } else {
                        alt_spellings_scored
                            .push((first_reading.to_owned(), alt.digits.clone(), rank_cost));
                    }
                }
            }
        }
        alt_spellings_scored.sort_by(|a, b| a.2.total_cmp(&b.2).then_with(|| a.0.cmp(&b.0)));
        alt_spellings_scored.truncate(ALT_SPELLING_LIMIT);
        let alt_spellings: Vec<(String, String)> = alt_spellings_scored
            .into_iter()
            .map(|(spelling, digits, _)| (spelling, digits))
            .collect();

        // 若跨笔联合整词通过上一笔备选数字串胜出（如首笔 `2→6` 落了 `26 按`，续滑 `6→3→4` 拼出 `226634 草莓`，
        // 或首笔 `9→4→2→6` 落了 `94226 一般`，续滑 `7→4→2→6→4` 拼出 `942674264 招商`），安全回溯替换未锁定的前缀数字串。
        if let Some(repl_prefix) = joint_prefix_replacement {
            if had_composition
                && caret_at_end_before
                && self.locked.is_empty()
                && !repl_prefix.is_empty()
                && repl_prefix.bytes().all(|b| self.grid.is_code(b))
            {
                self.digits = repl_prefix;
                self.splits.clear();
                self.caret = None;
            }
        }

        let digits_before = self.digits.len();
        let can_fast_commit = !joint_candidates.is_empty()
            && caret_at_end_before
            && self.locked.is_empty()
            && self.initial.is_none()
            && !self.single_character
            && !self.single_character_only
            && self.strokes.is_empty()
            && self.browse_spelling.is_none()
            && !self.english_only
            && self.pinyin
            && digits_before + best_digits.len() <= DIGIT_LIMIT;
        let result = if can_fast_commit {
            self.push_glide_digits_fast(&best_digits, alt_spellings, joint_candidates)
        } else {
            let res = self.push_glide_digits(&best_digits, alt_spellings);
            let full_inserted_at_end = caret_at_end_before
                && self.caret_position() == self.digits.len()
                && self.digits.len() == digits_before + best_digits.len();
            if res.handled && !self.candidates.is_empty() && full_inserted_at_end {
                demote_prefix_completions(&mut self.candidates, &mut self.contests, self.digits.len());
                if !joint_candidates.is_empty() {
                    let full_digits = SharedString::from(self.digits.as_str());
                    let keep_contests = self.contests.len() == self.candidates.len();
                    let mut pinned: Vec<(WordItem, u8)> = Vec::new();
                    let mut rest: Vec<(WordItem, u8)> = Vec::new();
                    for (idx, item) in self.candidates.drain(..).enumerate() {
                        let c = if keep_contests { self.contests[idx] } else { 0u8 };
                        if item.fixed_position > 0 {
                            pinned.push((item, c));
                        } else {
                            rest.push((item, c));
                        }
                    }
                    self.contests.clear();
                    let mut merged: Vec<(WordItem, u8)> =
                        Vec::with_capacity(pinned.len() + joint_candidates.len() + rest.len());
                    let mut seen: HashSet<String> = HashSet::with_capacity(32);
                    for (item, c) in pinned {
                        seen.insert(item.word.to_string());
                        merged.push((item, c));
                    }
                    for (cand, is_dict_word) in joint_candidates {
                        if !seen.insert(cand.word.clone()) {
                            continue;
                        }
                        let item = WordItem {
                            pinyin: full_digits.clone(),
                            canonical_pinyin: SharedString::from(cand.canonical_pinyin.as_str()),
                            word: SharedString::from(cand.word.as_str()),
                            weight: cand.weight,
                            source: if cand.is_oov_synthesized {
                                CandidateSource::NeuralKeyboard
                            } else if is_dict_word {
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
                        merged.push((item, 0));
                    }
                    for (item, c) in rest {
                        if seen.insert(item.word.to_string()) {
                            merged.push((item, c));
                        }
                    }
                    for (item, c) in merged {
                        self.candidates.push(item);
                        if keep_contests {
                            self.contests.push(c);
                        }
                    }
                    if had_composition && self.sentence_association.neural_keyboard {
                        let mut reranked = std::mem::take(&mut self.candidates);
                        self.rerank_sentences(&mut reranked);
                        self.candidates = reranked;
                        if keep_contests && self.contests.len() != self.candidates.len() {
                            self.contests.resize(self.candidates.len(), 0);
                        }
                    }
                } else if !had_composition
                    && (!self.rescoring_context.is_empty() || context.extra_context.is_some())
                {
                    let full_len = self.digits.len();
                    let options = self.dictionary_options();
                    let paths = &self.paths;
                    let rescoring_context = &self.rescoring_context;
                    let dictionary = self
                        .dictionary
                        .get_or_insert_with(|| open_dictionary(paths, options));
                    dictionary.set_rescoring_context(rescoring_context);
                    let extra_ctx = context.extra_context.as_deref();
                    rerank_same_digit_candidates_by_context(
                        &mut self.candidates,
                        &mut self.contests,
                        full_len,
                        |words| dictionary.context_log_bonuses(words, extra_ctx),
                    );
                }
                self.sync_reading_and_spellings_from_leader();
            }
            res
        };
        let full_inserted_at_end = caret_at_end_before
            && self.caret_position() == self.digits.len()
            && self.digits.len() == digits_before + best_digits.len();
        if full_inserted_at_end && self.locked.is_empty() && !next_prefix_alts.is_empty() {
            self.glide_prefix_alts = next_prefix_alts;
        }
        if result.handled && self.active() {
            if !had_composition && self.locked.is_empty() && !english_hits.is_empty() {
                if let Some((best_cn_geom, best_cn_score)) = best_cn_geom_and_score {
                    let secondary = select_secondary_mixed_english(
                        &english_hits,
                        best_cn_geom,
                        best_cn_score,
                        bilingual,
                    );
                    let insert_slot = if bilingual { 1 } else { 3 };
                    self.splice_secondary_mixed_english(&secondary, insert_slot);
                }
            }
            if !had_composition
                && caret_at_end_before
                && self.locked.is_empty()
                && !current_stroke_seg.options.is_empty()
            {
                self.glide_strokes = vec![current_stroke_seg];
                self.glide_undo = Some(Vec::new());
            }
            let (top_word, top_reading) = self
                .candidates
                .first()
                .map(|c| (c.word.to_string(), c.canonical_pinyin.to_string()))
                .unwrap_or_default();
            self.active_glide_stroke = Some(ActiveNineKeyGlideStroke {
                raw_centers,
                sample_points,
                posture,
                top_word,
                top_reading,
                digits_offset: digits_before,
            });
        }
        if result.handled {
            if let Some(prev_en) = auto_committed_prev_english {
                return KeyResult::committed(prev_en);
            }
        }
        result
    }

    /// 将解码出的九键数字串一次写入当前光标处；若已有组字且光标不在边界上，自动加 `'` 分隔音节。
    fn push_glide_digits(
        &mut self,
        digits: &str,
        alt_spellings: Vec<(String, String)>,
    ) -> KeyResult {
        if digits.is_empty() || !digits.bytes().all(|b| self.grid.is_code(b)) {
            return KeyResult::unhandled();
        }
        if self.digits.len() >= DIGIT_LIMIT {
            return KeyResult::handled()
                .with_diagnostic(Some(diagnostics::NINE_KEY_DIGIT_LIMIT.to_string()));
        }
        self.clear_glide_alt_spellings();
        self.browse_spelling = None;
        let mut caret = self.caret_position();
        self.unlock_from(caret);
        if caret == self.locked_length() {
            self.initial = None;
        }
        // 已有组字且光标前有数字时加音节分隔符，避免上一笔与本笔滑行粘成一个错音节。
        if self.active() && caret > 0 && !self.on_lock_boundary(caret) && !self.splits.contains(&caret) {
            let at = self.splits.partition_point(|&split| split < caret);
            self.splits.insert(at, caret);
        }
        let available = DIGIT_LIMIT - self.digits.len();
        let inserted = &digits[..digits.len().min(available)];
        let inserted_len = inserted.len();
        let inserted_at = caret;
        self.digits.insert_str(caret, inserted);
        for split in &mut self.splits {
            if *split > caret {
                *split += inserted_len;
            }
        }
        caret += inserted_len;
        // 仅当整段完整写入末尾时附挂同路径次优拼音选项，防止超长截断或插入中间时覆盖错位。
        if inserted_len == digits.len() && caret == self.digits.len() && !alt_spellings.is_empty() {
            self.glide_alt_offset = inserted_at;
            self.glide_alt_base_digits = inserted.to_owned();
            self.glide_alt_spellings = alt_spellings;
        }
        self.set_caret(caret);
        self.refresh();
        KeyResult::handled()
    }

    /// 滑行快路径提交：复用跨数字串联合重排出的真实词典候选，跳过点击态 24+ 路全切分与整句词网格重算（省去 40–60ms），
    /// 同时完整维护左栏「选拼音」、首音节部分选词备选、敏感词后置、固定位与顶部读音同步。
    fn push_glide_digits_fast(
        &mut self,
        digits: &str,
        alt_spellings: Vec<(String, String)>,
        joint_candidates: Vec<(JointNineKeyCandidate, bool)>,
    ) -> KeyResult {
        if digits.is_empty() || !digits.bytes().all(|b| self.grid.is_code(b)) {
            return KeyResult::unhandled();
        }
        self.clear_glide_alt_spellings();
        self.browse_spelling = None;
        let mut caret = self.caret_position();
        if self.active() && caret > 0 && !self.splits.contains(&caret) {
            let at = self.splits.partition_point(|&split| split < caret);
            self.splits.insert(at, caret);
        }
        let inserted_at = caret;
        self.digits.insert_str(caret, digits);
        caret += digits.len();
        if caret == self.digits.len() && !alt_spellings.is_empty() {
            self.glide_alt_offset = inserted_at;
            self.glide_alt_base_digits = digits.to_owned();
            self.glide_alt_spellings = alt_spellings;
        }
        self.set_caret(caret);

        // 1) 微秒级计算左栏「选拼音」列表（与 `refresh()` 保持完全一致，含同路径重键备选）。
        let grid = self.grid;
        let spelling_table = grid.spelling_table();
        let prior = self
            .prior
            .get_or_insert_with(|| super::SyllablePrior::shipped(spelling_table));
        spelling_table.spellings_for_into(
            &self.digits,
            0,
            self.splits.first().copied(),
            prior,
            &mut self.spellings,
            &mut self.spelling_match_indices,
        );
        if !self.glide_alt_spellings.is_empty()
            && self.glide_alt_offset == 0
            && self.digits == self.glide_alt_base_digits
        {
            for (spelling, _) in &self.glide_alt_spellings {
                if !self.spellings.iter().any(|s| s == spelling) {
                    self.spellings.push(spelling.clone());
                }
            }
        }

        // 2) 直接装配跨数字串联合重排候选，并附带首音节单字以支持用户部分选首字。
        let full_digits = SharedString::from(self.digits.as_str());
        let mut candidates: Vec<WordItem> = Vec::with_capacity(joint_candidates.len() + 8);
        let mut seen: HashSet<String> = HashSet::with_capacity(joint_candidates.len() + 8);
        for (cand, is_dict_word) in joint_candidates {
            if !seen.insert(cand.word.clone()) {
                continue;
            }
            candidates.push(WordItem {
                pinyin: full_digits.clone(),
                canonical_pinyin: SharedString::from(cand.canonical_pinyin.as_str()),
                word: SharedString::from(cand.word.as_str()),
                weight: cand.weight,
                source: if cand.is_oov_synthesized {
                    CandidateSource::NeuralKeyboard
                } else if is_dict_word {
                    CandidateSource::Database
                } else {
                    CandidateSource::Generated
                },
                scheme: SchemeType::Quanpin,
                fixed_position: 0,
                fuzzy: cand.fuzzy,
                corrected_from: SharedString::default(),
                sentence_association: false,
                sentence_words: Vec::new(),
                touch_supported: false,
                confident_correction: false,
            });
        }
        // 附带首位候选的首音节单字，支持部分选词（例如滑出「你好」后仍可只选首字「你」）。
        if let Some(first_syl) = candidates
            .first()
            .and_then(|c| c.canonical_pinyin.split('\'').next())
            .filter(|s| !s.is_empty())
            .map(str::to_owned)
        {
            let first_len = grid.syllable_code_len(&first_syl);
            if first_len > 0 && first_len < self.digits.len() {
                let prefix_digits = SharedString::from(&self.digits[..first_len]);
                let options = self.dictionary_options();
                let paths = &self.paths;
                let dictionary = self
                    .dictionary
                    .get_or_insert_with(|| open_dictionary(paths, options));
                let rows = dictionary.exact_rows_for_keys(&[first_syl.clone()], 6);
                if let Some(list) = rows.get(&first_syl) {
                    for row in list {
                        if seen.insert(row.value.clone()) {
                            candidates.push(WordItem {
                                pinyin: prefix_digits.clone(),
                                canonical_pinyin: SharedString::from(row.key.as_str()),
                                word: SharedString::from(row.value.as_str()),
                                weight: row.weight,
                                source: CandidateSource::Database,
                                scheme: SchemeType::Quanpin,
                                fixed_position: 0,
                                fuzzy: false,
                                corrected_from: SharedString::default(),
                                sentence_association: false,
                                sentence_words: Vec::new(),
                                touch_supported: false,
                                confident_correction: false,
                            });
                        }
                    }
                }
            }
        }

        // 3) 完整应用敏感词后置与用户固定位规则，保持与点击态一致。
        let vulgar = self.offensive_words();
        crate::offensive_placement::keep_off_first_page(
            &mut candidates,
            self.first_page_rows.get(),
            |item| crate::offensive_placement::grid_demotion(item, &vulgar),
        );
        if self.rescoring_context.trim().is_empty() {
            let journal = self.paths.user(crate::assets::USER_JOURNAL);
            let position_context = format!("nine-key:{}:", self.digits);
            crate::user_dictionary::positions::apply_fixed_positions(
                &journal,
                &position_context,
                &mut candidates,
                false,
                None,
                false,
            );
        }
        crate::offensive_placement::evict_after_positions(
            &mut candidates,
            self.first_page_rows.get(),
            |item| crate::offensive_placement::grid_demotion(item, &vulgar),
        );

        if self.mixed_candidates_enabled && matches!(self.grid, KeyGrid::NineKey) {
            crate::mixed_cn_en::insert_for_nine_key(&self.digits, &mut candidates);
        }
        self.candidates = candidates;
        self.contests.clear();
        self.completions_discounted = false;
        self.sentence_seeds.clear();
        if let Some(leader_py) = self
            .candidates
            .first()
            .map(|c| c.canonical_pinyin.to_string())
            .filter(|s| !s.is_empty())
        {
            self.sentence_seeds.push(leader_py);
        }
        self.append_key_choices(0);
        self.sync_reading_and_spellings_from_leader();
        KeyResult::handled()
    }

    /// 多笔词网格快路径提交：用词网格回溯后的完整 `full_digits` 与笔段切分整体覆盖未锁定数字串，
    /// 保留连续滑行笔段队列 `next_strokes`，同时完整维护左栏「选拼音」、首音节部分选词、固定位与敏感词后置。
    fn push_glide_lattice_fast(
        &mut self,
        full_digits: &str,
        split_offsets: Vec<usize>,
        joint_candidates: Vec<(JointNineKeyCandidate, bool)>,
        next_strokes: Vec<GlideStrokeSegment>,
    ) -> KeyResult {
        if full_digits.is_empty() || !full_digits.bytes().all(|b| self.grid.is_code(b)) {
            return KeyResult::unhandled();
        }
        self.clear_glide_alt_spellings();
        self.browse_spelling = None;
        self.digits.clear();
        self.digits.push_str(full_digits);
        self.splits = split_offsets
            .into_iter()
            .filter(|&s| s > 0 && s < self.digits.len())
            .collect();
        self.splits.sort_unstable();
        self.splits.dedup();
        self.set_caret(self.digits.len());
        self.glide_strokes = next_strokes;

        let grid = self.grid;
        let spelling_table = grid.spelling_table();
        let prior = self
            .prior
            .get_or_insert_with(|| super::SyllablePrior::shipped(spelling_table));
        spelling_table.spellings_for_into(
            &self.digits,
            0,
            self.splits.first().copied(),
            prior,
            &mut self.spellings,
            &mut self.spelling_match_indices,
        );
        // 连续滑行后仍为首笔保留跨数字串重键备选拼音（如首笔落成 `yi'ban(94226)` 时保留 `zhao`/`xiao` -> `9426 + 后续笔段`），
        // 让用户在左侧/顶部「选拼音」栏一键改选首笔读音而不丢弃已滑完的后半句。
        if let Some(first_seg) = self.glide_strokes.first() {
            let first_split = self.splits.first().copied().unwrap_or(self.digits.len());
            let first_seg_digits = &self.digits[..first_split];
            let rest_digits = &self.digits[first_split..];
            let first_digit = first_seg_digits.as_bytes().first().copied();
            let mut alt_spellings: Vec<(String, String)> = Vec::new();
            for opt in &first_seg.options {
                if alt_spellings.len() >= ALT_SPELLING_LIMIT {
                    break;
                }
                if opt.digits == first_seg_digits
                    || opt.digits.as_bytes().first().copied() != first_digit
                    || opt.digits.len() + rest_digits.len() > DIGIT_LIMIT
                {
                    continue;
                }
                let Some(first_reading) = opt.reading.split('\'').next().filter(|s| !s.is_empty())
                else {
                    continue;
                };
                let first_code = grid.encode(first_reading);
                let tail_only_same_key = !first_code.is_empty()
                    && opt.digits.len() > first_code.len()
                    && opt.digits.as_bytes()[first_code.len()..]
                        .iter()
                        .all(|&b| b == first_code.as_bytes()[first_code.len() - 1]);
                if first_code.is_empty() || !opt.digits.starts_with(&first_code) || tail_only_same_key
                {
                    continue;
                }
                if self.spellings.iter().any(|s| s == first_reading)
                    || alt_spellings.iter().any(|(s, _)| s == first_reading)
                {
                    continue;
                }
                let mut replacement =
                    String::with_capacity(opt.digits.len() + rest_digits.len());
                replacement.push_str(&opt.digits);
                replacement.push_str(rest_digits);
                alt_spellings.push((first_reading.to_owned(), replacement));
            }
            if !alt_spellings.is_empty() {
                for (spelling, _) in &alt_spellings {
                    self.spellings.push(spelling.clone());
                }
                self.glide_alt_offset = 0;
                self.glide_alt_base_digits.clear();
                self.glide_alt_base_digits.push_str(&self.digits);
                self.glide_alt_spellings = alt_spellings;
            }
        }

        let full_digits_shared = SharedString::from(self.digits.as_str());
        let mut candidates: Vec<WordItem> = Vec::with_capacity(joint_candidates.len() + 8);
        let mut seen: HashSet<String> = HashSet::with_capacity(joint_candidates.len() + 8);
        for (cand, is_dict_word) in joint_candidates {
            if !seen.insert(cand.word.clone()) {
                continue;
            }
            candidates.push(WordItem {
                pinyin: full_digits_shared.clone(),
                canonical_pinyin: SharedString::from(cand.canonical_pinyin.as_str()),
                word: SharedString::from(cand.word.as_str()),
                weight: cand.weight,
                source: if cand.is_oov_synthesized {
                    CandidateSource::NeuralKeyboard
                } else if is_dict_word {
                    CandidateSource::Database
                } else {
                    CandidateSource::Generated
                },
                scheme: SchemeType::Quanpin,
                fixed_position: 0,
                fuzzy: cand.fuzzy,
                corrected_from: SharedString::default(),
                sentence_association: false,
                sentence_words: Vec::new(),
                touch_supported: false,
                confident_correction: false,
            });
        }
        if let Some(first_syl) = candidates
            .first()
            .and_then(|c| c.canonical_pinyin.split('\'').next())
            .filter(|s| !s.is_empty())
            .map(str::to_owned)
        {
            let first_len = grid.syllable_code_len(&first_syl);
            if first_len > 0 && first_len < self.digits.len() {
                let prefix_digits = SharedString::from(&self.digits[..first_len]);
                let options = self.dictionary_options();
                let paths = &self.paths;
                let dictionary = self
                    .dictionary
                    .get_or_insert_with(|| open_dictionary(paths, options));
                let rows = dictionary.exact_rows_for_keys(&[first_syl.clone()], 6);
                if let Some(list) = rows.get(&first_syl) {
                    for row in list {
                        if seen.insert(row.value.clone()) {
                            candidates.push(WordItem {
                                pinyin: prefix_digits.clone(),
                                canonical_pinyin: SharedString::from(row.key.as_str()),
                                word: SharedString::from(row.value.as_str()),
                                weight: row.weight,
                                source: CandidateSource::Database,
                                scheme: SchemeType::Quanpin,
                                fixed_position: 0,
                                fuzzy: false,
                                corrected_from: SharedString::default(),
                                sentence_association: false,
                                sentence_words: Vec::new(),
                                touch_supported: false,
                                confident_correction: false,
                            });
                        }
                    }
                }
            }
        }

        let vulgar = self.offensive_words();
        crate::offensive_placement::keep_off_first_page(
            &mut candidates,
            self.first_page_rows.get(),
            |item| crate::offensive_placement::grid_demotion(item, &vulgar),
        );
        if self.rescoring_context.trim().is_empty() {
            let journal = self.paths.user(crate::assets::USER_JOURNAL);
            let position_context = format!("nine-key:{}:", self.digits);
            crate::user_dictionary::positions::apply_fixed_positions(
                &journal,
                &position_context,
                &mut candidates,
                false,
                None,
                false,
            );
        }
        crate::offensive_placement::evict_after_positions(
            &mut candidates,
            self.first_page_rows.get(),
            |item| crate::offensive_placement::grid_demotion(item, &vulgar),
        );
        if self.mixed_candidates_enabled && matches!(self.grid, KeyGrid::NineKey) {
            crate::mixed_cn_en::insert_for_nine_key(&self.digits, &mut candidates);
        }

        self.candidates = candidates;
        self.contests.clear();
        self.completions_discounted = false;
        self.sentence_seeds.clear();
        if let Some(leader_py) = self
            .candidates
            .first()
            .map(|c| c.canonical_pinyin.to_string())
            .filter(|s| !s.is_empty())
        {
            self.sentence_seeds.push(leader_py);
        }
        self.append_key_choices(0);
        self.sync_reading_and_spellings_from_leader();
        KeyResult::handled()
    }
}

#[cfg(test)]
pub(super) mod tests {
    use super::*;
    use crate::paths::RuntimePaths;
    use crate::types::{
        EnglishInputOptions, FrequencyAdjustmentOptions, FuzzyPinyinOptions,
    };
    use rusqlite::Connection;
    use std::path::PathBuf;
    use std::time::{SystemTime, UNIX_EPOCH};

    pub(in crate::nine_key) fn nine_key_keyboard() -> GlideKeyboard {
        // 标准 3×3 九宫格坐标（键宽 80pt，键高 49pt，间隙 6/7pt）：
        // Row 0: [1]  [2:ABC]  [3:DEF]
        // Row 1: [4:GHI] [5:JKL] [6:MNO]
        // Row 2: [7:PQRS] [8:TUV] [9:WXYZ]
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
            posture: crate::pinyin::glide::GlidePosture::Portrait,
        }
    }

    pub(in crate::nine_key) fn stroke_digits(keyboard: &GlideKeyboard, path: &str) -> Vec<GlidePoint> {
        let mut points = Vec::new();
        let mut time_ms = 0u32;
        let coords: Vec<(f32, f32)> = path
            .bytes()
            .map(|d| keyboard.centers[DIGIT_REP_INDICES[usize::from(d - b'2')]])
            .collect();
        for (seg_idx, pair) in coords.windows(2).enumerate() {
            let steps = 8usize;
            for step in 0..=steps {
                if seg_idx > 0 && step == 0 {
                    continue;
                }
                let t = step as f32 / steps as f32;
                points.push(GlidePoint {
                    x: pair[0].0 + (pair[1].0 - pair[0].0) * t,
                    y: pair[0].1 + (pair[1].1 - pair[0].1) * t,
                    time_ms: Some(time_ms),
                });
                time_ms += 18;
            }
        }
        points
    }

    pub(in crate::nine_key) struct TempNineKey {
        pub(in crate::nine_key) dir: PathBuf,
        pub(in crate::nine_key) session: NineKeySession,
    }

    impl Drop for TempNineKey {
        fn drop(&mut self) {
            let _ = std::fs::remove_dir_all(&self.dir);
        }
    }

    pub(in crate::nine_key) fn test_session(sql: &str) -> TempNineKey {
        use std::sync::atomic::{AtomicU64, Ordering};
        static NEXT_ID: AtomicU64 = AtomicU64::new(0);
        let seq = NEXT_ID.fetch_add(1, Ordering::Relaxed);
        let nanos = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let dir = std::env::temp_dir().join(format!(
            "msime-nk-glide-{}-{nanos}-{seq}",
            std::process::id()
        ));
        std::fs::create_dir_all(&dir).unwrap();
        let db_path = dir.join("msime-pinyin.db");
        let conn = Connection::open(&db_path).unwrap();
        conn.execute_batch(sql).unwrap();
        drop(conn);
        let paths = RuntimePaths {
            resources: dir.clone(),
            user_data: dir.clone(),
            cache: dir.clone(),
            dictionaries: dir.clone(),
        };
        let session = NineKeySession::new(
            &paths,
            false,
            FrequencyAdjustmentOptions::default(),
            FuzzyPinyinOptions::default(),
            EnglishInputOptions::default(),
            true,
            false,
        );
        TempNineKey { dir, session }
    }

    #[test]
    fn nine_key_glide_decodes_nihao_with_boundary_repeat() {
        let mut harness = test_session(
            "CREATE TABLE tbl_1_n(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_1_n VALUES('ni','n','你',80000);\
             CREATE TABLE tbl_1_h(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_1_h VALUES('hao','h','好',90000);\
             CREATE TABLE tbl_2_n(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_2_n VALUES('ni''hao','nh','你好',500000);\
             CREATE TABLE tbl_2_m(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_2_m VALUES('mi''an','ma','密案',100);",
        );
        let kb = nine_key_keyboard();
        // 滑 6→4→2→6（不在 4 上停顿），应自动补齐边界同键连字得到 64426 → 你好。
        let res = harness.session.glide(&kb, &stroke_digits(&kb, "6426"));
        assert!(res.handled);
        let snap = harness.session.snapshot();
        assert_eq!(snap.editing_text, "64426");
        assert_eq!(snap.candidates.first().map(|c| c.word.as_str()), Some("你好"));
    }

    #[test]
    fn nine_key_glide_decodes_women_and_shi_and_zhongguo() {
        let mut harness = test_session(
            "CREATE TABLE tbl_1_s(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_1_s VALUES('shi','s','是',900000),('si','s','四',50000);\
             CREATE TABLE tbl_1_w(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_1_w VALUES('wo','w','我',500000);\
             CREATE TABLE tbl_1_m(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_1_m VALUES('men','m','们',300000);\
             CREATE TABLE tbl_2_w(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_2_w VALUES('wo''men','wm','我们',800000);\
             CREATE TABLE tbl_1_z(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_1_z VALUES('zhong','z','中',400000);\
             CREATE TABLE tbl_1_g(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_1_g VALUES('guo','g','国',400000);\
             CREATE TABLE tbl_2_z(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_2_z VALUES('zhong''guo','zg','中国',900000);",
        );
        let kb = nine_key_keyboard();

        // 我们：9→6→3→6 -> 96636
        assert!(harness.session.glide(&kb, &stroke_digits(&kb, "9636")).handled);
        assert_eq!(harness.session.snapshot().editing_text, "96636");
        assert_eq!(
            harness.session.snapshot().candidates.first().map(|c| c.word.as_str()),
            Some("我们")
        );
        harness.session.command(crate::types::Command::Cancel);

        // 是：7→4 -> 744
        assert!(harness.session.glide(&kb, &stroke_digits(&kb, "74")).handled);
        assert_eq!(harness.session.snapshot().editing_text, "744");
        assert_eq!(
            harness.session.snapshot().candidates.first().map(|c| c.word.as_str()),
            Some("是")
        );
        harness.session.command(crate::types::Command::Cancel);

        // 中国：9→4→6→4→8→6 -> 94664486
        assert!(harness.session.glide(&kb, &stroke_digits(&kb, "946486")).handled);
        assert_eq!(harness.session.snapshot().editing_text, "94664486");
        assert_eq!(
            harness.session.snapshot().candidates.first().map(|c| c.word.as_str()),
            Some("中国")
        );
    }

    #[test]
    fn consecutive_nine_key_glides_insert_syllable_separator() {
        let mut harness = test_session(
            "CREATE TABLE tbl_1_n(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_1_n VALUES('ni','n','你',80000);\
             CREATE TABLE tbl_1_h(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_1_h VALUES('hao','h','好',90000);\
             CREATE TABLE tbl_2_n(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_2_n VALUES('ni''hao','nh','你好',500000);",
        );
        let kb = nine_key_keyboard();
        assert!(harness.session.glide(&kb, &stroke_digits(&kb, "64")).handled);
        assert!(harness.session.glide(&kb, &stroke_digits(&kb, "426")).handled);
        let snap = harness.session.snapshot();
        assert_eq!(snap.editing_text, "64426");
        assert_eq!(snap.candidates.first().map(|c| c.word.as_str()), Some("你好"));
    }

    #[test]
    fn nine_key_glide_scores_compositional_phrases_without_monolithic_entry() {
        // 词库仅含单字 `wo`（我）与 `qu`（去），无整词 `wo'qu`；滑 `9→6→7→8` 应通过组合词分段 DP 正确解出 `9678`。
        let mut harness = test_session(
            "CREATE TABLE tbl_1_w(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_1_w VALUES('wo','w','我',600000);\
             CREATE TABLE tbl_1_q(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_1_q VALUES('qu','q','去',450000);",
        );
        let kb = nine_key_keyboard();
        assert!(harness.session.glide(&kb, &stroke_digits(&kb, "9678")).handled);
        assert_eq!(harness.session.snapshot().editing_text, "9678");
    }

    #[test]
    fn nine_key_glide_merges_secondary_same_path_candidates_and_commits_cleanly() {
        // 同路径 `6→4→2→6` 同时对应 `64426`（你好）和 `6426`（年/面）：首位为「你好」，次优读音的「年」「面」应合并进前排，点选后完整消费整串数字。
        let mut harness = test_session(
            "CREATE TABLE tbl_1_n(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_1_n VALUES('ni','n','你',80000),('nian','n','年',420000);\
             CREATE TABLE tbl_1_m(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_1_m VALUES('mian','m','面',380000);\
             CREATE TABLE tbl_1_h(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_1_h VALUES('hao','h','好',90000);\
             CREATE TABLE tbl_2_n(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_2_n VALUES('ni''hao','nh','你好',500000);",
        );
        let kb = nine_key_keyboard();
        assert!(harness.session.glide(&kb, &stroke_digits(&kb, "6426")).handled);
        let snap = harness.session.snapshot();
        assert_eq!(snap.editing_text, "64426");
        assert_eq!(snap.candidates.first().map(|c| c.word.as_str()), Some("你好"));
        let nian_pos = snap
            .candidates
            .iter()
            .position(|c| c.word.as_str() == "年")
            .expect("同路径次优读音候选「年」应并入候选栏");
        assert!(nian_pos <= 3, "次优候选应在前排，实际位置 {nian_pos}");
        let commit = harness.session.select(nian_pos);
        assert_eq!(commit.commit.as_deref(), Some("年"));
        assert!(!harness.session.active(), "选完次优读音候选后应消费整段滑行组字");
    }

    #[test]
    fn nine_key_glide_decodes_common_multi_syllable_phrases_with_long_syllables() {
        // 覆盖含长音节（shen/shang/guan）、边界同键、音节内重键与 3–4 字连滑的高频日常词，校验分桶剪枝与 6 读音表不会漏词。
        let mut harness = test_session(
            "CREATE TABLE tbl_1_s(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_1_s VALUES('shen','s','什',200000),('shi','s','是',900000),('si','s','四',100000),('shang','s','上',600000);\
             CREATE TABLE tbl_1_m(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_1_m VALUES('me','m','么',300000),('mei','m','没',500000);\
             CREATE TABLE tbl_1_z(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_1_z VALUES('zen','z','怎',150000),('zhi','z','知',400000),('zao','z','早',300000);\
             CREATE TABLE tbl_1_d(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_1_d VALUES('dao','d','道',400000),('de','d','的',1200000);\
             CREATE TABLE tbl_1_g(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_1_g VALUES('guan','g','关',300000);\
             CREATE TABLE tbl_1_x(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_1_x VALUES('xi','x','系',300000);\
             CREATE TABLE tbl_1_h(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_1_h VALUES('hou','h','候',200000),('hao','h','好',700000);\
             CREATE TABLE tbl_1_b(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_1_b VALUES('bu','b','不',800000);\
             CREATE TABLE tbl_1_y(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_1_y VALUES('yi','y','意',400000);\
             CREATE TABLE tbl_1_w(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_1_w VALUES('wo','w','我',900000);\
             CREATE TABLE tbl_2_s(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_2_s VALUES('shen''me','sm','什么',900000),('shi''hou','sh','时候',700000),('shi''de','sd','是的',500000);\
             CREATE TABLE tbl_2_z(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_2_z VALUES('zen''me','zm','怎么',850000),('zhi''dao','zd','知道',800000);\
             CREATE TABLE tbl_2_w(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_2_w VALUES('wo''de','wd','我的',800000);\
             CREATE TABLE tbl_3_m(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_3_m VALUES('mei''guan''xi','mgx','没关系',700000);\
             CREATE TABLE tbl_3_z(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_3_z VALUES('zao''shang''hao','zsh','早上好',600000);\
             CREATE TABLE tbl_4_s(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_4_s VALUES('shen''me''shi''hou','smsh','什么时候',750000);\
             CREATE TABLE tbl_4_b(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_4_b VALUES('bu''hao''yi''si','bhys','不好意思',750000);",
        );
        let kb = nine_key_keyboard();
        let cases = [
            ("74363", "743663", "什么"),
            ("9363", "93663", "怎么"),
            ("94326", "944326", "知道"),
            ("963", "9633", "我的"),
            ("743", "74433", "是的"),
            ("63482694", "634482694", "没关系"),
            ("9267426426", "92674264426", "早上好"),
            ("743637468", "743663744468", "什么时候"),
            ("284269474", "284269474", "不好意思"),
        ];
        for (path, expected_digits, expected_word) in cases {
            assert!(
                harness.session.glide(&kb, &stroke_digits(&kb, path)).handled,
                "path {path} ({expected_word}) should be handled"
            );
            let snap = harness.session.snapshot();
            assert_eq!(
                snap.editing_text, expected_digits,
                "path {path} ({expected_word}) digits mismatch"
            );
            assert_eq!(
                snap.candidates.first().map(|c| c.word.as_str()),
                Some(expected_word),
                "path {path} ({expected_word}) top candidate mismatch"
            );
            harness.session.command(crate::types::Command::Cancel);
        }
    }

    #[test]
    fn nine_key_glide_tolerates_noisy_off_center_strokes_and_end_key_rest() {
        // 模拟真机拇指偏心（±0.28 键宽）与抬手前在末键多停顿 240ms 的抖动团：仍应稳定解出「你好」「我们」，不因末键停顿误出多余音节。
        let mut harness = test_session(
            "CREATE TABLE tbl_1_n(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_1_n VALUES('ni','n','你',80000);\
             CREATE TABLE tbl_1_h(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_1_h VALUES('hao','h','好',90000);\
             CREATE TABLE tbl_2_n(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_2_n VALUES('ni''hao','nh','你好',500000);\
             CREATE TABLE tbl_1_w(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_1_w VALUES('wo','w','我',500000);\
             CREATE TABLE tbl_1_m(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_1_m VALUES('men','m','们',300000);\
             CREATE TABLE tbl_2_w(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_2_w VALUES('wo''men','wm','我们',800000);",
        );
        let kb = nine_key_keyboard();
        let mut noisy_nihao = stroke_digits(&kb, "6426");
        for (idx, p) in noisy_nihao.iter_mut().enumerate() {
            let phase = (idx as f32) * 0.9;
            p.x += phase.sin() * (kb.key_width * 0.22);
            p.y += phase.cos() * (kb.key_height * 0.20);
        }
        // 末键原地晃动 240ms 模拟思考后抬手。
        if let Some(&last) = noisy_nihao.last() {
            let mut t = last.time_ms.unwrap_or(0);
            for k in 1..=8 {
                t += 30;
                noisy_nihao.push(GlidePoint {
                    x: last.x + if k % 2 == 0 { 4.0 } else { -4.0 },
                    y: last.y + if k % 2 == 0 { -3.0 } else { 3.0 },
                    time_ms: Some(t),
                });
            }
        }
        assert!(harness.session.glide(&kb, &noisy_nihao).handled);
        assert_eq!(harness.session.snapshot().editing_text, "64426");
        assert_eq!(
            harness.session.snapshot().candidates.first().map(|c| c.word.as_str()),
            Some("你好")
        );
    }

    #[test]
    fn nine_key_glide_24_exposes_cai_bai_chi_in_spellings_and_switches_losslessly() {
        // 真机词库权重分布下，直线滑 `2→4` 会优先落入 `24`（比/次/哎），但同路径的 `224`（cai/bai）与 `244`（chi）
        // 必须同时把高频字并入候选栏，并把 `cai`/`bai`/`chi` 放进「选拼音」栏且支持无损换选与退格还原。
        let mut harness = test_session(
            "CREATE TABLE tbl_1_a(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_1_a VALUES('ai','a','爱',804364);\
             CREATE TABLE tbl_1_b(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_1_b VALUES('bi','b','比',4971047),('bai','b','白',323389),('bai','b','百',220532);\
             CREATE TABLE tbl_1_c(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_1_c VALUES('ci','c','次',1222933),('cai','c','才',2732902),('cai','c','菜',341616),('cai','c','猜',60000),('cai','c','彩',50000),('chi','c','吃',1402977),('chi','c','持',175372);",
        );
        let kb = nine_key_keyboard();
        assert!(harness.session.glide(&kb, &stroke_digits(&kb, "24")).handled);

        let snap = harness.session.snapshot();
        assert_eq!(snap.editing_text, "24");
        // 候选栏前排同时包含 `cai`（才）、`chi`（吃）与 `bai`（白）。
        let words: Vec<&str> = snap.candidates.iter().map(|c| c.word.as_str()).collect();
        assert!(words.contains(&"才"), "2→4 候选栏应并入才: {words:?}");
        assert!(words.contains(&"吃"), "2→4 候选栏应并入吃: {words:?}");
        assert!(words.contains(&"白"), "2→4 候选栏应并入白: {words:?}");
        // 「选拼音」栏包含 cai / bai / chi，且排在字母筛选 A/B/C 与数字 2 之前。
        assert!(snap.nine_key_spellings.contains(&"cai".to_owned()), "{:?}", snap.nine_key_spellings);
        assert!(snap.nine_key_spellings.contains(&"bai".to_owned()), "{:?}", snap.nine_key_spellings);
        assert!(snap.nine_key_spellings.contains(&"chi".to_owned()), "{:?}", snap.nine_key_spellings);
        let cai_pos = snap.nine_key_spellings.iter().position(|s| s == "cai").unwrap();
        let letter_c_pos = snap.nine_key_spellings.iter().position(|s| s == "C").unwrap();
        assert!(cai_pos < letter_c_pos, "cai 应排在首字母 C 之前: {:?}", snap.nine_key_spellings);

        // 先按首字母 C 筛选：应同时留住 ci / cai / chi，而不是只剩 ci。
        assert!(harness.session.choose_spelling(letter_c_pos).handled);
        let filtered = harness.session.snapshot();
        assert!(filtered.nine_key_spellings.contains(&"ci".to_owned()), "{:?}", filtered.nine_key_spellings);
        assert!(filtered.nine_key_spellings.contains(&"cai".to_owned()), "{:?}", filtered.nine_key_spellings);
        assert!(filtered.nine_key_spellings.contains(&"chi".to_owned()), "{:?}", filtered.nine_key_spellings);
        assert!(!filtered.nine_key_spellings.contains(&"bi".to_owned()), "{:?}", filtered.nine_key_spellings);

        // 在选拼音栏点选 `cai`：数字串无损切换为 `224`，读音切为 `cai`，所有 `cai` 候选字（包括较靠后的 猜/彩）全部出现。
        let filtered_cai_pos = filtered.nine_key_spellings.iter().position(|s| s == "cai").unwrap();
        assert!(harness.session.choose_spelling(filtered_cai_pos).handled);
        let cai_snap = harness.session.snapshot();
        assert_eq!(cai_snap.editing_text, "224");
        assert_eq!(cai_snap.nine_key_reading, "cai");
        let cai_words: Vec<&str> = cai_snap.candidates.iter().map(|c| c.word.as_str()).collect();
        assert!(cai_words.contains(&"才") && cai_words.contains(&"猜") && cai_words.contains(&"彩"), "{cai_words:?}");

        // 全部锁定时仍可在选拼音栏无损换选为 `chi`（244）或换回 `ci`（24），退格也能还原 `24`。
        let chi_pos = cai_snap.nine_key_spellings.iter().position(|s| s == "chi").unwrap();
        assert!(harness.session.choose_spelling(chi_pos).handled);
        let chi_snap = harness.session.snapshot();
        assert_eq!(chi_snap.editing_text, "244");
        assert_eq!(chi_snap.nine_key_reading, "chi");
        assert_eq!(chi_snap.candidates.first().map(|c| c.word.as_str()), Some("吃"));

        let ci_pos = chi_snap.nine_key_spellings.iter().position(|s| s == "ci").unwrap();
        assert!(harness.session.choose_spelling(ci_pos).handled);
        let ci_snap = harness.session.snapshot();
        assert_eq!(ci_snap.editing_text, "24");
        assert_eq!(ci_snap.nine_key_reading, "ci");
        assert_eq!(ci_snap.candidates.first().map(|c| c.word.as_str()), Some("次"));

        assert!(harness.session.command(crate::types::Command::Backspace).handled);
        let undone = harness.session.snapshot();
        assert_eq!(undone.editing_text, "24");
        assert!(undone.nine_key_spellings.contains(&"cai".to_owned()), "{:?}", undone.nine_key_spellings);
    }

    #[test]
    fn nine_key_glide_start_loop_on_2_prioritizes_cai_224() {
        // 在起手键 2 上小幅回环再滑向 4（刻意表示 224），直接首选 `cai`（才）。
        let mut harness = test_session(
            "CREATE TABLE tbl_1_b(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_1_b VALUES('bi','b','比',4971047),('bai','b','白',323389);\
             CREATE TABLE tbl_1_c(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_1_c VALUES('ci','c','次',1222933),('cai','c','才',2732902),('cai','c','菜',341616);",
        );
        let kb = nine_key_keyboard();
        let (x2, y2) = kb.centers[DIGIT_REP_INDICES[0]];
        let (x4, y4) = kb.centers[DIGIT_REP_INDICES[2]];
        let mut pts = vec![
            GlidePoint { x: x2, y: y2, time_ms: Some(0) },
            GlidePoint { x: x2 + kb.key_width * 0.25, y: y2, time_ms: Some(18) },
            GlidePoint { x: x2, y: y2 + kb.key_height * 0.25, time_ms: Some(36) },
            GlidePoint { x: x2 - kb.key_width * 0.22, y: y2, time_ms: Some(54) },
            GlidePoint { x: x2, y: y2, time_ms: Some(72) },
        ];
        let mut t = 90u32;
        for step in 1..=8 {
            let frac = step as f32 / 8.0;
            pts.push(GlidePoint {
                x: x2 + (x4 - x2) * frac,
                y: y2 + (y4 - y2) * frac,
                time_ms: Some(t),
            });
            t += 18;
        }
        assert!(harness.session.glide(&kb, &pts).handled);
        let snap = harness.session.snapshot();
        assert_eq!(snap.editing_text, "224");
        assert_eq!(snap.candidates.first().map(|c| c.word.as_str()), Some("才"));
    }

    #[test]
    fn nine_key_glide_74_and_26_expose_alt_spellings() {
        let mut harness = test_session(
            "CREATE TABLE tbl_1_s(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_1_s VALUES('shi','s','是',53237347),('si','s','四',669216);\
             CREATE TABLE tbl_1_q(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_1_q VALUES('qi','q','起',900000);\
             CREATE TABLE tbl_1_a(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_1_a VALUES('an','a','按',1183359);\
             CREATE TABLE tbl_1_b(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_1_b VALUES('ban','b','办',907683),('bao','b','包',405314);\
             CREATE TABLE tbl_1_c(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_1_c VALUES('cao','c','草',108528);",
        );
        let kb = nine_key_keyboard();

        // 7→4 首选 744 (shi)，选拼音栏补全 si/qi 并可点选切换为 74。
        assert!(harness.session.glide(&kb, &stroke_digits(&kb, "74")).handled);
        let snap74 = harness.session.snapshot();
        assert_eq!(snap74.editing_text, "744");
        assert!(snap74.nine_key_spellings.contains(&"si".to_owned()), "{:?}", snap74.nine_key_spellings);
        assert!(snap74.nine_key_spellings.contains(&"qi".to_owned()), "{:?}", snap74.nine_key_spellings);
        let si_pos = snap74.nine_key_spellings.iter().position(|s| s == "si").unwrap();
        assert!(harness.session.choose_spelling(si_pos).handled);
        assert_eq!(harness.session.snapshot().editing_text, "74");
        assert_eq!(harness.session.snapshot().candidates.first().map(|c| c.word.as_str()), Some("四"));
        harness.session.command(crate::types::Command::Cancel);

        // 2→6 首选 26 (an)，选拼音栏补全 ban/bao/cao 并可点选切换为 226。
        assert!(harness.session.glide(&kb, &stroke_digits(&kb, "26")).handled);
        let snap26 = harness.session.snapshot();
        assert_eq!(snap26.editing_text, "26");
        assert!(snap26.nine_key_spellings.contains(&"ban".to_owned()), "{:?}", snap26.nine_key_spellings);
        assert!(snap26.nine_key_spellings.contains(&"bao".to_owned()), "{:?}", snap26.nine_key_spellings);
        let bao_pos = snap26.nine_key_spellings.iter().position(|s| s == "bao").unwrap();
        assert!(harness.session.choose_spelling(bao_pos).handled);
        assert_eq!(harness.session.snapshot().editing_text, "226");
        assert_eq!(harness.session.snapshot().candidates.first().map(|c| c.word.as_str()), Some("包"));
    }

    #[test]
    fn nine_key_consecutive_glide_uses_cross_stroke_whole_word_and_merges_secondary() {
        // 先滑 `wo`（96 -> 我），再滑 `6→3→6`：尽管单字 `me`（63）权重更高，跨笔整词 `wo'men`（我们）应把第二笔稳稳判成 `636`；
        // 同时相近次优路径 `63`（么）或 `634`（没）拼上前缀组成的整词应并入候选前排，点选后完整消费整段组字。
        let mut harness = test_session(
            "CREATE TABLE tbl_1_w(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_1_w VALUES('wo','w','我',900000);\
             CREATE TABLE tbl_1_m(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_1_m VALUES('me','m','么',700000),('men','m','们',200000),('mei','m','没',650000),('mo','m','模',150000);\
             CREATE TABLE tbl_2_w(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_2_w VALUES('wo''men','wm','我们',950000),('wo''mei','wm','我没',600000);",
        );
        let kb = nine_key_keyboard();
        assert!(harness.session.glide(&kb, &stroke_digits(&kb, "96")).handled);
        assert_eq!(
            harness.session.snapshot().candidates.first().map(|c| c.word.as_str()),
            Some("我")
        );

        // 第二笔从 6→3→6 略偏向 6→3→6：跨笔整词 `wo'men` 胜出，且 `我没`（634 次优）若进入次优窗口亦能干净消费。
        assert!(harness.session.glide(&kb, &stroke_digits(&kb, "636")).handled);
        let snap = harness.session.snapshot();
        assert_eq!(snap.editing_text, "96636");
        assert_eq!(snap.candidates.first().map(|c| c.word.as_str()), Some("我们"));

        // 测试续滑次优合并：重置后先滑 `bu`（28 -> 不），再滑 `2→4`（同时对应 `24` 比/次、`244` 吃、`224` 才/白）。
        harness.session.command(crate::types::Command::Cancel);
        let mut harness2 = test_session(
            "CREATE TABLE tbl_1_b(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_1_b VALUES('bu','b','不',900000),('bi','b','比',4000000);\
             CREATE TABLE tbl_1_c(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_1_c VALUES('chi','c','吃',1600000),('cai','c','才',2200000);\
             CREATE TABLE tbl_2_b(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_2_b VALUES('bu''bi','bb','不必',800000),('bu''chi','bc','不吃',700000),('bu''cai','bc','不才',300000);",
        );
        assert!(harness2.session.glide(&kb, &stroke_digits(&kb, "28")).handled);
        assert!(harness2.session.glide(&kb, &stroke_digits(&kb, "24")).handled);
        let snap2 = harness2.session.snapshot();
        assert_eq!(snap2.candidates.first().map(|c| c.word.as_str()), Some("不必"));
        let buchi_pos = snap2
            .candidates
            .iter()
            .position(|c| c.word.as_str() == "不吃")
            .expect("续滑次优组合整词「不吃」应并入候选前排");
        assert!(buchi_pos <= 3, "「不吃」应位于前排，实际 {buchi_pos}");
        let commit = harness2.session.select(buchi_pos);
        assert_eq!(commit.commit.as_deref(), Some("不吃"));
        assert!(!harness2.session.active(), "选完续滑次优整词应完整消费整段组字");
    }

    #[test]
    fn nine_key_glide_end_loop_on_4_prioritizes_chi_244() {
        // 直线滑 `2→4` 默认落入 `24`（比），而在末键 `4` 上主动描小环时应识别尾键重键并首选 `244`（吃）。
        let mut harness = test_session(
            "CREATE TABLE tbl_1_b(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_1_b VALUES('bi','b','比',4971047),('bai','b','白',323389);\
             CREATE TABLE tbl_1_c(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_1_c VALUES('ci','c','次',1222933),('chi','c','吃',1402977),('cai','c','才',2732902);",
        );
        let kb = nine_key_keyboard();
        let (x2, y2) = kb.centers[DIGIT_REP_INDICES[0]];
        let (x4, y4) = kb.centers[DIGIT_REP_INDICES[2]];
        let mut pts = Vec::new();
        let mut t = 0u32;
        for step in 0..=8 {
            let frac = step as f32 / 8.0;
            pts.push(GlidePoint {
                x: x2 + (x4 - x2) * frac,
                y: y2 + (y4 - y2) * frac,
                time_ms: Some(t),
            });
            t += 18;
        }
        // 在末键 4 上画一圈 ~20pt×13pt 的主动回环。
        for (dx, dy) in [
            (kb.key_width * 0.25, 0.0),
            (0.0, kb.key_height * 0.28),
            (-kb.key_width * 0.24, 0.0),
            (0.0, 0.0),
        ] {
            pts.push(GlidePoint {
                x: x4 + dx,
                y: y4 + dy,
                time_ms: Some(t),
            });
            t += 18;
        }
        assert!(harness.session.glide(&kb, &pts).handled);
        let snap = harness.session.snapshot();
        assert_eq!(snap.editing_text, "244");
        assert_eq!(snap.candidates.first().map(|c| c.word.as_str()), Some("吃"));
    }

    #[test]
    fn nine_key_preview_glide_matches_commit_top_and_secondary_candidates() {
        // 拖动实时预览与抬手提交应给出一致的首选词与前排次优同路径词，避免抬手时候选栏跳变。
        let mut harness = test_session(
            "CREATE TABLE tbl_1_n(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_1_n VALUES('ni','n','你',80000),('nian','n','年',420000);\
             CREATE TABLE tbl_1_m(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_1_m VALUES('mian','m','面',380000);\
             CREATE TABLE tbl_1_h(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_1_h VALUES('hao','h','好',90000);\
             CREATE TABLE tbl_2_n(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_2_n VALUES('ni''hao','nh','你好',500000);\
             CREATE TABLE tbl_1_b(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_1_b VALUES('bi','b','比',4971047),('bai','b','白',323389);\
             CREATE TABLE tbl_1_c(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_1_c VALUES('ci','c','次',1222933),('cai','c','才',2732902),('chi','c','吃',1402977);",
        );
        let kb = nine_key_keyboard();

        // 1. 6→4→2→6：预览与抬手首位均为「你好」，且前排均含「年」「面」，预览不修改会话状态。
        let stroke_nihao = stroke_digits(&kb, "6426");
        let (preview_reading, preview_words) = harness
            .session
            .preview_glide(&kb, &stroke_nihao)
            .expect("6426 预览应有结果");
        assert!(!harness.session.active(), "preview_glide 不得修改会话组字状态");
        assert_eq!(preview_reading, "ni'hao");
        assert_eq!(preview_words.first().map(String::as_str), Some("你好"));
        assert!(
            preview_words.iter().take(4).any(|w| w == "年"),
            "预览前排应并入次优「年」: {preview_words:?}"
        );
        assert!(harness.session.glide(&kb, &stroke_nihao).handled);
        let commit_words: Vec<String> = harness
            .session
            .snapshot()
            .candidates
            .iter()
            .take(3)
            .map(|c| c.word.to_string())
            .collect();
        assert_eq!(&preview_words[..commit_words.len().min(preview_words.len())], &commit_words[..]);

        harness.session.command(crate::types::Command::Cancel);

        // 2. 2→4：预览同时包含同数字串多读音（比/次）与同路径次优（才/吃），与抬手一致。
        let stroke_24 = stroke_digits(&kb, "24");
        let (_, preview_24) = harness
            .session
            .preview_glide(&kb, &stroke_24)
            .expect("24 预览应有结果");
        assert_eq!(preview_24.first().map(String::as_str), Some("比"));
        assert!(preview_24.iter().any(|w| w == "才"), "24 预览应含才: {preview_24:?}");
        assert!(preview_24.iter().any(|w| w == "吃"), "24 预览应含吃: {preview_24:?}");
    }

    #[test]
    fn nine_key_preview_glide_stitches_active_prefix_smoothly() {
        let mut harness = test_session(
            "CREATE TABLE tbl_1_w(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_1_w VALUES('wo','w','我',900000);\
             CREATE TABLE tbl_1_m(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_1_m VALUES('men','m','们',500000);\
             CREATE TABLE tbl_1_q(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_1_q VALUES('qu','q','去',600000);\
             CREATE TABLE tbl_2_w(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_2_w VALUES('wo''men','wm','我们',1200000);",
        );
        let kb = nine_key_keyboard();

        // 第一笔滑出「我」（9→6），再预演第二笔「们」（6→3→6）：实时预览应直接给出跨笔整词「我们」与合并读音 `wo'men`。
        assert!(harness.session.glide(&kb, &stroke_digits(&kb, "96")).handled);
        assert_eq!(
            harness.session.snapshot().candidates.first().map(|c| c.word.as_str()),
            Some("我")
        );
        let (preview_reading, preview_words) = harness
            .session
            .preview_glide(&kb, &stroke_digits(&kb, "636"))
            .expect("连滑第二笔预览应命中跨笔整词");
        assert_eq!(preview_reading, "wo'men");
        assert_eq!(preview_words.first().map(String::as_str), Some("我们"));

        // 正式落笔成「我们」后再预演第三笔「去」（7→8）：预览应自动拼接前缀词成「我们去」，抬手零跳变。
        assert!(harness.session.glide(&kb, &stroke_digits(&kb, "636")).handled);
        assert_eq!(
            harness.session.snapshot().candidates.first().map(|c| c.word.as_str()),
            Some("我们")
        );
        let (third_reading, third_words) = harness
            .session
            .preview_glide(&kb, &stroke_digits(&kb, "78"))
            .expect("连滑第三笔预览应拼接前缀词");
        assert_eq!(third_reading, "wo'men'qu");
        assert_eq!(third_words.first().map(String::as_str), Some("我们去"));
    }

    #[test]
    fn nine_key_rejected_glide_promotes_runner_up_and_clears_on_commit_or_reset() {
        let mut harness = test_session(
            "CREATE TABLE tbl_2_d(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_2_d VALUES('di''yi','dy','第一',2500000),('di''zhi','dz','地址',600000);",
        );
        let kb = nine_key_keyboard();
        let stroke = stroke_digits(&kb, "3494");

        // 1) 首滑命中高频「第一」
        assert!(harness.session.glide(&kb, &stroke).handled);
        assert_eq!(
            harness.session.snapshot().candidates.first().map(|c| c.word.as_str()),
            Some("第一")
        );

        // 2) 用户取消后紧随重滑：防重复记忆应把「地址」直接推到首位
        harness.session.command(crate::types::Command::Cancel);
        assert!(harness.session.glide(&kb, &stroke).handled);
        assert_eq!(
            harness.session.snapshot().candidates.first().map(|c| c.word.as_str()),
            Some("地址")
        );

        // 3) 用户把「地址」逐字退格删空后再次重滑，再清空拒绝（模拟切换输入框）应恢复「第一」
        while harness.session.active() {
            harness.session.command(crate::types::Command::Backspace);
        }
        harness.session.clear_rejected_glide();
        assert!(harness.session.glide(&kb, &stroke).handled);
        assert_eq!(
            harness.session.snapshot().candidates.first().map(|c| c.word.as_str()),
            Some("第一")
        );

        // 4) 取消并选词上屏「地址」后，拒绝记忆自动清空，下一笔滑行恢复正常排序
        harness.session.command(crate::types::Command::Cancel);
        assert!(harness.session.glide(&kb, &stroke).handled);
        assert_eq!(
            harness.session.snapshot().candidates.first().map(|c| c.word.as_str()),
            Some("地址")
        );
        let commit = harness.session.select(0);
        assert_eq!(commit.commit.as_deref(), Some("地址"));
        assert!(harness.session.rejected_glide.is_empty());
    }

    #[test]
    fn nine_key_glide_calibrator_learns_confirmed_word_and_persists_file() {
        let mut harness = test_session(
            "CREATE TABLE tbl_2_c(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_2_c VALUES('cao''mei','cm','草莓',600000);\
             CREATE TABLE tbl_2_b(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_2_b VALUES('bao''di','bd','保底',900000);",
        );
        let kb = nine_key_keyboard();
        let stroke = stroke_digits(&kb, "2634");

        // 学习关闭时不落盘校准文件
        assert!(harness.session.glide(&kb, &stroke).handled);
        assert_eq!(harness.session.select(0).commit.as_deref(), Some("保底"));
        assert!(
            !harness
                .session
                .paths
                .user("nine_key_glide_calibration.json")
                .exists(),
            "learning=false 时不得写入校准文件"
        );

        // 开启学习后连续 4 次显式选中「草莓」，验证校准器落盘并把「草莓」提升至首位
        harness.session.learning = true;
        for _ in 0..4 {
            assert!(harness.session.glide(&kb, &stroke).handled);
            let idx = harness
                .session
                .snapshot()
                .candidates
                .iter()
                .position(|c| c.word.as_str() == "草莓")
                .expect("草莓应在联合候选中");
            assert_eq!(harness.session.select(idx).commit.as_deref(), Some("草莓"));
        }
        assert!(
            harness
                .session
                .paths
                .user("nine_key_glide_calibration.json")
                .exists(),
            "确认 4 次滑行词后应落盘 nine_key_glide_calibration.json"
        );
        assert!(harness.session.glide(&kb, &stroke).handled);
        assert_eq!(
            harness.session.snapshot().candidates.first().map(|c| c.word.as_str()),
            Some("草莓")
        );
    }

    #[test]
    fn nine_key_straight_26_exposes_cao_bao_ban_can_without_homophone_starvation() {
        let mut harness = test_session(
            "CREATE TABLE tbl_1_a(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_1_a VALUES('an','a','按',1200000),('an','a','安',900000),('an','a','案',800000),('an','a','暗',700000);\
             CREATE TABLE tbl_1_b(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_1_b VALUES('ban','b','办',950000),('ban','b','般',600000),('ban','b','版',580000),('ban','b','半',500000),\
             ('bao','b','包',420000),('bao','b','报',280000),('bo','b','播',130000);\
             CREATE TABLE tbl_1_c(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_1_c VALUES('cao','c','操',110000),('cao','c','草',108000),('can','c','参',78000);",
        );
        let kb = nine_key_keyboard();
        // 直线滑 2→6（无需首键画圈）：每个同路径读音的首选字都应进入首屏前 7 位，且「选拼音」包含 cao
        assert!(harness.session.glide(&kb, &stroke_digits(&kb, "26")).handled);
        let snap = harness.session.snapshot();
        let top8: Vec<&str> = snap
            .candidates
            .iter()
            .take(8)
            .map(|c| c.word.as_str())
            .collect();
        for expected in ["按", "办", "包", "操", "参"] {
            assert!(
                top8.contains(&expected),
                "直线滑 2→6 首屏前 8 位应包含「{expected}」，实际={top8:?}"
            );
        }
        assert!(
            snap.candidates.iter().any(|c| c.word.as_str() == "草"),
            "候选栏应包含「草」"
        );
        assert!(
            snap.nine_key_spellings.iter().any(|s| s == "cao"),
            "选拼音栏应暴露 cao，实际={:?}",
            snap.nine_key_spellings
        );
    }

    #[test]
    fn nine_key_glide_uses_fallback_glide_bin_and_syncs_reading_and_spellings() {
        let mut harness = test_session(
            "CREATE TABLE tbl_2_z(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_2_z VALUES('zhang''liao','zl','张辽',205464);\
             CREATE TABLE tbl_2_x(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_2_x VALUES('xiang''jiao','xj','香蕉',78522);",
        );
        // 模拟 iOS 包目录结构：主 `resources` 为在线更新目录（不含 glide-lexicon），
        // `helpcode_fallback_resources` 指向随包 `EngineResources`，兄弟目录 `glide-lexicon/msime-glide.bin` 携带清洗词频。
        let bundle_dir = harness.dir.join("fallback-bundle");
        let fallback_dir = bundle_dir.join("EngineResources");
        let glide_dir = bundle_dir.join("glide-lexicon");
        std::fs::create_dir_all(&fallback_dir).unwrap();
        std::fs::create_dir_all(&glide_dir).unwrap();
        let cleansed_db = harness.dir.join("cleansed.db");
        let conn = Connection::open(&cleansed_db).unwrap();
        conn.execute_batch(
            "CREATE TABLE tbl_2_z(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_2_z VALUES('zhang''liao','zl','张辽',25000);\
             CREATE TABLE tbl_2_x(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_2_x VALUES('xiang''jiao','xj','香蕉',240000);",
        )
        .unwrap();
        drop(conn);
        crate::pinyin::glide::build_glide_lexicon_bin(
            &cleansed_db,
            None,
            &glide_dir.join("msime-glide.bin"),
        )
        .unwrap();

        harness
            .session
            .set_helpcode_fallback_resources(Some(fallback_dir));

        let kb = nine_key_keyboard();
        assert!(harness.session.glide(&kb, &stroke_digits(&kb, "942645426")).handled);
        let snap = harness.session.snapshot();
        assert_eq!(
            snap.candidates.first().map(|c| c.word.as_str()),
            Some("香蕉"),
            "应通过 fallback msime-glide.bin 清洗先验将香蕉排至首位，实际={:?}",
            snap.candidates.iter().take(5).map(|c| &c.word).collect::<Vec<_>>()
        );
        assert_eq!(snap.nine_key_reading, "xiang'jiao");
        assert_eq!(
            snap.nine_key_spellings.first().map(String::as_str),
            Some("xiang")
        );
    }

    #[test]
    fn nine_key_glide_joint_promotion_syncs_reading_and_spellings_without_trie() {
        let mut harness = test_session(
            "CREATE TABLE tbl_2_z(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_2_z VALUES('zhang''liao','zl','张辽',205464);\
             CREATE TABLE tbl_2_x(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_2_x VALUES('xiang''jiao','xj','香蕉',78522);",
        );
        harness.session.learning = true;
        let kb = nine_key_keyboard();
        let stroke = stroke_digits(&kb, "942645426");

        // 连续显式选中「香蕉」，仅提高滑行校准个人加分而不改底层固定阈值差时，联合重排会率先把「香蕉」提前，
        // 必须同步改写 `nine_key_reading` 与 `nine_key_spellings[0]`，不能停留在 `refresh()` 的「zhang'liao / zhang」。
        for _ in 0..4 {
            assert!(harness.session.glide(&kb, &stroke).handled);
            let snap = harness.session.snapshot();
            let idx = snap
                .candidates
                .iter()
                .position(|c| c.word.as_str() == "香蕉")
                .expect("香蕉应在候选中");
            assert_eq!(harness.session.select(idx).commit.as_deref(), Some("香蕉"));
        }
        assert!(harness.session.glide(&kb, &stroke).handled);
        let snap = harness.session.snapshot();
        assert_eq!(snap.candidates.first().map(|c| c.word.as_str()), Some("香蕉"));
        assert_eq!(snap.nine_key_reading, "xiang'jiao");
        assert_eq!(
            snap.nine_key_spellings.first().map(String::as_str),
            Some("xiang")
        );
    }

    #[test]
    fn nine_key_straight_746_and_94_do_not_hallucinate_reversal_words() {
        let mut harness = test_session(
            "CREATE TABLE tbl_1_p(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_1_p VALUES('pin','p','品',147715),('pin','p','拼',37605);\
             CREATE TABLE tbl_1_q(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_1_q VALUES('qin','q','亲',300000);\
             CREATE TABLE tbl_2_s(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_2_s VALUES('shi''pin','sp','视频',2428524);\
             CREATE TABLE tbl_1_x(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_1_x VALUES('xi','x','系',346957);\
             CREATE TABLE tbl_1_y(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_1_y VALUES('yi','y','以',900000);\
             CREATE TABLE tbl_2_z(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_2_z VALUES('zi''ji','zj','自己',12526012);",
        );
        let kb = nine_key_keyboard();

        // 直线滑 7→4→6（从未折返 7）：不得幻觉出 744746「视频」抢占首位。
        assert!(harness.session.glide(&kb, &stroke_digits(&kb, "746")).handled);
        let snap746 = harness.session.snapshot();
        assert_ne!(
            snap746.candidates.first().map(|c| c.word.as_str()),
            Some("视频"),
            "直线 7→4→6 不得幻觉折返为「视频」，实际={:?}",
            snap746.candidates.iter().take(5).map(|c| &c.word).collect::<Vec<_>>()
        );
        assert!(
            snap746.candidates.iter().take(6).any(|c| c.word.as_str() == "拼"),
            "直线 7→4→6 前 6 位应包含「拼」，实际={:?}",
            snap746.candidates.iter().take(6).map(|c| &c.word).collect::<Vec<_>>()
        );
        harness.session.select(0);

        // 直线滑 9→4（从未折返 5）：不得幻觉出 9454「自己」抢占首位。
        assert!(harness.session.glide(&kb, &stroke_digits(&kb, "94")).handled);
        let snap94 = harness.session.snapshot();
        assert_ne!(
            snap94.candidates.first().map(|c| c.word.as_str()),
            Some("自己"),
            "直线 9→4 不得幻觉折返为「自己」，实际={:?}",
            snap94.candidates.iter().take(5).map(|c| &c.word).collect::<Vec<_>>()
        );
    }

    #[test]
    fn nine_key_consecutive_two_stroke_backtracks_alt_prefix_and_beats_single_char_combo() {
        let mut harness = test_session(
            "CREATE TABLE tbl_1_a(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_1_a VALUES('an','a','按',1183359);\
             CREATE TABLE tbl_1_b(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_1_b VALUES('ban','b','办',907683);\
             CREATE TABLE tbl_1_c(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_1_c VALUES('cao','c','草',106352);\
             CREATE TABLE tbl_1_d(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_1_d VALUES('dao','d','到',1500000);\
             CREATE TABLE tbl_1_m(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_1_m VALUES('mei','m','没',1781529);\
             CREATE TABLE tbl_2_c(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_2_c VALUES('cao''mei','cm','草莓',60260);\
             CREATE TABLE tbl_2_d(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_2_d VALUES('dao''mei','dm','倒霉',55264);",
        );
        let kb = nine_key_keyboard();

        // 场景 1：首笔直滑 2→6 落了 `26 按`，紧接着续滑 6→3→4（mei）应通过备选前缀回溯到 `226634 草莓` 排第 1。
        assert!(harness.session.glide(&kb, &stroke_digits(&kb, "26")).handled);
        assert!(harness.session.glide(&kb, &stroke_digits(&kb, "634")).handled);
        let snap_cm = harness.session.snapshot();
        assert_eq!(
            snap_cm.candidates.first().map(|c| c.word.as_str()),
            Some("草莓"),
            "两笔 2→6 + 6→3→4 应跨笔回溯命中「草莓」，实际={:?}",
            snap_cm.candidates.iter().take(5).map(|c| &c.word).collect::<Vec<_>>()
        );
        harness.session.select(0);

        // 场景 2：首笔 3→2→6（到）+ 次笔 6→3→4（没，单字权 178 万 vs 整词「倒霉」5.5 万），整词「倒霉」必须胜过拼词「到没」。
        assert!(harness.session.glide(&kb, &stroke_digits(&kb, "326")).handled);
        assert!(harness.session.glide(&kb, &stroke_digits(&kb, "634")).handled);
        let snap_dm = harness.session.snapshot();
        assert_eq!(
            snap_dm.candidates.first().map(|c| c.word.as_str()),
            Some("倒霉"),
            "两笔 3→2→6 + 6→3→4 整词「倒霉」应排在单字拼词「到没」之前，实际={:?}",
            snap_dm.candidates.iter().take(5).map(|c| &c.word).collect::<Vec<_>>()
        );
    }

    #[test]
    fn nine_key_746_with_pause_or_upper_edge_does_not_hallucinate_shipin_qian_or_sikao() {
        let mut harness = test_session(
            "CREATE TABLE tbl_1_q(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_1_q VALUES('qin','q','亲',189512),('qian','q','前',2467993);\
             CREATE TABLE tbl_1_p(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_1_p VALUES('pin','p','品',147715);\
             CREATE TABLE tbl_2_s(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_2_s VALUES('shi''pin','sp','视频',2428524),('si''kao','sk','思考',1200701);",
        );
        let kb = nine_key_keyboard();
        let center_of = |d: u8| -> (f32, f32) { kb.centers[DIGIT_REP_INDICES[usize::from(d - b'2')]] };
        let (x7, y7) = center_of(b'7');
        let (x4, y4) = center_of(b'4');
        let (x6, _y6) = center_of(b'6');

        // 1) 7->4 略偏右并停顿 900ms 再滑向 6：不得幻觉出「视频 (744746)」。
        let mut pause_pts = Vec::new();
        let mut t = 0u32;
        for i in 0..=8 {
            let u = i as f32 / 8.0;
            pause_pts.push(GlidePoint {
                x: x7 + 0.25 * kb.key_width + (x4 - x7) * u,
                y: y7 + (y4 - y7) * u,
                time_ms: Some(t),
            });
            t += 15;
        }
        for _ in 0..8 {
            pause_pts.push(GlidePoint {
                x: x4 + 0.25 * kb.key_width,
                y: y4,
                time_ms: Some(t),
            });
            t += 110;
        }
        for i in 1..=10 {
            let u = i as f32 / 10.0;
            pause_pts.push(GlidePoint {
                x: x4 + 0.25 * kb.key_width + (x6 - x4 - 0.25 * kb.key_width) * u,
                y: y4,
                time_ms: Some(t),
            });
            t += 15;
        }
        assert!(harness.session.glide(&kb, &pause_pts).handled);
        let snap_pause = harness.session.snapshot();
        assert_ne!(
            snap_pause.candidates.first().map(|c| c.word.as_str()),
            Some("视频"),
            "停顿 7→4→6 不得幻觉为「视频」，实际={:?}",
            snap_pause.candidates.iter().take(5).map(|c| &c.word).collect::<Vec<_>>()
        );
        harness.session.select(0);

        // 2) 7->4 后沿第 2 行键体上沿（y4 - 0.30*H）平直滑向 6：不得幻觉出「前 (7426)」或「思考 (74526)」。
        let mut edge_pts = Vec::new();
        let mut t2 = 0u32;
        let y_edge = y4 - 0.30 * kb.key_height;
        for i in 0..=8 {
            let u = i as f32 / 8.0;
            edge_pts.push(GlidePoint {
                x: x7 + (x4 - x7) * u,
                y: y7 + (y_edge - y7) * u,
                time_ms: Some(t2),
            });
            t2 += 15;
        }
        for i in 1..=12 {
            let u = i as f32 / 12.0;
            edge_pts.push(GlidePoint {
                x: x4 + (x6 - x4) * u,
                y: y_edge,
                time_ms: Some(t2),
            });
            t2 += 15;
        }
        assert!(harness.session.glide(&kb, &edge_pts).handled);
        let snap_edge = harness.session.snapshot();
        let top_word = snap_edge.candidates.first().map(|c| c.word.as_str());
        assert!(
            top_word != Some("前") && top_word != Some("思考"),
            "上沿平直 7→4→6 不得幻觉为「前」或「思考」，实际={:?}",
            snap_edge.candidates.iter().take(5).map(|c| &c.word).collect::<Vec<_>>()
        );
        harness.session.select(0);

        // 3) 真实滑行 7→4→2→6（前）与 7→4→7→4→6（视频）仍正常命中首位。
        assert!(harness.session.glide(&kb, &stroke_digits(&kb, "7426")).handled);
        assert_eq!(
            harness.session.snapshot().candidates.first().map(|c| c.word.as_str()),
            Some("前")
        );
        harness.session.select(0);

        assert!(harness.session.glide(&kb, &stroke_digits(&kb, "74746")).handled);
        assert_eq!(
            harness.session.snapshot().candidates.first().map(|c| c.word.as_str()),
            Some("视频")
        );
    }

    #[test]
    fn nine_key_zhuang_alibaba_and_three_stroke_backtrack() {
        let mut harness = test_session(
            "CREATE TABLE tbl_1_z(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_1_z VALUES('zhuang','z','装',323888),('zhou','z','周',329361);\
             INSERT INTO tbl_1_z VALUES('zhuang','z','装',323888),('zhou','z','周',329361);\
             CREATE TABLE tbl_1_y(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_1_y VALUES('yu','y','与',500000);\
             CREATE TABLE tbl_1_t(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_1_t VALUES('tong','t','同',500000);\
             CREATE TABLE tbl_2_y(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_2_y VALUES('yi''yang','yy','一样',4803035),('yi''hou','yh','以后',2910954);\
             CREATE TABLE tbl_2_z(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_2_z VALUES('zhou''yu','zy','周瑜',45963),('zhi''hou','zh','之后',7211254);\
             CREATE TABLE tbl_2_c(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_2_c VALUES('can''jia','cj','参加',620512);\
             CREATE TABLE tbl_4_a(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_4_a VALUES('a''li''ba''ba','albb','阿里巴巴',151782);\
             CREATE TABLE tbl_3_z(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_3_z VALUES('zhou''yu''tong','zyt','周雨彤',5630);",
        );
        let kb = nine_key_keyboard();

        // 1) 9->4->8->2->6->4 优先「装 (948264)」而非「一样 (949264)」。
        assert!(harness.session.glide(&kb, &stroke_digits(&kb, "948264")).handled);
        assert_eq!(
            harness.session.snapshot().candidates.first().map(|c| c.word.as_str()),
            Some("装")
        );
        harness.session.select(0);

        // 2) 3 笔连滑：9->4->6->8（落「之后」）+ 9->8（落「之后与」，但保留「周瑜」为备选前缀）+ 8->6->4 应回溯命中「周雨彤」。
        assert!(harness.session.glide(&kb, &stroke_digits(&kb, "9468")).handled);
        assert!(harness.session.glide(&kb, &stroke_digits(&kb, "98")).handled);
        assert!(harness.session.glide(&kb, &stroke_digits(&kb, "8664")).handled);
        let snap3 = harness.session.snapshot();
        assert_eq!(
            snap3.candidates.first().map(|c| c.word.as_str()),
            Some("周雨彤"),
            "3 笔连滑应跨笔回溯命中「周雨彤」，实际={:?}",
            snap3.candidates.iter().take(5).map(|c| &c.word).collect::<Vec<_>>()
        );
    }

    #[test]
    fn nine_key_glide_supports_fuzzy_pinyin_and_shared_sentence_scorer() {
        struct ContextScorer;
        impl crate::ordering::SentenceScorer for ContextScorer {
            fn log_probabilities(&self, context: &str, candidates: &[&str]) -> Vec<f32> {
                candidates
                    .iter()
                    .map(|&w| match (context.is_empty(), w) {
                        (false, "地址") => -2.8,
                        (false, "第一") => -5.4,
                        (true, "地址") => -4.8,
                        (true, "第一") => -3.5,
                        _ => -7.5,
                    })
                    .collect()
            }
        }

        let mut harness = test_session(
            "CREATE TABLE tbl_2_n(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_2_n VALUES('ni''hao','nh','你好',800000);\
             CREATE TABLE tbl_2_s(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_2_s VALUES('shen''me','sm','什么',900000);\
             CREATE TABLE tbl_2_d(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_2_d VALUES('di''yi','dy','第一',1200000),('di''zhi','dz','地址',450000);",
        );
        let kb = nine_key_keyboard();

        // 1) 模糊音 `N_L` + `S_SH`：滑 `li'hao (54426)` 召回「你好」，滑 `sen'me (73663)` 召回「什么」。
        harness.session.fuzzy = crate::types::FuzzyPinyinOptions {
            rules: crate::types::fuzzy_rule::N_L | crate::types::fuzzy_rule::S_SH,
        };
        assert!(harness.session.glide(&kb, &stroke_digits(&kb, "5426")).handled);
        let snap_nl = harness.session.snapshot();
        assert!(
            snap_nl.candidates.iter().take(3).any(|c| c.word == "你好"),
            "开启 n/l 模糊音后滑 li'hao 应召回「你好」，实际={:?}",
            snap_nl.candidates.iter().take(5).map(|c| &c.word).collect::<Vec<_>>()
        );
        harness.session.command(crate::Command::Cancel);

        assert!(harness.session.glide(&kb, &stroke_digits(&kb, "7363")).handled);
        let snap_ssh = harness.session.snapshot();
        assert!(
            snap_ssh.candidates.iter().take(3).any(|c| c.word == "什么"),
            "开启 s/sh 模糊音后滑 sen'me 应召回「什么」，实际={:?}",
            snap_ssh.candidates.iter().take(5).map(|c| &c.word).collect::<Vec<_>>()
        );
        harness.session.command(crate::Command::Cancel);

        // 2) 真实宿主链路：`neural_keyboard == false`，仅通过 `set_sentence_scorer` 挂载共享打分器即可在带前文时把「地址」翻盘至首位。
        harness.session.set_rescoring_context("把你的收货");
        harness
            .session
            .set_sentence_scorer(Some(std::sync::Arc::new(ContextScorer)));
        assert!(harness.session.glide(&kb, &stroke_digits(&kb, "3494")).handled);
        let snap_ctx = harness.session.snapshot();
        assert_eq!(
            snap_ctx.candidates.first().map(|c| c.word.as_str()),
            Some("地址"),
            "挂载共享 SentenceScorer 后带前文滑 3494 应由「地址」胜出，实际={:?}",
            snap_ctx.candidates.iter().take(5).map(|c| &c.word).collect::<Vec<_>>()
        );
        harness.session.command(crate::Command::Cancel);
        assert!(
            harness.session.glide_strokes.is_empty(),
            "取消组字后必须清空多笔词网格笔段队列防串笔"
        );
    }

    #[test]
    fn nine_key_pop_last_glide_stroke_undoes_one_stroke_and_preserves_prior_lattice() {
        let mut harness = test_session(
            "CREATE TABLE tbl_1_z(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_1_z VALUES('zhou','z','周',329361);\
             CREATE TABLE tbl_1_y(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_1_y VALUES('yu','y','与',500000);\
             CREATE TABLE tbl_1_t(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_1_t VALUES('tong','t','同',500000);\
             CREATE TABLE tbl_2_z(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_2_z VALUES('zhou''yu','zy','周瑜',45963),('zhi''hou','zh','之后',7211254);\
             CREATE TABLE tbl_3_z(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_3_z VALUES('zhou''yu''tong','zyt','周雨彤',5630);",
        );
        let kb = nine_key_keyboard();
        assert!(harness.session.glide(&kb, &stroke_digits(&kb, "9468")).handled);
        assert!(harness.session.glide(&kb, &stroke_digits(&kb, "98")).handled);
        assert!(harness.session.glide(&kb, &stroke_digits(&kb, "8664")).handled);
        assert_eq!(
            harness.session.snapshot().candidates.first().map(|c| c.word.as_str()),
            Some("周雨彤")
        );
        assert_eq!(harness.session.glide_strokes.len(), 3);

        // 1) 单次按笔退格：弹出第 3 笔，自动退回前 2 笔词网格状态并保留 2 条历史笔段。
        let popped = harness
            .session
            .pop_last_glide_stroke()
            .expect("三笔连滑应支持原子按笔退格");
        assert!(popped.handled);
        assert_eq!(harness.session.glide_strokes.len(), 2);
        assert!(harness.session.active());

        // 2) 再滑回第 3 笔 `8664`：前 2 笔笔段仍在，仍可跨 3 笔回溯命中「周雨彤」。
        assert!(harness.session.glide(&kb, &stroke_digits(&kb, "8664")).handled);
        assert!(
            harness
                .session
                .snapshot()
                .candidates
                .iter()
                .take(3)
                .any(|c| c.word == "周雨彤"),
            "退一笔重滑后前序笔段仍应存活并可回溯命中周雨彤"
        );

        // 3) 连续三次按笔退格应把 3 笔逐笔清空。
        assert!(harness.session.pop_last_glide_stroke().is_some());
        assert_eq!(harness.session.glide_strokes.len(), 2);
        assert!(harness.session.pop_last_glide_stroke().is_some());
        assert_eq!(harness.session.glide_strokes.len(), 1);
        assert!(harness.session.pop_last_glide_stroke().is_some());
        assert!(!harness.session.active());
        assert!(harness.session.glide_strokes.is_empty());
    }

    #[test]
    fn nine_key_glide_secondary_selection_does_not_pin_recent_over_context() {
        let mut harness = test_session(
            "CREATE TABLE tbl_2_c(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_2_c VALUES('cao''mei','cm','草莓',800000);\
             CREATE TABLE tbl_2_b(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_2_b VALUES('bao''di','bd','保底',300000);",
        );
        let kb = nine_key_keyboard();
        let pts = stroke_digits(&kb, "2634");
        assert!(harness.session.glide(&kb, &pts).handled);
        let idx = harness
            .session
            .snapshot()
            .candidates
            .iter()
            .position(|c| c.word == "保底")
            .expect("保底应在候选列表中");
        assert!(idx > 0, "空前文下草莓应排在保底之前");

        // 从次位手动选出「保底」，不应写入 `remember_recent` 硬置顶污染后续同路径输入。
        assert!(harness.session.select(idx).handled);
        harness.session.set_rescoring_context("下午买了新鲜的");
        assert!(harness.session.glide(&kb, &pts).handled);
        assert_eq!(
            harness.session.snapshot().candidates.first().map(|c| c.word.as_str()),
            Some("草莓"),
            "有前文时不应被上次滑行次位点选的保底硬置顶压过草莓"
        );
    }

    #[test]
    fn nine_key_tap_after_glide_splits_syllable_and_single_backspace_restores_stroke() {
        let mut harness = test_session(
            "CREATE TABLE tbl_1_j(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_1_j VALUES('ju','j','居',500000),('jue','j','绝',950000);\
             CREATE TABLE tbl_1_e(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_1_e VALUES('e','e','鹅',400000);\
             CREATE TABLE tbl_2_j(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_2_j VALUES('ju''e','je','巨额',650000);",
        );
        let kb = nine_key_keyboard();
        // 先滑行 `58`（`ju`），再补按 `3`（`e`）：必须自动分音节为 `58'3`（「巨额」），不能合成为 `583`（「绝」）。
        assert!(harness.session.glide(&kb, &stroke_digits(&kb, "58")).handled);
        assert_eq!(harness.session.snapshot().nine_key_reading, "ju");
        assert!(harness.session.character(b'3').handled);
        let snap_after_tap = harness.session.snapshot();
        assert_eq!(snap_after_tap.preedit, "58'3");
        assert_eq!(snap_after_tap.nine_key_reading, "ju'e");
        assert_eq!(
            snap_after_tap.candidates.first().map(|c| c.word.as_str()),
            Some("巨额"),
            "九键滑行 ju(58) 后补按 e(3) 应切分为 ju'e 而非合成 jue，实际={:?}",
            snap_after_tap.candidates.iter().take(4).map(|c| &c.word).collect::<Vec<_>>()
        );

        // 单次退格应一并删掉补按数字与自动插入的切分点，无损恢复到滑行 `58`（「居」）。
        assert!(harness.session.command(crate::Command::Backspace).handled);
        let snap_restored = harness.session.snapshot();
        assert_eq!(snap_restored.preedit, "58");
        assert_eq!(snap_restored.nine_key_reading, "ju");
        assert_eq!(
            snap_restored.candidates.first().map(|c| c.word.as_str()),
            Some("居")
        );
    }

    #[test]
    fn nine_key_single_char_glide_resists_same_path_and_collinear_two_char_hijack() {
        let mut harness = test_session(
            "CREATE TABLE tbl_1_k(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_1_k VALUES('kuai','k','快',878000);\
             CREATE TABLE tbl_2_j(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_2_j VALUES('ju''ci','jc','据此',420000),('jia''ban','jb','加班',357000);\
             CREATE TABLE tbl_1_j(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_1_j VALUES('jian','j','见',1800000);\
             CREATE TABLE tbl_1_t(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_1_t VALUES('tian','t','天',1450000);\
             CREATE TABLE tbl_2_t(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_2_t VALUES('ti''gao','tg','提高',1260000);\
             CREATE TABLE tbl_1_x(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_1_x VALUES('xiang','x','想',3200000);\
             CREATE TABLE tbl_2_x(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_2_x VALUES('xiao''mi','xm','小米',518000);\
             CREATE TABLE tbl_1_h(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_1_h VALUES('huan','h','换',620000);\
             CREATE TABLE tbl_2_g(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_2_g VALUES('gu''lao','gl','古老',450000);",
        );
        let kb = nine_key_keyboard();
        for (digits, expected_char) in [
            ("5824", "快"),
            ("5426", "见"),
            ("8426", "天"),
            ("94264", "想"),
            ("4826", "换"),
        ] {
            harness.session.command(crate::Command::Cancel);
            assert!(harness.session.glide(&kb, &stroke_digits(&kb, digits)).handled);
            let snap = harness.session.snapshot();
            assert_eq!(
                snap.candidates.first().map(|c| c.word.as_str()),
                Some(expected_char),
                "九键单字滑行 {digits} 首选应保持单字「{expected_char}」而非双字词，实际={:?}",
                snap.candidates.iter().take(5).map(|c| &c.word).collect::<Vec<_>>()
            );
        }
    }

    #[test]
    fn nine_key_glide_yijie_with_end_overshoot_and_liftoff_hook_never_adds_extra_end_digit() {
        // 回归测试：滑行 `yijie(94543)` 在末键 `3(DEF)` 经过中心小幅过冲并带离屏回勾时，
        // 绝不可把前一键滑入 `3` 的入射段合并误判为尾键主动回环（否则 `945433 yi'ji'de` 会获得尾环奖励压过 `94543 yi'jie`）。
        let mut harness = test_session(
            "CREATE TABLE tbl_2_y(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_2_y VALUES('yi''jie','yj','一姐',60407),('yi''jie','yj','一节',49018);\
             CREATE TABLE tbl_3_y(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_3_y VALUES('yi''ji''de','yjd','一级的',16551),('yi''jie''duan','yjd','一阶段',6817);",
        );
        let kb = nine_key_keyboard();
        let mut pts = stroke_digits(&kb, "94543");
        let (x3, y3) = kb.centers[DIGIT_REP_INDICES[1]];
        let base_t = pts.last().and_then(|p| p.time_ms).unwrap_or(180);
        // 模拟拇指滑入末键 `3` 中心后继续向右上方惯性微冲 ~0.22 键宽，再在抬手 14ms 内回勾回中心附近。
        pts.push(GlidePoint {
            x: x3 + kb.key_width * 0.22,
            y: y3 - kb.key_height * 0.06,
            time_ms: Some(base_t + 22),
        });
        pts.push(GlidePoint {
            x: x3 + kb.key_width * 0.02,
            y: y3,
            time_ms: Some(base_t + 36),
        });

        let (iso_x, iso_y) = iso_scales(&kb);
        let norm: Vec<GlidePoint> = pts
            .iter()
            .map(|p| GlidePoint {
                x: p.x / kb.key_width,
                y: p.y / kb.key_height,
                time_ms: p.time_ms,
            })
            .collect();
        let end_c = (x3 / kb.key_width, y3 / kb.key_height);
        assert!(
            !detect_end_key_repeat(&norm, end_c, iso_x, iso_y),
            "正常滑入末键后的惯性微冲+离屏回勾不得触发尾键重键"
        );

        assert!(harness.session.glide(&kb, &pts).handled);
        let snap = harness.session.snapshot();
        assert_eq!(snap.editing_text, "94543");
        assert_eq!(snap.nine_key_reading, "yi'jie");
        assert_eq!(snap.candidates.first().map(|c| c.word.as_str()), Some("一姐"));
    }

    #[test]
    fn nine_key_glide_zhen_never_mutates_to_zheno_or_zhenmo_on_spelling_or_end_loop() {
        let mut harness = test_session(
            "CREATE TABLE tbl_1_z(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_1_z VALUES('zhen','z','真',890378),('zhen','z','镇',85458),('zhe','z','这',920000);\
             CREATE TABLE tbl_2_z(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_2_z VALUES('zhe''mo','zm','折磨',143253),('zhen''mo','zm','振膜',6587),('zhen''mo','zm','榛蘑',6310);",
        );
        let kb = nine_key_keyboard();
        let pts = stroke_digits(&kb, "9436");
        assert!(harness.session.glide(&kb, &pts).handled);
        let snap = harness.session.snapshot();
        assert_eq!(snap.editing_text, "9436");
        assert_eq!(snap.nine_key_reading, "zhen");
        assert_eq!(snap.candidates.first().map(|c| c.word.as_str()), Some("真"));

        // 点选「选拼音」栏中的 `zhen` 绝不能通过 `glide_alt_spellings` 把 `9436` 篡改为 `943666 (zhen'mo)` 或 `94366 (zhen'o)`。
        let zhen_idx = snap
            .nine_key_spellings
            .iter()
            .position(|s| s == "zhen")
            .expect("选拼音栏应包含 zhen");
        assert!(harness.session.choose_spelling(zhen_idx).handled);
        let after_choose = harness.session.snapshot();
        assert_eq!(after_choose.editing_text, "9436");
        assert_eq!(after_choose.nine_key_reading, "zhen");
        assert_eq!(
            after_choose.candidates.first().map(|c| c.word.as_str()),
            Some("真")
        );

        // 即使在末键 `6` 上出现明显回环（触发 `has_end_repeat`）：
        // 1) 同键尾音节词 `zhen'mo (943666)` 绝不获末键回环奖励，因此仅与 `zhen'mo` 竞争时 `zhen (9436)` 稳居首位；
        // 2) 若真词 `zhe'mo (94366)` 在刻意末键回环下胜出，点选「选拼音」栏中的 `zhen` 也能无损缩短回 `9436 (zhen)`，绝不残留成 `zhen'o`。
        let mut harness_zhenmo = test_session(
            "CREATE TABLE tbl_1_z(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_1_z VALUES('zhen','z','真',890378),('zhen','z','镇',85458);\
             CREATE TABLE tbl_2_z(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_2_z VALUES('zhen''mo','zm','振膜',6587),('zhen''mo','zm','榛蘑',6310);",
        );
        let mut loop_pts = stroke_digits(&kb, "9436");
        let (x6, y6) = kb.centers[DIGIT_REP_INDICES[4]];
        let base_t = loop_pts.last().and_then(|p| p.time_ms).unwrap_or(200);
        for (i, (dx, dy)) in [
            (0.28f32, 0.0f32),
            (0.0, 0.28),
            (-0.28, 0.0),
            (0.0, -0.26),
            (0.24, 0.0),
            (0.0, 0.0),
        ]
        .iter()
        .enumerate()
        {
            loop_pts.push(GlidePoint {
                x: x6 + dx * kb.key_width,
                y: y6 + dy * kb.key_height,
                time_ms: Some(base_t + ((i + 1) as u32) * 18),
            });
        }
        assert!(harness_zhenmo.session.glide(&kb, &loop_pts).handled);
        let loop_snap = harness_zhenmo.session.snapshot();
        assert_eq!(loop_snap.editing_text, "9436");
        assert_eq!(loop_snap.nine_key_reading, "zhen");
        assert_eq!(
            loop_snap.candidates.first().map(|c| c.word.as_str()),
            Some("真")
        );

        // 即便 `best_digits` 落在刻意回环词 `94366 (zhe'mo)` 或其他同路径词 `94336 (yi'fen)` 上，
        // 在选拼音栏点选 `zhen` 必须切换为精确的 `9436 (zhen)`，绝不能变成 `zhen'o (94366)` 或 `zhen'mo (943666)`。
        harness.session.command(crate::Command::Cancel);
        assert!(harness.session.glide(&kb, &loop_pts).handled);
        let zhemo_snap = harness.session.snapshot();
        let zhen_pos = zhemo_snap
            .nine_key_spellings
            .iter()
            .position(|s| s == "zhen")
            .expect("94366 选拼音栏应包含 zhen");
        assert!(harness.session.choose_spelling(zhen_pos).handled);
        let recovered = harness.session.snapshot();
        assert_eq!(recovered.editing_text, "9436");
        assert_eq!(recovered.nine_key_reading, "zhen");
        assert_eq!(
            recovered.candidates.first().map(|c| c.word.as_str()),
            Some("真")
        );
    }

    #[test]
    fn match_syllable_and_dual_scorer_bounded_match_unbounded_losslessly() {
        // 1) 验证 `NineKeyDecoder::match_syllable` 在有限 `max_delta` 下与 `INFINITY` 数学无损等价，
        // 覆盖首尾重键奖励（`has_start_repeat` / `has_end_repeat`）与中间起点续滑。
        let kb = nine_key_keyboard();
        let pts = stroke_digits(&kb, "226346482");
        let PreparedNineKeyDecoder {
            mut decoder,
            centers,
            iso_x,
            iso_y,
            ..
        } = build_nine_key_decoder(&kb, &pts, false, None).expect("应构造出有效解码器");
        decoder.has_start_repeat = true;
        decoder.has_end_repeat = true;

        let table = syllable_table();
        let mut scratch = MatchScratch::new();
        let mut checked = 0usize;
        for syl in table.syllables.iter().take(120) {
            for (prev_key, start_at) in [(None, 0usize), (Some(0usize), decoder.count / 3)] {
                let (unbounded, ulen) =
                    decoder.match_syllable(syl, prev_key, start_at, f32::INFINITY, &mut scratch);
                if ulen == 0 {
                    continue;
                }
                checked += 1;
                let best_cost = unbounded[0].1;
                let tight_below = best_cost - 1e-3;
                let (_, empty_len) =
                    decoder.match_syllable(syl, prev_key, start_at, tight_below, &mut scratch);
                assert_eq!(
                    empty_len, 0,
                    "上界严格低于最优代价时应返回空集: best={best_cost}, bound={tight_below}"
                );

                // 取介于最优与最差之间的截断上界，校验所有 `< cutoff` 候选完全一致。
                let cutoff = best_cost + 0.35;
                let expected: Vec<(usize, f32)> = unbounded[..ulen]
                    .iter()
                    .copied()
                    .filter(|&(_, c)| c < cutoff)
                    .collect();
                let (bounded, blen) =
                    decoder.match_syllable(syl, prev_key, start_at, cutoff, &mut scratch);
                let got: Vec<(usize, f32)> = bounded[..blen]
                    .iter()
                    .copied()
                    .filter(|&(_, c)| c < cutoff)
                    .collect();
                assert_eq!(
                    got.len(),
                    expected.len(),
                    "有限上界截断后命中数量应与无界过滤完全一致: got={got:?}, expected={expected:?}"
                );
                for (g, e) in got.iter().zip(expected.iter()) {
                    assert_eq!(g.0, e.0);
                    assert!(
                        (g.1 - e.1).abs() < 1e-5,
                        "有限上界代价应与无界一致: got={}, expected={}",
                        g.1,
                        e.1
                    );
                }
            }
        }
        assert!(checked >= 20, "应至少覆盖 20 组有效音节定界对照");

        // 2) 验证 `score_collapsed_path_dual` 的 `s_min` / 融合预算收紧与无上界版本数学无损等价。
        let shape_ctx = crate::nine_key::glide_lexicon::ShapeContext::from_decoder(
            &decoder, centers, iso_x, iso_y,
        );
        let mut dp = [f32::INFINITY; 96];
        let mut next_dp = [f32::INFINITY; 96];
        for keys in [&[0u8, 4, 1, 2, 4, 2, 6, 0][..], &[0, 4, 2, 6, 0], &[0, 1, 2, 0]] {
            let inf_cost = crate::nine_key::glide_lexicon::score_collapsed_path_dual(
                keys,
                &decoder,
                &shape_ctx,
                &mut dp,
                &mut next_dp,
                false,
                f32::INFINITY,
            );
            if let Some(exact) = inf_cost {
                let above = crate::nine_key::glide_lexicon::score_collapsed_path_dual(
                    keys,
                    &decoder,
                    &shape_ctx,
                    &mut dp,
                    &mut next_dp,
                    false,
                    exact + 0.05,
                )
                .expect("充裕上界不得误剪有效路径");
                assert!(
                    (above - exact).abs() < 1e-5,
                    "双通道有界打分应与无界结果一致: bounded={above}, inf={exact}"
                );
                let below = crate::nine_key::glide_lexicon::score_collapsed_path_dual(
                    keys,
                    &decoder,
                    &shape_ctx,
                    &mut dp,
                    &mut next_dp,
                    false,
                    exact - 0.05,
                );
                assert!(
                    below.is_none_or(|c| c >= exact - 1e-5),
                    "过紧上界不得产出低于真实代价的虚假结果: below={below:?}, exact={exact}"
                );
            }
        }
    }

    #[test]
    fn nine_key_multi_stroke_rare_cross_span_does_not_hijack_high_freq_split_and_exposes_stroke0_alt_spelling() {
        // 1) 跨段归一化下界锚定：低频跨段偶合词「普遍是」(w=12944) 不得借自归一化满分反超高频分拆短语「去+超市」(w=420000)，
        //    同时高频真实跨笔整词「草莓」(w=240000) 仍应稳胜单字拼接。
        let mut harness = test_session(
            "CREATE TABLE tbl_1_q(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_1_q VALUES('qu','q','去',2500000);\
             CREATE TABLE tbl_1_p(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_1_p VALUES('pu','p','普',300000);\
             CREATE TABLE tbl_2_c(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_2_c VALUES('chao''shi','cs','超市',420000),('cao''mei','cm','草莓',240000);\
             CREATE TABLE tbl_3_p(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_3_p VALUES('pu''bian''shi','pbs','普遍是',12944);\
             CREATE TABLE tbl_1_c(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_1_c VALUES('cao','c','草',180000),('cai','c','才',800000);\
             CREATE TABLE tbl_1_a(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_1_a VALUES('ai','a','爱',900000);\
             CREATE TABLE tbl_1_m(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_1_m VALUES('mei','m','没',600000),('mei','m','莓',8000);\
             CREATE TABLE tbl_2_n(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_2_n VALUES('ni''hao','nh','你好',700000);",
        );
        let kb = nine_key_keyboard();
        assert!(harness.session.glide(&kb, &stroke_digits(&kb, "78")).handled);
        assert!(harness.session.glide(&kb, &stroke_digits(&kb, "2426744")).handled);
        let snap1 = harness.session.snapshot();
        assert_eq!(
            snap1.candidates.first().map(|c| c.word.as_str()),
            Some("去超市"),
            "高频分拆短语「去超市」不应被低频跨段词「普遍是」反超，实际={:?}",
            snap1.candidates.iter().take(5).map(|c| &c.word).collect::<Vec<_>>()
        );

        // 2) 高频真实跨笔整词「草莓」(226 + 634) 仍应稳居首位。
        harness.session.command(crate::Command::Cancel);
        assert!(harness.session.glide(&kb, &stroke_digits(&kb, "26")).handled);
        assert!(harness.session.glide(&kb, &stroke_digits(&kb, "634")).handled);
        let snap2 = harness.session.snapshot();
        assert_eq!(
            snap2.candidates.first().map(|c| c.word.as_str()),
            Some("草莓"),
            "真实高频跨笔整词「草莓」仍应稳居首位，实际={:?}",
            snap2.candidates.iter().take(5).map(|c| &c.word).collect::<Vec<_>>()
        );

        // 3) 多笔连滑后首笔跨数字串重键备选拼音应保留在 `nine_key_spellings` 中，点按切换后保留后续笔段数字不丢。
        harness.session.command(crate::Command::Cancel);
        assert!(harness.session.glide(&kb, &stroke_digits(&kb, "24")).handled);
        assert!(harness.session.glide(&kb, &stroke_digits(&kb, "64426")).handled);
        let snap3 = harness.session.snapshot();
        let cai_idx = snap3
            .nine_key_spellings
            .iter()
            .position(|s| s == "cai")
            .unwrap_or_else(|| {
                panic!(
                    "连续多笔滑行后首笔 2->4 应在拼音栏保留跨码重键读音 cai，实际={:?}",
                    snap3.nine_key_spellings
                )
            });
        assert!(harness.session.choose_spelling(cai_idx).handled);
        let after = harness.session.snapshot();
        assert!(
            after.editing_text.starts_with("224") && after.editing_text.ends_with("64426"),
            "点选首笔跨码拼音 cai 后应将首笔换为 224 并完整保留后续笔段 64426，实际={}",
            after.editing_text
        );
    }

    #[test]
    fn mid_stroke_repeat_dwell_evidence_boosts_repeat_and_stays_zero_for_uniform_trace() {
        let kb = nine_key_keyboard();
        // 1) 无时间戳的均匀轨迹（`7 -> 4 -> 2`），中段重键证据必须严格全零。
        let uniform_pts: Vec<GlidePoint> = stroke_digits(&kb, "742")
            .into_iter()
            .map(|p| GlidePoint { time_ms: None, ..p })
            .collect();
        let uniform_prep = build_nine_key_decoder(&kb, &uniform_pts, false, None).unwrap();
        assert_eq!(uniform_prep.decoder.key_mid_repeat_evidence, [0.0; 8]);

        // 2) 中段键 `4`（下标 2）上加入明显驻留（150ms），再继续滑向 `2`（下标 0）。
        let p7 = kb.centers[DIGIT_REP_INDICES[usize::from(b'7' - b'2')]];
        let p4 = kb.centers[DIGIT_REP_INDICES[usize::from(b'4' - b'2')]];
        let p2 = kb.centers[DIGIT_REP_INDICES[usize::from(b'2' - b'2')]];
        let mut dwell_pts = Vec::new();
        let mut t_ms = 0u32;
        for step in 0..=8 {
            let t = step as f32 / 8.0;
            dwell_pts.push(GlidePoint {
                x: p7.0 + (p4.0 - p7.0) * t,
                y: p7.1 + (p4.1 - p7.1) * t,
                time_ms: Some(t_ms),
            });
            t_ms += 18;
        }
        // 在键 `4` 中心停留 150ms（超过 DWELL_MS=115）。
        for _ in 0..3 {
            t_ms += 50;
            dwell_pts.push(GlidePoint {
                x: p4.0,
                y: p4.1,
                time_ms: Some(t_ms),
            });
        }
        for step in 1..=8 {
            let t = step as f32 / 8.0;
            dwell_pts.push(GlidePoint {
                x: p4.0 + (p2.0 - p4.0) * t,
                y: p4.1 + (p2.1 - p4.1) * t,
                time_ms: Some(t_ms),
            });
            t_ms += 18;
        }
        let dwell_prep = build_nine_key_decoder(&kb, &dwell_pts, false, None).unwrap();
        let k4 = usize::from(b'4' - b'2');
        assert!(
            dwell_prep.decoder.key_mid_repeat_evidence[k4] > 0.5,
            "中段键 `4` 驻留 150ms 后应产生强重键证据，实际={:?}",
            dwell_prep.decoder.key_mid_repeat_evidence
        );

        let table = syllable_table();
        let syl_744 = table
            .syllables
            .iter()
            .find(|s| s.digits == b"744")
            .expect("应存在 744(shi) 音节");
        assert_ne!(syl_744.repeat_key_mask & (1u8 << k4), 0);

        let mut scratch = MatchScratch::new();
        let (u_res, u_len) = uniform_prep
            .decoder
            .match_syllable(syl_744, None, 0, f32::INFINITY, &mut scratch);
        let (d_res, d_len) = dwell_prep
            .decoder
            .match_syllable(syl_744, None, 0, f32::INFINITY, &mut scratch);
        let u_best = u_res[..u_len]
            .iter()
            .map(|&(_, c)| c)
            .fold(f32::INFINITY, f32::min);
        let d_best = d_res[..d_len]
            .iter()
            .map(|&(_, c)| c)
            .fold(f32::INFINITY, f32::min);
        assert!(
            d_best + 0.10 < u_best,
            "中段驻留重键证据应显著降低 744(shi) 代价: dwell={d_best:.3}, uniform={u_best:.3}"
        );

        // 3) 音节边界同键续接（`prev_key = 4`, 接 `42(ga/ha)`，轨迹真实经过 `4 -> 2`）也应获得更低代价。
        let start_at = dwell_prep
            .decoder
            .samples
            .iter()
            .position(|s| s.dwell)
            .expect("应存在驻留采样点");
        let p4_norm = (p4.0 / kb.key_width, p4.1 / kb.key_height);
        let u_start_at = uniform_prep
            .decoder
            .samples
            .iter()
            .enumerate()
            .min_by(|(_, a), (_, b)| {
                let da = (a.x - p4_norm.0).hypot(a.y - p4_norm.1);
                let db = (b.x - p4_norm.0).hypot(b.y - p4_norm.1);
                da.total_cmp(&db)
            })
            .map(|(i, _)| i)
            .expect("应存在距键 4 最近的采样点");
        let syl_42 = table
            .syllables
            .iter()
            .find(|s| s.digits == b"42")
            .expect("应存在 42(ga/ha) 音节");
        let (ub_res, ub_len) = uniform_prep.decoder.match_syllable(
            syl_42,
            Some(k4),
            u_start_at,
            f32::INFINITY,
            &mut scratch,
        );
        let (db_res, db_len) = dwell_prep.decoder.match_syllable(
            syl_42,
            Some(k4),
            start_at,
            f32::INFINITY,
            &mut scratch,
        );
        let ub_best = ub_res[..ub_len]
            .iter()
            .map(|&(_, c)| c)
            .fold(f32::INFINITY, f32::min);
        let db_best = db_res[..db_len]
            .iter()
            .map(|&(_, c)| c)
            .fold(f32::INFINITY, f32::min);
        assert!(
            db_best.is_finite() && ub_best.is_finite() && db_best + 0.10 < ub_best,
            "中段驻留应降低边界重键续接代价: dwell={db_best:.3}, uniform={ub_best:.3}"
        );
    }

    #[test]
    fn glide_747464_split_select_si_qing_learns_and_recalls_on_next_glide() {
        let mut harness = test_session(
            "CREATE TABLE tbl_1_s(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_1_s VALUES('si','s','四',669216),('si','s','司',31359);\
             CREATE TABLE tbl_1_q(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_1_q VALUES('qing','q','请',1153281),('qing','q','庆',15232);\
             CREATE TABLE tbl_2_s(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_2_s VALUES('shi''qing','sq','事情',563371),('si''qing','sq','私情',4618);",
        );
        harness.session.learning = true;
        let kb = nine_key_keyboard();
        let stroke = stroke_digits(&kb, "747464");

        // 1) 首次滑行 747464：库中无「司庆」
        assert!(harness.session.glide(&kb, &stroke).handled);
        let init_snap = harness.session.snapshot();
        assert!(
            !init_snap.candidates.iter().any(|c| c.word == "司庆"),
            "微型测试库不含 metadata 表时初始不得出现「司庆」"
        );

        // 2) 选择候选拼音 `si`，手动拆选「司」+「庆」合成「司庆」上屏
        let si_idx = harness
            .session
            .snapshot()
            .nine_key_spellings
            .iter()
            .position(|s| s == "si")
            .expect("747464 候选拼音应包含 si");
        assert!(harness.session.choose_spelling(si_idx).handled);
        let si_char_idx = harness
            .session
            .snapshot()
            .candidates
            .iter()
            .position(|c| c.word == "司")
            .expect("锁 si 后应能找到单字「司」");
        assert!(harness.session.select(si_char_idx).handled);
        assert!(harness.session.active(), "选首字「司」后应仍保留剩余数字 7464");
        assert!(
            harness.session.active_glide_stroke.is_some(),
            "拆选首字期间应保留 active_glide_stroke 直到整词拼完"
        );
        let qing_idx = harness
            .session
            .snapshot()
            .candidates
            .iter()
            .position(|c| c.word == "庆")
            .expect("剩余 7464 应能找到单字「庆」");
        let commit = harness.session.select(qing_idx);
        assert_eq!(commit.commit.as_deref(), Some("庆"));

        // 3) 验证校准器立即落盘并学到强纠错 `747464:司庆`
        let cal_path = harness.session.paths.user("nine_key_glide_calibration.json");
        assert!(cal_path.exists(), "拆选造词完成后应立即落盘校准文件");
        let cal = harness
            .session
            .glide_calibrator
            .as_ref()
            .expect("应已初始化 glide_calibrator");
        assert!(
            cal.word_bonus_for_path("747464", "司庆") > 0.4,
            "拆选合成「司庆」应以强纠错写入同轨迹定向偏好"
        );

        // 4) 再次滑行 747464：「司庆」应直接进入前 2 名
        assert!(harness.session.glide(&kb, &stroke).handled);
        let after_snap = harness.session.snapshot();
        let top2: Vec<&str> = after_snap
            .candidates
            .iter()
            .take(2)
            .map(|c| c.word.as_str())
            .collect();
        assert!(
            top2.contains(&"司庆"),
            "拆选造词 1 次后再次滑行 747464 应在前 2 槽直接看到「司庆」，实际前 5={:?}",
            after_snap
                .candidates
                .iter()
                .take(5)
                .map(|c| &c.word)
                .collect::<Vec<_>>()
        );
    }

    #[test]
    fn cut_corner_short_segment_does_not_trigger_false_dwell_and_repeat_bonus_never_turns_negative() {
        // 1) 模拟 80×49pt 九键上「鸡蛋 (54326)」24% 圆角切弯的匀速轨迹（每段 8 步 × 14ms = 112ms）：
        //    收紧 `DWELL_DETECT_RADIUS = 0.20`（~12.5pt）后，连续切角短边不得误触 `s.dwell`，避免误打 `+1.60` 跳过停顿罚分。
        let kb = nine_key_keyboard();
        let raw_knots: Vec<(f32, f32)> = [b'5', b'4', b'3', b'2', b'6']
            .iter()
            .map(|&d| kb.centers[DIGIT_REP_INDICES[usize::from(d - b'2')]])
            .collect();
        let mut cut_knots = raw_knots.clone();
        for i in 1..(raw_knots.len() - 1) {
            let prev = raw_knots[i - 1];
            let next = raw_knots[i + 1];
            let mx = (prev.0 + next.0) * 0.5;
            let my = (prev.1 + next.1) * 0.5;
            cut_knots[i] = (
                raw_knots[i].0 * 0.76 + mx * 0.24,
                raw_knots[i].1 * 0.76 + my * 0.24,
            );
        }
        let mut pts = Vec::new();
        let mut t_ms = 0u32;
        for (seg_idx, pair) in cut_knots.windows(2).enumerate() {
            for step in 0..=8usize {
                if seg_idx > 0 && step == 0 {
                    continue;
                }
                let f = step as f32 / 8.0;
                pts.push(GlidePoint {
                    x: pair[0].0 + (pair[1].0 - pair[0].0) * f,
                    y: pair[0].1 + (pair[1].1 - pair[0].1) * f,
                    time_ms: Some(t_ms),
                });
                t_ms += 14;
            }
        }
        let prep = build_nine_key_decoder(&kb, &pts, false, None).unwrap();
        assert!(
            prep.decoder.samples.iter().all(|s| !s.dwell),
            "匀速 24% 切角轨迹不应误触物理停顿 s.dwell"
        );

        // 2) 在中段键 3 上人工制造真实 150ms 停顿后，单音节 `match_syllable` 增量代价必须严格 > 0，绝不出现负成本重复环。
        let p4 = kb.centers[DIGIT_REP_INDICES[usize::from(b'4' - b'2')]];
        let p3 = kb.centers[DIGIT_REP_INDICES[usize::from(b'3' - b'2')]];
        let p6 = kb.centers[DIGIT_REP_INDICES[usize::from(b'6' - b'2')]];
        let mut dwell_pts = Vec::new();
        let mut dt = 0u32;
        for step in 0..=6usize {
            let f = step as f32 / 6.0;
            dwell_pts.push(GlidePoint {
                x: p4.0 + (p3.0 - p4.0) * f,
                y: p4.1 + (p3.1 - p4.1) * f,
                time_ms: Some(dt),
            });
            dt += 16;
        }
        for _ in 0..3 {
            dt += 55;
            dwell_pts.push(GlidePoint {
                x: p3.0,
                y: p3.1,
                time_ms: Some(dt),
            });
        }
        for step in 1..=6usize {
            let f = step as f32 / 6.0;
            dwell_pts.push(GlidePoint {
                x: p3.0 + (p6.0 - p3.0) * f,
                y: p3.1 + (p6.1 - p3.1) * f,
                time_ms: Some(dt),
            });
            dt += 16;
        }
        let dprep = build_nine_key_decoder(&kb, &dwell_pts, false, None).unwrap();
        let k3 = usize::from(b'3' - b'2');
        assert!(
            dprep.decoder.key_mid_repeat_evidence[k3] >= 0.9,
            "真实 165ms 停顿仍应产生强中段重键证据，实际={}",
            dprep.decoder.key_mid_repeat_evidence[k3]
        );
        let dwell_idx = dprep
            .decoder
            .samples
            .iter()
            .position(|s| s.dwell)
            .expect("真实 165ms 停顿应标记 s.dwell");
        let table = syllable_table();
        let mut scratch = MatchScratch::new();
        for syl in table.syllables.iter().filter(|s| s.keys[0] == k3 as u8) {
            let (kept, n) =
                dprep
                    .decoder
                    .match_syllable(syl, Some(k3), dwell_idx, f32::INFINITY, &mut scratch);
            for &(end_t, delta) in &kept[..n] {
                assert!(
                    delta > 0.0,
                    "中段停顿边界续接音节 {:?} (end_t={end_t}) 不得产生负增量代价: delta={delta}",
                    syl.digits
                );
            }
        }
    }

    #[cfg(test)]
    pub(in crate::nine_key) fn build_nine_key_decoder_for_test(
        keyboard: &GlideKeyboard,
        points: &[GlidePoint],
    ) -> NineKeyDecoder {
        build_nine_key_decoder(keyboard, points, false, None)
            .expect("测试轨迹应成功构建 NineKeyDecoder")
            .decoder
    }

    #[test]
    fn non_final_end_key_fallback_recovers_valid_chinese_final_while_preserving_nine() {
        let kb = nine_key_keyboard();
        // 轨迹末端精准落在无合法中文全拼韵尾的键 9（bit 7）上。
        let pts = stroke_digits(&kb, "489");
        let prep = build_nine_key_decoder(&kb, &pts, false, None).unwrap();
        let valid_final_mask: u8 = !((1u8 << 3) | (1u8 << 7));
        assert_ne!(
            prep.decoder.end_mask & (1u8 << 7),
            0,
            "原键 9 位应保留以不影响英文混输"
        );
        assert_ne!(
            prep.decoder.end_mask & valid_final_mask,
            0,
            "仅落于无中文韵尾的键 9 时，应自动补入邻近合法中文尾键（如 6 或 8）防空候选"
        );
        let last = prep.decoder.count - 1;
        let has_reachable_valid_final = (0..8usize).any(|k| {
            (prep.decoder.end_mask & valid_final_mask & (1u8 << k)) != 0
                && prep.decoder.reach[k].last() == Some(&last)
        });
        assert!(
            has_reachable_valid_final,
            "补入的合法尾键必须在 reach 中可达末尾采样点"
        );
    }

    #[test]
    fn preserve_non_compositional_order_keeps_existing_whole_words_stable() {
        let mk = |word: &str, score: f32| JointNineKeyCandidate {
            word: word.to_owned(),
            canonical_pinyin: String::new(),
            digits: String::new(),
            weight: 1000,
            geom_cost: 3.0,
            joint_score: score,
            fuzzy: false,
            is_oov_synthesized: false,
        };
        // 场景 A：空前文 ONNX 把既有整词「全面发展」翻到「软件大小」之前，应恢复原有非组合整词顺序。
        let pre_non_comp = vec![mk("软件大小", 1.0), mk("全面发展", 1.2)];
        let comp_words: HashSet<String> = ["软件发展".to_owned()].into_iter().collect();
        let mut ranked = vec![mk("全面发展", 0.5), mk("软件大小", 0.9), mk("软件发展", 1.1)];
        preserve_non_compositional_order(&mut ranked, &comp_words, pre_non_comp);
        let words: Vec<&str> = ranked.iter().map(|c| c.word.as_str()).collect();
        assert_eq!(words, vec!["软件大小", "全面发展", "软件发展"]);

        // 场景 B：空前文 ONNX 将 2+2 组合词「谷歌邮箱」评为首位时，组合词排位应完整保留。
        let pre_non_comp_b = vec![mk("关系正", 2.0), mk("换了一种", 2.2)];
        let comp_words_b: HashSet<String> = ["谷歌邮箱".to_owned()].into_iter().collect();
        let mut ranked_b = vec![mk("谷歌邮箱", 0.4), mk("换了一种", 1.5), mk("关系正", 1.8)];
        preserve_non_compositional_order(&mut ranked_b, &comp_words_b, pre_non_comp_b);
        let words_b: Vec<&str> = ranked_b.iter().map(|c| c.word.as_str()).collect();
        assert_eq!(words_b, vec!["谷歌邮箱", "关系正", "换了一种"]);
    }
}
