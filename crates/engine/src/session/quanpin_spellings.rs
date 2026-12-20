//! 26 键全拼候选拼音选择与展开面板临时单字/笔画筛选。
//!
//! 复用现有 `nine_key_spellings` / `choose_nine_key_spelling` / `set_nine_key_filter` 契约，
//! 零 C ABI 变更地同时覆盖两类场景：
//! 1. **滑行态**：暴露末尾 `GlideSegment::Stroke` 保存的 `alternatives` 备选读音，点选后原地更新
//!    `chosen_spelling` 并保留完整备选列表供反复切换；
//! 2. **点按全拼态**：基于当前未锁定尾段枚举合法前缀切分（如 `xian` → `xian / xi`、`meiyou` → `mei / me`）
//!    与常见易混首音节变体（如 `mei → nei`、`shi → si`），点选后插入 `'` 切分或替换首音节。

use std::collections::HashSet;
use std::sync::OnceLock;

use super::glide::GlideSegment;
use super::input::InputSession;
use crate::diagnostics;
use crate::language_dictionary;
use crate::pinyin::glide::quanpin_syllable_keys;
use crate::pinyin::syllables::intact_pinyin_list;
use crate::stroke;
use crate::types::{KeyResult, LocalInputMode, SchemeType, WordItem};

const MAX_QUANPIN_SPELLING_CHOICES: usize = 8;

/// 全部合法完整全拼音节集合（按需一次性初始化）。
fn valid_syllables() -> &'static HashSet<&'static str> {
    static SET: OnceLock<HashSet<&'static str>> = OnceLock::new();
    SET.get_or_init(|| intact_pinyin_list().iter().copied().collect())
}

/// 滑行态备选拼音条目：`(显示带分隔串, 原始拼写)`。
#[derive(Debug, Clone, PartialEq, Eq)]
enum QuanpinChoiceKind {
    /// 滑行逐段候选音节（对齐原生九键逐段锁定/原地浏览）。
    GlideSyllable(String),
    /// 点按态前缀切分或确认首音节：在 `prefix_len` 字节后插入 `'`。
    SplitPrefix(String),
    /// 点按态易混/邻键首音节替换：将 `primary_first` 替换为目标音节。
    ReplaceFirst(String),
}

#[derive(Debug, Clone)]
struct QuanpinChoice {
    display: String,
    kind: QuanpinChoiceKind,
}

/// 26 键滑行逐段锁定与原地浏览状态（对齐原生九键气泡、逐段切分与退格解锁逻辑）。
#[derive(Debug, Clone)]
pub(super) struct QuanpinGlideLockState {
    /// 本笔滑行之前的已有拼写前缀（如多笔连滑 `"wo'"` 或 `"wo"`；单笔为空）。
    prefix_raw: String,
    /// 末尾滑行节点备选读音拆成音节序列后的去重列表：`(音节列表, 原始 alt_idx)`。
    alt_syllables: Vec<(Vec<String>, usize)>,
    /// 当前笔段已逐段锁定的音节列表。
    locked: Vec<String>,
    /// 当前通过左右滑/单击「选拼音」原地浏览的未锁定段音节。
    browsing: Option<String>,
    /// 对应的 `raw_with_cases()` 快照串，防止与外部编辑错位。
    expected_raw: String,
}

/// 26 键点按态原地浏览候选拼音的快照：保留锁定前缀、原始尾段与备选列表，
/// 允许左右滑/单击循环在原列表内往返预览而不提前锁段；任意打字、退格或直接点选自动清除。
#[derive(Debug, Clone)]
pub(super) struct QuanpinBrowseState {
    locked_prefix: String,
    base_tail: String,
    primary_first_len: usize,
    choices: Vec<QuanpinChoice>,
    active_index: usize,
    expected_raw: String,
}

/// 将单笔滑行拼写拆分为音节列表（如 `xuanyuan` → `["xuan", "yuan"]`）。
fn split_glide_syllables(raw: &str) -> Vec<String> {
    if raw.is_empty() {
        return Vec::new();
    }
    if raw.contains('\'') {
        return raw
            .split('\'')
            .filter(|s| !s.is_empty())
            .map(str::to_owned)
            .collect();
    }
    if let Some(first_key) = quanpin_syllable_keys(raw, 1).into_iter().next() {
        let parts: Vec<String> = first_key
            .split('\'')
            .filter(|s| !s.is_empty())
            .map(str::to_owned)
            .collect();
        if !parts.is_empty() {
            return parts;
        }
    }
    vec![raw.to_owned()]
}

/// 将 `prefix_raw`（前序笔段/点按前缀）按可读音节用 `'` 规范连接。
fn format_prefix_segments(prefix_raw: &str) -> Vec<String> {
    let mut out = Vec::new();
    for piece in prefix_raw.split('\'').filter(|s| !s.is_empty()) {
        for syl in split_glide_syllables(piece) {
            if !syl.is_empty() {
                out.push(syl);
            }
        }
    }
    out
}

/// 生成单个拼音音节的常见易混/模糊音/邻键首音节变体（仅返回合法且不同于自身的音节）。
fn confusable_syllable_variants(syllable: &str) -> Vec<String> {
    let valid = valid_syllables();
    let mut out = Vec::new();
    let mut push_if_valid = |candidate: String| {
        if candidate != syllable
            && valid.contains(candidate.as_str())
            && !out.iter().any(|existing: &String| existing == &candidate)
        {
            out.push(candidate);
        }
    };

    // 声母易混与邻键对（按高频体感排序：m/n、z/zh、c/ch、s/sh、n/l、f/h、r/l）。
    const INITIAL_SWAPS: &[(&str, &str)] = &[
        ("m", "n"),
        ("n", "m"),
        ("zh", "z"),
        ("z", "zh"),
        ("ch", "c"),
        ("c", "ch"),
        ("sh", "s"),
        ("s", "sh"),
        ("n", "l"),
        ("l", "n"),
        ("f", "h"),
        ("h", "f"),
        ("r", "l"),
        ("l", "r"),
    ];
    for &(from, to) in INITIAL_SWAPS {
        if let Some(rest) = syllable.strip_prefix(from) {
            if !rest.is_empty() {
                // 避免 `zh` 被单字符 `z` 规则误切成 `zh`→`zhh`。
                if from.len() == 1
                    && (from == "z" || from == "c" || from == "s")
                    && rest.starts_with('h')
                {
                    continue;
                }
                push_if_valid(format!("{to}{rest}"));
            }
        }
    }

    // 前后鼻音互换。
    const FINAL_SWAPS: &[(&str, &str)] = &[
        ("iang", "ian"),
        ("ian", "iang"),
        ("uang", "uan"),
        ("uan", "uang"),
        ("ing", "in"),
        ("in", "ing"),
        ("eng", "en"),
        ("en", "eng"),
        ("ang", "an"),
        ("an", "ang"),
    ];
    for &(from, to) in FINAL_SWAPS {
        if let Some(stem) = syllable.strip_suffix(from) {
            if !stem.is_empty() {
                push_if_valid(format!("{stem}{to}"));
            }
        }
    }
    out
}

/// 判断切分后的剩余尾串是否合理（空、单个合法声母前缀，或能切出全拼音节）。
fn is_plausible_tail(tail: &str) -> bool {
    if tail.is_empty() {
        return true;
    }
    if tail.len() == 1 {
        return matches!(
            tail.as_bytes()[0],
            b'a' | b'b'
                | b'c'
                | b'd'
                | b'e'
                | b'f'
                | b'g'
                | b'h'
                | b'j'
                | b'k'
                | b'l'
                | b'm'
                | b'n'
                | b'o'
                | b'p'
                | b'q'
                | b'r'
                | b's'
                | b't'
                | b'w'
                | b'x'
                | b'y'
                | b'z'
        );
    }
    if !quanpin_syllable_keys(tail, 1).is_empty() {
        return true;
    }
    let valid = valid_syllables();
    let max_take = tail.len().min(6);
    for len in (1..=max_take).rev() {
        if valid.contains(&tail[..len]) {
            return true;
        }
    }
    false
}

/// 从点按全拼尾段解析当前主切分首音节。
fn resolve_primary_first<'a>(tail: &'a str, engine_seg: &str) -> Option<&'a str> {
    let valid = valid_syllables();
    let seg_tail = engine_seg.rsplit('\'').next().unwrap_or(engine_seg);
    if !seg_tail.is_empty() && tail.starts_with(seg_tail) && valid.contains(seg_tail) {
        return Some(&tail[..seg_tail.len()]);
    }
    // 当引擎把整段拆成多音节（例如 `meiyou` → `mei'you`）时，取对应尾段的首个音节。
    let seg_clean: String = engine_seg.bytes().filter(|&b| b != b'\'').map(char::from).collect();
    if let Some(pos) = seg_clean.rfind(tail) {
        let mut cursor = 0usize;
        for piece in engine_seg.split('\'').filter(|s| !s.is_empty()) {
            let next = cursor + piece.len();
            if cursor == pos && tail.starts_with(piece) && valid.contains(piece) {
                return Some(&tail[..piece.len()]);
            }
            cursor = next;
        }
    }
    if let Some(first_key) = quanpin_syllable_keys(tail, 1).first() {
        if let Some(first_syl) = first_key.split('\'').next() {
            if !first_syl.is_empty() && tail.starts_with(first_syl) && valid.contains(first_syl) {
                return Some(&tail[..first_syl.len()]);
            }
        }
    }
    let max_len = tail.len().min(6);
    (2..=max_len).rev().find_map(|len| {
        let prefix = &tail[..len];
        valid.contains(prefix).then_some(prefix)
    })
}

/// 按单字与笔画集合判断候选是否通过面板临时筛选（与 `nine_key::passes_filter` 一致）。
pub(super) fn passes_panel_filter(
    word: &str,
    single_character: bool,
    strokes: Option<&HashSet<char>>,
) -> bool {
    let mut characters = word.chars();
    let Some(first) = characters.next() else {
        return false;
    };
    if single_character && characters.next().is_some() {
        return false;
    }
    strokes.is_none_or(|texts| texts.contains(&first))
}

impl InputSession {
    /// 当前会话是否处于 26 键全拼可选拼音状态。
    pub(super) fn quanpin_spelling_picker_active(&self) -> bool {
        self.scheme() == SchemeType::Quanpin
            && self.has_composition()
            && !self.dedicated_english
            && self.local_mode == LocalInputMode::None
            && !self.caret_edit.active
            && !self.prefix_active
            && self.conversion.is_none()
    }

    pub fn panel_single_character(&self) -> bool {
        self.panel_single_character
    }

    pub fn panel_strokes(&self) -> &str {
        &self.panel_strokes
    }

    pub(super) fn panel_filter_active(&self) -> bool {
        self.panel_single_character || !self.panel_strokes.is_empty()
    }

    pub(super) fn clear_panel_filter(&mut self) {
        self.panel_single_character = false;
        self.panel_strokes.clear();
        self.panel_stroke_texts.clear();
        self.panel_unfiltered_glide = None;
    }

    /// 对给定候选列表原地应用面板临时单字/笔画筛选。
    pub(super) fn apply_panel_filter_to_rows(&self, rows: &mut Vec<WordItem>) {
        if !self.panel_filter_active() {
            return;
        }
        let strokes = (!self.panel_strokes.is_empty()).then_some(&self.panel_stroke_texts);
        rows.retain(|item| passes_panel_filter(&item.word, self.panel_single_character, strokes));
    }

    /// 当开启或关闭面板筛选时，基于 `panel_unfiltered_glide` 无损重建滑行候选与 `glide_complete_range`。
    pub(super) fn rebuild_filtered_glide_candidates(&mut self) {
        let Some((spelling, raw_rows, raw_range)) = self.panel_unfiltered_glide.as_ref() else {
            return;
        };
        if !self.panel_filter_active() {
            self.glide_candidates = Some((spelling.clone(), raw_rows.clone()));
            self.glide_complete_range = raw_range.clone();
            return;
        }
        let strokes = (!self.panel_strokes.is_empty()).then_some(&self.panel_stroke_texts);
        let mut filtered = Vec::with_capacity(raw_rows.len());
        let mut new_start = 0usize;
        let mut new_end = 0usize;
        let mut seen_start = false;
        for (idx, row) in raw_rows.iter().enumerate() {
            if idx == raw_range.start {
                new_start = filtered.len();
                seen_start = true;
            }
            if passes_panel_filter(&row.word, self.panel_single_character, strokes) {
                filtered.push(row.clone());
            }
            if idx + 1 == raw_range.end {
                new_end = filtered.len();
            }
        }
        if !seen_start {
            new_start = filtered.len();
            new_end = filtered.len();
        } else if raw_range.end > raw_rows.len() {
            new_end = filtered.len();
        }
        self.glide_candidates = Some((spelling.clone(), filtered));
        self.glide_complete_range = new_start..new_end;
    }

    /// 设置 26 键展开面板临时单字与笔画筛选（独立于全局 `single_character_only`，随组字结束自动清除）。
    pub fn set_panel_filter(&mut self, single_character: bool, strokes: &str) -> KeyResult {
        if !self.quanpin_spelling_picker_active() {
            return KeyResult::unhandled();
        }
        if strokes.len() > stroke::MAX_STROKES || !strokes.bytes().all(stroke::is_stroke) {
            return KeyResult::unhandled();
        }
        if !strokes.is_empty() && strokes != self.panel_strokes {
            let Some(texts) = self.load_panel_stroke_texts(strokes) else {
                return KeyResult::handled().with_diagnostic(Some(
                    diagnostics::LANGUAGE_DICTIONARY_UNAVAILABLE.to_string(),
                ));
            };
            self.panel_stroke_texts = texts;
        }
        if strokes.is_empty() {
            self.panel_stroke_texts.clear();
        }
        self.panel_single_character = single_character;
        self.panel_strokes = strokes.to_owned();
        self.update_mixed_candidates();
        if self.glide_candidates.is_some() {
            self.rebuild_filtered_glide_candidates();
        }
        KeyResult::handled()
    }

    fn load_panel_stroke_texts(&mut self, strokes: &str) -> Option<HashSet<char>> {
        if self.panel_stroke_dict.is_none() {
            self.panel_stroke_dict =
                language_dictionary::open_read_only(&self.panel_stroke_dictionary).ok();
        }
        let texts = self
            .panel_stroke_dict
            .as_ref()?
            .texts_with_key_prefix(strokes)
            .ok()?;
        Some(
            texts
                .iter()
                .filter_map(|text| {
                    let mut chars = text.chars();
                    let first = chars.next()?;
                    chars.next().is_none().then_some(first)
                })
                .collect(),
        )
    }

    /// 当前是否处于 26 键滑行原生九键式候选拼音交互态（顶栏直排拼音、无左侧重复预览标签）。
    pub fn quanpin_glide_spelling_active(&self) -> bool {
        if !self.quanpin_spelling_picker_active() {
            return false;
        }
        if let Some(state) = self.quanpin_glide_lock.as_ref() {
            if state.expected_raw == self.raw_with_cases() {
                return true;
            }
        }
        self.glide_lattice
            .as_deref()
            .and_then(|l| l.segments.last())
            .is_some_and(|seg| matches!(seg, GlideSegment::Stroke { .. }))
    }

    /// 26 键滑行已逐段锁定的拼音文本（含前序笔段 + 当前已锁音节，以 `'` 分隔，未锁定时为空）。
    pub fn quanpin_locked_spelling(&self) -> String {
        if !self.quanpin_glide_spelling_active() {
            return String::new();
        }
        let Some(state) = self.current_glide_lock_state() else {
            return String::new();
        };
        let mut parts = format_prefix_segments(&state.prefix_raw);
        parts.extend(state.locked.iter().cloned());
        parts.join("'")
    }

    /// 获取或从 `glide_lattice` 临时派生当前 26 键滑行逐段锁定状态。
    fn current_glide_lock_state(&self) -> Option<QuanpinGlideLockState> {
        if !self.quanpin_spelling_picker_active() {
            return None;
        }
        let raw = self.raw_with_cases();
        if let Some(state) = self.quanpin_glide_lock.as_ref() {
            if state.expected_raw == raw {
                return Some(state.clone());
            }
        }
        let lattice = self.glide_lattice.as_deref()?;
        let last_idx = lattice.segments.len().checked_sub(1)?;
        let GlideSegment::Stroke { node, separated } = &lattice.segments[last_idx] else {
            return None;
        };
        let mut prefix_raw = String::new();
        for (idx, seg) in lattice.segments[..last_idx].iter().enumerate() {
            if idx > 0 && seg.separated() {
                prefix_raw.push('\'');
            }
            prefix_raw.push_str(seg.spelling());
        }
        if last_idx > 0 && *separated {
            prefix_raw.push('\'');
        }
        let mut alt_syllables: Vec<(Vec<String>, usize)> = Vec::new();
        let mut seen = HashSet::new();
        for (alt_idx, (sp, _)) in node.alternatives.iter().enumerate() {
            let syls = split_glide_syllables(sp);
            if !syls.is_empty() && seen.insert(syls.clone()) {
                alt_syllables.push((syls, alt_idx));
            }
        }
        if alt_syllables.is_empty() {
            let fallback = split_glide_syllables(&node.chosen_spelling);
            if !fallback.is_empty() {
                alt_syllables.push((fallback, node.chosen_index));
            }
        }
        (!alt_syllables.is_empty()).then(|| QuanpinGlideLockState {
            prefix_raw,
            alt_syllables,
            locked: Vec::new(),
            browsing: None,
            expected_raw: raw.to_owned(),
        })
    }

    /// 构造基于 `locked_with_current` 的组合读音串及命中的原始 `alt_idx`。
    fn compose_glide_spelling(
        state: &QuanpinGlideLockState,
        locked_with_current: &[String],
    ) -> (String, String, Option<usize>) {
        let syls: Vec<String> = if let Some((matched, alt_idx)) = state
            .alt_syllables
            .iter()
            .find(|(alt, _)| {
                alt.len() >= locked_with_current.len()
                    && alt[..locked_with_current.len()] == *locked_with_current
            })
        {
            return (
                format!("{}{}", state.prefix_raw, matched.join("'")),
                matched.join(""),
                Some(*alt_idx),
            );
        } else {
            let base_prefix = if locked_with_current.is_empty() {
                &[][..]
            } else {
                &locked_with_current[..locked_with_current.len() - 1]
            };
            let template = state
                .alt_syllables
                .iter()
                .find(|(alt, _)| {
                    alt.len() >= base_prefix.len() && alt[..base_prefix.len()] == *base_prefix
                })
                .or_else(|| state.alt_syllables.first());
            if let Some((tmpl, _)) = template {
                let mut combined = locked_with_current.to_vec();
                if tmpl.len() > combined.len() {
                    combined.extend(tmpl[combined.len()..].iter().cloned());
                }
                combined
            } else {
                locked_with_current.to_vec()
            }
        };
        (
            format!("{}{}", state.prefix_raw, syls.join("'")),
            syls.join(""),
            None,
        )
    }

    /// 将当前 26 键滑行状态应用到 `editing_text` 并同步末尾 `GlideStrokeNode`（保留 `glide_lattice` 不销毁）。
    fn apply_quanpin_glide_state(
        &mut self,
        mut state: QuanpinGlideLockState,
        locked_with_current: &[String],
    ) -> KeyResult {
        let (updated, raw_no_sep, matched_alt_idx) =
            Self::compose_glide_spelling(&state, locked_with_current);
        if let Some(lattice) = self.glide_lattice.as_mut() {
            if let Some(GlideSegment::Stroke { node, .. }) = lattice.segments.last_mut() {
                if let Some(idx) = matched_alt_idx {
                    node.chosen_index = idx;
                }
                node.chosen_spelling = raw_no_sep;
            }
        }
        self.clear_glide_candidates();
        let res = self.replace_editing_text(&updated, updated.len());
        state.expected_raw = updated;
        self.quanpin_glide_lock = Some(state);
        res
    }

    /// 在退格/按笔退格时优先撤回 26 键滑行浏览态或最后一段已锁定音节（供重选）；返回是否已消费本次退格。
    pub fn undo_quanpin_glide_lock_or_browse(&mut self) -> bool {
        let Some(mut state) = self.quanpin_glide_lock.clone() else {
            return false;
        };
        if state.expected_raw != self.raw_with_cases() {
            self.quanpin_glide_lock = None;
            return false;
        }
        if state.browsing.take().is_some() {
            let locked = state.locked.clone();
            let _ = self.apply_quanpin_glide_state(state, &locked);
            return true;
        }
        if state.locked.pop().is_some() {
            let locked = state.locked.clone();
            let _ = self.apply_quanpin_glide_state(state, &locked);
            return true;
        }
        false
    }

    /// 构造当前 26 键全拼的候选拼音条目。
    fn build_quanpin_choices(&self) -> Vec<QuanpinChoice> {
        if !self.quanpin_spelling_picker_active() {
            return Vec::new();
        }
        if let Some(state) = self.quanpin_browse.as_ref() {
            if state.expected_raw == self.raw_with_cases() {
                return state.choices.clone();
            }
        }
        // 分支 1：滑行态（对齐原生九键逐段候选音节）。
        if let Some(state) = self.current_glide_lock_state() {
            let depth = state.locked.len();
            let matching: Vec<&(Vec<String>, usize)> = state
                .alt_syllables
                .iter()
                .filter(|(alt, _)| alt.len() > depth && alt[..depth] == state.locked[..])
                .collect();
            let pool: Vec<&(Vec<String>, usize)> = if !matching.is_empty() {
                matching
            } else {
                // 若之前因易混音替换导致无完全前缀匹配且仍处于浏览态，回退展示同深度备选。
                if state.browsing.is_some() {
                    state
                        .alt_syllables
                        .iter()
                        .filter(|(alt, _)| alt.len() > depth)
                        .collect()
                } else {
                    Vec::new()
                }
            };
            if pool.is_empty() {
                return Vec::new();
            }
            let mut choices = Vec::with_capacity(MAX_QUANPIN_SPELLING_CHOICES);
            let mut seen = HashSet::new();
            for (alt, _) in pool {
                let syl = &alt[depth];
                if seen.insert(syl.clone()) {
                    choices.push(QuanpinChoice {
                        display: syl.clone(),
                        kind: QuanpinChoiceKind::GlideSyllable(syl.clone()),
                    });
                    if choices.len() >= MAX_QUANPIN_SPELLING_CHOICES {
                        break;
                    }
                }
            }
            if let Some(first) = choices.first().map(|c| c.display.clone()) {
                for variant in confusable_syllable_variants(&first) {
                    if choices.len() >= MAX_QUANPIN_SPELLING_CHOICES {
                        break;
                    }
                    if seen.insert(variant.clone()) {
                        choices.push(QuanpinChoice {
                            display: variant.clone(),
                            kind: QuanpinChoiceKind::GlideSyllable(variant),
                        });
                    }
                }
            }
            return choices;
        }
        // 分支 2：点按全拼未锁定尾段的前缀合法切分 + 易混首音节变体。
        let raw = self.raw_with_cases();
        let tail = raw.rsplit('\'').next().unwrap_or(raw);
        if tail.len() < 2 || !tail.bytes().all(|b| b.is_ascii_lowercase()) {
            return Vec::new();
        }
        let engine_seg = self.engine.request().normalized_segmentation.as_str();
        let Some(primary_first) = resolve_primary_first(tail, engine_seg) else {
            return Vec::new();
        };
        let valid = valid_syllables();
        let mut choices = Vec::with_capacity(MAX_QUANPIN_SPELLING_CHOICES);
        let mut seen = HashSet::new();
        // 首位放当前主切分首音节（如 `meiyou` → `mei`）。
        seen.insert(primary_first.to_owned());
        choices.push(QuanpinChoice {
            display: primary_first.to_owned(),
            kind: QuanpinChoiceKind::SplitPrefix(primary_first.to_owned()),
        });
        // 其次按长度递减枚举其他合法前缀切分（如 `meiyou` → `me`、`xian` → `xi`）。
        let max_prefix = tail.len().min(6);
        for len in (2..=max_prefix).rev() {
            if choices.len() >= MAX_QUANPIN_SPELLING_CHOICES {
                break;
            }
            let prefix = &tail[..len];
            if prefix == primary_first || !valid.contains(prefix) {
                continue;
            }
            if !is_plausible_tail(&tail[len..]) {
                continue;
            }
            if seen.insert(prefix.to_owned()) {
                choices.push(QuanpinChoice {
                    display: prefix.to_owned(),
                    kind: QuanpinChoiceKind::SplitPrefix(prefix.to_owned()),
                });
            }
        }
        // 再补主切分首音节的易混/模糊变体（如 `mei` → `nei`、`shi` → `si`）。
        for variant in confusable_syllable_variants(primary_first) {
            if choices.len() >= MAX_QUANPIN_SPELLING_CHOICES {
                break;
            }
            if seen.insert(variant.clone()) {
                choices.push(QuanpinChoice {
                    display: variant.clone(),
                    kind: QuanpinChoiceKind::ReplaceFirst(variant),
                });
            }
        }
        if choices.len() >= 2 {
            choices
        } else {
            Vec::new()
        }
    }

    /// 返回给宿主 `SessionSnapshot::nine_key_spellings` 的 26 键候选拼音展示列表。
    pub fn quanpin_spellings(&self) -> Vec<String> {
        self.build_quanpin_choices()
            .into_iter()
            .map(|c| c.display)
            .collect()
    }

    /// 构造或复用点按态原地浏览状态。
    fn prepare_quanpin_browse_state(&self) -> Option<QuanpinBrowseState> {
        if let Some(state) = self.quanpin_browse.as_ref() {
            if state.expected_raw == self.raw_with_cases() {
                return Some(state.clone());
            }
        }
        let choices = self.build_quanpin_choices();
        if choices.len() < 2 {
            return None;
        }
        let raw = self.raw_with_cases();
        let (locked_prefix, base_tail) = match raw.rfind('\'') {
            Some(pos) => (raw[..=pos].to_owned(), raw[pos + 1..].to_owned()),
            None => (String::new(), raw.to_owned()),
        };
        let engine_seg = self.engine.request().normalized_segmentation.as_str();
        let primary_first = resolve_primary_first(&base_tail, engine_seg)?;
        Some(QuanpinBrowseState {
            locked_prefix,
            primary_first_len: primary_first.len(),
            base_tail,
            choices,
            active_index: 0,
            expected_raw: raw.to_owned(),
        })
    }

    /// 26 键原地浏览第 `index` 条候选拼音（滑行态与点按态均保留备选列表供左右滑往返切换）。
    pub fn browse_quanpin_spelling(&mut self, index: usize) -> KeyResult {
        if !self.quanpin_spelling_picker_active() {
            return KeyResult::unhandled();
        }
        // 滑行态：不改动已锁 `state.locked`，仅更新 `state.browsing` 并原地预览组合读音。
        if self.quanpin_glide_spelling_active() {
            let choices = self.build_quanpin_choices();
            let Some(QuanpinChoice {
                kind: QuanpinChoiceKind::GlideSyllable(target),
                ..
            }) = choices.get(index)
            else {
                return KeyResult::unhandled();
            };
            let Some(mut state) = self.current_glide_lock_state() else {
                return KeyResult::unhandled();
            };
            let mut preview = state.locked.clone();
            preview.push(target.clone());
            state.browsing = Some(target.clone());
            return self.apply_quanpin_glide_state(state, &preview);
        }
        let Some(mut state) = self.prepare_quanpin_browse_state() else {
            return KeyResult::unhandled();
        };
        let Some(choice) = state.choices.get(index) else {
            return KeyResult::unhandled();
        };
        let updated = match &choice.kind {
            QuanpinChoiceKind::GlideSyllable(_) => return KeyResult::unhandled(),
            QuanpinChoiceKind::SplitPrefix(_) if index == 0 => {
                format!("{}{}", state.locked_prefix, state.base_tail)
            }
            QuanpinChoiceKind::SplitPrefix(prefix) => {
                let Some(rest) = state.base_tail.strip_prefix(prefix.as_str()) else {
                    return KeyResult::unhandled();
                };
                if rest.is_empty() {
                    format!("{}{prefix}", state.locked_prefix)
                } else {
                    format!("{}{prefix}'{rest}", state.locked_prefix)
                }
            }
            QuanpinChoiceKind::ReplaceFirst(replacement) => {
                let rest = &state.base_tail[state.primary_first_len..];
                if rest.is_empty() {
                    format!("{}{replacement}", state.locked_prefix)
                } else {
                    format!("{}{replacement}'{rest}", state.locked_prefix)
                }
            }
        };
        self.glide_lattice = None;
        self.clear_glide_candidates();
        let res = self.replace_editing_text(&updated, updated.len());
        state.active_index = index;
        state.expected_raw = updated;
        self.quanpin_browse = Some(state);
        res
    }

    /// 选中第 `index` 条 26 键候选拼音：滑行态原地切换并保留备选列表；点按态插入 `'` 或替换首音节并退出浏览态。
    pub fn choose_quanpin_spelling(&mut self, index: usize) -> KeyResult {
        if let Some(state) = self.quanpin_browse.take() {
            if state.expected_raw == self.raw_with_cases() {
                let Some(choice) = state.choices.get(index) else {
                    return KeyResult::unhandled();
                };
                let updated = match &choice.kind {
                    QuanpinChoiceKind::GlideSyllable(_) => {
                        self.quanpin_browse = Some(state);
                        return KeyResult::unhandled();
                    }
                    QuanpinChoiceKind::SplitPrefix(prefix) => {
                        let Some(rest) = state.base_tail.strip_prefix(prefix.as_str()) else {
                            return KeyResult::unhandled();
                        };
                        if rest.is_empty() {
                            format!("{}{prefix}", state.locked_prefix)
                        } else {
                            format!("{}{prefix}'{rest}", state.locked_prefix)
                        }
                    }
                    QuanpinChoiceKind::ReplaceFirst(replacement) => {
                        let rest = &state.base_tail[state.primary_first_len..];
                        if rest.is_empty() {
                            format!("{}{replacement}", state.locked_prefix)
                        } else {
                            format!("{}{replacement}'{rest}", state.locked_prefix)
                        }
                    }
                };
                self.glide_lattice = None;
                self.clear_glide_candidates();
                return self.replace_editing_text(&updated, updated.len());
            }
        }
        let choices = self.build_quanpin_choices();
        let Some(choice) = choices.get(index) else {
            return KeyResult::unhandled();
        };
        match &choice.kind {
            QuanpinChoiceKind::GlideSyllable(target) => {
                let Some(mut state) = self.current_glide_lock_state() else {
                    return KeyResult::unhandled();
                };
                state.locked.push(target.clone());
                state.browsing = None;
                let locked = state.locked.clone();
                self.apply_quanpin_glide_state(state, &locked)
            }
            QuanpinChoiceKind::SplitPrefix(prefix) => {
                let raw = self.raw_with_cases().to_owned();
                let (locked, tail) = match raw.rfind('\'') {
                    Some(pos) => (&raw[..=pos], &raw[pos + 1..]),
                    None => ("", raw.as_str()),
                };
                let Some(rest) = tail.strip_prefix(prefix.as_str()) else {
                    return KeyResult::unhandled();
                };
                let updated = if rest.is_empty() {
                    format!("{locked}{prefix}")
                } else {
                    format!("{locked}{prefix}'{rest}")
                };
                self.glide_lattice = None;
                self.clear_glide_candidates();
                self.replace_editing_text(&updated, updated.len())
            }
            QuanpinChoiceKind::ReplaceFirst(replacement) => {
                let raw = self.raw_with_cases().to_owned();
                let (locked, tail) = match raw.rfind('\'') {
                    Some(pos) => (&raw[..=pos], &raw[pos + 1..]),
                    None => ("", raw.as_str()),
                };
                let engine_seg = self.engine.request().normalized_segmentation.as_str();
                let Some(primary_first) = resolve_primary_first(tail, engine_seg) else {
                    return KeyResult::unhandled();
                };
                let rest = &tail[primary_first.len()..];
                let updated = if rest.is_empty() {
                    format!("{locked}{replacement}")
                } else {
                    format!("{locked}{replacement}'{rest}")
                };
                self.glide_lattice = None;
                self.clear_glide_candidates();
                self.replace_editing_text(&updated, updated.len())
            }
        }
    }
}
