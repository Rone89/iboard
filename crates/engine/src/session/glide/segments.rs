//! 活跃组字期间的点按 + 滑行分段混合网格（`GlideStrokeLattice`）。
//!
//! 统一追踪同一段组字中交错出现的点按字母（`Typed`）与滑行笔划（`Stroke`）：
//! - 先点按再滑行（如点 `wo` + 滑 `men`）、先滑行再点按（如滑 `jin` + 点 `tian`）或多笔连滑均保留完整边界与各笔轨迹；
//! - 跨笔回溯与按笔退格仅作用于末尾为 `Stroke` 的滑行段，不会误伤前方的点按片段；
//! - 整句确认上屏时按各段音节数切片，跳过点按段、逐笔反向对齐滑行段并累计个人滑行词频。

use crate::pinyin::glide::{quanpin_syllable_keys, GlideKeyboard, GlidePoint};

/// 跨笔回溯网格中单笔滑行保留的候选读音上限与最大追踪分段数。
pub(in crate::session) const MAX_LATTICE_SEGMENTS: usize = 12;
pub(in crate::session) const MAX_LATTICE_STROKES: usize = 8;
pub(in crate::session) const MAX_LATTICE_ALTERNATIVES: usize = 8;

/// 连续滑行网格中的单笔节点：同时记录 Top-4 读音假设（供下一笔联合回溯重排）与原始轨迹快照（供整句确认上屏后逐笔校准）。
#[derive(Debug, Clone)]
pub(in crate::session) struct GlideStrokeNode {
    /// 本笔 Top-4 读音及其纯几何代价 `(spelling, geom_cost)`。
    pub alternatives: Vec<(String, f32)>,
    /// 当前写入 `editing_text` 的读音下标。
    pub chosen_index: usize,
    /// 当前写入 `editing_text` 的原始拼写（全拼小写或双拼码）。
    pub chosen_spelling: String,
    pub raw_keyboard: GlideKeyboard,
    pub points: Vec<GlidePoint>,
    pub is_shuangpin: bool,
}

/// 混合组字中的单个分段：点按字母段或单笔滑行段。
#[derive(Debug, Clone)]
pub(in crate::session) enum GlideSegment {
    /// 点按输入的原始字母段（`separated` 表示与前一段之间存在 `'` 分隔符）。
    Typed { text: String, separated: bool },
    /// 单笔滑行节点（`separated` 表示与前一段之间存在 `'` 分隔符）。
    Stroke {
        node: GlideStrokeNode,
        separated: bool,
    },
}

impl GlideSegment {
    pub(in crate::session) fn spelling(&self) -> &str {
        match self {
            Self::Typed { text, .. } => text,
            Self::Stroke { node, .. } => &node.chosen_spelling,
        }
    }

    pub(in crate::session) fn separated(&self) -> bool {
        match self {
            Self::Typed { separated, .. } | Self::Stroke { separated, .. } => *separated,
        }
    }

    /// 估算本段在中文组字中对应的全拼音节数（供整句确认上屏时切分 `canonical_pinyin`）。
    pub(super) fn syllable_count(&self, profile: &'static crate::shuangpin::ShuangpinProfile) -> usize {
        match self {
            Self::Stroke { node, .. } => {
                if node.is_shuangpin {
                    let seg = crate::shuangpin::query::segment_input(&node.chosen_spelling, profile);
                    let qp = crate::shuangpin::query::to_quanpin_segmentation(&seg, profile);
                    let count = qp.split('\'').filter(|s| !s.is_empty()).count();
                    if count > 0 {
                        count
                    } else {
                        node.chosen_spelling.len() / 2
                    }
                } else {
                    quanpin_syllable_keys(&node.chosen_spelling, 1)
                        .first()
                        .map_or(0, |key| key.split('\'').filter(|s| !s.is_empty()).count())
                }
            }
            Self::Typed { text, .. } => {
                let mut total = 0usize;
                for piece in text.split('\'').filter(|s| !s.is_empty()) {
                    if !piece.bytes().all(|b| b.is_ascii_lowercase()) {
                        return 0;
                    }
                    let count = quanpin_syllable_keys(piece, 1)
                        .first()
                        .map_or(0, |key| key.split('\'').filter(|s| !s.is_empty()).count());
                    if count == 0 {
                        return 0;
                    }
                    total += count;
                }
                total
            }
        }
    }
}

/// 组字被普通编辑或退格修改后的分段同步结果。
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(in crate::session) enum ReconcileOutcome {
    /// 与当前编辑串完全一致，无需变更。
    Unchanged,
    /// 在末尾追加或回删了点按字母段，所有滑行笔划节点均完好保留。
    UpdatedTyped,
    /// 末尾滑行笔划被破坏或删去（`kept_segments` 为仍完整保留的前缀段数）。
    Truncated { kept_segments: usize },
}

/// 活跃组字期间的点按 + 滑行混合分段网格（堆装箱于 `InputSession`，仅占 8 字节栈空间）。
#[derive(Debug, Clone, Default)]
pub(in crate::session) struct GlideStrokeLattice {
    pub segments: Vec<GlideSegment>,
}

impl GlideStrokeLattice {
    /// 从当前活跃编辑串重建完整拼写（逐字节与 `raw_with_cases()` 一致）。
    pub(in crate::session) fn joined_raw(&self) -> String {
        let mut out = String::new();
        for (idx, seg) in self.segments.iter().enumerate() {
            if idx > 0 && seg.separated() {
                out.push('\'');
            }
            out.push_str(seg.spelling());
        }
        out
    }

    pub(super) fn has_any_stroke(&self) -> bool {
        self.segments
            .iter()
            .any(|seg| matches!(seg, GlideSegment::Stroke { .. }))
    }

    pub(super) fn stroke_count(&self) -> usize {
        self.segments
            .iter()
            .filter(|seg| matches!(seg, GlideSegment::Stroke { .. }))
            .count()
    }

    /// 仅当最末尾分段为滑行笔划时返回其引用，确保跨笔回溯与按笔退格不会越过末尾点按字母。
    pub(super) fn last_stroke(&self) -> Option<&GlideStrokeNode> {
        match self.segments.last()? {
            GlideSegment::Stroke { node, .. } => Some(node),
            GlideSegment::Typed { .. } => None,
        }
    }

    pub(super) fn last_stroke_mut(&mut self) -> Option<&mut GlideStrokeNode> {
        match self.segments.last_mut()? {
            GlideSegment::Stroke { node, .. } => Some(node),
            GlideSegment::Typed { .. } => None,
        }
    }

    /// 末尾滑行笔划紧邻前一段的拼写（用于退格/取消时记录跨笔拒绝组合，如 `"wo'men"`）。
    pub(super) fn prev_spelling_before_last(&self) -> Option<&str> {
        let prev_idx = self.segments.len().checked_sub(2)?;
        let prev = self.segments[prev_idx].spelling();
        (!prev.is_empty()).then_some(prev)
    }

    /// 弹出末尾的滑行笔划，返回被弹出的节点以及弹出后剩余的编辑串（若末尾不是滑行段则返回 `None`）。
    pub(super) fn pop_last_stroke(&mut self) -> Option<(GlideStrokeNode, String)> {
        if !matches!(self.segments.last(), Some(GlideSegment::Stroke { .. })) {
            return None;
        }
        let Some(GlideSegment::Stroke { node, .. }) = self.segments.pop() else {
            return None;
        };
        let remaining = self.joined_raw();
        Some((node, remaining))
    }

    /// 将当前活跃 `raw` 同步回混合分段网格：
    /// - 在末尾继续点按字母（或回删末尾点按字母）时就地更新 `Typed` 段，完整保留前方所有 `Stroke` 节点；
    /// - 一旦退格或编辑破坏了某个 `Stroke` 段，返回 `Truncated`，交由调用方记入拒绝列表并截断。
    pub(super) fn reconcile_after_edit(&mut self, raw: &str) -> ReconcileOutcome {
        if self.segments.is_empty() {
            return ReconcileOutcome::Truncated { kept_segments: 0 };
        }
        let full = self.joined_raw();
        if raw == full {
            return ReconcileOutcome::Unchanged;
        }
        // 1. 末尾追加点按输入（如滑 `jin` 后点按 `t i a n` 或 `'`）
        if raw.len() > full.len() && raw.starts_with(&full) {
            let added = &raw[full.len()..];
            if let Some(rest) = added.strip_prefix('\'') {
                if self.segments.len() < MAX_LATTICE_SEGMENTS {
                    self.segments.push(GlideSegment::Typed {
                        text: rest.to_owned(),
                        separated: true,
                    });
                    return ReconcileOutcome::UpdatedTyped;
                }
            } else if let Some(GlideSegment::Typed { text, .. }) = self.segments.last_mut() {
                text.push_str(added);
                return ReconcileOutcome::UpdatedTyped;
            } else if self.segments.len() < MAX_LATTICE_SEGMENTS {
                self.segments.push(GlideSegment::Typed {
                    text: added.to_owned(),
                    separated: false,
                });
                return ReconcileOutcome::UpdatedTyped;
            }
        }
        // 2. 在末尾点按段内退格（仍严格位于前序所有滑行段之后）
        if let Some(GlideSegment::Typed { .. }) = self.segments.last() {
            let mut prefix_before_last = String::new();
            let last_idx = self.segments.len() - 1;
            for (idx, seg) in self.segments[..last_idx].iter().enumerate() {
                if idx > 0 && seg.separated() {
                    prefix_before_last.push('\'');
                }
                prefix_before_last.push_str(seg.spelling());
            }
            if raw == prefix_before_last {
                self.segments.pop();
                return ReconcileOutcome::UpdatedTyped;
            }
            let sep = last_idx > 0 && self.segments[last_idx].separated();
            let sep_prefix = if sep {
                format!("{prefix_before_last}'")
            } else {
                prefix_before_last
            };
            if raw.starts_with(&sep_prefix) && raw.len() >= sep_prefix.len() {
                if let Some(GlideSegment::Typed { text, .. }) = self.segments.last_mut() {
                    *text = raw[sep_prefix.len()..].to_owned();
                    return ReconcileOutcome::UpdatedTyped;
                }
            }
        }
        // 3. 退格或光标编辑破坏了某个滑行段：找到仍完整匹配的最长前缀段数。
        //    若前方已有完整段、且 `raw` 在其后紧跟 `'` + 正在被逐步回删的残余字母（例如按音节回删 `wo'men` → `wo'me` → `wo`），
        //    保留前序完整滑行段并把残余字母临时降级为 `Typed`，待后续退格清掉残余后前序滑行节点完好无损。
        let mut joined = String::new();
        let mut kept_segments = 0usize;
        let mut kept_prefix_len = 0usize;
        for (idx, seg) in self.segments.iter().enumerate() {
            if idx > 0 && seg.separated() {
                joined.push('\'');
            }
            joined.push_str(seg.spelling());
            if joined == raw {
                kept_segments = idx + 1;
                kept_prefix_len = joined.len();
            } else if raw.len() > joined.len()
                && raw.starts_with(&joined)
                && raw.as_bytes()[joined.len()] == b'\''
            {
                kept_segments = idx + 1;
                kept_prefix_len = joined.len();
            }
        }
        if kept_segments > 0 && kept_prefix_len < raw.len() {
            let tail = &raw[kept_prefix_len..];
            if let Some(rest) = tail.strip_prefix('\'') {
                self.segments.truncate(kept_segments);
                self.segments.push(GlideSegment::Typed {
                    text: rest.to_owned(),
                    separated: true,
                });
                return ReconcileOutcome::Truncated {
                    kept_segments: self.segments.len(),
                };
            }
        }
        ReconcileOutcome::Truncated { kept_segments }
    }
}
