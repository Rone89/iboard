//! 九键按音节回删（已确认候选拼音优先撤销候选、未确认按键段按音节删除）与纯声母简拼（如 `99`）逐位选拼音支持。

use super::{
    boost_used_initials, choice_kind, initials_apply, initials_for_digit, is_initials_row,
    rank_key, retain_unique_words, Choice, InitialsBoost, KeyGrid, LockUndo, NineKeySession,
    CANDIDATE_LIMIT, COMPLETION_WEIGHT_RATIO, DIGIT_LIMIT, SYLLABLE_ROWS_BEFORE_INITIALS,
};
use crate::types::{Command, KeyResult, WordItem};

/// 九键输入 2 键及以上未锁定数字时，完整覆盖已按数字的精确读音（如 `746` 的 `qin`/`pin`）优先于未按完的超长补全读音（如 `shou`/`qi'ma`/`si'nian`）；
/// 仅剩 1 位未锁定数字（如单独按 `3` 或锁定 `wo` 后按 `3`）仍允许单字补全（如 `的` 领先 `额`）。
pub(super) fn prefers_exact_reading(grid: KeyGrid, unlocked_digit_count: usize) -> bool {
    matches!(grid, KeyGrid::NineKey) && unlocked_digit_count >= 2
}

/// iOS 原生九键精确优先排序：完整覆盖当前已按按键的精确读音排在未按完的超长补全之前；
/// 保护最多 `SYLLABLE_ROWS_BEFORE_INITIALS` 个正权重精确音节行后，再与简拼行按精确倍数归并（避免 0 权重生僻字或未按完补全挡住高频简拼，也避免低频三字简拼淹没 `拼/勤/琴`）。
pub(super) fn order_candidates_preferring_exact(
    candidates: &mut Vec<WordItem>,
    initials_lead: bool,
    boost: Option<&InitialsBoost>,
    grid: KeyGrid,
    truncate: bool,
) {
    if candidates.len() <= super::SMALL_CANDIDATE_SORT {
        candidates.sort_by_key(|item| rank_key(item, true, initials_lead, grid));
    } else {
        candidates.sort_by_cached_key(|item| rank_key(item, true, initials_lead, grid));
    }
    retain_unique_words(candidates);
    if !initials_lead {
        interleave_initials_preferring_exact(candidates, grid);
    }
    if let Some(boost) = boost {
        boost_used_initials(candidates, initials_lead, boost);
    }
    if truncate {
        candidates.truncate(CANDIDATE_LIMIT);
    }
}

fn interleave_initials_preferring_exact(candidates: &mut Vec<WordItem>, grid: KeyGrid) {
    let mut start = 0;
    while start < candidates.len() {
        let coverage = candidates[start].pinyin.len();
        let generated = candidates[start].source.is_generated_or_fallback();
        let end = start
            + candidates[start..]
                .iter()
                .take_while(|item| {
                    item.pinyin.len() == coverage
                        && item.source.is_generated_or_fallback() == generated
                })
                .count();
        if !generated {
            let middle = start
                + candidates[start..end]
                    .iter()
                    .take_while(|item| !is_initials_row(item))
                    .count();
            let exact_kept = candidates[start..middle]
                .iter()
                .take(SYLLABLE_ROWS_BEFORE_INITIALS)
                .take_while(|item| {
                    grid.reading_code_len(&item.canonical_pinyin) == coverage && item.weight > 0
                })
                .count();
            let kept = start + exact_kept;
            if kept < middle && middle < end {
                let mut syllables: Vec<WordItem> = candidates.drain(kept..end).collect();
                let initials = syllables.split_off(middle - kept);
                let mut syllables = syllables.into_iter().peekable();
                let mut initials = initials.into_iter().peekable();
                let mut merged = Vec::with_capacity(end - kept);
                loop {
                    let take_initial = match (syllables.peek(), initials.peek()) {
                        (Some(syllable), Some(initial)) => {
                            let exact_syllable = grid.reading_code_len(&syllable.canonical_pinyin)
                                == coverage
                                && syllable.weight > 0;
                            if exact_syllable {
                                initial.weight
                                    > syllable.weight.saturating_mul(COMPLETION_WEIGHT_RATIO)
                            } else {
                                initial.weight > syllable.weight
                            }
                        }
                        (None, Some(_)) => true,
                        (_, None) => false,
                    };
                    let next = if take_initial {
                        initials.next()
                    } else {
                        syllables.next()
                    };
                    match next {
                        Some(item) => merged.push(item),
                        None => break,
                    }
                }
                candidates.splice(kept..kept, merged);
            }
        }
        start = end;
    }
}

/// 判断已锁定分片是否为单声母简拼（如 `99` 下点选的 `w`、`x`，不含零声母单韵母音节 `a`/`o`/`e`）。
pub(super) fn is_locked_single_consonant(piece: &str) -> bool {
    piece.len() == 1
        && piece
            .as_bytes()
            .first()
            .is_some_and(|&b| b.is_ascii_lowercase() && !matches!(b, b'a' | b'o' | b'e'))
}

/// 核对词典行的分节拼音是否与 `locked` 已锁定段兼容（完整音节精确匹配，单声母简拼匹配音节首字母）。
pub(super) fn agrees_with_locked_segments(matched: &str, locked: &[String]) -> bool {
    if locked.is_empty() {
        return true;
    }
    if matched.is_empty() {
        return false;
    }
    for (m_seg, l_seg) in matched.split('\'').zip(locked.iter()) {
        if is_locked_single_consonant(l_seg) {
            if !m_seg.starts_with(l_seg.as_str()) {
                return false;
            }
        } else if m_seg != l_seg {
            return false;
        }
    }
    true
}

/// 当多键纯声母序列（如 `99`）无法切出任何常规音节路径，或前段已锁定单声母（如 `w'9`）时，补充首字单声母查询路径，确保单字候选（如 `我/有`）与双字简拼词一并提供。
pub(super) fn append_single_initial_fallback_paths(
    grid: KeyGrid,
    locked: &[String],
    remaining: &str,
    splits: &[usize],
    has_combinable_syllables: bool,
    initial: Option<u8>,
    alternatives: &mut Vec<Vec<String>>,
) {
    if !matches!(grid, KeyGrid::NineKey) {
        return;
    }
    if alternatives.is_empty()
        && locked.is_empty()
        && !has_combinable_syllables
        && splits.is_empty()
        && initials_apply(remaining.len(), splits)
    {
        if let Some(&first_digit) = remaining.as_bytes().first() {
            for letter in initials_for_digit(grid, first_digit) {
                if initial.is_none_or(|wanted| wanted == letter) {
                    alternatives.push(vec![char::from(letter).to_string()]);
                }
            }
        }
    } else if locked.len() == 1
        && is_locked_single_consonant(&locked[0])
        && !remaining.is_empty()
        && !alternatives.iter().any(Vec::is_empty)
    {
        alternatives.push(Vec::new());
    }
}

/// 计算候选拼音覆盖的数字位数：常规完整音节走 `matching_code_prefix_len`；`99` / `w'9` 等单声母首字回退路径覆盖首键 1 位数字。
pub(super) fn covered_prefix_len(
    grid: KeyGrid,
    matched: &str,
    digits: &str,
    path: &[String],
    locked: &[String],
) -> Option<usize> {
    if let Some(covered) = grid.matching_code_prefix_len(matched, digits) {
        return Some(covered);
    }
    let single_syllable = !matched.is_empty() && !matched.as_bytes().contains(&b'\'');
    let is_single_initial_fallback = (locked.is_empty()
        && path.len() == 1
        && is_locked_single_consonant(&path[0]))
        || (locked.len() == 1 && is_locked_single_consonant(&locked[0]) && path.is_empty());
    if matches!(grid, KeyGrid::NineKey)
        && single_syllable
        && is_single_initial_fallback
        && !digits.is_empty()
    {
        return grid.matching_code_prefix_len(matched, &digits[..1]);
    }
    None
}

/// 计算带已锁定简拼段或首字母限定（如 `99` 选 `w` / `w'9` / `w'x`）的简拼查询码集合。
pub(super) fn constrained_initials_codes(
    grid: KeyGrid,
    locked: &[String],
    remaining: &str,
    splits: &[usize],
    has_combinable_syllables: bool,
    initial: Option<u8>,
    limit: usize,
) -> Option<Vec<String>> {
    let standard_unlocked =
        locked.is_empty() && initial.is_none() && initials_apply(remaining.len(), splits);
    let nine_key_initial_filtered = matches!(grid, KeyGrid::NineKey)
        && locked.is_empty()
        && initial.is_some()
        && !has_combinable_syllables
        && initials_apply(remaining.len(), splits);
    let nine_key_locked_consonant = matches!(grid, KeyGrid::NineKey)
        && !locked.is_empty()
        && locked.iter().any(|s| is_locked_single_consonant(s))
        && locked.len() + remaining.len() >= 2
        && (remaining.is_empty()
            || (remaining.len() == 1 && splits.is_empty())
            || initials_apply(remaining.len(), splits));

    if !standard_unlocked && !nine_key_initial_filtered && !nine_key_locked_consonant {
        return None;
    }

    let total_len = locked.len() + remaining.len();
    let mut total = 1usize;
    for seg in locked {
        if !seg.as_bytes().first().is_some_and(u8::is_ascii_lowercase) {
            return None;
        }
    }
    for (idx, digit) in remaining.bytes().enumerate() {
        let count = if idx == 0 && initial.is_some() {
            1
        } else {
            initials_for_digit(grid, digit).count()
        };
        total = total.saturating_mul(count);
        if count == 0 || total > limit {
            return None;
        }
    }

    // 一次只保留一条前缀，到叶子才分配结果；展开顺序仍是前缀优先、键内按原字母顺序。
    // 只从刷新入口调用，递归深度不超过组码上限 DIGIT_LIMIT。
    fn expand(grid: KeyGrid, digits: &[u8], prefix: &mut String, codes: &mut Vec<String>) {
        let Some((&digit, rest)) = digits.split_first() else {
            codes.push(prefix.clone());
            return;
        };
        for letter in initials_for_digit(grid, digit) {
            prefix.push(char::from(letter));
            expand(grid, rest, prefix, codes);
            prefix.pop();
        }
    }

    let mut prefix = String::with_capacity(total_len);
    for seg in locked {
        prefix.push(char::from(seg.as_bytes()[0]));
    }
    if remaining.is_empty() {
        return Some(vec![prefix]);
    }
    let mut digits = remaining.as_bytes();
    if let Some(letter) = initial {
        prefix.push(char::from(letter));
        digits = &digits[1..];
    }
    let mut codes = Vec::with_capacity(total);
    expand(grid, digits, &mut prefix, &mut codes);
    Some(codes)
}

impl NineKeySession {
    /// 判断在九键顶栏直接点选单字母时是否应将其作为 1 位简拼段锁入 `self.locked`：
    /// - 剩余 2 键及以上但无法拼出任何完整多字母音节（如 `99`、`95`、`55`）；
    /// - 或前面已有锁定段且末尾仅剩最后 1 位数字（如 `w'9` 再选 `x` 锁成 `w'x`）。
    pub(super) fn should_lock_single_consonant(&self, browse: bool, choices: &[String]) -> bool {
        if browse || !matches!(self.grid, KeyGrid::NineKey) {
            return false;
        }
        let remaining_len = self.digits.len().saturating_sub(self.locked_length());
        if remaining_len >= 2 {
            return !choices
                .iter()
                .any(|c| matches!(choice_kind(c), Choice::Syllable));
        }
        remaining_len == 1 && !self.locked.is_empty()
    }

    /// 将单声母简拼（占 1 位数字）推入 `self.locked` 并记录 `LockUndo`，使其支持与完整音节一致的退格撤销重选。
    pub(super) fn lock_single_consonant(&mut self, letter: u8, choices: Vec<String>) {
        let offset = self.locked_length();
        if offset >= self.digits.len() {
            return;
        }
        let replaced = self.digits[offset..offset + 1].to_string();
        self.locked.push(char::from(letter).to_string());
        let locked_length = self.locked_length();
        let mut dropped = [0; DIGIT_LIMIT];
        let mut split_count = 0;
        self.splits.retain(|&split| {
            if split <= locked_length {
                dropped[split_count] = split;
                split_count += 1;
                false
            } else {
                true
            }
        });
        self.lock_undo.push(Some(LockUndo {
            replaced,
            replacement_len: 1,
            splits: dropped,
            split_count,
            initial: self.initial.take(),
            choices,
        }));
    }

    /// 光标位于末尾时是否存在「待撤销的已确认候选拼音 / 浏览态 / 首字母筛选」。
    pub fn has_spelling_undo_at_end(&self) -> bool {
        if !self.active() {
            return false;
        }
        let caret = self.caret_position();
        let at_end = caret == self.digits.len();
        if !at_end {
            return false;
        }
        let initial_untouched = self
            .initial
            .is_some_and(|initial| initial.typed == self.digits.len() && initial.splits == self.splits.len());
        self.browse_spelling.is_some() || initial_untouched || self.reselecting()
    }

    /// 九键智能退格：
    /// - 若末尾刚确认了候选拼音（如 `746946` 选完 `pin` 与 `yin` 后的 `pin'yin`，或删完后段只剩 `pin`）、处于浏览态或刚限定首字母：
    ///   仅撤销最后一次候选拼音确认并保留对应数字（如恢复为 `pin'946`，供重新选择 `946` 的候选拼音）；
    /// - 若末尾存在尚未确认候选拼音的数字段（如未选拼音的 `746946` 或 `pin'946` 中的 `946`）：
    ///   按当前分词读音一次删掉最后一个未确认音节的全部数字。
    pub fn backspace_syllable_or_undo(&mut self) -> KeyResult {
        if !self.active() {
            return KeyResult::unhandled();
        }
        let total_len = self.digits.len();
        let caret = self.caret_position();
        if caret != total_len
            || self.has_spelling_undo_at_end()
            || self.splits.last().copied() == Some(total_len)
        {
            return self.command(Command::Backspace);
        }

        let locked_len = self.locked_length();
        let remaining_len = total_len.saturating_sub(locked_len);
        if remaining_len <= 1 {
            return self.command(Command::Backspace);
        }

        let last_user_split = self
            .splits
            .iter()
            .copied()
            .rfind(|&split| split > locked_len && split < total_len);

        let unlocked_syllables: Vec<&str> = self
            .reading
            .split('\'')
            .skip(self.locked.len())
            .filter(|seg| !seg.is_empty())
            .collect();

        let reading_last_start = if unlocked_syllables.is_empty() {
            total_len - 1
        } else if unlocked_syllables.len() == 1 {
            locked_len
        } else {
            let prefix_digits: usize = unlocked_syllables[..unlocked_syllables.len() - 1]
                .iter()
                .map(|seg| self.grid.syllable_code_len(seg))
                .sum();
            if prefix_digits > 0 && prefix_digits < remaining_len {
                locked_len + prefix_digits
            } else {
                total_len - 1
            }
        };

        let target_len = last_user_split
            .map_or(reading_last_start, |split| split.max(reading_last_start))
            .clamp(locked_len, total_len - 1);
        let delete_count = total_len - target_len;

        let mut rejected_candidate = None;
        if target_len == 0 {
            if let Some(stroke) = self.active_glide_stroke.take() {
                rejected_candidate = Some((stroke.top_word, stroke.top_reading));
            }
        }
        for _ in 0..delete_count {
            let end_idx = self.digits.len() - 1;
            self.remove_digit(end_idx);
        }
        let new_len = self.digits.len();
        self.set_caret(new_len);
        if self.splits.last().copied() == Some(new_len) {
            self.splits.pop();
        }
        if !self.active() {
            if let Some((word, reading)) = rejected_candidate {
                self.rejected_glide.record(&word, &reading);
            }
            self.clear_composition();
        }
        self.refresh();
        KeyResult::handled()
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::types::{
        EnglishInputOptions, FrequencyAdjustmentMode, FrequencyAdjustmentOptions,
        FuzzyPinyinOptions,
    };
    use crate::{assets, RuntimePaths};
    use rusqlite::Connection;

    const FIXTURE_SQL: &str = "
        CREATE TABLE tbl_1_p(key TEXT,jp TEXT,value TEXT,weight INTEGER);
        INSERT INTO tbl_1_p VALUES('pin','p','拼',900);
        CREATE TABLE tbl_1_q(key TEXT,jp TEXT,value TEXT,weight INTEGER);
        INSERT INTO tbl_1_q VALUES('qin','q','亲',800);
        CREATE TABLE tbl_1_y(key TEXT,jp TEXT,value TEXT,weight INTEGER);
        INSERT INTO tbl_1_y VALUES('yin','y','音',850);
        INSERT INTO tbl_1_y VALUES('you','y','有',950);
        CREATE TABLE tbl_1_x(key TEXT,jp TEXT,value TEXT,weight INTEGER);
        INSERT INTO tbl_1_x VALUES('xin','x','新',820);
        INSERT INTO tbl_1_x VALUES('xiang','x','想',910);
        CREATE TABLE tbl_1_w(key TEXT,jp TEXT,value TEXT,weight INTEGER);
        INSERT INTO tbl_1_w VALUES('wo','w','我',1000);
        CREATE TABLE tbl_1_z(key TEXT,jp TEXT,value TEXT,weight INTEGER);
        INSERT INTO tbl_1_z VALUES('zai','z','在',980);
        CREATE TABLE tbl_2_p(key TEXT,jp TEXT,value TEXT,weight INTEGER);
        INSERT INTO tbl_2_p VALUES('pin''yin','py','拼音',1500);
        INSERT INTO tbl_2_p VALUES('pin''xin','px','品新',600);
        CREATE TABLE tbl_2_w(key TEXT,jp TEXT,value TEXT,weight INTEGER);
        INSERT INTO tbl_2_w VALUES('wei''xin','wx','微信',1600);
        INSERT INTO tbl_2_w VALUES('wei''zhi','wz','位置',1200);
        CREATE TABLE tbl_2_x(key TEXT,jp TEXT,value TEXT,weight INTEGER);
        INSERT INTO tbl_2_x VALUES('xian''zai','xz','现在',1800);
        INSERT INTO tbl_2_x VALUES('xie''xie','xx','谢谢',1700);
    ";

    fn open_test_session() -> (tempfile::TempDir, NineKeySession) {
        let dir = tempfile::tempdir().expect("tempdir");
        let root = dir.path().to_path_buf();
        Connection::open(root.join(assets::MAIN_DICTIONARY))
            .and_then(|db| db.execute_batch(FIXTURE_SQL))
            .expect("main fixture");
        let paths = RuntimePaths {
            resources: root.clone(),
            user_data: root.clone(),
            cache: root.clone(),
            dictionaries: root,
        };
        let session = NineKeySession::new(
            &paths,
            false,
            FrequencyAdjustmentOptions {
                mode: FrequencyAdjustmentMode::Disabled,
                ..FrequencyAdjustmentOptions::default()
            },
            FuzzyPinyinOptions::default(),
            EnglishInputOptions::default(),
            true,
            false,
        );
        (dir, session)
    }

    #[test]
    fn constrained_codes_only_allocate_final_rows_and_a_prefix() {
        let g = KeyGrid::NineKey;
        for digits in ["68", "2356", "64426", "99999", "88888888", "999999", "99!"] {
            // 未锁定且不筛首字母时，原先的逐层展开与双拼的简拼枚举一致。
            let (expected, old) = crate::ime::personal_rerank::allocations::count(|| {
                super::super::initials_codes(g, digits, 1024)
            });
            let (actual, count) = crate::ime::personal_rerank::allocations::count(|| {
                constrained_initials_codes(g, &[], digits, &[], false, None, 1024)
            });
            assert_eq!(actual, expected);
            let budget = actual.as_ref().map_or(0, |rows| rows.len() + 2);
            eprintln!("简拼 {digits}: {old} → {count} 次申请，上限 {budget}");
            assert!(count <= budget, "{digits}: {count} > {budget}");
        }
    }

    #[test]
    fn constrained_codes_preserve_order_locks_and_budget() {
        let mut grids = vec![KeyGrid::NineKey, KeyGrid::FourteenKey, KeyGrid::EighteenKey];
        for kind in crate::types::NineKeyShuangpinKind::BUILTIN {
            let table = crate::nine_key_shuangpin::builtin_table(kind).unwrap();
            let table = crate::nine_key_shuangpin::nine_key_shuangpin(&table).unwrap();
            grids.push(KeyGrid::NineKeyShuangpin(table));
        }
        for grid in grids {
            let keys: Vec<_> = (0..=127).filter(|&k| !grid.letters(k).is_empty()).collect();
            for &a in &keys {
                for &b in &keys {
                    for &c in &keys {
                        let digits = [a, b, c];
                        let s = std::str::from_utf8(&digits).unwrap();
                        let expected = super::super::initials_codes(grid, s, 1024);
                        let actual = constrained_initials_codes(grid, &[], s, &[], false, None, 1024);
                        assert_eq!(actual, expected);
                    }
                }
            }
        }
        let g = KeyGrid::NineKey;
        let w = ["w".to_owned()];
        let wx = ["w".to_owned(), "x".to_owned()];
        let codes = |locked: &[String], s: &str, initial, limit| {
            constrained_initials_codes(g, locked, s, &[], false, initial, limit).unwrap()
        };
        assert_eq!(codes(&w, "9", None, 4), ["ww", "wx", "wy", "wz"]);
        assert_eq!(codes(&wx, "", None, 1), ["wx"]);
        assert_eq!(codes(&[], "99", Some(b'w'), 4), ["ww", "wx", "wy", "wz"]);
        assert_eq!(
            codes(&[], &"8".repeat(DIGIT_LIMIT), None, 1),
            ["t".repeat(DIGIT_LIMIT)]
        );
        assert!(constrained_initials_codes(g, &w, "9", &[], false, None, 3).is_none());
    }

    #[test]
    fn confirmed_spelling_backspace_cancels_last_lock_while_unconfirmed_deletes_syllable() {
        let (_dir, mut session) = open_test_session();
        for ch in b"746946" {
            assert!(session.character(*ch).handled);
        }
        // 1. 未确认候选拼音时按退格：一次按音节删掉末尾的 `946`（`yin`），再按一次清空 `746`（`pin`）。
        assert!(session.backspace_syllable_or_undo().handled);
        assert_eq!(session.snapshot().preedit, "746");
        assert!(session.backspace_syllable_or_undo().handled);
        assert!(!session.active());

        // 2. 输入 `746946` 并依次确认 `pin` 与 `yin` 后按退格：
        //    第 1 次仅取消 `yin` 的锁定（保留 `946`，允许重选 `xin` 等）；
        //    若不重选再按第 2 次，按音节删掉未确认的 `946` 退回 `pin`；
        //    第 3 次取消 `pin` 的锁定回到 `746`；第 4 次按音节清空。
        for ch in b"746946" {
            assert!(session.character(*ch).handled);
        }
        let pin_idx = session
            .snapshot()
            .nine_key_spellings
            .iter()
            .position(|s| s == "pin")
            .expect("pin offered");
        assert!(session.choose_spelling(pin_idx).handled);
        assert_eq!(session.snapshot().preedit, "pin'946");

        let yin_idx = session
            .snapshot()
            .nine_key_spellings
            .iter()
            .position(|s| s == "yin")
            .expect("yin offered");
        assert!(session.choose_spelling(yin_idx).handled);
        assert_eq!(session.snapshot().preedit, "pin'yin");

        assert!(session.backspace_syllable_or_undo().handled);
        let after_undo_yin = session.snapshot();
        assert_eq!(after_undo_yin.preedit, "pin'946");
        assert!(after_undo_yin.nine_key_spellings.iter().any(|s| s == "xin"));

        // 验证可以重新把 `946` 选成 `xin`
        let xin_idx = after_undo_yin
            .nine_key_spellings
            .iter()
            .position(|s| s == "xin")
            .expect("xin offered");
        assert!(session.choose_spelling(xin_idx).handled);
        assert_eq!(session.snapshot().preedit, "pin'xin");
        assert_eq!(session.snapshot().candidates[0].word.as_str(), "品新");

        // 再次退格回到 `pin'946`，继续退格按音节删掉未确认的 `946`
        assert!(session.backspace_syllable_or_undo().handled);
        assert_eq!(session.snapshot().preedit, "pin'946");
        assert!(session.backspace_syllable_or_undo().handled);
        assert_eq!(session.snapshot().preedit, "pin");
        assert!(session.backspace_syllable_or_undo().handled);
        assert_eq!(session.snapshot().preedit, "746");
        assert!(session.backspace_syllable_or_undo().handled);
        assert!(!session.active());
    }

    #[test]
    fn double_nine_offers_wxyz_and_candidates_and_locks_consonants_step_by_step() {
        let (_dir, mut session) = open_test_session();
        for ch in b"99" {
            assert!(session.character(*ch).handled);
        }
        let initial = session.snapshot();
        assert_eq!(initial.nine_key_spellings, ["W", "X", "Y", "Z", "9"]);
        let words: Vec<&str> = initial.candidates.iter().map(|c| c.word.as_str()).collect();
        assert!(words.contains(&"现在") && words.contains(&"微信") && words.contains(&"我"), "{words:?}");

        // 点选第 1 个 `W`：锁入第 1 段 `w`（`preedit == "w'9"`），候选收敛为 `w*` 简拼词 + `w` 单字
        let w_idx = initial
            .nine_key_spellings
            .iter()
            .position(|s| s == "W")
            .expect("W offered");
        assert!(session.choose_spelling(w_idx).handled);
        let after_w = session.snapshot();
        assert_eq!(after_w.preedit, "w'9");
        let w_words: Vec<&str> = after_w.candidates.iter().map(|c| c.word.as_str()).collect();
        assert!(w_words.contains(&"微信") && w_words.contains(&"位置"), "{w_words:?}");
        assert!(!w_words.contains(&"现在"), "{w_words:?}");

        // 再点第 2 个 `X`：锁成 `w'x`，只剩 `wx` 简拼词；按一次退格取消 `x` 回到 `w'9`
        let x_idx = after_w
            .nine_key_spellings
            .iter()
            .position(|s| s == "X")
            .expect("X offered");
        assert!(session.choose_spelling(x_idx).handled);
        let after_wx = session.snapshot();
        assert_eq!(after_wx.preedit, "w'x");
        assert_eq!(after_wx.candidates[0].word.as_str(), "微信");

        assert!(session.backspace_syllable_or_undo().handled);
        assert_eq!(session.snapshot().preedit, "w'9");
    }

    #[test]
    fn exact_readings_lead_unfinished_completions_on_multi_digit_when_enabled() {
        let dir = tempfile::tempdir().expect("tempdir");
        let root = dir.path().to_path_buf();
        let sql = "
            CREATE TABLE tbl_1_d(key TEXT,jp TEXT,value TEXT,weight INTEGER);
            INSERT INTO tbl_1_d VALUES('de','d','的',100000);
            CREATE TABLE tbl_1_e(key TEXT,jp TEXT,value TEXT,weight INTEGER);
            INSERT INTO tbl_1_e VALUES('e','e','额',1000);
            CREATE TABLE tbl_1_p(key TEXT,jp TEXT,value TEXT,weight INTEGER);
            INSERT INTO tbl_1_p VALUES('pin','p','品',147715);
            INSERT INTO tbl_1_p VALUES('pin','p','拼',37605);
            CREATE TABLE tbl_1_q(key TEXT,jp TEXT,value TEXT,weight INTEGER);
            INSERT INTO tbl_1_q VALUES('qin','q','亲',189512);
            INSERT INTO tbl_1_q VALUES('qin','q','勤',27148);
            CREATE TABLE tbl_1_s(key TEXT,jp TEXT,value TEXT,weight INTEGER);
            INSERT INTO tbl_1_s VALUES('shou','s','手',575458);
            CREATE TABLE tbl_2_q(key TEXT,jp TEXT,value TEXT,weight INTEGER);
            INSERT INTO tbl_2_q VALUES('qi''ma','qm','起码',376869);
            CREATE TABLE tbl_2_s(key TEXT,jp TEXT,value TEXT,weight INTEGER);
            INSERT INTO tbl_2_s VALUES('si''nian','sn','思念',245226);
            CREATE TABLE tbl_3_r(key TEXT,jp TEXT,value TEXT,weight INTEGER);
            INSERT INTO tbl_3_r VALUES('ru''guo''ni','rgn','如果你',3153962);
            INSERT INTO tbl_3_r VALUES('ru''guo''neng','rgn','如果能',191958);
        ";
        Connection::open(root.join(assets::MAIN_DICTIONARY))
            .and_then(|db| db.execute_batch(sql))
            .expect("exact fixture");
        let paths = RuntimePaths {
            resources: root.clone(),
            user_data: root.clone(),
            cache: root.clone(),
            dictionaries: root,
        };
        let mut session = NineKeySession::new(
            &paths,
            false,
            FrequencyAdjustmentOptions {
                mode: FrequencyAdjustmentMode::Disabled,
                ..FrequencyAdjustmentOptions::default()
            },
            FuzzyPinyinOptions::default(),
            EnglishInputOptions::default(),
            true,
            false,
        );
        session.set_prefer_exact_readings(true);

        // 1. 单键 `3` 仍允许单字补全，`的` 领先 `额`
        assert!(session.character(b'3').handled);
        let words_3: Vec<String> = session
            .snapshot()
            .candidates
            .iter()
            .map(|c| c.word.to_string())
            .collect();
        assert_eq!(words_3[..2], ["的", "额"]);
        session.command(Command::Cancel);

        // 2. 三键 `746`：精确 `qin`/`pin` 单字（亲、品、拼、勤）排在未按完补全（手、起码、思念）之前，高频简拼 `如果你` 仍保留在靠前槽位
        for ch in b"746" {
            assert!(session.character(*ch).handled);
        }
        let words_746: Vec<String> = session
            .snapshot()
            .candidates
            .iter()
            .map(|c| c.word.to_string())
            .collect();
        assert_eq!(words_746[0], "亲", "{words_746:?}");
        assert_eq!(words_746[1], "品", "{words_746:?}");
        assert_eq!(words_746[2], "拼", "{words_746:?}");
        let pos_qin = words_746.iter().position(|w| w == "勤").unwrap();
        let pos_shou = words_746.iter().position(|w| w == "手").unwrap();
        let pos_qima = words_746.iter().position(|w| w == "起码").unwrap();
        assert!(pos_qin < pos_shou && pos_qin < pos_qima, "{words_746:?}");
    }
}
