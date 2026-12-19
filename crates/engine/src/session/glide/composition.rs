use super::*;

impl InputSession {
    /// 每笔追加到未确认的整段；语言边界不会确认旧候选。
    pub(super) fn continue_bilingual_glide(
        &mut self,
        spelling: &str,
        next: &[WordItem],
    ) -> KeyResult {
        let previous_letters = self
            .raw_with_cases()
            .bytes()
            .filter(|&letter| letter != b'\'')
            .count();
        let previous: Vec<_> = self
            .candidates()
            .iter()
            .filter(|row| {
                self.glide_candidates.is_some()
                    || row.pinyin.bytes().filter(|&letter| letter != b'\'').count()
                        == previous_letters
            })
            .take(ranking::CANDIDATE_LIMIT)
            .cloned()
            .collect();
        let result = self.insert_glide_letters(spelling);
        let combined = self.raw_with_cases().to_owned();
        let scheme = self.scheme();
        let fuzzy = self.engine.fuzzy_pinyin_options();
        let mut full: Vec<_> = self
            .engine
            .query_raw_candidates(&combined, &combined)
            .into_iter()
            .filter(|row| complete_glide_candidate(scheme, row, &combined, fuzzy))
            .take(ranking::CANDIDATE_LIMIT)
            .collect();
        // 整段查询只对纯中文优先；混合短语由完整的各笔候选组合，不交出任何前缀。
        if previous
            .first()
            .is_some_and(|row| ranking::contains_english(&row.word))
            || next
                .first()
                .is_some_and(|row| ranking::contains_english(&row.word))
        {
            full.clear();
        }
        let mut rows = ranking::interleave(full, ranking::combinations(&previous, next, &combined));
        for row in &mut rows {
            if ranking::contains_english(&row.word) {
                row.source = CandidateSource::EnglishDictionary;
            } else if !row.source.is_dictionary() {
                row.source = CandidateSource::Generated;
            }
        }
        if rows.is_empty() {
            self.clear_glide_candidates();
        } else {
            let complete_count = rows.len();
            self.set_glide_candidates(combined, rows, 0..complete_count);
        }
        self.glide_selection_pending = true;
        result
    }

    /// 滑行后的字母编辑只改拼写，不进入普通打字可能触发的顶字或边界确认路径。
    pub(in crate::session) fn edit_pending_glide(&mut self, value: u8) -> Option<KeyResult> {
        if !self.glide_selection_pending || !self.has_composition() {
            return None;
        }
        if !value.is_ascii_alphabetic() && value != b'\'' {
            return Some(KeyResult::handled());
        }
        let caret = self.caret_position();
        let mut text = self.raw_with_cases().to_owned();
        if value == b'\'' {
            let bytes = text.as_bytes();
            if (caret > 0 && bytes[caret - 1] == b'\'') || bytes.get(caret) == Some(&b'\'') {
                return Some(KeyResult::handled());
            }
        }
        let new_caret = if self.should_separate_typed_after_glide(value) {
            text.insert(caret, '\'');
            text.insert(caret + 1, char::from(value));
            caret + 2
        } else {
            text.insert(caret, char::from(value));
            caret + 1
        };
        let res = self.replace_editing_text(&text, new_caret);
        self.sync_glide_lattice_after_edit();
        Some(res)
    }
}
