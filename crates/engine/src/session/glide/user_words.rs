//! 个人词库（用户自造词与调频词）的 26 键全拼滑行词表缓存。
//!
//! 从当前会话的 `msime_user.db`（`user_dictionary_operations`）惰性同步用户写入的拼音词条，
//! 通过 `MAX(rowid)` O(1) 水位戳检测变更，避免每次滑行重复扫描数据库；
//! 使常用人名、专有名词、用户自造词即使不在出货 `msime-glide.bin` 中，也能被 26 键全拼滑行精准命中。

use std::collections::HashSet;
use std::path::Path;

use crate::pinyin::glide::{GlideLexiconEntry, MAX_GLIDE_LETTERS};
use crate::user_dictionary::journal::open_journal;

/// 每次滑行最多纳入直评的个人词条数（按近期写入优先），兼顾覆盖率与耗时。
const MAX_USER_GLIDE_ENTRIES: usize = 1024;

/// 绑定在 `InputSession` 上的个人词滑行轻量缓存。
#[derive(Debug, Default)]
pub(in crate::session) struct UserGlideLexiconCache {
    /// 上次加载时 `user_dictionary_operations` 的最大 `rowid`（`0` 表示尚未同步或空表）。
    last_rowid: i64,
    entries: Vec<GlideLexiconEntry>,
}

impl UserGlideLexiconCache {
    /// 返回与当前用户日志同步的个人拼音词滑行条目；仅当日志有新写入时才增量刷新。
    pub(super) fn entries(&mut self, journal_path: &Path) -> &[GlideLexiconEntry] {
        if journal_path.as_os_str().is_empty() || !journal_path.exists() {
            self.last_rowid = 0;
            self.entries.clear();
            return &self.entries;
        }
        let Ok(conn) = open_journal(journal_path) else {
            return &self.entries;
        };
        let current_rowid: i64 = conn
            .query_row(
                "SELECT COALESCE(MAX(rowid), 0) FROM user_dictionary_operations",
                [],
                |row| row.get(0),
            )
            .unwrap_or(0);
        if current_rowid == self.last_rowid {
            return &self.entries;
        }
        self.last_rowid = current_rowid;
        self.entries.clear();
        if current_rowid == 0 {
            return &self.entries;
        }

        // 查询用户新增或提权且未删除的拼音词条（按最近更新优先，去重字母串）。
        let Ok(mut stmt) = conn.prepare(
            "SELECT key FROM user_dictionary_operations \
             WHERE dictionary = 'pinyin' AND operation <> 'delete' \
             ORDER BY rowid DESC LIMIT 2048",
        ) else {
            return &self.entries;
        };
        let Ok(mut rows) = stmt.query([]) else {
            return &self.entries;
        };
        let mut seen: HashSet<String> = HashSet::new();
        while let Ok(Some(row)) = rows.next() {
            let Ok(key) = row.get::<_, String>(0) else {
                continue;
            };
            let mut letters = String::with_capacity(key.len());
            let mut valid = true;
            for b in key.bytes() {
                if b == b'\'' {
                    continue;
                }
                if !b.is_ascii_lowercase() {
                    valid = false;
                    break;
                }
                letters.push(char::from(b));
            }
            if !valid || !(2..=MAX_GLIDE_LETTERS).contains(&letters.len()) {
                continue;
            }
            if !seen.insert(letters.clone()) {
                continue;
            }
            let bytes = letters.as_bytes();
            let last = bytes[bytes.len() - 1] - b'a';
            let mut letter_mask = 0u32;
            for &b in bytes {
                letter_mask |= 1u32 << (b - b'a');
            }
            self.entries.push(GlideLexiconEntry {
                letters: letters.into_boxed_str(),
                letter_mask,
                last,
            });
            if self.entries.len() >= MAX_USER_GLIDE_ENTRIES {
                break;
            }
        }
        &self.entries
    }
}
