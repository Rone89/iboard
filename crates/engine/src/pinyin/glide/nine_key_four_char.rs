//! 九键专用索引的四字词补录：从真实主词库的 2/4 字表筛选首选二字词与由其组成的四字整词。
//!
//! 只影响 `nine_key_index`，不写入 `word_trie`、26 键桶或文件格式；微型测试夹具没有 `metadata`
//! 表时不调用本模块。

use std::collections::{HashMap, HashSet};

use rusqlite::Connection;

use super::super::nine_key_index::{
    build_nine_key_index, BuiltNineKeyIndex, LETTER_TO_NINE_KEY, MAX_NK_ARENA_BYTES,
    MAX_NK_ENTRIES, MAX_NK_PATHS,
};

const MIN_TWO_CHAR_WEIGHT: i64 = 5_000;
const MIN_FOUR_CHAR_WEIGHT: i64 = 500;
const MAX_EXTRA_FOUR_CHAR_KEYS: usize = 16_000;

fn parse_quanpin_table_len(table: &str) -> Option<usize> {
    let bytes = table.as_bytes();
    if bytes.len() != 7 {
        return None;
    }
    let syl_len = match &bytes[..6] {
        b"tbl_2_" => 2,
        b"tbl_4_" => 4,
        _ => return None,
    };
    if !bytes[6].is_ascii_lowercase() {
        return None;
    }
    Some(syl_len)
}

fn split_valid_pinyin_key(key: &str, expected: usize) -> Option<Vec<&str>> {
    let parts: Vec<&str> = key.split('\'').collect();
    if parts.len() != expected {
        return None;
    }
    for part in &parts {
        if part.is_empty() || !part.bytes().all(|b| b.is_ascii_lowercase()) {
            return None;
        }
        if !crate::pinyin::syllables::is_intact(part) {
            return None;
        }
    }
    Some(parts)
}

fn is_hanzi(c: char) -> bool {
    matches!(
        c as u32,
        0x3400..=0x4DBF | 0x4E00..=0x9FFF | 0xF900..=0xFAFF | 0x20000..=0x2FA1F
    )
}

fn collapsed_nine_key_len(key: &str) -> Option<usize> {
    let mut collapsed = [0u8; 16];
    let mut clen = 0usize;
    for &b in key.as_bytes() {
        if b == b'\'' {
            continue;
        }
        if !b.is_ascii_lowercase() {
            return None;
        }
        let d = LETTER_TO_NINE_KEY[usize::from(b - b'a')];
        if clen == 0 || collapsed[clen - 1] != d {
            if clen >= collapsed.len() {
                return None;
            }
            collapsed[clen] = d;
            clen += 1;
        }
    }
    Some(clen)
}

fn collect_four_char_extras(
    conn: &Connection,
    existing_tables: &[String],
    existing_entries: &[(String, i64)],
) -> Vec<(String, i64)> {
    // 1. 二字词：每个拼音键选最高权重的汉字词，同权重取文本字典序最小。
    let mut preferred: HashMap<String, (i64, String)> = HashMap::new();
    for table in existing_tables {
        if parse_quanpin_table_len(table) != Some(2) {
            continue;
        }
        let sql = format!("SELECT key, value, weight FROM \"{table}\" WHERE weight >= ?1");
        let Ok(mut stmt) = conn.prepare(&sql) else {
            continue;
        };
        let Ok(mut rows) = stmt.query([MIN_TWO_CHAR_WEIGHT]) else {
            continue;
        };
        while let Ok(Some(row)) = rows.next() {
            let (Ok(key), Ok(value), Ok(weight)) = (
                row.get::<_, String>(0),
                row.get::<_, String>(1),
                row.get::<_, i64>(2),
            ) else {
                continue;
            };
            if weight < MIN_TWO_CHAR_WEIGHT || split_valid_pinyin_key(&key, 2).is_none() {
                continue;
            }
            let chars: Vec<char> = value.chars().collect();
            if chars.len() != 2 || !chars.iter().all(|&c| is_hanzi(c)) {
                continue;
            }
            match preferred.get_mut(&key) {
                Some(best) => {
                    if weight > best.0 || (weight == best.0 && value < best.1) {
                        *best = (weight, value);
                    }
                }
                None => {
                    preferred.insert(key, (weight, value));
                }
            }
        }
    }
    if preferred.is_empty() {
        return Vec::new();
    }

    // 2. 四字词：两半分别匹配对应二字首选词，九键折叠后仅 11..=12 键，且不与原 trie 重复。
    let existing_keys: HashSet<&str> = existing_entries
        .iter()
        .map(|(key, _)| key.as_str())
        .collect();
    let mut extras: HashMap<String, i64> = HashMap::new();
    for table in existing_tables {
        if parse_quanpin_table_len(table) != Some(4) {
            continue;
        }
        let sql = format!("SELECT key, value, weight FROM \"{table}\" WHERE weight >= ?1");
        let Ok(mut stmt) = conn.prepare(&sql) else {
            continue;
        };
        let Ok(mut rows) = stmt.query([MIN_FOUR_CHAR_WEIGHT]) else {
            continue;
        };
        while let Ok(Some(row)) = rows.next() {
            let (Ok(key), Ok(value), Ok(weight)) = (
                row.get::<_, String>(0),
                row.get::<_, String>(1),
                row.get::<_, i64>(2),
            ) else {
                continue;
            };
            if weight < MIN_FOUR_CHAR_WEIGHT {
                continue;
            }
            let Some(parts) = split_valid_pinyin_key(&key, 4) else {
                continue;
            };
            let chars: Vec<char> = value.chars().collect();
            if chars.len() != 4 || !chars.iter().all(|&c| is_hanzi(c)) {
                continue;
            }
            let left_key = format!("{}'{}", parts[0], parts[1]);
            let right_key = format!("{}'{}", parts[2], parts[3]);
            let left: String = chars[..2].iter().collect();
            let right: String = chars[2..].iter().collect();
            if preferred
                .get(&left_key)
                .is_none_or(|(_, word)| word != &left)
                || preferred
                    .get(&right_key)
                    .is_none_or(|(_, word)| word != &right)
            {
                continue;
            }
            if !(11..=12).contains(&collapsed_nine_key_len(&key).unwrap_or(0)) {
                continue;
            }
            if existing_keys.contains(key.as_str()) {
                continue;
            }
            extras
                .entry(key)
                .and_modify(|best| {
                    if weight > *best {
                        *best = weight;
                    }
                })
                .or_insert(weight);
        }
    }

    let mut ranked: Vec<(String, i64)> = extras.into_iter().collect();
    ranked.sort_unstable_by(|a, b| b.1.cmp(&a.1).then_with(|| a.0.cmp(&b.0)));
    ranked.truncate(MAX_EXTRA_FOUR_CHAR_KEYS);
    ranked
}

fn within_nk_limits(index: &BuiltNineKeyIndex) -> bool {
    index.paths.len() <= MAX_NK_PATHS
        && index.entries.len() <= MAX_NK_ENTRIES
        && index.arena.len() <= MAX_NK_ARENA_BYTES
}

/// 在原九键索引输入上追加经过筛选的四字词；追加会导致 `MSGL` 上限越界时安全回退到原索引。
pub(crate) fn build_nine_key_index_with_four_char_extras(
    conn: &Connection,
    existing_tables: &[String],
    existing_entries: &[(String, i64)],
) -> BuiltNineKeyIndex {
    let extras = collect_four_char_extras(conn, existing_tables, existing_entries);
    if extras.is_empty() {
        return build_nine_key_index(existing_entries);
    }
    let mut extended = existing_entries.to_vec();
    extended.extend(extras);
    let candidate = build_nine_key_index(&extended);
    if within_nk_limits(&candidate) {
        candidate
    } else {
        build_nine_key_index(existing_entries)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn setup_conn() -> Connection {
        let conn = Connection::open_in_memory().unwrap();
        conn.execute_batch(
            "CREATE TABLE metadata(k TEXT, v TEXT);
             CREATE TABLE tbl_2_n(key TEXT, jp TEXT, value TEXT, weight INTEGER);
             CREATE TABLE tbl_4_n(key TEXT, jp TEXT, value TEXT, weight INTEGER);
             INSERT INTO tbl_2_n VALUES
               ('zhong''guo','zg','中国',100000),
               ('ren''min','rm','人民',80000),
               ('ren''ming','rm','任名',6000),
               ('ren''ming','rm','人名',6000),
               ('ji''shu','js','技术',70000),
               ('ai''ni','an','爱你',4999),
               ('ba''ba','bb','爸爸',9000);
             INSERT INTO tbl_4_n VALUES
               ('zhong''guo''ren''min','zgrm','中国人民',1000),
               ('zhong''guo''ren''min','zgrm','中国人民',2000),
               ('zhong''guo''ren''min','zgrm','中国仁民',9000),
               ('zhong''guo''ren''min','zgrm','中国仁民',1000),
               ('zhong''guo''ren''ming','zgrm','中国人名',1000),
               ('zhong''guo''ren''ming','zgrm','中国任名',9000),
               ('zhong''guo''ji''shu','zgjs','中国技术',499),
               ('zhong''guo''ai''ni','zgan','中国爱你',800),
               ('ba''ba''ba''ba','bbbb','爸爸爸爸',1500),
               ('zhong''guo''ren''min''x','zgrmx','中国人民',700);
             INSERT INTO tbl_4_n VALUES
               ('zhong''guo''ren''min','zgrm','中国人民',499),
               ('zhong''guo''ren''min','zgrm','中国人民',600);",
        )
        .unwrap();
        conn
    }

    #[test]
    fn filters_preferred_halves_dedups_and_keeps_weight() {
        let conn = setup_conn();
        let tables = vec![
            "metadata".to_owned(),
            "tbl_2_n".to_owned(),
            "tbl_4_n".to_owned(),
            "tbl_4_n; DROP TABLE tbl_2_n".to_owned(),
        ];
        let existing = vec![("ai'ni".to_owned(), 4999i64)];
        let extras = collect_four_char_extras(&conn, &tables, &existing);
        // `中'国`/`人'民`/`人'名`/`技'术` 都是首选二字词，四字词保留真实最高权重 2000/1000。
        // `ren'ming` 同权重取字典序更小的「人名」，因此「中国任名」被拒；`ji'shu` 四字词权重 499 不足 500。
        assert_eq!(
            extras,
            vec![
                ("zhong'guo'ren'min".to_owned(), 2000),
                ("zhong'guo'ren'ming".to_owned(), 1000),
            ]
        );
        assert!(!extras.iter().any(|(k, _)| k == "zhong'guo'ai'ni"));
        assert!(!extras.iter().any(|(k, _)| k == "zhong'guo'ji'shu"));
        assert!(!extras.iter().any(|(k, _)| k == "ba'ba'ba'ba"));
    }

    #[test]
    fn excludes_keys_already_in_trie_and_rejects_bad_table_names() {
        let conn = setup_conn();
        let tables = vec![
            "tbl_2_n".to_owned(),
            "tbl_4_n".to_owned(),
            "tbl_4_N".to_owned(),
            "tbl_4_1".to_owned(),
        ];
        let existing = vec![("zhong'guo'ren'min".to_owned(), 1234i64)];
        let extras = collect_four_char_extras(&conn, &tables, &existing);
        assert_eq!(extras, vec![("zhong'guo'ren'ming".to_owned(), 1000)]);
    }
}
