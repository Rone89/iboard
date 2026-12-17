//! 九键点按在未达到 `minimum_prefix` 时的短英文完整词精确匹配。
//!
//! 与 26 键混输（`CandidateQueries::mixed`）保持对称：达到 `minimum_prefix` 之前不做英文前缀补全，
//! 但 2 键及以上的完整英文词（如 `65` → `OK`、`937` → `yes`、`4663` → `good`）仍可直接精确命中。
//! 若当前数字串已能拼出完整中文音节（如 `64` → `ni`/`mi`），短英文退到第 4 位起落座，避免挤占中文 Top 1–3；
//! 若数字串无法拼出完整中文音节（如 `65` 只有简拼），短英文正常坐第 2 位方便选用。

use std::path::Path;

use crate::dictionary::english::seat_nine_key_english_at;
use crate::types::WordItem;

use super::{
    deduplicate_english_words, is_initials_row, letter_prefixes, rank_english, NineKeySession,
    ENGLISH_LIMIT, ENGLISH_PREFIX_BUDGET,
};

impl NineKeySession {
    /// 查询与当前数字串等长的精确短英文词；不修改前缀补全缓存 `english_rows`，以免干扰长词补全路径。
    pub(super) fn exact_short_english_candidates(&mut self) -> Vec<WordItem> {
        if !self.grid.spells_english()
            || self.english_only
            || !self.mixed_candidates_enabled
            || !self.english_options.mixed_candidates
            || !self.locked.is_empty()
            || self.digits.len() < 2
            || self.digits.len() >= self.english_options.minimum_prefix
        {
            return Vec::new();
        }
        let grid = self.grid;
        if self.open_english().is_none() {
            return Vec::new();
        }
        let Some(english) = self.english.as_ref() else {
            return Vec::new();
        };
        let digits = self.digits.as_str();
        let prefixes = letter_prefixes(grid, digits, ENGLISH_PREFIX_BUDGET);
        if prefixes.is_empty() {
            return Vec::new();
        }
        let mut words = Vec::new();
        if prefixes[0].len() == digits.len() {
            // 2–3 位九键（或短 14 键）展开后的组合数不超过预算，直接走主键精确点查。
            for prefix in &prefixes {
                if let Some(item) = english.query_exact(prefix) {
                    words.push(item);
                }
            }
        } else {
            let mut pattern = String::with_capacity(digits.len() * 10);
            for digit in digits.bytes() {
                let letters = grid.letters(digit);
                if letters.is_empty() {
                    return Vec::new();
                }
                pattern.push('[');
                pattern.push_str(letters);
                for letter in letters.bytes() {
                    pattern.push(char::from(letter.to_ascii_uppercase()));
                }
                pattern.push(']');
            }
            let capacity = prefixes.len().saturating_mul(ENGLISH_LIMIT);
            for prefix in &prefixes {
                english.append_keypad_exact(
                    prefix,
                    &pattern,
                    digits.len(),
                    ENGLISH_LIMIT,
                    &mut words,
                    capacity,
                );
            }
        }
        deduplicate_english_words(&mut words);
        rank_english(&mut words, digits.len());
        words
    }
}

/// 将短英文精确候选并入九键中文候选列表：
/// 当前数字串已有完整拼音音节候选（非简拼）时从第 4 位起最多放 1 个，避免打扰中文高频单字；
/// 否则（如 `65`、`937`、`4663`）按常规优先位落第 2 位。
pub(super) fn seat_short_english_candidates(
    candidates: &mut Vec<WordItem>,
    english: Vec<WordItem>,
    typed: usize,
    journal: &Path,
    first_page_count: usize,
    first_page_rows: usize,
) {
    let has_complete_pinyin = candidates.iter().any(|item| {
        item.source.is_dictionary() && !is_initials_row(item) && item.pinyin.len() == typed
    });
    let (preferred_slot, page_count) = if has_complete_pinyin {
        (3, first_page_count.min(1))
    } else {
        (1, first_page_count)
    };
    seat_nine_key_english_at(
        candidates,
        english,
        typed,
        journal,
        page_count,
        first_page_rows,
        preferred_slot,
    );
}

#[cfg(test)]
mod tests {
    use rusqlite::Connection;

    use crate::assets;
    use crate::dictionary::english::COMMON_ENGLISH_MIN_WEIGHT;
    use crate::nine_key::glide::tests::test_session;
    use crate::types::CandidateSource;

    fn write_english_db(dir: &std::path::Path, rows: &[(&str, &str, i64)]) {
        let db = dir.join(assets::ENGLISH_DICTIONARY);
        let conn = Connection::open(&db).unwrap();
        conn.execute_batch(
            "CREATE TABLE english_words(\
                 word TEXT COLLATE BINARY NOT NULL,\
                 display TEXT NOT NULL,\
                 weight INTEGER NOT NULL DEFAULT 0,\
                 PRIMARY KEY(word,display)\
             ) WITHOUT ROWID;",
        )
        .unwrap();
        for &(word, display, weight) in rows {
            conn.execute("INSERT INTO english_words VALUES(?1,?2,?3)", (word, display, weight))
                .unwrap();
        }
    }

    #[test]
    fn nine_key_tap_65_surfaces_exact_ok_below_minimum_prefix_without_prefix_completions() {
        let mut harness = test_session(
            "CREATE TABLE tbl_2_n(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_2_n VALUES('neng''li','nl','能力',500000);\
             CREATE TABLE tbl_2_m(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_2_m VALUES('mei''li','ml','魅力',400000);",
        );
        write_english_db(
            &harness.dir,
            &[
                ("ok", "OK", COMMON_ENGLISH_MIN_WEIGHT + 50_000_000),
                ("old", "old", COMMON_ENGLISH_MIN_WEIGHT + 80_000_000),
                ("only", "only", COMMON_ENGLISH_MIN_WEIGHT + 90_000_000),
            ],
        );
        harness.session.english_options.mixed_candidates = true;
        harness.session.english_options.minimum_prefix = 5;

        harness.session.character(b'6');
        harness.session.character(b'5');
        let snap = harness.session.snapshot();
        let words: Vec<&str> = snap.candidates.iter().map(|c| c.word.as_ref()).collect();
        assert_eq!(words.first().copied(), Some("能力"));
        assert_eq!(words.get(1).copied(), Some("OK"));
        assert_eq!(
            snap.candidates[1].source,
            CandidateSource::EnglishDictionary
        );
        assert!(
            !words.contains(&"old") && !words.contains(&"only"),
            "未达 minimum_prefix 时不应补全更长英文词：{words:?}"
        );

        // 关闭中英混输后，点按 65 不再出现 OK。
        harness.session.english_options.mixed_candidates = false;
        harness.session.command(crate::Command::Cancel);
        harness.session.character(b'6');
        harness.session.character(b'5');
        let words_off: Vec<String> = harness
            .session
            .snapshot()
            .candidates
            .iter()
            .map(|c| c.word.to_string())
            .collect();
        assert!(
            !words_off.iter().any(|w| w.eq_ignore_ascii_case("ok")),
            "关闭中英混输后不应出 OK：{words_off:?}"
        );
    }

    #[test]
    fn nine_key_tap_short_english_does_not_displace_complete_pinyin_top_three() {
        let mut harness = test_session(
            "CREATE TABLE tbl_1_n(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_1_n VALUES('ni','n','你',500000);\
             INSERT INTO tbl_1_n VALUES('ni','n','拟',400000);\
             INSERT INTO tbl_1_n VALUES('ni','n','泥',300000);\
             CREATE TABLE tbl_1_m(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_1_m VALUES('mi','m','米',200000);",
        );
        write_english_db(
            &harness.dir,
            &[("oh", "oh", COMMON_ENGLISH_MIN_WEIGHT + 50_000_000)],
        );
        harness.session.english_options.mixed_candidates = true;
        harness.session.english_options.minimum_prefix = 5;

        harness.session.character(b'6');
        harness.session.character(b'4');
        let words: Vec<String> = harness
            .session
            .snapshot()
            .candidates
            .iter()
            .map(|c| c.word.to_string())
            .collect();
        assert_eq!(&words[..3], ["你", "拟", "泥"]);
        assert_eq!(words.get(3).map(String::as_str), Some("oh"));
    }

    #[test]
    fn nine_key_tap_4_digit_exact_english_hits_below_minimum_prefix_5() {
        let mut harness = test_session(
            "CREATE TABLE tbl_4_h(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_4_h VALUES('hao''mei''mei''de','hmmd','好美美的',500000);",
        );
        write_english_db(
            &harness.dir,
            &[
                ("good", "good", COMMON_ENGLISH_MIN_WEIGHT + 60_000_000),
                ("goodbye", "goodbye", COMMON_ENGLISH_MIN_WEIGHT + 80_000_000),
            ],
        );
        harness.session.english_options.mixed_candidates = true;
        harness.session.english_options.minimum_prefix = 5;

        for d in b"4663" {
            harness.session.character(*d);
        }
        let words: Vec<String> = harness
            .session
            .snapshot()
            .candidates
            .iter()
            .map(|c| c.word.to_string())
            .collect();
        assert_eq!(words.first().map(String::as_str), Some("好美美的"));
        assert_eq!(words.get(1).map(String::as_str), Some("good"), "4663 应匹配完整词 good：{words:?}");
        assert!(
            !words.contains(&"goodbye".to_owned()),
            "4663 未达 minimum_prefix=5 不应补全 goodbye：{words:?}"
        );
    }
}
