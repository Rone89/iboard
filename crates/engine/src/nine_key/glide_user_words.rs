//! 个人词库（用户自造词与调频词）的九键滑行直评索引。
//!
//! 从当前会话的 `msime_user.db`（`user_dictionary_operations`）按 `MAX(rowid)` O(1) 水位戳惰性同步，
//! 将用户自造人名、专有名词或高频短语直接投影为九键数字串与折叠路径，
//! 复用精确单调 DP + SHARK2 圆角双通道直评，使不在静态 `msime-glide.bin` 中的个人词也能一笔九键滑出。

use std::collections::{HashMap, HashSet};
use std::path::Path;

use super::glide::{NineKeyDecoder, END_REPEAT_LOOP_BONUS, START_REPEAT_LOOP_BONUS};
use super::glide_lexicon::{
    collapsed_arc_mismatch_penalty, has_same_key_single_key_tail_syllable, pack_collapsed_keys,
    score_collapsed_path_dual, NineKeyLexiconHit, ShapeContext, LEX_ENDPOINT_REACH, LEX_REACH,
};
use super::KEYPAD;
use crate::pinyin::glide::{quanpin_syllable_keys, MAX_GLIDE_LETTERS};
use crate::user_dictionary::journal::open_journal;

/// 每次九键滑行最多纳入直评的个人词条数（按近期写入优先）。
const MAX_USER_GLIDE_ENTRIES: usize = 1024;
/// 单次滑行个人词直评返回上限。
const MAX_USER_GLIDE_HITS: usize = 16;
/// 与 `glide_lexicon.rs` 保持同尺度的结构成本与超额隐藏重键罚分。
const USER_SYLLABLE_COST: f32 = 0.32;
const USER_EXCESS_REPEAT_COST: f32 = 0.24;

#[derive(Debug, Clone)]
struct NineKeyUserGlideEntry {
    pinyin_key: String,
    digits: String,
    collapsed: Vec<u8>,
    packed: u64,
    first_key: u8,
    last_key: u8,
    key_mask: u8,
    syl_count: usize,
    starts_with_repeat: bool,
    ends_with_repeat: bool,
}

/// 绑定在 `NineKeySession` 上的个人词九键滑行直评缓存。
#[derive(Debug, Default)]
pub(super) struct NineKeyUserGlideCache {
    /// 上次同步时 `user_dictionary_operations` 的最大 `rowid`（`0` 表示尚未同步或空表）。
    last_rowid: i64,
    entries: Vec<NineKeyUserGlideEntry>,
    /// 当前存活的个人词规范拼音键集合（O(1) 判定是否为用户词读音）。
    active_keys: HashSet<String>,
    /// 当前存活的个人词 `(pinyin_key, word)` 集合（O(1) 豁免静态 `word_trie` 惩罚）。
    active_pairs: HashSet<(String, String)>,
}

impl NineKeyUserGlideCache {
    /// O(1) 判断给定规范拼音键是否包含存活的个人自造词。
    #[inline]
    pub(super) fn contains_key(&self, pinyin_key: &str) -> bool {
        !self.active_keys.is_empty() && self.active_keys.contains(pinyin_key)
    }

    /// O(1) 判断 `(pinyin_key, word)` 是否为当前存活的个人自造词。
    #[inline]
    pub(super) fn contains_word(&self, pinyin_key: &str, word: &str) -> bool {
        !self.active_pairs.is_empty()
            && self
                .active_pairs
                .contains(&(pinyin_key.to_owned(), word.to_owned()))
    }

    /// 当用户日志 `MAX(rowid)` 变化时增量刷新个人词九键折叠路径表；无写入时 O(1) 跳过。
    fn sync(&mut self, journal_path: &Path) {
        if journal_path.as_os_str().is_empty() || !journal_path.exists() {
            self.last_rowid = 0;
            self.entries.clear();
            self.active_keys.clear();
            self.active_pairs.clear();
            return;
        }
        let Ok(conn) = open_journal(journal_path) else {
            return;
        };
        let current_rowid: i64 = conn
            .query_row(
                "SELECT COALESCE(MAX(rowid), 0) FROM user_dictionary_operations",
                [],
                |row| row.get(0),
            )
            .unwrap_or(0);
        if current_rowid == self.last_rowid {
            return;
        }
        self.last_rowid = current_rowid;
        self.entries.clear();
        self.active_keys.clear();
        self.active_pairs.clear();
        if current_rowid == 0 {
            return;
        }

        // 按最新写入倒序读取，支持对已删除（`operation == 'delete'`）条目的墓碑屏蔽，同时记录存活的 `(pinyin_key, value)`。
        let Ok(mut stmt) = conn.prepare(
            "SELECT key, value, operation FROM user_dictionary_operations \
             WHERE dictionary = 'pinyin' \
             ORDER BY rowid DESC LIMIT 2048",
        ) else {
            return;
        };
        let Ok(mut rows) = stmt.query([]) else {
            return;
        };
        let mut seen_pairs: HashSet<(String, String)> = HashSet::new();
        let mut seen_entry_keys: HashSet<String> = HashSet::new();
        while let Ok(Some(row)) = rows.next() {
            let (Ok(raw_key), Ok(value), Ok(op)) = (
                row.get::<_, String>(0),
                row.get::<_, String>(1),
                row.get::<_, String>(2),
            ) else {
                continue;
            };
            let Some(pinyin_key) = normalize_pinyin_key(&raw_key) else {
                continue;
            };
            if !seen_pairs.insert((pinyin_key.clone(), value.clone())) {
                continue;
            }
            if op == "delete" {
                continue;
            }
            self.active_keys.insert(pinyin_key.clone());
            self.active_pairs.insert((pinyin_key.clone(), value));
            if self.entries.len() < MAX_USER_GLIDE_ENTRIES && seen_entry_keys.insert(pinyin_key.clone()) {
                if let Some(entry) = build_entry(pinyin_key) {
                    self.entries.push(entry);
                }
            }
        }
    }

    /// 在已构建的 `NineKeyDecoder` 上直评命中的个人词条，返回与 `MSGL v3` 同几何尺度的 `NineKeyLexiconHit`。
    pub(super) fn score_entries(
        &mut self,
        journal_path: &Path,
        decoder: &NineKeyDecoder,
        centers: [(f32, f32); 8],
        iso_x: f32,
        iso_y: f32,
        is_preview: bool,
    ) -> Vec<NineKeyLexiconHit> {
        self.sync(journal_path);
        if self.entries.is_empty() || decoder.count < 2 {
            return Vec::new();
        }

        let last_idx = decoder.count - 1;
        let start_pt = (decoder.samples[0].x, decoder.samples[0].y);
        let end_pt = (decoder.samples[last_idx].x, decoder.samples[last_idx].y);
        let mut lex_start_mask = decoder.start_mask;
        let mut lex_end_mask = decoder.end_mask;
        let mut lex_present_mask = decoder.present_mask;
        for (k, &(cx, cy)) in centers.iter().enumerate() {
            if (start_pt.0 - cx).hypot(start_pt.1 - cy) <= LEX_ENDPOINT_REACH {
                lex_start_mask |= 1u8 << k;
            }
            if (end_pt.0 - cx).hypot(end_pt.1 - cy) <= LEX_ENDPOINT_REACH {
                lex_end_mask |= 1u8 << k;
            }
            if (lex_present_mask & (1u8 << k)) == 0
                && decoder
                    .samples
                    .iter()
                    .any(|s| (s.x - cx).hypot(s.y - cy) <= LEX_REACH)
            {
                lex_present_mask |= 1u8 << k;
            }
        }

        let matched_indices: Vec<usize> = self
            .entries
            .iter()
            .enumerate()
            .filter_map(|(idx, e)| {
                let start_ok = (lex_start_mask & (1u8 << e.first_key)) != 0;
                let end_ok = (lex_end_mask & (1u8 << e.last_key)) != 0;
                let mask_ok = (e.key_mask & !lex_present_mask) == 0;
                (start_ok && end_ok && mask_ok).then_some(idx)
            })
            .collect();
        if matched_indices.is_empty() {
            return Vec::new();
        }

        let shape_ctx = ShapeContext::from_decoder(decoder, centers, iso_x, iso_y);
        let mut dp_buf = [f32::INFINITY; 96];
        let mut next_dp_buf = [f32::INFINITY; 96];
        let mut geom_cache: HashMap<u64, Option<f32>> = HashMap::with_capacity(matched_indices.len());
        let mut hits: Vec<NineKeyLexiconHit> = Vec::new();

        for idx in matched_indices {
            let entry = &self.entries[idx];
            let base_cost = if let Some(&cached) = geom_cache.get(&entry.packed) {
                cached
            } else {
                let computed = score_collapsed_path_dual(
                    &entry.collapsed,
                    decoder,
                    &shape_ctx,
                    &mut dp_buf,
                    &mut next_dp_buf,
                    is_preview,
                    14.0,
                );
                geom_cache.insert(entry.packed, computed);
                computed
            };
            let Some(mut cost) = base_cost else {
                continue;
            };
            if decoder.has_start_repeat && entry.starts_with_repeat {
                cost -= START_REPEAT_LOOP_BONUS;
            }
            let eligible_end_repeat = decoder.has_end_repeat
                && entry.ends_with_repeat
                && !has_same_key_single_key_tail_syllable(&entry.pinyin_key);
            if eligible_end_repeat {
                cost -= END_REPEAT_LOOP_BONUS;
            }
            let arc_pen =
                collapsed_arc_mismatch_penalty(&entry.collapsed, entry.syl_count, decoder);
            let hidden_repeats = entry.digits.len().saturating_sub(entry.collapsed.len());
            let free_repeats = if entry.collapsed.len() >= 6 { 2usize } else { 1usize }
                + usize::from(decoder.has_start_repeat && entry.starts_with_repeat)
                + usize::from(eligible_end_repeat);
            let excess_repeat_cap = if entry.syl_count >= 4 { 0.12 } else { 0.32 };
            let excess_repeat_pen = (hidden_repeats.saturating_sub(free_repeats) as f32
                * USER_EXCESS_REPEAT_COST)
                .min(excess_repeat_cap);
            let geom_cost = cost
                + arc_pen
                + entry.syl_count as f32 * USER_SYLLABLE_COST
                + excess_repeat_pen;
            hits.push(NineKeyLexiconHit {
                pinyin_key: entry.pinyin_key.clone(),
                digits: entry.digits.clone(),
                syl_count: entry.syl_count,
                geom_cost,
            });
        }

        hits.sort_by(|a, b| {
            a.geom_cost
                .total_cmp(&b.geom_cost)
                .then_with(|| a.digits.cmp(&b.digits))
        });
        hits.truncate(MAX_USER_GLIDE_HITS);
        hits
    }
}

fn normalize_pinyin_key(raw: &str) -> Option<String> {
    let trimmed = raw.trim().trim_matches('\'');
    if trimmed.is_empty() {
        return None;
    }
    let mut letters = String::with_capacity(trimmed.len());
    let mut has_sep = false;
    for b in trimmed.bytes() {
        if b == b'\'' {
            has_sep = true;
            continue;
        }
        if !b.is_ascii_lowercase() {
            return None;
        }
        letters.push(char::from(b));
    }
    if !(2..=MAX_GLIDE_LETTERS).contains(&letters.len()) {
        return None;
    }
    if has_sep {
        let mut parts = Vec::new();
        for part in trimmed.split('\'') {
            if part.is_empty() {
                return None;
            }
            parts.push(part);
        }
        if parts.is_empty() || parts.len() > 6 {
            return None;
        }
        Some(parts.join("'"))
    } else {
        quanpin_syllable_keys(&letters, 1).into_iter().next()
    }
}

fn build_entry(pinyin_key: String) -> Option<NineKeyUserGlideEntry> {
    let syl_count = pinyin_key.bytes().filter(|&b| b == b'\'').count() + 1;
    let mut digits = String::with_capacity(pinyin_key.len());
    let mut collapsed = Vec::with_capacity(16);
    let mut key_mask = 0u8;
    let mut prev_digit: Option<u8> = None;
    let mut first_d = 0u8;
    let mut second_d = 0u8;
    let mut prev_last_d = 0u8;
    let mut last_d = 0u8;
    let mut letter_idx = 0usize;

    for b in pinyin_key.bytes() {
        if !b.is_ascii_lowercase() {
            continue;
        }
        let digit_char = KEYPAD[usize::from(b - b'a')];
        let k = digit_char - b'2';
        digits.push(char::from(digit_char));
        if letter_idx == 0 {
            first_d = k;
        } else if letter_idx == 1 {
            second_d = k;
        }
        prev_last_d = last_d;
        last_d = k;
        letter_idx += 1;
        if prev_digit != Some(k) {
            if collapsed.len() >= 16 {
                return None;
            }
            collapsed.push(k);
            key_mask |= 1u8 << k;
            prev_digit = Some(k);
        }
    }
    if letter_idx < 2 || collapsed.len() < 2 {
        return None;
    }
    let packed = pack_collapsed_keys(&collapsed)?;
    let first_key = collapsed[0];
    let last_key = *collapsed.last()?;
    Some(NineKeyUserGlideEntry {
        pinyin_key,
        digits,
        collapsed,
        packed,
        first_key,
        last_key,
        key_mask,
        syl_count,
        starts_with_repeat: first_d == second_d,
        ends_with_repeat: letter_idx >= 2 && last_d == prev_last_d,
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::assets;
    use crate::nine_key::glide::tests::{nine_key_keyboard, stroke_digits, test_session};
    use crate::types::PersonalDictionaryKind;
    use crate::user_dictionary::journal::{open_journal, record_user_insert};

    #[test]
    fn nine_key_user_words_cache_glides_custom_phrase_and_respects_delete_tombstone() {
        // 静态词库仅含普通词，自定义 3 字合成词 `yun'hai'ting`（云海亭）仅写入用户词库与个人日志。
        let mut harness = test_session(
            "CREATE TABLE tbl_3_y(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_3_y VALUES('yun''hai''ting','yht','云海亭',600000);\
             CREATE TABLE tbl_2_y(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_2_y VALUES('yu''he','yh','语合',2000);",
        );
        let journal = harness.dir.join(assets::USER_JOURNAL);
        record_user_insert(
            &journal,
            PersonalDictionaryKind::Pinyin,
            "yun'hai'ting",
            "云海亭",
            600_000,
            "",
        )
        .unwrap();

        // 切角略偏心滑行 `yun'hai'ting = 986'424'8464` -> 折叠路径 `9864248464`。
        let kb = nine_key_keyboard();
        let pts = stroke_digits(&kb, "9864248464");
        let preview = harness.session.preview_glide(&kb, &pts).expect("应有预览结果");
        assert_eq!(
            preview.1.first().map(String::as_str),
            Some("云海亭"),
            "个人自造词预览首位应为云海亭，实测 {:?}",
            preview.1
        );

        let res = harness.session.glide(&kb, &pts);
        assert!(res.handled);
        let snap = harness.session.snapshot();
        assert_eq!(
            snap.candidates.first().map(|c| c.word.as_ref()),
            Some("云海亭"),
            "个人自造词落字首位应为云海亭"
        );

        // 写入删除墓碑后，同步水位应自动移除该条目。
        let conn = open_journal(&journal).unwrap();
        conn.execute(
            "INSERT OR REPLACE INTO user_dictionary_operations(dictionary, key, value, weight, display, operation) \
             VALUES('pinyin', 'yun''hai''ting', '云海亭', 0, '', 'delete')",
            [],
        )
        .unwrap();
        drop(conn);
        let mut cache = NineKeyUserGlideCache::default();
        cache.sync(&journal);
        assert!(
            cache.entries.iter().all(|e| e.pinyin_key != "yun'hai'ting"),
            "最新操作为 delete 的词条不得再进入个人直评索引"
        );
    }
}
