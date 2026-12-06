//! 上屏后的空闲候选；没有预编辑，不参与普通组字的自动提交。

use std::path::PathBuf;

use crate::dictionary::pinyin::PinyinDatabase;
use crate::lattice::offensive::OffensiveWords;
use crate::local::emoji_suggest::suggest_context_emojis;
use crate::ordering::{apply_order, prediction_order, CandidateScorer};
use crate::text::is_all_han;
use crate::types::{CandidateSource, WordItem};
use crate::user_dictionary::ngram_store::PersonalNgramStore;

const LIMIT: usize = 8;
/// 上下文 Emoji 推荐最多占用的尾部槽位，绝不挤占高概率文本续写。
const EMOJI_TAIL_LIMIT: usize = 2;

/// 打开候选池（[`Prediction::set_pool`]）时词库续写多取到几条，模型排过之后仍只给 [`LIMIT`] 条。与 `PinyinDatabase::query_next_words` 每张表的上限相同。
pub(super) const POOL: usize = 32;

pub(super) struct Prediction {
    pub enabled: bool,
    allowed: bool,
    /// 宿主挂了候选打分器：词库续写多取到 [`POOL`] 条，等 [`Self::order`] 按模型排过再截到 [`LIMIT`]。
    pool: bool,
    pub rows: Vec<WordItem>,
    seeds: Vec<(String, String)>,
    /// `rows` 开头有几行是个人习惯（`PersonalNgramStore::next_words`），其余是词库续写与尾部上下文 Emoji。
    personal: usize,
    /// `rows` 末尾附加了几行上下文 Emoji 推荐（不参与语言模型排序，点击直接上屏且不学习）。
    emoji_count: usize,
    /// 候选池里排在 `rows` 之外的词库续写，连同各自的种子；只在打开候选池时有。
    spare: Vec<(WordItem, (String, String))>,
    /// 这次上屏的文字，等 [`Self::order`] 拿它接在上文后面打分；排过一次、或者没有可排的就是 `None`，所以每次上屏只打一次分。
    pending: Option<String>,
    path: PathBuf,
    database: Option<PinyinDatabase>,
    /// 联想不给的粗俗词：词库打开时从它的 `sentence_excluded` 表读，没有就是内嵌表，见 `lattice::offensive`。
    offensive: OffensiveWords,
}

impl Prediction {
    pub fn new(enabled: bool, path: PathBuf) -> Self {
        Self {
            enabled,
            allowed: true,
            pool: false,
            rows: Vec::new(),
            seeds: Vec::new(),
            personal: 0,
            emoji_count: 0,
            spare: Vec::new(),
            pending: None,
            path,
            database: None,
            offensive: OffensiveWords::default(),
        }
    }

    pub fn clear(&mut self) {
        self.rows.clear();
        self.seeds.clear();
        self.personal = 0;
        self.emoji_count = 0;
        self.spare.clear();
        self.pending = None;
    }

    /// 联想空闲时释放惰性打开的拼音词库句柄，下一次联想按需重新打开。
    pub fn drop_idle_database(&mut self) {
        if self.rows.is_empty() {
            self.database = None;
        }
    }

    pub fn set_allowed(&mut self, allowed: bool) {
        self.allowed = allowed;
        if !allowed {
            self.clear();
        }
    }

    /// 只影响之后的联想；关掉时正在显示的行留着（它们已经是按词频的前 [`LIMIT`] 条），只是不再等模型排序。
    pub fn set_pool(&mut self, enabled: bool) {
        self.pool = enabled;
        if !enabled {
            self.spare.clear();
            self.pending = None;
        }
    }

    pub fn selected(&self, index: usize) -> Option<(WordItem, String, String)> {
        let row = self.rows.get(index)?.clone();
        let (word, pinyin) = self.seeds.get(index)?.clone();
        Some((row, word, pinyin))
    }

    /// `word` 与 `pinyin` 是查词库续写用的种子（连续选联想时是上一次的种子接上选中的行），`committed` 是这一次真正上屏的文字，打分时接在上文后面。
    pub fn show(
        &mut self,
        word: &str,
        pinyin: &str,
        committed: &str,
        previous: &str,
        personal: Option<&PersonalNgramStore>,
        emoji_enabled: bool,
    ) {
        self.clear();
        if !self.enabled || !self.allowed || !is_all_han(word) {
            return;
        }
        // 词库在第一次联想时才打开，个人习惯行也要按词库的粗俗词表过滤，所以先打开它。
        if self.database.is_none() {
            let database = PinyinDatabase::open(&self.path);
            self.offensive = database.offensive_words();
            self.database = Some(database);
        }
        if let Some(personal) = personal {
            for (next, count) in personal.next_words(previous, LIMIT) {
                if !is_all_han(&next) {
                    continue;
                }
                self.push(
                    &next,
                    "",
                    count.min(i64::MAX as u64) as i64,
                    next.clone(),
                    String::new(),
                    LIMIT,
                );
            }
        }
        self.personal = self.rows.len();
        let emojis: Vec<&'static str> = if emoji_enabled {
            suggest_context_emojis(committed, EMOJI_TAIL_LIMIT)
        } else {
            Vec::new()
        };
        let reserved_emoji = emojis.len().min(LIMIT.saturating_sub(self.personal));
        let text_limit = LIMIT - reserved_emoji;
        if !pinyin.is_empty() {
            if let Some(database) = self.database.as_ref() {
                let limit = if self.pool { POOL } else { text_limit };
                let rows = database.query_next_words(word, pinyin, limit);
                for row in rows {
                    let seed_word = format!("{word}{}", row.value);
                    let seed_pinyin = format!("{pinyin}'{}", row.key);
                    self.push(
                        &row.value,
                        &row.key,
                        row.weight,
                        seed_word,
                        seed_pinyin,
                        text_limit,
                    );
                }
            }
        }
        for emoji in emojis.into_iter().take(reserved_emoji) {
            let row = WordItem::new("", emoji, 0, CandidateSource::Emoji, "");
            self.rows.push(row);
            self.seeds.push((String::new(), String::new()));
            self.emoji_count += 1;
        }
        if self.pool && self.personal < text_limit && !committed.is_empty() {
            self.pending = Some(committed.to_owned());
        }
    }

    /// 按模型给这次上屏后的词库续写排序（规则见 [`prediction_order`]），并在词库续写稀疏时融合模型生成式续写；
    /// 个人习惯行原样留在前面、上下文 Emoji 原样留在末尾；`before` 是这次上屏之前的文字。排过一次就不再排。返回显示的行变了没有。
    pub fn order(&mut self, scorer: &mut dyn CandidateScorer, before: &str) -> bool {
        let Some(committed) = self.pending.take() else {
            return false;
        };
        let text_end = self.rows.len().saturating_sub(self.emoji_count);
        let dict_count = text_end.saturating_sub(self.personal) + self.spare.len();
        let context = format!("{before}{committed}");
        let path = &self.path;
        let database = self.database.as_ref();
        let offensive = &self.offensive;
        let mut expand = |starter: &str, max_items: usize| -> Vec<String> {
            let Some(database) = database else {
                return Vec::new();
            };
            database
                .query_short_words_starting_with(path, starter, max_items)
                .into_iter()
                .filter(|word| !offensive.is_offensive(word))
                .collect()
        };
        let proposed = scorer.propose_next_tokens_with_expansions(&context, 6, &mut expand);
        if proposed.is_empty() && dict_count < 2 {
            return false;
        }
        let tail_emojis: Vec<(WordItem, (String, String))> = self
            .rows
            .drain(text_end..)
            .zip(self.seeds.drain(text_end..))
            .collect();
        self.emoji_count = 0;

        let mut dictionary: Vec<(WordItem, (String, String))> = self
            .rows
            .drain(self.personal..)
            .zip(self.seeds.drain(self.personal..))
            .chain(self.spare.drain(..))
            .collect();
        let text_slots = LIMIT.saturating_sub(self.personal + tail_emojis.len());
        let shown_before: Vec<_> = dictionary
            .iter()
            .take(text_slots)
            .map(|(row, _)| row.word.clone())
            .collect();

        // 将生成式高置信续写合并进词库候选池（去重并过滤粗俗词），与词库续写同台经 `prediction_order` 公平比较。
        for (word, _score) in proposed {
            if word.is_empty()
                || !is_all_han(&word)
                || self.offensive.is_offensive(&word)
                || self.rows.iter().any(|row| row.word == word)
                || dictionary.iter().any(|(row, _)| row.word == word)
            {
                continue;
            }
            let mut row = WordItem::new("", &word, 0, CandidateSource::Generated, "");
            row.sentence_words.push(word.clone());
            dictionary.push((row, (word, String::new())));
        }

        if dictionary.len() >= 2 {
            let texts: Vec<&str> = dictionary
                .iter()
                .map(|(row, _)| row.word.as_str())
                .collect();
            if let Some(order) = prediction_order(scorer, &context, &texts) {
                apply_order(&mut dictionary, &order);
            }
        }
        dictionary.truncate(text_slots);
        let changed = dictionary
            .iter()
            .map(|(row, _)| row.word.as_str())
            .ne(shown_before.iter().map(|word| word.as_str()));
        for (row, seed) in dictionary {
            self.rows.push(row);
            self.seeds.push(seed);
        }
        for (row, seed) in tail_emojis {
            self.rows.push(row);
            self.seeds.push(seed);
            self.emoji_count += 1;
        }
        changed
    }

    fn push(
        &mut self,
        word: &str,
        pinyin: &str,
        weight: i64,
        seed_word: String,
        seed_pinyin: String,
        text_limit: usize,
    ) {
        let full = self.rows.len() >= text_limit;
        // 个人习惯行在前、最多 `text_limit` 条，所以放不下的只会是词库续写；打开候选池时留给模型排序。
        if (full && !self.pool)
            || self.rows.iter().any(|row| row.word == word)
            || self.spare.iter().any(|(row, _)| row.word == word)
        {
            return;
        }
        // 联想是用户什么都没打时给的词，粗俗词不给，见 `lattice::offensive`。词库联想给的是词的后半截（上屏 巨 联想 乳），所以连同上屏的部分（`seed_word`）一起查。
        if self.offensive.is_offensive(word) || self.offensive.is_offensive(&seed_word) {
            return;
        }
        let mut row = WordItem::new("", word, weight, CandidateSource::Generated, pinyin);
        row.sentence_words.push(word.to_owned());
        if full {
            self.spare.push((row, (seed_word, seed_pinyin)));
            return;
        }
        self.rows.push(row);
        self.seeds.push((seed_word, seed_pinyin));
    }
}
