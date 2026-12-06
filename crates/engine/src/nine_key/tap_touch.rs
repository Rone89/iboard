//! 九键点按 `KeyTouch` 词格/尾段软纠错（独立模块，不向 `nine_key.rs` 堆叠核心逻辑）。
//!
//! 能力边界与安全护栏：
//! - 键心中央 56% 核心区（`|dx| ≤ 0.28 && |dy| ≤ 0.28`）严格不产生外圈擦边邻键；
//! - 支持未锁定整串以及**已锁定前缀之后的未锁定尾段**（`locked` 非空时先查完整组合整词，再做「已锁前缀 + 尾段纠错词」词格拼合）；
//! - 外圈擦边优先尝试置信度最高的 Top-2 擦边位；
//! - 在确有触屏落点（`has_tap_touch`）且主数字串缺少真实词库整词命中时，额外补齐九键高频**相邻两键倒序**（如 `64462 -> 64426`「你好」）与**误触重复数字去抖**（如 `644426 -> 64426`「你好」）；
//! - 多个候选竞争时结合个人上下文 `PersonalNgramStore` 择优。

use super::{open_dictionary, KeyGrid, NineKeySession, SyllablePrior, KEYPAD};
use crate::assets;
use crate::text::is_all_han;
use crate::touch::{KeyTouch, TOUCH_STEPS_PER_KEY};
use crate::types::{CandidateSource, SharedString, WordItem};
use crate::user_dictionary::ngram_store::PersonalNgramStore;

/// 某一位九键数字的外圈擦边邻键候选。
#[derive(Clone, Copy, Debug, PartialEq)]
pub(super) struct TapNeighbor {
    pub digit: u8,
    pub alt_digit: u8,
    /// `0.0..=1.0`，越靠近两键交界线置信度越高。
    pub confidence: f32,
}

/// 软纠错来源类型：外圈擦边优先于纯无擦边的倒序/去抖。
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum SwapKind {
    /// 键外圈明显偏向相邻数字键。
    Graze,
    /// 相邻两键顺序颠倒（仅在有触屏且原串无真实词库整词时触发）。
    Transposition,
    /// 误触重复同一数字键去抖（仅在有触屏且原串无真实词库整词时触发）。
    DuplicateDebounce,
}

#[derive(Clone, Debug, PartialEq)]
struct DigitSwapCandidate {
    alt_digits: String,
    confidence: f32,
    kind: SwapKind,
}

/// 标准九宫格 `2..=9` 的 3×3 逻辑网格坐标 `(col, row)`。
#[inline]
fn keypad_grid_pos(digit: u8) -> Option<(f32, f32)> {
    match digit {
        b'2' => Some((1.0, 0.0)),
        b'3' => Some((2.0, 0.0)),
        b'4' => Some((0.0, 1.0)),
        b'5' => Some((1.0, 1.0)),
        b'6' => Some((2.0, 1.0)),
        b'7' => Some((0.0, 2.0)),
        b'8' => Some((1.0, 2.0)),
        b'9' => Some((2.0, 2.0)),
        _ => None,
    }
}

/// 键心保护半宽：中央 56%（±0.28 键宽/高）永不触发外圈擦边邻键替代。
const CORE_PROTECT_HALF: f32 = 0.28;
/// 落点距邻键中心需小于此阈值（单位：九宫格键距）才算偏向该邻键。
const NEIGHBOR_REACH_MAX: f32 = 0.88;
/// 外圈擦边最多同时尝试的高置信位点数。
const MAX_GRAZE_SWAPS: usize = 2;
/// 倒序与去抖合计最多额外试探的数字串数，控制单键额外耗时 < 0.4 ms。
const MAX_STRUCTURAL_SWAPS: usize = 6;

/// 从 `KeyTouch` 相对偏移判断当前九键数字是否明显擦偏到某个相邻数字键。
pub(super) fn detect_grazed_neighbor(digit: u8, touch: KeyTouch) -> Option<TapNeighbor> {
    let (cx, cy) = keypad_grid_pos(digit)?;
    let dx = f32::from(touch.dx) / TOUCH_STEPS_PER_KEY;
    let dy = f32::from(touch.dy) / TOUCH_STEPS_PER_KEY;
    if dx.abs() <= CORE_PROTECT_HALF && dy.abs() <= CORE_PROTECT_HALF {
        return None;
    }
    let tx = cx + dx.clamp(-0.75, 0.75);
    let ty = cy + dy.clamp(-0.75, 0.75);
    let mut best: Option<(u8, f32)> = None;
    for cand in b'2'..=b'9' {
        if cand == digit {
            continue;
        }
        let Some((nx, ny)) = keypad_grid_pos(cand) else {
            continue;
        };
        if (nx - cx).abs() > 1.01 || (ny - cy).abs() > 1.01 {
            continue;
        }
        let dist = (tx - nx).hypot(ty - ny);
        if dist < NEIGHBOR_REACH_MAX && best.is_none_or(|(_, best_d)| dist < best_d) {
            best = Some((cand, dist));
        }
    }
    let (alt_digit, dist) = best?;
    let confidence = ((NEIGHBOR_REACH_MAX - dist) / 0.38).clamp(0.05, 1.0);
    Some(TapNeighbor {
        digit,
        alt_digit,
        confidence,
    })
}

/// 从当前未锁定数字串与逐位擦边记录中选出置信度最高的单键替换方案（兼容既有单测与调用）。
#[cfg(test)]
pub(super) fn pick_best_swap_digits(
    digits: &str,
    neighbors: &[Option<TapNeighbor>],
) -> Option<(String, f32)> {
    collect_graze_swaps(digits, neighbors)
        .into_iter()
        .next()
        .map(|cand| (cand.alt_digits, cand.confidence))
}

/// 收集最多 `MAX_GRAZE_SWAPS` 个按置信度降序排列的外圈擦边单键替换方案。
fn collect_graze_swaps(
    digits: &str,
    neighbors: &[Option<TapNeighbor>],
) -> Vec<DigitSwapCandidate> {
    if !(2..=8).contains(&digits.len()) || neighbors.len() != digits.len() {
        return Vec::new();
    }
    let mut ranked: Vec<(usize, TapNeighbor)> = neighbors
        .iter()
        .enumerate()
        .filter_map(|(i, item)| item.map(|n| (i, n)))
        .filter(|&(_, n)| n.confidence >= 0.20)
        .collect();
    ranked.sort_by(|a, b| {
        b.1.confidence
            .total_cmp(&a.1.confidence)
            .then_with(|| a.0.cmp(&b.0))
    });
    let mut out = Vec::with_capacity(MAX_GRAZE_SWAPS);
    for (pos, neighbor) in ranked {
        let mut bytes = digits.as_bytes().to_vec();
        if bytes.get(pos) != Some(&neighbor.digit) {
            continue;
        }
        bytes[pos] = neighbor.alt_digit;
        let Ok(alt) = String::from_utf8(bytes) else {
            continue;
        };
        if !out.iter().any(|c: &DigitSwapCandidate| c.alt_digits == alt) {
            out.push(DigitSwapCandidate {
                alt_digits: alt,
                confidence: neighbor.confidence,
                kind: SwapKind::Graze,
            });
            if out.len() >= MAX_GRAZE_SWAPS {
                break;
            }
        }
    }
    out
}

/// 收集九键快打相邻倒序与重复键去抖候选（仅在主串缺少真实词库整词且确有触屏输入时调用）。
fn collect_structural_swaps(
    digits: &str,
    existing: &[DigitSwapCandidate],
) -> Vec<DigitSwapCandidate> {
    let mut out = Vec::new();
    let bytes = digits.as_bytes();
    // 1. 相邻两键顺序颠倒（4..=8 位，如 `64462 -> 64426`「你好」）。
    if (4..=8).contains(&bytes.len()) {
        for i in 0..bytes.len().saturating_sub(1) {
            if bytes[i] == bytes[i + 1] {
                continue;
            }
            let mut swapped = bytes.to_vec();
            swapped.swap(i, i + 1);
            let Ok(alt) = String::from_utf8(swapped) else {
                continue;
            };
            if existing.iter().any(|c| c.alt_digits == alt)
                || out.iter().any(|c: &DigitSwapCandidate| c.alt_digits == alt)
            {
                continue;
            }
            out.push(DigitSwapCandidate {
                alt_digits: alt,
                confidence: 0.48,
                kind: SwapKind::Transposition,
            });
            if out.len() >= MAX_STRUCTURAL_SWAPS {
                return out;
            }
        }
    }
    // 2. 连续误触同一数字键去抖（5..=8 位，如 `644426 -> 64426`「你好」）。
    if (5..=8).contains(&bytes.len()) {
        let mut i = 0;
        while i + 1 < bytes.len() {
            if bytes[i] == bytes[i + 1] {
                let mut deduped = Vec::with_capacity(bytes.len() - 1);
                deduped.extend_from_slice(&bytes[..i]);
                deduped.extend_from_slice(&bytes[i + 1..]);
                if let Ok(alt) = String::from_utf8(deduped) {
                    if !existing.iter().any(|c| c.alt_digits == alt)
                        && !out.iter().any(|c: &DigitSwapCandidate| c.alt_digits == alt)
                    {
                        out.push(DigitSwapCandidate {
                            alt_digits: alt,
                            confidence: 0.45,
                            kind: SwapKind::DuplicateDebounce,
                        });
                        if out.len() >= MAX_STRUCTURAL_SWAPS {
                            return out;
                        }
                    }
                }
                while i + 1 < bytes.len() && bytes[i] == bytes[i + 1] {
                    i += 1;
                }
            }
            i += 1;
        }
    }
    out
}

/// 将一串 `2..=9` 数字切分为最多 `limit` 条覆盖全部数字的 `'` 分隔合法全拼音节串。
fn segment_alt_digits(
    digits: &str,
    table: &super::SpellingTable,
    prior: &SyllablePrior<'static>,
    limit: usize,
) -> Vec<String> {
    fn dfs(
        rest: &str,
        table: &super::SpellingTable,
        prior: &SyllablePrior<'static>,
        current: &mut Vec<String>,
        out: &mut Vec<String>,
        limit: usize,
    ) {
        if out.len() >= limit {
            return;
        }
        if rest.is_empty() {
            out.push(current.join("'"));
            return;
        }
        let mut spellings = Vec::new();
        let mut indices = Vec::new();
        table.spellings_for_into(rest, 0, None, prior, &mut spellings, &mut indices);
        // 仅展开高频前 4 个前缀音节，保证整个邻键软纠错在 < 0.4ms 内完成。
        for spelling in spellings.into_iter().take(4) {
            if spelling.len() > rest.len() {
                continue;
            }
            // 校验该音节确实编码到 `rest[..spelling.len()]`。
            let matches_prefix = spelling
                .bytes()
                .zip(rest.bytes())
                .all(|(b, d)| b.is_ascii_lowercase() && KEYPAD[usize::from(b - b'a')] == d);
            if !matches_prefix {
                continue;
            }
            current.push(spelling.clone());
            dfs(&rest[spelling.len()..], table, prior, current, out, limit);
            current.pop();
            if out.len() >= limit {
                return;
            }
        }
    }
    let mut current = Vec::new();
    let mut out = Vec::new();
    dfs(digits, table, prior, &mut current, &mut out, limit);
    out
}

struct RescueMatch {
    word: String,
    canonical_pinyin: String,
    weight: i64,
    effective_score: i64,
    confidence: f32,
    kind: SwapKind,
    source: CandidateSource,
}

impl NineKeySession {
    /// 九键点按软纠错：覆盖未锁整串与已锁前缀后的未锁尾段，融合外圈擦边（Top-2）、
    /// 触屏相邻倒序、重复键去抖、词格前缀拼合及个人上下文微调。
    pub(super) fn merge_soft_tap_neighbor_candidates(&mut self) {
        if self.grid != KeyGrid::NineKey
            || self.english_only
            || !self.pinyin
            || !self.splits.is_empty()
            || self.initial.is_some()
            || self.browse_spelling.is_some()
            || self.single_character
            || self.single_character_only
            || !self.strokes.is_empty()
        {
            return;
        }
        let locked_length = self.locked_length();
        if locked_length >= self.digits.len() || self.digits.len() > 14 {
            return;
        }
        let tail_digits = &self.digits[locked_length..];
        if !(2..=8).contains(&tail_digits.len()) || self.tap_neighbors.len() != self.digits.len() {
            return;
        }
        let tail_neighbors = &self.tap_neighbors[locked_length..];
        let digit_len = self.digits.len();

        // 仅将真实词库/用户整词计作主数字串的整词命中；单字拼句不阻挡高置信邻键整词纠错。
        let raw_full_weight: Option<i64> = self
            .candidates
            .iter()
            .filter(|c| {
                c.pinyin.len() == digit_len
                    && !matches!(
                        c.source,
                        CandidateSource::Generated
                            | CandidateSource::NeuralKeyboard
                            | CandidateSource::EnglishDictionary
                    )
                    && is_all_han(&c.word)
            })
            .map(|c| c.weight)
            .max();

        let mut swaps = collect_graze_swaps(tail_digits, tail_neighbors);
        if self.has_tap_touch && raw_full_weight.is_none() {
            // 若用户存在显著个人误触习惯（同位删改 >= 3 次且占优），主串无真实词库整词时补充最多 2 条脱敏习惯替代。
            if self.learning {
                let path = self.paths.user(super::tap_adapt::TAP_ADAPT_FILE);
                let adapt = self
                    .tap_adapt
                    .get_or_insert_with(|| super::tap_adapt::NineKeyTapAdapt::load(&path));
                let mut habit_added = 0usize;
                let tail_bytes = tail_digits.as_bytes();
                for (pos, &digit) in tail_bytes.iter().enumerate() {
                    if habit_added >= 2 {
                        break;
                    }
                    let Some((alt_digit, conf)) = adapt.preferred_alt(digit) else {
                        continue;
                    };
                    let mut bytes = tail_bytes.to_vec();
                    bytes[pos] = alt_digit;
                    if let Ok(alt) = String::from_utf8(bytes) {
                        if !swaps.iter().any(|c| c.alt_digits == alt) {
                            swaps.push(DigitSwapCandidate {
                                alt_digits: alt,
                                confidence: conf,
                                kind: SwapKind::Graze,
                            });
                            habit_added += 1;
                        }
                    }
                }
            }
            let structural = collect_structural_swaps(tail_digits, &swaps);
            swaps.extend(structural);
        }
        if swaps.is_empty() {
            return;
        }

        let table = self.grid.spelling_table();
        let prior = self
            .prior
            .get_or_insert_with(|| SyllablePrior::shipped(table));

        let locked_key = if self.locked.is_empty() {
            String::new()
        } else {
            self.locked.join("'")
        };

        // 收集各替代数字串对应的全拼读音键（有已锁前缀时同时准备整串键与尾段键以便回退词格拼合）。
        let mut combined_keys: Vec<String> = Vec::new();
        let mut tail_only_keys: Vec<String> = Vec::new();
        let mut swap_keys: Vec<(usize, Vec<String>)> = Vec::with_capacity(swaps.len());
        for (idx, swap) in swaps.iter().enumerate() {
            let limit = if swap.kind == SwapKind::Graze { 8 } else { 4 };
            let segs = segment_alt_digits(&swap.alt_digits, table, prior, limit);
            if segs.is_empty() {
                continue;
            }
            for seg in &segs {
                if locked_key.is_empty() {
                    if !combined_keys.contains(seg) {
                        combined_keys.push(seg.clone());
                    }
                } else {
                    let full = format!("{locked_key}'{seg}");
                    if !combined_keys.contains(&full) {
                        combined_keys.push(full);
                    }
                    if !tail_only_keys.contains(seg) {
                        tail_only_keys.push(seg.clone());
                    }
                }
            }
            swap_keys.push((idx, segs));
        }
        if swap_keys.is_empty() {
            return;
        }

        if self.dictionary.is_none() {
            let dict_options = self.dictionary_options();
            self.dictionary = Some(open_dictionary(&self.paths, dict_options));
        }
        let Some(dictionary) = self.dictionary.as_ref() else {
            return;
        };
        let exact_combined = dictionary.exact_rows_for_keys(&combined_keys, 2);
        let exact_tail = if tail_only_keys.is_empty() {
            std::collections::HashMap::new()
        } else {
            dictionary.exact_rows_for_keys(&tail_only_keys, 2)
        };
        let offensive = dictionary.offensive_words();

        // 若有已锁前缀，提取已锁部分最优词面以支持「已锁前缀 + 纠错尾段」词格拼合。
        let locked_prefix_word: Option<String> = if locked_key.is_empty() {
            None
        } else {
            let locked_syllable_count = self.locked.len();
            self.candidates
                .first()
                .filter(|c| is_all_han(&c.word) && c.word.chars().count() >= locked_syllable_count)
                .map(|c| c.word.chars().take(locked_syllable_count).collect::<String>())
                .or_else(|| {
                    dictionary
                        .exact_rows_for_keys(std::slice::from_ref(&locked_key), 1)
                        .get(&locked_key)
                        .and_then(|rows| rows.first())
                        .filter(|row| is_all_han(&row.value))
                        .map(|row| row.value.clone())
                })
        };

        // 结合个人上下文二元记忆为贴合前文的纠错候选提供温和加分。
        let personal_boosts: Vec<(String, u64)> = if self.personal_context
            && !self.rescoring_context.trim().is_empty()
        {
            let journal = self.paths.user(assets::USER_JOURNAL);
            PersonalNgramStore::for_journal(&journal).next_words(self.rescoring_context.trim(), 12)
        } else {
            Vec::new()
        };
        let context_boost_for = |word: &str| -> i64 {
            personal_boosts
                .iter()
                .find(|(next, _)| next == word)
                .map_or(0, |(_, count)| ((*count).min(20) as i64) * 40_000)
        };

        let mut best: Option<RescueMatch> = None;
        let mut consider = |candidate: RescueMatch| {
            let better = best.as_ref().is_none_or(|old| {
                // 外圈擦边优先于纯结构倒序/去抖；同类型按综合分（词频 + 上下文加分）降序。
                let old_is_graze = old.kind == SwapKind::Graze;
                let new_is_graze = candidate.kind == SwapKind::Graze;
                match (new_is_graze, old_is_graze) {
                    (true, false) => true,
                    (false, true) => false,
                    _ => candidate.effective_score > old.effective_score,
                }
            });
            if better {
                best = Some(candidate);
            }
        };

        for (swap_idx, segs) in &swap_keys {
            let swap = &swaps[*swap_idx];
            for seg in segs {
                let full_key = if locked_key.is_empty() {
                    seg.clone()
                } else {
                    format!("{locked_key}'{seg}")
                };
                if let Some(rows) = exact_combined.get(&full_key) {
                    for row in rows {
                        if !is_all_han(&row.value)
                            || offensive.is_offensive(&row.value)
                            || self
                                .candidates
                                .iter()
                                .any(|existing| existing.word.as_ref() == row.value.as_str())
                        {
                            continue;
                        }
                        let effective = row.weight.saturating_add(context_boost_for(&row.value));
                        consider(RescueMatch {
                            word: row.value.clone(),
                            canonical_pinyin: full_key.clone(),
                            weight: row.weight,
                            effective_score: effective,
                            confidence: swap.confidence,
                            kind: swap.kind,
                            source: CandidateSource::Database,
                        });
                    }
                }
                // 已锁前缀 + 未锁尾段未命中单条完整整词时，尝试词格拼合（如已锁「我」+ 擦偏「你好」→「我你好」/「我要去」）。
                if let Some(ref prefix_word) = locked_prefix_word {
                    if let Some(rows) = exact_tail.get(seg) {
                        for row in rows {
                            if !is_all_han(&row.value) || offensive.is_offensive(&row.value) {
                                continue;
                            }
                            let composed = format!("{prefix_word}{}", row.value);
                            if offensive.is_offensive(&composed)
                                || self
                                    .candidates
                                    .iter()
                                    .any(|existing| existing.word.as_ref() == composed.as_str())
                            {
                                continue;
                            }
                            // 拼合词略微低于同权真实整词，优先真实整词。
                            let effective = (row.weight * 3 / 4)
                                .saturating_add(context_boost_for(&row.value));
                            consider(RescueMatch {
                                word: composed,
                                canonical_pinyin: full_key.clone(),
                                weight: row.weight,
                                effective_score: effective,
                                confidence: swap.confidence,
                                kind: swap.kind,
                                source: CandidateSource::Generated,
                            });
                        }
                    }
                }
            }
        }

        let Some(matched) = best else {
            return;
        };

        let insert_at = match (matched.kind, raw_full_weight) {
            (SwapKind::Graze, None) if matched.weight >= 80_000 => {
                if matched.confidence >= 0.45 && matched.weight >= 250_000 {
                    0
                } else {
                    1.min(self.candidates.len())
                }
            }
            (SwapKind::Graze, Some(w_raw))
                if matched.confidence >= 0.35
                    && matched.weight >= 300_000
                    && matched.weight >= w_raw.saturating_mul(6) =>
            {
                // 原始数字已有有效整词时绝不顶替第 1 槽，只温和放到第 2 槽供一键点选。
                1.min(self.candidates.len())
            }
            (SwapKind::Transposition, None) if matched.weight >= 180_000 => {
                // 主数字串没有完整真实词典整词且无覆盖整句时进首位，否则保守落次位。
                let has_full_sentence = self
                    .candidates
                    .first()
                    .is_some_and(|c| c.pinyin.len() == digit_len && is_all_han(&c.word));
                if !has_full_sentence || matched.weight >= 350_000 {
                    0
                } else {
                    1.min(self.candidates.len())
                }
            }
            (SwapKind::DuplicateDebounce, None) if matched.weight >= 200_000 => {
                let has_full_sentence = self
                    .candidates
                    .first()
                    .is_some_and(|c| c.pinyin.len() == digit_len && is_all_han(&c.word));
                if !has_full_sentence || matched.weight >= 350_000 {
                    0
                } else {
                    1.min(self.candidates.len())
                }
            }
            _ => return,
        };

        let mut item = WordItem::new(
            &self.digits,
            &matched.word,
            matched.weight,
            matched.source,
            &matched.canonical_pinyin,
        );
        item.corrected_from = SharedString::from(self.digits.as_str());
        item.touch_supported = true;
        self.candidates.insert(insert_at, item);
        if !self.contests.is_empty() && insert_at <= self.contests.len() {
            self.contests.insert(insert_at, 0);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn make_touch(dx_ratio: f32, dy_ratio: f32) -> KeyTouch {
        KeyTouch {
            dx: (dx_ratio * TOUCH_STEPS_PER_KEY).round() as i8,
            dy: (dy_ratio * TOUCH_STEPS_PER_KEY).round() as i8,
            copy: 0,
        }
    }

    fn test_paths_with_sql(sql: &str) -> (tempfile::TempDir, crate::RuntimePaths) {
        let dir = tempfile::tempdir().unwrap();
        let resources = dir.path().join("res");
        std::fs::create_dir_all(&resources).unwrap();
        let db = resources.join("msime-pinyin.db");
        let conn = rusqlite::Connection::open(&db).unwrap();
        conn.execute_batch(sql).unwrap();
        drop(conn);
        let paths = crate::RuntimePaths {
            dictionaries: resources.clone(),
            resources,
            user_data: dir.path().join("user"),
            cache: dir.path().join("cache"),
        };
        (dir, paths)
    }

    #[test]
    fn center_taps_never_produce_neighbor() {
        assert!(detect_grazed_neighbor(b'5', make_touch(0.0, 0.0)).is_none());
        assert!(detect_grazed_neighbor(b'5', make_touch(0.25, -0.20)).is_none());
    }

    #[test]
    fn outer_edge_graze_identifies_closest_neighbor() {
        let right = detect_grazed_neighbor(b'5', make_touch(0.45, 0.0)).unwrap();
        assert_eq!(right.alt_digit, b'6');
        assert!(right.confidence > 0.5);

        let up = detect_grazed_neighbor(b'5', make_touch(0.0, -0.42)).unwrap();
        assert_eq!(up.alt_digit, b'2');
        assert!(up.confidence > 0.5);
    }

    #[test]
    fn pick_best_swap_replaces_highest_confidence_digit() {
        let neighbors = vec![
            detect_grazed_neighbor(b'5', make_touch(0.45, 0.0)), // 5 -> 6
            None,
            None,
            None,
            None,
        ];
        let (alt, conf) = pick_best_swap_digits("54426", &neighbors).unwrap();
        assert_eq!(alt, "64426");
        assert!(conf > 0.5);
    }

    #[test]
    fn collect_graze_swaps_returns_top_two_positions() {
        let neighbors = vec![
            detect_grazed_neighbor(b'5', make_touch(0.40, 0.0)), // 5 -> 6
            None,
            None,
            None,
            detect_grazed_neighbor(b'5', make_touch(0.46, 0.0)), // 5 -> 6（置信度更高）
        ];
        let swaps = collect_graze_swaps("54425", &neighbors);
        assert_eq!(swaps.len(), 2);
        assert_eq!(swaps[0].alt_digits, "54426");
        assert_eq!(swaps[1].alt_digits, "64425");
    }

    #[test]
    fn nine_key_soft_tap_rescues_grazed_digit_when_raw_digits_miss_whole_word() {
        let (_dir, paths) = test_paths_with_sql(
            "CREATE TABLE tbl_2_n(key TEXT,jp TEXT,value TEXT,weight INTEGER);
             INSERT INTO tbl_2_n VALUES('ni''hao','nh','你好',500000);
             CREATE TABLE tbl_1_l(key TEXT,jp TEXT,value TEXT,weight INTEGER);
             INSERT INTO tbl_1_l VALUES('li','l','里',100000);
             CREATE TABLE tbl_1_h(key TEXT,jp TEXT,value TEXT,weight INTEGER);
             INSERT INTO tbl_1_h VALUES('hao','h','好',100000);",
        );
        let mut session = NineKeySession::new(
            &paths,
            false,
            Default::default(),
            Default::default(),
            Default::default(),
            true,
            false,
        );
        // 精准点按 54426（无擦边）不应凭空冒出「你好」。
        for &d in b"54426" {
            session.character_with_touch(d, Some(make_touch(0.0, 0.0)));
        }
        assert!(
            !session.candidates.iter().any(|c| c.word.as_ref() == "你好"),
            "精准按 54426 不应误纠成你好: {:?}",
            session
                .candidates
                .iter()
                .map(|c| c.word.as_ref())
                .collect::<Vec<_>>()
        );

        // 首键 5 明显偏向右侧 6（dx=+0.45）时，自动把高频整词「你好」拉进候选首位且点击完整消码上屏。
        session.command(crate::types::Command::Cancel);
        session.character_with_touch(b'5', Some(make_touch(0.45, 0.0)));
        for &d in b"4426" {
            session.character_with_touch(d, Some(make_touch(0.0, 0.0)));
        }
        assert_eq!(
            session.candidates.first().map(|c| c.word.as_ref()),
            Some("你好")
        );
        let picked = session.select(0);
        assert_eq!(picked.commit.as_deref(), Some("你好"));
        assert!(!session.active());
    }

    #[test]
    fn nine_key_soft_tap_rescues_unlocked_tail_after_locked_prefix() {
        let (_dir, paths) = test_paths_with_sql(
            "CREATE TABLE tbl_1_w(key TEXT,jp TEXT,value TEXT,weight INTEGER);
             INSERT INTO tbl_1_w VALUES('wo','w','我',900000);
             CREATE TABLE tbl_2_n(key TEXT,jp TEXT,value TEXT,weight INTEGER);
             INSERT INTO tbl_2_n VALUES('ni''hao','nh','你好',500000);
             CREATE TABLE tbl_3_w(key TEXT,jp TEXT,value TEXT,weight INTEGER);
             INSERT INTO tbl_3_w VALUES('wo''ni''hao','wnh','我你好',450000);
             CREATE TABLE tbl_1_l(key TEXT,jp TEXT,value TEXT,weight INTEGER);
             INSERT INTO tbl_1_l VALUES('li','l','里',100000);
             CREATE TABLE tbl_1_h(key TEXT,jp TEXT,value TEXT,weight INTEGER);
             INSERT INTO tbl_1_h VALUES('hao','h','好',100000);",
        );
        let mut session = NineKeySession::new(
            &paths,
            false,
            Default::default(),
            Default::default(),
            Default::default(),
            true,
            false,
        );
        // 先输入 96 并锁定首音节 `wo`。
        for &d in b"96" {
            session.character_with_touch(d, Some(make_touch(0.0, 0.0)));
        }
        let wo_idx = session
            .spellings
            .iter()
            .position(|s| s == "wo")
            .expect("96 应含 wo 读音");
        assert!(session.choose_spelling(wo_idx).handled);
        // 接着在尾段输入 54426，其中首键 5 偏向右侧 6。
        session.character_with_touch(b'5', Some(make_touch(0.45, 0.0)));
        for &d in b"4426" {
            session.character_with_touch(d, Some(make_touch(0.0, 0.0)));
        }
        assert!(
            session.candidates.iter().take(2).any(|c| c.word.as_ref() == "我你好"),
            "锁定前缀后的擦边尾段应救回完整整词: {:?}",
            session
                .candidates
                .iter()
                .take(4)
                .map(|c| c.word.as_ref())
                .collect::<Vec<_>>()
        );
    }

    #[test]
    fn nine_key_touch_mode_rescues_transposition_and_duplicate_digit() {
        let (_dir, paths) = test_paths_with_sql(
            "CREATE TABLE tbl_2_n(key TEXT,jp TEXT,value TEXT,weight INTEGER);
             INSERT INTO tbl_2_n VALUES('ni''hao','nh','你好',500000);
             CREATE TABLE tbl_1_n(key TEXT,jp TEXT,value TEXT,weight INTEGER);
             INSERT INTO tbl_1_n VALUES('ni','n','你',400000);",
        );
        let mut session = NineKeySession::new(
            &paths,
            false,
            Default::default(),
            Default::default(),
            Default::default(),
            true,
            false,
        );

        // 1. 触屏相邻两键倒序：`64462` -> `64426`「你好」。
        for &d in b"64462" {
            session.character_with_touch(d, Some(make_touch(0.0, 0.0)));
        }
        assert_eq!(
            session.candidates.first().map(|c| c.word.as_ref()),
            Some("你好")
        );

        // 2. 触屏误触重复键去抖：`644426` -> `64426`「你好」。
        session.command(crate::types::Command::Cancel);
        for &d in b"644426" {
            session.character_with_touch(d, Some(make_touch(0.0, 0.0)));
        }
        assert_eq!(
            session.candidates.first().map(|c| c.word.as_ref()),
            Some("你好")
        );

        // 3. 无触点（纯桌面/回归路径）绝不介入。
        session.command(crate::types::Command::Cancel);
        for &d in b"64462" {
            session.character_with_touch(d, None);
        }
        assert!(!session.candidates.iter().any(|c| c.word.as_ref() == "你好"));
    }

    #[test]
    fn nine_key_tap_adapt_learns_repeated_adjacent_backspace_correction_and_rescues_word() {
        let (_dir, paths) = test_paths_with_sql(
            "CREATE TABLE tbl_2_n(key TEXT,jp TEXT,value TEXT,weight INTEGER);
             INSERT INTO tbl_2_n VALUES('ni''hao','nh','你好',600000);",
        );
        // 关闭学习（learning = false）时绝不记录个人误触习惯。
        let mut no_learn = NineKeySession::new(
            &paths,
            false,
            Default::default(),
            Default::default(),
            Default::default(),
            true,
            false,
        );
        for _ in 0..3 {
            no_learn.character_with_touch(b'5', Some(make_touch(0.0, 0.0)));
            no_learn.command(crate::types::Command::Backspace);
            no_learn.character_with_touch(b'6', Some(make_touch(0.0, 0.0)));
            no_learn.command(crate::types::Command::Cancel);
        }
        for &d in b"54426" {
            no_learn.character_with_touch(d, Some(make_touch(0.0, 0.0)));
        }
        assert!(!no_learn.candidates.iter().any(|c| c.word.as_ref() == "你好"));

        // 开启学习（learning = true）后，连续 3 次在首位误按 `5` -> 退格 -> 改按相邻键 `6`，建立 `5 -> 6` 个人误触习惯。
        let mut session = NineKeySession::new(
            &paths,
            true,
            Default::default(),
            Default::default(),
            Default::default(),
            true,
            false,
        );
        for _ in 0..3 {
            session.character_with_touch(b'5', Some(make_touch(0.0, 0.0)));
            session.command(crate::types::Command::Backspace);
            session.character_with_touch(b'6', Some(make_touch(0.0, 0.0)));
            session.command(crate::types::Command::Cancel);
        }
        // 56% 键心区本身仍严格不生成外圈擦边邻键。
        assert!(detect_grazed_neighbor(b'5', make_touch(0.10, 0.0)).is_none());

        // 随后在触屏模式下误输 `54426`（主串无词典整词），依靠学习到的 `5 -> 6` 习惯救回「你好」。
        for &d in b"54426" {
            session.character_with_touch(d, Some(make_touch(0.0, 0.0)));
        }
        assert!(
            session.candidates.iter().take(2).any(|c| c.word.as_ref() == "你好"),
            "已学习的 5->6 习惯应在主串失配时救回「你好」，实际: {:?}",
            session
                .candidates
                .iter()
                .take(4)
                .map(|c| c.word.as_ref())
                .collect::<Vec<_>>()
        );
    }
}
