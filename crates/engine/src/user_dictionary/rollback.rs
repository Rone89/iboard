//! 误上屏秒删时对本次刚写入用户词库的自动造词做无墓碑回滚。
//!
//! 与用户显式长按「从词库中删除」（`removal::delete_dictionary_candidate`）不同：
//! 显式删词需要写入 `operation = 'delete'` 墓碑以压制自带词库并在跨代重放时持续生效；
//! 而误触上屏后紧接着按退格回删，只是撤销刚才那一次自动造词（如误把「着不去」当作整句写入用户词库），
//! 必须同时清除主词库工作行与 `user_dictionary_operations` 中的 `user_inserted = 1` 记录且**不留墓碑**，
//! 这样用户日后真想使用该词时仍可正常重新学习。

use std::path::Path;

use rusqlite::{params, TransactionBehavior};

use super::journal::{ensure_user_database, open_dictionary_for_writing, pinyin_table, UNSTORABLE_ENTRY};
use super::replay::attach;
use crate::error::{EngineError, Result};
use crate::types::PersonalDictionaryKind;

const JOURNAL_ALIAS: &str = "candidate_journal";

/// 单次提交过程中新插入工作词库与用户日志的一条自动造词记录。
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct InsertedUserWord {
    pub kind: PersonalDictionaryKind,
    pub key: String,
    pub value: String,
}

/// 回滚 `entries` 中仍处于 `operation = 'upsert' AND user_inserted = 1` 状态的新造词记录；
/// 对词库自带行或非用户自动插入行绝不误删。返回是否实际回滚了至少一条记录。
pub(crate) fn rollback_inserted_user_words(
    main_db: &Path,
    user_db: &Path,
    entries: &[InsertedUserWord],
) -> Result<bool> {
    if entries.is_empty() || !user_db.try_exists()? {
        return Ok(false);
    }
    if user_db.to_str().is_none() {
        return Err(EngineError::invalid(UNSTORABLE_ENTRY));
    }
    ensure_user_database(user_db)?;
    let mut connection = open_dictionary_for_writing(main_db)?;
    attach(&connection, user_db, JOURNAL_ALIAS)?;
    let transaction = connection.transaction_with_behavior(TransactionBehavior::Immediate)?;
    let mut rolled_back = false;

    for entry in entries {
        if entry.key.is_empty() || entry.value.is_empty() {
            continue;
        }
        let Some(table) = (match entry.kind {
            PersonalDictionaryKind::Pinyin => pinyin_table(&entry.key),
            PersonalDictionaryKind::Wubi
            | PersonalDictionaryKind::Wubi98
            | PersonalDictionaryKind::WubiXsj => entry.kind.wubi_table().map(str::to_owned),
            PersonalDictionaryKind::English
            | PersonalDictionaryKind::QuickPhrase
            | PersonalDictionaryKind::Cantonese => None,
        }) else {
            continue;
        };

        // 仅当日志确认该条目确系用户自动插入且未被删除时才回滚，防止误删内置词条。
        let journal_deleted = transaction.execute(
            &format!(
                "DELETE FROM {JOURNAL_ALIAS}.user_dictionary_operations \
                 WHERE dictionary=?1 AND key=?2 AND value=?3 \
                 AND operation='upsert' AND user_inserted=1"
            ),
            params![entry.kind.journal_name(), entry.key, entry.value],
        )?;
        if journal_deleted == 0 {
            continue;
        }
        transaction.execute(
            &format!("DELETE FROM main.\"{table}\" WHERE key=?1 AND value=?2"),
            params![entry.key, entry.value],
        )?;
        rolled_back = true;
    }

    transaction.commit()?;
    Ok(rolled_back)
}

#[cfg(test)]
mod tests {
    use rusqlite::{params, Connection};

    use super::*;
    use crate::assets;
    use crate::paths::RuntimePaths;
    use crate::session::{Session, SessionOptions};
    use crate::types::{CandidateSource, SchemeType};
    use crate::user_dictionary::journal::{is_user_deleted, is_user_inserted};

    fn stage_synthetic_session_dir(name: &str) -> (std::path::PathBuf, RuntimePaths) {
        let nanos = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let root = std::env::temp_dir().join(format!("msime-rollback-{name}-{nanos}"));
        let dict_dir = root.join("dict");
        let user_dir = root.join("user");
        let res_dir = root.join("res");
        let cache_dir = root.join("cache");
        std::fs::create_dir_all(&dict_dir).unwrap();
        std::fs::create_dir_all(&user_dir).unwrap();
        std::fs::create_dir_all(&res_dir).unwrap();
        std::fs::create_dir_all(&cache_dir).unwrap();

        let main_db = dict_dir.join(assets::MAIN_DICTIONARY);
        let conn = Connection::open(&main_db).unwrap();
        conn.execute_batch(
            "CREATE TABLE tbl_1_z(key TEXT, jp TEXT, value TEXT, weight INTEGER);
             CREATE TABLE tbl_1_b(key TEXT, jp TEXT, value TEXT, weight INTEGER);
             CREATE TABLE tbl_1_q(key TEXT, jp TEXT, value TEXT, weight INTEGER);
             CREATE TABLE tbl_2_z(key TEXT, jp TEXT, value TEXT, weight INTEGER);
             CREATE TABLE tbl_3_z(key TEXT, jp TEXT, value TEXT, weight INTEGER);
             INSERT INTO tbl_1_z VALUES('zhe','z','这',9000000),('zhe','z','着',600000);
             INSERT INTO tbl_1_b VALUES('bu','b','不',8000000);
             INSERT INTO tbl_1_q VALUES('qu','q','去',7000000);
             INSERT INTO tbl_2_z VALUES('zhe''bu','zb','这不',500000);
             INSERT INTO tbl_3_z VALUES('zhe''bu''ru','zbr','这不如',3600);",
        )
        .unwrap();

        let paths = RuntimePaths {
            resources: res_dir,
            user_data: user_dir,
            cache: cache_dir,
            dictionaries: dict_dir,
        };
        (root, paths)
    }

    fn count_main_row(main_db: &Path, table: &str, key: &str, value: &str) -> i64 {
        let conn = Connection::open(main_db).unwrap();
        conn.query_row(
            &format!("SELECT COUNT(*) FROM \"{table}\" WHERE key=?1 AND value=?2"),
            params![key, value],
            |row| row.get(0),
        )
        .unwrap()
    }

    #[test]
    fn rollback_never_deletes_shipped_dictionary_row() {
        let (root, paths) = stage_synthetic_session_dir("shipped");
        let main_db = paths.dictionary(assets::MAIN_DICTIONARY);
        let user_db = paths.user(assets::USER_JOURNAL);
        ensure_user_database(&user_db).unwrap();

        let rolled = rollback_inserted_user_words(
            &main_db,
            &user_db,
            &[InsertedUserWord {
                kind: PersonalDictionaryKind::Pinyin,
                key: "zhe'bu'ru".to_owned(),
                value: "这不如".to_owned(),
            }],
        )
        .unwrap();
        assert!(!rolled, "未在日志标记 user_inserted=1 的自带词绝不能被误删");
        assert_eq!(count_main_row(&main_db, "tbl_3_z", "zhe'bu'ru", "这不如"), 1);

        let _ = std::fs::remove_dir_all(&root);
    }

    #[test]
    fn twenty_six_key_sentence_commit_and_undo_removes_phrase_without_tombstone() {
        let (root, paths) = stage_synthetic_session_dir("26k");
        let main_db = paths.dictionary(assets::MAIN_DICTIONARY);
        let user_db = paths.user(assets::USER_JOURNAL);

        let mut options = SessionOptions::new(paths.clone());
        options.scheme = SchemeType::Quanpin;
        let mut session = Session::new(options).unwrap();

        for &b in b"zhebuqu" {
            session.character(b, false);
        }
        let generated_index = session
            .snapshot()
            .candidates
            .iter()
            .position(|row| row.word == "这不去" && row.source == CandidateSource::Generated)
            .expect("首次输入 zhebuqu 应生成整句「这不去」");
        let committed = session.select(generated_index);
        assert_eq!(committed.commit.as_deref(), Some("这不去"));
        assert_eq!(count_main_row(&main_db, "tbl_3_z", "zhe'bu'qu", "这不去"), 1);
        assert!(is_user_inserted(
            &user_db,
            PersonalDictionaryKind::Pinyin,
            "zhe'bu'qu",
            "这不去"
        ));

        // 传入不匹配的词不触发回滚；传入刚上屏的「这不去」一次性清掉主表与日志记录，且不写墓碑。
        assert!(!session.undo_last_learning("其他词"));
        assert!(session.undo_last_learning("这不去"));
        assert!(!session.undo_last_learning("这不去"), "回滚只能消费一次");
        assert_eq!(count_main_row(&main_db, "tbl_3_z", "zhe'bu'qu", "这不去"), 0);
        assert!(!is_user_inserted(
            &user_db,
            PersonalDictionaryKind::Pinyin,
            "zhe'bu'qu",
            "这不去"
        ));
        assert!(
            !is_user_deleted(
                &user_db,
                PersonalDictionaryKind::Pinyin,
                "zhe'bu'qu",
                "这不去"
            ),
            "秒删回滚绝不能写永久墓碑"
        );

        // 日后再次刻意上屏同一句时仍可正常学进用户词库。
        for &b in b"zhebuqu" {
            session.character(b, false);
        }
        let idx2 = session
            .snapshot()
            .candidates
            .iter()
            .position(|row| row.word == "这不去" && row.source == CandidateSource::Generated)
            .expect("回滚后应重新回到 Generated 而非 Database");
        let committed2 = session.select(idx2);
        assert_eq!(committed2.commit.as_deref(), Some("这不去"));
        assert_eq!(count_main_row(&main_db, "tbl_3_z", "zhe'bu'qu", "这不去"), 1);

        let _ = std::fs::remove_dir_all(&root);
    }

    #[test]
    fn nine_key_sentence_commit_and_undo_removes_phrase_without_tombstone() {
        let (root, paths) = stage_synthetic_session_dir("9k");
        let main_db = paths.dictionary(assets::MAIN_DICTIONARY);
        let user_db = paths.user(assets::USER_JOURNAL);

        let mut options = SessionOptions::new(paths.clone());
        options.scheme = SchemeType::Quanpin;
        let mut session = Session::new(options).unwrap();
        session.set_nine_key_enabled(true);

        for &b in b"9432878" {
            session.character(b, false);
        }
        let generated_index = session
            .snapshot()
            .candidates
            .iter()
            .position(|row| row.word == "这不去" && row.source == CandidateSource::Generated)
            .expect("九键首次输入 9432878 应生成整句「这不去」");
        let committed = session.select(generated_index);
        assert_eq!(committed.commit.as_deref(), Some("这不去"));
        assert_eq!(count_main_row(&main_db, "tbl_3_z", "zhe'bu'qu", "这不去"), 1);
        assert!(is_user_inserted(
            &user_db,
            PersonalDictionaryKind::Pinyin,
            "zhe'bu'qu",
            "这不去"
        ));

        assert!(session.undo_last_learning("这不去"));
        assert_eq!(count_main_row(&main_db, "tbl_3_z", "zhe'bu'qu", "这不去"), 0);
        assert!(!is_user_inserted(
            &user_db,
            PersonalDictionaryKind::Pinyin,
            "zhe'bu'qu",
            "这不去"
        ));
        assert!(!is_user_deleted(
            &user_db,
            PersonalDictionaryKind::Pinyin,
            "zhe'bu'qu",
            "这不去"
        ));

        // 回滚后重打 9432878，「这不去」不再以用户词（10000 权重）霸占首位。
        for &b in b"9432878" {
            session.character(b, false);
        }
        assert!(
            session
                .snapshot()
                .candidates
                .iter()
                .any(|row| row.word == "这不去" && row.source == CandidateSource::Generated),
            "九键回滚后缓存应刷新，重新按 Generated 输出"
        );

        let _ = std::fs::remove_dir_all(&root);
    }

    #[test]
    fn nine_key_finish_multi_segment_undo_matches_full_committed_text() {
        let (root, paths) = stage_synthetic_session_dir("9k-finish");
        let main_db = paths.dictionary(assets::MAIN_DICTIONARY);
        let user_db = paths.user(assets::USER_JOURNAL);

        let mut options = SessionOptions::new(paths.clone());
        options.scheme = SchemeType::Quanpin;
        let mut session = Session::new(options).unwrap();
        session.set_nine_key_enabled(true);

        for &b in b"9432878" {
            session.character(b, false);
        }
        // 选「这不」留下 `78`，再经 `finish_composition` 一次上屏余段并合成三字词。
        let partial_idx = session
            .snapshot()
            .candidates
            .iter()
            .position(|row| row.word == "这不")
            .expect("应存在前缀词「这不」");
        assert_eq!(session.select(partial_idx).commit.as_deref(), Some("这不"));
        let rest = session.finish(0);
        assert_eq!(rest.commit.as_deref(), Some("去"));
        assert_eq!(count_main_row(&main_db, "tbl_3_z", "zhe'bu'qu", "这不去"), 1);

        // 紧接着按退格传入最后上屏段「去」，必须成功撤销刚连成的三字用户词「这不去」。
        assert!(session.undo_last_learning("去"));
        assert_eq!(count_main_row(&main_db, "tbl_3_z", "zhe'bu'qu", "这不去"), 0);
        assert!(!is_user_inserted(
            &user_db,
            PersonalDictionaryKind::Pinyin,
            "zhe'bu'qu",
            "这不去"
        ));

        let _ = std::fs::remove_dir_all(&root);
    }
}
