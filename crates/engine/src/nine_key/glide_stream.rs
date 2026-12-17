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
    stroke_fp: u64,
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
        if self.context_fp != context_fp
            || points.len() < self.points_len
            || points.len() - self.points_len > 2
        {
            return None;
        }
        if keyboard_fp(keyboard) != self.keyboard_fp {
            return None;
        }
        let kw = keyboard.key_width.max(1.0);
        let kh = keyboard.key_height.max(1.0);
        let first = points[0];
        let drift = ((first.x - self.start_xy.0) / kw).hypot((first.y - self.start_xy.1) / kh);
        if !drift.is_finite() || drift > 0.04 {
            return None;
        }
        // 追加一两个点时，原末点和每个新增点都须停在同一键附近，不能跨出去又折返。
        let tail = &points[self.points_len - 1..];
        if !tail
            .iter()
            .all(|p| ((p.x - self.end_xy.0) / kw).hypot((p.y - self.end_xy.1) / kh) <= 0.10)
        {
            return None;
        }
        let mut previous = tail[0].time_ms;
        for point in &tail[1..] {
            match (previous, point.time_ms) {
                (None, None) => {}
                (Some(prev), Some(now))
                    if now >= prev && now - tail[0].time_ms? < super::glide::SLOW_WINDOW_MS => {}
                _ => return None,
            }
            previous = point.time_ms;
        }
        if stroke_fp(&points[..self.points_len]) != self.stroke_fp {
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
        let [first, .., last] = points else {
            self.clear();
            return;
        };
        self.keyboard_fp = keyboard_fp(keyboard);
        self.context_fp = context_fp;
        self.start_xy = (first.x, first.y);
        self.end_xy = (last.x, last.y);
        self.points_len = points.len();
        self.stroke_fp = stroke_fp(points);
        // 拖动中频繁替换预览，沿用读音、候选列表和各候选字符串已有的容量。
        if let Some((reading, words)) = &mut self.result {
            reading.clone_from(&result.0);
            words.clone_from(&result.1);
        } else {
            self.result = Some(result.clone());
        }
    }
}

/// 首尾坐标由抖动阈值单独判断。中段走向和各点的时间都会影响转角、停顿与速度评分。
fn stroke_fp(points: &[GlidePoint]) -> u64 {
    let mut hasher = DefaultHasher::new();
    points[0].time_ms.hash(&mut hasher);
    for point in &points[1..points.len() - 1] {
        point.x.to_bits().hash(&mut hasher);
        point.y.to_bits().hash(&mut hasher);
        point.time_ms.hash(&mut hasher);
    }
    points[points.len() - 1].time_ms.hash(&mut hasher);
    hasher.finish()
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
    rejected_readings: &[String],
) -> u64 {
    let mut hasher = DefaultHasher::new();
    digits.hash(&mut hasher);
    rescoring_context.hash(&mut hasher);
    bilingual.hash(&mut hasher);
    english_only.hash(&mut hasher);
    rejected_words.hash(&mut hasher);
    rejected_readings.hash(&mut hasher);
    hasher.finish()
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::nine_key::glide::tests::{nine_key_keyboard, stroke_digits, test_session};

    #[test]
    fn preview_distinguishes_same_endpoints_after_cancelled_drag() {
        let mut harness = test_session(
            "CREATE TABLE tbl_2_d(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_2_d VALUES('di''yi','dy','第一',2500000),\
             ('da''shi','ds','大师',2000000);",
        );
        let kb = nine_key_keyboard();
        let first = stroke_digits(&kb, "3494");
        let second = stroke_digits(&kb, "3274");
        let s = &mut harness.session;
        let a = s.preview_glide(&kb, &first).unwrap();
        let b = s.preview_glide(&kb, &second).unwrap();
        s.glide_preview_cache.clear();
        let fresh = s.preview_glide(&kb, &second).unwrap();
        assert_eq!(a.1[0], "第一");
        assert_eq!(fresh.1[0], "大师");
        assert_eq!(b, fresh);
    }

    #[test]
    fn changing_locked_spelling_refreshes_preview_with_identical_digits() {
        let mut harness = test_session(
            "CREATE TABLE tbl_1_n(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_1_n VALUES('ni','n','你',80000);\
             CREATE TABLE tbl_1_m(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_1_m VALUES('mi','m','米',70000);\
             CREATE TABLE tbl_1_f(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_1_f VALUES('fan','f','饭',90000);\
             CREATE TABLE tbl_2_n(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_2_n VALUES('ni''fan','nf','逆反',500000);\
             CREATE TABLE tbl_2_m(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_2_m VALUES('mi''fan','mf','米饭',500000);",
        );
        let kb = nine_key_keyboard();
        let points = stroke_digits(&kb, "326");
        let s = &mut harness.session;
        for d in b"64" {
            assert!(s.character(*d).handled);
        }
        for (spelling, expected) in [
            ("ni", "逆反"),
            ("mi", "米饭"),
            ("ni", "逆反"),
            ("mi", "米饭"),
        ] {
            let pos = s
                .snapshot()
                .nine_key_spellings
                .iter()
                .position(|v| v == spelling)
                .unwrap();
            assert!(s.choose_spelling(pos).handled);
            assert_eq!(s.snapshot().editing_text, "64");
            let preview = s.preview_glide(&kb, &points).unwrap();
            assert_eq!(preview.1.first().map(String::as_str), Some(expected));
        }

        // 光标移入数字串时单独预览本笔，回到末尾后恢复续滑。
        use crate::types::Command;
        assert!(s.command(Command::MoveLeft).handled);
        let standalone = s.preview_glide(&kb, &points).unwrap();
        assert_eq!(standalone.1.first().map(String::as_str), Some("饭"));
        assert!(s.command(Command::MoveEnd).handled);
        let restored = s.preview_glide(&kb, &points).unwrap();
        assert_eq!(restored.1.first().map(String::as_str), Some("米饭"));
        assert!(s.glide(&kb, &points).handled);
        assert_eq!(s.snapshot().candidates[0].word.as_str(), "米饭");
    }

    #[test]
    fn rejected_segment_reading_changes_preview_context() {
        let clean = context_fingerprint("", "", false, false, &[], &[]);
        let rejected = context_fingerprint("", "", false, false, &[], &["di'yi".to_owned()]);
        assert_ne!(clean, rejected);
    }

    #[test]
    fn replacing_preview_reuses_reading_and_candidate_buffers() {
        let kb = nine_key_keyboard();
        let first = stroke_digits(&kb, "3494");
        let next = stroke_digits(&kb, "3274");
        let updated = (
            "di'yi".to_owned(),
            vec!["第一".to_owned(), "敌意".to_owned()],
        );
        let initial = (
            "da'shi".to_owned(),
            vec!["大师".to_owned(), "大事".to_owned()],
        );
        let mut cache = NineKeyPreviewCache::default();
        cache.store(&kb, &next, 1, &initial);
        let (_, allocations) = crate::ime::personal_rerank::allocations::count(|| {
            cache.store(&kb, &first, 1, &updated);
        });
        assert_eq!(allocations, 0);
        assert_eq!(cache.lookup(&kb, &first, 1), Some(updated));
        assert!(cache.lookup(&kb, &next, 1).is_none());
    }

    #[test]
    fn hover_reuses_preview_but_changed_timing_or_excursion_does_not() {
        let kb = nine_key_keyboard();
        let mut points = stroke_digits(&kb, "3494");
        let mut cache = NineKeyPreviewCache::default();
        let result = ("di'yi".to_owned(), vec!["第一".to_owned()]);
        cache.store(&kb, &points, 1, &result);
        let mut changed = points.clone();
        changed[8].time_ms = None;
        assert!(cache.lookup(&kb, &changed, 1).is_none());
        let mut end = *points.last().unwrap();
        end.x += 1.0;
        end.time_ms = end.time_ms.map(|t| t + 10);
        points.push(end);
        assert_eq!(cache.lookup(&kb, &points, 1), Some(result));
        let mut paused = points.clone();
        paused.last_mut().unwrap().time_ms = Some(800);
        assert!(cache.lookup(&kb, &paused, 1).is_none());
        assert!(cache.lookup(&kb, &points[..points.len() - 2], 1).is_none());
        points.push(end);
        let middle = points.len() - 2;
        points[middle].x += kb.key_width;
        assert!(cache.lookup(&kb, &points, 1).is_none());
    }
}
