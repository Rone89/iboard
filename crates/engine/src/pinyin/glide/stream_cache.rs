//! 26 键滑行拖动实时预览的轻量流式前缀/停顿缓存。
//!
//! 真实手指滑行过程中，每 55ms 节拍上报一次实时预览；当手指在末键短暂停顿、微抖或几乎未推进
//! （相同前缀，追加的采样均在末点 0.12 键以内且未超过短停留窗口）时直接命中缓存（< 0.02ms），显著降低拖动 CPU 占用，
//! 同时在键盘布局、模式、前文上下文或轨迹起点变化时立即失效，保证预览与当前笔画严格同步。

use std::collections::hash_map::DefaultHasher;
use std::hash::{Hash, Hasher};

use super::{GlideKeyboard, GlidePoint};
use crate::types::SchemeType;

/// S2.3 增量几何前缀快照（仅存上一轮预览的几何状态与已懒算连线前缀，绝不含用户输入文本或候选）。
#[derive(Debug, Clone)]
pub(crate) struct IncrementalDecoderState {
    pub(crate) keyboard_fp: u64,
    pub(crate) weight_bits: u32,
    pub(crate) start_limit_bits: u32,
    pub(crate) shift_bits: (u32, u32),
    pub(crate) iso_bits: (u32, u32),
    pub(crate) samples: Vec<super::Sample>,
    pub(crate) align: [Option<Vec<f32>>; 26],
    pub(crate) line_prefixes: Vec<(u8, u8, Vec<f32>)>,
}

/// 预览缓存命中、失配及增量前缀复用统计。
#[derive(Debug, Default, Clone, Copy, PartialEq, Eq)]
pub(crate) struct PreviewCacheStats {
    pub hits: usize,
    pub misses: usize,
    pub incremental_prefix_reuses: usize,
    pub incremental_full_fallbacks: usize,
}

/// 26 键实时预览单槽流式缓存（每个会话仅保留最近一笔预览结果，内存占用 < 2 KB）。
#[derive(Debug, Default, Clone)]
pub(crate) struct GlidePreviewCache {
    keyboard_fp: u64,
    scheme: Option<SchemeType>,
    dedicated_english: bool,
    context_fp: u64,
    start_xy: (f32, f32),
    end_xy: (f32, f32),
    points_len: usize,
    stroke_fp: u64,
    result: Option<(String, Vec<String>)>,
    incremental: Option<IncrementalDecoderState>,
    stats: PreviewCacheStats,
}

impl GlidePreviewCache {
    /// 读取预览缓存统计计数。
    pub(crate) fn stats(&self) -> PreviewCacheStats {
        self.stats
    }

    pub(crate) fn note_hit(&mut self) {
        self.stats.hits += 1;
    }

    pub(crate) fn note_miss(&mut self) {
        self.stats.misses += 1;
    }

    pub(crate) fn incremental(&self) -> Option<&IncrementalDecoderState> {
        self.incremental.as_ref()
    }

    pub(crate) fn store_incremental(&mut self, state: IncrementalDecoderState, reused: bool) {
        if reused {
            self.stats.incremental_prefix_reuses += 1;
        } else {
            self.stats.incremental_full_fallbacks += 1;
        }
        self.incremental = Some(state);
    }

    /// 清空缓存（选词、取消、切布局或内存紧缩时调用）。
    pub(crate) fn clear(&mut self) {
        self.keyboard_fp = 0;
        self.scheme = None;
        self.points_len = 0;
        self.result = None;
        self.incremental = None;
    }

    /// 若本次实时预览与最近一次预览处于同一笔画且手指末点位移处于微抖阈值内，直接返回缓存结果。
    pub(crate) fn lookup(
        &self,
        keyboard: &GlideKeyboard,
        points: &[GlidePoint],
        scheme: SchemeType,
        dedicated_english: bool,
        context_fp: u64,
    ) -> Option<(String, Vec<String>)> {
        let cached = self.result.as_ref()?;
        if points.len() < 2
            || self.scheme != Some(scheme)
            || self.dedicated_english != dedicated_english
            || self.context_fp != context_fp
        {
            return None;
        }
        let kb_fp = keyboard_fingerprint(keyboard);
        if kb_fp != self.keyboard_fp {
            return None;
        }
        if self.points_len < 2 || points.len() < self.points_len {
            return None;
        }
        let kw = keyboard.key_width.max(1.0);
        let kh = keyboard.key_height.max(1.0);
        let first = points[0];
        let start_dx = (first.x - self.start_xy.0) / kw;
        let start_dy = (first.y - self.start_xy.1) / kh;
        let drift = start_dx.hypot(start_dy);
        if !drift.is_finite() || drift > 0.04 {
            return None;
        }
        // 采样减少、切角变化和回环都必须重算。高采样率下用实际时长约束停顿，
        // 不把同一段悬停因为多收到几帧触摸就当作新笔画。
        let tail = &points[self.points_len - 1..];
        if tail.len() > 3 && tail[0].time_ms.is_none() {
            return None;
        }
        let mut previous = tail[0].time_ms;
        for point in tail {
            let dx = (point.x - self.end_xy.0) / kw;
            let dy = (point.y - self.end_xy.1) / kh;
            let distance = dx.hypot(dy);
            if !distance.is_finite() || distance > 0.12 {
                return None;
            }
            match (previous, point.time_ms) {
                (None, None) => {}
                (Some(prev), Some(now))
                    if now >= prev && now - tail[0].time_ms? <= super::SLOW_WINDOW_MS => {}
                _ => return None,
            }
            previous = point.time_ms;
        }
        if stroke_fingerprint(&points[..self.points_len]) != self.stroke_fp {
            return None;
        }
        Some(cached.clone())
    }

    /// 写入本次预览结果。
    pub(crate) fn store(
        &mut self,
        keyboard: &GlideKeyboard,
        points: &[GlidePoint],
        scheme: SchemeType,
        dedicated_english: bool,
        context_fp: u64,
        result: &(String, Vec<String>),
    ) {
        if points.len() < 2 {
            self.clear();
            return;
        }
        let first = points[0];
        let last = points[points.len() - 1];
        self.stroke_fp = stroke_fingerprint(points);
        self.keyboard_fp = keyboard_fingerprint(keyboard);
        self.scheme = Some(scheme);
        self.dedicated_english = dedicated_english;
        self.context_fp = context_fp;
        self.start_xy = (first.x, first.y);
        self.end_xy = (last.x, last.y);
        self.points_len = points.len();
        if let Some((reading, words)) = &mut self.result {
            reading.clone_from(&result.0);
            words.clone_from(&result.1);
        } else {
            self.result = Some(result.clone());
        }
    }
}

// 首尾坐标单独按键宽和键高检查，内部轨迹及所有时间戳必须一致。
fn stroke_fingerprint(points: &[GlidePoint]) -> u64 {
    let mut hasher = DefaultHasher::new();
    points[0].time_ms.hash(&mut hasher);
    for p in &points[1..points.len() - 1] {
        p.x.to_bits().hash(&mut hasher);
        p.y.to_bits().hash(&mut hasher);
        p.time_ms.hash(&mut hasher);
    }
    points[points.len() - 1].time_ms.hash(&mut hasher);
    hasher.finish()
}

pub(crate) fn keyboard_fingerprint(keyboard: &GlideKeyboard) -> u64 {
    let mut hasher = DefaultHasher::new();
    keyboard.key_width.to_bits().hash(&mut hasher);
    keyboard.key_height.to_bits().hash(&mut hasher);
    keyboard.landscape.hash(&mut hasher);
    keyboard.posture.hash(&mut hasher);
    keyboard
        .semicolon
        .map(|(x, y)| (x.to_bits(), y.to_bits()))
        .hash(&mut hasher);
    for &(x, y) in &keyboard.centers {
        x.to_bits().hash(&mut hasher);
        y.to_bits().hash(&mut hasher);
    }
    hasher.finish()
}

pub(crate) fn preview_context_fingerprint(
    rescoring_context: &str,
    extra_context: Option<&str>,
    prefix_syllables: Option<&str>,
    fuzzy_rules: u32,
    rejected: &[String],
) -> u64 {
    let mut hasher = DefaultHasher::new();
    rescoring_context.hash(&mut hasher);
    extra_context.hash(&mut hasher);
    prefix_syllables.hash(&mut hasher);
    fuzzy_rules.hash(&mut hasher);
    rejected.hash(&mut hasher);
    hasher.finish()
}

#[cfg(test)]
mod tests {
    use super::*;

    fn sample_keyboard() -> GlideKeyboard {
        let mut centers = [(0.0f32, 0.0f32); 26];
        for (i, slot) in centers.iter_mut().enumerate() {
            *slot = ((i % 10) as f32 * 40.0 + 20.0, (i / 10) as f32 * 50.0 + 25.0);
        }
        GlideKeyboard {
            centers,
            key_width: 40.0,
            key_height: 50.0,
            semicolon: None,
            landscape: false,
            posture: crate::GlidePosture::Portrait,
        }
    }

    #[test]
    fn stationary_preview_hits_cache_and_movement_invalidates() {
        let kb = sample_keyboard();
        let mut cache = GlidePreviewCache::default();
        let pts = vec![
            GlidePoint {
                x: 20.0,
                y: 25.0,
                time_ms: Some(0),
            },
            GlidePoint {
                x: 120.0,
                y: 75.0,
                time_ms: Some(80),
            },
        ];
        let ans = ("nihao".to_owned(), vec!["你好".to_owned()]);
        cache.store(&kb, &pts, SchemeType::Quanpin, false, 42, &ans);

        // 末点微小抖动（2px = 0.05 键）应直接命中缓存。
        let jitter = vec![
            GlidePoint {
                x: 20.5,
                y: 25.0,
                time_ms: Some(0),
            },
            GlidePoint {
                x: 120.0,
                y: 75.0,
                time_ms: Some(80),
            },
            GlidePoint {
                x: 122.0,
                y: 76.0,
                time_ms: Some(135),
            },
        ];
        assert_eq!(
            cache.lookup(&kb, &jitter, SchemeType::Quanpin, false, 42),
            Some(ans.clone())
        );

        // 手指继续明显推进（20px = 0.50 键）必须重新解码。
        let moved = vec![
            GlidePoint {
                x: 20.0,
                y: 25.0,
                time_ms: Some(0),
            },
            GlidePoint {
                x: 120.0,
                y: 75.0,
                time_ms: Some(80),
            },
            GlidePoint {
                x: 140.0,
                y: 75.0,
                time_ms: Some(135),
            },
        ];
        assert!(cache
            .lookup(&kb, &moved, SchemeType::Quanpin, false, 42)
            .is_none());

        // 上下文变化必须失效。
        assert!(cache
            .lookup(&kb, &jitter, SchemeType::Quanpin, false, 99)
            .is_none());
    }

    #[test]
    fn preview_reuses_high_rate_hover_only_on_the_original_path() {
        let kb = sample_keyboard();
        let mut cache = GlidePreviewCache::default();
        let point = |x, time| GlidePoint {
            x,
            y: 25.0,
            time_ms: Some(time),
        };
        let mut pts = vec![point(20.0, 0), point(70.0, 40), point(120.0, 80)];
        cache.store(
            &kb,
            &pts,
            SchemeType::Quanpin,
            false,
            42,
            &("ni".into(), vec!["你".into()]),
        );
        let hit = |kb, pts: &[GlidePoint]| {
            cache
                .lookup(kb, pts, SchemeType::Quanpin, false, 42)
                .is_some()
        };
        assert!(!hit(&kb, &pts[..2]));
        pts.extend((1..=6).map(|n| point(121.0, 80 + 8 * n)));
        assert!(hit(&kb, &pts));
        for (i, changed) in [
            (1, point(30.0, 40)),
            (1, point(70.0, 22)),
            (4, point(180.0, 96)),
            (5, point(121.0, 83)),
            (8, point(121.0, 210)),
        ] {
            let old = std::mem::replace(&mut pts[i], changed);
            assert!(!hit(&kb, &pts));
            pts[i] = old;
        }
        let mut changed = kb.clone();
        changed.semicolon = Some((20.0, 120.0));
        assert!(!hit(&changed, &pts));
        let context = |word: &str| preview_context_fingerprint("", None, None, 0, &[word.into()]);
        assert_ne!(context("ni"), context("na"));
    }

    #[test]
    fn cache_respects_retrace_time_reversal_semicolon_rejected_scheme_and_clear() {
        let kb = sample_keyboard();
        let mut cache = GlidePreviewCache::default();
        let pts = vec![
            GlidePoint { x: 20.0, y: 25.0, time_ms: Some(0) },
            GlidePoint { x: 70.0, y: 25.0, time_ms: Some(40) },
            GlidePoint { x: 120.0, y: 25.0, time_ms: Some(80) },
        ];
        let ans = ("ni".to_owned(), vec!["你".to_owned()]);
        let ctx_a = preview_context_fingerprint("", None, None, 0, &["na".into()]);
        let ctx_b = preview_context_fingerprint("", None, None, 0, &["nu".into()]);
        cache.store(&kb, &pts, SchemeType::Quanpin, false, ctx_a, &ans);

        // 1. 沿原路折返（回到起点附近）必须失效
        let mut retrace = pts.clone();
        retrace.push(GlidePoint { x: 22.0, y: 25.0, time_ms: Some(110) });
        assert!(cache.lookup(&kb, &retrace, SchemeType::Quanpin, false, ctx_a).is_none());

        // 2. 时间倒退（time_ms < prev）必须失效
        let mut reversed = pts.clone();
        reversed.push(GlidePoint { x: 121.0, y: 25.0, time_ms: Some(70) });
        assert!(cache.lookup(&kb, &reversed, SchemeType::Quanpin, false, ctx_a).is_none());

        // 3. 分号位置变化必须失效
        let mut semi_kb = kb.clone();
        semi_kb.semicolon = Some((360.0, 75.0));
        assert!(cache.lookup(&semi_kb, &pts, SchemeType::Shuangpin, false, ctx_a).is_none());

        // 4. 拒绝读音等长替换（"na" -> "nu"）必须失效
        assert!(cache.lookup(&kb, &pts, SchemeType::Quanpin, false, ctx_b).is_none());

        // 5. 切换输入方案或纯英文模式必须失效
        assert!(cache.lookup(&kb, &pts, SchemeType::Shuangpin, false, ctx_a).is_none());
        assert!(cache.lookup(&kb, &pts, SchemeType::Quanpin, true, ctx_a).is_none());

        // 6. `clear()` 后必须彻底失效
        assert!(cache.lookup(&kb, &pts, SchemeType::Quanpin, false, ctx_a).is_some());
        cache.clear();
        assert!(cache.lookup(&kb, &pts, SchemeType::Quanpin, false, ctx_a).is_none());
    }
}
