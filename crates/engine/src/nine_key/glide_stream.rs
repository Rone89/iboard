//! 九键滑行拖动实时预览的轻量单槽停顿缓存，消除手指末键悬停与微小抖动时的重复解码开销。

use std::collections::hash_map::DefaultHasher;
use std::hash::{Hash, Hasher};

use crate::pinyin::glide::{GlideKeyboard, GlidePoint};

#[derive(Debug, Default, Clone)]
pub(super) struct NineKeyPreviewCache {
    keyboard_fp: u64,
    context_fp: u64,
    start_xy: (f32, f32),
    end_xy: (f32, f32),
    points_len: usize,
    result: Option<(String, Vec<String>)>,
}

impl NineKeyPreviewCache {
    pub(super) fn clear(&mut self) {
        self.keyboard_fp = 0;
        self.points_len = 0;
        self.result = None;
    }

    pub(super) fn lookup(
        &self,
        keyboard: &GlideKeyboard,
        points: &[GlidePoint],
        context_fp: u64,
    ) -> Option<(String, Vec<String>)> {
        let cached = self.result.as_ref()?;
        if points.len() < 2
            || self.context_fp != context_fp
            || points.len().abs_diff(self.points_len) > 2
        {
            return None;
        }
        if keyboard_fp(keyboard) != self.keyboard_fp {
            return None;
        }
        let kw = keyboard.key_width.max(1.0);
        let kh = keyboard.key_height.max(1.0);
        let first = points[0];
        let last = *points.last()?;
        if ((first.x - self.start_xy.0) / kw).hypot((first.y - self.start_xy.1) / kh) > 0.04 {
            return None;
        }
        if ((last.x - self.end_xy.0) / kw).hypot((last.y - self.end_xy.1) / kh) > 0.10 {
            return None;
        }
        Some(cached.clone())
    }

    pub(super) fn store(
        &mut self,
        keyboard: &GlideKeyboard,
        points: &[GlidePoint],
        context_fp: u64,
        result: &(String, Vec<String>),
    ) {
        let (Some(&first), Some(&last)) = (points.first(), points.last()) else {
            return;
        };
        self.keyboard_fp = keyboard_fp(keyboard);
        self.context_fp = context_fp;
        self.start_xy = (first.x, first.y);
        self.end_xy = (last.x, last.y);
        self.points_len = points.len();
        self.result = Some(result.clone());
    }
}

fn keyboard_fp(keyboard: &GlideKeyboard) -> u64 {
    let mut hasher = DefaultHasher::new();
    keyboard.key_width.to_bits().hash(&mut hasher);
    keyboard.key_height.to_bits().hash(&mut hasher);
    keyboard.resolved_posture().hash(&mut hasher);
    for idx in [0usize, 3, 6, 9, 12, 15, 19, 22] {
        let (x, y) = keyboard.centers[idx];
        x.to_bits().hash(&mut hasher);
        y.to_bits().hash(&mut hasher);
    }
    hasher.finish()
}

pub(super) fn context_fingerprint(
    digits: &str,
    rescoring_context: &str,
    bilingual: bool,
    english_only: bool,
    rejected_words: &[String],
) -> u64 {
    let mut hasher = DefaultHasher::new();
    digits.hash(&mut hasher);
    rescoring_context.hash(&mut hasher);
    bilingual.hash(&mut hasher);
    english_only.hash(&mut hasher);
    rejected_words.hash(&mut hasher);
    hasher.finish()
}
