//! `msime-glide.bin`（`MSGL` v1/v2）：只读 `mmap` 零拷贝滑行词库、`421×421` 音节 Bigram 先验表与全拼音节词 A* 前缀树。
//!
//! 将原本每次首字母滑行临时从 SQLite 聚合的 ~6 万条全拼词表与英文词表离线编译为单个只读二进制文件：
//! - **全拼 676 双端分桶（`26×26` 按起止字母分区）**：收录 ~18.5 万条 1–5 音节高频中文词条，桶内按词频降序排列，
//!   既消除每首字母首次滑行 ~12ms SQLite 聚合毛刺与扩展进程堆内存占用，又支持 `Preview` 档截断高优前缀实现极速预览；
//! - **全拼音节词前缀树 + A* 子树最小代价下界（`MSGL` v2）**：零堆分配 CSR 音节前缀树，每个节点保存完整词频代价与整棵子树最小代价，
//!   直接供束搜索在剪枝阶段前瞻真实多音节词并支持词界重回根节点组合短语；
//! - **英文 676 双端分桶（`26×26`）**：收录全部合法小写英文词条，同词不同大小写相邻排布以复用单次几何评分，
//!   并在文件头记录基准词 `the` 权重，使纯英文滑行零 SQLite 触盘；
//! - **`421×421` 量化 `u8` 音节 Bigram 转移表（~173 KB）**：直接供 `SyllableTrie` 束搜索在剪枝阶段区分自然中文音节组合与碎音节拼凑。
//!
//! 缺失、损坏或版本不匹配时返回 `None`；向后兼容读取 v1 文件（无词前缀树段）。

use std::collections::HashMap;
use std::fs::File;
use std::io::{BufWriter, Read, Write};
use std::num::NonZeroUsize;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, OnceLock, PoisonError};

use lru::LruCache;
use memmap2::{Mmap, MmapOptions};
use rusqlite::{Connection, OpenFlags};

use super::nine_key_index::{
    build_nine_key_index, NineKeyIndexEntry, NineKeyIndexLayout, NK_BUCKET_TABLE_BYTES,
    NK_ENTRY_BYTES, NK_PATH_BYTES,
};
use super::word_trie::{build_word_trie, WordTrieLayout};
#[path = "nine_key_four_char.rs"]
mod nine_key_four_char;
use crate::assets;
use crate::paths::RuntimePaths;
use crate::pinyin::syllables::{
    canonical_lattice_syllable, intact_pinyin_list, normalize_umlaut_aliases,
};

fn intact_syllable_index() -> &'static HashMap<&'static str, u16> {
    static INDEX: OnceLock<HashMap<&'static str, u16>> = OnceLock::new();
    INDEX.get_or_init(|| {
        intact_pinyin_list()
            .iter()
            .enumerate()
            .filter_map(|(i, &s)| u16::try_from(i).ok().map(|id| (s, id)))
            .collect()
    })
}

/// 将 `intact_pinyin_list()` 中 10 个 `umlaut` 别名音节（`jv/jve/qv/qve/xv/xve/yv/yve/lue/nue`）
/// O(1) 映射到构建期 `normalize_umlaut_aliases` 落表的规范音节下标，避免查表静默落入全零行。
fn canonical_bigram_syllable_ids() -> &'static [usize] {
    static MAP: OnceLock<Vec<usize>> = OnceLock::new();
    MAP.get_or_init(|| {
        let intact = intact_pinyin_list();
        let index = intact_syllable_index();
        intact
            .iter()
            .enumerate()
            .map(|(i, &syl)| {
                let canon = canonical_lattice_syllable(syl);
                index.get(canon).map_or(i, |&id| usize::from(id))
            })
            .collect()
    })
}

const MAGIC: &[u8; 4] = b"MSGL";
const VERSION_V1: u32 = 1;
const VERSION_V2: u32 = 2;
const VERSION_V3: u32 = 3;
const HEADER_V1_BYTES: usize = 72;
const HEADER_V2_BYTES: usize = 104;
const HEADER_V3_BYTES: usize = 136;
const FLAG_HAS_BIGRAM: u32 = 1 << 0;
const FLAG_HAS_WORD_TRIE: u32 = 1 << 1;
const FLAG_HAS_NINE_KEY_INDEX: u32 = 1 << 2;
const BUCKET_COUNT: usize = 26 * 26;
const BUCKET_TABLE_LEN: usize = BUCKET_COUNT + 1;
const BUCKET_TABLE_BYTES: usize = BUCKET_TABLE_LEN * 4;
const QP_ENTRY_BYTES: usize = 12;
/// 全拼条目 `syms` 字节高位标记：置 1 表示仅用于 26 键长词直扫的扩展层（Tier 1），
/// 严格排在桶内核心词（Tier 0，与 `SYLLABLE_CAPS` 完全一致）之后；常规与九键遍历遇此标记即早退，保证短词与九键零挤占、零开销。
const QP_SYMS_EXTENDED_LONG_BIT: u8 = 0x80;
const QP_SYMS_COUNT_MASK: u8 = 0x7f;
const EN_ENTRY_BYTES: usize = 24;

const MAX_QP_ENTRIES: usize = 600_000;
const MAX_EN_ENTRIES: usize = 250_000;
const MAX_ARENA_BYTES: usize = 24 * 1024 * 1024;
const SHARED_CACHE_CAPACITY: usize = 8;

/// 束搜索中音节 Bigram 缺失/生僻转移的最大额外先验罚分（轻量正则，避免误杀合法跨词短语）。
pub(crate) const SYLLABLE_BIGRAM_MAX_PENALTY: f32 = 0.42;

/// 进程级只读映射缓存（记住缺失文件，避免每次滑行重复 `stat`）。
static SHARED: OnceLock<Mutex<LruCache<PathBuf, Option<Arc<GlideLexiconBin>>>>> = OnceLock::new();

#[cfg(target_has_atomic = "64")]
mod phrase_cache;

pub struct GlideLexiconBin {
    #[cfg(target_has_atomic = "64")]
    phrase_cache: Option<phrase_cache::PhraseCache>,
    bytes: Mmap,
    syllable_count: usize,
    has_bigram: bool,
    bigram_offset: usize,
    qp_buckets_offset: usize,
    qp_entries_offset: usize,
    qp_entry_count: usize,
    qp_arena_offset: usize,
    qp_arena_bytes: usize,
    en_buckets_offset: usize,
    en_entries_offset: usize,
    en_entry_count: usize,
    en_arena_offset: usize,
    en_arena_bytes: usize,
    en_the_weight: i64,
    word_trie: Option<WordTrieLayout>,
    /// 加载期从词前缀树根节点出边一次性构建的 `syl_id -> 子节点` 直查表（缺边为 `u32::MAX`）。
    word_trie_root_children: Option<Box<[u32]>>,
    nine_key_index: Option<NineKeyIndexLayout>,
}

#[derive(Debug, Clone, Copy)]
pub struct GlideBinBuildStats {
    pub quanpin_entries: usize,
    pub english_entries: usize,
    pub bigram_nonzero_pairs: usize,
    pub word_trie_nodes: usize,
    pub nine_key_paths: usize,
    pub total_bytes: u64,
}

#[inline]
pub(crate) fn read_u16(slice: &[u8], offset: usize) -> u16 {
    u16::from_le_bytes([slice[offset], slice[offset + 1]])
}

#[inline]
pub(crate) fn read_u32(slice: &[u8], offset: usize) -> u32 {
    u32::from_le_bytes([
        slice[offset],
        slice[offset + 1],
        slice[offset + 2],
        slice[offset + 3],
    ])
}

#[inline]
fn read_i64(slice: &[u8], offset: usize) -> i64 {
    i64::from_le_bytes([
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

fn verify_monotonic_buckets(bytes: &[u8], offset: usize, entry_count: usize) -> bool {
    let end = match offset.checked_add(BUCKET_TABLE_BYTES) {
        Some(v) if v <= bytes.len() => v,
        _ => return false,
    };
    let slice = &bytes[offset..end];
    let first = read_u32(slice, 0) as usize;
    if first != 0 {
        return false;
    }
    let mut prev = 0usize;
    for i in 1..BUCKET_TABLE_LEN {
        let cur = read_u32(slice, i * 4) as usize;
        if cur < prev || cur > entry_count {
            return false;
        }
        prev = cur;
    }
    prev == entry_count
}

impl GlideLexiconBin {
    /// 加载并校验只读 `msime-glide.bin`（兼容 `MSGL` v1 与带音节词前缀树的 `MSGL` v2）；缺失、截断、魔数/版本不符或段越界时返回 `None`。
    #[allow(unsafe_code)]
    pub fn load(path: &Path) -> Option<Self> {
        if !std::fs::symlink_metadata(path).ok()?.file_type().is_file() {
            return None;
        }
        let mut file = crate::paths::open_file_no_follow(path).ok()?;
        let file_size = usize::try_from(file.metadata().ok()?.len()).ok()?;
        if file_size < HEADER_V1_BYTES {
            return None;
        }
        let mut header_v1 = [0u8; HEADER_V1_BYTES];
        file.read_exact(&mut header_v1).ok()?;
        if &header_v1[..4] != MAGIC {
            return None;
        }
        let version = read_u32(&header_v1, 4);
        if version != VERSION_V1 && version != VERSION_V2 && version != VERSION_V3 {
            return None;
        }
        let header_bytes = match version {
            VERSION_V3 => {
                if file_size < HEADER_V3_BYTES {
                    return None;
                }
                HEADER_V3_BYTES
            }
            VERSION_V2 => {
                if file_size < HEADER_V2_BYTES {
                    return None;
                }
                HEADER_V2_BYTES
            }
            _ => HEADER_V1_BYTES,
        };
        let syllable_count = read_u32(&header_v1, 8) as usize;
        let expected_syllables = intact_pinyin_list().len();
        if syllable_count != expected_syllables {
            return None;
        }
        let qp_entry_count = read_u32(&header_v1, 12) as usize;
        let qp_arena_bytes = read_u32(&header_v1, 16) as usize;
        let en_entry_count = read_u32(&header_v1, 20) as usize;
        let en_arena_bytes = read_u32(&header_v1, 24) as usize;
        let flags = read_u32(&header_v1, 28);
        let bigram_offset = read_u32(&header_v1, 32) as usize;
        let qp_buckets_offset = read_u32(&header_v1, 36) as usize;
        let qp_entries_offset = read_u32(&header_v1, 40) as usize;
        let qp_arena_offset = read_u32(&header_v1, 44) as usize;
        let en_buckets_offset = read_u32(&header_v1, 48) as usize;
        let en_entries_offset = read_u32(&header_v1, 52) as usize;
        let en_arena_offset = read_u32(&header_v1, 56) as usize;
        let en_the_weight = read_i64(&header_v1, 64);

        if qp_entry_count > MAX_QP_ENTRIES
            || en_entry_count > MAX_EN_ENTRIES
            || qp_arena_bytes > MAX_ARENA_BYTES
            || en_arena_bytes > MAX_ARENA_BYTES
        {
            return None;
        }

        let has_bigram = (flags & FLAG_HAS_BIGRAM) != 0;
        let has_word_trie = version >= VERSION_V2 && (flags & FLAG_HAS_WORD_TRIE) != 0;
        let has_nine_key_index = version >= VERSION_V3 && (flags & FLAG_HAS_NINE_KEY_INDEX) != 0;
        let bigram_len = syllable_count.checked_mul(syllable_count)?;
        let qp_entries_len = qp_entry_count.checked_mul(QP_ENTRY_BYTES)?;
        let en_entries_len = en_entry_count.checked_mul(EN_ENTRY_BYTES)?;

        let mut needed = header_bytes;
        if has_bigram {
            let end = bigram_offset.checked_add(bigram_len)?;
            if bigram_offset < header_bytes || end > file_size {
                return None;
            }
            needed = needed.max(end);
        }
        for &(off, len) in &[
            (qp_buckets_offset, BUCKET_TABLE_BYTES),
            (qp_entries_offset, qp_entries_len),
            (qp_arena_offset, qp_arena_bytes),
            (en_buckets_offset, BUCKET_TABLE_BYTES),
            (en_entries_offset, en_entries_len),
            (en_arena_offset, en_arena_bytes),
        ] {
            let end = off.checked_add(len)?;
            if off < header_bytes || end > file_size {
                return None;
            }
            needed = needed.max(end);
        }

        let word_trie = if version >= VERSION_V2 {
            let mut ext = [0u8; HEADER_V2_BYTES - HEADER_V1_BYTES];
            file.read_exact(&mut ext).ok()?;
            if has_word_trie {
                let node_count = read_u32(&ext, 0) as usize;
                let edge_count = read_u32(&ext, 4) as usize;
                let first_edge_offset = read_u32(&ext, 8) as usize;
                let word_cost_offset = read_u32(&ext, 12) as usize;
                let best_cost_offset = read_u32(&ext, 16) as usize;
                let edge_syl_offset = read_u32(&ext, 20) as usize;
                let edge_child_offset = read_u32(&ext, 24) as usize;
                let layout = WordTrieLayout {
                    node_count,
                    edge_count,
                    first_edge_offset,
                    word_cost_offset,
                    best_cost_offset,
                    edge_syl_offset,
                    edge_child_offset,
                };
                for &(off, len) in &[
                    (first_edge_offset, node_count.checked_add(1)?.checked_mul(4)?),
                    (word_cost_offset, node_count.checked_mul(2)?),
                    (best_cost_offset, node_count.checked_mul(2)?),
                    (edge_syl_offset, edge_count.checked_mul(2)?),
                    (edge_child_offset, edge_count.checked_mul(4)?),
                ] {
                    let end = off.checked_add(len)?;
                    if off < header_bytes || end > file_size {
                        return None;
                    }
                    needed = needed.max(end);
                }
                Some(layout)
            } else {
                None
            }
        } else {
            None
        };

        let nine_key_index = if version >= VERSION_V3 {
            let mut ext3 = [0u8; HEADER_V3_BYTES - HEADER_V2_BYTES];
            file.read_exact(&mut ext3).ok()?;
            if has_nine_key_index {
                let path_count = read_u32(&ext3, 0) as usize;
                let entry_count = read_u32(&ext3, 4) as usize;
                let arena_bytes = read_u32(&ext3, 8) as usize;
                let buckets_offset = read_u32(&ext3, 12) as usize;
                let paths_offset = read_u32(&ext3, 16) as usize;
                let entries_offset = read_u32(&ext3, 20) as usize;
                let arena_offset = read_u32(&ext3, 24) as usize;
                let layout = NineKeyIndexLayout {
                    path_count,
                    entry_count,
                    arena_bytes,
                    buckets_offset,
                    paths_offset,
                    entries_offset,
                    arena_offset,
                };
                for &(off, len) in &[
                    (buckets_offset, NK_BUCKET_TABLE_BYTES),
                    (paths_offset, path_count.checked_mul(NK_PATH_BYTES)?),
                    (entries_offset, entry_count.checked_mul(NK_ENTRY_BYTES)?),
                    (arena_offset, arena_bytes),
                ] {
                    let end = off.checked_add(len)?;
                    if off < header_bytes || end > file_size {
                        return None;
                    }
                    needed = needed.max(end);
                }
                Some(layout)
            } else {
                None
            }
        } else {
            None
        };

        // SAFETY: `msime-glide.bin` 作为只读随包/代次只读资产不会原地覆写，且映射长度 `needed <= file_size` 已校验。
        let bytes = unsafe { MmapOptions::new().len(needed).map(&file) }.ok()?;
        if bytes.len() != needed {
            return None;
        }
        if !verify_monotonic_buckets(&bytes, qp_buckets_offset, qp_entry_count)
            || !verify_monotonic_buckets(&bytes, en_buckets_offset, en_entry_count)
        {
            return None;
        }
        if let Some(ref wt) = word_trie {
            if !wt.verify(&bytes, syllable_count) {
                return None;
            }
        }
        if let Some(ref nk) = nine_key_index {
            if !nk.verify(&bytes) {
                return None;
            }
        }
        let word_trie_root_children =
            word_trie.map(|wt| wt.root_children(&bytes, syllable_count));
        // 仅对热结构清洁只读文件页（< 700 KB：音节 Bigram 表、词前缀树顶层、九键桶目录与热路径前段）
        // 发出非阻塞 `MADV_WILLNEED` 预读提示：不增加任何脏内存/Jetsam 计费，压平冷启前几笔的页面表抖动。
        #[cfg(unix)]
        {
            if has_bigram {
                let bigram_len = syllable_count.saturating_mul(syllable_count);
                let _ = bytes.advise_range(memmap2::Advice::WillNeed, bigram_offset, bigram_len);
            }
            if let Some(ref wt) = word_trie {
                let hot_wt = (wt.node_count + 1).saturating_mul(4).min(256 * 1024);
                let _ = bytes.advise_range(memmap2::Advice::WillNeed, wt.first_edge_offset, hot_wt);
            }
            if let Some(ref nk) = nine_key_index {
                let _ = bytes.advise_range(
                    memmap2::Advice::WillNeed,
                    nk.buckets_offset,
                    NK_BUCKET_TABLE_BYTES,
                );
                let hot_paths = nk
                    .path_count
                    .saturating_mul(NK_PATH_BYTES)
                    .min(256 * 1024);
                let _ = bytes.advise_range(memmap2::Advice::WillNeed, nk.paths_offset, hot_paths);
            }
        }
        Some(Self {
            bytes,
            syllable_count,
            has_bigram,
            bigram_offset,
            qp_buckets_offset,
            qp_entries_offset,
            qp_entry_count,
            qp_arena_offset,
            qp_arena_bytes,
            en_buckets_offset,
            en_entries_offset,
            en_entry_count,
            en_arena_offset,
            en_arena_bytes,
            en_the_weight,
            #[cfg(target_has_atomic = "64")]
            phrase_cache: word_trie.map(|_| phrase_cache::PhraseCache::new()),
            word_trie,
            word_trie_root_children,
            nine_key_index,
        })
    }

    /// 进程级按路径缓存映射；同一路径只 `stat` 和映射一次。
    pub fn shared(path: &Path) -> Option<Arc<Self>> {
        if path.as_os_str().is_empty() {
            return None;
        }
        let mut cache = SHARED
            .get_or_init(|| {
                Mutex::new(LruCache::new(
                    NonZeroUsize::new(SHARED_CACHE_CAPACITY).unwrap(),
                ))
            })
            .lock()
            .unwrap_or_else(PoisonError::into_inner);
        if let Some(hit) = cache.get(path) {
            return hit.clone();
        }
        let loaded = Self::load(path).map(Arc::new);
        cache.put(path.to_path_buf(), loaded.clone());
        loaded
    }

    /// 按运行目录契约查找可选的 `msime-glide.bin`：
    /// 1. `<resources>/msime-glide.bin`（桌面、测试与独立资源包）；
    /// 2. `<resources>/../glide-lexicon/msime-glide.bin`（iOS 随包兄弟目录，避免破坏 `EngineResources/` 词库锁校验）；
    /// 3. `<fallback_resources>/../glide-lexicon/msime-glide.bin`（在线更新切换词库代次后仍复用安装包内的滑行二进制）。
    pub fn resolve(paths: &RuntimePaths, fallback_resources: Option<&Path>) -> Option<Arc<Self>> {
        let direct = paths.resource(assets::GLIDE_LEXICON);
        if let Some(bin) = Self::shared(&direct) {
            return Some(bin);
        }
        if let Some(parent) = paths.resources.parent() {
            let sibling = parent
                .join(assets::GLIDE_LEXICON_DIRECTORY)
                .join(assets::GLIDE_LEXICON);
            if let Some(bin) = Self::shared(&sibling) {
                return Some(bin);
            }
        }
        if let Some(fallback) = fallback_resources {
            let direct_fb = fallback.join(assets::GLIDE_LEXICON);
            if let Some(bin) = Self::shared(&direct_fb) {
                return Some(bin);
            }
            if let Some(parent) = fallback.parent() {
                let sibling_fb = parent
                    .join(assets::GLIDE_LEXICON_DIRECTORY)
                    .join(assets::GLIDE_LEXICON);
                if let Some(bin) = Self::shared(&sibling_fb) {
                    return Some(bin);
                }
            }
        }
        None
    }

    #[inline]
    pub fn has_syllable_bigram(&self) -> bool {
        self.has_bigram
    }

    #[inline]
    pub fn has_word_trie(&self) -> bool {
        self.word_trie.is_some()
    }

    #[inline]
    pub fn has_nine_key_index(&self) -> bool {
        self.nine_key_index.is_some()
    }

    #[inline]
    pub fn nine_key_path_count(&self) -> usize {
        self.nine_key_index.map_or(0, |nk| nk.path_count)
    }

    /// 零拷贝遍历九键 `(first_key, last_key)` 桶内的唯一折叠路径（`MSGL` v3）。
    pub(crate) fn for_each_nine_key_bucket_paths(
        &self,
        first_key: usize,
        last_key: usize,
        near_key_mask: u8,
        min_collapsed: usize,
        max_collapsed: usize,
        max_matched: usize,
        f: impl FnMut(u64, u32, u16, f32) -> bool,
    ) -> bool {
        match self.nine_key_index {
            Some(nk) => nk.for_each_bucket_paths(
                &self.bytes,
                first_key,
                last_key,
                near_key_mask,
                min_collapsed,
                max_collapsed,
                max_matched,
                f,
            ),
            None => true,
        }
    }

    /// 跳过常规前 `skip_first_matched` 条命中后，按物理停顿键掩码与时序子序列零拷贝补扫大桶深处（`MSGL` v3）。
    #[allow(clippy::too_many_arguments)]
    pub(crate) fn for_each_nine_key_bucket_paths_matching_dwell_seq(
        &self,
        first_key: usize,
        last_key: usize,
        near_key_mask: u8,
        dwell_mask: u8,
        dwell_seq: &[u8],
        min_collapsed: usize,
        max_collapsed: usize,
        skip_first_matched: usize,
        max_matched: usize,
        f: impl FnMut(u64, u32, u16, f32) -> bool,
    ) -> bool {
        match self.nine_key_index {
            Some(nk) => nk.for_each_bucket_paths_matching_dwell_seq(
                &self.bytes,
                first_key,
                last_key,
                near_key_mask,
                dwell_mask,
                dwell_seq,
                min_collapsed,
                max_collapsed,
                skip_first_matched,
                max_matched,
                f,
            ),
            None => true,
        }
    }

    /// 零拷贝读取某条九键折叠路径下按清洗词频升序代价排列的前 `limit` 条规范全拼词条（`MSGL` v3）。
    pub(crate) fn for_each_nine_key_path_entries<'a>(
        &'a self,
        entry_start: u32,
        entry_count: u16,
        limit: usize,
        f: impl FnMut(NineKeyIndexEntry<'a>),
    ) {
        if let Some(nk) = self.nine_key_index {
            nk.for_each_path_entries(&self.bytes, entry_start, entry_count, limit, f);
        }
    }

    /// 零拷贝在 `(first_key, last_key)` 桶中精确查找指定 `packed_keys` 的词条区间并遍历前 `limit` 条（`MSGL` v3）。
    pub(crate) fn for_each_nine_key_exact_path_entries<'a>(
        &'a self,
        first_key: usize,
        last_key: usize,
        target_packed: u64,
        limit: usize,
        f: impl FnMut(NineKeyIndexEntry<'a>),
    ) {
        if let Some(nk) = self.nine_key_index {
            if let Some((entry_start, entry_count)) =
                nk.find_bucket_path(&self.bytes, first_key, last_key, target_packed)
            {
                nk.for_each_path_entries(&self.bytes, entry_start, entry_count, limit, f);
            }
        }
    }

    #[inline]
    pub fn word_trie_node_count(&self) -> usize {
        self.word_trie.map_or(0, |wt| wt.node_count)
    }

    #[inline]
    pub fn has_bigram(&self) -> bool {
        self.has_bigram
    }

    /// 零拷贝查询一段全拼音节序列的词级 A* 引导减免值（仅 `MSGL` v2 含词前缀树时生效，v1 返回 `0.0`）。
    #[inline]
    pub(crate) fn word_trie_phrase_bonus(&self, syl_ids: &[u16], complete_end: bool) -> f32 {
        let Some(trie) = self.word_trie else {
            return 0.0;
        };
        let compute = || match self.word_trie_root_children.as_deref() {
            Some(root_children) => trie.phrase_astar_bonus_with_root(
                &self.bytes,
                Some(root_children),
                syl_ids,
                complete_end,
            ),
            None => trie.phrase_astar_bonus(&self.bytes, syl_ids, complete_end),
        };
        #[cfg(target_has_atomic = "64")]
        if let Some(cache) = &self.phrase_cache {
            return cache.get(syl_ids, complete_end, compute);
        }
        compute()
    }

    /// 绕过跨请求共享的原子短语缓存，直接用本实例加载期根表计算 A* 引导减免值（供单笔解码的局部直映缓存未命中时调用）。
    #[inline]
    pub(crate) fn word_trie_phrase_bonus_direct(
        &self,
        syl_ids: &[u16],
        complete_end: bool,
    ) -> f32 {
        let Some(trie) = self.word_trie else {
            return 0.0;
        };
        match self.word_trie_root_children.as_deref() {
            Some(root_children) => trie.phrase_astar_bonus_with_root(
                &self.bytes,
                Some(root_children),
                syl_ids,
                complete_end,
            ),
            None => trie.phrase_astar_bonus(&self.bytes, syl_ids, complete_end),
        }
    }

    /// 零拷贝在词前缀树中从 `node` 沿 `syl_id` 步进到子节点（无词前缀树或无出边时返回 `None`）。
    #[inline]
    pub(crate) fn word_trie_step(&self, node: u32, syl_id: u16) -> Option<u32> {
        self.word_trie
            .and_then(|wt| wt.step(&self.bytes, node, syl_id))
    }

    /// 查询词前缀树节点 `node` 构成完整词条时的量化稀疏度代价（`0.0..=6.0`，非完整词返回 `None`）。
    #[inline]
    pub(crate) fn word_trie_word_cost(&self, node: u32) -> Option<f32> {
        self.word_trie.and_then(|wt| wt.word_cost(&self.bytes, node))
    }

    /// 查询词前缀树节点 `node` 子树中最小完整词代价（可容许词前缀下界）。
    #[inline]
    pub(crate) fn word_trie_best_cost(&self, node: u32) -> Option<f32> {
        self.word_trie.and_then(|wt| wt.best_cost(&self.bytes, node))
    }

    /// 按以 `'` 分隔的全拼读音零拷贝查询词前缀树中对应完整词的量化稀疏度代价（`0.0..=6.0`）。
    ///
    /// 无前缀树或超过 5 音节／未收录时返回 `None`。
    pub(crate) fn word_trie_reading_cost(&self, reading: &str) -> Option<f32> {
        let wt = self.word_trie?;
        if reading.is_empty() {
            return None;
        }
        let index = intact_syllable_index();
        let mut node = 0u32;
        let mut count = 0usize;
        for part in reading.split('\'') {
            if part.is_empty() || count >= 5 {
                return None;
            }
            let canonical = canonical_lattice_syllable(part);
            let &syl_id = index.get(canonical)?;
            node = wt.step(&self.bytes, node, syl_id)?;
            count += 1;
        }
        wt.word_cost(&self.bytes, node)
    }

    #[inline]
    pub fn quanpin_entry_count(&self) -> usize {
        self.qp_entry_count
    }

    #[inline]
    pub fn english_entry_count(&self) -> usize {
        self.en_entry_count
    }

    /// 英文高频基准词 `the` 权重的千分之一，供离线英文滑行免 SQLite 计算频度下限。
    #[inline]
    pub fn english_weight_floor(&self) -> Option<i64> {
        (self.en_the_weight > 0).then(|| (self.en_the_weight / 1_000).max(1))
    }

    /// 查询相邻音节 `(prev_syl, next_syl)` 的量化转移罚分（`0.0` 表示极自然高频组合，最高 [`SYLLABLE_BIGRAM_MAX_PENALTY`]）。
    ///
    /// 契约保证：
    /// - 未携带二元表（`!has_bigram`）时恒返回 `0.0`；
    /// - 携带二元表但任一 ID 越界（如哨兵 `u16::MAX`）时返回最大罚分 [`SYLLABLE_BIGRAM_MAX_PENALTY`]，绝不静默当成零罚分；
    /// - 10 个 `umlaut` 别名音节（`lue/nue/jv/qv/xv/yv/...`）自动规约到其规范音节行列后再查表。
    #[inline]
    pub fn syllable_bigram_penalty(&self, prev_syl: usize, next_syl: usize) -> f32 {
        if !self.has_bigram {
            return 0.0;
        }
        if prev_syl >= self.syllable_count || next_syl >= self.syllable_count {
            return SYLLABLE_BIGRAM_MAX_PENALTY;
        }
        let canon = canonical_bigram_syllable_ids();
        let p = canon.get(prev_syl).copied().unwrap_or(prev_syl);
        let n = canon.get(next_syl).copied().unwrap_or(next_syl);
        let raw = self.bytes[self.bigram_offset + p * self.syllable_count + n];
        if raw == 0 {
            SYLLABLE_BIGRAM_MAX_PENALTY
        } else {
            SYLLABLE_BIGRAM_MAX_PENALTY * (1.0 - f32::from(raw) / 255.0)
        }
    }

    /// 零拷贝遍历全拼 `(first, last)` 双端分桶（`first`/`last` 为 `0..26`），桶内已按词频降序排好。
    /// 回调返回 `false` 时立即提前终止，用于硬时间预算保护。
    pub(crate) fn for_each_quanpin_bucket_filtered_budgeted(
        &self,
        first: usize,
        last: usize,
        near_mask: u32,
        max_len: &mut usize,
        max_entries: usize,
        mut f: impl FnMut(&str, &mut usize) -> bool,
    ) -> bool {
        if first >= 26 || last >= 26 || self.qp_entry_count == 0 {
            return true;
        }
        let bucket = first * 26 + last;
        let b_off = self.qp_buckets_offset + bucket * 4;
        let start = read_u32(&self.bytes, b_off) as usize;
        let mut end = read_u32(&self.bytes, b_off + 4) as usize;
        if max_entries > 0 {
            end = end.min(start.saturating_add(max_entries));
        }
        let arena = &self.bytes[self.qp_arena_offset..self.qp_arena_offset + self.qp_arena_bytes];
        for idx in start..end {
            let e_off = self.qp_entries_offset + idx * QP_ENTRY_BYTES;
            if (self.bytes[e_off + 9] & QP_SYMS_EXTENDED_LONG_BIT) != 0 {
                break;
            }
            let mask = read_u32(&self.bytes, e_off + 4);
            if (mask & !near_mask) != 0 {
                continue;
            }
            let l_len = usize::from(self.bytes[e_off + 8]);
            if *max_len > 0 && l_len > *max_len {
                continue;
            }
            let l_off = read_u32(&self.bytes, e_off) as usize;
            let Some(slice) = arena.get(l_off..l_off + l_len) else {
                continue;
            };
            let Ok(letters) = std::str::from_utf8(slice) else {
                continue;
            };
            if !f(letters, max_len) {
                return false;
            }
        }
        true
    }

    /// 零拷贝遍历全拼 `(first, last)` 双端分桶（同时按位掩码与 `min_len..=max_len` O(1) 过滤，
    /// `max_matched > 0` 仅统计通过长度与掩码过滤后的实际评估条目，避免长轨迹大桶被高频短词占满预算而漏扫 4 字词）。
    pub(crate) fn for_each_quanpin_bucket_len_filtered_budgeted<'a>(
        &'a self,
        first: usize,
        last: usize,
        near_mask: u32,
        min_len: usize,
        max_len: &mut usize,
        max_matched: usize,
        mut f: impl FnMut(&'a str, &mut usize) -> bool,
    ) -> bool {
        if first >= 26 || last >= 26 || self.qp_entry_count == 0 {
            return true;
        }
        let bucket = first * 26 + last;
        let b_off = self.qp_buckets_offset + bucket * 4;
        let start = read_u32(&self.bytes, b_off) as usize;
        let end = read_u32(&self.bytes, b_off + 4) as usize;
        let arena = &self.bytes[self.qp_arena_offset..self.qp_arena_offset + self.qp_arena_bytes];
        let mut matched = 0usize;
        for idx in start..end {
            let e_off = self.qp_entries_offset + idx * QP_ENTRY_BYTES;
            if (self.bytes[e_off + 9] & QP_SYMS_EXTENDED_LONG_BIT) != 0 {
                break;
            }
            let mask = read_u32(&self.bytes, e_off + 4);
            if (mask & !near_mask) != 0 {
                continue;
            }
            let l_len = usize::from(self.bytes[e_off + 8]);
            if l_len < min_len || (*max_len > 0 && l_len > *max_len) {
                continue;
            }
            if max_matched > 0 && matched >= max_matched {
                break;
            }
            matched += 1;
            let l_off = read_u32(&self.bytes, e_off) as usize;
            let Some(slice) = arena.get(l_off..l_off + l_len) else {
                continue;
            };
            let Ok(letters) = std::str::from_utf8(slice) else {
                continue;
            };
            if !f(letters, max_len) {
                return false;
            }
        }
        true
    }

    /// 零拷贝遍历全拼 `(first, last)` 双端分桶中满足 `syms >= min_syms` 且 `l_len >= min_len` 的长词条目，
    /// 供长笔画直扫 3–4 字常用词而不受桶前段 2 字词 `per_bucket_cap` 截断影响。
    #[allow(dead_code)]
    pub(crate) fn for_each_quanpin_bucket_long_words<'a>(
        &'a self,
        first: usize,
        last: usize,
        near_mask: u32,
        min_syms: u8,
        min_len: usize,
        max_len: &mut usize,
        max_matched: usize,
        mut f: impl FnMut(&'a str, &mut usize) -> bool,
    ) -> bool {
        if first >= 26 || last >= 26 || self.qp_entry_count == 0 {
            return true;
        }
        let bucket = first * 26 + last;
        let b_off = self.qp_buckets_offset + bucket * 4;
        let start = read_u32(&self.bytes, b_off) as usize;
        let end = read_u32(&self.bytes, b_off + 4) as usize;
        let arena = &self.bytes[self.qp_arena_offset..self.qp_arena_offset + self.qp_arena_bytes];
        let mut matched = 0usize;
        for idx in start..end {
            let e_off = self.qp_entries_offset + idx * QP_ENTRY_BYTES;
            let syms = self.bytes[e_off + 9] & QP_SYMS_COUNT_MASK;
            if syms < min_syms {
                continue;
            }
            let l_len = usize::from(self.bytes[e_off + 8]);
            if l_len < min_len || (*max_len > 0 && l_len > *max_len) {
                continue;
            }
            let mask = read_u32(&self.bytes, e_off + 4);
            if (mask & !near_mask) != 0 {
                continue;
            }
            if max_matched > 0 && matched >= max_matched {
                break;
            }
            matched += 1;
            let l_off = read_u32(&self.bytes, e_off) as usize;
            let Some(slice) = arena.get(l_off..l_off + l_len) else {
                continue;
            };
            let Ok(letters) = std::str::from_utf8(slice) else {
                continue;
            };
            if !f(letters, max_len) {
                return false;
            }
        }
        true
    }

    /// 零拷贝遍历全拼 `(first, last)` 双端分桶中音节数 `<= max_syms` 的高频词，
    /// 向回调提供 `(letters, weight_q, syms)`，供长笔画双段组合桥接器零分配检索前后半词。
    #[allow(dead_code)]
    pub(crate) fn for_each_quanpin_bucket_by_syms<'a>(
        &'a self,
        first: usize,
        last: usize,
        near_mask: u32,
        max_syms: u8,
        min_weight_q: u16,
        max_matched: usize,
        mut f: impl FnMut(&'a str, u16, u8),
    ) {
        if first >= 26 || last >= 26 || self.qp_entry_count == 0 {
            return;
        }
        let bucket = first * 26 + last;
        let b_off = self.qp_buckets_offset + bucket * 4;
        let start = read_u32(&self.bytes, b_off) as usize;
        let end = read_u32(&self.bytes, b_off + 4) as usize;
        let arena = &self.bytes[self.qp_arena_offset..self.qp_arena_offset + self.qp_arena_bytes];
        let mut matched = 0usize;
        for idx in start..end {
            let e_off = self.qp_entries_offset + idx * QP_ENTRY_BYTES;
            let raw_syms = self.bytes[e_off + 9];
            if (raw_syms & QP_SYMS_EXTENDED_LONG_BIT) != 0 {
                break;
            }
            let weight_q = read_u16(&self.bytes, e_off + 10);
            // 桶内核心层严格按 `weight_q` 降序排列，低于下限立即早退。
            if weight_q < min_weight_q {
                break;
            }
            let syms = raw_syms & QP_SYMS_COUNT_MASK;
            if syms == 0 || syms > max_syms {
                continue;
            }
            let mask = read_u32(&self.bytes, e_off + 4);
            if (mask & !near_mask) != 0 {
                continue;
            }
            let l_len = usize::from(self.bytes[e_off + 8]);
            if l_len < 2 {
                continue;
            }
            let l_off = read_u32(&self.bytes, e_off) as usize;
            let Some(slice) = arena.get(l_off..l_off + l_len) else {
                continue;
            };
            let Ok(letters) = std::str::from_utf8(slice) else {
                continue;
            };
            f(letters, weight_q, syms);
            matched += 1;
            if max_matched > 0 && matched >= max_matched {
                break;
            }
        }
    }

    /// 与 `for_each_quanpin_bucket_len_filtered_budgeted` 语义完全一致，但直接回调 `arena` 字节切片，
    /// 热路径零 `from_utf8` 校验成本，保留给需要纯字节解析的词典计分调用方。
    pub(crate) fn for_each_quanpin_bucket_len_filtered_budgeted_bytes<'a>(
        &'a self,
        first: usize,
        last: usize,
        near_mask: u32,
        min_len: usize,
        max_len: &mut usize,
        max_matched: usize,
        mut f: impl FnMut(&'a [u8], &mut usize) -> bool,
    ) -> bool {
        if first >= 26 || last >= 26 || self.qp_entry_count == 0 {
            return true;
        }
        let bucket = first * 26 + last;
        let b_off = self.qp_buckets_offset + bucket * 4;
        let start = read_u32(&self.bytes, b_off) as usize;
        let end = read_u32(&self.bytes, b_off + 4) as usize;
        let arena = &self.bytes[self.qp_arena_offset..self.qp_arena_offset + self.qp_arena_bytes];
        let mut matched = 0usize;
        for idx in start..end {
            let e_off = self.qp_entries_offset + idx * QP_ENTRY_BYTES;
            if (self.bytes[e_off + 9] & QP_SYMS_EXTENDED_LONG_BIT) != 0 {
                break;
            }
            let mask = read_u32(&self.bytes, e_off + 4);
            if (mask & !near_mask) != 0 {
                continue;
            }
            let l_len = usize::from(self.bytes[e_off + 8]);
            if l_len < min_len || (*max_len > 0 && l_len > *max_len) {
                continue;
            }
            if max_matched > 0 && matched >= max_matched {
                break;
            }
            matched += 1;
            let l_off = read_u32(&self.bytes, e_off) as usize;
            let Some(slice) = arena.get(l_off..l_off + l_len) else {
                continue;
            };
            if !f(slice, max_len) {
                return false;
            }
        }
        true
    }

    /// 与 `for_each_quanpin_bucket_long_words` 语义一致，直接回调 `arena` 字节切片。
    pub(crate) fn for_each_quanpin_bucket_long_words_bytes<'a>(
        &'a self,
        first: usize,
        last: usize,
        near_mask: u32,
        min_syms: u8,
        min_len: usize,
        max_len: &mut usize,
        max_matched: usize,
        mut f: impl FnMut(&'a [u8], &mut usize) -> bool,
    ) -> bool {
        if first >= 26 || last >= 26 || self.qp_entry_count == 0 {
            return true;
        }
        let bucket = first * 26 + last;
        let b_off = self.qp_buckets_offset + bucket * 4;
        let start = read_u32(&self.bytes, b_off) as usize;
        let end = read_u32(&self.bytes, b_off + 4) as usize;
        let arena = &self.bytes[self.qp_arena_offset..self.qp_arena_offset + self.qp_arena_bytes];
        let mut matched = 0usize;
        for idx in start..end {
            let e_off = self.qp_entries_offset + idx * QP_ENTRY_BYTES;
            let syms = self.bytes[e_off + 9] & QP_SYMS_COUNT_MASK;
            if syms < min_syms {
                continue;
            }
            let l_len = usize::from(self.bytes[e_off + 8]);
            if l_len < min_len || (*max_len > 0 && l_len > *max_len) {
                continue;
            }
            let mask = read_u32(&self.bytes, e_off + 4);
            if (mask & !near_mask) != 0 {
                continue;
            }
            if max_matched > 0 && matched >= max_matched {
                break;
            }
            matched += 1;
            let l_off = read_u32(&self.bytes, e_off) as usize;
            let Some(slice) = arena.get(l_off..l_off + l_len) else {
                continue;
            };
            if !f(slice, max_len) {
                return false;
            }
        }
        true
    }

    /// 与 `for_each_quanpin_bucket_by_syms` 语义一致，回调 `(arena 字节切片, weight_q, syms)`。
    pub(crate) fn for_each_quanpin_bucket_by_syms_bytes<'a>(
        &'a self,
        first: usize,
        last: usize,
        near_mask: u32,
        max_syms: u8,
        min_weight_q: u16,
        max_matched: usize,
        mut f: impl FnMut(&'a [u8], u16, u8),
    ) {
        if first >= 26 || last >= 26 || self.qp_entry_count == 0 {
            return;
        }
        let bucket = first * 26 + last;
        let b_off = self.qp_buckets_offset + bucket * 4;
        let start = read_u32(&self.bytes, b_off) as usize;
        let end = read_u32(&self.bytes, b_off + 4) as usize;
        let arena = &self.bytes[self.qp_arena_offset..self.qp_arena_offset + self.qp_arena_bytes];
        let mut matched = 0usize;
        for idx in start..end {
            let e_off = self.qp_entries_offset + idx * QP_ENTRY_BYTES;
            let raw_syms = self.bytes[e_off + 9];
            if (raw_syms & QP_SYMS_EXTENDED_LONG_BIT) != 0 {
                break;
            }
            let weight_q = read_u16(&self.bytes, e_off + 10);
            if weight_q < min_weight_q {
                break;
            }
            let syms = raw_syms & QP_SYMS_COUNT_MASK;
            if syms == 0 || syms > max_syms {
                continue;
            }
            let mask = read_u32(&self.bytes, e_off + 4);
            if (mask & !near_mask) != 0 {
                continue;
            }
            let l_len = usize::from(self.bytes[e_off + 8]);
            if l_len < 2 {
                continue;
            }
            let l_off = read_u32(&self.bytes, e_off) as usize;
            let Some(slice) = arena.get(l_off..l_off + l_len) else {
                continue;
            };
            f(slice, weight_q, syms);
            matched += 1;
            if max_matched > 0 && matched >= max_matched {
                break;
            }
        }
    }

    /// 零拷贝遍历全拼 `(first, last)` 双端分桶（保留兼容接口）。
    #[allow(dead_code)]
    pub fn for_each_quanpin_bucket_filtered(
        &self,
        first: usize,
        last: usize,
        near_mask: u32,
        max_len: &mut usize,
        max_entries: usize,
        mut f: impl FnMut(&str, &mut usize),
    ) {
        let _ = self.for_each_quanpin_bucket_filtered_budgeted(
            first,
            last,
            near_mask,
            max_len,
            max_entries,
            |letters, live_max_len| {
                f(letters, live_max_len);
                true
            },
        );
    }

    /// 零拷贝遍历英文 `(first, last)` 双端分桶（`first`/`last` 为 `0..26`），同词不同大小写相邻排列。
    pub fn for_each_english_bucket(
        &self,
        first: usize,
        last: usize,
        mut f: impl FnMut(&str, &str, i64, u32, u8),
    ) {
        if first >= 26 || last >= 26 || self.en_entry_count == 0 {
            return;
        }
        let bucket = first * 26 + last;
        let b_off = self.en_buckets_offset + bucket * 4;
        let start = read_u32(&self.bytes, b_off) as usize;
        let end = read_u32(&self.bytes, b_off + 4) as usize;
        let arena = &self.bytes[self.en_arena_offset..self.en_arena_offset + self.en_arena_bytes];
        for idx in start..end {
            let e_off = self.en_entries_offset + idx * EN_ENTRY_BYTES;
            let w_off = read_u32(&self.bytes, e_off) as usize;
            let d_off = read_u32(&self.bytes, e_off + 4) as usize;
            let mask = read_u32(&self.bytes, e_off + 8);
            let weight = read_i64(&self.bytes, e_off + 12);
            let w_len = usize::from(self.bytes[e_off + 20]);
            let d_len = usize::from(self.bytes[e_off + 21]);
            let entry_last = self.bytes[e_off + 22];
            let (Some(w_slice), Some(d_slice)) = (
                arena.get(w_off..w_off + w_len),
                arena.get(d_off..d_off + d_len),
            ) else {
                continue;
            };
            let (Ok(word), Ok(display)) = (std::str::from_utf8(w_slice), std::str::from_utf8(d_slice)) else {
                continue;
            };
            f(word, display, weight, mask, entry_last);
        }
    }
}

/// 从出货 `msime-pinyin.db` 与可选 `msime-english.db` 离线编译生成 `msime-glide.bin`（`MSGL` v1）。
/// - 全拼收录 1–5 音节高频词条（总计 ~18.5 万条）并按 `26×26` 双端分桶 + 桶内词频降序写入；
/// - 基于全部 2–5 音节词条聚合统计 `421×421` 音节二元转移表；
/// - 英文收录全部合法小写词条（2..=30 字母），共享相同 `word`/`display` 切片去重存储。
pub fn build_glide_lexicon_bin(
    pinyin_db_path: &Path,
    english_db_path: Option<&Path>,
    output_path: &Path,
) -> std::io::Result<GlideBinBuildStats> {
    let py_conn = Connection::open_with_flags(pinyin_db_path, OpenFlags::SQLITE_OPEN_READ_ONLY)
        .map_err(|e| std::io::Error::new(std::io::ErrorKind::Other, format!("open pinyin db: {e}")))?;

    let intact = intact_pinyin_list();
    let syl_count = intact.len();
    let syl_index: HashMap<&'static str, usize> = intact
        .iter()
        .enumerate()
        .map(|(i, &s)| (s, i))
        .collect();

    // 1. 聚合统计 421×421 音节二元转移 + 收集 1–5 音节全拼词条。
    let mut bigram_weight = vec![0.0f64; syl_count * syl_count];
    let mut bigram_count = vec![0u32; syl_count * syl_count];

    // 词前缀树与九键索引保持紧凑高权上限（1–2 音节全收，3 音节前 6 万，4 音节前 4.5 万，5 音节前 1 万），不膨胀内存也不扰动九键排序。
    const SYLLABLE_CAPS: [(usize, usize); 5] = [
        (1, 1_000),
        (2, 80_000),
        (3, 60_000),
        (4, 45_000),
        (5, 10_000),
    ];
    // 仅追加进 26 键只读 `mmap` 双端直评桶（每条 23 字节）的 3–4 音节长词扩展名额：
    // 覆盖所有中高权 3–4 字词（如 `早上好`/`晚上好`/`明天见`/`快递单号`）及高频 2+2 组合短语（如 `谷歌邮箱`），保留真实 `raw_weight` 排序，绝不挤占桶前段 2 字词。
    const QP_LONG_RAW_CAPS: [(usize, usize); 2] = [(3, 180_000), (4, 180_000)];
    const QP_LONG_COMP_EXTRA_CAPS: [(usize, usize); 2] = [(3, 20_000), (4, 65_000)];

    let mut existing_tables: Vec<String> = Vec::new();
    {
        let mut stmt = py_conn
            .prepare("SELECT name FROM sqlite_master WHERE type='table' AND name LIKE 'tbl_%'")
            .map_err(|e| std::io::Error::new(std::io::ErrorKind::Other, e.to_string()))?;
        let mut rows = stmt
            .query([])
            .map_err(|e| std::io::Error::new(std::io::ErrorKind::Other, e.to_string()))?;
        while let Ok(Some(row)) = rows.next() {
            if let Ok(name) = row.get::<_, String>(0) {
                existing_tables.push(name);
            }
        }
    }

    let mut per_len_rows: [Vec<(String, u8, i64)>; 6] = std::array::from_fn(|_| Vec::new());
    for table in &existing_tables {
        let mut parts = table.split('_');
        let (Some("tbl"), Some(len_str), Some(ch_str), None) =
            (parts.next(), parts.next(), parts.next(), parts.next())
        else {
            continue;
        };
        let Ok(syl_len) = len_str.parse::<usize>() else {
            continue;
        };
        if !(1..=5).contains(&syl_len) || ch_str.len() != 1 {
            continue;
        }
        let sql = format!("SELECT key, MAX(weight) FROM {table} GROUP BY key");
        let Ok(mut stmt) = py_conn.prepare(&sql) else {
            continue;
        };
        let Ok(mut rows) = stmt.query([]) else {
            continue;
        };
        while let Ok(Some(row)) = rows.next() {
            let Ok(key) = row.get::<_, String>(0) else {
                continue;
            };
            let weight = row.get::<_, i64>(1).unwrap_or(0).max(0);
            if syl_len >= 2 {
                let mut segs: Vec<String> = key.split('\'').map(|s| s.to_owned()).collect();
                normalize_umlaut_aliases(&mut segs);
                let mut prev_id: Option<usize> = None;
                for seg in &segs {
                    let cur_id = syl_index.get(seg.as_str()).copied();
                    if let (Some(p), Some(c)) = (prev_id, cur_id) {
                        let slot = p * syl_count + c;
                        bigram_weight[slot] += (weight.max(1)) as f64;
                        bigram_count[slot] = bigram_count[slot].saturating_add(1);
                    }
                    prev_id = cur_id;
                }
            }
            per_len_rows[syl_len].push((key, syl_len as u8, weight));
        }
    }

    // 与 `PinyinDatabase` 对齐：仅在存在 `metadata` 元信息表的真实主词库中并入内置高频补词表，
    // 使内置 2–4 字现代高频词按温和分层权重原生进入 `word_trie`、`nine_key_index` 与 `qp_dedup`，避免干扰微型单测夹具。
    let has_metadata_table = py_conn
        .query_row(
            "SELECT 1 FROM sqlite_master WHERE type='table' AND name='metadata' LIMIT 1",
            [],
            |_| Ok(()),
        )
        .is_ok();
    if has_metadata_table {
        let mut by_len_index: [HashMap<String, usize>; 6] = std::array::from_fn(|_| HashMap::new());
        for syl_len in 2..=5 {
            let map = &mut by_len_index[syl_len];
            map.reserve(per_len_rows[syl_len].len());
            for (idx, (k, _, _)) in per_len_rows[syl_len].iter().enumerate() {
                map.entry(k.clone()).or_insert(idx);
            }
        }
        for entry in crate::dictionary::supplement::all_entries() {
            let syl_len = entry.key.bytes().filter(|&b| b == b'\'').count() + 1;
            if !(2..=5).contains(&syl_len) {
                continue;
            }
            let list = &mut per_len_rows[syl_len];
            if let Some(&idx) = by_len_index[syl_len].get(entry.key) {
                if entry.weight > list[idx].2 {
                    list[idx].2 = entry.weight;
                }
            } else {
                let idx = list.len();
                list.push((entry.key.to_owned(), syl_len as u8, entry.weight));
                by_len_index[syl_len].insert(entry.key.to_owned(), idx);
            }
        }
    }

    // 量化 421×421 音节 Bigram 表到 u8（1..=255，未出现为 0）。
    let mut raw_scores: Vec<f64> = Vec::new();
    for slot in 0..(syl_count * syl_count) {
        if bigram_count[slot] > 0 {
            let score = (1.0 + bigram_weight[slot]).ln() + 0.5 * (1.0 + bigram_count[slot] as f64).ln();
            raw_scores.push(score);
        }
    }
    raw_scores.sort_by(|a, b| a.total_cmp(b));
    let score_min = raw_scores.first().copied().unwrap_or(0.0);
    let score_hi = if raw_scores.is_empty() {
        1.0
    } else {
        let p99 = ((raw_scores.len() - 1) * 995) / 1000;
        raw_scores[p99].max(score_min + 1e-3)
    };
    let mut bigram_u8 = vec![0u8; syl_count * syl_count];
    let mut bigram_nonzero_pairs = 0usize;
    for slot in 0..(syl_count * syl_count) {
        if bigram_count[slot] == 0 {
            continue;
        }
        bigram_nonzero_pairs += 1;
        let score = (1.0 + bigram_weight[slot]).ln() + 0.5 * (1.0 + bigram_count[slot] as f64).ln();
        let norm = ((score - score_min) / (score_hi - score_min)).clamp(0.0, 1.0);
        bigram_u8[slot] = (1.0 + norm * 254.0).round().clamp(1.0, 255.0) as u8;
    }

    // 建立 1–2 音节词频索引，供 3–4 音节词评估组合常用度（如「谷歌邮箱」原权 100 但「谷歌」28万+「邮箱」22万，
    // 「快递单号」原权 1969 但「快递」11.8万+「单号」6182），避免日常常用多字组合被生僻四字词挤出离线滑行库。
    let mut short_weights: HashMap<String, i64> =
        HashMap::with_capacity(per_len_rows[1].len() + per_len_rows[2].len());
    for syl_len in [1usize, 2usize] {
        for (key, _, weight) in &per_len_rows[syl_len] {
            let entry = short_weights.entry(key.clone()).or_insert(*weight);
            if *weight > *entry {
                *entry = *weight;
            }
        }
    }
    let subword_effective_weight = |key: &str, syl_len: usize, raw_weight: i64| -> i64 {
        let mut best = raw_weight;
        if syl_len == 3 {
            let mut parts = key.split('\'');
            if let (Some(a), Some(b), Some(c), None) =
                (parts.next(), parts.next(), parts.next(), parts.next())
            {
                let ab = format!("{a}'{b}");
                if let (Some(&w1), Some(&w2)) = (short_weights.get(&ab), short_weights.get(c)) {
                    // 2+1 组合取子词短板并适度折减，仅当两段均为真实高频词时提升排序优先级。
                    best = best.max(w1.min(w2) / 3);
                }
                let bc = format!("{b}'{c}");
                if let (Some(&w1), Some(&w2)) = (short_weights.get(a), short_weights.get(&bc)) {
                    best = best.max(w1.min(w2) / 3);
                }
            }
        } else if syl_len == 4 {
            let mut parts = key.split('\'');
            if let (Some(a), Some(b), Some(c), Some(d), None) = (
                parts.next(),
                parts.next(),
                parts.next(),
                parts.next(),
                parts.next(),
            ) {
                let ab = format!("{a}'{b}");
                let cd = format!("{c}'{d}");
                if let (Some(&w1), Some(&w2)) = (short_weights.get(&ab), short_weights.get(&cd)) {
                    // 2+2 组合取两段 2 字词的几何均值折减，识别「谷歌+邮箱」「快递+单号」等高频生活短语。
                    let geo = ((w1.max(1) as f64) * (w2.max(1) as f64)).sqrt() as i64;
                    let bounded = geo.min(w1.min(w2).saturating_mul(4));
                    best = best.max(bounded / 2);
                }
            }
        }
        best
    };

    // 去重压缩全拼词条（同字母串保留最高真实权重，绝不虚高 3–4 字词的 `weight_q` 以免挤出桶前段 2 字词）；
    // 先按真实权重取常规上限，再对 3–4 音节词按子词组合常用度补录高频日常短语（如「谷歌邮箱」「快递单号」「早上好」「晚上好」「明天见」）。
    let mut qp_dedup: HashMap<String, (u8, i64)> = HashMap::new();
    let mut trie_dedup: HashMap<String, i64> = HashMap::new();
    fn extract_valid_letters(key: &str) -> Option<String> {
        let mut letters = String::with_capacity(key.len());
        for b in key.bytes() {
            if b == b'\'' {
                continue;
            }
            if !b.is_ascii_lowercase() {
                return None;
            }
            letters.push(char::from(b));
        }
        if !(2..=super::MAX_GLIDE_LETTERS).contains(&letters.len()) {
            return None;
        }
        Some(letters)
    }
    fn push_qp_extended(
        qp_dedup: &mut HashMap<String, (u8, i64)>,
        key: &str,
        syms: u8,
        eff_weight: i64,
    ) -> bool {
        let Some(letters) = extract_valid_letters(key) else {
            return false;
        };
        if let Some(existing) = qp_dedup.get_mut(&letters) {
            // 绝不改动核心层（Tier 0）的 `syms` 与真实权重；仅在同字母串同属扩展层（Tier 1）时取更高有效权重。
            if (existing.0 & QP_SYMS_EXTENDED_LONG_BIT) != 0 && eff_weight > existing.1 {
                existing.1 = eff_weight;
            }
            return false;
        }
        qp_dedup.insert(letters, (syms | QP_SYMS_EXTENDED_LONG_BIT, eff_weight));
        true
    }
    for (syl_len, cap) in SYLLABLE_CAPS {
        let list = &mut per_len_rows[syl_len];
        list.sort_by(|a, b| b.2.cmp(&a.2).then_with(|| a.0.cmp(&b.0)));
        let mut taken = 0usize;
        for (key, syms, weight) in list.iter() {
            if taken >= cap {
                break;
            }
            let Some(letters) = extract_valid_letters(key) else {
                continue;
            };
            let entry = qp_dedup.entry(letters).or_insert((*syms, *weight));
            if *weight > entry.1 {
                *entry = (*syms, *weight);
            }
            let trie_entry = trie_dedup.entry(key.clone()).or_insert(*weight);
            if *weight > *trie_entry {
                *trie_entry = *weight;
            }
            taken += 1;
        }
    }
    // 仅向 `trie_dedup`（供 `word_trie` 与九键 `MSGL v3` 折叠路径索引使用）追加 3 音节扩展层（上限 15 万），
    // 覆盖 `威化饼`（#108,011）、`野菊花`（#91,181）等常用三字词，不写入 `qp_dedup` Tier 0，零扰动 26 键桶前段排序。
    const TRIE_AND_NK_3SYL_CAP: usize = 150_000;
    {
        let mut taken_3 = 0usize;
        for (key, _, weight) in per_len_rows[3].iter() {
            if taken_3 >= TRIE_AND_NK_3SYL_CAP {
                break;
            }
            if extract_valid_letters(key).is_none() {
                continue;
            }
            let trie_entry = trie_dedup.entry(key.clone()).or_insert(*weight);
            if *weight > *trie_entry {
                *trie_entry = *weight;
            }
            taken_3 += 1;
        }
    }
    // 扩展 26 键长词直扫层（Tier 1，不写入 `trie_dedup`，且排在每个桶的核心层之后，常规/九键遍历遇标记即早退）；
    // Tier 1 内部按子词组合有效权重降序排列，确保「谷歌邮箱」「快递单号」「早上好」「晚上好」「明天见」排在长词扩展段最前。
    for (syl_len, raw_cap) in QP_LONG_RAW_CAPS {
        let list = &per_len_rows[syl_len];
        let mut taken = 0usize;
        for (key, syms, weight) in list.iter() {
            if taken >= raw_cap || qp_dedup.len() >= MAX_QP_ENTRIES - 70_000 {
                break;
            }
            let eff = subword_effective_weight(key, syl_len, *weight);
            if push_qp_extended(&mut qp_dedup, key, *syms, eff) {
                taken += 1;
            }
        }
    }
    for (syl_len, extra_cap) in QP_LONG_COMP_EXTRA_CAPS {
        let list = &per_len_rows[syl_len];
        let mut ranked_extra: Vec<(usize, i64)> = list
            .iter()
            .enumerate()
            .filter_map(|(idx, (key, _, raw_w))| {
                let eff = subword_effective_weight(key, syl_len, *raw_w);
                (eff > *raw_w).then_some((idx, eff))
            })
            .collect();
        ranked_extra.sort_by(|a, b| b.1.cmp(&a.1).then_with(|| a.0.cmp(&b.0)));
        let mut added = 0usize;
        for (idx, eff) in ranked_extra {
            if added >= extra_cap || qp_dedup.len() >= MAX_QP_ENTRIES {
                break;
            }
            let (key, syms, _) = &list[idx];
            if push_qp_extended(&mut qp_dedup, key, *syms, eff) {
                added += 1;
            }
        }
    }
    // 词树按插入次序分配节点编号。先固定键序，避免哈希表的随机种子改变同一词库的产物摘要。
    let mut trie_entries: Vec<(String, i64)> = trie_dedup.into_iter().collect();
    trie_entries.sort_unstable_by(|a, b| a.0.cmp(&b.0));
    let built_trie = build_word_trie(&trie_entries, &syl_index);
    let built_nk = if has_metadata_table {
        nine_key_four_char::build_nine_key_index_with_four_char_extras(
            &py_conn,
            &existing_tables,
            &trie_entries,
        )
    } else {
        build_nine_key_index(&trie_entries)
    };

    let mut qp_by_bucket: Vec<Vec<(String, u32, u8, u16)>> =
        (0..BUCKET_COUNT).map(|_| Vec::new()).collect();
    for (letters, (syms, weight)) in qp_dedup {
        let bytes = letters.as_bytes();
        let first = usize::from(bytes[0] - b'a');
        let last = usize::from(bytes[bytes.len() - 1] - b'a');
        let mut mask = 0u32;
        for &b in bytes {
            mask |= 1u32 << (b - b'a');
        }
        let weight_q = (((weight.max(0) as f64).ln_1p() * 512.0).round()).clamp(0.0, 65535.0) as u16;
        qp_by_bucket[first * 26 + last].push((letters, mask, syms, weight_q));
    }
    let mut qp_buckets = [0u32; BUCKET_TABLE_LEN];
    let mut qp_arena: Vec<u8> = Vec::new();
    let mut qp_entries: Vec<(u32, u32, u8, u8, u16)> = Vec::new();
    for b in 0..BUCKET_COUNT {
        qp_buckets[b] = qp_entries.len() as u32;
        let list = &mut qp_by_bucket[b];
        // 桶内先排核心层（Tier 0，按真实词频降序），再排长词扩展层（Tier 1，按有效词频降序），
        // 保证常规与九键路径只扫核心层且次序与旧版完全一致，长笔画直扫可无缝跨越两层。
        list.sort_by(|a, b| {
            let a_ext = (a.2 & QP_SYMS_EXTENDED_LONG_BIT) != 0;
            let b_ext = (b.2 & QP_SYMS_EXTENDED_LONG_BIT) != 0;
            a_ext
                .cmp(&b_ext)
                .then_with(|| b.3.cmp(&a.3))
                .then_with(|| a.0.cmp(&b.0))
        });
        for (letters, mask, syms, weight_q) in list.drain(..) {
            let off = qp_arena.len() as u32;
            let len = letters.len() as u8;
            qp_arena.extend_from_slice(letters.as_bytes());
            qp_entries.push((off, mask, len, syms, weight_q));
        }
    }
    qp_buckets[BUCKET_COUNT] = qp_entries.len() as u32;

    // 2. 收集英文 676 双端分桶词条。
    let mut en_by_bucket: Vec<Vec<(String, String, i64, u32, u8)>> =
        (0..BUCKET_COUNT).map(|_| Vec::new()).collect();
    let mut en_the_weight: i64 = 0;
    if let Some(en_path) = english_db_path {
        if let Ok(en_conn) = Connection::open_with_flags(en_path, OpenFlags::SQLITE_OPEN_READ_ONLY) {
            if let Ok(w) = en_conn.query_row(
                "SELECT weight FROM english_words WHERE word='the' AND display IS NOT NULL ORDER BY weight DESC LIMIT 1",
                [],
                |row| row.get::<_, i64>(0),
            ) {
                en_the_weight = w.max(0);
            }
            if let Ok(mut stmt) = en_conn.prepare(
                "SELECT word, display, weight FROM english_words WHERE word IS NOT NULL AND display IS NOT NULL ORDER BY weight DESC, word ASC, display ASC",
            ) {
                if let Ok(mut rows) = stmt.query([]) {
                    while let Ok(Some(row)) = rows.next() {
                        let (Ok(word), Ok(display), Ok(weight)) = (
                            row.get::<_, String>(0),
                            row.get::<_, String>(1),
                            row.get::<_, i64>(2),
                        ) else {
                            continue;
                        };
                        let wb = word.as_bytes();
                        if !(2..=super::MAX_GLIDE_LETTERS).contains(&wb.len())
                            || !wb.iter().all(u8::is_ascii_lowercase)
                            || display.is_empty()
                            || display.len() > usize::from(u8::MAX)
                        {
                            continue;
                        }
                        let first = usize::from(wb[0] - b'a');
                        let last = wb[wb.len() - 1] - b'a';
                        let mut mask = 0u32;
                        for &b in wb {
                            mask |= 1u32 << (b - b'a');
                        }
                        en_by_bucket[first * 26 + usize::from(last)]
                            .push((word, display, weight, mask, last));
                    }
                }
            }
        }
    }

    let mut en_buckets = [0u32; BUCKET_TABLE_LEN];
    let mut en_arena: Vec<u8> = Vec::new();
    let mut en_entries: Vec<(u32, u32, u32, i64, u8, u8, u8)> = Vec::new();
    for b in 0..BUCKET_COUNT {
        en_buckets[b] = en_entries.len() as u32;
        let list = &mut en_by_bucket[b];
        // 与 `EnglishGlideBucket` 保持一致：同拼写词形相邻并按权重降序，复用单次几何评分。
        list.sort_by(|a, b| {
            a.0.cmp(&b.0)
                .then_with(|| b.2.cmp(&a.2))
                .then_with(|| a.1.cmp(&b.1))
        });
        for (word, display, weight, mask, last) in list.drain(..) {
            let w_off = en_arena.len() as u32;
            let w_len = word.len() as u8;
            en_arena.extend_from_slice(word.as_bytes());
            let (d_off, d_len) = if display == word {
                (w_off, w_len)
            } else {
                let off = en_arena.len() as u32;
                let len = display.len() as u8;
                en_arena.extend_from_slice(display.as_bytes());
                (off, len)
            };
            en_entries.push((w_off, d_off, mask, weight, w_len, d_len, last));
        }
    }
    en_buckets[BUCKET_COUNT] = en_entries.len() as u32;

    // 3. 计算 4/8 字节对齐的段偏移并原子写出 `MSGL` v3（附带全拼音节词 A* 前缀树与九键 8×8 折叠路径索引段）。
    let align4 = |n: usize| (n + 3) & !3;
    let align8 = |n: usize| (n + 7) & !7;
    let bigram_offset = HEADER_V3_BYTES;
    let qp_buckets_offset = align4(bigram_offset + bigram_u8.len());
    let qp_entries_offset = qp_buckets_offset + BUCKET_TABLE_BYTES;
    let qp_arena_offset = qp_entries_offset + qp_entries.len() * QP_ENTRY_BYTES;
    let en_buckets_offset = align4(qp_arena_offset + qp_arena.len());
    let en_entries_offset = en_buckets_offset + BUCKET_TABLE_BYTES;
    let en_arena_offset = en_entries_offset + en_entries.len() * EN_ENTRY_BYTES;
    let wt_first_edge_offset = align4(en_arena_offset + en_arena.len());
    let wt_word_cost_offset = wt_first_edge_offset + built_trie.first_edge.len() * 4;
    let wt_best_cost_offset = wt_word_cost_offset + built_trie.word_cost_q.len() * 2;
    let wt_edge_syl_offset = wt_best_cost_offset + built_trie.best_cost_q.len() * 2;
    let wt_edge_child_offset = align4(wt_edge_syl_offset + built_trie.edge_syl.len() * 2);
    let wt_end = wt_edge_child_offset + built_trie.edge_child.len() * 4;
    let nk_buckets_offset = align4(wt_end);
    let nk_paths_offset = align8(nk_buckets_offset + NK_BUCKET_TABLE_BYTES);
    let nk_entries_offset = nk_paths_offset + built_nk.paths.len() * NK_PATH_BYTES;
    let nk_arena_offset = nk_entries_offset + built_nk.entries.len() * NK_ENTRY_BYTES;
    let total_bytes = (nk_arena_offset + built_nk.arena.len()) as u64;
    let flags = FLAG_HAS_BIGRAM | FLAG_HAS_WORD_TRIE | FLAG_HAS_NINE_KEY_INDEX;

    if let Some(parent) = output_path.parent() {
        if !parent.as_os_str().is_empty() {
            std::fs::create_dir_all(parent)?;
        }
    }
    let tmp_path = output_path.with_extension("bin.tmp");
    {
        let file = File::create(&tmp_path)?;
        let mut w = BufWriter::new(file);
        // Header v1 prefix (72 bytes)
        w.write_all(MAGIC)?;
        w.write_all(&VERSION_V3.to_le_bytes())?;
        w.write_all(&(syl_count as u32).to_le_bytes())?;
        w.write_all(&(qp_entries.len() as u32).to_le_bytes())?;
        w.write_all(&(qp_arena.len() as u32).to_le_bytes())?;
        w.write_all(&(en_entries.len() as u32).to_le_bytes())?;
        w.write_all(&(en_arena.len() as u32).to_le_bytes())?;
        w.write_all(&flags.to_le_bytes())?;
        w.write_all(&(bigram_offset as u32).to_le_bytes())?;
        w.write_all(&(qp_buckets_offset as u32).to_le_bytes())?;
        w.write_all(&(qp_entries_offset as u32).to_le_bytes())?;
        w.write_all(&(qp_arena_offset as u32).to_le_bytes())?;
        w.write_all(&(en_buckets_offset as u32).to_le_bytes())?;
        w.write_all(&(en_entries_offset as u32).to_le_bytes())?;
        w.write_all(&(en_arena_offset as u32).to_le_bytes())?;
        w.write_all(&0u32.to_le_bytes())?;
        w.write_all(&en_the_weight.to_le_bytes())?;
        // Header v2 extension (32 bytes, total 104 bytes)
        w.write_all(&(built_trie.node_count as u32).to_le_bytes())?;
        w.write_all(&(built_trie.edge_count as u32).to_le_bytes())?;
        w.write_all(&(wt_first_edge_offset as u32).to_le_bytes())?;
        w.write_all(&(wt_word_cost_offset as u32).to_le_bytes())?;
        w.write_all(&(wt_best_cost_offset as u32).to_le_bytes())?;
        w.write_all(&(wt_edge_syl_offset as u32).to_le_bytes())?;
        w.write_all(&(wt_edge_child_offset as u32).to_le_bytes())?;
        w.write_all(&0u32.to_le_bytes())?;
        // Header v3 extension (32 bytes, total 136 bytes)
        w.write_all(&(built_nk.paths.len() as u32).to_le_bytes())?;
        w.write_all(&(built_nk.entries.len() as u32).to_le_bytes())?;
        w.write_all(&(built_nk.arena.len() as u32).to_le_bytes())?;
        w.write_all(&(nk_buckets_offset as u32).to_le_bytes())?;
        w.write_all(&(nk_paths_offset as u32).to_le_bytes())?;
        w.write_all(&(nk_entries_offset as u32).to_le_bytes())?;
        w.write_all(&(nk_arena_offset as u32).to_le_bytes())?;
        w.write_all(&0u32.to_le_bytes())?;

        // Bigram section
        w.write_all(&bigram_u8)?;
        let pad1 = qp_buckets_offset - (bigram_offset + bigram_u8.len());
        if pad1 > 0 {
            w.write_all(&vec![0u8; pad1])?;
        }

        // Quanpin section
        for &b in &qp_buckets {
            w.write_all(&b.to_le_bytes())?;
        }
        for &(off, mask, len, syms, wq) in &qp_entries {
            w.write_all(&off.to_le_bytes())?;
            w.write_all(&mask.to_le_bytes())?;
            w.write_all(&[len, syms])?;
            w.write_all(&wq.to_le_bytes())?;
        }
        w.write_all(&qp_arena)?;
        let pad2 = en_buckets_offset - (qp_arena_offset + qp_arena.len());
        if pad2 > 0 {
            w.write_all(&vec![0u8; pad2])?;
        }

        // English section
        for &b in &en_buckets {
            w.write_all(&b.to_le_bytes())?;
        }
        for &(w_off, d_off, mask, weight, w_len, d_len, last) in &en_entries {
            w.write_all(&w_off.to_le_bytes())?;
            w.write_all(&d_off.to_le_bytes())?;
            w.write_all(&mask.to_le_bytes())?;
            w.write_all(&weight.to_le_bytes())?;
            w.write_all(&[w_len, d_len, last, 0u8])?;
        }
        w.write_all(&en_arena)?;
        let pad3 = wt_first_edge_offset - (en_arena_offset + en_arena.len());
        if pad3 > 0 {
            w.write_all(&vec![0u8; pad3])?;
        }

        // Word-Trie section (v2)
        for &v in &built_trie.first_edge {
            w.write_all(&v.to_le_bytes())?;
        }
        for &v in &built_trie.word_cost_q {
            w.write_all(&v.to_le_bytes())?;
        }
        for &v in &built_trie.best_cost_q {
            w.write_all(&v.to_le_bytes())?;
        }
        for &v in &built_trie.edge_syl {
            w.write_all(&v.to_le_bytes())?;
        }
        let pad4 = wt_edge_child_offset - (wt_edge_syl_offset + built_trie.edge_syl.len() * 2);
        if pad4 > 0 {
            w.write_all(&vec![0u8; pad4])?;
        }
        for &v in &built_trie.edge_child {
            w.write_all(&v.to_le_bytes())?;
        }

        // Nine-Key Collapsed-Path Index section (v3)
        let pad5 = nk_buckets_offset - wt_end;
        if pad5 > 0 {
            w.write_all(&vec![0u8; pad5])?;
        }
        for &b in &built_nk.buckets {
            w.write_all(&b.to_le_bytes())?;
        }
        let pad6 = nk_paths_offset - (nk_buckets_offset + NK_BUCKET_TABLE_BYTES);
        if pad6 > 0 {
            w.write_all(&vec![0u8; pad6])?;
        }
        for &(packed, estart, ecount, mask, best_q8) in &built_nk.paths {
            w.write_all(&packed.to_le_bytes())?;
            w.write_all(&estart.to_le_bytes())?;
            w.write_all(&ecount.to_le_bytes())?;
            w.write_all(&[mask, best_q8])?;
        }
        for &(koff, klen, meta, cost_q) in &built_nk.entries {
            w.write_all(&koff.to_le_bytes())?;
            w.write_all(&[klen, meta])?;
            w.write_all(&cost_q.to_le_bytes())?;
        }
        w.write_all(&built_nk.arena)?;
        w.flush()?;
    }
    std::fs::rename(&tmp_path, output_path)?;

    Ok(GlideBinBuildStats {
        quanpin_entries: qp_entries.len(),
        english_entries: en_entries.len(),
        bigram_nonzero_pairs,
        word_trie_nodes: built_trie.node_count,
        nine_key_paths: built_nk.paths.len(),
        total_bytes,
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn missing_corrupt_magic_and_truncated_files_fail_safely() {
        let dir = tempfile::tempdir().unwrap();
        let missing = dir.path().join("missing.bin");
        assert!(GlideLexiconBin::load(&missing).is_none());

        let bad_magic = dir.path().join("bad_magic.bin");
        std::fs::write(&bad_magic, vec![0u8; 256]).unwrap();
        assert!(GlideLexiconBin::load(&bad_magic).is_none());

        let truncated = dir.path().join("truncated.bin");
        let mut head = Vec::from(&MAGIC[..]);
        head.extend_from_slice(&VERSION_V3.to_le_bytes());
        head.extend_from_slice(&[0u8; 16]);
        std::fs::write(&truncated, head).unwrap();
        assert!(GlideLexiconBin::load(&truncated).is_none());
    }

    fn seed_test_bin(path: &Path, ni_hao_weight: u64, ni_hao_ma_weight: u64) {
        let dir = path.parent().unwrap();
        let db = dir.join(format!("py-{ni_hao_weight}.db"));
        let conn = rusqlite::Connection::open(&db).unwrap();
        conn.execute_batch(&format!(
            "CREATE TABLE tbl_2_n (key TEXT, jp TEXT, value TEXT, weight INTEGER);
             CREATE TABLE tbl_3_n (key TEXT, jp TEXT, value TEXT, weight INTEGER);
             INSERT INTO tbl_2_n VALUES ('ni''hao', 'nh', '你好', {ni_hao_weight});
             INSERT INTO tbl_3_n VALUES ('ni''hao''ma', 'nhm', '你好吗', {ni_hao_ma_weight});"
        ))
        .unwrap();
        build_glide_lexicon_bin(&db, None, path).unwrap();
    }

    fn syl_id(name: &str) -> u16 {
        crate::pinyin::syllables::intact_pinyin_list()
            .iter()
            .position(|&s| s == name)
            .expect("syllable id") as u16
    }

    #[test]
    fn phrase_cache_matches_unbounded_trie_and_isolates_reloads_and_lexicons() {
        let dir = tempfile::tempdir().unwrap();
        let bin_a_path = dir.path().join("a.bin");
        let bin_b_path = dir.path().join("b.bin");
        seed_test_bin(&bin_a_path, 500_000, 300_000);
        seed_test_bin(&bin_b_path, 80_000, 950_000);

        let bin_a = GlideLexiconBin::load(&bin_a_path).unwrap();
        let trie_a = bin_a.word_trie.expect("word trie A");
        let ni = syl_id("ni");
        let hao = syl_id("hao");
        let ma = syl_id("ma");

        // 1. 整词与前缀区分 + 命中/绕过缓存位级一致（同时覆盖无 64 位原子目标回退分支逻辑）
        for (seq, complete) in [
            (&[ni, hao][..], false),
            (&[ni, hao][..], true),
            (&[ni, hao, ma][..], true),
        ] {
            let uncached = trie_a.phrase_astar_bonus(&bin_a.bytes, seq, complete);
            let cached_1 = bin_a.word_trie_phrase_bonus(seq, complete);
            let cached_2 = bin_a.word_trie_phrase_bonus(seq, complete);
            assert_eq!(cached_1.to_bits(), uncached.to_bits());
            assert_eq!(cached_2.to_bits(), uncached.to_bits());
        }
        assert_ne!(
            bin_a.word_trie_phrase_bonus(&[ni, hao], true).to_bits(),
            bin_a.word_trie_phrase_bonus(&[ni, hao], false).to_bits(),
            "整词结束与前缀继续不得共享同一缓存值"
        );

        // 2. 切换词库实例绝不复用旧词库分数
        let bin_b = GlideLexiconBin::load(&bin_b_path).unwrap();
        let trie_b = bin_b.word_trie.expect("word trie B");
        let a_score = bin_a.word_trie_phrase_bonus(&[ni, hao], true);
        let b_uncached = trie_b.phrase_astar_bonus(&bin_b.bytes, &[ni, hao], true);
        let b_score = bin_b.word_trie_phrase_bonus(&[ni, hao], true);
        assert_eq!(b_score.to_bits(), b_uncached.to_bits());
        assert_ne!(a_score.to_bits(), b_score.to_bits());

        // 3. 模拟内存压力释放后从磁盘重新加载，缓存重建干净且位级一致
        drop(bin_a);
        let reloaded_a = GlideLexiconBin::load(&bin_a_path).unwrap();
        assert_eq!(
            reloaded_a.word_trie_phrase_bonus(&[ni, hao], true).to_bits(),
            a_score.to_bits()
        );
    }

    #[test]
    fn phrase_astar_bonus_with_root_matches_unrooted_bit_exact_across_lengths() {
        let dir = tempfile::tempdir().unwrap();
        let db = dir.path().join("root_children.db");
        let bin_path = dir.path().join("root_children.bin");
        {
            let conn = Connection::open(&db).unwrap();
            conn.execute_batch(
                "CREATE TABLE tbl_1_z (key TEXT, jp TEXT, value TEXT, weight INTEGER);\
                 CREATE TABLE tbl_1_n (key TEXT, jp TEXT, value TEXT, weight INTEGER);\
                 CREATE TABLE tbl_2_n (key TEXT, jp TEXT, value TEXT, weight INTEGER);\
                 CREATE TABLE tbl_3_n (key TEXT, jp TEXT, value TEXT, weight INTEGER);\
                 CREATE TABLE tbl_4_n (key TEXT, jp TEXT, value TEXT, weight INTEGER);\
                 CREATE TABLE tbl_5_n (key TEXT, jp TEXT, value TEXT, weight INTEGER);\
                 INSERT INTO tbl_1_z VALUES ('zi', 'z', '子', 900000);\
                 INSERT INTO tbl_1_n VALUES ('ni', 'n', '你', 700000);\
                 INSERT INTO tbl_2_n VALUES ('ni''hao', 'nh', '你好', 500000);\
                 INSERT INTO tbl_3_n VALUES ('ni''hao''ma', 'nhm', '你好吗', 300000);\
                 INSERT INTO tbl_4_n VALUES ('ni''hao''ma''ni', 'nhmn', '你好吗你', 200000);\
                 INSERT INTO tbl_5_n VALUES ('ni''hao''ma''ni''hao', 'nhmnh', '你好吗你好', 100000);",
            )
            .unwrap();
        }
        build_glide_lexicon_bin(&db, None, &bin_path).unwrap();
        let bin = GlideLexiconBin::load(&bin_path).unwrap();
        let trie = bin.word_trie.expect("word trie");
        let root_children = bin
            .word_trie_root_children
            .as_deref()
            .expect("root children");
        assert_eq!(root_children.len(), bin.syllable_count);
        let zi = syl_id("zi");
        let ni = syl_id("ni");
        let hao = syl_id("hao");
        let ma = syl_id("ma");
        let he = syl_id("he");
        let di = syl_id("di");
        assert_ne!(root_children[usize::from(ni)], u32::MAX);
        assert_eq!(root_children[usize::from(he)], u32::MAX);

        let sequences: [&[u16]; 7] = [
            &[zi],
            &[ni],
            &[ni, hao],
            &[ni, hao, ma],
            &[ni, hao, ma, ni],
            &[ni, hao, ma, ni, hao],
            &[ni, hao, ma, ni, hao, hao],
        ];
        for seq in sequences {
            for complete in [false, true] {
                let old = trie.phrase_astar_bonus(&bin.bytes, seq, complete);
                let none = trie.phrase_astar_bonus_with_root(&bin.bytes, None, seq, complete);
                let rooted =
                    trie.phrase_astar_bonus_with_root(&bin.bytes, Some(root_children), seq, complete);
                let cached = bin.word_trie_phrase_bonus(seq, complete);
                let direct = bin.word_trie_phrase_bonus_direct(seq, complete);
                assert_eq!(none.to_bits(), old.to_bits(), "{seq:?} {complete}");
                assert_eq!(rooted.to_bits(), old.to_bits(), "{seq:?} {complete}");
                assert_eq!(cached.to_bits(), old.to_bits(), "{seq:?} {complete}");
                assert_eq!(direct.to_bits(), old.to_bits(), "{seq:?} {complete}");
            }
        }
        for complete in [false, true] {
            let old = trie.phrase_astar_bonus(&bin.bytes, &[he, di], complete);
            let rooted = trie.phrase_astar_bonus_with_root(
                &bin.bytes,
                Some(root_children),
                &[he, di],
                complete,
            );
            assert_eq!(rooted.to_bits(), old.to_bits());
        }
    }

    #[test]
    fn build_glide_bin_merges_supplement_entries_only_when_metadata_exists() {
        let dir = tempfile::tempdir().expect("tempdir");
        let tiny_db = dir.path().join("tiny.db");
        let tiny_bin_path = dir.path().join("tiny.bin");
        {
            let conn = Connection::open(&tiny_db).expect("open tiny");
            conn.execute_batch(
                "CREATE TABLE tbl_2_s(key TEXT, jp TEXT, value TEXT, weight INTEGER);\
                 INSERT INTO tbl_2_s VALUES('shi''qing','sq','事情',180000);\
                 INSERT INTO tbl_2_s VALUES('si''qing','sq','私情',4618);",
            )
            .expect("seed tiny");
        }
        build_glide_lexicon_bin(&tiny_db, None, &tiny_bin_path).expect("build tiny");
        let tiny_bin = GlideLexiconBin::load(&tiny_bin_path).expect("load tiny");
        assert!(tiny_bin.word_trie_reading_cost("ji'jian").is_none());

        let real_db = dir.path().join("real.db");
        let real_bin_path = dir.path().join("real.bin");
        {
            let conn = Connection::open(&real_db).expect("open real");
            conn.execute_batch(
                "CREATE TABLE metadata(name TEXT, value TEXT);\
                 CREATE TABLE tbl_2_s(key TEXT, jp TEXT, value TEXT, weight INTEGER);\
                 INSERT INTO tbl_2_s VALUES('shi''qing','sq','事情',180000);\
                 INSERT INTO tbl_2_s VALUES('si''qing','sq','私情',4618);",
            )
            .expect("seed real");
        }
        build_glide_lexicon_bin(&real_db, None, &real_bin_path).expect("build real");
        let real_bin = GlideLexiconBin::load(&real_bin_path).expect("load real");
        assert!(real_bin.word_trie_reading_cost("ji'jian").is_some());
        let old_cost = tiny_bin
            .word_trie_reading_cost("si'qing")
            .expect("tiny si'qing");
        let new_cost = real_bin
            .word_trie_reading_cost("si'qing")
            .expect("real si'qing");
        assert!(
            new_cost < old_cost,
            "并入补词表 14_000 权重后 si'qing 的 word_trie 代价应低于旧权重 4_618: new={new_cost}, old={old_cost}"
        );
    }
}
