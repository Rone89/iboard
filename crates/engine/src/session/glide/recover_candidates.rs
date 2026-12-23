use std::collections::HashMap;

use super::*;

/// 尾段恢复只在裁剪后的前缀上查询有界词典短名单，不触发完整解码。
const TAIL_RECOVERY_HYPOTHESES: usize = 16;
/// 尾段恢复候选与最佳几何命中的最大代价差，超出视为不可信。
const TAIL_RECOVERY_COST_MARGIN: f32 = 4.0;

impl InputSession {
    pub(super) fn recover_glide_tail_candidates(
        &mut self,
        calibrated: &GlideKeyboard,
        keyboard: &GlideKeyboard,
        points: &[GlidePoint],
        extra_context: Option<&str>,
        prefix_syllables: Option<&str>,
    ) -> Option<(usize, Vec<GlideHypothesis>, HashMap<String, f32>)> {
        let (end, start_key, break_key) = super::tail_recovery::recovery_cut(keyboard, points)?;
        let prefix_points = &points[..end];
        let matcher = GlideMatcher::new(calibrated, prefix_points)?;
        let bin = self.glide_lexicon_bin();
        let bin_ref = bin.as_deref().filter(|b| b.quanpin_entry_count() > 0)?;
        let hits =
            matcher.score_binary_lexicon(bin_ref, TAIL_RECOVERY_HYPOTHESES, GlideDecodeMode::Final);
        let best_cost = hits.iter().map(|h| h.cost).fold(f32::INFINITY, f32::min);
        let filtered: Vec<GlideHypothesis> = hits
            .into_iter()
            .filter(|h| {
                let letters = h.letters.as_bytes();
                let multi_syllable = quanpin_syllable_keys(&h.letters, 1)
                    .iter()
                    .any(|key| key.contains('\''));
                letters.len() >= 4
                    && letters.first() == Some(&start_key)
                    && letters.last() == Some(&break_key)
                    && multi_syllable
                    && h.cost.is_finite()
                    && h.cost <= best_cost + TAIL_RECOVERY_COST_MARGIN
            })
            .collect();
        if filtered.is_empty() {
            return None;
        }
        let geom_costs: HashMap<String, f32> = filtered
            .iter()
            .map(|h| (h.letters.clone(), h.cost))
            .collect();
        let has_context =
            !self.engine.rescoring_context().trim().is_empty() || extra_context.is_some();
        let fuzzy = self.engine.fuzzy_pinyin_options();
        let engine = &self.engine;
        let calibrator = &self.glide_calibrator;
        let bonus_fn = |key: &str| {
            let bonus = calibrator.word_bonus(key);
            if has_context {
                (bonus * 0.30).min(0.45)
            } else {
                bonus
            }
        };
        let opts = GlideRankOptions {
            prefix_syllables,
            fuzzy,
            word_bonus: Some(&bonus_fn),
            source: GlideRankSource::Geometric,
            lm_scale: calibrator.adaptive_lm_scale_for_posture(keyboard.resolved_posture()),
            max_splits: 0,
            collinear_fast_pass_onsets: Some(&|syls| matcher.collinear_fast_pass_onset_count(syls)),
        };
        let ranked = rank_by_dictionary_with_options(filtered, &opts, |keys| {
            engine.quanpin_best_weights_with_context(keys, extra_context)
        });
        if ranked.is_empty() {
            return None;
        }
        Some((end, ranked, geom_costs))
    }
}
