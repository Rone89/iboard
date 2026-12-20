//! 引擎内置的现代与职场高频补词表（不改动受 SHA-256 锁定的上游 `msime-pinyin.db`）。
//!
//! 仅在打开真实主词库（检测到 `metadata` 元信息表）时启用，避免干扰微型单元测试夹具；
//! 所收录词条均经验证在 `dict-v2.1.2` 的 `msime-pinyin.db` 中缺失，权重统一设为温和值 `14_000`，
//! 高于普通低频干扰词与 `INSERTED_WEIGHT`（`10_000`），但不压倒高频日常词。

use std::collections::HashMap;
use std::sync::OnceLock;

use super::DictRow;
use crate::pinyin::syllables::canonical_lattice_syllable;

/// 补词表统一默认权重：温和提升到常见双字词前排，但不压制高频主词（如 `事情`、`基建`）。
pub(super) const SUPPLEMENT_WEIGHT: i64 = 14_000;

pub(crate) struct SupplementEntry {
    pub(crate) key: &'static str,
    pub(crate) value: &'static str,
    pub(crate) weight: i64,
}

/// 经核对 `dict-v2.1.2` `msime-pinyin.db` 确实缺失的 19 个高频现代/职场双字词。
static SUPPLEMENT_ENTRIES: &[SupplementEntry] = &[
    SupplementEntry {
        key: "si'qing",
        value: "司庆",
        weight: SUPPLEMENT_WEIGHT,
    },
    SupplementEntry {
        key: "ji'jian",
        value: "机建",
        weight: SUPPLEMENT_WEIGHT,
    },
    SupplementEntry {
        key: "re'geng",
        value: "热更",
        weight: SUPPLEMENT_WEIGHT,
    },
    SupplementEntry {
        key: "feng'ban",
        value: "封版",
        weight: SUPPLEMENT_WEIGHT,
    },
    SupplementEntry {
        key: "zhong'mian",
        value: "终面",
        weight: SUPPLEMENT_WEIGHT,
    },
    SupplementEntry {
        key: "tan'xin",
        value: "谈薪",
        weight: SUPPLEMENT_WEIGHT,
    },
    SupplementEntry {
        key: "ti'xu",
        value: "提需",
        weight: SUPPLEMENT_WEIGHT,
    },
    SupplementEntry {
        key: "cu'huo",
        value: "促活",
        weight: SUPPLEMENT_WEIGHT,
    },
    SupplementEntry {
        key: "chao'chong",
        value: "超充",
        weight: SUPPLEMENT_WEIGHT,
    },
    SupplementEntry {
        key: "gong'yu",
        value: "公域",
        weight: SUPPLEMENT_WEIGHT,
    },
    SupplementEntry {
        key: "hu'guan",
        value: "互关",
        weight: SUPPLEMENT_WEIGHT,
    },
    SupplementEntry {
        key: "lan'jian",
        value: "揽件",
        weight: SUPPLEMENT_WEIGHT,
    },
    SupplementEntry {
        key: "ji'tu",
        value: "极兔",
        weight: SUPPLEMENT_WEIGHT,
    },
    SupplementEntry {
        key: "zeng'fen",
        value: "增粉",
        weight: SUPPLEMENT_WEIGHT,
    },
    SupplementEntry {
        key: "luo'pan",
        value: "落盘",
        weight: SUPPLEMENT_WEIGHT,
    },
    SupplementEntry {
        key: "la'tong",
        value: "拉通",
        weight: SUPPLEMENT_WEIGHT,
    },
    SupplementEntry {
        key: "dian'mian",
        value: "电面",
        weight: SUPPLEMENT_WEIGHT,
    },
    SupplementEntry {
        key: "er'mian",
        value: "二面",
        weight: SUPPLEMENT_WEIGHT,
    },
    SupplementEntry {
        key: "chun'zhao",
        value: "春招",
        weight: SUPPLEMENT_WEIGHT,
    },
];

fn index_by_key() -> &'static HashMap<&'static str, Vec<&'static SupplementEntry>> {
    static INDEX: OnceLock<HashMap<&'static str, Vec<&'static SupplementEntry>>> = OnceLock::new();
    INDEX.get_or_init(|| {
        let mut map: HashMap<&'static str, Vec<&'static SupplementEntry>> =
            HashMap::with_capacity(SUPPLEMENT_ENTRIES.len());
        for entry in SUPPLEMENT_ENTRIES {
            map.entry(entry.key).or_default().push(entry);
        }
        map
    })
}

#[inline]
pub(super) fn entries_for_key(key: &str) -> &'static [&'static SupplementEntry] {
    index_by_key().get(key).map_or(&[], Vec::as_slice)
}

#[inline]
pub(crate) fn contains_key(key: &str) -> bool {
    index_by_key().contains_key(key)
}

#[inline]
pub(crate) fn contains_word(key: &str, word: &str) -> bool {
    entries_for_key(key).iter().any(|entry| entry.value == word)
}

#[inline]
pub(crate) fn all_entries() -> &'static [SupplementEntry] {
    SUPPLEMENT_ENTRIES
}

/// 将精确拼音键命中的补词去重插入 `rows` 并按权重降序截断至 `limit`。
pub(super) fn append_rows_for_key(key: &str, rows: &mut Vec<DictRow>, limit: usize) {
    if limit == 0 {
        return;
    }
    let entries = entries_for_key(key);
    if entries.is_empty() {
        return;
    }
    let mut inserted = false;
    for entry in entries {
        if rows.iter().any(|r| r.value == entry.value) {
            continue;
        }
        let pos = rows.partition_point(|r| r.weight >= entry.weight);
        if pos >= limit && rows.len() >= limit {
            continue;
        }
        rows.insert(
            pos,
            DictRow {
                key: entry.key.to_owned(),
                value: entry.value.to_owned(),
                weight: entry.weight,
            },
        );
        inserted = true;
    }
    if inserted && rows.len() > limit {
        rows.truncate(limit);
    }
}

/// 对精确切分音节列表命中的补词执行合并（用于 `query_segments_keyed_flat` 等入口）。
pub(super) fn append_rows_for_segments(segments: &[String], rows: &mut Vec<DictRow>, limit: usize) {
    if segments.len() < 2 || limit == 0 {
        return;
    }
    let key = join_canonical_segments(segments);
    append_rows_for_key(&key, rows, limit);
}

/// 将补词权重并入 `query_max_weights` 的结果表。
pub(super) fn merge_max_weights(keys: &[String], result: &mut HashMap<String, i64>) {
    for key in keys {
        let Some(max_w) = entries_for_key(key).iter().map(|e| e.weight).max() else {
            continue;
        };
        result
            .entry(key.clone())
            .and_modify(|slot| {
                if max_w > *slot {
                    *slot = max_w;
                }
            })
            .or_insert(max_w);
    }
}

/// 将补词行并入 `query_top_rows_per_key` / `query_exact_keys_per_key` 的结果表。
pub(super) fn merge_top_rows_per_key(
    keys: &[String],
    per_key_limit: usize,
    result: &mut HashMap<String, Vec<DictRow>>,
) {
    if per_key_limit == 0 {
        return;
    }
    for key in keys {
        let entries = entries_for_key(key);
        if entries.is_empty() {
            continue;
        }
        let slot = result.entry(key.clone()).or_default();
        append_rows_for_key(key, slot, per_key_limit);
    }
}

/// 将补词行并入词网格 `query_lattice_span`。
pub(super) fn append_span_rows(span: &[String], span_limit: usize, rows: &mut Vec<DictRow>) {
    append_rows_for_segments(span, rows, span_limit);
}

fn join_canonical_segments(segments: &[String]) -> String {
    let mut out = String::with_capacity(segments.iter().map(String::len).sum::<usize>() + segments.len());
    for (idx, seg) in segments.iter().enumerate() {
        if idx > 0 {
            out.push('\'');
        }
        out.push_str(canonical_lattice_syllable(seg));
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::dictionary::pinyin::PinyinDatabase;
    use tempfile::tempdir;

    #[test]
    fn append_rows_for_key_dedupes_and_sorts_by_weight() {
        let mut rows = vec![
            DictRow {
                key: "si'qing".to_owned(),
                value: "私情".to_owned(),
                weight: 4_618,
            },
            DictRow {
                key: "si'qing".to_owned(),
                value: "四清".to_owned(),
                weight: 4_388,
            },
        ];
        append_rows_for_key("si'qing", &mut rows, 3);
        assert_eq!(rows.len(), 3);
        assert_eq!(rows[0].value, "司庆");
        assert_eq!(rows[0].weight, SUPPLEMENT_WEIGHT);
        assert_eq!(rows[1].value, "私情");
        // 重复追加不得产生重复项
        append_rows_for_key("si'qing", &mut rows, 3);
        assert_eq!(rows.iter().filter(|r| r.value == "司庆").count(), 1);
    }

    #[test]
    fn supplement_only_activates_for_databases_with_metadata_table() {
        let dir = tempdir().unwrap();
        let tiny_path = dir.path().join("tiny.db");
        let conn = rusqlite::Connection::open(&tiny_path).unwrap();
        conn.execute_batch(
            "CREATE TABLE tbl_2_s(key TEXT, jp TEXT, value TEXT, weight INTEGER);\
             INSERT INTO tbl_2_s VALUES('si''qing','sq','私情',4618);",
        )
        .unwrap();
        drop(conn);

        let tiny_db = PinyinDatabase::open(&tiny_path);
        assert!(!tiny_db.supplement_enabled);
        let tiny_rows = tiny_db.query_top_rows_per_key(&["si'qing".to_owned()], 5);
        assert_eq!(
            tiny_rows["si'qing"].iter().map(|r| r.value.as_str()).collect::<Vec<_>>(),
            vec!["私情"]
        );

        let real_path = dir.path().join("real.db");
        let conn = rusqlite::Connection::open(&real_path).unwrap();
        conn.execute_batch(
            "CREATE TABLE metadata(name TEXT, value TEXT);\
             CREATE TABLE tbl_2_s(key TEXT, jp TEXT, value TEXT, weight INTEGER);\
             INSERT INTO tbl_2_s VALUES('si''qing','sq','私情',4618);\
             CREATE TABLE tbl_2_j(key TEXT, jp TEXT, value TEXT, weight INTEGER);",
        )
        .unwrap();
        drop(conn);

        let real_db = PinyinDatabase::open(&real_path);
        assert!(real_db.supplement_enabled);
        let keys = vec!["si'qing".to_owned(), "ji'jian".to_owned()];
        let top_rows = real_db.query_top_rows_per_key(&keys, 5);
        assert_eq!(top_rows["si'qing"][0].value, "司庆");
        assert_eq!(top_rows["ji'jian"][0].value, "机建");
        let max_w = real_db.query_max_weights(&keys);
        assert_eq!(max_w.get("si'qing").copied(), Some(SUPPLEMENT_WEIGHT));
        assert_eq!(max_w.get("ji'jian").copied(), Some(SUPPLEMENT_WEIGHT));
        let span = real_db.query_lattice_span(&["si".to_owned(), "qing".to_owned()], 5);
        assert_eq!(span[0].value, "司庆");
    }

    #[test]
    fn lookup_helpers_report_supplement_keys_and_words() {
        assert!(contains_key("si'qing"));
        assert!(contains_word("si'qing", "司庆"));
        assert!(!contains_word("si'qing", "私情"));
        assert!(!contains_key("wei'hua'bing"));
        assert_eq!(all_entries().len(), SUPPLEMENT_ENTRIES.len());
    }
}
