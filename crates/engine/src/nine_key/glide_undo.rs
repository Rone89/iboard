//! 纯九键滑行时，撤回一笔直接还原上一笔已经交付的组合状态。

use super::{
    glide_adapt::ActiveNineKeyGlideStroke, glide_lattice::MAX_LATTICE_STROKES, NineKeySession,
};
use crate::types::{SharedString, WordItem};
use std::mem::{size_of, take};

const PAGE_BYTES: usize = 16 * 1024;
const MAX_UNDO_PAGES: usize = MAX_LATTICE_STROKES - 1;

pub(super) struct GlideUndoPage {
    digits: String,
    splits: Vec<usize>,
    reading: String,
    spellings: Vec<String>,
    candidates: Vec<WordItem>,
    contests: Vec<u8>,
    sentence_seeds: Vec<String>,
    completions_discounted: bool,
    alt_offset: usize,
    alt_base_digits: String,
    alt_spellings: Vec<(String, String)>,
    prefix_alts: Vec<(String, String)>,
    stroke_summary: Option<ActiveNineKeyGlideStroke>,
}

fn strings_bytes(buf: &Vec<String>) -> usize {
    buf.capacity() * size_of::<String>() + buf.iter().map(String::capacity).sum::<usize>()
}

fn pairs_bytes(buf: &Vec<(String, String)>) -> usize {
    buf.capacity() * size_of::<(String, String)>()
        + buf
            .iter()
            .map(|(a, b)| a.capacity() + b.capacity())
            .sum::<usize>()
}

/// 候选里的 Arc 字符串按独占来数，多次共享同一缓冲区只会高估。
fn candidate_bytes(row: &WordItem) -> usize {
    fn word_bytes(word: &SharedString) -> usize {
        word.capacity() + size_of::<String>() + 2 * size_of::<usize>()
    }
    word_bytes(&row.pinyin)
        + word_bytes(&row.canonical_pinyin)
        + word_bytes(&row.word)
        + word_bytes(&row.corrected_from)
        + strings_bytes(&row.sentence_words)
}

impl NineKeySession {
    pub(crate) fn invalidate_glide_undo(&mut self) {
        self.glide_undo = None;
    }

    /// 只移交本次连续纯滑行已经生成的页；查词、切换会话或内存压力会使它失效。
    pub(super) fn take_glide_undo_page(&mut self) -> Vec<GlideUndoPage> {
        let Some(mut pages) = self.glide_undo.take() else {
            return Vec::new();
        };
        let stroke_bytes = self.active_glide_stroke.as_ref().map_or(0, |stroke| {
            stroke.top_word.capacity() + stroke.top_reading.capacity()
        });
        let bytes = size_of::<GlideUndoPage>()
            + self.digits.capacity()
            + self.splits.capacity() * size_of::<usize>()
            + self.reading.capacity()
            + strings_bytes(&self.spellings)
            + self.candidates.capacity() * size_of::<WordItem>()
            + self.candidates.iter().map(candidate_bytes).sum::<usize>()
            + self.contests.capacity() * size_of::<u8>()
            + strings_bytes(&self.sentence_seeds)
            + self.glide_alt_base_digits.capacity()
            + pairs_bytes(&self.glide_alt_spellings)
            + pairs_bytes(&self.glide_prefix_alts)
            + stroke_bytes;
        if bytes > PAGE_BYTES || pages.len() >= MAX_UNDO_PAGES || self.candidates.is_empty() {
            // 不能跨过不完整的历史页弹回更早的一笔。
            return Vec::new();
        }
        if pages.capacity() == 0 {
            pages.reserve_exact(MAX_UNDO_PAGES);
        }
        let stroke_summary = self.active_glide_stroke.take().map(|mut stroke| {
            // 保留「当前词来自滑行」与拒绝记录所需的摘要，不保留旧触点或重做坐标训练。
            stroke.sample_points = Vec::new();
            stroke
        });
        pages.push(GlideUndoPage {
            digits: take(&mut self.digits),
            splits: take(&mut self.splits),
            reading: take(&mut self.reading),
            spellings: take(&mut self.spellings),
            candidates: take(&mut self.candidates),
            contests: take(&mut self.contests),
            sentence_seeds: take(&mut self.sentence_seeds),
            completions_discounted: self.completions_discounted,
            alt_offset: self.glide_alt_offset,
            alt_base_digits: take(&mut self.glide_alt_base_digits),
            alt_spellings: take(&mut self.glide_alt_spellings),
            prefix_alts: take(&mut self.glide_prefix_alts),
            stroke_summary,
        });
        pages
    }

    pub(super) fn restore_glide_undo_page(&mut self) {
        let Some(page) = self.glide_undo.as_mut().and_then(Vec::pop) else {
            return;
        };
        self.digits = page.digits;
        self.splits = page.splits;
        self.reading = page.reading;
        self.spellings = page.spellings;
        self.candidates = page.candidates;
        self.contests = page.contests;
        self.sentence_seeds = page.sentence_seeds;
        self.completions_discounted = page.completions_discounted;
        self.glide_alt_offset = page.alt_offset;
        self.glide_alt_base_digits = page.alt_base_digits;
        self.glide_alt_spellings = page.alt_spellings;
        self.glide_prefix_alts = page.prefix_alts;
        self.active_glide_stroke = page.stroke_summary;
        self.caret = None;
    }
}

#[cfg(test)]
mod tests;
