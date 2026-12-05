//! 九键点按 `KeyTouch` 外圈邻键软纠错（独立模块，不向 `nine_key.rs` 堆叠核心逻辑）。
//!
//! - 键心中央 56% 核心区（`|dx| ≤ 0.28 && |dy| ≤ 0.28`）严格零干预；
//! - 仅当手指擦到九宫格 `2–9` 按键外圈（> 0.28 键宽/高）且主数字串无整词命中或邻键整词频度呈压倒优势时，
//!   在候选栏温和插入 1–2 个高置信邻键替代整词（不破坏无触点/精准点按的原结果）。

use super::{open_dictionary, KeyGrid, NineKeySession, SyllablePrior, KEYPAD};
use crate::text::is_all_han;
use crate::touch::{KeyTouch, TOUCH_STEPS_PER_KEY};
use crate::types::{CandidateSource, SharedString, WordItem};

/// 某一位九键数字的外圈擦边邻键候选。
#[derive(Clone, Copy, Debug, PartialEq)]
pub(super) struct TapNeighbor {
    pub digit: u8,
    pub alt_digit: u8,
    /// `0.0..=1.0`，越靠近两键交界线置信度越高。
    pub confidence: f32,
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

/// 键心保护半宽：中央 56%（±0.28 键宽/高）永不触发邻键替代。
const CORE_PROTECT_HALF: f32 = 0.28;
/// 落点距邻键中心需小于此阈值（单位：九宫格键距）才算偏向该邻键。
const NEIGHBOR_REACH_MAX: f32 = 0.88;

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

/// 从当前未锁定数字串与逐位擦边记录中选出置信度最高的单键替换方案。
pub(super) fn pick_best_swap_digits(
    digits: &str,
    neighbors: &[Option<TapNeighbor>],
) -> Option<(String, f32)> {
    if !(2..=8).contains(&digits.len()) || neighbors.len() != digits.len() {
        return None;
    }
    let (pos, best) = neighbors
        .iter()
        .enumerate()
        .filter_map(|(i, item)| item.map(|n| (i, n)))
        .filter(|&(_, n)| n.confidence >= 0.20)
        .max_by(|a, b| a.1.confidence.total_cmp(&b.1.confidence))?;
    let mut bytes = digits.as_bytes().to_vec();
    if bytes.get(pos) != Some(&best.digit) {
        return None;
    }
    bytes[pos] = best.alt_digit;
    let alt = String::from_utf8(bytes).ok()?;
    Some((alt, best.confidence))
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
        // 仅展开高频前 4 个前缀音节，保证整个邻键软纠错在 < 0.3ms 内完成。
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

impl NineKeySession {
    /// 当九键点按存在外圈擦边落点时，为最高置信度擦边位查询单键替换整词并在高置信条件下温和插入候选栏（第 1 或第 2 槽）。
    pub(super) fn merge_soft_tap_neighbor_candidates(&mut self) {
        if self.grid != KeyGrid::NineKey
            || self.english_only
            || !self.pinyin
            || !self.locked.is_empty()
            || !self.splits.is_empty()
            || self.initial.is_some()
            || self.browse_spelling.is_some()
            || self.single_character
            || self.single_character_only
            || !self.strokes.is_empty()
        {
            return;
        }
        let Some((alt_digits, confidence)) =
            pick_best_swap_digits(&self.digits, &self.tap_neighbors)
        else {
            return;
        };
        let digit_len = self.digits.len();
        // 仅将真实词库/用户整词计作主数字串的整词命中；由单字拼出的 `Generated`/`NeuralKeyboard` 整句（如 `54426 -> 里好`）不挡住高置信邻键整词纠错。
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
        let table = self.grid.spelling_table();
        let prior = self
            .prior
            .get_or_insert_with(|| SyllablePrior::shipped(table));
        let alt_keys = segment_alt_digits(&alt_digits, table, prior, 8);
        if alt_keys.is_empty() {
            return;
        }
        if self.dictionary.is_none() {
            let dict_options = self.dictionary_options();
            self.dictionary = Some(open_dictionary(&self.paths, dict_options));
        }
        let Some(dictionary) = self.dictionary.as_ref() else {
            return;
        };
        let exact_map = dictionary.exact_rows_for_keys(&alt_keys, 2);
        let offensive = dictionary.offensive_words();
        let mut best_alt: Option<(String, String, i64)> = None;
        for key in &alt_keys {
            let Some(rows) = exact_map.get(key) else {
                continue;
            };
            for row in rows {
                if !is_all_han(&row.value) || offensive.is_offensive(&row.value) {
                    continue;
                }
                if self.candidates.iter().any(|existing| existing.word.as_ref() == row.value.as_str()) {
                    continue;
                }
                if best_alt.as_ref().is_none_or(|b| row.weight > b.2) {
                    best_alt = Some((row.value.clone(), key.clone(), row.weight));
                }
            }
        }
        let Some((word, canonical_pinyin, weight)) = best_alt else {
            return;
        };
        let insert_at = match raw_full_weight {
            None if weight >= 80_000 => {
                if confidence >= 0.45 && weight >= 250_000 {
                    0
                } else {
                    1.min(self.candidates.len())
                }
            }
            Some(w_raw)
                if confidence >= 0.35
                    && weight >= 300_000
                    && weight >= w_raw.saturating_mul(6) =>
            {
                // 原始数字已有有效整词时绝不顶替第 1 槽，只温和放到第 2 槽供一键点选。
                1.min(self.candidates.len())
            }
            _ => return,
        };
        let mut item = WordItem::new(
            &self.digits,
            &word,
            weight,
            CandidateSource::Database,
            &canonical_pinyin,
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

    #[test]
    fn center_taps_never_produce_neighbor() {
        assert!(detect_grazed_neighbor(b'5', make_touch(0.0, 0.0)).is_none());
        assert!(detect_grazed_neighbor(b'5', make_touch(0.25, -0.20)).is_none());
    }

    #[test]
    fn outer_edge_graze_identifies_closest_neighbor() {
        // 按 `5` 偏右边缘 -> 邻键 `6`。
        let right = detect_grazed_neighbor(b'5', make_touch(0.45, 0.0)).unwrap();
        assert_eq!(right.alt_digit, b'6');
        assert!(right.confidence > 0.5);

        // 按 `5` 偏上边缘 -> 邻键 `2`。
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
    fn nine_key_soft_tap_rescues_grazed_digit_when_raw_digits_miss_whole_word() {
        let dir = tempfile::tempdir().unwrap();
        let resources = dir.path().join("res");
        std::fs::create_dir_all(&resources).unwrap();
        let db = resources.join("msime-pinyin.db");
        let conn = rusqlite::Connection::open(&db).unwrap();
        conn.execute_batch(
            "CREATE TABLE tbl_2_n(key TEXT,jp TEXT,value TEXT,weight INTEGER);
             INSERT INTO tbl_2_n VALUES('ni''hao','nh','你好',500000);
             CREATE TABLE tbl_1_l(key TEXT,jp TEXT,value TEXT,weight INTEGER);
             INSERT INTO tbl_1_l VALUES('li','l','里',100000);
             CREATE TABLE tbl_1_h(key TEXT,jp TEXT,value TEXT,weight INTEGER);
             INSERT INTO tbl_1_h VALUES('hao','h','好',100000);",
        )
        .unwrap();
        drop(conn);
        let paths = crate::RuntimePaths {
            dictionaries: resources.clone(),
            resources,
            user_data: dir.path().join("user"),
            cache: dir.path().join("cache"),
        };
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
            session.candidates.iter().map(|c| c.word.as_ref()).collect::<Vec<_>>()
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
}
