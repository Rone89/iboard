//! 九键点按个人误触习惯自学习模块（纯脱敏数字键位混淆矩阵，零明文存储）。
//!
//! 机制：
//! - 当用户在九宫格点按数字 `A` 后紧接着退格删除该位，并在同一位置改按物理相邻数字 `B`
//!   （3×3 九宫格切比雪夫距离 `≤ 1`）时，仅累加脱敏计数 `(A -> B)`，不记录任何汉字或输入文本；
//! - 仅在开启「学习」且 `KeyGrid::NineKey` 下生效，持久化为紧凑 JSON（`nine_key_tap_adapt.json`）；
//! - 反馈至 `tap_touch.rs` 时严格遵守 56% 键心保护边界：绝不破坏键心点击，只为外圈擦边邻键提供
//!   有界置信度加权（`+0.00..=0.22`），以及在主数字串无真实词库整词时按强个人习惯补充候选。

use std::path::Path;

use serde::{Deserialize, Serialize};

/// 落盘文件名（位于 `user_data` 目录，与 `nine_key_glide_calibration.json` 同级）。
pub(super) const TAP_ADAPT_FILE: &str = "nine_key_tap_adapt.json";
const FORMAT_VERSION: u32 = 1;
/// 每累计多少次新观察落盘一次（会话释放时亦自动刷盘）。
const FLUSH_INTERVAL: u32 = 4;
/// 外圈擦边加权起效的最低观察次数。
const MIN_GRAZE_BOOST_COUNT: u16 = 2;
/// 无擦边主串失配时启用强习惯替代的最低观察次数。
const MIN_HABIT_SWAP_COUNT: u16 = 3;
/// 外圈擦边置信度最大加权上限，防止压倒真实几何偏移。
const MAX_CONFIDENCE_BOOST: f32 = 0.22;

#[derive(Serialize, Deserialize)]
struct PersistedTapAdapt {
    version: u32,
    counts: [[u16; 8]; 8],
}

/// 8×8 九键脱敏误触混淆矩阵（索引 `0..8` 对应数字 `'2'..='9'`）。
#[derive(Clone, Debug, Default)]
pub(super) struct NineKeyTapAdapt {
    counts: [[u16; 8]; 8],
    dirty_observations: u32,
}

#[inline]
fn digit_index(digit: u8) -> Option<usize> {
    (b'2'..=b'9')
        .contains(&digit)
        .then(|| usize::from(digit - b'2'))
}

#[inline]
fn keypad_pos(digit: u8) -> Option<(i8, i8)> {
    match digit {
        b'2' => Some((1, 0)),
        b'3' => Some((2, 0)),
        b'4' => Some((0, 1)),
        b'5' => Some((1, 1)),
        b'6' => Some((2, 1)),
        b'7' => Some((0, 2)),
        b'8' => Some((1, 2)),
        b'9' => Some((2, 2)),
        _ => None,
    }
}

/// 判断两个九宫格数字键是否物理相邻（含正交与斜邻，不含自身）。
#[inline]
pub(super) fn is_adjacent_keypad_digit(a: u8, b: u8) -> bool {
    if a == b {
        return false;
    }
    let (Some((ax, ay)), Some((bx, by))) = (keypad_pos(a), keypad_pos(b)) else {
        return false;
    };
    (ax - bx).abs() <= 1 && (ay - by).abs() <= 1
}

impl NineKeyTapAdapt {
    /// 从脱敏 JSON 文件加载；文件不存在或损坏时安静回退为空矩阵。
    pub(super) fn load(path: &Path) -> Self {
        let Ok(bytes) = std::fs::read(path) else {
            return Self::default();
        };
        let Ok(persisted) = serde_json::from_slice::<PersistedTapAdapt>(&bytes) else {
            return Self::default();
        };
        if persisted.version != FORMAT_VERSION {
            return Self::default();
        }
        Self {
            counts: persisted.counts,
            dirty_observations: 0,
        }
    }

    /// 原子写盘（临时文件 + rename）；仅在有未刷盘更新时写入。
    pub(super) fn save_if_dirty(&mut self, path: &Path) {
        if self.dirty_observations == 0 {
            return;
        }
        let persisted = PersistedTapAdapt {
            version: FORMAT_VERSION,
            counts: self.counts,
        };
        let Ok(json) = serde_json::to_vec(&persisted) else {
            return;
        };
        if let Some(parent) = path.parent() {
            let _ = std::fs::create_dir_all(parent);
        }
        let tmp = path.with_extension("json.tmp");
        if std::fs::write(&tmp, &json).is_ok() && std::fs::rename(&tmp, path).is_ok() {
            self.dirty_observations = 0;
        } else {
            let _ = std::fs::remove_file(&tmp);
        }
    }

    /// 记录一次「误按 `wrong` → 退格 → 改按相邻键 `intended`」纠错事件；返回是否达到自动刷盘阈值。
    pub(super) fn observe_correction(&mut self, wrong: u8, intended: u8) -> bool {
        if !is_adjacent_keypad_digit(wrong, intended) {
            return false;
        }
        let (Some(w), Some(i)) = (digit_index(wrong), digit_index(intended)) else {
            return false;
        };
        self.counts[w][i] = self.counts[w][i].saturating_add(1);
        self.dirty_observations = self.dirty_observations.saturating_add(1);
        self.dirty_observations >= FLUSH_INTERVAL
    }

    /// 返回 `wrong -> intended` 的已学习计数。
    #[cfg(test)]
    pub(super) fn count(&self, wrong: u8, intended: u8) -> u16 {
        let (Some(w), Some(i)) = (digit_index(wrong), digit_index(intended)) else {
            return 0;
        };
        self.counts[w][i]
    }

    /// 为外圈擦边已命中的 `(wrong -> intended)` 返回有界置信度加权（`0.0..=0.22`）。
    pub(super) fn confidence_boost(&self, wrong: u8, intended: u8) -> f32 {
        if !is_adjacent_keypad_digit(wrong, intended) {
            return 0.0;
        }
        let (Some(w), Some(i)) = (digit_index(wrong), digit_index(intended)) else {
            return 0.0;
        };
        let count = self.counts[w][i];
        if count < MIN_GRAZE_BOOST_COUNT {
            return 0.0;
        }
        ((f32::from(count)).ln() * 0.065).clamp(0.0, MAX_CONFIDENCE_BOOST)
    }

    /// 当主串失配时，返回针对 `wrong` 具备显著优势（`count >= 3` 且领先次选至少 2 倍）的习惯目标邻键与温和置信度。
    pub(super) fn preferred_alt(&self, wrong: u8) -> Option<(u8, f32)> {
        let w = digit_index(wrong)?;
        let mut best_digit = 0u8;
        let mut best_count = 0u16;
        let mut second_count = 0u16;
        for (i, &count) in self.counts[w].iter().enumerate() {
            let cand = b'2' + i as u8;
            if !is_adjacent_keypad_digit(wrong, cand) {
                continue;
            }
            if count > best_count {
                second_count = best_count;
                best_count = count;
                best_digit = cand;
            } else if count > second_count {
                second_count = count;
            }
        }
        if best_count < MIN_HABIT_SWAP_COUNT || best_count < second_count.saturating_mul(2) {
            return None;
        }
        let boost = self.confidence_boost(wrong, best_digit);
        Some((best_digit, (0.38 + boost).min(0.60)))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn observes_only_adjacent_digits_and_persists_desensitized_matrix() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join(TAP_ADAPT_FILE);
        let mut adapt = NineKeyTapAdapt::default();

        // 非相邻键（2 与 7、3 与 7）及同键一律忽略。
        assert!(!adapt.observe_correction(b'2', b'7'));
        assert!(!adapt.observe_correction(b'3', b'7'));
        assert!(!adapt.observe_correction(b'5', b'5'));
        assert_eq!(adapt.count(b'2', b'7'), 0);

        // 相邻键 `5 -> 2` 连续观察 4 次后达到刷盘阈值。
        assert!(!adapt.observe_correction(b'5', b'2'));
        assert_eq!(adapt.confidence_boost(b'5', b'2'), 0.0);
        assert!(!adapt.observe_correction(b'5', b'2'));
        assert!(adapt.confidence_boost(b'5', b'2') > 0.0);
        assert!(!adapt.observe_correction(b'5', b'2'));
        assert!(adapt.observe_correction(b'5', b'2'));
        assert_eq!(adapt.preferred_alt(b'5').map(|(d, _)| d), Some(b'2'));

        // 加权严格有界（不超过 0.22）。
        for _ in 0..200 {
            adapt.observe_correction(b'5', b'2');
        }
        assert!(adapt.confidence_boost(b'5', b'2') <= MAX_CONFIDENCE_BOOST + 1e-6);

        adapt.save_if_dirty(&path);
        let raw = std::fs::read_to_string(&path).unwrap();
        assert!(raw.contains("\"counts\""), "落盘应只含脱敏计数矩阵");
        let reloaded = NineKeyTapAdapt::load(&path);
        assert_eq!(reloaded.count(b'5', b'2'), 204);
        assert_eq!(reloaded.preferred_alt(b'5').map(|(d, _)| d), Some(b'2'));
    }
}
