//! 同一个只读词库的短音节序列在预览、抬手和相邻束分支之间共享查表结果。
//! 只缓存静态词典分数，不包含轨迹、用户上下文或候选排序。
use std::sync::atomic::{AtomicU64, Ordering};

const SLOTS: usize = 1024;

pub(super) struct PhraseCache(Box<[AtomicU64]>);

impl PhraseCache {
    pub(super) fn new() -> Self {
        Self((0..SLOTS).map(|_| AtomicU64::new(0)).collect())
    }

    // 高位哨兵保留前导零和序列长度，末位区分完整音节与未完成的前缀。
    fn key(ids: &[u16], complete: bool) -> Option<u32> {
        if ids.is_empty() || ids.len() > 3 {
            return None;
        }
        let mut key = 1u32;
        for &id in ids {
            if id >= 512 {
                return None;
            }
            key = (key << 9) | u32::from(id);
        }
        Some((key << 1) | u32::from(complete))
    }

    #[inline]
    pub(super) fn get(&self, ids: &[u16], complete: bool, compute: impl FnOnce() -> f32) -> f32 {
        let Some(key) = Self::key(ids, complete) else {
            return compute();
        };
        let index = key.wrapping_mul(0x9e37_79b9) >> (32 - SLOTS.ilog2());
        let slot = &self.0[index as usize];
        // 键与分数同一次原子读写，冲突只会导致重算，不依赖其他槽的写入顺序。
        let packed = slot.load(Ordering::Relaxed);
        if (packed >> 32) as u32 == key {
            return f32::from_bits(packed as u32);
        }
        let value = compute();
        slot.store(
            (u64::from(key) << 32) | u64::from(value.to_bits()),
            Ordering::Relaxed,
        );
        value
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn short_prefixes_reuse_only_matching_dictionary_scores() {
        let cache = PhraseCache::new();
        for (ids, complete, cost) in [
            (&[0][..], false, 0.0),
            (&[0, 0], false, 0.5),
            (&[0, 0], true, 0.8),
            (&[511, 0, 1], true, 1.0),
        ] {
            assert_eq!(cache.get(ids, complete, || cost), cost);
            assert_eq!(cache.get(ids, complete, || panic!("未复用")), cost);
        }
        assert_eq!(PhraseCache::new().get(&[511, 0, 1], true, || 2.0), 2.0);
        for ids in [&[512][..], &[1, 2, 3, 4], &[]] {
            for cost in [3.0, 4.0] {
                assert_eq!(cache.get(ids, false, || cost), cost);
            }
        }
    }

    #[test]
    fn collisions_never_replace_the_requested_score() {
        let cache = PhraseCache::new();
        for offset in 0..2 {
            for i in 0..4096u16 {
                let ids = [i >> 9, i & 511];
                let value = f32::from(i) + 0.25;
                assert_eq!(cache.get(&ids, offset == 0, || value), value);
            }
        }
    }

    #[test]
    fn concurrent_readers_and_writers_always_observe_exact_bits() {
        use std::sync::Arc;
        let cache = Arc::new(PhraseCache::new());
        let expected_for = |ids: &[u16], complete: bool| -> f32 {
            let mut acc = if complete { 1.0f32 } else { 0.25f32 };
            for (pos, &id) in ids.iter().enumerate() {
                acc += f32::from(id) * 0.01 + (pos as f32) * 0.125;
            }
            acc
        };
        std::thread::scope(|scope| {
            for tid in 0..8usize {
                let cache = Arc::clone(&cache);
                scope.spawn(move || {
                    for iter in 0..2000usize {
                        let a = ((tid * 73 + iter) % 40) as u16;
                        let b = ((tid * 19 + iter * 3) % 40) as u16;
                        let c = ((tid + iter) % 40) as u16;
                        let complete = (iter + tid) % 2 == 0;
                        let slice_len = 1 + (iter % 3);
                        let ids = [a, b, c];
                        let seq = &ids[..slice_len];
                        let want = expected_for(seq, complete);
                        let got = cache.get(seq, complete, || want);
                        assert_eq!(got.to_bits(), want.to_bits());
                    }
                });
            }
        });
    }
}
