//! 九键滑行自适应层（项 2 + 项 3）：
//! 1. **误滑防重复记忆（`NineKeyRejectedGlide`）**：用户取消或退格删空刚滑出的误判词后记录该词，无词时记录读音，
//!    紧随其后的重滑自动对其降权，令次优词（如拒「第一」后「地址」、拒「保底」后「草莓」）直接升至首位；
//!    成功选词上屏或切换输入框（`reset_commit_context`）时立即清空，绝不跨输入框污染。
//! 2. **8 键分横竖屏拇指偏移校准与个人滑行词频（`NineKeyGlideCalibrator`）**：
//!    对确认上屏词执行折叠九键逆向对齐，按竖屏/横屏分别以带收缩与硬上限的 EWMA 更新 `2–9` 八个键位的虚拟中心，
//!    同时维护个人高频九键滑行词计数，持久化到 `nine_key_glide_calibration.json`。

use std::collections::HashMap;
use std::path::Path;

use serde::{Deserialize, Serialize};

use super::glide_lexicon::{collapsed_digits_eq, JointCandidateInput, JointNineKeyCandidate};

use super::KEYPAD;
use crate::pinyin::glide::GlidePosture;

/// 至少累积确认多少次九键滑行词后才启用键心偏移，避免偶发单次误滑影响解码。
const MIN_TOTAL_OBSERVATIONS: u32 = 2;
/// 单个对齐数字键允许参与校准的最大欧氏距离（归一化键宽/高单位）：更远的点多为刻意切弯，不计入偏置。
const MAX_SAMPLE_DISTANCE: f32 = 0.85;
/// 单次观测残差的分量裁剪上限（键宽/高单位）。
const MAX_RESIDUAL: f32 = 0.55;
/// 最终施加到九键键心的有效偏移硬上限（严格小于 0.5，绝不会把键位拖入邻键）。
const MAX_EFFECTIVE_OFFSET: f32 = 0.40;
/// 单键与全局偏移的 EWMA 学习率。
const KEY_ALPHA: f32 = 0.18;
const GLOBAL_ALPHA: f32 = 0.10;
/// 单键与全局置信度爬坡样本数。
const KEY_CONFIDENCE_RAMP: f32 = 6.0;
const GLOBAL_CONFIDENCE_RAMP: f32 = 8.0;
const GLOBAL_MAX_WEIGHT: f32 = 0.40;
/// 个人九键滑行词频表最大条目数。
const MAX_LEARNED_WORDS: usize = 512;
/// 个人九键同轨迹混淆偏好表最大条目数（键格式 `"{collapsed_keys}:{word}"`）。
const MAX_LEARNED_PATH_WORDS: usize = 512;
/// 个人九键滑行高频词加分系数与封顶（让用户显式确认 3–4 次的偏好词能压过静态高频同码词，如「二手/的时候」「滑行/欢迎」「地址/第一」）。
const LEARNED_WORD_BONUS_SCALE: f32 = 0.50;
const LEARNED_WORD_BONUS_MAX: f32 = 1.85;
/// 个人同轨迹定向混淆偏好加分系数与封顶；与通用词频合并后总封顶 `LEARNED_COMBINED_BONUS_MAX`。
const LEARNED_PATH_WORD_BONUS_SCALE: f32 = 0.45;
const LEARNED_PATH_WORD_BONUS_MAX: f32 = 1.60;
const LEARNED_COMBINED_BONUS_MAX: f32 = 2.45;
/// 每隔多少次有效确认自动落盘一次。
const SAVE_BATCH_SIZE: u16 = 4;
/// 单次重试尝试中最多记住的被拒词/读音条数。
const MAX_REJECTED_ITEMS: usize = 6;
/// 九键单键方差初始值与裁剪区间（σ ∈ [0.11, 0.55] 键宽）。
const DEFAULT_KEY_VARIANCE: f32 = 0.06;
const MIN_KEY_VARIANCE: f32 = 0.012;
const MAX_KEY_VARIANCE: f32 = 0.30;
const MIN_LM_SCALE_OBSERVATIONS: u32 = 6;
const LM_SCALE_MIN: f32 = 0.82;
const LM_SCALE_MAX: f32 = 1.20;

fn default_variances() -> [(f32, f32); 8] {
    [(DEFAULT_KEY_VARIANCE, DEFAULT_KEY_VARIANCE); 8]
}

fn default_lm_scale() -> f32 {
    1.0
}

fn update_nine_key_lm_scale(
    lm_scale: &mut f32,
    revert_ewma: &mut f32,
    key_variances: &[(f32, f32); 8],
    key_counts: &[u16; 8],
    reverted: bool,
    step: f32,
) {
    if !reverted {
        *revert_ewma *= 0.92;
        *lm_scale = (*lm_scale + (1.0 - *lm_scale) * 0.04).clamp(LM_SCALE_MIN, LM_SCALE_MAX);
        return;
    }
    *revert_ewma = (*revert_ewma * 0.82 + 0.18).clamp(0.0, 1.0);
    let mut sum_var = 0.0f32;
    let mut observed = 0u32;
    for (var, &cnt) in key_variances.iter().zip(key_counts) {
        if cnt > 0 && var.0.is_finite() && var.1.is_finite() {
            sum_var += 0.5 * (var.0 + var.1);
            observed += 1;
        }
    }
    let avg_sigma = if observed > 0 {
        (sum_var / observed as f32).sqrt()
    } else {
        DEFAULT_KEY_VARIANCE.sqrt()
    };
    if avg_sigma > 0.28 {
        *lm_scale = (*lm_scale + step).clamp(LM_SCALE_MIN, LM_SCALE_MAX);
    } else if avg_sigma < 0.20 {
        *lm_scale = (*lm_scale - step).clamp(LM_SCALE_MIN, LM_SCALE_MAX);
    }
}

/// 最近一笔活跃九键滑行的轻量快照，供取消/退格记录拒绝词及确认选词后反算键心偏移。
#[derive(Debug, Clone)]
pub(super) struct ActiveNineKeyGlideStroke {
    /// 未校准的原始归一化键心（`2..=9`），确保偏移残差始终相对物理键心计算，防止漂移滚雪球。
    pub raw_centers: [(f32, f32); 8],
    /// 重采样归一化轨迹点（键宽/高单位）。
    pub sample_points: Vec<(f32, f32)>,
    /// 本笔滑行的握姿分桶（竖屏 / 横屏 / 左单手 / 右单手）。
    pub posture: GlidePosture,
    /// 本笔滑行写入后排在首位的词与全拼读音（用户取消或全删时视为拒绝目标）。
    pub top_word: String,
    pub top_reading: String,
    /// 本笔提交进 `digits` 的起始偏移，用于连续滑行时识别最后一段。
    pub digits_offset: usize,
}

/// 当前输入尝试中被用户取消或退格拒绝的九键滑行词与读音记忆。
#[derive(Debug, Clone, Default)]
pub(super) struct NineKeyRejectedGlide {
    pub words: Vec<String>,
    pub readings: Vec<String>,
}

impl NineKeyRejectedGlide {
    pub fn record(&mut self, word: &str, reading: &str) {
        if !word.is_empty() && !self.words.iter().any(|w| w == word) {
            if self.words.len() >= MAX_REJECTED_ITEMS {
                self.words.remove(0);
            }
            self.words.push(word.to_owned());
        }
        // 拒绝一个词并不代表拒绝所有同音词。仅有笔段读音时才按读音降权。
        if word.is_empty() && !reading.is_empty() && !self.readings.iter().any(|r| r == reading) {
            if self.readings.len() >= MAX_REJECTED_ITEMS {
                self.readings.remove(0);
            }
            self.readings.push(reading.to_owned());
        }
    }

    /// 高频词在扣分后仍可能反复领跑。只在前三项找同轨迹的未拒候选，
    /// 保留被拒词供点选，避免为了换词把残缺路径或模糊音顶到首位。
    pub fn promote_unseen_alternative(&self, ranked: &mut [JointNineKeyCandidate]) {
        if self.words.is_empty() || ranked.len() < 2 {
            return;
        }
        let leader = &ranked[0];
        if !self.words.contains(&leader.word) {
            return;
        }
        let alternative = ranked.iter().take(3).position(|c| {
            !c.fuzzy
                && !self.words.contains(&c.word)
                && !self.readings.contains(&c.canonical_pinyin)
                && collapsed_digits_eq(&leader.digits, &c.digits)
        });
        if let Some(index) = alternative {
            ranked[..=index].rotate_right(1);
        }
    }

    /// 空上文重滑时只交换第二、三项。被拒词与前两项都是单字或同尾字时，
    /// 让另一种同轨迹解释更靠前；被拒词仍可点选。
    pub fn diversify_retry_choices(
        &self,
        ranked: &mut [JointNineKeyCandidate],
        inputs: &[JointCandidateInput<'_>],
    ) {
        let [first, second, third, ..] = ranked else {
            return;
        };
        if third.fuzzy
            || self.words.contains(&third.word)
            || self.readings.contains(&third.canonical_pinyin)
            || !collapsed_digits_eq(&first.digits, &third.digits)
        {
            return;
        }
        let single_pair = !first.canonical_pinyin.contains('\'')
            && !second.canonical_pinyin.contains('\'')
            && third.canonical_pinyin.contains('\'');
        let ending = first.word.chars().next_back();
        let same_ending = second.word.chars().next_back() == ending
            && third.word.chars().next_back() != ending;
        let second_rejected = self.words.contains(&second.word);
        if !second_rejected && !single_pair && !same_ending {
            return;
        }
        // 拒绝记忆可能来自另一条轨迹，不能据此改动新输入的候选栏。
        if inputs.iter().any(|item| {
            self.words.iter().any(|w| w == item.word)
                && collapsed_digits_eq(item.digits, &first.digits)
                && (second_rejected
                    || (single_pair && !item.canonical_pinyin.contains('\''))
                    || (same_ending && item.word.chars().next_back() == ending))
        }) {
            ranked.swap(1, 2);
        }
    }

    pub fn clear(&mut self) {
        self.words.clear();
        self.readings.clear();
    }

    #[cfg(test)]
    pub fn is_empty(&self) -> bool {
        self.words.is_empty() && self.readings.is_empty()
    }
}

/// 单一姿态（竖屏或横屏）下的 8 键拇指落点偏移、逐键方差与自适应 `LM_SCALE` 状态。
#[derive(Debug, Clone, Serialize, Deserialize)]
struct NineKeyOrientationCalibration {
    #[serde(default = "default_offsets")]
    key_offsets: [(f32, f32); 8],
    #[serde(default = "default_counts")]
    key_counts: [u16; 8],
    /// 起手/收尾键专属偏移（区分拇指起手偏下/收尾惯性过冲与中段途经偏移）。
    #[serde(default = "default_offsets")]
    endpoint_offsets: [(f32, f32); 8],
    #[serde(default = "default_counts")]
    endpoint_counts: [u16; 8],
    /// 中段途经键专属偏移。
    #[serde(default = "default_offsets")]
    mid_offsets: [(f32, f32); 8],
    #[serde(default = "default_counts")]
    mid_counts: [u16; 8],
    #[serde(default = "default_variances")]
    key_variances: [(f32, f32); 8],
    #[serde(default)]
    global_offset: (f32, f32),
    #[serde(default)]
    total_observations: u32,
    #[serde(default = "default_lm_scale")]
    lm_scale: f32,
    #[serde(default)]
    revert_ewma: f32,
}

impl Default for NineKeyOrientationCalibration {
    fn default() -> Self {
        Self {
            key_offsets: default_offsets(),
            key_counts: default_counts(),
            endpoint_offsets: default_offsets(),
            endpoint_counts: default_counts(),
            mid_offsets: default_offsets(),
            mid_counts: default_counts(),
            key_variances: default_variances(),
            global_offset: (0.0, 0.0),
            total_observations: 0,
            lm_scale: default_lm_scale(),
            revert_ewma: 0.0,
        }
    }
}

impl NineKeyOrientationCalibration {
    fn effective_offset(&self, key_idx: usize) -> (f32, f32) {
        if self.total_observations < MIN_TOTAL_OBSERVATIONS || key_idx >= 8 {
            return (0.0, 0.0);
        }
        let key_blend = (f32::from(self.key_counts[key_idx]) / KEY_CONFIDENCE_RAMP).min(1.0);
        let global_blend = ((self.total_observations as f32) / GLOBAL_CONFIDENCE_RAMP).min(1.0)
            * GLOBAL_MAX_WEIGHT;
        let (gx, gy) = self.global_offset;
        let (kx, ky) = self.key_offsets[key_idx];
        let ox = (gx * global_blend + kx * (0.65 * key_blend))
            .clamp(-MAX_EFFECTIVE_OFFSET, MAX_EFFECTIVE_OFFSET);
        let oy = (gy * global_blend + ky * (0.65 * key_blend))
            .clamp(-MAX_EFFECTIVE_OFFSET, MAX_EFFECTIVE_OFFSET);
        if ox.is_finite() && oy.is_finite() {
            (ox, oy)
        } else {
            (0.0, 0.0)
        }
    }

    fn effective_role_offset(&self, key_idx: usize, is_endpoint: bool) -> (f32, f32) {
        let base = self.effective_offset(key_idx);
        if self.total_observations < MIN_TOTAL_OBSERVATIONS || key_idx >= 8 {
            return (0.0, 0.0);
        }
        let (role_off, role_cnt) = if is_endpoint {
            (self.endpoint_offsets[key_idx], self.endpoint_counts[key_idx])
        } else {
            (self.mid_offsets[key_idx], self.mid_counts[key_idx])
        };
        if role_cnt == 0 || !role_off.0.is_finite() || !role_off.1.is_finite() {
            return base;
        }
        let role_blend = (f32::from(role_cnt) / KEY_CONFIDENCE_RAMP).min(1.0);
        let global_blend = ((self.total_observations as f32) / GLOBAL_CONFIDENCE_RAMP).min(1.0)
            * GLOBAL_MAX_WEIGHT;
        let (gx, gy) = self.global_offset;
        let role_x = (gx * (global_blend * 0.5) + role_off.0 * 0.72)
            .clamp(-MAX_EFFECTIVE_OFFSET, MAX_EFFECTIVE_OFFSET);
        let role_y = (gy * (global_blend * 0.5) + role_off.1 * 0.72)
            .clamp(-MAX_EFFECTIVE_OFFSET, MAX_EFFECTIVE_OFFSET);
        let ox = (base.0 * (1.0 - role_blend) + role_x * role_blend)
            .clamp(-MAX_EFFECTIVE_OFFSET, MAX_EFFECTIVE_OFFSET);
        let oy = (base.1 * (1.0 - role_blend) + role_y * role_blend)
            .clamp(-MAX_EFFECTIVE_OFFSET, MAX_EFFECTIVE_OFFSET);
        if ox.is_finite() && oy.is_finite() {
            (ox, oy)
        } else {
            base
        }
    }

    fn observe_alignment(
        &mut self,
        aligned: &[(usize, f32, f32)],
        raw_centers: &[(f32, f32); 8],
    ) -> bool {
        let mut valid_dx = 0.0f32;
        let mut valid_dy = 0.0f32;
        let mut valid_count = 0usize;
        let mut per_stroke: [(usize, f32, f32, bool); 24] = [(0, 0.0, 0.0, false); 24];
        let total_len = aligned.len();
        for (pos, &(idx, sx, sy)) in aligned.iter().enumerate() {
            if idx >= 8 || !sx.is_finite() || !sy.is_finite() {
                continue;
            }
            let (cx, cy) = raw_centers[idx];
            let dx = sx - cx;
            let dy = sy - cy;
            if dx.hypot(dy) > MAX_SAMPLE_DISTANCE {
                continue;
            }
            let cdx = dx.clamp(-MAX_RESIDUAL, MAX_RESIDUAL);
            let cdy = dy.clamp(-MAX_RESIDUAL, MAX_RESIDUAL);
            let is_endpoint = pos == 0 || pos + 1 == total_len;
            if valid_count < per_stroke.len() {
                per_stroke[valid_count] = (idx, cdx, cdy, is_endpoint);
            }
            valid_dx += cdx;
            valid_dy += cdy;
            valid_count += 1;
        }
        if valid_count < 2 {
            return false;
        }
        let stroke_mean_x = valid_dx / valid_count as f32;
        let stroke_mean_y = valid_dy / valid_count as f32;
        if self.total_observations == 0 {
            self.global_offset = (stroke_mean_x * 0.5, stroke_mean_y * 0.5);
        } else {
            self.global_offset.0 =
                self.global_offset.0 * (1.0 - GLOBAL_ALPHA) + stroke_mean_x * GLOBAL_ALPHA;
            self.global_offset.1 =
                self.global_offset.1 * (1.0 - GLOBAL_ALPHA) + stroke_mean_y * GLOBAL_ALPHA;
        }
        for &(idx, cdx, cdy, is_endpoint) in &per_stroke[..valid_count.min(per_stroke.len())] {
            let count = self.key_counts[idx];
            if count == 0 {
                self.key_offsets[idx] = (cdx * 0.5, cdy * 0.5);
                self.key_variances[idx] = (
                    (cdx * cdx).clamp(MIN_KEY_VARIANCE, MAX_KEY_VARIANCE),
                    (cdy * cdy).clamp(MIN_KEY_VARIANCE, MAX_KEY_VARIANCE),
                );
            } else {
                let dx_dev = cdx - self.key_offsets[idx].0;
                let dy_dev = cdy - self.key_offsets[idx].1;
                self.key_offsets[idx].0 =
                    self.key_offsets[idx].0 * (1.0 - KEY_ALPHA) + cdx * KEY_ALPHA;
                self.key_offsets[idx].1 =
                    self.key_offsets[idx].1 * (1.0 - KEY_ALPHA) + cdy * KEY_ALPHA;
                self.key_variances[idx].0 = (self.key_variances[idx].0 * (1.0 - KEY_ALPHA)
                    + dx_dev * dx_dev * KEY_ALPHA)
                    .clamp(MIN_KEY_VARIANCE, MAX_KEY_VARIANCE);
                self.key_variances[idx].1 = (self.key_variances[idx].1 * (1.0 - KEY_ALPHA)
                    + dy_dev * dy_dev * KEY_ALPHA)
                    .clamp(MIN_KEY_VARIANCE, MAX_KEY_VARIANCE);
            }
            self.key_counts[idx] = count.saturating_add(1);
            let (r_off, r_cnt) = if is_endpoint {
                (&mut self.endpoint_offsets[idx], &mut self.endpoint_counts[idx])
            } else {
                (&mut self.mid_offsets[idx], &mut self.mid_counts[idx])
            };
            if *r_cnt == 0 {
                *r_off = (cdx * 0.5, cdy * 0.5);
            } else {
                r_off.0 = r_off.0 * (1.0 - KEY_ALPHA) + cdx * KEY_ALPHA;
                r_off.1 = r_off.1 * (1.0 - KEY_ALPHA) + cdy * KEY_ALPHA;
            }
            *r_cnt = r_cnt.saturating_add(1);
        }
        self.total_observations = self.total_observations.saturating_add(1);
        true
    }

    fn sanitize(&mut self) {
        if !self.global_offset.0.is_finite() || !self.global_offset.1.is_finite() {
            self.global_offset = (0.0, 0.0);
        } else {
            self.global_offset.0 = self.global_offset.0.clamp(-MAX_RESIDUAL, MAX_RESIDUAL);
            self.global_offset.1 = self.global_offset.1.clamp(-MAX_RESIDUAL, MAX_RESIDUAL);
        }
        for group in [
            &mut self.key_offsets,
            &mut self.endpoint_offsets,
            &mut self.mid_offsets,
        ] {
            for offset in group.iter_mut() {
                if !offset.0.is_finite() || !offset.1.is_finite() {
                    *offset = (0.0, 0.0);
                } else {
                    offset.0 = offset.0.clamp(-MAX_RESIDUAL, MAX_RESIDUAL);
                    offset.1 = offset.1.clamp(-MAX_RESIDUAL, MAX_RESIDUAL);
                }
            }
        }
        for var in &mut self.key_variances {
            if !var.0.is_finite() || !var.1.is_finite() {
                *var = (DEFAULT_KEY_VARIANCE, DEFAULT_KEY_VARIANCE);
            } else {
                var.0 = var.0.clamp(MIN_KEY_VARIANCE, MAX_KEY_VARIANCE);
                var.1 = var.1.clamp(MIN_KEY_VARIANCE, MAX_KEY_VARIANCE);
            }
        }
        if !self.lm_scale.is_finite() {
            self.lm_scale = default_lm_scale();
        } else {
            self.lm_scale = self.lm_scale.clamp(LM_SCALE_MIN, LM_SCALE_MAX);
        }
        if !self.revert_ewma.is_finite() {
            self.revert_ewma = 0.0;
        } else {
            self.revert_ewma = self.revert_ewma.clamp(0.0, 1.0);
        }
    }
}

/// 仅保留最近一次上屏的滑行，用于核对宿主请求撤回的词。
pub(super) struct CommittedGlide {
    pub word: String,
    pub reading: String,
    pub undo: Option<Box<StrokeUndo>>,
}

/// 仅保存最近一次确认改动的姿态、词频与混淆对计数，避免每次选词复制整个个人词表。
pub(super) struct StrokeUndo {
    posture: GlidePosture,
    orientation: Option<NineKeyOrientationCalibration>,
    previous_count: Option<u32>,
    evicted: Option<(String, u32)>,
    path_word_key: Option<String>,
    previous_path_word_count: Option<u16>,
    evicted_path_word: Option<(String, u16)>,
}

/// 九键 8 键分横竖屏拇指偏移、起止/途经分偏移、逐键方差、自适应 `LM_SCALE` 与个人滑行词频/混淆对表。
#[derive(Debug, Clone, Serialize, Deserialize)]
pub(super) struct NineKeyGlideCalibrator {
    #[serde(default = "default_offsets")]
    key_offsets: [(f32, f32); 8],
    #[serde(default = "default_counts")]
    key_counts: [u16; 8],
    #[serde(default = "default_offsets")]
    endpoint_offsets: [(f32, f32); 8],
    #[serde(default = "default_counts")]
    endpoint_counts: [u16; 8],
    #[serde(default = "default_offsets")]
    mid_offsets: [(f32, f32); 8],
    #[serde(default = "default_counts")]
    mid_counts: [u16; 8],
    #[serde(default = "default_variances")]
    key_variances: [(f32, f32); 8],
    #[serde(default)]
    global_offset: (f32, f32),
    #[serde(default)]
    total_observations: u32,
    #[serde(default = "default_lm_scale")]
    lm_scale: f32,
    #[serde(default)]
    revert_ewma: f32,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    landscape: Option<Box<NineKeyOrientationCalibration>>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    one_handed_left: Option<Box<NineKeyOrientationCalibration>>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    one_handed_right: Option<Box<NineKeyOrientationCalibration>>,
    /// 个人已确认九键滑行词计数（按中文词面记录，如 `"地址"`、`"草莓"`、`"医院"`）。
    #[serde(default, skip_serializing_if = "HashMap::is_empty")]
    word_counts: HashMap<String, u32>,
    /// 个人同轨迹定向混淆偏好计数（键格式 `"{collapsed_keys}:{word}"`，如 `"3494:地址"`）。
    #[serde(default, skip_serializing_if = "HashMap::is_empty")]
    path_word_counts: HashMap<String, u16>,
    #[serde(skip)]
    dirty_updates: u16,
}

fn default_offsets() -> [(f32, f32); 8] {
    [(0.0, 0.0); 8]
}

fn default_counts() -> [u16; 8] {
    [0; 8]
}

impl Default for NineKeyGlideCalibrator {
    fn default() -> Self {
        Self {
            key_offsets: default_offsets(),
            key_counts: default_counts(),
            endpoint_offsets: default_offsets(),
            endpoint_counts: default_counts(),
            mid_offsets: default_offsets(),
            mid_counts: default_counts(),
            key_variances: default_variances(),
            global_offset: (0.0, 0.0),
            total_observations: 0,
            lm_scale: default_lm_scale(),
            revert_ewma: 0.0,
            landscape: None,
            one_handed_left: None,
            one_handed_right: None,
            word_counts: HashMap::new(),
            path_word_counts: HashMap::new(),
            dirty_updates: 0,
        }
    }
}

/// 成对的归一化起止键心与途经键心副本 `(endpoint_centers, mid_centers)`。
pub(super) type RoleKeyCenters = ([(f32, f32); 8], [(f32, f32); 8]);

impl NineKeyGlideCalibrator {
    pub fn load_or_default(path: &Path) -> Self {
        let Ok(bytes) = std::fs::read(path) else {
            return Self::default();
        };
        let Ok(mut cal) = serde_json::from_slice::<Self>(&bytes) else {
            return Self::default();
        };
        cal.sanitize();
        cal.dirty_updates = 0;
        cal
    }

    pub fn save_if_dirty(&mut self, path: &Path) {
        if self.dirty_updates == 0 {
            return;
        }
        let Ok(bytes) = serde_json::to_vec(self) else {
            return;
        };
        if let Some(parent) = path.parent() {
            let _ = std::fs::create_dir_all(parent);
        }
        let tmp = path.with_extension("json.tmp");
        if std::fs::write(&tmp, &bytes).is_ok() && std::fs::rename(&tmp, path).is_ok() {
            self.dirty_updates = 0;
        } else {
            let _ = std::fs::remove_file(&tmp);
        }
    }

    pub fn should_flush(&self) -> bool {
        self.dirty_updates >= SAVE_BATCH_SIZE
    }

    fn extra_bucket(&self, posture: GlidePosture) -> Option<&NineKeyOrientationCalibration> {
        match posture {
            GlidePosture::Portrait => None,
            GlidePosture::Landscape => self.landscape.as_deref(),
            GlidePosture::OneHandedLeft => self.one_handed_left.as_deref(),
            GlidePosture::OneHandedRight => self.one_handed_right.as_deref(),
        }
    }

    fn extra_bucket_mut(
        &mut self,
        posture: GlidePosture,
    ) -> Option<&mut NineKeyOrientationCalibration> {
        match posture {
            GlidePosture::Portrait => None,
            GlidePosture::Landscape => Some(
                self.landscape
                    .get_or_insert_with(|| Box::new(NineKeyOrientationCalibration::default())),
            ),
            GlidePosture::OneHandedLeft => Some(
                self.one_handed_left
                    .get_or_insert_with(|| Box::new(NineKeyOrientationCalibration::default())),
            ),
            GlidePosture::OneHandedRight => Some(
                self.one_handed_right
                    .get_or_insert_with(|| Box::new(NineKeyOrientationCalibration::default())),
            ),
        }
    }

    #[allow(dead_code)]
    pub fn effective_offset_for(&self, key_idx: usize, landscape: bool) -> (f32, f32) {
        self.effective_offset_for_posture(key_idx, GlidePosture::from_landscape(landscape))
    }

    pub fn effective_offset_for_posture(
        &self,
        key_idx: usize,
        posture: GlidePosture,
    ) -> (f32, f32) {
        if posture != GlidePosture::Portrait {
            return self
                .extra_bucket(posture)
                .map_or((0.0, 0.0), |b| b.effective_offset(key_idx));
        }
        if self.total_observations < MIN_TOTAL_OBSERVATIONS || key_idx >= 8 {
            return (0.0, 0.0);
        }
        let key_blend = (f32::from(self.key_counts[key_idx]) / KEY_CONFIDENCE_RAMP).min(1.0);
        let global_blend = ((self.total_observations as f32) / GLOBAL_CONFIDENCE_RAMP).min(1.0)
            * GLOBAL_MAX_WEIGHT;
        let (gx, gy) = self.global_offset;
        let (kx, ky) = self.key_offsets[key_idx];
        let ox = (gx * global_blend + kx * (0.65 * key_blend))
            .clamp(-MAX_EFFECTIVE_OFFSET, MAX_EFFECTIVE_OFFSET);
        let oy = (gy * global_blend + ky * (0.65 * key_blend))
            .clamp(-MAX_EFFECTIVE_OFFSET, MAX_EFFECTIVE_OFFSET);
        if ox.is_finite() && oy.is_finite() {
            (ox, oy)
        } else {
            (0.0, 0.0)
        }
    }

    /// 将当前姿态学习到的 8 键拇指偏移施加到归一化键心副本（兼容既有调用）。
    #[allow(dead_code)]
    pub fn apply_centers(&self, raw_centers: [(f32, f32); 8], landscape: bool) -> [(f32, f32); 8] {
        self.apply_centers_for_posture(raw_centers, GlidePosture::from_landscape(landscape))
    }

    /// 将指定握姿学习到的 8 键拇指偏移施加到归一化键心副本，供解码器与整词直评共享。
    pub fn apply_centers_for_posture(
        &self,
        raw_centers: [(f32, f32); 8],
        posture: GlidePosture,
    ) -> [(f32, f32); 8] {
        let mut adjusted = raw_centers;
        for (idx, center) in adjusted.iter_mut().enumerate() {
            let (ox, oy) = self.effective_offset_for_posture(idx, posture);
            center.0 += ox;
            center.1 += oy;
        }
        adjusted
    }

    /// 将指定握姿学习到的起止键偏移与途经键偏移分别施加到归一化键心副本，供解码器区分起手/收尾漂移与途经漂移。
    pub fn apply_role_centers_for_posture(
        &self,
        raw_centers: [(f32, f32); 8],
        posture: GlidePosture,
    ) -> RoleKeyCenters {
        let mut endpoint_centers = raw_centers;
        let mut mid_centers = raw_centers;
        let bucket = if posture == GlidePosture::Portrait {
            Some(self.portrait())
        } else {
            self.extra_bucket(posture).cloned()
        };
        let Some(bucket) = bucket else {
            return (endpoint_centers, mid_centers);
        };
        for idx in 0..8 {
            let (eox, eoy) = bucket.effective_role_offset(idx, true);
            endpoint_centers[idx].0 += eox;
            endpoint_centers[idx].1 += eoy;
            let (mox, moy) = bucket.effective_role_offset(idx, false);
            mid_centers[idx].0 += mox;
            mid_centers[idx].1 += moy;
        }
        (endpoint_centers, mid_centers)
    }

    /// 个人九键滑行词频加分（`0.0..=LEARNED_WORD_BONUS_MAX`），用于联合重排时温和偏置用户常滑词。
    pub fn word_bonus(&self, word: &str) -> f32 {
        let count = self.word_counts.get(word).copied().unwrap_or(0);
        if count == 0 {
            return 0.0;
        }
        (((count as f32) + 1.0).ln() * LEARNED_WORD_BONUS_SCALE).min(LEARNED_WORD_BONUS_MAX)
    }

    /// 个人同轨迹定向混淆偏好加分（`0.0..=LEARNED_PATH_WORD_BONUS_MAX`）。
    pub fn path_word_bonus(&self, collapsed_keys: &str, word: &str) -> f32 {
        if collapsed_keys.is_empty() || word.is_empty() || self.path_word_counts.is_empty() {
            return 0.0;
        }
        let lookup = format!("{collapsed_keys}:{word}");
        let count = self.path_word_counts.get(&lookup).copied().unwrap_or(0);
        if count == 0 {
            return 0.0;
        }
        (((count as f32) + 1.0).ln() * LEARNED_PATH_WORD_BONUS_SCALE)
            .min(LEARNED_PATH_WORD_BONUS_MAX)
    }

    /// 合并通用词频加分与同轨迹定向混淆偏好加分（受 `LEARNED_COMBINED_BONUS_MAX` 封顶保护）。
    pub fn word_bonus_for_path(&self, collapsed_keys: &str, word: &str) -> f32 {
        (self.word_bonus(word) + self.path_word_bonus(collapsed_keys, word))
            .min(LEARNED_COMBINED_BONUS_MAX)
    }

    fn portrait(&self) -> NineKeyOrientationCalibration {
        NineKeyOrientationCalibration {
            key_offsets: self.key_offsets,
            key_counts: self.key_counts,
            endpoint_offsets: self.endpoint_offsets,
            endpoint_counts: self.endpoint_counts,
            mid_offsets: self.mid_offsets,
            mid_counts: self.mid_counts,
            key_variances: self.key_variances,
            global_offset: self.global_offset,
            total_observations: self.total_observations,
            lm_scale: self.lm_scale,
            revert_ewma: self.revert_ewma,
        }
    }

    fn restore_portrait(&mut self, bucket: NineKeyOrientationCalibration) {
        self.key_offsets = bucket.key_offsets;
        self.key_counts = bucket.key_counts;
        self.endpoint_offsets = bucket.endpoint_offsets;
        self.endpoint_counts = bucket.endpoint_counts;
        self.mid_offsets = bucket.mid_offsets;
        self.mid_counts = bucket.mid_counts;
        self.key_variances = bucket.key_variances;
        self.global_offset = bucket.global_offset;
        self.total_observations = bucket.total_observations;
        self.lm_scale = bucket.lm_scale;
        self.revert_ewma = bucket.revert_ewma;
    }

    /// 确认一笔滑行，返回仅在当前会话内有效的撤回记录。
    pub fn observe_confirmed_stroke(
        &mut self,
        stroke: &ActiveNineKeyGlideStroke,
        selected_word: &str,
        canonical_pinyin: &str,
    ) -> Option<StrokeUndo> {
        let posture = stroke.posture;
        let orientation = if posture == GlidePosture::Portrait {
            Some(self.portrait())
        } else {
            self.extra_bucket(posture).cloned()
        };
        let mut updated = false;
        let collapsed_keys = canonical_pinyin_to_collapsed_keys(canonical_pinyin);
        if let Some(ref keys) = collapsed_keys {
            if let Some(aligned) =
                align_collapsed_keys_to_samples(keys, &stroke.sample_points, &stroke.raw_centers)
            {
                let mut bucket = orientation.clone().unwrap_or_default();
                updated = bucket.observe_alignment(&aligned, &stroke.raw_centers);
                if updated {
                    if let Some(dest) = self.extra_bucket_mut(posture) {
                        *dest = bucket;
                    } else {
                        self.restore_portrait(bucket);
                    }
                }
            }
        }
        let mut evicted = None;
        let previous_count = self.word_counts.get(selected_word).copied();
        let mut path_word_key = None;
        let mut previous_path_word_count = None;
        let mut evicted_path_word = None;
        if !selected_word.is_empty() && !selected_word.is_ascii() {
            let count = previous_count.unwrap_or(0).saturating_add(1);
            self.word_counts.insert(selected_word.to_owned(), count);
            if self.word_counts.len() > MAX_LEARNED_WORDS {
                if let Some(key) = self.word_counts.iter().min_by_key(|&(_, &c)| c).map(|(k, _)| k.clone()) {
                    evicted = self.word_counts.remove_entry(&key);
                }
            }
            if let Some(ref keys) = collapsed_keys {
                let collapsed_str: String = keys.iter().map(|&k| char::from(b'2' + k)).collect();
                if !collapsed_str.is_empty() {
                    let key = format!("{collapsed_str}:{selected_word}");
                    let is_correction = !stroke.top_word.is_empty() && stroke.top_word != selected_word;
                    let delta: u16 = if is_correction { 2 } else { 1 };
                    previous_path_word_count = self.path_word_counts.get(&key).copied();
                    let next_pw = previous_path_word_count.unwrap_or(0).saturating_add(delta);
                    self.path_word_counts.insert(key.clone(), next_pw);
                    path_word_key = Some(key);
                    if self.path_word_counts.len() > MAX_LEARNED_PATH_WORDS {
                        if let Some(min_k) = self
                            .path_word_counts
                            .iter()
                            .min_by_key(|&(_, &c)| c)
                            .map(|(k, _)| k.clone())
                        {
                            evicted_path_word = self.path_word_counts.remove_entry(&min_k);
                        }
                    }
                }
            }
            updated = true;
        }
        if !updated {
            return None;
        }
        self.observe_outcome_for_posture(posture, false);
        self.dirty_updates = self.dirty_updates.saturating_add(1);
        Some(StrokeUndo {
            posture,
            orientation,
            previous_count,
            evicted,
            path_word_key,
            previous_path_word_count,
            evicted_path_word,
        })
    }

    pub fn undo_confirmed_stroke(&mut self, word: &str, undo: StrokeUndo, path: &Path) {
        match undo.posture {
            GlidePosture::Portrait => self.restore_portrait(undo.orientation.unwrap_or_default()),
            GlidePosture::Landscape => self.landscape = undo.orientation.map(Box::new),
            GlidePosture::OneHandedLeft => self.one_handed_left = undo.orientation.map(Box::new),
            GlidePosture::OneHandedRight => self.one_handed_right = undo.orientation.map(Box::new),
        }
        if let Some((key, count)) = undo.evicted {
            self.word_counts.insert(key, count);
        }
        if let Some(count) = undo.previous_count {
            self.word_counts.insert(word.to_owned(), count);
        } else {
            self.word_counts.remove(word);
        }
        if let Some((key, count)) = undo.evicted_path_word {
            self.path_word_counts.insert(key, count);
        }
        if let Some(key) = undo.path_word_key {
            if let Some(count) = undo.previous_path_word_count {
                self.path_word_counts.insert(key, count);
            } else {
                self.path_word_counts.remove(&key);
            }
        }
        // 如果确认恰好触发了批量写入，立即修正磁盘；否则只需抵消本笔脏计数。
        if self.dirty_updates == 0 {
            self.dirty_updates = 1;
            self.save_if_dirty(path);
        } else {
            self.dirty_updates -= 1;
        }
    }

    /// 返回当前姿态下的自适应 `LM_SCALE`（兼容既有调用）。
    #[allow(dead_code)]
    pub fn adaptive_lm_scale(&self, landscape: bool) -> f32 {
        self.adaptive_lm_scale_for_posture(GlidePosture::from_landscape(landscape))
    }

    /// 返回指定握姿下的自适应 `LM_SCALE`（冷启动期恒为 `1.0`，成熟期收敛在 `[0.82, 1.20]`）。
    pub fn adaptive_lm_scale_for_posture(&self, posture: GlidePosture) -> f32 {
        if posture != GlidePosture::Portrait {
            self.extra_bucket(posture)
                .filter(|b| b.total_observations >= MIN_LM_SCALE_OBSERVATIONS)
                .map_or(1.0, |b| b.lm_scale.clamp(LM_SCALE_MIN, LM_SCALE_MAX))
        } else if self.total_observations >= MIN_LM_SCALE_OBSERVATIONS {
            self.lm_scale.clamp(LM_SCALE_MIN, LM_SCALE_MAX)
        } else {
            1.0
        }
    }

    /// 记录一次九键滑行确认或撤回结果（兼容既有调用）。
    #[allow(dead_code)]
    pub fn observe_outcome(&mut self, landscape: bool, reverted: bool) {
        self.observe_outcome_for_posture(GlidePosture::from_landscape(landscape), reverted);
    }

    /// 记录一次九键滑行在指定握姿下的确认或撤回结果，结合空间方差动态回调 `LM_SCALE`。
    pub fn observe_outcome_for_posture(&mut self, posture: GlidePosture, reverted: bool) {
        let step = if reverted { 0.025 } else { 0.0 };
        if let Some(bucket) = self.extra_bucket_mut(posture) {
            update_nine_key_lm_scale(
                &mut bucket.lm_scale,
                &mut bucket.revert_ewma,
                &bucket.key_variances,
                &bucket.key_counts,
                reverted,
                step,
            );
        } else {
            update_nine_key_lm_scale(
                &mut self.lm_scale,
                &mut self.revert_ewma,
                &self.key_variances,
                &self.key_counts,
                reverted,
                step,
            );
        }
        if reverted {
            self.dirty_updates = self.dirty_updates.saturating_add(1);
        }
    }

    fn sanitize(&mut self) {
        let mut bucket = self.portrait();
        bucket.sanitize();
        self.restore_portrait(bucket);
        if let Some(l) = self.landscape.as_deref_mut() {
            l.sanitize();
        }
        if let Some(l) = self.one_handed_left.as_deref_mut() {
            l.sanitize();
        }
        if let Some(r) = self.one_handed_right.as_deref_mut() {
            r.sanitize();
        }
    }
}

/// 将规范全拼（如 `"di'zhi"`、`"cao'mei"`）映射为折叠后的九键下标序列（`0..8`，至少 2 键）。
pub(super) fn canonical_pinyin_to_collapsed_keys(canonical_pinyin: &str) -> Option<Vec<u8>> {
    let mut keys = Vec::with_capacity(canonical_pinyin.len());
    for b in canonical_pinyin.bytes() {
        if !b.is_ascii_lowercase() {
            continue;
        }
        let k = KEYPAD[usize::from(b - b'a')] - b'2';
        if keys.last() != Some(&k) {
            keys.push(k);
        }
    }
    (keys.len() >= 2 && keys.len() <= 16).then_some(keys)
}

/// 单调动态规划将确认词的折叠九键序列逆向对齐到重采样轨迹点，供拇指偏移校准计算各键触点残差。
pub(super) fn align_collapsed_keys_to_samples(
    keys: &[u8],
    samples: &[(f32, f32)],
    raw_centers: &[(f32, f32); 8],
) -> Option<Vec<(usize, f32, f32)>> {
    let m = keys.len();
    let n = samples.len();
    if m < 2 || n < m || m > 16 || n > 96 {
        return None;
    }
    let mut dp = vec![vec![f32::INFINITY; n]; m];
    let mut back = vec![vec![0usize; n]; m];
    let first = usize::from(keys[0]);
    let (fcx, fcy) = raw_centers[first];
    dp[0][0] = (samples[0].0 - fcx).powi(2) + (samples[0].1 - fcy).powi(2);

    for i in 1..m {
        let key = usize::from(keys[i]);
        let (cx, cy) = raw_centers[key];
        let min_j = i;
        let max_j = if i == m - 1 { n - 1 } else { n - (m - i) };
        for j in min_j..=max_j {
            let d2 = (samples[j].0 - cx).powi(2) + (samples[j].1 - cy).powi(2);
            let mut best_prev = f32::INFINITY;
            let mut best_idx = 0usize;
            for prev_j in (i - 1)..j {
                let cand = dp[i - 1][prev_j];
                if cand < best_prev {
                    best_prev = cand;
                    best_idx = prev_j;
                }
            }
            if best_prev.is_finite() {
                dp[i][j] = best_prev + d2;
                back[i][j] = best_idx;
            }
        }
    }

    if !dp[m - 1][n - 1].is_finite() {
        return None;
    }
    let mut path_idx = vec![0usize; m];
    let mut cur = n - 1;
    for i in (0..m).rev() {
        path_idx[i] = cur;
        if i > 0 {
            cur = back[i][cur];
        }
    }
    let mut out = Vec::with_capacity(m);
    for (i, &sample_i) in path_idx.iter().enumerate() {
        let (sx, sy) = samples[sample_i];
        out.push((usize::from(keys[i]), sx, sy));
    }
    Some(out)
}

#[cfg(test)]
mod tests {
    use crate::nine_key::glide::tests::{nine_key_keyboard, stroke_digits, test_session};
    use super::*;

    fn standard_nine_key_centers() -> [(f32, f32); 8] {
        [
            (1.5, 0.5), // 2
            (2.5, 0.5), // 3
            (0.5, 1.5), // 4
            (1.5, 1.5), // 5
            (2.5, 1.5), // 6
            (0.5, 2.5), // 7
            (1.5, 2.5), // 8
            (2.5, 2.5), // 9
        ]
    }

    #[test]
    fn undo_glide_restores_personal_bonus_after_flush_and_mismatch() {
        let mut harness = test_session(
            "CREATE TABLE tbl_2_d(key TEXT,jp TEXT,value TEXT,weight INTEGER);
             INSERT INTO tbl_2_d VALUES('di''yi','dy','第一',2500000),('di''zhi','dz','地址',600000);",
        );
        let s = &mut harness.session;
        s.learning = true;
        let kb = nine_key_keyboard();
        let stroke = stroke_digits(&kb, "3494");
        let path = s.paths.user("nine_key_glide_calibration.json");
        let mut previous = 0.0;
        for index in 0..4 {
            assert!(s.glide(&kb, &stroke).handled);
            previous = s.glide_calibrator.as_ref().unwrap().word_bonus("地址");
            let pos = s.snapshot().candidates.iter().position(|c| c.word.as_str() == "地址").unwrap();
            assert_eq!(s.select(pos).commit.as_deref(), Some("地址"));
            if index == 0 {
                assert_eq!(previous, 0.0);
            }
        }
        let learned = NineKeyGlideCalibrator::load_or_default(&path).word_bonus("地址");
        assert!(learned > previous);
        assert!(!s.undo_last_learning("第一"));
        assert_eq!(s.glide_calibrator.as_ref().unwrap().word_bonus("地址"), learned);
        assert!(s.undo_last_learning("地址"));
        assert_eq!(s.glide_calibrator.as_ref().unwrap().word_bonus("地址"), previous);
        assert_eq!(NineKeyGlideCalibrator::load_or_default(&path).word_bonus("地址"), previous);
        assert!(!s.rejected_glide.is_empty());
        assert!(!s.undo_last_learning("地址"));
    }

    #[test]
    fn undo_restores_evicted_word_and_orientation_without_writing_unflushed_changes() {
        let mut cal = NineKeyGlideCalibrator::default();
        for i in 0..MAX_LEARNED_WORDS {
            cal.word_counts.insert(format!("测试{i}"), 1);
        }
        let before = cal.word_counts.clone();
        let raw = standard_nine_key_centers();
        let stroke = ActiveNineKeyGlideStroke {
            raw_centers: raw,
            sample_points: vec![raw[1], raw[2], raw[7], raw[2]],
            posture: GlidePosture::Landscape,
            top_word: "地址".to_owned(),
            top_reading: "di'zhi".to_owned(),
            digits_offset: 0,
        };
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("test.json");
        let undo = cal.observe_confirmed_stroke(&stroke, "地址", "di'zhi").unwrap();
        assert!(cal.landscape.is_some());
        assert!(undo.evicted.is_some());
        cal.undo_confirmed_stroke("地址", undo, &path);
        assert_eq!(cal.word_counts, before);
        assert!(cal.landscape.is_none());
        assert_eq!(cal.dirty_updates, 0);
        assert!(!path.exists());
    }

    #[test]
    fn calibrator_converges_on_systematic_thumb_offset_and_isolates_orientations() {
        let raw = standard_nine_key_centers();
        let mut cal = NineKeyGlideCalibrator::default();
        // 竖屏持续偏右 +0.24、偏下 +0.18 滑行 `di'zhi` (3->4->9->4)
        let shifted_pts: Vec<(f32, f32)> = [1usize, 2, 7, 2]
            .iter()
            .map(|&k| (raw[k].0 + 0.24, raw[k].1 + 0.18))
            .collect();
        let stroke = ActiveNineKeyGlideStroke {
            raw_centers: raw,
            sample_points: shifted_pts,
            posture: GlidePosture::Portrait,
            top_word: "地址".to_string(),
            top_reading: "di'zhi".to_string(),
            digits_offset: 0,
        };
        for _ in 0..8 {
            assert!(cal.observe_confirmed_stroke(&stroke, "地址", "di'zhi").is_some());
        }
        let (ox, oy) = cal.effective_offset_for(1, false);
        assert!(ox > 0.10 && ox <= MAX_EFFECTIVE_OFFSET, "ox={ox}");
        assert!(oy > 0.07 && oy <= MAX_EFFECTIVE_OFFSET, "oy={oy}");
        // 横屏桶必须保持 0，不串扰
        assert_eq!(cal.effective_offset_for(1, true), (0.0, 0.0));
        // 个人高频词加分生效
        assert!(cal.word_bonus("地址") > 0.5);
        assert_eq!(cal.word_bonus("第一"), 0.0);
    }

    #[test]
    fn calibrator_rejects_outliers_and_round_trips_json() {
        let raw = standard_nine_key_centers();
        let mut cal = NineKeyGlideCalibrator::default();
        // 极端离群点（偏移 1.6 > MAX_SAMPLE_DISTANCE）不得污染偏移
        let outlier_stroke = ActiveNineKeyGlideStroke {
            raw_centers: raw,
            sample_points: vec![(3.9, 2.1), (2.1, 3.1), (4.1, 4.1)],
            posture: GlidePosture::Portrait,
            top_word: "草莓".to_string(),
            top_reading: "cao'mei".to_string(),
            digits_offset: 0,
        };
        cal.observe_confirmed_stroke(&outlier_stroke, "草莓", "cao'mei");
        assert_eq!(cal.total_observations, 0);

        // 正常样本落盘并重读
        let normal_stroke = ActiveNineKeyGlideStroke {
            raw_centers: raw,
            sample_points: vec![(1.7, 0.6), (2.7, 1.6), (2.7, 0.6), (0.7, 1.6)],
            posture: GlidePosture::Portrait,
            top_word: "草莓".to_string(),
            top_reading: "cao'mei".to_string(),
            digits_offset: 0,
        };
        for _ in 0..4 {
            cal.observe_confirmed_stroke(&normal_stroke, "草莓", "cao'mei");
        }
        let tmp = std::env::temp_dir().join(format!(
            "msime-9k-cal-test-{}.json",
            std::process::id()
        ));
        cal.save_if_dirty(&tmp);
        let loaded = NineKeyGlideCalibrator::load_or_default(&tmp);
        let _ = std::fs::remove_file(&tmp);
        assert_eq!(
            loaded.effective_offset_for(0, false),
            cal.effective_offset_for(0, false)
        );
        assert_eq!(loaded.word_bonus("草莓"), cal.word_bonus("草莓"));
    }

    #[test]
    fn calibrator_separates_endpoint_and_midpoint_offsets() {
        let raw = standard_nine_key_centers();
        let mut cal = NineKeyGlideCalibrator::default();
        // 轨迹 3 -> 4 -> 9 -> 4（键 4 既做中段途经又做收尾，但在不同笔里区分起止偏下 +0.25、途经偏上 -0.25）：
        // `di'zhi` (1 -> 2 -> 7 -> 2)：键 1、2 作起止时偏下 +0.26；`yi'zhi` 键 2 作中段时偏上 -0.24。
        // 用 `3->4->9->6` (1, 2, 7, 4)：起止(1,4) 偏下 +0.25，途经(2,7) 偏上 -0.25；再用 `4->9->6->4` 对比键 2。
        let stroke_mid_up = ActiveNineKeyGlideStroke {
            raw_centers: raw,
            sample_points: vec![
                (raw[1].0, raw[1].1 + 0.26),
                (raw[2].0, raw[2].1 - 0.24),
                (raw[7].0, raw[7].1 - 0.24),
                (raw[2].0, raw[2].1 + 0.26),
            ],
            posture: GlidePosture::Portrait,
            top_word: "地址".to_string(),
            top_reading: "di'zhi".to_string(),
            digits_offset: 0,
        };
        for _ in 0..8 {
            assert!(cal
                .observe_confirmed_stroke(&stroke_mid_up, "地址", "di'zhi")
                .is_some());
        }
        let (ep_centers, mid_centers) =
            cal.apply_role_centers_for_posture(raw, GlidePosture::Portrait);
        // 键 2（数字 4）：作收尾偏下（> raw[2].1），作途经偏上（< raw[2].1），两者清晰分离不再互相抵消。
        assert!(
            ep_centers[2].1 > raw[2].1 + 0.08,
            "endpoint y={} raw={}",
            ep_centers[2].1,
            raw[2].1
        );
        assert!(
            mid_centers[2].1 < raw[2].1 - 0.08,
            "mid y={} raw={}",
            mid_centers[2].1,
            raw[2].1
        );
    }

    #[test]
    fn calibrator_learns_confusable_path_word_faster_on_correction_and_undoes_cleanly() {
        let raw = standard_nine_key_centers();
        let mut cal = NineKeyGlideCalibrator::default();
        let stroke = ActiveNineKeyGlideStroke {
            raw_centers: raw,
            sample_points: vec![raw[1], raw[2], raw[7], raw[2]],
            posture: GlidePosture::Portrait,
            top_word: "第一".to_string(),
            top_reading: "di'yi".to_string(),
            digits_offset: 0,
        };
        // 显式改选「地址」（不同于 top_word「第一」）应获得 +2 混淆对加速学习。
        let undo = cal
            .observe_confirmed_stroke(&stroke, "地址", "di'zhi")
            .expect("undo record");
        let bonus_after = cal.word_bonus_for_path("3494", "地址");
        assert!(bonus_after > cal.word_bonus("地址") + 0.4, "bonus={bonus_after}");
        // 非同路径词不应吃到 3494 混淆对加分。
        assert_eq!(cal.path_word_bonus("2464", "地址"), 0.0);

        let tmp = std::env::temp_dir().join(format!(
            "msime-9k-pw-undo-{}.json",
            std::process::id()
        ));
        cal.undo_confirmed_stroke("地址", undo, &tmp);
        assert_eq!(cal.word_bonus_for_path("3494", "地址"), 0.0);

        // 旧格式 JSON（不含新字段）可无缝反序列化。
        let legacy = r#"{"total_observations":3,"word_counts":{"地址":2}}"#;
        let parsed: NineKeyGlideCalibrator = serde_json::from_str(legacy).unwrap();
        assert!(parsed.word_bonus("地址") > 0.0);
        assert_eq!(parsed.path_word_bonus("3494", "地址"), 0.0);
    }

    fn candidate(word: &str, reading: &str, digits: &str, fuzzy: bool) -> JointNineKeyCandidate {
        JointNineKeyCandidate {
            word: word.to_owned(),
            canonical_pinyin: reading.to_owned(),
            digits: digits.to_owned(),
            weight: 100_000,
            geom_cost: 0.0,
            joint_score: 0.0,
            fuzzy,
            is_oov_synthesized: false,
        }
    }

    #[test]
    fn retry_diversity_requires_same_path_and_keeps_leader() {
        let mut ranked = [
            candidate("秒", "miao", "6426", false),
            candidate("面", "mian", "6426", false),
            candidate("你好", "ni'hao", "64426", false),
        ];
        let mut rejected = NineKeyRejectedGlide::default();
        let mut inputs = [JointCandidateInput {
            word: "年",
            canonical_pinyin: "nian",
            digits: "6426",
            weight: 100_000,
            geom_cost: 0.0,
        }];
        rejected.diversify_retry_choices(&mut ranked, &inputs);
        assert_eq!(ranked[1].word, "面");
        rejected.record("年", "nian");
        inputs[0].digits = "642";
        rejected.diversify_retry_choices(&mut ranked, &inputs);
        assert_eq!(ranked[1].word, "面");
        inputs[0].digits = "6426";
        ranked[2].fuzzy = true;
        rejected.diversify_retry_choices(&mut ranked, &inputs);
        assert_eq!(ranked[1].word, "面");
        ranked[2].fuzzy = false;
        rejected.diversify_retry_choices(&mut ranked, &inputs);
        assert_eq!(ranked.each_ref().map(|c| c.word.as_str()), ["秒", "你好", "面"]);
    }

    #[test]
    fn retry_diversity_checks_rejected_suffix_and_does_not_restore_rejected_words() {
        let mut ranked = [
            candidate("站上", "zhan'shang", "942674264", false),
            candidate("献上", "xian'shang", "942674264", false),
            candidate("招商", "zhao'shang", "942674264", false),
        ];
        let mut rejected = NineKeyRejectedGlide::default();
        let mut inputs = [JointCandidateInput {
            word: "展商",
            canonical_pinyin: "zhan'shang",
            digits: "942674264",
            weight: 100_000,
            geom_cost: 0.0,
        }];
        rejected.record("展商", "zhan'shang");
        rejected.diversify_retry_choices(&mut ranked, &inputs);
        assert_eq!(ranked[1].word, "献上");
        inputs[0].word = "线上";
        inputs[0].canonical_pinyin = "xian'shang";
        rejected.record("线上", "xian'shang");
        rejected.diversify_retry_choices(&mut ranked, &inputs);
        assert_eq!(ranked[1].word, "招商");
        ranked.swap(1, 2);
        rejected.record("招商", "zhao'shang");
        rejected.diversify_retry_choices(&mut ranked, &inputs);
        assert_eq!(ranked[1].word, "献上");
    }

    #[test]
    fn retry_only_promotes_unseen_exact_path_and_keeps_other_candidates_in_order() {
        let mut ranked = [
            candidate("第一", "di'yi", "3494", false),
            candidate("低", "di", "34", false),
            candidate("敌意", "di'yi", "3494", false),
            candidate("地质", "di'zhi", "34944", true),
            candidate("地址", "di'zhi", "34944", false),
        ];
        let mut rejected = NineKeyRejectedGlide::default();
        rejected.record("敌意", "di'yi");
        rejected.promote_unseen_alternative(&mut ranked);
        assert_eq!(ranked[0].word, "第一");
        rejected.record("第一", "di'yi");
        rejected.promote_unseen_alternative(&mut ranked);
        assert_eq!(ranked[0].word, "第一");
        ranked.swap(2, 3);
        rejected.promote_unseen_alternative(&mut ranked);
        assert_eq!(ranked[0].word, "第一");
        ranked.swap(2, 4);
        rejected.promote_unseen_alternative(&mut ranked);
        assert_eq!(
            ranked.each_ref().map(|c| c.word.as_str()),
            ["地址", "第一", "低", "敌意", "地质"]
        );
        ranked[..3].rotate_left(1);
        rejected.record("", "di'zhi");
        rejected.promote_unseen_alternative(&mut ranked);
        assert_eq!(ranked[0].word, "第一");
    }

    #[test]
    fn retry_keeps_homophones_until_individually_rejected() {
        let mut harness = test_session(
            "CREATE TABLE tbl_2_d(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_2_d VALUES('di''yi','dy','第一',2500000),\
             ('di''yi','dy','敌意',1800000),('di''zhi','dz','地址',600000);",
        );
        let s = &mut harness.session;
        let kb = nine_key_keyboard();
        let stroke = stroke_digits(&kb, "3494");
        for expected in ["第一", "敌意", "地址"] {
            assert!(s.glide(&kb, &stroke).handled);
            assert_eq!(s.snapshot().candidates[0].word.as_str(), expected);
            s.command(crate::types::Command::Cancel);
        }
    }

    #[test]
    fn rejected_glide_records_dedupes_caps_and_clears() {
        let mut rej = NineKeyRejectedGlide::default();
        rej.record("第一", "di'yi");
        rej.record("第一", "di'yi");
        assert_eq!(rej.words.len(), 1);
        assert!(rej.readings.is_empty());
        rej.record("", "di'yi");
        rej.record("", "di'yi");
        assert_eq!(rej.readings, ["di'yi"]);
        for i in 0..10 {
            rej.record(&format!("词{i}"), &format!("ci{i}"));
        }
        assert_eq!(rej.words.len(), MAX_REJECTED_ITEMS);
        rej.clear();
        assert!(rej.is_empty());
    }
}
