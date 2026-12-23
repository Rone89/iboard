//! 组字会话里的滑行输入：解码出的字母像打出来的一样，一次编辑写进组字。

mod composition;
mod contractions;
mod lattice;
mod ranking;
mod recover_candidates;
mod rerank;
mod segments;
mod tail_recovery;
mod user_words;

use std::sync::Arc;

pub(super) use segments::{
    GlideSegment, GlideStrokeLattice, GlideStrokeNode, ReconcileOutcome, MAX_LATTICE_ALTERNATIVES,
    MAX_LATTICE_SEGMENTS, MAX_LATTICE_STROKES,
};
pub(super) use user_words::UserGlideLexiconCache;

use super::input::InputSession;
use crate::pinyin::glide::{
    canonical_matches_spelling_fuzzy, quanpin_syllable_keys,
    rank_by_dictionary_with_options, rank_shuangpin_by_dictionary_with_prefix, GlideDecodeMode,
    GlideHypothesis, GlideKeyboard, GlideLexiconBin, GlideMatcher, GlidePoint, GlideRankOptions,
    GlideRankSource, ShuangpinGlideMatcher, MAX_GLIDE_LETTERS,
};
use crate::pinyin::syllables::canonical_lattice_syllable;
use crate::types::{
    CandidateSource, FuzzyPinyinOptions, KeyResult, LocalInputMode, SchemeType, WordItem,
};

const MAX_REJECTED_READINGS: usize = 8;
/// 被用户刚退格或取消的滑行读音/组合在紧随重滑时施加的温和惩罚（可被清晰重滑覆盖，但在相近歧义对上稳定翻盘）。
const REJECTED_READING_PENALTY: f32 = 2.2;
/// 跨笔回溯维持原前一笔读音的惯性优惠，确保仅当替代跨笔整词具备显著优势时才改写前一笔。
const BACKTRACK_KEEP_INERTIA: f32 = 0.45;

/// 正式抬手解码交给词典排序的几何候选串数；宽候选池保证共线键与多音节长词在词典重排前不被短串挤出。
const GLIDE_HYPOTHESES: usize = 48;
/// 拖动实时预览（55ms 节流）的几何候选串数，与 `GlideDecodeMode::Preview` 协同减半预览算力。
const PREVIEW_GLIDE_HYPOTHESES: usize = 20;

/// 将单笔全拼或双拼读音投影为规范的 `'` 分隔全拼词典键（至多 `limit` 种切法）。
fn stroke_to_quanpin_keys(
    scheme: SchemeType,
    profile: &'static crate::shuangpin::ShuangpinProfile,
    spelling: &str,
    limit: usize,
) -> Vec<String> {
    if scheme == SchemeType::Shuangpin {
        let seg = crate::shuangpin::query::segment_input(spelling, profile);
        let qp = crate::shuangpin::query::to_quanpin_segmentation(&seg, profile);
        if qp.is_empty() {
            Vec::new()
        } else {
            vec![qp]
        }
    } else {
        quanpin_syllable_keys(spelling, limit)
    }
}

/// 过滤并去重宿主（如 GlideBeam）预先解出的外部拼音读音假设，并将外部真实分数映射为与内置几何代价同尺度的相对差值。
/// 返回 `(读音与相对代价列表, 是否携带对齐的外部真实分数)`；未传分数或长度不齐时回退历史 `index * 1.2` 间隔并返回 `false`。
fn sanitize_external_readings_with_scores(
    readings: &[String],
    scores: &[f32],
) -> (Vec<(String, f32)>, bool) {
    let mut cleaned: Vec<(String, Option<f32>)> = Vec::new();
    let has_aligned_scores = scores.len() == readings.len()
        && scores.len() >= 2
        && scores.iter().all(|s| s.is_finite());
    for (index, reading) in readings.iter().take(GLIDE_HYPOTHESES).enumerate() {
        if reading.is_empty()
            || reading.len() > MAX_GLIDE_LETTERS
            || !reading.bytes().all(|b| b.is_ascii_lowercase())
        {
            continue;
        }
        if !cleaned.iter().any(|(existing, _)| existing == reading) {
            let score = has_aligned_scores.then(|| scores[index]);
            cleaned.push((reading.clone(), score));
        }
    }
    if cleaned.is_empty() {
        return (Vec::new(), false);
    }
    if !has_aligned_scores || cleaned.len() < 2 {
        let fallback = cleaned
            .into_iter()
            .enumerate()
            .map(|(index, (reading, _))| (reading, index as f32 * 1.2))
            .collect();
        return (fallback, false);
    }
    let first_score = cleaned[0].1.unwrap_or(0.0);
    let last_score = cleaned[cleaned.len() - 1].1.unwrap_or(first_score);
    let higher_is_better = first_score >= last_score;
    let all_unit_prob = cleaned
        .iter()
        .filter_map(|(_, s)| *s)
        .all(|s| (0.0..=1.0).contains(&s));
    let mut raw_deltas = Vec::with_capacity(cleaned.len());
    for (_, score) in &cleaned {
        let s = score.unwrap_or(first_score);
        let delta = if higher_is_better {
            (first_score - s).max(0.0)
        } else {
            (s - first_score).max(0.0)
        };
        raw_deltas.push(delta);
    }
    let max_delta = raw_deltas.iter().copied().fold(0.0f32, f32::max);
    if max_delta <= 1e-5 {
        let flat = cleaned
            .into_iter()
            .enumerate()
            .map(|(index, (reading, _))| (reading, index as f32 * 0.25))
            .collect();
        return (flat, true);
    }
    let mapped = cleaned
        .into_iter()
        .enumerate()
        .map(|(index, (reading, score))| {
            let cost = if index == 0 {
                0.0
            } else if all_unit_prob && higher_is_better && max_delta <= 1.0 {
                let s = score.unwrap_or(0.0);
                if first_score > 1e-4 && s > 1e-4 {
                    ((first_score / s).ln() * 2.5).min(12.0)
                } else {
                    (raw_deltas[index] * 8.0).min(12.0)
                }
            } else {
                let scale = if max_delta > 20.0 {
                    12.0 / max_delta
                } else {
                    1.0
                };
                (raw_deltas[index] * scale).min(14.0)
            };
            (reading, cost)
        })
        .collect();
    (mapped, true)
}

/// 判断候选读音（`row.pinyin` 或 `row.canonical_pinyin`，可含 `'` 分隔符）是否与滑行拼写 `spelling`
/// 精确逐音节等价：兼容 `lue`/`lve`、`nue`/`nve`、`j/q/x/y+v` 等 ü 别名，绝不混淆 `lu`/`lv` 与 `nu`/`nv`，
/// 也不放行未读满的前缀或更长的补全词。
fn reading_matches_glide_spelling(reading: &str, spelling: &str) -> bool {
    if reading
        .bytes()
        .filter(|&letter| letter != b'\'')
        .eq(spelling.bytes().filter(|&letter| letter != b'\''))
    {
        return true;
    }
    let reading_len = reading.bytes().filter(|&letter| letter != b'\'').count();
    let spelling_len = spelling.bytes().filter(|&letter| letter != b'\'').count();
    if reading_len == 0 || reading_len != spelling_len {
        return false;
    }
    let mut rest = spelling;
    for syllable in reading.split('\'').filter(|s| !s.is_empty()) {
        rest = rest.trim_start_matches('\'');
        let seg_len = syllable.len();
        if rest.len() < seg_len || !rest.is_char_boundary(seg_len) {
            return false;
        }
        let piece = &rest[..seg_len];
        if piece.contains('\'') {
            return false;
        }
        if canonical_lattice_syllable(piece) != canonical_lattice_syllable(syllable) {
            return false;
        }
        rest = &rest[seg_len..];
    }
    rest.trim_start_matches('\'').is_empty()
}

/// 词典行的 `pinyin` 可以只是匹配前缀；整笔必须覆盖完整读音，不能替用户补出未滑过的字母。
/// 精确匹配同时兼容 `lue`/`lve`、`nue`/`nve` 等 ü 别名（避免滑行 `lue` 把词库里的规范 `lve` 词条全部滤掉）；
/// 开启模糊音时，允许 `canonical_pinyin` 与滑行拼写音节数一致且逐音节模糊等价（如 `zongguo` 完整匹配「中国」`zhong'guo`）。
fn complete_chinese_glide_candidate(
    row: &WordItem,
    spelling: &str,
    fuzzy: FuzzyPinyinOptions,
) -> bool {
    if row.word.is_ascii() {
        return false;
    }
    let exact = [&row.pinyin, &row.canonical_pinyin]
        .iter()
        .all(|reading| reading_matches_glide_spelling(reading, spelling));
    if exact {
        return true;
    }
    if fuzzy.rules == 0 {
        return false;
    }
    let pinyin_covers = reading_matches_glide_spelling(&row.pinyin, spelling);
    pinyin_covers && canonical_matches_spelling_fuzzy(&row.canonical_pinyin, spelling, fuzzy)
}

/// 双拼整笔完整覆盖判定：`row.pinyin` 须覆盖整串双拼码，且 `canonical_pinyin` 音节数恰好为双拼码长度的一半。
fn complete_shuangpin_glide_candidate(row: &WordItem, shuangpin_code: &str) -> bool {
    if row.word.is_ascii() {
        return false;
    }
    let code_len = shuangpin_code.bytes().filter(|&b| b != b'\'').count();
    if code_len < 2 || !code_len.is_multiple_of(2) {
        return false;
    }
    let pinyin_matches = row
        .pinyin
        .bytes()
        .filter(|&b| b != b'\'')
        .eq(shuangpin_code.bytes().filter(|&b| b != b'\''));
    let syllables_match = row.canonical_pinyin.split('\'').count() == code_len / 2;
    pinyin_matches && syllables_match
}

pub(super) fn complete_glide_candidate(
    scheme: SchemeType,
    row: &WordItem,
    spelling: &str,
    fuzzy: FuzzyPinyinOptions,
) -> bool {
    if scheme == SchemeType::Shuangpin {
        complete_shuangpin_glide_candidate(row, spelling)
    } else {
        complete_chinese_glide_candidate(row, spelling, fuzzy)
    }
}

/// 预览条展示的读音文本：直接使用最优读音（若无则返回首条）。
fn rows_reading_hint(best_letters: &str, _ranked: &[GlideHypothesis]) -> String {
    best_letters.to_owned()
}

impl InputSession {
    /// 提取当前活跃组字或最近刚上屏中文词的上下文：
    /// 1. 活跃组字时返回候选首位中文词 + 当前编辑拼音末尾 1–2 个有效全拼音节（用于跨笔整词桥接，如 `wo` + `men` → `wo'men`）；
    /// 2. 空组字（首笔滑行）时若同会话刚上屏了中文词，也提供其作为额外二元语境（与宿主同步的 `rescoring_context` 互补），让首笔即享语境重排。
    fn active_glide_context(&self) -> (Option<String>, Option<String>) {
        if !self.has_composition() {
            let recent_committed = self
                .chain
                .previous
                .as_ref()
                .filter(|prev| !prev.is_empty() && !prev.is_ascii())
                .cloned();
            return (recent_committed, None);
        }
        let extra_context = self
            .candidates()
            .first()
            .filter(|row| !row.word.is_empty() && !row.word.is_ascii())
            .map(|row| row.word.to_string());
        let quanpin_source = if self.scheme() == SchemeType::Shuangpin {
            let raw = self.raw_with_cases();
            let seg = crate::shuangpin::query::segment_input(raw, self.profile);
            crate::shuangpin::query::to_quanpin_segmentation(&seg, self.profile)
        } else {
            self.editing_text()
        };
        let parts: Vec<&str> = quanpin_source
            .split('\'')
            .filter(|part| {
                !part.is_empty() && part.bytes().all(|b| b.is_ascii_lowercase())
            })
            .collect();
        let prefix_syllables = if parts.is_empty() {
            None
        } else {
            let take_count = parts.len().min(2);
            Some(parts[parts.len() - take_count..].join("'"))
        };
        (extra_context, prefix_syllables)
    }

    /// 懒加载进程共享的零拷贝 `msime-glide.bin`（含 676 桶全拼/英文词表与 `421×421` 音节 Bigram 先验表）。
    fn glide_lexicon_bin(&mut self) -> Option<Arc<GlideLexiconBin>> {
        if let Some(cached) = &self.glide_bin {
            return cached.clone();
        }
        let resolved =
            GlideLexiconBin::resolve(&self.paths, self.helpcode_fallback_resources.as_deref());
        self.glide_bin = Some(resolved.clone());
        resolved
    }

    /// 只读返回当前会话的滑行引擎路径证明，不改变任何缓存或候选状态。
    pub(crate) fn glide_runtime_provenance(&mut self, nine_key: bool) -> String {
        let bin = self.glide_lexicon_bin();
        let sentence_scorer = self.engine.sentence_scorer().is_some();
        let neural_keyboard = self.engine.sentence_association_options().neural_keyboard;
        match bin {
            Some(bin) => format!(
                "backend=builtin_rust_engine nine_key={nine_key} glide_bin=mapped qp_entries={} en_entries={} bigram={} word_trie_nodes={} nine_key_index={} external_scorer={sentence_scorer} builtin_neural_keyboard={neural_keyboard}",
                bin.quanpin_entry_count(),
                bin.english_entry_count(),
                bin.has_bigram(),
                bin.word_trie_node_count(),
                bin.has_nine_key_index(),
            ),
            None => format!(
                "backend=builtin_rust_engine nine_key={nine_key} glide_bin=missing_fallback_sqlite external_scorer={sentence_scorer} builtin_neural_keyboard={neural_keyboard}"
            ),
        }
    }

    /// 导出当前姿态（竖屏或横屏）下 26 键学习到的归一化拇指偏移（键宽/键高单位），供外部滑行引擎（如 GlideBeam）共享校准。
    pub(crate) fn glide_calibration_offsets(&self, landscape: bool) -> Option<[(f32, f32); 26]> {
        self.glide_calibrator.effective_offsets_for_all(landscape)
    }

    /// 将被用户刚退格或取消的滑行读音/双笔组合记入短期拒绝列表（上限 8 条）。
    pub(super) fn push_rejected_reading(&mut self, reading: String) {
        if reading.is_empty() {
            return;
        }
        let list = self
            .rejected_glide_readings
            .get_or_insert_with(|| Box::new(Vec::new()));
        if list.iter().any(|existing| existing == &reading) {
            return;
        }
        if list.len() >= MAX_REJECTED_READINGS {
            list.remove(0);
        }
        list.push(reading);
    }

    /// 用户按下取消（如整笔撤销）或按笔退格时记住末尾被拒绝的滑行读音与跨笔组合，紧随重滑时给予温和惩罚防止反复冒出同一误判。
    pub(super) fn record_rejected_glide_tail(&mut self) {
        let Some(lattice) = self.glide_lattice.as_ref() else {
            return;
        };
        let Some(last) = lattice.last_stroke() else {
            return;
        };
        let posture = last.raw_keyboard.resolved_posture();
        let last_spelling = last.chosen_spelling.clone();
        let pair_spelling = lattice
            .prev_spelling_before_last()
            .map(|prev| format!("{prev}'{last_spelling}"));
        self.push_rejected_reading(last_spelling);
        if let Some(pair) = pair_spelling {
            self.push_rejected_reading(pair);
        }
        if self.learning_enabled {
            self.glide_calibrator
                .observe_outcome_for_posture(posture, true);
        }
    }

    /// 用户手动键入或退格后同步校验点按 + 滑行混合网格：
    /// - 末尾追加/回删点按字母时就地维护 `Typed` 段，不破坏已有的滑行笔划节点；
    /// - 破坏末尾滑行笔划时记入拒绝列表并截断到仍完整保留的前缀分段。
    pub(super) fn sync_glide_lattice_after_edit(&mut self) {
        if self.glide_lattice.is_none() {
            return;
        }
        let raw = self.raw_with_cases().to_owned();
        // 先抓取末尾可能受损的滑行笔划，避免 `reconcile_after_edit` 就地降级为 `Typed` 后丢失被拒读音。
        let tail_snapshot = self.glide_lattice.as_deref().and_then(|lattice| {
            let last = lattice.last_stroke()?;
            let last_spelling = last.chosen_spelling.clone();
            let pair = lattice
                .prev_spelling_before_last()
                .map(|prev| format!("{prev}'{last_spelling}"));
            Some((last_spelling, pair))
        });
        let outcome = {
            let Some(lattice) = self.glide_lattice.as_mut() else {
                return;
            };
            lattice.reconcile_after_edit(&raw)
        };
        match outcome {
            ReconcileOutcome::Unchanged | ReconcileOutcome::UpdatedTyped => {}
            ReconcileOutcome::Truncated { kept_segments } => {
                if let Some((last_spelling, pair)) = tail_snapshot {
                    self.push_rejected_reading(last_spelling);
                    if let Some(pair) = pair {
                        self.push_rejected_reading(pair);
                    }
                }
                if kept_segments == 0 {
                    self.glide_lattice = None;
                } else if let Some(lattice) = self.glide_lattice.as_mut() {
                    lattice.segments.truncate(kept_segments);
                    if !lattice.has_any_stroke() {
                        self.glide_lattice = None;
                    }
                }
            }
        }
    }

    /// 按笔退格：当 26 键组字光标在末尾且末尾分段是滑行笔划时，一次弹出一整笔并把该笔（及跨笔组合）记入短期拒绝列表。
    /// 若末尾是点按字母段、光标不在末尾或无活跃滑行笔划则返回 `None`，交由常规按音节/逐字退格处理。
    pub(super) fn pop_last_glide_stroke(&mut self) -> Option<KeyResult> {
        if self.dedicated_english
            || self.local_mode != LocalInputMode::None
            || self.conversion.is_some()
            || !self.has_composition()
            || !self.lattice_matches_active_tail()
        {
            return None;
        }
        if self
            .glide_lattice
            .as_deref()
            .and_then(GlideStrokeLattice::last_stroke)
            .is_none()
        {
            return None;
        }
        self.record_rejected_glide_tail();
        let (_, remaining) = self.glide_lattice.as_mut()?.pop_last_stroke()?;
        let keep_lattice = self
            .glide_lattice
            .as_deref()
            .is_some_and(GlideStrokeLattice::has_any_stroke);
        self.clear_glide_candidates();
        self.glide_selection_pending = false;
        if remaining.is_empty() {
            self.reset_composition();
            return Some(KeyResult::handled());
        }
        if !keep_lattice {
            self.glide_lattice = None;
        }
        let caret = remaining.len();
        let res = self.replace_editing_text(&remaining, caret);
        // 弹出末笔后若剩余仍为 2–6 笔纯全拼滑行，重跑全局词网格恢复上一状态候选，保证逐笔退格与先前候选一致。
        if res.handled && self.scheme() == SchemeType::Quanpin {
            if let Some(trial) = self.extract_pure_quanpin_lattice_segments(None) {
                if trial.len() >= 2 {
                    let lattice_res = self.run_quanpin_multi_stroke_lattice(&trial, 16, true);
                    if let Some(best_path) = lattice_res.first() {
                        let base_candidates = self.candidates().to_vec();
                        let mut merged: Vec<WordItem> =
                            Vec::with_capacity(lattice_res.len() + base_candidates.len());
                        for item in &lattice_res {
                            if !merged.iter().any(|w| w.word == item.row.word) {
                                merged.push(item.row.clone());
                            }
                        }
                        let complete_count = merged.len();
                        for row in &base_candidates {
                            if !merged.iter().any(|w| w.word == row.word) {
                                merged.push(row.clone());
                            }
                        }
                        let _ = best_path;
                        let key = self.raw_with_cases().to_owned();
                        self.set_glide_candidates(key, merged, 0..complete_count);
                    }
                }
            }
        }
        Some(res)
    }

    /// 对近期被用户退格/取消拒绝的读音施加温和代价惩罚，帮助歧义词对（如 `zaina` vs `zaima`）在重滑时自然翻盘。
    fn apply_rejected_penalties(
        &self,
        ranked: &mut [GlideHypothesis],
        prev_spelling: Option<&str>,
    ) {
        let Some(rejected) = self.rejected_glide_readings.as_deref() else {
            return;
        };
        if rejected.is_empty() || ranked.is_empty() {
            return;
        }
        let mut changed = false;
        for hyp in ranked.iter_mut() {
            let single_rejected = rejected.iter().any(|r| r == &hyp.letters);
            let pair_rejected = prev_spelling.is_some_and(|prev| {
                rejected.iter().any(|r| {
                    r.len() == prev.len() + 1 + hyp.letters.len()
                        && r.starts_with(prev)
                        && r.as_bytes()[prev.len()] == b'\''
                        && r.ends_with(&hyp.letters)
                })
            });
            if single_rejected || pair_rejected {
                hyp.cost += REJECTED_READING_PENALTY;
                changed = true;
            }
        }
        if changed {
            ranked.sort_by(|a, b| {
                a.cost
                    .total_cmp(&b.cost)
                    .then_with(|| a.letters.cmp(&b.letters))
            });
        }
    }

    /// 校验 `glide_lattice` 是否与当前活跃 `raw_with_cases()` 完整对齐，且光标位于行尾。
    pub(in crate::session) fn lattice_matches_active_tail(&self) -> bool {
        let Some(lattice) = self.glide_lattice.as_deref() else {
            return false;
        };
        if lattice.segments.is_empty() || self.caret_position() != self.editing_text_len() {
            return false;
        }
        lattice.joined_raw() == self.raw_with_cases()
    }

    /// 全拼组字末尾紧跟一笔完整滑行（`GlideSegment::Stroke`）时，随后点按的小写字母开启新音节（自动补 `'`，避免滑 `ju` 后点 `e` 粘成单音节 `jue`）。
    /// 双拼每音节固定两键且第 3 键可能是直接辅助码，英文与大写辅助码同样保持原样拼接。
    pub(in crate::session) fn should_separate_typed_after_glide(&self, value: u8) -> bool {
        value.is_ascii_lowercase()
            && self.scheme() == SchemeType::Quanpin
            && !self.has_active_helpcode()
            && self.lattice_matches_active_tail()
            && self
                .glide_lattice
                .as_deref()
                .and_then(GlideStrokeLattice::last_stroke)
                .is_some()
            && !self.raw_with_cases().ends_with('\'')
    }

    /// 当前组字末尾是否为紧跟滑行笔划、由点按自动补 `'` 开启且仅剩 1 个字符的 `Typed` 段（供单次退格一并清掉自动分隔符回到原滑行笔划）。
    pub(in crate::session) fn has_single_typed_after_glide_separator(&self) -> bool {
        if !self.lattice_matches_active_tail() {
            return false;
        }
        let Some(lattice) = self.glide_lattice.as_deref() else {
            return false;
        };
        let n = lattice.segments.len();
        n >= 2
            && matches!(lattice.segments[n - 2], GlideSegment::Stroke { .. })
            && matches!(
                &lattice.segments[n - 1],
                GlideSegment::Typed {
                    text,
                    separated: true
                } if text.len() == 1
            )
    }

    /// 连续滑行轻量跨笔回溯重排（Mini Stroke Lattice）：
    /// 拿上一笔的 Top-4 读音假设与当前笔的 Top-4 读音假设做 `4×4` 联合词典+语境打分，
    /// 若替代组合 `(prev_i, curr_j)` 显著优于维持原上一笔（克服惯性优惠 [`BACKTRACK_KEEP_INERTIA`]），返回
    /// `Some((new_prev_index, new_prev_spelling, chosen_curr_spelling))` 供调用方无缝翻正上一笔。
    fn resolve_cross_stroke_backtrack(
        &self,
        scheme: SchemeType,
        ranked: &[GlideHypothesis],
        geom_costs: &std::collections::HashMap<String, f32>,
        extra_context: Option<&str>,
    ) -> Option<(usize, String, String)> {
        if !self.lattice_matches_active_tail() {
            return None;
        }
        let lattice = self.glide_lattice.as_deref()?;
        let prev_node = lattice.last_stroke()?;
        let is_shuangpin = scheme == SchemeType::Shuangpin;
        if prev_node.is_shuangpin != is_shuangpin || prev_node.alternatives.len() < 2 {
            return None;
        }
        let curr_alts: Vec<(String, f32)> = ranked
            .iter()
            .take(MAX_LATTICE_ALTERNATIVES)
            .map(|h| {
                let g = geom_costs.get(&h.letters).copied().unwrap_or(h.cost);
                (h.letters.clone(), g)
            })
            .collect();
        if curr_alts.is_empty() {
            return None;
        }
        let prev_alts = &prev_node.alternatives
            [..prev_node.alternatives.len().min(MAX_LATTICE_ALTERNATIVES)];
        let prev_keys: Vec<Vec<String>> = prev_alts
            .iter()
            .map(|(sp, _)| stroke_to_quanpin_keys(scheme, self.profile, sp, 2))
            .collect();
        let curr_keys: Vec<Vec<String>> = curr_alts
            .iter()
            .map(|(sp, _)| stroke_to_quanpin_keys(scheme, self.profile, sp, 2))
            .collect();

        // 单次批量查询所有单项键与跨笔整词键 `prev'curr`。
        let mut query_keys: Vec<String> = Vec::new();
        let mut push_unique = |k: String| {
            if !k.is_empty() && !query_keys.iter().any(|x| x == &k) {
                query_keys.push(k);
            }
        };
        for ks in &prev_keys {
            for k in ks {
                push_unique(k.clone());
            }
        }
        for ks in &curr_keys {
            for k in ks {
                push_unique(k.clone());
            }
        }
        for p_ks in &prev_keys {
            for c_ks in &curr_keys {
                for pk in p_ks {
                    for ck in c_ks {
                        let syls = pk.split('\'').count() + ck.split('\'').count();
                        if syls <= 6 {
                            push_unique(format!("{pk}'{ck}"));
                        }
                    }
                }
            }
        }
        if query_keys.is_empty() {
            return None;
        }
        let weights = if is_shuangpin {
            self.engine
                .shuangpin_best_weights_with_context(&query_keys, extra_context)
        } else {
            self.engine
                .quanpin_best_weights_with_context(&query_keys, extra_context)
        };
        let rejected = self.rejected_glide_readings.as_deref();

        const DICTIONARY_WEIGHT: f32 = 0.7;
        const WORD_SYLLABLE_BONUS: f32 = 1.5;
        const COMPOSITIONAL_SPLIT_PENALTY: f32 = 1.95;
        const UNKNOWN_WORD_COST: f32 = 6.0;

        let mut best_pair: Option<(usize, usize, f32)> = None;
        for (i, (p_sp, p_geom)) in prev_alts.iter().enumerate() {
            for (j, (c_sp, c_geom)) in curr_alts.iter().enumerate() {
                let mut best_lang = f32::NEG_INFINITY;
                for pk in &prev_keys[i] {
                    let p_syls = pk.split('\'').count();
                    let w_p = weights.get(pk).copied().unwrap_or(0);
                    let s_p = if w_p > 0 {
                        (w_p as f32).ln_1p() + WORD_SYLLABLE_BONUS * p_syls.saturating_sub(1) as f32
                    } else {
                        -UNKNOWN_WORD_COST
                    };
                    for ck in &curr_keys[j] {
                        let c_syls = ck.split('\'').count();
                        let combined = format!("{pk}'{ck}");
                        let lang = if let Some(&w_comb) = weights.get(&combined) {
                            let total_syls = p_syls + c_syls;
                            (w_comb.max(0) as f32).ln_1p()
                                + WORD_SYLLABLE_BONUS * total_syls.saturating_sub(1) as f32
                        } else {
                            let w_c = weights.get(ck).copied().unwrap_or(0);
                            let s_c = if w_c > 0 {
                                (w_c as f32).ln_1p()
                                    + WORD_SYLLABLE_BONUS * c_syls.saturating_sub(1) as f32
                            } else {
                                -UNKNOWN_WORD_COST
                            };
                            let min_s = s_p.min(s_c);
                            let avg_s = (s_p + s_c) * 0.5;
                            min_s * 0.65 + avg_s * 0.35 - COMPOSITIONAL_SPLIT_PENALTY
                        };
                        if lang > best_lang {
                            best_lang = lang;
                        }
                    }
                }
                if !best_lang.is_finite() {
                    continue;
                }
                let mut reject_pen = 0.0f32;
                if let Some(rej) = rejected {
                    let pair_str = format!("{p_sp}'{c_sp}");
                    if rej.iter().any(|r| r == c_sp || r == &pair_str) {
                        reject_pen = REJECTED_READING_PENALTY;
                    }
                }
                let inertia = if i == prev_node.chosen_index {
                    -BACKTRACK_KEEP_INERTIA
                } else {
                    0.0
                };
                let score = (*p_geom + *c_geom) - DICTIONARY_WEIGHT * best_lang + reject_pen + inertia;
                if best_pair.is_none_or(|(_, _, prev_best)| score < prev_best) {
                    best_pair = Some((i, j, score));
                }
            }
        }
        let (best_i, best_j, _) = best_pair?;
        if best_i == prev_node.chosen_index {
            return None;
        }
        Some((best_i, prev_alts[best_i].0.clone(), curr_alts[best_j].0.clone()))
    }

    /// 将当前笔（含 Top-4 候选几何代价与原始轨迹）记入点按 + 滑行混合分段网格；
    /// 若用户先点按再滑行，自动把前序点按文本封为 `GlideSegment::Typed`，使跨笔回溯、按笔退格与整句确认校准无缝覆盖混合输入。
    #[allow(clippy::too_many_arguments)]
    fn record_glide_stroke_node(
        &mut self,
        had_composition: bool,
        prefix_before_glide: Option<&str>,
        chosen_spelling: &str,
        ranked: &[GlideHypothesis],
        geom_costs: &std::collections::HashMap<String, f32>,
        keyboard: &GlideKeyboard,
        points: &[GlidePoint],
        is_shuangpin: bool,
    ) {
        self.quanpin_glide_lock = None;
        let mut alternatives: Vec<(String, f32)> = Vec::with_capacity(MAX_LATTICE_ALTERNATIVES);
        for hyp in ranked.iter().take(MAX_LATTICE_ALTERNATIVES) {
            let geom = geom_costs.get(&hyp.letters).copied().unwrap_or(hyp.cost);
            if !alternatives.iter().any(|(sp, _)| sp == &hyp.letters) {
                alternatives.push((hyp.letters.clone(), geom));
            }
        }
        // 保送纯几何第一梯队读音（如低频双环词 `xuan'yuan`），避免仅因词频偏低被挤出备选拼音列表。
        let min_geom = ranked
            .iter()
            .filter_map(|h| geom_costs.get(&h.letters).copied())
            .fold(f32::INFINITY, f32::min);
        if min_geom.is_finite() {
            let mut promoted = 0usize;
            for hyp in ranked.iter().skip(MAX_LATTICE_ALTERNATIVES) {
                if promoted >= 2 {
                    break;
                }
                let Some(&geom) = geom_costs.get(&hyp.letters) else {
                    continue;
                };
                if geom <= min_geom + 0.25 && !alternatives.iter().any(|(sp, _)| sp == &hyp.letters)
                {
                    if alternatives.len() >= MAX_LATTICE_ALTERNATIVES {
                        let drop_pos = alternatives.len() - 1 - promoted;
                        if alternatives[drop_pos].0 != chosen_spelling {
                            alternatives[drop_pos] = (hyp.letters.clone(), geom);
                        } else {
                            alternatives.push((hyp.letters.clone(), geom));
                        }
                    } else {
                        alternatives.push((hyp.letters.clone(), geom));
                    }
                    promoted += 1;
                }
            }
        }
        let chosen_index = if let Some(pos) =
            alternatives.iter().position(|(sp, _)| sp == chosen_spelling)
        {
            pos
        } else {
            let geom = geom_costs.get(chosen_spelling).copied().unwrap_or(0.0);
            alternatives.insert(0, (chosen_spelling.to_owned(), geom));
            alternatives.truncate(MAX_LATTICE_ALTERNATIVES);
            0
        };
        let node = GlideStrokeNode {
            alternatives,
            chosen_index,
            chosen_spelling: chosen_spelling.to_owned(),
            raw_keyboard: keyboard.clone(),
            points: points.to_vec(),
            is_shuangpin,
        };
        let current_raw = self.raw_with_cases().to_owned();
        if !had_composition {
            let lattice = GlideStrokeLattice {
                segments: vec![GlideSegment::Stroke {
                    node,
                    separated: false,
                }],
            };
            self.glide_lattice = (lattice.joined_raw() == current_raw).then(|| Box::new(lattice));
            return;
        }
        if let Some(lattice) = self.glide_lattice.as_mut() {
            if lattice.stroke_count() < MAX_LATTICE_STROKES
                && lattice.segments.len() < MAX_LATTICE_SEGMENTS
            {
                // 判定当前笔与前一段之间是否插入了 `'` 分隔符。
                let prev_joined = lattice.joined_raw();
                let separated = current_raw
                    .strip_prefix(&prev_joined)
                    .is_some_and(|tail| tail.starts_with('\''));
                lattice.segments.push(GlideSegment::Stroke { node, separated });
                if lattice.joined_raw() != current_raw {
                    self.glide_lattice = None;
                }
            } else {
                // 超长连滑停止继续累积，避免内存增长。
                self.glide_lattice = None;
            }
            return;
        }
        // 先点按再滑行（`had_composition == true` 且此前无滑行网格）：为点按前缀建 `Typed` 段并挂接本笔 `Stroke`。
        if let Some(prefix) = prefix_before_glide.filter(|p| !p.is_empty()) {
            let trimmed = prefix.trim_end_matches('\'');
            let separated = current_raw
                .strip_prefix(trimmed)
                .is_some_and(|tail| tail.starts_with('\''));
            let lattice = GlideStrokeLattice {
                segments: vec![
                    GlideSegment::Typed {
                        text: trimmed.to_owned(),
                        separated: false,
                    },
                    GlideSegment::Stroke { node, separated },
                ],
            };
            self.glide_lattice = (lattice.joined_raw() == current_raw).then(|| Box::new(lattice));
        }
    }

    /// 对单笔轨迹按给定的规范全拼音节列表反向对齐并喂养对应方向（竖屏/横屏）的拇指偏移校准器。
    fn observe_single_stroke_calibration(
        &mut self,
        stroke: &GlideStrokeNode,
        syllables: &[String],
        undo: &mut crate::pinyin::glide::GlideCalibrationUndo,
    ) {
        if syllables.is_empty() {
            return;
        }
        let aligned: Vec<(usize, f32, f32)> = if stroke.is_shuangpin {
            let mut code = String::new();
            for syl in syllables {
                let Some(encoded) = crate::shuangpin::utils::encode_pinyin(syl, self.profile)
                else {
                    return;
                };
                code.push_str(&encoded);
            }
            if !(2..=MAX_GLIDE_LETTERS).contains(&code.len()) {
                return;
            }
            let Some(raw_matcher) =
                ShuangpinGlideMatcher::new(&stroke.raw_keyboard, &stroke.points)
            else {
                return;
            };
            let Some(pairs) = raw_matcher.align_shuangpin_keys(&code) else {
                return;
            };
            pairs
                .into_iter()
                .filter(|(idx, _, _)| *idx < 26)
                .collect()
        } else {
            let mut letters = String::new();
            for syl in syllables {
                letters.push_str(syl);
            }
            // 若用户滑过 `lue`/`nue`（轨迹落在 `u` 键），而选中词规范读音为 `lve`/`nve`，
            // 按等价的原始滑行拼写对齐轨迹，避免把 `u` 键采样错记成 `v` 键偏移。
            let joined_canonical = syllables.join("'");
            let aligned_letters = if !stroke.chosen_spelling.contains('\'')
                && reading_matches_glide_spelling(&joined_canonical, &stroke.chosen_spelling)
            {
                stroke.chosen_spelling.as_str()
            } else {
                letters.as_str()
            };
            if !(2..=MAX_GLIDE_LETTERS).contains(&aligned_letters.len()) {
                return;
            }
            let Some(raw_matcher) = GlideMatcher::new(&stroke.raw_keyboard, &stroke.points) else {
                return;
            };
            let Some(pairs) = raw_matcher.align_letters(aligned_letters) else {
                return;
            };
            pairs
        };
        let raw_centers = stroke.raw_keyboard.normalized_centers();
        let _ = self.glide_calibrator.observe_alignment_for_posture_tracked(
            &aligned,
            &raw_centers,
            stroke.raw_keyboard.resolved_posture(),
            undo,
        );
    }

    /// 当用户明确上屏候选词时，支持单笔、多笔连滑以及点按 + 滑行混合组字：
    /// 按选中中文词的规范 `canonical_pinyin` 音节切片，跳过点按段、逐笔反向对齐滑行段更新拇指偏移，并累计个人滑行词频。
    pub(super) fn observe_confirmed_glide_calibration(&mut self, selected: &WordItem) {
        let Some(lattice) = self.glide_lattice.take() else {
            return;
        };
        if !self.learning_enabled || selected.word.is_ascii() || !lattice.has_any_stroke() {
            return;
        }
        let reading = if !selected.canonical_pinyin.is_empty() {
            selected.canonical_pinyin.as_ref()
        } else {
            selected.pinyin.as_ref()
        };
        let confirmed_syllables: Vec<String> = reading
            .split('\'')
            .map(|syl| {
                syl.bytes()
                    .filter(|b| b.is_ascii_alphabetic())
                    .map(|b| char::from(b.to_ascii_lowercase()))
                    .collect::<String>()
            })
            .filter(|s| !s.is_empty())
            .collect();
        if confirmed_syllables.is_empty() {
            return;
        }
        let mut cal_undo = crate::pinyin::glide::GlideCalibrationUndo::default();
        let mut rejected_readings = Vec::new();
        let full_letters = confirmed_syllables.concat();
        if !full_letters.is_empty() {
            rejected_readings.push(full_letters);
        }
        // 记录整词个人滑行频度（限 1..=5 音节高频常用词，避免把长句塞进词频表）。
        if confirmed_syllables.len() <= 5 {
            let full_key = confirmed_syllables.join("'");
            self.glide_calibrator
                .observe_confirmed_word_tracked(&full_key, &mut cal_undo);
        }
        if lattice.segments.len() == 1 {
            if let GlideSegment::Stroke { node, .. } = &lattice.segments[0] {
                if !node.chosen_spelling.is_empty()
                    && !rejected_readings.iter().any(|r| r == &node.chosen_spelling)
                {
                    rejected_readings.push(node.chosen_spelling.clone());
                }
                self.observe_single_stroke_calibration(node, &confirmed_syllables, &mut cal_undo);
            }
        } else {
            // 多笔连滑或点按 + 滑行混合：各段音节数之和精确匹配最终上屏词音节数时，跳过 `Typed` 段、逐笔校准每个 `Stroke` 段并记录其子词频。
            let counts: Vec<usize> = lattice
                .segments
                .iter()
                .map(|seg| seg.syllable_count(self.profile))
                .collect();
            let total: usize = counts.iter().sum();
            if total == confirmed_syllables.len() && counts.iter().all(|&c| c > 0) {
                let mut offset = 0usize;
                for (seg, count) in lattice.segments.iter().zip(counts) {
                    let slice = &confirmed_syllables[offset..offset + count];
                    if let GlideSegment::Stroke { node, .. } = seg {
                        if !node.chosen_spelling.is_empty()
                            && !rejected_readings.iter().any(|r| r == &node.chosen_spelling)
                        {
                            rejected_readings.push(node.chosen_spelling.clone());
                        }
                        self.observe_single_stroke_calibration(node, slice, &mut cal_undo);
                        if slice.len() <= 5 {
                            self.glide_calibrator
                                .observe_confirmed_word_tracked(&slice.join("'"), &mut cal_undo);
                        }
                    }
                    offset += count;
                }
            }
        }
        if self.glide_calibrator.should_flush() {
            let path = self.paths.user("glide_calibration.json");
            self.glide_calibrator.save(&path);
            cal_undo.mark_flushed();
        }
        if !cal_undo.is_empty() || !rejected_readings.is_empty() {
            let slot = self.last_learning.get_or_insert_with(Default::default);
            slot.glide_undo = Some(super::input::LastGlideLearningUndo {
                calibration: cal_undo,
                rejected_readings,
            });
        }
    }

    /// 合并音节束搜索、离线词典直评与个人词库直评三路全拼几何假设：
    /// 优先使用 `msime-glide.bin`（`MSGL` v2 零拷贝 mmap 676 桶 + `421×421` Bigram + 音节词 A* 前缀树），缺失时无缝回退 SQLite 懒加载，
    /// 并叠加 `msime_user.db` 中用户自造词与调频词，让自定义人名和短语同样可滑。
    fn decode_quanpin_merged(
        &mut self,
        matcher: &GlideMatcher,
        mode: GlideDecodeMode,
    ) -> Vec<GlideHypothesis> {
        let limit = match mode {
            GlideDecodeMode::Final => GLIDE_HYPOTHESES,
            GlideDecodeMode::Preview => PREVIEW_GLIDE_HYPOTHESES,
        };
        let bin = self.glide_lexicon_bin();
        let profile_on = crate::pinyin::glide::glide_profile_enabled();
        let beam_t0 = profile_on.then(std::time::Instant::now);
        let mut hypotheses =
            matcher.decode_quanpin_with_mode_and_bigram(limit, mode, bin.as_deref());
        if let Some(t0) = beam_t0 {
            crate::pinyin::glide::with_glide_profile_mut(|p| {
                p.beam_ms += t0.elapsed().as_secs_f64() * 1000.0;
            });
        }
        let mut lexicon_hits = Vec::new();
        if let Some(bin_ref) = bin.as_deref().filter(|b| b.quanpin_entry_count() > 0) {
            lexicon_hits.extend(matcher.score_binary_lexicon(bin_ref, limit, mode));
            // 超长轨迹（>= 28 键）词典直评初筛走 24 点，60+ 键上无关 Tier-1 词可能因 24 点混叠产出假低分而误触 `comp_skip`；
            // 用 48 点高分辨率通道核验前 4 条最优直评词的真实代价：
            // - `best_lex_cost <= 13.5`：高置信整词直中，0 ms 跳过双段；
            // - `13.5 < best_lex_cost <= 15.5`：中等模糊整词带（如 Tier-1 邻词「卫星消息」遮蔽非整词「微信消息」），
            //   按整词先验原则放行双段，但仅接纳 48 点几何严格领先至少 `1.5` 分的压倒性组合候选，杜绝平庸拼接词反杀真实整词；
            // - `best_lex_cost > 15.5`：整词无合理命中，保持原全量双段自由召回（`best_lex_cost + 11.5`）。
            const LONG_COMP_SKIP_CAP: f32 = 15.5;
            const LONG_COMP_AMBIGUOUS_FLOOR: f32 = 13.5;
            const LONG_COMP_SUPERIOR_MARGIN: f32 = 1.5;
            let best_lex_cost = if matcher.has_long_shape() {
                lexicon_hits
                    .iter()
                    .take(4)
                    .filter_map(|h| matcher.score_pinyin_dual_hd48(&h.letters, mode))
                    .fold(f32::INFINITY, f32::min)
            } else {
                lexicon_hits
                    .iter()
                    .map(|h| h.cost)
                    .fold(f32::INFINITY, f32::min)
            };
            let comp_skip = 7.0f32.max((matcher.stroke_arc_len * 0.40).min(LONG_COMP_SKIP_CAP));
            let in_ambiguous_band = matcher.has_long_shape()
                && best_lex_cost > LONG_COMP_AMBIGUOUS_FLOOR
                && best_lex_cost <= comp_skip;
            if !(best_lex_cost <= comp_skip) || in_ambiguous_band {
                let comp_t0 = profile_on.then(std::time::Instant::now);
                let comp_cutoff = if in_ambiguous_band {
                    (best_lex_cost - LONG_COMP_SUPERIOR_MARGIN).max(0.0)
                } else if best_lex_cost.is_finite() {
                    best_lex_cost + 11.5
                } else {
                    f32::INFINITY
                };
                let composed = matcher.score_compositional_two_part(
                    bin_ref,
                    16,
                    mode,
                    comp_cutoff,
                );
                let composed_hits = composed.len();
                lexicon_hits.extend(composed);
                if let Some(t0) = comp_t0 {
                    crate::pinyin::glide::with_glide_profile_mut(|p| {
                        p.compositional_ms += t0.elapsed().as_secs_f64() * 1000.0;
                        p.compositional_hits += composed_hits;
                    });
                }
            }
        } else {
            let sq_t0 = profile_on.then(std::time::Instant::now);
            let starting = matcher.lexicon_starting_letters();
            self.engine
                .with_quanpin_glide_lexicon(&starting, |entries| {
                    lexicon_hits.extend(matcher.score_lexicon_with_mode(entries, limit, mode));
                });
            if let Some(t0) = sq_t0 {
                crate::pinyin::glide::with_glide_profile_mut(|p| {
                    p.sqlite_or_fallback_ms += t0.elapsed().as_secs_f64() * 1000.0;
                });
            }
        }
        // 同步扫描个人词库自造词/常用词缓存（按 `MAX(rowid)` 惰性刷新，命中零 SQLite 扫描开销）。
        let user_entries = self.glide_user_lexicon.entries(&self.journal_path);
        if !user_entries.is_empty() {
            lexicon_hits.extend(matcher.score_lexicon_with_mode(user_entries, 12, mode));
        }
        // 对纯由束搜索产出的前 32 条超长假设（>= 11 字母，3–4 字词）以及全部含 `lue`/`nue` ü 别名的假设
        // （离线词表与 `msime-glide.bin` 按 `lve`/`nve` 建桶，直评扫不到 `u` 别名）补做 SHARK2 双通道同尺度重标定，
        // 避免其停留在含音节先验的纯位置 DP 高代价而被词典直评的次优词（如 `lie`/`lijie`）反超。
        for (idx, hyp) in hypotheses.iter_mut().enumerate() {
            let is_long = idx < 32 && hyp.letters.len() >= 11;
            let is_umlaut_alias = hyp.letters.contains("lue") || hyp.letters.contains("nue");
            if is_long || is_umlaut_alias {
                if let Some(dual) = matcher.score_pinyin_dual_bounded(&hyp.letters, mode, hyp.cost) {
                    hyp.cost = hyp.cost.min(dual);
                }
            }
        }
        for hit in lexicon_hits {
            if let Some(existing) = hypotheses.iter_mut().find(|h| h.letters == hit.letters) {
                existing.cost = existing.cost.min(hit.cost);
            } else {
                hypotheses.push(hit);
            }
        }
        let finalize_hypotheses = |hyps: &mut Vec<GlideHypothesis>| {
            hyps.sort_by(|a, b| {
                a.cost
                    .total_cmp(&b.cost)
                    .then_with(|| a.letters.cmp(&b.letters))
            });
            if let Some(best_geom) = hyps.first().map(|h| h.cost) {
                let (max_keep, min_keep, margin) = match mode {
                    GlideDecodeMode::Preview => (limit, 10usize, 12.0f32),
                    GlideDecodeMode::Final => (limit * 2, 32usize, 18.0f32),
                };
                let mut keep = 0usize;
                for h in hyps.iter() {
                    if keep >= max_keep || (keep >= min_keep && h.cost > best_geom + margin) {
                        break;
                    }
                    keep += 1;
                }
                hyps.truncate(keep);
            } else {
                hyps.truncate(limit * 2);
            }
        };
        finalize_hypotheses(&mut hypotheses);
        // H2 两阶段模式（超长轨迹）：词典直评与初排仍走 24 点，
        // 对初排保留的候选池（最多 64 条）逐条以 48 点高分辨率通道重算几何代价，再按原 margin 重排截断。
        if matcher.has_long_shape() {
            hypotheses.truncate(hypotheses.len().min(64));
            for hyp in &mut hypotheses {
                if let Some(cost) = matcher.score_pinyin_dual_hd48(&hyp.letters, mode) {
                    hyp.cost = cost;
                }
            }
            finalize_hypotheses(&mut hypotheses);
        }
        hypotheses
    }

    /// 合并双拼 26/27 键束搜索与双拼高频词典直评两路几何假设，覆盖小鹤、自然码、微软（含 `;`）、手心、智能 ABC 及自定义方案。
    fn decode_shuangpin_merged(
        &mut self,
        matcher: &ShuangpinGlideMatcher,
        mode: GlideDecodeMode,
    ) -> Vec<GlideHypothesis> {
        let limit = match mode {
            GlideDecodeMode::Final => GLIDE_HYPOTHESES,
            GlideDecodeMode::Preview => PREVIEW_GLIDE_HYPOTHESES,
        };
        let mut hypotheses = {
            let Some(table) = self.engine.shuangpin_glide_table() else {
                return Vec::new();
            };
            matcher.decode_beam(table, limit, mode)
        };
        let starting = matcher.lexicon_starting_keys();
        let mut lexicon_hits = Vec::new();
        self.engine
            .with_shuangpin_glide_lexicon(&starting, |entries| {
                lexicon_hits.extend(matcher.score_lexicon(entries, limit, mode));
            });
        for hit in lexicon_hits {
            if let Some(existing) = hypotheses.iter_mut().find(|h| h.letters == hit.letters) {
                existing.cost = existing.cost.min(hit.cost);
            } else {
                hypotheses.push(hit);
            }
        }
        hypotheses.sort_by(|a, b| {
            a.cost
                .total_cmp(&b.cost)
                .then_with(|| a.letters.cmp(&b.letters))
        });
        hypotheses.truncate(limit * 2);
        hypotheses
    }

    /// 英文 26×26 (676) 双端分桶 + SHARK2/Chaikin/DTW 双通道解码与词频归一化（供中英混滑与独立纯英文滑行共用）；
    /// 优先零拷贝扫描 `msime-glide.bin`，缺失时自动回退 SQLite 懒加载分桶。
    fn decode_english_words(
        &mut self,
        matcher: &GlideMatcher,
        mode: GlideDecodeMode,
    ) -> Vec<(String, WordItem, f32)> {
        let mut english = Vec::new();
        let starting_en = matcher.lexicon_starting_letters();
        let end_mask = matcher.lexicon_end_mask();
        let bin = self.glide_lexicon_bin();
        let mut bin_weight_floor = None;
        if let Some(bin_ref) = bin.as_deref().filter(|b| b.english_entry_count() > 0) {
            bin_weight_floor = bin_ref.english_weight_floor();
            // 按首尾距键心平方和升序扫描英文双端分桶，动态维护无损上界 `best_en_geom + 12.5`
            //（下游 `ceiling = best + 10.0`，留足 2.5 频度归一化余量），跳过大量远离落点的 DTW 计算。
            let mut best_en_geom = f32::INFINITY;
            let mut dp_rows = [[f32::INFINITY; 128]; 2];
            for (first, last, d_pair_sq) in matcher.english_bucket_pairs_sorted_with_dist() {
                let bucket_cap = if best_en_geom.is_finite() {
                    best_en_geom + 12.5
                } else {
                    f32::INFINITY
                };
                if !matcher.english_bucket_can_beat(first, last, d_pair_sq, bucket_cap) {
                    continue;
                }
                let mut last_word = String::new();
                let mut last_cost: Option<f32> = None;
                bin_ref.for_each_english_bucket(first, last, |word, display, weight, mask, entry_last| {
                    if !matcher.matches_lexicon_masks(mask, entry_last) {
                        return;
                    }
                    let cost = if word == last_word {
                        last_cost
                    } else {
                        last_word.clear();
                        last_word.push_str(word);
                        let cap = if best_en_geom.is_finite() {
                            best_en_geom + 12.5
                        } else {
                            f32::INFINITY
                        };
                        last_cost =
                            matcher.score_english_dual_bounded_with_buf(word, mode, cap, &mut dp_rows);
                        if let Some(c) = last_cost {
                            best_en_geom = best_en_geom.min(c);
                        }
                        last_cost
                    };
                    if let Some(cost) = cost {
                        let row = WordItem::new(
                            word,
                            display,
                            weight,
                            CandidateSource::EnglishDictionary,
                            "",
                        );
                        english.push((word.to_owned(), row, cost));
                    }
                });
            }
        } else {
            self.queries
                .english_dictionary()
                .with_glide_entries_for_initials(&starting_en, |bucket| {
                    for last in 0..26usize {
                        if (end_mask & (1u32 << last)) == 0 {
                            continue;
                        }
                        let mut last_word: &str = "";
                        let mut last_cost: Option<f32> = None;
                        for entry in bucket.entries_for_last(last) {
                            if !matcher.matches_lexicon_masks(entry.letter_mask, entry.last) {
                                continue;
                            }
                            let word = bucket.word(entry);
                            let cost = if word == last_word {
                                last_cost
                            } else {
                                last_word = word;
                                last_cost = matcher.score_english_dual(word, mode);
                                last_cost
                            };
                            if let Some(cost) = cost {
                                let row = WordItem::new(
                                    word,
                                    bucket.display(entry),
                                    entry.weight,
                                    CandidateSource::EnglishDictionary,
                                    "",
                                );
                                english.push((word.to_owned(), row, cost));
                            }
                        }
                    }
                });
        }
        contractions::append(
            matcher,
            mode,
            |base| {
                self.queries
                    .english_dictionary()
                    .query_exact(base)
                    .map(|row| row.weight)
            },
            &mut english,
        );
        // 用英文词库常见词频基准作下限，防止滑中文时只碰到一个生僻英文词（如 `zing`）因自身成为批内最大值而拿到 0 频度惩罚。
        // 不含 `the` 的小型测试夹具退回下限 1，保持既有测试尺度不变。
        let english_weight_floor =
            bin_weight_floor.unwrap_or_else(|| self.queries.english_dictionary().glide_weight_floor());
        // 英文频度归一化：频度最多抵有限几何代价。
        let english_maximum = english
            .iter()
            .map(|(_, row, _)| row.weight.max(1))
            .max()
            .unwrap_or(1)
            .max(english_weight_floor.max(1)) as f64;
        for (_, row, cost) in &mut english {
            *cost += ((english_maximum / row.weight.max(1) as f64).ln() * 0.25).min(2.5) as f32;
        }
        english
    }

    /// 提取上文末尾最多两个英文单词 `(prev2, prev)`，供独立英文滑行二元/三元上下文重排使用。
    fn trailing_english_context_words(context: &str) -> (Option<&str>, Option<&str>) {
        let mut iter = context
            .split(|ch: char| !(ch.is_ascii_alphabetic() || ch == '\''))
            .filter(|tok| !tok.is_empty() && tok.bytes().any(|b| b.is_ascii_alphabetic()))
            .rev();
        let prev = iter.next();
        let prev2 = iter.next();
        (prev2, prev)
    }

    /// 只读独立纯英文 26 键滑行解码（供英文键盘模式实时预览与抬手直出候选，绝不改动中文会话组字状态）。
    pub(super) fn decode_standalone_english_glide(
        &mut self,
        keyboard: &GlideKeyboard,
        points: &[GlidePoint],
        mode: GlideDecodeMode,
    ) -> Option<(String, Vec<String>)> {
        let calibrated = self.glide_calibrator.apply(keyboard);
        let matcher = GlideMatcher::new(&calibrated, points)?;
        let mut english = self.decode_english_words(&matcher, mode);
        if english.is_empty() {
            return None;
        }
        // 叠加轻量英文二元/三元上下文重排（零外部分配与模型开销），精准消歧近邻滑行词（如 `thank you/your`、`come from/form`）。
        let context = self.engine.rescoring_context().trim();
        let (prev2, prev) = Self::trailing_english_context_words(context);
        if prev.is_some() {
            for (_, row, cost) in &mut english {
                let bonus = crate::dictionary::english::context_lm::english_context_bonus(
                    prev,
                    prev2,
                    row.word.as_ref(),
                );
                if bonus > 0.0 {
                    *cost -= (bonus as f32 * 0.42).min(1.80);
                }
            }
        }
        english.sort_by(|a, b| {
            a.2.total_cmp(&b.2)
                .then_with(|| b.1.weight.cmp(&a.1.weight))
                .then_with(|| a.1.word.cmp(&b.1.word))
        });
        let best_cost = english[0].2;
        let ceiling = best_cost + 9.0;
        const ENGLISH_PREVIEW_LIMIT: usize = 9;
        let mut words = Vec::with_capacity(ENGLISH_PREVIEW_LIMIT);
        for (_, row, cost) in english {
            if cost > ceiling && !words.is_empty() {
                break;
            }
            if !words.iter().any(|w: &String| w == row.word.as_ref()) {
                words.push(row.word.to_string());
                if words.len() >= ENGLISH_PREVIEW_LIMIT {
                    break;
                }
            }
        }
        let best_word = words.first()?.clone();
        Some((best_word, words))
    }

    /// 每笔同时查询拼音（全拼或双拼）和英文；完整候选独立保留，选词不改变中英文模式。
    /// 当宿主传入外部读音（如 GlideBeam 解码结果）时，用同一 `GlideMatcher` 计算几何代价后并入中文候选池，与英文候选在同一尺度上竞争。
    pub(super) fn bilingual_glide(
        &mut self,
        keyboard: &GlideKeyboard,
        points: &[GlidePoint],
        external_readings: &[String],
        external_scores: &[f32],
    ) -> KeyResult {
        let scheme = self.scheme();
        if self.dedicated_english
            || self.local_mode != LocalInputMode::None
            || !matches!(scheme, SchemeType::Quanpin | SchemeType::Shuangpin)
            || self.has_active_helpcode()
        {
            return KeyResult::unhandled();
        }
        let calibrated = self.glide_calibrator.apply(keyboard);
        let Some(matcher) = GlideMatcher::new(&calibrated, points) else {
            return KeyResult::unhandled();
        };
        let fuzzy = self.engine.fuzzy_pinyin_options();
        let had_composition = self.has_composition();
        let prefix_before_glide = had_composition.then(|| self.raw_with_cases().to_owned());
        let (extra_context, prefix_syllables) = self.active_glide_context();
        let (geom_costs, mut ranked_cn) = if scheme == SchemeType::Shuangpin {
            let Some(sp_matcher) = ShuangpinGlideMatcher::new(&calibrated, points) else {
                return KeyResult::unhandled();
            };
            let hypotheses = self.decode_shuangpin_merged(&sp_matcher, GlideDecodeMode::Final);
            let geom_costs: std::collections::HashMap<String, f32> = hypotheses
                .iter()
                .map(|h| (h.letters.clone(), h.cost))
                .collect();
            let profile = self.profile;
            let ranked_cn = {
                let engine = &self.engine;
                rank_shuangpin_by_dictionary_with_prefix(
                    hypotheses,
                    profile,
                    prefix_syllables.as_deref(),
                    |keys| engine.shuangpin_best_weights_with_context(keys, extra_context.as_deref()),
                )
            };
            (geom_costs, ranked_cn)
        } else {
            let mut hypotheses = self.decode_quanpin_merged(&matcher, GlideDecodeMode::Final);
            for (reading, ext_cost) in
                sanitize_external_readings_with_scores(external_readings, external_scores).0
            {
                // 使用含 SHARK2 圆角/DTW 的中文双通道计分，避免手指略微切弯超过严格位置阈值时把 GlideBeam 正确读音直接丢弃。
                if let Some(geom_cost) = matcher.score_pinyin_dual(&reading) {
                    // 依据外部真实分数差给予有限先验优势（最高 0.45），保持与几何/英文同一量纲，不压倒真正的英文滑行。
                    let prior_bonus = (0.45 - ext_cost * 0.18).max(0.0);
                    let adjusted = geom_cost - prior_bonus;
                    if let Some(existing) = hypotheses.iter_mut().find(|h| h.letters == reading) {
                        existing.cost = existing.cost.min(adjusted);
                    } else {
                        hypotheses.push(GlideHypothesis {
                            letters: reading,
                            cost: adjusted,
                        });
                    }
                }
            }
            // 记录每条读音的纯几何代价作为与英文同尺度竞争的锚点，同时保留 `rank_by_dictionary_with_options`
            // 算出的中文词典多音节加分、组合 DP、模糊音、个人滑行词频与二元语境排序，避免开启中英混滑后中文长词/语境词被短词反超。
            let geom_costs: std::collections::HashMap<String, f32> = hypotheses
                .iter()
                .map(|h| (h.letters.clone(), h.cost))
                .collect();
            let ranked_cn = {
                let engine = &self.engine;
                let calibrator = &self.glide_calibrator;
                let bonus_fn = |key: &str| calibrator.word_bonus(key);
                let opts = GlideRankOptions {
                    prefix_syllables: prefix_syllables.as_deref(),
                    fuzzy,
                    word_bonus: Some(&bonus_fn),
                    source: GlideRankSource::Geometric,
                    lm_scale: calibrator.adaptive_lm_scale_for_posture(keyboard.resolved_posture()),
                    max_splits: 0,
                    collinear_fast_pass_onsets: Some(&|syls| {
                        matcher.collinear_fast_pass_onset_count(syls)
                    }),
                };
                rank_by_dictionary_with_options(hypotheses, &opts, |keys| {
                    engine.quanpin_best_weights_with_context(keys, extra_context.as_deref())
                })
            };
            (geom_costs, ranked_cn)
        };
        let prev_stroke_spelling = self
            .glide_lattice
            .as_deref()
            .and_then(GlideStrokeLattice::last_stroke)
            .map(|s| s.chosen_spelling.clone());
        self.apply_rejected_penalties(&mut ranked_cn, prev_stroke_spelling.as_deref());
        let backtrack = if had_composition {
            self.resolve_cross_stroke_backtrack(
                scheme,
                &ranked_cn,
                &geom_costs,
                extra_context.as_deref(),
            )
        } else {
            None
        };
        let best_ranked = ranked_cn.first().map_or(f32::INFINITY, |h| h.cost);
        let best_geom = ranked_cn
            .first()
            .and_then(|h| geom_costs.get(&h.letters).copied())
            .unwrap_or(f32::INFINITY);
        let selected_cn: Vec<GlideHypothesis> = ranked_cn
            .iter()
            .take(8)
            .filter_map(|h| {
                let geom = geom_costs.get(&h.letters).copied()?;
                let ranked_delta = (h.cost - best_ranked).max(0.0);
                // 首选中文读音锚定在自身真实几何代价（不给相对英文的额外折扣），
                // 次选中文读音按 `best_geom + ranked_delta` 保持中文内部词典与语境序差，且不低于自身几何代价。
                let effective = (best_geom + ranked_delta).max(geom);
                Some(GlideHypothesis {
                    letters: h.letters.clone(),
                    cost: effective,
                })
            })
            .collect();
        let best_cn_cost = selected_cn
            .first()
            .map_or(f32::INFINITY, |h| h.cost);
        // 先执行极轻量的英文解码（通常 < 1 ms）并确定语言偏好折扣：
        // 若英文已拿到紧致低代价真词，则在下游 `ceiling = best + 10.0` 下数学上绝对不可能入榜的伪中文拼音
        // 可直接跳过昂贵的 `query_raw_candidates`（消除英文混滑 10–60 ms 的无效查表，与原序比特级等价）。
        let mut english = self.decode_english_words(&matcher, GlideDecodeMode::Final);
        let preference = self
            .candidates()
            .first()
            .filter(|_| self.has_composition())
            .and_then(|row| ranking::english_ending(&row.word))
            .or(self.glide_prefers_english);
        let cn_pref_discount = if preference == Some(false) { 0.5 } else { 0.0 };
        if preference == Some(true) {
            for (_, _, cost) in &mut english {
                *cost -= 0.5;
            }
        }
        let min_en_cost = english
            .iter()
            .map(|(_, _, cost)| *cost)
            .fold(f32::INFINITY, f32::min);
        let cn_ceiling = if min_en_cost.is_finite() {
            min_en_cost + 10.0 + cn_pref_discount
        } else {
            f32::INFINITY
        };
        let mut chinese = Vec::new();
        for (hyp_index, hypothesis) in selected_cn
            .into_iter()
            .filter(|h| h.cost <= best_cn_cost + 5.0 && h.cost <= cn_ceiling)
            .take(6)
            .enumerate()
        {
            let rows = self
                .engine
                .query_raw_candidates(&hypothesis.letters, &hypothesis.letters);
            let complete_rows: Vec<WordItem> = rows
                .into_iter()
                .filter(|row| complete_glide_candidate(scheme, row, &hypothesis.letters, fuzzy))
                .collect();
            let top_weight = complete_rows.first().map_or(1, |row| row.weight.max(1));
            // 首选读音保留前 36 个高频同音词参与中英与次选读音前排竞争（避免 `shi` 的「食、室、识、试、失」等常用字在前排被截断）；
            // 次选读音（hyp_index >= 1）最多取前 4 条且过滤词频低于该读音首词 1/200 的生僻字（如 `shui` 的「帨、氺、稅」），避免生僻字挤入前排。
            let per_hypothesis_limit = match hyp_index {
                0 => 36,
                1 => 4,
                _ => 2,
            };
            let max_w = top_weight as f64;
            for row in complete_rows
                .into_iter()
                .filter(|row| hyp_index == 0 || row.weight.max(1) >= top_weight / 200)
                .take(per_hypothesis_limit)
            {
                // 同读音内按相对首词词频拉开同音字间距（最多 2.0 分），跨读音的词频、多音节与语境优势已体现在 `hypothesis.cost` 中，
                // 避免次选单字的高原始词频反过来压低主选多音节整词（如「切」压低「企业」）。
                let homophone_penalty =
                    ((max_w / row.weight.max(1) as f64).ln() * 0.25).min(2.0) as f32;
                // 英文真词与任意拼音拼出的生僻组合竞争时，完整词典词应有有限优势。
                // 保留原始来源（词典词不被改写为 `Generated`），免得下游句子重排器把滑行词典首选当成词网格读法误重排。
                let cost = hypothesis.cost
                    + homophone_penalty
                    + if row.source.is_dictionary() { 0.0 } else { 2.0 }
                    - cn_pref_discount;
                chinese.push((hypothesis.letters.clone(), row, cost));
            }
        }
        chinese.extend(english);
        chinese.sort_by(|a, b| {
            a.2.total_cmp(&b.2)
                .then_with(|| b.1.weight.cmp(&a.1.weight))
                .then_with(|| a.1.word.cmp(&b.1.word))
        });
        let Some((spelling, _, best)) = chinese.first() else {
            return KeyResult::unhandled();
        };
        let spelling = spelling.clone();
        let ceiling = *best + 10.0;
        let mut rows = Vec::new();
        for (_, row, cost) in chinese {
            if cost <= ceiling && !rows.iter().any(|other: &WordItem| other.word == row.word) {
                rows.push(row);
                if rows.len() == ranking::CANDIDATE_LIMIT {
                    break;
                }
            }
        }
        let cn_won = rows
            .first()
            .is_some_and(|r| !r.word.is_ascii() && r.source != CandidateSource::EnglishDictionary);
        if had_composition {
            let mut active_spelling = spelling;
            let mut active_rows = rows;
            let mut effective_prefix = prefix_before_glide;
            if cn_won {
                if let Some((new_prev_idx, new_prev_sp, chosen_curr_sp)) = backtrack {
                    // 轻量跨笔回溯：将前一笔改写为更佳跨笔读音并刷新前文候选，再交由 `continue_bilingual_glide` 追加当前笔。
                    if let Some(lattice) = self.glide_lattice.as_mut() {
                        if let Some(prev) = lattice.last_stroke_mut() {
                            prev.chosen_index = new_prev_idx;
                            prev.chosen_spelling = new_prev_sp;
                        }
                        let rewritten_prefix = lattice.joined_raw();
                        self.clear_glide_candidates();
                        let _ = self.replace_editing_text(&rewritten_prefix, rewritten_prefix.len());
                        effective_prefix = Some(rewritten_prefix);
                    }
                    if chosen_curr_sp != active_spelling {
                        let refreshed: Vec<WordItem> = self
                            .engine
                            .query_raw_candidates(&chosen_curr_sp, &chosen_curr_sp)
                            .into_iter()
                            .filter(|row| {
                                complete_glide_candidate(scheme, row, &chosen_curr_sp, fuzzy)
                            })
                            .take(ranking::CANDIDATE_LIMIT)
                            .collect();
                        if !refreshed.is_empty() {
                            active_rows = refreshed;
                        }
                        active_spelling = chosen_curr_sp;
                    }
                }
            } else {
                // 英文胜出时不累积中文校准轨迹。
                self.glide_lattice = None;
            }
            let result = self.continue_bilingual_glide(&active_spelling, &active_rows);
            if result.handled && cn_won {
                self.record_glide_stroke_node(
                    true,
                    effective_prefix.as_deref(),
                    &active_spelling,
                    &ranked_cn,
                    &geom_costs,
                    keyboard,
                    points,
                    scheme == SchemeType::Shuangpin,
                );
            }
            return result;
        }
        // 候选语言只影响排序，不能替用户决定何时上屏。
        self.leave_conversion();
        let result = self.replace_editing_text(&spelling, spelling.len());
        if result.handled {
            if cn_won {
                self.record_glide_stroke_node(
                    false,
                    None,
                    &spelling,
                    &ranked_cn,
                    &geom_costs,
                    keyboard,
                    points,
                    scheme == SchemeType::Shuangpin,
                );
            } else {
                self.glide_lattice = None;
            }
        }
        // 将主读音在词典中的其余完整同音字按词频顺序追加到列表尾部，确保展开候选面板可找到第 17 位以后的全部同音字（如 `shi` 的「食、室、识、试、失…」）。
        for candidate in self.candidates() {
            if complete_glide_candidate(scheme, candidate, &spelling, fuzzy)
                && !rows.iter().any(|existing| existing.word == candidate.word)
            {
                rows.push(candidate.clone());
            }
        }
        let complete_count = rows.len();
        self.set_glide_candidates(spelling, rows, 0..complete_count);
        self.glide_selection_pending = true;
        result
    }

    /// 采集单笔滑行前若干条相近读音的完整覆盖中文候选批次，供 `preview_glide` 与 `glide` 复用。
    ///
    /// 对常规 26 键全拼（无激活辅助码与模糊音）优先用单次 `quanpin_exact_rows_for_keys` 批量查词，
    /// 避免对 5 条读音重复触发完整词网格与神经整句解码（把单笔查词耗时从 ~15 ms 压低至 `< 1 ms`）；
    /// 仅对词典无精确整词命中的读音（如词表外多词短语）回退到 `query_raw_candidates`。
    fn collect_single_stroke_batches(
        &mut self,
        scheme: SchemeType,
        ranked: &[GlideHypothesis],
        geom_costs: Option<&std::collections::HashMap<String, f32>>,
        fuzzy: FuzzyPinyinOptions,
    ) -> Vec<rerank::ReadingCandidateBatch> {
        let Some(best_cost) = ranked.first().map(|h| h.cost) else {
            return Vec::new();
        };
        let cost_ceiling = best_cost + rerank::RERANK_COST_MARGIN;
        let mut selected: Vec<&GlideHypothesis> = ranked
            .iter()
            .filter(|h| h.cost <= cost_ceiling)
            .take(rerank::MAX_RERANK_READINGS)
            .collect();
        // 额外保送纯几何第一梯队读音（最多 2 条）参与跨拼音重排与语境消歧，
        // 防止低频词（如切角 `xuan'yuan`）被高频近邻词（`xiang'guan`/`xia'mian`）挤出重排窗而彻底消失。
        if let Some(geom_costs) = geom_costs {
            let min_geom = ranked
                .iter()
                .filter_map(|h| geom_costs.get(&h.letters).copied())
                .fold(f32::INFINITY, f32::min);
            if min_geom.is_finite() {
                let geom_ceiling = min_geom + 0.25;
                let promoted_cost_ceiling = cost_ceiling + 1.5;
                let mut promoted = 0usize;
                for hyp in ranked {
                    if promoted >= 2 {
                        break;
                    }
                    if hyp.cost > promoted_cost_ceiling {
                        continue;
                    }
                    let Some(&geom) = geom_costs.get(&hyp.letters) else {
                        continue;
                    };
                    if geom <= geom_ceiling && !selected.iter().any(|s| s.letters == hyp.letters) {
                        selected.push(hyp);
                        promoted += 1;
                    }
                }
            }
        }
        if selected.is_empty() {
            return Vec::new();
        }
        let fast_quanpin = scheme == SchemeType::Quanpin
            && fuzzy.rules == 0
            && !self.has_active_helpcode()
            && !self.single_character_only;
        if fast_quanpin {
            let mut per_reading_keys: Vec<Vec<String>> = Vec::with_capacity(selected.len());
            let mut unique_keys: Vec<String> = Vec::with_capacity(selected.len() * 2);
            for hyp in &selected {
                let keys = quanpin_syllable_keys(&hyp.letters, 2);
                for k in &keys {
                    if !unique_keys.iter().any(|e| e == k) {
                        unique_keys.push(k.clone());
                    }
                }
                per_reading_keys.push(keys);
            }
            let exact_map = if unique_keys.is_empty() {
                std::collections::HashMap::new()
            } else {
                self.engine
                    .quanpin_exact_rows_for_keys(&unique_keys, rerank::PRIMARY_POOL_DEPTH + 4)
            };
            let mut batches: Vec<rerank::ReadingCandidateBatch> =
                Vec::with_capacity(selected.len());
            for (idx, (hyp, keys)) in selected.iter().zip(per_reading_keys.iter()).enumerate() {
                let mut rows: Vec<WordItem> = Vec::new();
                for key in keys {
                    if let Some(dict_rows) = exact_map.get(key) {
                        for dr in dict_rows {
                            if !rows.iter().any(|r| r.word.as_ref() == dr.value.as_str()) {
                                let mut item = WordItem::new(
                                    dr.key.as_str(),
                                    dr.value.as_str(),
                                    dr.weight,
                                    CandidateSource::Database,
                                    dr.key.as_str(),
                                );
                                item.scheme = SchemeType::Quanpin;
                                rows.push(item);
                            }
                        }
                    }
                }
                rows.sort_by(|a, b| b.weight.cmp(&a.weight).then_with(|| a.word.cmp(&b.word)));
                // 词典无精确整词（如词表外多词短语「早上好」「谷歌邮箱」）且前面尚无命中读音时，才回退完整整句解码。
                if rows.is_empty() && batches.is_empty() && idx < 2 {
                    let raw_rows = self
                        .engine
                        .query_raw_candidates(&hyp.letters, &hyp.letters);
                    let mut complete_rows: Vec<WordItem> = raw_rows
                        .iter()
                        .filter(|row| complete_glide_candidate(scheme, row, &hyp.letters, fuzzy))
                        .cloned()
                        .collect();
                    if complete_rows.is_empty() && idx == 0 {
                        complete_rows = raw_rows;
                    }
                    rows = complete_rows;
                }
                if !rows.is_empty() {
                    batches.push(rerank::ReadingCandidateBatch {
                        reading: hyp.letters.clone(),
                        reading_cost: hyp.cost,
                        rows,
                    });
                }
            }
            return batches;
        }
        let mut batches: Vec<rerank::ReadingCandidateBatch> =
            Vec::with_capacity(selected.len());
        for (idx, hyp) in selected.into_iter().enumerate() {
            let raw_rows = self
                .engine
                .query_raw_candidates(&hyp.letters, &hyp.letters);
            let mut complete_rows: Vec<WordItem> = raw_rows
                .iter()
                .filter(|row| complete_glide_candidate(scheme, row, &hyp.letters, fuzzy))
                .cloned()
                .collect();
            if complete_rows.is_empty() && idx == 0 {
                complete_rows = raw_rows;
            }
            if !complete_rows.is_empty() {
                batches.push(rerank::ReadingCandidateBatch {
                    reading: hyp.letters.clone(),
                    reading_cost: hyp.cost,
                    rows: complete_rows,
                });
            }
        }
        batches
    }

    /// 懒加载 26 键滑行兜底内置键盘神经模型（仅当未挂载宿主共享 `SentenceScorer` 且启用 `neural_keyboard` 时生效）。
    fn ensure_glide_lm_keyboard(&mut self) {
        if self.engine.sentence_scorer().is_some()
            || !self.engine.sentence_association_options().neural_keyboard
        {
            return;
        }
        if self.glide_lm_keyboard.is_none() {
            let path = self.paths.resource(crate::assets::NEURAL_MODEL_KEYBOARD);
            let reranker = crate::lattice::neural::shared_sentence_model(&path).map(|model| {
                crate::lattice::neural::NeuralReranker::new(CandidateSource::NeuralKeyboard, model)
            });
            self.glide_lm_keyboard = Some(reranker);
        }
    }

    /// 拼接当前会话的完整前文语境（宿主 `rescoring_context` + 最近刚上屏词 `extra_context`）。
    fn combined_glide_neural_context(&self, extra_context: Option<&str>) -> String {
        let mut combined = String::new();
        let rc = self.engine.rescoring_context();
        if !rc.is_empty() {
            combined.push_str(rc);
        }
        if let Some(extra) = extra_context {
            if !extra.is_empty() && !combined.ends_with(extra) {
                combined.push_str(extra);
            }
        }
        combined
    }

    /// 对已采集的读音批次执行跨拼音汉字候选联合重排（可选融合共享 ONNX / 键盘神经模型贝叶斯 PMI）。
    fn run_cross_pinyin_rerank(
        &mut self,
        scheme: SchemeType,
        batches: &[rerank::ReadingCandidateBatch],
        extra_context: Option<&str>,
        external_scored: bool,
        use_neural_lm: bool,
    ) -> Option<rerank::CrossPinyinRerankOutcome> {
        if batches.is_empty() {
            return None;
        }
        let profile = if external_scored {
            rerank::RerankProfile::EXTERNAL_SCORED
        } else {
            rerank::RerankProfile::GEOMETRIC
        };
        let combined_ctx = if use_neural_lm {
            self.combined_glide_neural_context(extra_context)
        } else {
            String::new()
        };
        let want_lm = use_neural_lm
            && !combined_ctx.trim().is_empty()
            && (self.engine.sentence_scorer().is_some()
                || self.engine.sentence_association_options().neural_keyboard);
        if want_lm {
            self.ensure_glide_lm_keyboard();
        }
        let engine = &self.engine;
        let mut backend = if !want_lm {
            None
        } else if let Some(scorer) = engine.sentence_scorer() {
            Some(crate::glide_lm::GlideLmBackend::Scorer(scorer))
        } else {
            self.glide_lm_keyboard
                .as_mut()
                .and_then(Option::as_mut)
                .map(crate::glide_lm::GlideLmBackend::Reranker)
        };
        let uncond_cache = &mut self.glide_lm_uncond_cache;
        let neural_arg = backend
            .as_mut()
            .map(|b| (combined_ctx.as_str(), b, uncond_cache));
        let rerank_t0 = crate::pinyin::glide::glide_profile_enabled().then(std::time::Instant::now);
        let outcome = rerank::rerank_cross_pinyin_candidates_with_lm(
            batches,
            profile,
            |words| {
                if scheme == SchemeType::Quanpin {
                    engine.quanpin_context_log_bonuses(words, extra_context)
                } else {
                    vec![0.0; words.len()]
                }
            },
            neural_arg,
        );
        if let Some(t0) = rerank_t0 {
            crate::pinyin::glide::with_glide_profile_mut(|p| {
                p.rerank_ms += t0.elapsed().as_secs_f64() * 1000.0;
            });
        }
        outcome
    }

    /// 若当前活跃组字为纯连续全拼滑行（`1..MAX_QUANPIN_LATTICE_STROKES` 笔、光标在尾、无点按段、无模糊音/辅助码），
    /// 提取各笔段的词网格备选，并可选追加新的一笔，供 2–6 笔全局词网格（`preview_glide` / `glide` / `pop_last_glide_stroke`）共用。
    fn extract_pure_quanpin_lattice_segments(
        &self,
        new_stroke_alts: Option<&[(String, f32)]>,
    ) -> Option<Vec<lattice::QuanpinStrokeSegment>> {
        if self.scheme() != SchemeType::Quanpin
            || self.has_active_helpcode()
            || self.single_character_only
            || self.engine.fuzzy_pinyin_options().rules != 0
            || !self.lattice_matches_active_tail()
        {
            return None;
        }
        let gl = self.glide_lattice.as_deref()?;
        if gl.segments.is_empty() {
            return None;
        }
        let total = gl.segments.len() + usize::from(new_stroke_alts.is_some());
        if !(2..=lattice::MAX_QUANPIN_LATTICE_STROKES).contains(&total) {
            return None;
        }
        let mut out = Vec::with_capacity(total);
        for seg in &gl.segments {
            let GlideSegment::Stroke { node, .. } = seg else {
                return None;
            };
            if node.is_shuangpin || node.alternatives.is_empty() {
                return None;
            }
            let s = lattice::build_quanpin_stroke_segment(&node.alternatives);
            if s.options.is_empty() {
                return None;
            }
            out.push(s);
        }
        if let Some(alts) = new_stroke_alts {
            let s = lattice::build_quanpin_stroke_segment(alts);
            if s.options.is_empty() {
                return None;
            }
            out.push(s);
        }
        Some(out)
    }

    /// 执行 26 键 2–6 笔全局词网格 Viterbi 与可选神经整句终审。
    fn run_quanpin_multi_stroke_lattice(
        &mut self,
        segments: &[lattice::QuanpinStrokeSegment],
        limit: usize,
        use_neural_lm: bool,
    ) -> Vec<lattice::QuanpinLatticeResult> {
        let glide_bin = self.glide_lexicon_bin();
        if use_neural_lm {
            self.ensure_glide_lm_keyboard();
        }
        let engine = &self.engine;
        let rescoring_context = engine.rescoring_context().to_owned();
        let rejected = self.rejected_glide_readings.as_deref().map(Vec::as_slice);
        let lm_backend = if !use_neural_lm {
            None
        } else if let Some(scorer) = engine.sentence_scorer() {
            Some(crate::glide_lm::GlideLmBackend::Scorer(scorer))
        } else {
            self.glide_lm_keyboard
                .as_mut()
                .and_then(Option::as_mut)
                .map(crate::glide_lm::GlideLmBackend::Reranker)
        };
        let uncond_cache = &mut self.glide_lm_uncond_cache;
        lattice::decode_quanpin_multi_stroke_lattice(
            segments,
            glide_bin.as_deref(),
            &rescoring_context,
            rejected,
            lm_backend,
            uncond_cache,
            limit,
            |keys, per_key| engine.quanpin_exact_rows_for_keys(keys, per_key),
            |words, extra| engine.quanpin_context_log_bonuses(words, extra),
        )
    }

    /// 对单笔滑行（无未上屏前缀）的前若干条相近读音执行跨拼音汉字候选联合重排，
    /// 供 `preview_glide` 与 `glide` 共用，确保拖动预览与抬手落字首选完全一致。
    fn rerank_single_stroke_for_display(
        &mut self,
        scheme: SchemeType,
        ranked: &[GlideHypothesis],
        fuzzy: FuzzyPinyinOptions,
        extra_context: Option<&str>,
        external_scored: bool,
        use_neural_lm: bool,
    ) -> Option<rerank::CrossPinyinRerankOutcome> {
        let batches = self.collect_single_stroke_batches(scheme, ranked, None, fuzzy);
        self.run_cross_pinyin_rerank(scheme, &batches, extra_context, external_scored, use_neural_lm)
    }

    /// 只读实时预览：使用快速预览档（`GlideDecodeMode::Preview`）解码当前滑行轨迹并查询顶栏候选，
    /// 绝不改动正在进行的组字、光标、候选态或学习记录，支持 26 键全拼、26/27 键双拼与专用英文模式。
    pub(super) fn preview_glide(
        &mut self,
        keyboard: &GlideKeyboard,
        points: &[GlidePoint],
        external_readings: &[String],
        external_scores: &[f32],
    ) -> Option<(String, Vec<String>)> {
        if self.local_mode != LocalInputMode::None {
            return None;
        }
        let scheme = self.scheme();
        if !self.dedicated_english && !matches!(scheme, SchemeType::Quanpin | SchemeType::Shuangpin)
        {
            return None;
        }
        let use_cache = external_readings.is_empty();
        let ctx_fp = if use_cache {
            let (extra_context, prefix_syllables) = self.active_glide_context();
            let rejected = self.rejected_glide_readings.as_deref().map_or(&[][..], Vec::as_slice);
            crate::pinyin::glide::stream_cache::preview_context_fingerprint(
                self.engine.rescoring_context(),
                extra_context.as_deref(),
                prefix_syllables.as_deref(),
                self.engine.fuzzy_pinyin_options().rules,
                rejected,
            )
        } else {
            0
        };
        if use_cache {
            if let Some(hit) = self.glide_preview_cache.lookup(
                keyboard,
                points,
                scheme,
                self.dedicated_english,
                ctx_fp,
            ) {
                self.glide_preview_cache.note_hit();
                return Some(hit);
            }
            self.glide_preview_cache.note_miss();
        }
        let computed =
            self.preview_glide_uncached(keyboard, points, external_readings, external_scores);
        if use_cache {
            if let Some(ref ans) = computed {
                self.glide_preview_cache.store(
                    keyboard,
                    points,
                    scheme,
                    self.dedicated_english,
                    ctx_fp,
                    ans,
                );
            }
        }
        computed
    }

    fn preview_glide_uncached(
        &mut self,
        keyboard: &GlideKeyboard,
        points: &[GlidePoint],
        external_readings: &[String],
        external_scores: &[f32],
    ) -> Option<(String, Vec<String>)> {
        if self.dedicated_english {
            return self.decode_standalone_english_glide(keyboard, points, GlideDecodeMode::Preview);
        }
        let scheme = self.scheme();
        let fuzzy = self.engine.fuzzy_pinyin_options();
        let calibrated = self.glide_calibrator.apply(keyboard);
        let (extra_context, prefix_syllables) = self.active_glide_context();
        let has_context = !self.engine.rescoring_context().trim().is_empty() || extra_context.is_some();
        let (geom_costs, ranked, external_scored) = if scheme == SchemeType::Shuangpin {
            let matcher = ShuangpinGlideMatcher::new(&calibrated, points)?;
            let hypotheses = self.decode_shuangpin_merged(&matcher, GlideDecodeMode::Preview);
            let geom_costs: std::collections::HashMap<String, f32> = hypotheses
                .iter()
                .map(|h| (h.letters.clone(), h.cost))
                .collect();
            let profile = self.profile;
            let engine = &self.engine;
            let ranked = rank_shuangpin_by_dictionary_with_prefix(
                hypotheses,
                profile,
                prefix_syllables.as_deref(),
                |keys| engine.shuangpin_best_weights_with_context(keys, extra_context.as_deref()),
            );
            (geom_costs, ranked, false)
        } else {
            let (cleaned_external, has_real_scores) =
                sanitize_external_readings_with_scores(external_readings, external_scores);
            if !cleaned_external.is_empty() {
                let external_hyps: Vec<GlideHypothesis> = cleaned_external
                    .into_iter()
                    .map(|(letters, cost)| GlideHypothesis { letters, cost })
                    .collect();
                let ext_geom: std::collections::HashMap<String, f32> = external_hyps
                    .iter()
                    .map(|h| (h.letters.clone(), h.cost))
                    .collect();
                let engine = &self.engine;
                let calibrator = &self.glide_calibrator;
                let bonus_fn = |key: &str| {
                    let b = calibrator.word_bonus(key);
                    if has_context {
                        (b * 0.30).min(0.45)
                    } else {
                        b
                    }
                };
                let opts = GlideRankOptions {
                    prefix_syllables: prefix_syllables.as_deref(),
                    fuzzy,
                    word_bonus: Some(&bonus_fn),
                    source: if has_real_scores {
                        GlideRankSource::ExternalScored
                    } else {
                        GlideRankSource::Geometric
                    },
                    lm_scale: calibrator.adaptive_lm_scale_for_posture(keyboard.resolved_posture()),
                    max_splits: 4,
                    collinear_fast_pass_onsets: None,
                };
                let ranked = rank_by_dictionary_with_options(external_hyps, &opts, |keys| {
                    engine.quanpin_best_weights_with_context(keys, extra_context.as_deref())
                });
                (ext_geom, ranked, has_real_scores)
            } else {
                let profile_on = crate::pinyin::glide::glide_profile_enabled();
                let m_t0 = profile_on.then(std::time::Instant::now);
                let kb_fp =
                    crate::pinyin::glide::stream_cache::keyboard_fingerprint(&calibrated);
                let (matcher, reused) = GlideMatcher::new_with_incremental(
                    &calibrated,
                    points,
                    kb_fp,
                    self.glide_preview_cache.incremental(),
                )?;
                if let Some(t0) = m_t0 {
                    crate::pinyin::glide::with_glide_profile_mut(|p| {
                        p.matcher_ms += t0.elapsed().as_secs_f64() * 1000.0;
                    });
                }
                let hypotheses = self.decode_quanpin_merged(&matcher, GlideDecodeMode::Preview);
                self.glide_preview_cache
                    .store_incremental(matcher.export_incremental_state(kb_fp), reused);
                let geom_costs: std::collections::HashMap<String, f32> = hypotheses
                    .iter()
                    .map(|h| (h.letters.clone(), h.cost))
                    .collect();
                let engine = &self.engine;
                let calibrator = &self.glide_calibrator;
                let bonus_fn = |key: &str| {
                    let b = calibrator.word_bonus(key);
                    if has_context {
                        (b * 0.30).min(0.45)
                    } else {
                        b
                    }
                };
                let opts = GlideRankOptions {
                    prefix_syllables: prefix_syllables.as_deref(),
                    fuzzy,
                    word_bonus: Some(&bonus_fn),
                    source: GlideRankSource::Geometric,
                    lm_scale: calibrator.adaptive_lm_scale_for_posture(keyboard.resolved_posture()),
                    max_splits: 4,
                    collinear_fast_pass_onsets: Some(&|syls| {
                        matcher.collinear_fast_pass_onset_count(syls)
                    }),
                };
                let d_t0 = profile_on.then(std::time::Instant::now);
                let ranked = rank_by_dictionary_with_options(hypotheses, &opts, |keys| {
                    engine.quanpin_best_weights_with_context(keys, extra_context.as_deref())
                });
                if let Some(t0) = d_t0 {
                    crate::pinyin::glide::with_glide_profile_mut(|p| {
                        p.dict_rank_ms += t0.elapsed().as_secs_f64() * 1000.0;
                    });
                }
                (geom_costs, ranked, false)
            }
        };
        const PREVIEW_LIMIT: usize = 9;
        // 连续多笔全拼滑行预览：复用 2–6 笔全局词网格（拖动预览跳过神经推理以保帧率，与九键同策略）。
        if self.has_composition() && scheme == SchemeType::Quanpin {
            let curr_alts: Vec<(String, f32)> = ranked
                .iter()
                .take(MAX_LATTICE_ALTERNATIVES)
                .map(|h| {
                    let g = geom_costs.get(&h.letters).copied().unwrap_or(h.cost);
                    (h.letters.clone(), g)
                })
                .collect();
            if let Some(trial) = self.extract_pure_quanpin_lattice_segments(Some(&curr_alts)) {
                let lattice_res = self.run_quanpin_multi_stroke_lattice(&trial, PREVIEW_LIMIT, false);
                if let Some(best_path) = lattice_res.first() {
                    // 26 键连续滑行实时预览读音返回当前这一笔的解码读音（保持与单笔预览契约一致），
                    // 候选词列表则直接展示多笔词网格回溯拼接后的整句/跨笔整词结果。
                    let reading = best_path
                        .stroke_spellings
                        .last()
                        .cloned()
                        .unwrap_or_else(|| best_path.row.canonical_pinyin.to_string());
                    let words: Vec<String> = lattice_res
                        .into_iter()
                        .map(|item| item.row.word.to_string())
                        .collect();
                    return Some((reading, words));
                }
            }
        }
        if let Some(outcome) = self.rerank_single_stroke_for_display(
            scheme,
            &ranked,
            fuzzy,
            extra_context.as_deref(),
            external_scored,
            false,
        ) {
            let reading = outcome
                .candidates
                .first()
                .filter(|row| complete_glide_candidate(scheme, row, &outcome.chosen_reading, fuzzy))
                .map(|row| row.canonical_pinyin.to_string())
                .filter(|r| !r.is_empty())
                .unwrap_or_else(|| rows_reading_hint(&outcome.chosen_reading, &ranked));
            let words: Vec<String> = outcome
                .candidates
                .into_iter()
                .take(PREVIEW_LIMIT)
                .map(|row| row.word.to_string())
                .collect();
            return Some((reading, words));
        }
        let best = ranked.first()?;
        let rows = self
            .engine
            .query_raw_candidates(&best.letters, &best.letters);
        let reading = rows
            .first()
            .filter(|row| complete_glide_candidate(scheme, row, &best.letters, fuzzy))
            .map(|row| row.canonical_pinyin.to_string())
            .filter(|r| !r.is_empty())
            .unwrap_or_else(|| rows_reading_hint(&best.letters, &ranked));
        let mut words = Vec::with_capacity(PREVIEW_LIMIT);
        for row in rows {
            if !words.iter().any(|w: &String| w == row.word.as_ref()) {
                words.push(row.word.to_string());
                if words.len() >= PREVIEW_LIMIT {
                    break;
                }
            }
        }
        Some((reading, words))
    }

    /// 只读评测辅助：用与 `glide` 同源的 `decode_quanpin_merged` 生成有界全拼读音假设，
    /// 并输出原始假设 `(读音, 几何代价, anchor_dp 分数)` 与按不同 `alpha` 调整 `cost - alpha * anchor_dp`
    /// 后经 `rank_by_dictionary_with_options` 得到的读音排序；不改变任何组字、上下文或学习状态。
    pub(crate) fn eval_quanpin_anchor_dp_rerank(
        &mut self,
        keyboard: &GlideKeyboard,
        points: &[GlidePoint],
        alphas: &[f32],
    ) -> (Vec<(String, f32, f64)>, Vec<(f32, Vec<(String, f32)>)>) {
        let calibrated = self.glide_calibrator.apply(keyboard);
        let Some(matcher) = GlideMatcher::new(&calibrated, points) else {
            return (Vec::new(), Vec::new());
        };
        let fuzzy = self.engine.fuzzy_pinyin_options();
        let (extra_context, prefix_syllables) = self.active_glide_context();
        let has_context =
            !self.engine.rescoring_context().trim().is_empty() || extra_context.is_some();
        let hypotheses = self.decode_quanpin_merged(&matcher, GlideDecodeMode::Final);
        let mut anchor_scorer = crate::pinyin::glide::anchor_dp::AnchorDpScorer::new(
            &calibrated,
            points,
            crate::pinyin::glide::anchor_dp::AnchorDpWeights::default(),
        );
        let raw_with_anchor: Vec<(String, f32, f64)> = hypotheses
            .iter()
            .map(|h| {
                let g = anchor_scorer
                    .as_mut()
                    .map_or(0.0, |s| s.score_reading(&h.letters));
                (h.letters.clone(), h.cost, g)
            })
            .collect();
        let mut per_alpha = Vec::with_capacity(alphas.len());
        for &alpha in alphas {
            let adjusted: Vec<GlideHypothesis> = raw_with_anchor
                .iter()
                .map(|(letters, cost, g)| GlideHypothesis {
                    letters: letters.clone(),
                    cost: *cost - alpha * (*g as f32),
                })
                .collect();
            let engine = &self.engine;
            let calibrator = &self.glide_calibrator;
            let bonus_fn = |key: &str| {
                let b = calibrator.word_bonus(key);
                if has_context {
                    (b * 0.30).min(0.45)
                } else {
                    b
                }
            };
            let opts = GlideRankOptions {
                prefix_syllables: prefix_syllables.as_deref(),
                fuzzy,
                word_bonus: Some(&bonus_fn),
                source: GlideRankSource::Geometric,
                lm_scale: calibrator.adaptive_lm_scale_for_posture(keyboard.resolved_posture()),
                max_splits: 0,
                collinear_fast_pass_onsets: Some(&|syls| {
                    matcher.collinear_fast_pass_onset_count(syls)
                }),
            };
            let ranked = rank_by_dictionary_with_options(adjusted, &opts, |keys| {
                engine.quanpin_best_weights_with_context(keys, extra_context.as_deref())
            });
            per_alpha.push((
                alpha,
                ranked.into_iter().map(|h| (h.letters, h.cost)).collect(),
            ));
        }
        (raw_with_anchor, per_alpha)
    }

    /// 只读离线评测诊断：返回当前单笔全拼读音池全部候选的原始几何/词典排序与几何分量（供切角局部转折对照实验）。
    pub(crate) fn eval_quanpin_pool_features(
        &mut self,
        keyboard: &GlideKeyboard,
        points: &[GlidePoint],
    ) -> Vec<serde_json::Value> {
        let calibrated = self.glide_calibrator.apply(keyboard);
        let Some(matcher) = GlideMatcher::new(&calibrated, points) else {
            return Vec::new();
        };
        let fuzzy = self.engine.fuzzy_pinyin_options();
        let (extra_context, prefix_syllables) = self.active_glide_context();
        let has_context =
            !self.engine.rescoring_context().trim().is_empty() || extra_context.is_some();
        let hypotheses = self.decode_quanpin_merged(&matcher, GlideDecodeMode::Final);
        let geom_costs: std::collections::HashMap<String, f32> = hypotheses
            .iter()
            .map(|h| (h.letters.clone(), h.cost))
            .collect();
        let engine = &self.engine;
        let calibrator = &self.glide_calibrator;
        let bonus_fn = |key: &str| {
            let b = calibrator.word_bonus(key);
            if has_context {
                (b * 0.30).min(0.45)
            } else {
                b
            }
        };
        let opts = GlideRankOptions {
            prefix_syllables: prefix_syllables.as_deref(),
            fuzzy,
            word_bonus: Some(&bonus_fn),
            source: GlideRankSource::Geometric,
            lm_scale: calibrator.adaptive_lm_scale_for_posture(keyboard.resolved_posture()),
            max_splits: 0,
            collinear_fast_pass_onsets: Some(&|syls| matcher.collinear_fast_pass_onset_count(syls)),
        };
        let ranked = rank_by_dictionary_with_options(hypotheses.clone(), &opts, |keys| {
            engine.quanpin_best_weights_with_context(keys, extra_context.as_deref())
        });
        let ranked_cost: std::collections::HashMap<String, f32> =
            ranked.iter().map(|h| (h.letters.clone(), h.cost)).collect();
        hypotheses
            .iter()
            .map(|h| {
                let geom = geom_costs.get(&h.letters).copied().unwrap_or(h.cost);
                let mut obj = serde_json::json!({
                    "reading": h.letters,
                    "geom_cost": geom,
                    "ranked_cost": ranked_cost.get(&h.letters).copied(),
                    "dict_discount": ranked_cost.get(&h.letters).map(|r| geom - *r),
                });
                obj["geometry"] = matcher
                    .geometry_diag(&h.letters, GlideDecodeMode::Final)
                    .unwrap_or(serde_json::Value::Null);
                obj
            })
            .collect()
    }

    /// 只读离线评测诊断：输出指定目标读音/候选在单笔全拼滑行中的：
    /// 读音池各候选的几何代价、词典折扣与排序名次，以及目标的轨迹对齐、转折附近几何分量、
    /// 词典重排前后的读音/汉字名次（合并前候选由跨拼音重排返回，合并后名次由评测程序对最终快照读取）。
    /// 不改动组字文本、选择或学习状态，仅可能填充确定性缓存。
    pub(crate) fn eval_quanpin_stroke_diagnostics(
        &mut self,
        keyboard: &GlideKeyboard,
        points: &[GlidePoint],
        expected_word: &str,
        expected_reading: &str,
    ) -> serde_json::Value {
        let calibrated = self.glide_calibrator.apply(keyboard);
        let Some(matcher) = GlideMatcher::new(&calibrated, points) else {
            return serde_json::json!({"error": "matcher_unavailable"});
        };
        let fuzzy = self.engine.fuzzy_pinyin_options();
        let (extra_context, prefix_syllables) = self.active_glide_context();
        let has_context =
            !self.engine.rescoring_context().trim().is_empty() || extra_context.is_some();
        let hypotheses = self.decode_quanpin_merged(&matcher, GlideDecodeMode::Final);
        let raw_with_geom: Vec<(String, f32)> = hypotheses
            .iter()
            .map(|h| (h.letters.clone(), h.cost))
            .collect();
        let geom_costs: std::collections::HashMap<String, f32> =
            raw_with_geom.iter().cloned().collect();
        let engine = &self.engine;
        let calibrator = &self.glide_calibrator;
        let bonus_fn = |key: &str| {
            let b = calibrator.word_bonus(key);
            if has_context {
                (b * 0.30).min(0.45)
            } else {
                b
            }
        };
        let opts = GlideRankOptions {
            prefix_syllables: prefix_syllables.as_deref(),
            fuzzy,
            word_bonus: Some(&bonus_fn),
            source: GlideRankSource::Geometric,
            lm_scale: calibrator.adaptive_lm_scale_for_posture(keyboard.resolved_posture()),
            max_splits: 0,
            collinear_fast_pass_onsets: Some(&|syls| matcher.collinear_fast_pass_onset_count(syls)),
        };
        let ranked = rank_by_dictionary_with_options(hypotheses, &opts, |keys| {
            engine.quanpin_best_weights_with_context(keys, extra_context.as_deref())
        });
        let reading_row = |reading: &str, geom: f32, ranked_cost: f32| -> serde_json::Value {
            serde_json::json!({
                "reading": reading,
                "geom_cost": geom,
                "ranked_cost": ranked_cost,
                "dict_discount": geom - ranked_cost,
            })
        };
        let reading_rank = ranked
            .iter()
            .position(|h| h.letters == expected_reading)
            .map(|i| i + 1);
        let top1_reading = ranked
            .first()
            .map(|h| h.letters.clone())
            .unwrap_or_default();
        let top1_reading_geom = geom_costs.get(&top1_reading).copied();
        let top1_reading_ranked_cost = ranked.first().map(|h| h.cost);
        let target_geom = geom_costs.get(expected_reading).copied();
        let target_ranked_cost = ranked
            .iter()
            .find(|h| h.letters == expected_reading)
            .map(|h| h.cost);
        let diag_for = |reading: &str, matcher: &GlideMatcher| -> serde_json::Value {
            matcher
                .geometry_diag(reading, GlideDecodeMode::Final)
                .unwrap_or(serde_json::Value::Null)
        };
        let target_diag = diag_for(expected_reading, &matcher);
        let top1_diag = diag_for(&top1_reading, &matcher);
        let top_readings: Vec<serde_json::Value> = ranked
            .iter()
            .take(8)
            .map(|h| {
                let geom = geom_costs.get(&h.letters).copied().unwrap_or(h.cost);
                let mut item = reading_row(&h.letters, geom, h.cost);
                item["geometry"] = diag_for(&h.letters, &matcher);
                item
            })
            .collect();

        let batches = self.collect_single_stroke_batches(
            SchemeType::Quanpin,
            &ranked,
            Some(&geom_costs),
            fuzzy,
        );
        let outcome = self.run_cross_pinyin_rerank(
            SchemeType::Quanpin,
            &batches,
            extra_context.as_deref(),
            false,
            true,
        );
        let (chosen_reading, pre_merge_words, pre_merge_rank, has_secondary) = match outcome {
            Some(outcome) => {
                let pre_merge_rank = outcome
                    .candidates
                    .iter()
                    .position(|row| row.word.as_ref() == expected_word)
                    .map(|i| i + 1);
                let words: Vec<String> = outcome
                    .candidates
                    .iter()
                    .take(8)
                    .map(|row| row.word.to_string())
                    .collect();
                (
                    Some(outcome.chosen_reading),
                    words,
                    pre_merge_rank,
                    outcome.has_secondary_candidates,
                )
            }
            None => (None, Vec::new(), None, false),
        };
        let chosen_diag = chosen_reading
            .as_deref()
            .map(|r| diag_for(r, &matcher))
            .unwrap_or(serde_json::Value::Null);
        serde_json::json!({
            "expected_word": expected_word,
            "expected_reading": expected_reading,
            "reading_rank": reading_rank,
            "top1_reading": top1_reading,
            "top1_reading_row": top1_reading_geom
                .zip(top1_reading_ranked_cost)
                .map(|(g, r)| reading_row(&top1_reading, g, r)),
            "target_reading_row": target_geom
                .zip(target_ranked_cost)
                .map(|(g, r)| reading_row(expected_reading, g, r)),
            "target_geometry": target_diag,
            "top1_reading_geometry": top1_diag,
            "chosen_reading": chosen_reading,
            "chosen_reading_geometry": chosen_diag,
            "top_readings": top_readings,
            "pre_merge_words": pre_merge_words,
            "pre_merge_hanzi_rank": pre_merge_rank,
            "pre_merge_has_secondary": has_secondary,
        })
    }

    #[cfg(test)]
    pub(crate) fn glide_preview_cache_stats(
        &self,
    ) -> crate::pinyin::glide::stream_cache::PreviewCacheStats {
        self.glide_preview_cache.stats()
    }

    pub(super) fn glide(
        &mut self,
        keyboard: &GlideKeyboard,
        points: &[GlidePoint],
        external_readings: &[String],
        external_scores: &[f32],
    ) -> KeyResult {
        // 滑行整笔提交期间启用轻量词网格（不逐列冷跑 ONNX BeamModel、不按 sentence_pool 膨胀 N-best、不跑点按纠错整句），
        // 退出时无条件恢复，确保普通逐键点按行为与缓存 100% 不受影响。
        self.engine.set_glide_fast_lattice(true);
        let result = self.glide_inner(keyboard, points, external_readings, external_scores);
        self.engine.set_glide_fast_lattice(false);
        result
    }

    fn glide_inner(
        &mut self,
        keyboard: &GlideKeyboard,
        points: &[GlidePoint],
        external_readings: &[String],
        external_scores: &[f32],
    ) -> KeyResult {
        self.glide_preview_cache.clear();
        self.exit_date_time_menu();
        if self.local_mode != LocalInputMode::None {
            return KeyResult::unhandled();
        }
        if self.dedicated_english {
            let calibrated = self.glide_calibrator.apply(keyboard);
            let Some(matcher) = GlideMatcher::new(&calibrated, points) else {
                return KeyResult::unhandled();
            };
            let mut english = self.decode_english_words(&matcher, GlideDecodeMode::Final);
            if english.is_empty() {
                return KeyResult::unhandled();
            }
            english.sort_by(|a, b| {
                a.2.total_cmp(&b.2)
                    .then_with(|| b.1.weight.cmp(&a.1.weight))
                    .then_with(|| a.1.word.cmp(&b.1.word))
            });
            let best_cost = english[0].2;
            let ceiling = best_cost + 10.0;
            let mut rows = Vec::new();
            for (_, row, cost) in english {
                if cost <= ceiling && !rows.iter().any(|other: &WordItem| other.word == row.word) {
                    rows.push(row);
                    if rows.len() == ranking::CANDIDATE_LIMIT {
                        break;
                    }
                }
            }
            let Some(best_word) = rows.first().map(|r| r.word.to_string()) else {
                return KeyResult::unhandled();
            };
            self.invalidate_online_requests();
            self.dedicated_english_preedit = best_word;
            self.dedicated_english_candidates = rows;
            self.caret = None;
            return KeyResult::handled();
        }
        let scheme = self.scheme();
        if !matches!(scheme, SchemeType::Quanpin | SchemeType::Shuangpin) {
            return KeyResult::unhandled();
        }
        // 一笔滑行写进组字，与键入字母一样先退出整句改字。
        let had_composition = self.has_composition();
        self.leave_conversion();
        let fuzzy = self.engine.fuzzy_pinyin_options();
        let calibrated = self.glide_calibrator.apply(keyboard);
        let (extra_context, prefix_syllables) = self.active_glide_context();
        let has_context = !self.engine.rescoring_context().trim().is_empty() || extra_context.is_some();
        let prefix_before_glide = had_composition.then(|| self.raw_with_cases().to_owned());
        let mut effective_points = points;
        let (mut geom_costs, mut ranked, external_scored) = if scheme == SchemeType::Shuangpin {
            if let Some(matcher) = ShuangpinGlideMatcher::new(&calibrated, points) {
                let hypotheses = self.decode_shuangpin_merged(&matcher, GlideDecodeMode::Final);
                let geom_costs: std::collections::HashMap<String, f32> = hypotheses
                    .iter()
                    .map(|h| (h.letters.clone(), h.cost))
                    .collect();
                let profile = self.profile;
                let engine = &self.engine;
                let ranked = rank_shuangpin_by_dictionary_with_prefix(
                    hypotheses,
                    profile,
                    prefix_syllables.as_deref(),
                    |keys| engine.shuangpin_best_weights_with_context(keys, extra_context.as_deref()),
                );
                (geom_costs, ranked, false)
            } else {
                (std::collections::HashMap::new(), Vec::new(), false)
            }
        } else {
            let (cleaned_external, has_real_scores) =
                sanitize_external_readings_with_scores(external_readings, external_scores);
            if !cleaned_external.is_empty() {
                let external_hyps: Vec<GlideHypothesis> = cleaned_external
                    .into_iter()
                    .map(|(letters, cost)| GlideHypothesis { letters, cost })
                    .collect();
                let ext_geom: std::collections::HashMap<String, f32> = external_hyps
                    .iter()
                    .map(|h| (h.letters.clone(), h.cost))
                    .collect();
                let mut has_any_known = false;
                let ranked_external = {
                    let engine = &self.engine;
                    let calibrator = &self.glide_calibrator;
                    let bonus_fn = |key: &str| {
                        let b = calibrator.word_bonus(key);
                        if has_context {
                            (b * 0.30).min(0.45)
                        } else {
                            b
                        }
                    };
                    let opts = GlideRankOptions {
                        prefix_syllables: prefix_syllables.as_deref(),
                        fuzzy,
                        word_bonus: Some(&bonus_fn),
                        source: if has_real_scores {
                            GlideRankSource::ExternalScored
                        } else {
                            GlideRankSource::Geometric
                        },
                        lm_scale: calibrator.adaptive_lm_scale_for_posture(keyboard.resolved_posture()),
                        max_splits: 0,
                        collinear_fast_pass_onsets: None,
                    };
                    rank_by_dictionary_with_options(external_hyps, &opts, |keys| {
                        let weights = engine
                            .quanpin_best_weights_with_context(keys, extra_context.as_deref());
                        has_any_known = !weights.is_empty();
                        weights
                    })
                };
                // 若词典权重表已命中外部读音，直接复用排序结果（零额外 `query_raw_candidates` 开销）；
                // 仅当词典完全未命中时才惰性检查一次是否可出候选，仍无果则无缝回退内置几何解码，绝不清空已有组字。
                let usable = has_any_known
                    || ranked_external.first().is_some_and(|hyp| {
                        !self
                            .engine
                            .query_raw_candidates(&hyp.letters, &hyp.letters)
                            .is_empty()
                    });
                if usable {
                    (ext_geom, ranked_external, has_real_scores)
                } else if let Some(matcher) = GlideMatcher::new(&calibrated, points) {
                    let hypotheses = self.decode_quanpin_merged(&matcher, GlideDecodeMode::Final);
                    let geom_costs: std::collections::HashMap<String, f32> = hypotheses
                        .iter()
                        .map(|h| (h.letters.clone(), h.cost))
                        .collect();
                    let engine = &self.engine;
                    let calibrator = &self.glide_calibrator;
                    let bonus_fn = |key: &str| {
                        let b = calibrator.word_bonus(key);
                        if has_context {
                            (b * 0.30).min(0.45)
                        } else {
                            b
                        }
                    };
                    let opts = GlideRankOptions {
                        prefix_syllables: prefix_syllables.as_deref(),
                        fuzzy,
                        word_bonus: Some(&bonus_fn),
                        source: GlideRankSource::Geometric,
                        lm_scale: calibrator.adaptive_lm_scale_for_posture(keyboard.resolved_posture()),
                        max_splits: 0,
                        collinear_fast_pass_onsets: Some(&|syls| {
                            matcher.collinear_fast_pass_onset_count(syls)
                        }),
                    };
                    let ranked = rank_by_dictionary_with_options(hypotheses, &opts, |keys| {
                        engine.quanpin_best_weights_with_context(keys, extra_context.as_deref())
                    });
                    (geom_costs, ranked, false)
                } else {
                    (std::collections::HashMap::new(), Vec::new(), false)
                }
            } else {
                let profile_on = crate::pinyin::glide::glide_profile_enabled();
                let m_t0 = profile_on.then(std::time::Instant::now);
                let matcher_opt = GlideMatcher::new(&calibrated, points);
                if let Some(t0) = m_t0 {
                    crate::pinyin::glide::with_glide_profile_mut(|p| {
                        p.matcher_ms += t0.elapsed().as_secs_f64() * 1000.0;
                    });
                }
                if let Some(matcher) = matcher_opt {
                    let hypotheses = self.decode_quanpin_merged(&matcher, GlideDecodeMode::Final);
                    let geom_costs: std::collections::HashMap<String, f32> = hypotheses
                        .iter()
                        .map(|h| (h.letters.clone(), h.cost))
                        .collect();
                    let engine = &self.engine;
                    let calibrator = &self.glide_calibrator;
                    let bonus_fn = |key: &str| {
                        let b = calibrator.word_bonus(key);
                        if has_context {
                            (b * 0.30).min(0.45)
                        } else {
                            b
                        }
                    };
                    let opts = GlideRankOptions {
                        prefix_syllables: prefix_syllables.as_deref(),
                        fuzzy,
                        word_bonus: Some(&bonus_fn),
                        source: GlideRankSource::Geometric,
                        lm_scale: calibrator.adaptive_lm_scale_for_posture(keyboard.resolved_posture()),
                        max_splits: 0,
                        collinear_fast_pass_onsets: Some(&|syls| {
                            matcher.collinear_fast_pass_onset_count(syls)
                        }),
                    };
                    let d_t0 = profile_on.then(std::time::Instant::now);
                    let ranked = rank_by_dictionary_with_options(hypotheses, &opts, |keys| {
                        engine.quanpin_best_weights_with_context(keys, extra_context.as_deref())
                    });
                    if let Some(t0) = d_t0 {
                        crate::pinyin::glide::with_glide_profile_mut(|p| {
                            p.dict_rank_ms += t0.elapsed().as_secs_f64() * 1000.0;
                        });
                    }
                    (geom_costs, ranked, false)
                } else {
                    (std::collections::HashMap::new(), Vec::new(), false)
                }
            }
        };
        let prev_stroke_spelling = self
            .glide_lattice
            .as_deref()
            .and_then(GlideStrokeLattice::last_stroke)
            .map(|s| s.chosen_spelling.clone());
        if ranked.is_empty()
            && crate::pinyin::glide::glide_tail_recovery_enabled()
            && scheme == SchemeType::Quanpin
            && !had_composition
            && external_readings.is_empty()
            && keyboard.semicolon.is_none()
        {
            if let Some((end, recovered_ranked, recovered_geom_costs)) = self
                .recover_glide_tail_candidates(
                    &calibrated,
                    keyboard,
                    points,
                    extra_context.as_deref(),
                    prefix_syllables.as_deref(),
                )
            {
                ranked = recovered_ranked;
                geom_costs = recovered_geom_costs;
                effective_points = &points[..end];
            }
        }
        self.apply_rejected_penalties(&mut ranked, prev_stroke_spelling.as_deref());
        if ranked.is_empty() {
            return KeyResult::unhandled();
        }
        let points = effective_points;
        let post_t0 = crate::pinyin::glide::glide_profile_enabled().then(std::time::Instant::now);
        let (mut single_stroke_batches, single_stroke_rerank) = if !had_composition {
            crate::pinyin::glide::with_glide_profile_mut(|p| {
                p.post_path = "single_stroke";
                p.post_collect_executed = true;
                p.post_first_rerank_executed = true;
            });
            // 互不重叠拆分（任务 E1）：批次收集与首轮重排各计一次，段内数量一并记录。
            let collect_t0 = crate::pinyin::glide::glide_profile_enabled().then(std::time::Instant::now);
            let batches =
                self.collect_single_stroke_batches(scheme, &ranked, Some(&geom_costs), fuzzy);
            if let Some(t0) = collect_t0 {
                let readings = batches.len();
                let rows: usize = batches.iter().map(|b| b.rows.len()).sum();
                crate::pinyin::glide::with_glide_profile_mut(|p| {
                    p.post_collect_batches_ms += t0.elapsed().as_secs_f64() * 1000.0;
                    p.post_collect_readings += readings;
                    p.post_collect_rows += rows;
                });
            }
            let first_t0 = crate::pinyin::glide::glide_profile_enabled().then(std::time::Instant::now);
            let reranked = self.run_cross_pinyin_rerank(
                scheme,
                &batches,
                extra_context.as_deref(),
                external_scored,
                true,
            );
            if let Some(t0) = first_t0 {
                let candidates: usize = batches.iter().map(|b| b.rows.len()).sum();
                crate::pinyin::glide::with_glide_profile_mut(|p| {
                    p.post_first_rerank_ms += t0.elapsed().as_secs_f64() * 1000.0;
                    p.post_first_rerank_candidates += candidates;
                });
            }
            (batches, reranked)
        } else {
            // 续滑：单笔四段不执行（执行标记保持 false，与"实测为零"区分）；改记实际走的多笔路径。
            crate::pinyin::glide::with_glide_profile_mut(|p| {
                p.post_path = "continuation";
            });
            (Vec::new(), None)
        };
        if let Some(t0) = post_t0 {
            crate::pinyin::glide::with_glide_profile_mut(|p| {
                p.post_decode_ms += t0.elapsed().as_secs_f64() * 1000.0;
            });
        }
        // 2–6 笔纯连续全拼滑行优先走全局词网格 + 共享神经整句终审；其余（双拼/点滑混合/模糊音）沿用相邻 2 笔回溯。
        let multi_lattice = if had_composition && scheme == SchemeType::Quanpin {
            let curr_alts: Vec<(String, f32)> = ranked
                .iter()
                .take(MAX_LATTICE_ALTERNATIVES)
                .map(|h| {
                    let g = geom_costs.get(&h.letters).copied().unwrap_or(h.cost);
                    (h.letters.clone(), g)
                })
                .collect();
            if let Some(trial) = self.extract_pure_quanpin_lattice_segments(Some(&curr_alts)) {
                crate::pinyin::glide::with_glide_profile_mut(|p| {
                    p.post_multi_lattice_executed = true;
                });
                let lattice_t0 = crate::pinyin::glide::glide_profile_enabled().then(std::time::Instant::now);
                let res = self.run_quanpin_multi_stroke_lattice(&trial, 16, true);
                if let Some(t0) = lattice_t0 {
                    let candidates = res.len();
                    crate::pinyin::glide::with_glide_profile_mut(|p| {
                        p.post_multi_lattice_ms += t0.elapsed().as_secs_f64() * 1000.0;
                        p.post_multi_lattice_candidates += candidates;
                        if !res.is_empty() {
                            p.post_path = "continuation_lattice";
                        }
                    });
                }
                (!res.is_empty()).then_some(res)
            } else {
                None
            }
        } else {
            None
        };
        let backtrack = if had_composition && multi_lattice.is_none() {
            crate::pinyin::glide::with_glide_profile_mut(|p| {
                p.post_backtrack_executed = true;
            });
            let backtrack_t0 = crate::pinyin::glide::glide_profile_enabled().then(std::time::Instant::now);
            let resolved = self.resolve_cross_stroke_backtrack(
                scheme,
                &ranked,
                &geom_costs,
                extra_context.as_deref(),
            );
            if let Some(t0) = backtrack_t0 {
                crate::pinyin::glide::with_glide_profile_mut(|p| {
                    p.post_backtrack_ms += t0.elapsed().as_secs_f64() * 1000.0;
                    if resolved.is_some() {
                        p.post_path = "continuation_backtrack";
                    } else {
                        p.post_path = "continuation_other";
                    }
                });
            }
            resolved
        } else {
            None
        };
        let (chosen_best_letters, chosen_best_cost, result, effective_prefix_before_glide) =
            if let Some(ref lattice_rows) = multi_lattice {
                let best_path = &lattice_rows[0];
                let mut rewritten_prefix = String::new();
                if let Some(gl) = self.glide_lattice.as_mut() {
                    let prior_len = gl.segments.len();
                    if best_path.stroke_spellings.len() == prior_len + 1 {
                        for (idx, seg) in gl.segments.iter_mut().enumerate() {
                            if let GlideSegment::Stroke { node, .. } = seg {
                                let sp = &best_path.stroke_spellings[idx];
                                if &node.chosen_spelling != sp {
                                    if let Some(pos) =
                                        node.alternatives.iter().position(|(s, _)| s == sp)
                                    {
                                        node.chosen_index = pos;
                                    }
                                    node.chosen_spelling = sp.clone();
                                }
                            }
                        }
                    }
                    rewritten_prefix = gl.joined_raw();
                }
                let chosen_curr_sp = best_path
                    .stroke_spellings
                    .last()
                    .cloned()
                    .unwrap_or_else(|| ranked[0].letters.clone());
                let combined_text = if rewritten_prefix.is_empty() {
                    chosen_curr_sp.clone()
                } else {
                    format!("{rewritten_prefix}'{chosen_curr_sp}")
                };
                let res = self.replace_editing_text(&combined_text, combined_text.len());
                let cost = ranked
                    .iter()
                    .find(|h| h.letters == chosen_curr_sp)
                    .map_or(ranked[0].cost, |h| h.cost);
                (chosen_curr_sp, cost, res, Some(rewritten_prefix))
            } else if let Some((new_prev_idx, new_prev_sp, chosen_curr_sp)) = backtrack {
                let mut rewritten_prefix = String::new();
                if let Some(lattice) = self.glide_lattice.as_mut() {
                    if let Some(prev) = lattice.last_stroke_mut() {
                        prev.chosen_index = new_prev_idx;
                        prev.chosen_spelling = new_prev_sp;
                    }
                    rewritten_prefix = lattice.joined_raw();
                }
                let combined_text = format!("{rewritten_prefix}'{chosen_curr_sp}");
                let res = self.replace_editing_text(&combined_text, combined_text.len());
                let cost = ranked
                    .iter()
                    .find(|h| h.letters == chosen_curr_sp)
                    .map_or(ranked[0].cost, |h| h.cost);
                (chosen_curr_sp, cost, res, Some(rewritten_prefix))
            } else if let Some(ref reranked) = single_stroke_rerank {
                let best_letters = reranked.chosen_reading.clone();
                let best_cost = ranked
                    .iter()
                    .find(|h| h.letters == best_letters)
                    .map_or(ranked[0].cost, |h| h.cost);
                let res = self.insert_glide_letters(&best_letters);
                (best_letters, best_cost, res, prefix_before_glide)
            } else {
                let best_letters = ranked[0].letters.clone();
                let best_cost = ranked[0].cost;
                let res = self.insert_glide_letters(&best_letters);
                (best_letters, best_cost, res, prefix_before_glide)
            };
        let best = GlideHypothesis {
            letters: chosen_best_letters,
            cost: chosen_best_cost,
        };
        let ranked_iter = ranked
            .iter()
            .filter(|h| h.letters != best.letters)
            .cloned();
        if result.handled {
            self.record_glide_stroke_node(
                had_composition,
                effective_prefix_before_glide.as_deref(),
                &best.letters,
                &ranked,
                &geom_costs,
                keyboard,
                points,
                scheme == SchemeType::Shuangpin,
            );
        }
        let prefix_before_glide = effective_prefix_before_glide;
        if !had_composition && result.handled {
            // 落字后检查经 `update_mixed_candidates`（置顶、固定位、动态调频、敏感词后置）处理过的权威候选：
            // 仅当权威头部与单笔批次发生置顶/调频变化时才重跑重排，否则直接复用首轮（含神经 PMI）结果避免重复推理。
            let base_candidates = self.candidates().to_vec();
            let authoritative_rows: Vec<WordItem> = base_candidates
                .iter()
                .filter(|row| complete_glide_candidate(scheme, row, &best.letters, fuzzy))
                .cloned()
                .collect();
            let head_changed = if let Some(batch) = single_stroke_batches
                .iter()
                .find(|b| b.reading == best.letters)
            {
                let has_pin = authoritative_rows
                    .iter()
                    .take(4)
                    .any(|r| r.fixed_position == 1);
                let order_diff = authoritative_rows
                    .iter()
                    .take(4)
                    .map(|r| r.word.as_ref())
                    .ne(batch.rows.iter().take(4).map(|r| r.word.as_ref()));
                !authoritative_rows.is_empty() && (has_pin || order_diff)
            } else {
                false
            };
            let final_rerank = if head_changed {
                if let Some(batch) = single_stroke_batches
                    .iter_mut()
                    .find(|b| b.reading == best.letters)
                {
                    batch.rows = authoritative_rows;
                }
                crate::pinyin::glide::with_glide_profile_mut(|p| {
                    p.post_second_rerank_executed = true;
                    p.post_second_rerank = true;
                });
                let second_t0 = crate::pinyin::glide::glide_profile_enabled().then(std::time::Instant::now);
                let reranked = self.run_cross_pinyin_rerank(
                    scheme,
                    &single_stroke_batches,
                    extra_context.as_deref(),
                    external_scored,
                    true,
                );
                if let Some(t0) = second_t0 {
                    let candidates: usize = single_stroke_batches.iter().map(|b| b.rows.len()).sum();
                    crate::pinyin::glide::with_glide_profile_mut(|p| {
                        p.post_second_rerank_ms += t0.elapsed().as_secs_f64() * 1000.0;
                        p.post_second_rerank_candidates += candidates;
                    });
                }
                reranked
            } else {
                single_stroke_rerank
            };
            if let Some(reranked) = final_rerank {
                let merge_t0 = crate::pinyin::glide::glide_profile_enabled().then(std::time::Instant::now);
                let complete_count = reranked.candidates.len();
                let mut merged = reranked.candidates;
                for row in &base_candidates {
                    if !merged.iter().any(|existing| existing.word == row.word) {
                        merged.push(row.clone());
                    }
                }
                let reordered_head = merged
                    .iter()
                    .zip(base_candidates.iter())
                    .take(8)
                    .any(|(a, b)| a.word != b.word);
                let merged_total = merged.len();
                let wrote = reranked.has_secondary_candidates || reordered_head;
                if wrote {
                    // 纯中文滑行保留常规标点顶字与失焦上屏语义，不设置仅限中英混滑使用的 `glide_selection_pending`。
                    self.set_glide_candidates(best.letters, merged, 0..complete_count);
                }
                if let Some(t0) = merge_t0 {
                    crate::pinyin::glide::with_glide_profile_mut(|p| {
                        p.post_merge_ms += t0.elapsed().as_secs_f64() * 1000.0;
                        p.post_merge_candidates += merged_total;
                        p.post_merge_executed = true;
                    });
                }
            }
        } else if had_composition && result.handled {
            if let Some(lattice_rows) = multi_lattice {
                let combined_best = self.raw_with_cases().to_owned();
                let base_candidates = self.candidates().to_vec();
                let mut merged: Vec<WordItem> =
                    Vec::with_capacity(lattice_rows.len() + base_candidates.len());
                for item in lattice_rows {
                    if !merged.iter().any(|existing| existing.word == item.row.word) {
                        merged.push(item.row);
                    }
                }
                let complete_count = merged.len();
                for row in &base_candidates {
                    if !merged.iter().any(|existing| existing.word == row.word) {
                        merged.push(row.clone());
                    }
                }
                self.set_glide_candidates(combined_best, merged, 0..complete_count);
            } else if let Some(prefix_raw) = prefix_before_glide.filter(|p| !p.is_empty()) {
                // 双拼或点按+滑行混合续滑：将代价接近的次优读音拼上原前缀后的高频整词前置到 1..2 位，减少续滑微偏时的整段重打。
                let combined_best = self.raw_with_cases().to_owned();
                let mut merged = self.candidates().to_vec();
                let insert_start = merged.len().min(1);
                let mut insert_at = insert_start;
                let mut added_secondary = false;
                for alt in ranked_iter
                    .filter(|alt| alt.letters != best.letters && alt.cost <= best.cost + 3.5)
                    .take(2)
                {
                    let combined_alt = if prefix_raw.ends_with('\'') {
                        format!("{prefix_raw}{}", alt.letters)
                    } else {
                        format!("{prefix_raw}'{}", alt.letters)
                    };
                    if let Some(mut top) = self
                        .engine
                        .query_raw_candidates(&combined_alt, &combined_alt)
                        .into_iter()
                        .find(|row| complete_glide_candidate(scheme, row, &combined_alt, fuzzy))
                    {
                        if !merged.iter().any(|existing| existing.word == top.word) {
                            if !top.source.is_dictionary() {
                                top.source = CandidateSource::Generated;
                            }
                            merged.insert(insert_at, top);
                            insert_at += 1;
                            added_secondary = true;
                        }
                    }
                }
                if added_secondary {
                    self.set_glide_candidates(combined_best, merged, insert_start..insert_at);
                }
            }
        }
        result
    }

    /// 把 `letters`（小写、非空）写到光标处。新组字的第一个字母按打字的方式输入，所以它的开始和打字时一样；滑进已有组字时，凡是挨着其他字母的一侧都加 `'` 隔开，两次滑行不会被读成一个音节（先 `xi` 再 `an` 仍是 `xi'an`）。
    fn insert_glide_letters(&mut self, letters: &str) -> KeyResult {
        let Some((&first, rest)) = letters.as_bytes().split_first() else {
            return KeyResult::unhandled();
        };
        if !self.has_composition() {
            // 空组字常规全拼/双拼多字母滑行直走 `replace_editing_text`，跳过先用首字母跑一次完整单字母 SQLite 查询再被立刻覆盖的浪费；
            // 仅同步完成与 `handle_character` 等价的前置状态清理。
            let can_fast_insert = !rest.is_empty()
                && !self.dedicated_english
                && self.local_mode == LocalInputMode::None
                && self.conversion.is_none()
                && self.caret.is_none()
                && self.helpcode_entry.is_none()
                && self.helpcode_trigger_key != Some(first)
                && matches!(self.scheme(), SchemeType::Quanpin | SchemeType::Shuangpin)
                && letters.bytes().all(|b| b.is_ascii_lowercase() || b == b';')
                && (self.scheme() == SchemeType::Quanpin
                    || !letters.contains(';')
                    || self.profile.uses_semicolon_key());
            if can_fast_insert {
                self.punctuation.clear_quote_undo();
                self.exit_date_time_menu();
                self.pending_touch = None;
                self.uppercase_passthrough = false;
                if self.chain.previous.is_some() && self.chain.paused(self.steady_now()) {
                    self.chain.reset();
                }
                return self.replace_editing_text(letters, letters.len());
            }
            let typed = self.handle_character(first, false);
            if !typed.handled || rest.is_empty() {
                return typed;
            }
            let text = {
                let current = self.raw_with_cases();
                let mut text = String::with_capacity(current.len() + rest.len());
                text.push_str(current);
                text.push_str(&letters[1..]);
                text
            };
            let caret = text.len();
            return self.replace_editing_text(&text, caret);
        }
        let caret = self.caret_position();
        let (text, new_caret) = {
            let current = self.raw_with_cases();
            let left_separator = caret > 0 && !current[..caret].ends_with('\'');
            let right_separator = caret < current.len() && !current[caret..].starts_with('\'');
            let inserted_len =
                letters.len() + usize::from(left_separator) + usize::from(right_separator);
            let mut text = String::with_capacity(current.len() + inserted_len);
            text.push_str(&current[..caret]);
            if left_separator {
                text.push('\'');
            }
            text.push_str(letters);
            if right_separator {
                text.push('\'');
            }
            text.push_str(&current[caret..]);
            (text, caret + inserted_len)
        };
        self.replace_editing_text(&text, new_caret)
    }
}
