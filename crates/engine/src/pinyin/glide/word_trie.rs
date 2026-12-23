//! 零拷贝 `mmap` 全拼音节词前缀树（`MSGL` v2）与 A* 子树最小代价下界（`bests`）。
//!
//! 离线从全拼 1–5 音节高频词构建紧凑的 CSR 数组音节前缀树，随 `msime-glide.bin` 一并映射，零堆分配供束搜索读取：
//! - `node_first_edge[u]..node_first_edge[u + 1]`：节点 `u` 按 `syl_id` 升序排列的出边区间，O(log deg) 二分步进；
//! - `node_word_cost_q[u]`：节点 `u` 构成完整词条时的量化频率代价（`0..=6000` 对应 `0.0..=6.0`，`u16::MAX` 表示非完整词）；
//! - `node_best_cost_q[u]`：以节点 `u` 为前缀的子树最小完整词代价（可容许 A* 下界），使束搜索在走到长词前两三个音节时即可感知后方存在高频整词，避免被碎音节提前剪死。

use std::collections::HashMap;

use super::binary::{read_u16, read_u32};
use crate::pinyin::syllables::normalize_umlaut_aliases;

/// 量化比例：1.0 代价单位对应 1000 整数单位。
const COST_SCALE: f32 = 1000.0;
/// 单个节点在词典里未成词或空子树时的哨兵值。
pub(crate) const NO_WORD_COST_Q: u16 = u16::MAX;
/// 允许进入前缀树的最大节点数与边数上限，防止异常文件引发越界或过度校验。
pub(crate) const MAX_WORD_TRIE_NODES: usize = 1_200_000;
pub(crate) const MAX_WORD_TRIE_EDGES: usize = 1_200_000;

/// 构建期输出的扁平 CSR 字节表，供 `build_glide_lexicon_bin` 直接序列化进 `MSGL` v2。
pub(crate) struct BuiltWordTrie {
    pub node_count: usize,
    pub edge_count: usize,
    pub first_edge: Vec<u32>,
    pub word_cost_q: Vec<u16>,
    pub best_cost_q: Vec<u16>,
    pub edge_syl: Vec<u16>,
    pub edge_child: Vec<u32>,
}

struct BuildNode {
    word_cost_q: u16,
    best_cost_q: u16,
    children: Vec<(u16, u32)>,
}

/// 从去重后的 `(key_with_apostrophes, weight)` 列表离线构建紧凑全拼音节词前缀树。
pub(crate) fn build_word_trie(
    entries: &[(String, i64)],
    syl_index: &HashMap<&'static str, usize>,
) -> BuiltWordTrie {
    let mut nodes: Vec<BuildNode> = Vec::with_capacity(entries.len().min(300_000) + 1);
    nodes.push(BuildNode {
        word_cost_q: NO_WORD_COST_Q,
        best_cost_q: NO_WORD_COST_Q,
        children: Vec::new(),
    });

    let max_weight = entries
        .iter()
        .map(|(_, w)| (*w).max(1))
        .max()
        .unwrap_or(1) as f64;

    let mut segs: Vec<String> = Vec::with_capacity(6);
    let mut syl_ids: Vec<u16> = Vec::with_capacity(6);

    for (key, weight) in entries {
        segs.clear();
        for seg in key.split('\'') {
            if !seg.is_empty() {
                segs.push(seg.to_owned());
            }
        }
        if segs.is_empty() || segs.len() > 5 {
            continue;
        }
        normalize_umlaut_aliases(&mut segs);
        syl_ids.clear();
        let mut all_valid = true;
        for seg in &segs {
            if let Some(&id) = syl_index.get(seg.as_str()) {
                syl_ids.push(id as u16);
            } else {
                all_valid = false;
                break;
            }
        }
        if !all_valid {
            continue;
        }

        // 将词频映射到 [0.0, 6.0] 稀疏度代价：最高频常用词近 0.0，生僻词接近 3.5~5.0。
        let w = (*weight).max(1) as f64;
        let rarity = ((max_weight / w).ln().max(0.0) * 0.22).clamp(0.0, 6.0) as f32;
        let cost_q = (rarity * COST_SCALE).round().clamp(0.0, 6000.0) as u16;

        let mut cur = 0usize;
        for &syl_id in &syl_ids {
            let next_child = match nodes[cur]
                .children
                .binary_search_by_key(&syl_id, |&(id, _)| id)
            {
                Ok(pos) => nodes[cur].children[pos].1 as usize,
                Err(insert_pos) => {
                    let child_idx = nodes.len() as u32;
                    nodes[cur].children.insert(insert_pos, (syl_id, child_idx));
                    nodes.push(BuildNode {
                        word_cost_q: NO_WORD_COST_Q,
                        best_cost_q: NO_WORD_COST_Q,
                        children: Vec::new(),
                    });
                    child_idx as usize
                }
            };
            cur = next_child;
        }
        if cost_q < nodes[cur].word_cost_q {
            nodes[cur].word_cost_q = cost_q;
        }
    }

    // 自底向上汇总每个节点的子树最小完整词代价（因为子节点索引严格大于父节点，逆序扫描一次即可完成）。
    for idx in (0..nodes.len()).rev() {
        let mut best = nodes[idx].word_cost_q;
        for &(_, child) in &nodes[idx].children {
            let child_best = nodes[child as usize].best_cost_q;
            if child_best < best {
                best = child_best;
            }
        }
        nodes[idx].best_cost_q = best;
    }

    let node_count = nodes.len();
    let edge_count: usize = nodes.iter().map(|n| n.children.len()).sum();
    let mut first_edge = Vec::with_capacity(node_count + 1);
    let mut word_cost_q = Vec::with_capacity(node_count);
    let mut best_cost_q = Vec::with_capacity(node_count);
    let mut edge_syl = Vec::with_capacity(edge_count);
    let mut edge_child = Vec::with_capacity(edge_count);

    for node in nodes {
        first_edge.push(edge_syl.len() as u32);
        word_cost_q.push(node.word_cost_q);
        best_cost_q.push(node.best_cost_q);
        for (syl, child) in node.children {
            edge_syl.push(syl);
            edge_child.push(child);
        }
    }
    first_edge.push(edge_syl.len() as u32);

    BuiltWordTrie {
        node_count,
        edge_count,
        first_edge,
        word_cost_q,
        best_cost_q,
        edge_syl,
        edge_child,
    }
}

/// 指向只读 `mmap` 缓冲区的零拷贝音节词前缀树视图。
#[derive(Debug, Clone, Copy)]
pub(crate) struct WordTrieLayout {
    pub node_count: usize,
    pub edge_count: usize,
    pub first_edge_offset: usize,
    pub word_cost_offset: usize,
    pub best_cost_offset: usize,
    pub edge_syl_offset: usize,
    pub edge_child_offset: usize,
}

impl WordTrieLayout {
    /// 校验段边界、单调 CSR 偏移与边目标合法性，保证运行期查找绝对安全、不 panic。
    pub(crate) fn verify(&self, bytes: &[u8], syllable_count: usize) -> bool {
        if self.node_count == 0
            || self.node_count > MAX_WORD_TRIE_NODES
            || self.edge_count > MAX_WORD_TRIE_EDGES
        {
            return false;
        }
        let first_bytes = match (self.node_count + 1).checked_mul(4) {
            Some(v) => v,
            None => return false,
        };
        let cost_bytes = match self.node_count.checked_mul(2) {
            Some(v) => v,
            None => return false,
        };
        let edge_syl_bytes = match self.edge_count.checked_mul(2) {
            Some(v) => v,
            None => return false,
        };
        let edge_child_bytes = match self.edge_count.checked_mul(4) {
            Some(v) => v,
            None => return false,
        };
        for &(off, len) in &[
            (self.first_edge_offset, first_bytes),
            (self.word_cost_offset, cost_bytes),
            (self.best_cost_offset, cost_bytes),
            (self.edge_syl_offset, edge_syl_bytes),
            (self.edge_child_offset, edge_child_bytes),
        ] {
            if off.checked_add(len).is_none_or(|end| end > bytes.len()) {
                return false;
            }
        }
        if read_u32(bytes, self.first_edge_offset) != 0 {
            return false;
        }
        let mut prev = 0usize;
        for i in 1..=self.node_count {
            let cur = read_u32(bytes, self.first_edge_offset + i * 4) as usize;
            if cur < prev || cur > self.edge_count {
                return false;
            }
            // 同节点出边必须按 `syl_id` 严格递增，保证二分查找有效。
            let mut prev_syl: Option<u16> = None;
            for e in prev..cur {
                let syl = read_u16(bytes, self.edge_syl_offset + e * 2);
                if usize::from(syl) >= syllable_count {
                    return false;
                }
                if prev_syl.is_some_and(|p| syl <= p) {
                    return false;
                }
                prev_syl = Some(syl);
                let child = read_u32(bytes, self.edge_child_offset + e * 4) as usize;
                if child >= self.node_count {
                    return false;
                }
            }
            prev = cur;
        }
        prev == self.edge_count
    }

    /// 从根节点构建按 `syl_id` 直查的子节点表（缺边填 `u32::MAX`），供加载期一次性构建 O(1) 根出边缓存。
    pub(crate) fn root_children(&self, bytes: &[u8], syllable_count: usize) -> Box<[u32]> {
        let mut children = vec![u32::MAX; syllable_count].into_boxed_slice();
        if self.node_count > 0 {
            let start = read_u32(bytes, self.first_edge_offset) as usize;
            let end = read_u32(bytes, self.first_edge_offset + 4) as usize;
            for edge in start..end {
                let syl = usize::from(read_u16(bytes, self.edge_syl_offset + edge * 2));
                if syl < children.len() {
                    children[syl] = read_u32(bytes, self.edge_child_offset + edge * 4);
                }
            }
        }
        children
    }

    /// 零拷贝在节点 `node` 的有序出边中步进音节 `syl_id` 的子节点索引：小度数节点顺序扫描，大度数节点二分查找。
    #[inline]
    pub(crate) fn step(&self, bytes: &[u8], node: u32, syl_id: u16) -> Option<u32> {
        let idx = node as usize;
        if idx >= self.node_count {
            return None;
        }
        let start = read_u32(bytes, self.first_edge_offset + idx * 4) as usize;
        let end = read_u32(bytes, self.first_edge_offset + (idx + 1) * 4) as usize;
        if start >= end {
            return None;
        }
        if end - start <= 16 {
            for edge in start..end {
                let edge_syl = read_u16(bytes, self.edge_syl_offset + edge * 2);
                if edge_syl == syl_id {
                    return Some(read_u32(bytes, self.edge_child_offset + edge * 4));
                }
                if edge_syl > syl_id {
                    return None;
                }
            }
            return None;
        }
        let mut lo = start;
        let mut hi = end;
        while lo < hi {
            let mid = lo + ((hi - lo) >> 1);
            let mid_syl = read_u16(bytes, self.edge_syl_offset + mid * 2);
            if mid_syl < syl_id {
                lo = mid + 1;
            } else if mid_syl > syl_id {
                hi = mid;
            } else {
                return Some(read_u32(bytes, self.edge_child_offset + mid * 4));
            }
        }
        None
    }

    /// 查询节点 `node` 完整词的频率代价（非完整词返回 `None`）。
    #[inline]
    pub(crate) fn word_cost(&self, bytes: &[u8], node: u32) -> Option<f32> {
        let idx = node as usize;
        if idx >= self.node_count {
            return None;
        }
        let q = read_u16(bytes, self.word_cost_offset + idx * 2);
        (q != NO_WORD_COST_Q).then(|| f32::from(q) / COST_SCALE)
    }

    /// 查询以节点 `node` 为前缀的子树最小完整词代价（可容许 A* 下界）。
    #[inline]
    pub(crate) fn best_cost(&self, bytes: &[u8], node: u32) -> Option<f32> {
        let idx = node as usize;
        if idx >= self.node_count {
            return None;
        }
        let q = read_u16(bytes, self.best_cost_offset + idx * 2);
        (q != NO_WORD_COST_Q).then(|| f32::from(q) / COST_SCALE)
    }

    /// 评估一段连续音节序列在前缀树中的 A* 词级先验减免值（`root_children` 为 `None` 时每一步走 `step` 查找）。
    #[inline]
    pub(crate) fn phrase_astar_bonus(
        &self,
        bytes: &[u8],
        syl_ids: &[u16],
        complete_end: bool,
    ) -> f32 {
        self.phrase_astar_bonus_with_root(bytes, None, syl_ids, complete_end)
    }

    /// 评估一段连续音节序列在前缀树中的 A* 词级先验减免值（越大代表越吻合真实高频整词/高频词前缀，支持在词边界重回根节点组合成多词短语）。
    ///
    /// 返回非负减免值，供束搜索在剪枝阶段从 `segmentation_prior` 中扣除，引导束宽优先保留真实多音节词与短语，不改动最终几何代价标尺。
    /// 传入加载期预计算的根节点直查表 `root_children` 时，`len == 1` 的根出边查找为 O(1)，其余步进与无根表版本逐位一致。
    #[inline]
    pub(crate) fn phrase_astar_bonus_with_root(
        &self,
        bytes: &[u8],
        root_children: Option<&[u32]>,
        syl_ids: &[u16],
        complete_end: bool,
    ) -> f32 {
        let n = syl_ids.len();
        if n == 0 {
            return 0.0;
        }
        // dp[i] = 覆盖前 i 个音节的最大词级聚合奖励（栈定长数组，零堆分配）。
        let mut dp = [0.0f32; 16];
        let limit = n.min(15);
        for start in 0..limit {
            let base = dp[start];
            let first_syl = syl_ids[start];
            let first_node = match root_children {
                Some(children) => children
                    .get(usize::from(first_syl))
                    .copied()
                    .filter(|&child| child != u32::MAX),
                None => self.step(bytes, 0, first_syl),
            };
            if let Some(node) = first_node {
                let end_one = start + 1;
                // len == 1 时原 `word_cost` 分支只做 `dp[end].max(base)`，与循环尾 `dp[start + 1]` 的兜底完全冗余；仅保留末尾前瞻。
                if end_one == limit {
                    if let Some(lookahead) =
                        self.astar_lookahead(bytes, base, node, 1, complete_end)
                    {
                        if lookahead > dp[end_one] {
                            dp[end_one] = lookahead;
                        }
                    }
                }
                if end_one < limit {
                    let has_children = {
                        let u = node as usize;
                        let s = read_u32(bytes, self.first_edge_offset + u * 4);
                        let e = read_u32(bytes, self.first_edge_offset + (u + 1) * 4);
                        e > s
                    };
                    if has_children {
                        let mut node = node;
                        for len in 2..=5.min(limit - start) {
                            let Some(next) = self.step(bytes, node, syl_ids[start + len - 1])
                            else {
                                break;
                            };
                            node = next;
                            let end = start + len;
                            if let Some(word_cost) = self.word_cost(bytes, node) {
                                // 完整命中 2..=5 音节词时按词频与音节跨度给予温和 A* 引导奖励；单音节不额外奖励，保持短词与长词平衡。
                                let freq_quality = (1.35 - word_cost * 0.28).clamp(0.15, 1.35);
                                let span_factor = (len - 1).min(4) as f32 * 0.65;
                                let candidate = base + freq_quality * span_factor;
                                if candidate > dp[end] {
                                    dp[end] = candidate;
                                }
                            }
                            // 到达当前前缀末尾且后方仍有更长真实高频词（例如 `mei'guan` -> `mei'guan'xi`、`bu'hao` -> `bu'hao'yi'si`），
                            // 利用子树最小代价 `best_cost` 作为 A* 下界给予前瞻保留分，防止长词在中间步被短词挤出束宽。
                            if end == limit {
                                if let Some(lookahead) =
                                    self.astar_lookahead(bytes, base, node, len, complete_end)
                                {
                                    if lookahead > dp[end] {
                                        dp[end] = lookahead;
                                    }
                                }
                            }
                        }
                    }
                }
            }
            if base > dp[start + 1] {
                dp[start + 1] = base;
            }
        }
        // 封顶保护：确保词级先验只影响束搜索剪枝排序，不会淹没明显偏离键位的几何代价。
        dp[limit].min(4.2)
    }

    /// 计算到达序列末尾时的 A* 前瞻保留分；节点无完整词子树或没有更长出边时返回 `None`。
    #[inline]
    fn astar_lookahead(
        &self,
        bytes: &[u8],
        base: f32,
        node: u32,
        len: usize,
        complete_end: bool,
    ) -> Option<f32> {
        let best_cost = self.best_cost(bytes, node)?;
        let u = node as usize;
        let s = read_u32(bytes, self.first_edge_offset + u * 4);
        let e = read_u32(bytes, self.first_edge_offset + (u + 1) * 4);
        if e <= s {
            return None;
        }
        let quality = (1.15 - best_cost * 0.25).clamp(0.08, 1.15);
        let depth_scale = if complete_end { 0.36 } else { 0.44 };
        let depth_factor = len.min(3) as f32 * depth_scale;
        Some(base + quality * depth_factor)
    }
}
