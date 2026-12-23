//! 零拷贝 `mmap` 九键（T9）专属折叠路径索引（`MSGL` v3）。
//!
//! 将全拼 1–5 音节清洗词库离线按九键 `2–9` 折叠物理轨迹（如 `cao'mei`/`bao'di` 共享折叠路径 `2→6→3→4`）聚合，
//! 按 `8×8` 起止九键双端分桶并按桶内最优词频排序：
//! - `buckets[65]: u32`：`first_key * 8 + last_key`（`0..64`）对应的唯一折叠路径区间；
//! - `paths[path_count]`（16 B/条）：`packed_keys: u64`（最多 16 键 × 3 bit + 长度）、`entry_start: u32`、`entry_count: u16`、`key_mask: u8`、`best_cost_q8: u8`；
//! - `entries[entry_count]`（8 B/条）：`key_off: u32`、`key_len: u8`、`meta: u8`（低 4 bit 音节数 + bit 4/5 起止重键标记）、`word_cost_q: u16`；
//! - `arena[arena_bytes]`：带 `'` 规范全拼 UTF-8 切片（省去运行期再次调用 `quanpin_syllable_keys` 重切音节）。
//!
//! 运行期每条唯一物理折叠路径只做一次 DP/DTW 几何打分，零字母转数字、零 `HashMap` 缓存、零分桶截断漏词。

use std::collections::HashMap;

use super::binary::{read_u16, read_u32};

/// 九键 2–9 字母映射表（与 `nine_key::KEYPAD` 一致，下标 `0..26` 对应 `a..z`，值 `0..8` 对应键 `2..=9`）。
pub(super) const LETTER_TO_NINE_KEY: [u8; 26] = [
    0, 0, 0, // a b c -> 2
    1, 1, 1, // d e f -> 3
    2, 2, 2, // g h i -> 4
    3, 3, 3, // j k l -> 5
    4, 4, 4, // m n o -> 6
    5, 5, 5, 5, // p q r s -> 7
    6, 6, 6, // t u v -> 8
    7, 7, 7, 7, // w x y z -> 9
];

pub(crate) const NK_BUCKET_COUNT: usize = 8 * 8;
pub(crate) const NK_BUCKET_TABLE_LEN: usize = NK_BUCKET_COUNT + 1;
pub(crate) const NK_BUCKET_TABLE_BYTES: usize = NK_BUCKET_TABLE_LEN * 4;
pub(crate) const NK_PATH_BYTES: usize = 16;
pub(crate) const NK_ENTRY_BYTES: usize = 8;

const COST_SCALE: f32 = 1000.0;
pub(super) const MAX_NK_PATHS: usize = 300_000;
pub(super) const MAX_NK_ENTRIES: usize = 600_000;
pub(super) const MAX_NK_ARENA_BYTES: usize = 24 * 1024 * 1024;

pub(crate) const ENTRY_META_STARTS_REPEAT: u8 = 1 << 4;
pub(crate) const ENTRY_META_ENDS_REPEAT: u8 = 1 << 5;

#[inline]
fn read_u64(slice: &[u8], offset: usize) -> u64 {
    u64::from_le_bytes([
        slice[offset],
        slice[offset + 1],
        slice[offset + 2],
        slice[offset + 3],
        slice[offset + 4],
        slice[offset + 5],
        slice[offset + 6],
        slice[offset + 7],
    ])
}

/// 将折叠九键下标序列（长度 `2..=16`，每个值 `0..8`）打包为单个 `u64`（与 `glide_lexicon::pack_collapsed_keys` 逐 bit 一致）。
#[inline]
pub(crate) fn pack_nine_key_path(keys: &[u8]) -> Option<u64> {
    if keys.len() < 2 || keys.len() > 16 {
        return None;
    }
    let mut packed = (keys.len() as u64) << 48;
    for (i, &k) in keys.iter().enumerate() {
        packed |= u64::from(k & 7) << (i * 3);
    }
    Some(packed)
}

/// 九键折叠路径条目元数据（零拷贝读取）。
#[derive(Debug, Clone, Copy)]
pub(crate) struct NineKeyIndexEntry<'a> {
    pub pinyin_key: &'a str,
    pub syl_count: usize,
    pub starts_with_repeat: bool,
    pub ends_with_repeat: bool,
    pub word_cost: f32,
}

/// 构建期输出的扁平九键折叠路径索引，供 `build_glide_lexicon_bin` 直接序列化进 `MSGL` v3。
pub(crate) struct BuiltNineKeyIndex {
    pub buckets: [u32; NK_BUCKET_TABLE_LEN],
    /// `(packed_keys, entry_start, entry_count, key_mask, best_cost_q8)`
    pub paths: Vec<(u64, u32, u16, u8, u8)>,
    /// `(key_off, key_len, meta, word_cost_q)`
    pub entries: Vec<(u32, u8, u8, u16)>,
    pub arena: Vec<u8>,
}

/// 从带 `'` 规范全拼词条列表 `(canonical_key, weight)` 离线构建紧凑九键折叠路径索引。
pub(crate) fn build_nine_key_index(entries: &[(String, i64)]) -> BuiltNineKeyIndex {
    let max_weight = entries
        .iter()
        .map(|(_, w)| (*w).max(1))
        .max()
        .unwrap_or(1) as f64;

    // 按唯一折叠路径 `packed_keys` 聚合全部全拼词条：
    // value = `(first_key, last_key, key_mask, Vec<(canonical_key, meta, word_cost_q)>)`
    let mut grouped: HashMap<u64, (usize, usize, u8, Vec<(String, u8, u16)>)> =
        HashMap::with_capacity(entries.len() / 4);

    for (key, weight) in entries {
        if key.is_empty() || key.len() > usize::from(u8::MAX) {
            continue;
        }
        let mut collapsed = [0u8; 16];
        let mut clen = 0usize;
        let mut mask = 0u8;
        let mut first_d = 0u8;
        let mut second_d = 0u8;
        let mut prev_last_d = 0u8;
        let mut last_d = 0u8;
        let mut letter_count = 0usize;
        let mut syl_count = 1usize;
        let mut valid = true;

        for &b in key.as_bytes() {
            if b == b'\'' {
                syl_count += 1;
                continue;
            }
            if !b.is_ascii_lowercase() {
                valid = false;
                break;
            }
            let d = LETTER_TO_NINE_KEY[usize::from(b - b'a')];
            if letter_count == 0 {
                first_d = d;
            } else if letter_count == 1 {
                second_d = d;
            }
            prev_last_d = last_d;
            last_d = d;
            letter_count += 1;
            mask |= 1u8 << d;
            if clen == 0 || collapsed[clen - 1] != d {
                if clen >= 16 {
                    valid = false;
                    break;
                }
                collapsed[clen] = d;
                clen += 1;
            }
        }
        if !valid || clen < 2 || letter_count < 2 || syl_count > 15 {
            continue;
        }
        let Some(packed) = pack_nine_key_path(&collapsed[..clen]) else {
            continue;
        };
        let mut meta = (syl_count as u8) & 0x0f;
        if first_d == second_d {
            meta |= ENTRY_META_STARTS_REPEAT;
        }
        if last_d == prev_last_d {
            meta |= ENTRY_META_ENDS_REPEAT;
        }
        let w = (*weight).max(1) as f64;
        let rarity = ((max_weight / w).ln().max(0.0) * 0.22).clamp(0.0, 6.0) as f32;
        let word_cost_q = (rarity * COST_SCALE).round().clamp(0.0, 6000.0) as u16;

        let bucket_entry = grouped
            .entry(packed)
            .or_insert_with(|| (usize::from(first_d), usize::from(last_d), mask, Vec::new()));
        bucket_entry.3.push((key.clone(), meta, word_cost_q));
    }

    // 归入 8×8 起止九键分桶；同路径内部按 `word_cost_q` 升序（高频优先），桶内按路径最优词频升序排列。
    let mut by_bucket: Vec<Vec<(u64, u8, u16, Vec<(String, u8, u16)>)>> =
        (0..NK_BUCKET_COUNT).map(|_| Vec::new()).collect();
    for (packed, (first_k, last_k, mask, mut list)) in grouped {
        list.sort_by(|a, b| a.2.cmp(&b.2).then_with(|| a.0.cmp(&b.0)));
        if list.len() > usize::from(u16::MAX) {
            list.truncate(usize::from(u16::MAX));
        }
        let best_cost_q = list.first().map_or(6000, |e| e.2);
        by_bucket[first_k * 8 + last_k].push((packed, mask, best_cost_q, list));
    }

    let mut buckets = [0u32; NK_BUCKET_TABLE_LEN];
    let mut paths: Vec<(u64, u32, u16, u8, u8)> = Vec::new();
    let mut flat_entries: Vec<(u32, u8, u8, u16)> = Vec::new();
    let mut arena: Vec<u8> = Vec::new();

    for b in 0..NK_BUCKET_COUNT {
        buckets[b] = paths.len() as u32;
        let list = &mut by_bucket[b];
        list.sort_by(|a, b| a.2.cmp(&b.2).then_with(|| a.0.cmp(&b.0)));
        for (packed, mask, best_cost_q, items) in list.drain(..) {
            let entry_start = flat_entries.len() as u32;
            let entry_count = items.len() as u16;
            let best_q8 = (u32::from(best_cost_q) / 25).min(255) as u8;
            for (key, meta, cost_q) in items {
                let off = arena.len() as u32;
                let len = key.len() as u8;
                arena.extend_from_slice(key.as_bytes());
                flat_entries.push((off, len, meta, cost_q));
            }
            paths.push((packed, entry_start, entry_count, mask, best_q8));
        }
    }
    buckets[NK_BUCKET_COUNT] = paths.len() as u32;

    BuiltNineKeyIndex {
        buckets,
        paths,
        entries: flat_entries,
        arena,
    }
}

/// 指向只读 `mmap` 缓冲区的零拷贝九键折叠路径索引视图。
#[derive(Debug, Clone, Copy)]
pub(crate) struct NineKeyIndexLayout {
    pub path_count: usize,
    pub entry_count: usize,
    pub arena_bytes: usize,
    pub buckets_offset: usize,
    pub paths_offset: usize,
    pub entries_offset: usize,
    pub arena_offset: usize,
}

impl NineKeyIndexLayout {
    /// 校验全部偏移、64 桶单调性及路径/条目索引合法性，确保运行期零 panic。
    pub(crate) fn verify(&self, bytes: &[u8]) -> bool {
        if self.path_count > MAX_NK_PATHS
            || self.entry_count > MAX_NK_ENTRIES
            || self.arena_bytes > MAX_NK_ARENA_BYTES
        {
            return false;
        }
        let paths_len = match self.path_count.checked_mul(NK_PATH_BYTES) {
            Some(v) => v,
            None => return false,
        };
        let entries_len = match self.entry_count.checked_mul(NK_ENTRY_BYTES) {
            Some(v) => v,
            None => return false,
        };
        for &(off, len) in &[
            (self.buckets_offset, NK_BUCKET_TABLE_BYTES),
            (self.paths_offset, paths_len),
            (self.entries_offset, entries_len),
            (self.arena_offset, self.arena_bytes),
        ] {
            if off.checked_add(len).is_none_or(|end| end > bytes.len()) {
                return false;
            }
        }
        if read_u32(bytes, self.buckets_offset) != 0 {
            return false;
        }
        let mut prev = 0usize;
        for i in 1..NK_BUCKET_TABLE_LEN {
            let cur = read_u32(bytes, self.buckets_offset + i * 4) as usize;
            if cur < prev || cur > self.path_count {
                return false;
            }
            prev = cur;
        }
        if prev != self.path_count {
            return false;
        }
        for i in 0..self.path_count {
            let off = self.paths_offset + i * NK_PATH_BYTES;
            let packed = read_u64(bytes, off);
            let clen = (packed >> 48) as usize;
            if !(2..=16).contains(&clen) {
                return false;
            }
            let estart = read_u32(bytes, off + 8) as usize;
            let ecount = usize::from(read_u16(bytes, off + 12));
            if estart.checked_add(ecount).is_none_or(|end| end > self.entry_count) {
                return false;
            }
        }
        for i in 0..self.entry_count {
            let off = self.entries_offset + i * NK_ENTRY_BYTES;
            let koff = read_u32(bytes, off) as usize;
            let klen = usize::from(bytes[off + 4]);
            if koff.checked_add(klen).is_none_or(|end| end > self.arena_bytes) {
                return false;
            }
        }
        true
    }

    /// 零拷贝遍历九键 `(first_key, last_key)` 桶内所有满足 `near_key_mask` 与折叠长度范围的唯一折叠路径。
    /// 回调签名：`(packed_keys, entry_start, entry_count, best_cost_f32) -> bool`（返回 `false` 立即中止）。
    pub(crate) fn for_each_bucket_paths(
        &self,
        bytes: &[u8],
        first_key: usize,
        last_key: usize,
        near_key_mask: u8,
        min_collapsed: usize,
        max_collapsed: usize,
        max_matched: usize,
        mut f: impl FnMut(u64, u32, u16, f32) -> bool,
    ) -> bool {
        if first_key >= 8 || last_key >= 8 || self.path_count == 0 {
            return true;
        }
        let bucket = first_key * 8 + last_key;
        let b_off = self.buckets_offset + bucket * 4;
        let start = read_u32(bytes, b_off) as usize;
        let end = read_u32(bytes, b_off + 4) as usize;
        let mut matched = 0usize;
        for idx in start..end {
            let p_off = self.paths_offset + idx * NK_PATH_BYTES;
            let mask = bytes[p_off + 14];
            if (mask & !near_key_mask) != 0 {
                continue;
            }
            let packed = read_u64(bytes, p_off);
            let clen = (packed >> 48) as usize;
            if clen < min_collapsed || clen > max_collapsed {
                continue;
            }
            if max_matched > 0 && matched >= max_matched {
                break;
            }
            matched += 1;
            let entry_start = read_u32(bytes, p_off + 8);
            let entry_count = read_u16(bytes, p_off + 12);
            let best_cost = f32::from(bytes[p_off + 15]) * 0.025;
            if !f(packed, entry_start, entry_count, best_cost) {
                return false;
            }
        }
        true
    }

    /// 跳过常规前 `skip_first_matched` 条命中后，零拷贝补扫大桶深处满足物理停顿键掩码与时序子序列 `dwell_seq` 的折叠路径。
    /// 回调签名同 `for_each_bucket_paths`。
    #[allow(clippy::too_many_arguments)]
    pub(crate) fn for_each_bucket_paths_matching_dwell_seq(
        &self,
        bytes: &[u8],
        first_key: usize,
        last_key: usize,
        near_key_mask: u8,
        dwell_mask: u8,
        dwell_seq: &[u8],
        min_collapsed: usize,
        max_collapsed: usize,
        skip_first_matched: usize,
        max_matched: usize,
        mut f: impl FnMut(u64, u32, u16, f32) -> bool,
    ) -> bool {
        if first_key >= 8 || last_key >= 8 || self.path_count == 0 || dwell_seq.is_empty() {
            return true;
        }
        let bucket = first_key * 8 + last_key;
        let b_off = self.buckets_offset + bucket * 4;
        let start = read_u32(bytes, b_off) as usize;
        let end = read_u32(bytes, b_off + 4) as usize;
        let mut seen_normal = 0usize;
        let mut matched = 0usize;
        for idx in start..end {
            let p_off = self.paths_offset + idx * NK_PATH_BYTES;
            let mask = bytes[p_off + 14];
            if (mask & !near_key_mask) != 0 {
                continue;
            }
            let packed = read_u64(bytes, p_off);
            let clen = (packed >> 48) as usize;
            if clen < min_collapsed || clen > max_collapsed {
                continue;
            }
            seen_normal += 1;
            if seen_normal <= skip_first_matched {
                continue;
            }
            if (mask & dwell_mask) != dwell_mask || !packed_contains_subseq(packed, clen, dwell_seq)
            {
                continue;
            }
            if max_matched > 0 && matched >= max_matched {
                break;
            }
            matched += 1;
            let entry_start = read_u32(bytes, p_off + 8);
            let entry_count = read_u16(bytes, p_off + 12);
            let best_cost = f32::from(bytes[p_off + 15]) * 0.025;
            if !f(packed, entry_start, entry_count, best_cost) {
                return false;
            }
        }
        true
    }

    /// 零拷贝在 `(first_key, last_key)` 桶中精确查找指定 `packed_keys` 对应的条目区间 `(entry_start, entry_count)`。
    pub(crate) fn find_bucket_path(
        &self,
        bytes: &[u8],
        first_key: usize,
        last_key: usize,
        target_packed: u64,
    ) -> Option<(u32, u16)> {
        if first_key >= 8 || last_key >= 8 || self.path_count == 0 {
            return None;
        }
        let bucket = first_key * 8 + last_key;
        let b_off = self.buckets_offset + bucket * 4;
        let start = read_u32(bytes, b_off) as usize;
        let end = read_u32(bytes, b_off + 4) as usize;
        for idx in start..end {
            let p_off = self.paths_offset + idx * NK_PATH_BYTES;
            if read_u64(bytes, p_off) == target_packed {
                let entry_start = read_u32(bytes, p_off + 8);
                let entry_count = read_u16(bytes, p_off + 12);
                return Some((entry_start, entry_count));
            }
        }
        None
    }

    /// 零拷贝遍历一条唯一折叠路径挂接的前 `limit` 条规范全拼词条（已按清洗词频升序代价排列）。
    pub(crate) fn for_each_path_entries<'a>(
        &self,
        bytes: &'a [u8],
        entry_start: u32,
        entry_count: u16,
        limit: usize,
        mut f: impl FnMut(NineKeyIndexEntry<'a>),
    ) {
        let start = entry_start as usize;
        let take = usize::from(entry_count).min(limit);
        let end = start.saturating_add(take).min(self.entry_count);
        let arena = &bytes[self.arena_offset..self.arena_offset + self.arena_bytes];
        for idx in start..end {
            let e_off = self.entries_offset + idx * NK_ENTRY_BYTES;
            let koff = read_u32(bytes, e_off) as usize;
            let klen = usize::from(bytes[e_off + 4]);
            let meta = bytes[e_off + 5];
            let cost_q = read_u16(bytes, e_off + 6);
            let Some(slice) = arena.get(koff..koff + klen) else {
                continue;
            };
            let Ok(pinyin_key) = std::str::from_utf8(slice) else {
                continue;
            };
            f(NineKeyIndexEntry {
                pinyin_key,
                syl_count: usize::from(meta & 0x0f),
                starts_with_repeat: (meta & ENTRY_META_STARTS_REPEAT) != 0,
                ends_with_repeat: (meta & ENTRY_META_ENDS_REPEAT) != 0,
                word_cost: f32::from(cost_q) / COST_SCALE,
            });
        }
    }
}

/// 判断打包后的九键折叠序列（低 48 位按 3-bit 顺序存放）是否按时序包含 `subseq`。
#[inline]
fn packed_contains_subseq(packed: u64, clen: usize, subseq: &[u8]) -> bool {
    let mut si = 0usize;
    let take = clen.min(16);
    for i in 0..take {
        let key = ((packed >> (i * 3)) & 7) as u8;
        if key == subseq[si] {
            si += 1;
            if si == subseq.len() {
                return true;
            }
        }
    }
    false
}

#[cfg(test)]
mod tests {
    use super::*;

    fn serialize_index(built: &BuiltNineKeyIndex) -> (Vec<u8>, NineKeyIndexLayout) {
        let mut bytes = Vec::new();
        let buckets_offset = bytes.len();
        for &b in &built.buckets {
            bytes.extend_from_slice(&b.to_le_bytes());
        }
        while bytes.len() % 8 != 0 {
            bytes.push(0);
        }
        let paths_offset = bytes.len();
        for &(packed, estart, ecount, mask, best_q8) in &built.paths {
            bytes.extend_from_slice(&packed.to_le_bytes());
            bytes.extend_from_slice(&estart.to_le_bytes());
            bytes.extend_from_slice(&ecount.to_le_bytes());
            bytes.push(mask);
            bytes.push(best_q8);
        }
        let entries_offset = bytes.len();
        for &(koff, klen, meta, cost_q) in &built.entries {
            bytes.extend_from_slice(&koff.to_le_bytes());
            bytes.push(klen);
            bytes.push(meta);
            bytes.extend_from_slice(&cost_q.to_le_bytes());
        }
        let arena_offset = bytes.len();
        bytes.extend_from_slice(&built.arena);
        let layout = NineKeyIndexLayout {
            path_count: built.paths.len(),
            entry_count: built.entries.len(),
            arena_bytes: built.arena.len(),
            buckets_offset,
            paths_offset,
            entries_offset,
            arena_offset,
        };
        (bytes, layout)
    }

    #[test]
    fn nine_key_index_groups_same_collapsed_path_and_preserves_repeat_flags() {
        let built = build_nine_key_index(&[
            // `cao'mei` (`226634 -> 2634`) 与 `bao'di` (`22634 -> 2634`) 共享同一折叠路径 `2→6→3→4`
            ("cao'mei".to_string(), 60_000),
            ("bao'di".to_string(), 20_000),
            ("ao'di".to_string(), 95_000),
            // `chi` (`244 -> 24`) 含末键重键，`cai` (`224 -> 24`) 含首键重键
            ("chi".to_string(), 300_000),
            ("cai".to_string(), 120_000),
            // 纯单键 `baba` (`2222 -> 2`) 折叠后长度 < 2，应被跳过
            ("ba'ba".to_string(), 500_000),
        ]);
        let (bytes, layout) = serialize_index(&built);
        assert!(layout.verify(&bytes));

        // 桶 (key 2 -> index 0, key 4 -> index 2)：应包含 `2→6→3→4`（长度 4）与 `2→4`（长度 2）
        let mut matched_len4 = Vec::new();
        let mask_2634 = (1u8 << 0) | (1u8 << 4) | (1u8 << 1) | (1u8 << 2);
        layout.for_each_bucket_paths(&bytes, 0, 2, mask_2634, 4, 4, 16, |packed, estart, ecount, _| {
            let mut entries = Vec::new();
            layout.for_each_path_entries(&bytes, estart, ecount, 8, |e| {
                entries.push((
                    e.pinyin_key.to_owned(),
                    e.syl_count,
                    e.starts_with_repeat,
                    e.ends_with_repeat,
                ));
            });
            matched_len4.push((packed, entries));
            true
        });
        assert_eq!(matched_len4.len(), 1);
        let keys: Vec<&str> = matched_len4[0].1.iter().map(|e| e.0.as_str()).collect();
        assert_eq!(keys, vec!["ao'di", "cao'mei", "bao'di"], "同路径应按词频降序排好");
        assert!(matched_len4[0].1[1].2, "cao'mei 应标记首键重键");

        // 检查 `2→4` 桶内 `chi` 与 `cai` 的首尾重键标记
        let mut flags = Vec::new();
        layout.for_each_bucket_paths(&bytes, 0, 2, (1u8 << 0) | (1u8 << 2), 2, 2, 8, |_, estart, ecount, _| {
            layout.for_each_path_entries(&bytes, estart, ecount, 8, |e| {
                flags.push((e.pinyin_key.to_owned(), e.starts_with_repeat, e.ends_with_repeat));
            });
            true
        });
        assert!(flags.iter().any(|(k, sr, er)| k == "chi" && !*sr && *er));
        assert!(flags.iter().any(|(k, sr, er)| k == "cai" && *sr && !*er));

        // 截断字节应被 `verify` 拒绝
        assert!(!layout.verify(&bytes[..bytes.len() - 1]));
    }

    #[test]
    fn dwell_seq_backfill_skips_head_and_matches_ordered_subseq_only() {
        let built = build_nine_key_index(&[
            ("zhe'ge'guo'cheng".to_string(), 300_000),
            ("wei'qu'ai'ni".to_string(), 200_000),
            ("wei'hua'bing".to_string(), 635), // 93482464 -> [7,1,2,6,0,2,4,2]
        ]);
        let (bytes, layout) = serialize_index(&built);
        let full_mask = 0xffu8;
        let dwell_seq = [1u8, 2, 6, 0, 2, 4];
        let dwell_mask = (1u8 << 1) | (1u8 << 2) | (1u8 << 6) | (1u8 << 0) | (1u8 << 4);
        let mut hits = Vec::new();
        layout.for_each_bucket_paths_matching_dwell_seq(
            &bytes,
            7,
            2,
            full_mask,
            dwell_mask,
            &dwell_seq,
            6,
            16,
            2,
            16,
            |_, estart, ecount, _| {
                layout.for_each_path_entries(&bytes, estart, ecount, 4, |e| {
                    hits.push(e.pinyin_key.to_owned());
                });
                true
            },
        );
        assert_eq!(hits, vec!["wei'hua'bing"]);
        let bad_seq = [1u8, 6, 2, 0, 4];
        let mut bad_hits = 0usize;
        layout.for_each_bucket_paths_matching_dwell_seq(
            &bytes,
            7,
            2,
            full_mask,
            dwell_mask,
            &bad_seq,
            6,
            16,
            2,
            16,
            |_, _, _, _| {
                bad_hits += 1;
                true
            },
        );
        assert_eq!(bad_hits, 0);
    }

    #[test]
    fn find_bucket_path_locates_exact_packed_path_and_returns_none_on_miss() {
        let built = build_nine_key_index(&[
            ("kuai'di'dan'hao".to_string(), 1969),
            ("kuai'di'dan'gao".to_string(), 5000),
            ("cao'mei".to_string(), 60_000),
        ]);
        let (bytes, layout) = serialize_index(&built);
        // `kuai'di'dan'hao` 折叠键序 `582434326426` -> 下标 [3,6,0,2,1,2,1,0,4,2,0,4]
        let keys = [3u8, 6, 0, 2, 1, 2, 1, 0, 4, 2, 0, 4];
        let packed = pack_nine_key_path(&keys).unwrap();
        let (estart, ecount) = layout
            .find_bucket_path(&bytes, 3, 4, packed)
            .expect("应精确命中折叠路径");
        let mut found = Vec::new();
        layout.for_each_path_entries(&bytes, estart, ecount, 8, |e| {
            found.push(e.pinyin_key.to_owned());
        });
        assert!(found.contains(&"kuai'di'dan'hao".to_string()));
        assert!(found.contains(&"kuai'di'dan'gao".to_string()));
        // 错桶或不存在的路径必须返回 None
        assert!(layout.find_bucket_path(&bytes, 0, 4, packed).is_none());
        let missing = pack_nine_key_path(&[3u8, 6, 0, 4]).unwrap();
        assert!(layout.find_bucket_path(&bytes, 3, 4, missing).is_none());
    }
}
