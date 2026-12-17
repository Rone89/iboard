//! 单手拇指滑行落点偏移的轻量级在线自适应校准。
//!
//! 记录用户确认上屏词对应的真实触点残差（单位：归一化键宽/键高），通过带收缩与硬上限保护的指数滑动平均（EWMA）
//! 温和修正各字母键的虚拟解码中心，既能适应单手握持时的系统性偏右/偏下漂移，又避免偶发切弯或单次误滑污染键位。

use std::collections::HashMap;
use std::path::Path;

use serde::{Deserialize, Serialize};

use super::{GlideKeyboard, GlidePosture};

/// 至少累积确认多少次滑行词后才启用键心偏移，避免前 1–2 次偶发滑偏影响后续解码。
const MIN_TOTAL_OBSERVATIONS: u32 = 2;
/// 单个对齐字母允许参与校准的最大欧氏距离（归一化键宽单位）：更远的点多为刻意切弯，不计入落点偏置。
const MAX_SAMPLE_DISTANCE: f32 = 0.78;
/// 单次观测残差的分量裁剪上限（键宽/键高单位）。
const MAX_RESIDUAL: f32 = 0.55;
/// 最终施加到键心的有效偏移硬上限（键宽/键高单位），保证任何情况下不会把键位拖到邻键。
const MAX_EFFECTIVE_OFFSET: f32 = 0.35;
/// 单键与全局偏移的 EWMA 学习率。
const KEY_ALPHA: f32 = 0.16;
const GLOBAL_ALPHA: f32 = 0.09;
/// 单键与全局置信度渐进爬坡样本数（比早期 5/8 更平滑，降低前几次偶发滑偏对键心的拉扯）。
const KEY_CONFIDENCE_RAMP: f32 = 8.0;
const GLOBAL_CONFIDENCE_RAMP: f32 = 10.0;
const GLOBAL_MAX_WEIGHT: f32 = 0.40;
/// 个人滑行词频表最大条目数，超出时淘汰低频旧词保持 JSON 体积可控。
const MAX_LEARNED_WORDS: usize = 512;
/// 个人滑行高频词加分系数与封顶（对齐 `min(ln(count + 1) * 0.4, 1.2)`）。
const LEARNED_WORD_BONUS_SCALE: f32 = 0.40;
const LEARNED_WORD_BONUS_MAX: f32 = 1.20;
/// 每隔多少次有效确认自动落盘一次，避免每次上屏都触发文件写入。
const SAVE_BATCH_SIZE: u16 = 4;
/// 单键落点方差初始值与裁剪上下界（对应标准差 σ ∈ [0.11, 0.53] 键宽）。
const DEFAULT_KEY_VARIANCE: f32 = 0.06;
const MIN_KEY_VARIANCE: f32 = 0.012;
const MAX_KEY_VARIANCE: f32 = 0.28;
/// 至少累积多少笔有效确认后才启用自适应 `LM_SCALE`，保证冷启动期恒为 1.0。
const MIN_LM_SCALE_OBSERVATIONS: u32 = 6;
const LM_SCALE_MIN: f32 = 0.82;
const LM_SCALE_MAX: f32 = 1.20;

fn default_variances() -> [(f32, f32); 26] {
    [(DEFAULT_KEY_VARIANCE, DEFAULT_KEY_VARIANCE); 26]
}

fn default_lm_scale() -> f32 {
    1.0
}

/// 单一姿态（竖屏或横屏）下的 26 键拇指落点偏移、逐键方差与自适应语言权重状态。
#[derive(Debug, Clone, Serialize, Deserialize)]
struct OrientationCalibration {
    #[serde(default = "default_offsets")]
    key_offsets: [(f32, f32); 26],
    #[serde(default = "default_counts")]
    key_counts: [u16; 26],
    #[serde(default = "default_variances")]
    key_variances: [(f32, f32); 26],
    #[serde(default)]
    global_offset: (f32, f32),
    #[serde(default)]
    total_observations: u32,
    #[serde(default = "default_lm_scale")]
    lm_scale: f32,
    #[serde(default)]
    revert_ewma: f32,
}

impl Default for OrientationCalibration {
    fn default() -> Self {
        Self {
            key_offsets: default_offsets(),
            key_counts: default_counts(),
            key_variances: default_variances(),
            global_offset: (0.0, 0.0),
            total_observations: 0,
            lm_scale: default_lm_scale(),
            revert_ewma: 0.0,
        }
    }
}

fn update_adaptive_lm_scale(
    lm_scale: &mut f32,
    revert_ewma: &mut f32,
    key_variances: &[(f32, f32)],
    key_counts: &[u16],
    reverted: bool,
    step: f32,
) {
    if !reverted {
        *revert_ewma *= 0.92;
        *lm_scale = (*lm_scale + (1.0 - *lm_scale) * 0.04).clamp(LM_SCALE_MIN, LM_SCALE_MAX);
        return;
    }
    *revert_ewma = (*revert_ewma * 0.82 + 0.18).clamp(0.0, 1.0);
    // 计算已观测键位的平均空间离散度 σ：
    // 离散度大（快速随手滑）遇撤回时温和提高 LM 权重；离散度小（精准用户）遇撤回时温和降低 LM 权重让几何占优。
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
    if avg_sigma > 0.27 {
        *lm_scale = (*lm_scale + step).clamp(LM_SCALE_MIN, LM_SCALE_MAX);
    } else if avg_sigma < 0.20 {
        *lm_scale = (*lm_scale - step).clamp(LM_SCALE_MIN, LM_SCALE_MAX);
    }
}

impl OrientationCalibration {
    fn effective_offset(&self, letter_idx: usize) -> (f32, f32) {
        if self.total_observations < MIN_TOTAL_OBSERVATIONS || letter_idx >= 26 {
            return (0.0, 0.0);
        }
        let key_blend = (f32::from(self.key_counts[letter_idx]) / KEY_CONFIDENCE_RAMP).min(1.0);
        let global_blend =
            ((self.total_observations as f32) / GLOBAL_CONFIDENCE_RAMP).min(1.0) * GLOBAL_MAX_WEIGHT;
        let (gx, gy) = self.global_offset;
        let (kx, ky) = self.key_offsets[letter_idx];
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

    fn observe_alignment(
        &mut self,
        aligned: &[(usize, f32, f32)],
        raw_centers: &[(f32, f32); 26],
    ) -> bool {
        let mut valid_dx = 0.0f32;
        let mut valid_dy = 0.0f32;
        let mut valid_count = 0usize;
        let mut per_stroke: [(usize, f32, f32); 32] = [(0, 0.0, 0.0); 32];
        for &(idx, sx, sy) in aligned {
            if idx >= 26 || !sx.is_finite() || !sy.is_finite() {
                continue;
            }
            let (cx, cy) = raw_centers[idx];
            let dx = sx - cx;
            let dy = sy - cy;
            if (dx * dx + dy * dy).sqrt() > MAX_SAMPLE_DISTANCE {
                continue;
            }
            let cdx = dx.clamp(-MAX_RESIDUAL, MAX_RESIDUAL);
            let cdy = dy.clamp(-MAX_RESIDUAL, MAX_RESIDUAL);
            if valid_count < per_stroke.len() {
                per_stroke[valid_count] = (idx, cdx, cdy);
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
        for &(idx, cdx, cdy) in &per_stroke[..valid_count.min(per_stroke.len())] {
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
        for offset in &mut self.key_offsets {
            if !offset.0.is_finite() || !offset.1.is_finite() {
                *offset = (0.0, 0.0);
            } else {
                offset.0 = offset.0.clamp(-MAX_RESIDUAL, MAX_RESIDUAL);
                offset.1 = offset.1.clamp(-MAX_RESIDUAL, MAX_RESIDUAL);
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

/// 单次 26 键滑行提交对校准器与个人滑行词频的原子撤回快照。
#[derive(Debug, Clone, Default)]
pub struct GlideCalibrationUndo {
    posture_snapshots: Vec<(GlidePosture, Option<OrientationCalibration>)>,
    word_previous: Vec<(String, Option<u32>)>,
    evicted_words: Vec<(String, u32)>,
    dirty_delta: u16,
    flushed_to_disk: bool,
}

impl GlideCalibrationUndo {
    pub fn is_empty(&self) -> bool {
        self.posture_snapshots.is_empty()
            && self.word_previous.is_empty()
            && self.evicted_words.is_empty()
            && self.dirty_delta == 0
    }

    pub fn mark_flushed(&mut self) {
        self.flushed_to_disk = true;
    }
}

/// 26 键拇指落点偏移、逐键方差、撤回自适应 `LM_SCALE` 与个人滑行词频状态（按竖屏/横屏独立分桶，向后兼容旧版 JSON）。
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct GlideKeyCalibrator {
    #[serde(default = "default_offsets")]
    key_offsets: [(f32, f32); 26],
    #[serde(default = "default_counts")]
    key_counts: [u16; 26],
    #[serde(default = "default_variances")]
    key_variances: [(f32, f32); 26],
    #[serde(default)]
    global_offset: (f32, f32),
    #[serde(default)]
    total_observations: u32,
    #[serde(default = "default_lm_scale")]
    lm_scale: f32,
    #[serde(default)]
    revert_ewma: f32,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    landscape: Option<Box<OrientationCalibration>>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    one_handed_left: Option<Box<OrientationCalibration>>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    one_handed_right: Option<Box<OrientationCalibration>>,
    /// 个人滑行已确认读音计数（规范 `'` 分隔小写全拼，如 `"wo'men"`、`"ni'hao"`），用于在重排阶段给常用滑行词温和加分。
    #[serde(default, skip_serializing_if = "HashMap::is_empty")]
    word_counts: HashMap<String, u32>,
    #[serde(skip)]
    dirty_updates: u16,
}

fn default_offsets() -> [(f32, f32); 26] {
    [(0.0, 0.0); 26]
}

fn default_counts() -> [u16; 26] {
    [0; 26]
}

impl Default for GlideKeyCalibrator {
    fn default() -> Self {
        Self {
            key_offsets: default_offsets(),
            key_counts: default_counts(),
            key_variances: default_variances(),
            global_offset: (0.0, 0.0),
            total_observations: 0,
            lm_scale: default_lm_scale(),
            revert_ewma: 0.0,
            landscape: None,
            one_handed_left: None,
            one_handed_right: None,
            word_counts: HashMap::new(),
            dirty_updates: 0,
        }
    }
}

impl GlideKeyCalibrator {
    /// 已确认的有效滑行校准样本总数（含竖屏、横屏与左/右单手）。
    #[cfg(test)]
    pub fn total_observations(&self) -> u32 {
        self.total_observations
            + self
                .landscape
                .as_deref()
                .map_or(0, |l| l.total_observations)
            + self
                .one_handed_left
                .as_deref()
                .map_or(0, |l| l.total_observations)
            + self
                .one_handed_right
                .as_deref()
                .map_or(0, |l| l.total_observations)
    }

    fn extra_bucket(&self, posture: GlidePosture) -> Option<&OrientationCalibration> {
        match posture {
            GlidePosture::Portrait => None,
            GlidePosture::Landscape => self.landscape.as_deref(),
            GlidePosture::OneHandedLeft => self.one_handed_left.as_deref(),
            GlidePosture::OneHandedRight => self.one_handed_right.as_deref(),
        }
    }

    fn extra_bucket_mut(&mut self, posture: GlidePosture) -> Option<&mut OrientationCalibration> {
        match posture {
            GlidePosture::Portrait => None,
            GlidePosture::Landscape => Some(
                self.landscape
                    .get_or_insert_with(|| Box::new(OrientationCalibration::default())),
            ),
            GlidePosture::OneHandedLeft => Some(
                self.one_handed_left
                    .get_or_insert_with(|| Box::new(OrientationCalibration::default())),
            ),
            GlidePosture::OneHandedRight => Some(
                self.one_handed_right
                    .get_or_insert_with(|| Box::new(OrientationCalibration::default())),
            ),
        }
    }

    fn portrait(&self) -> OrientationCalibration {
        OrientationCalibration {
            key_offsets: self.key_offsets,
            key_counts: self.key_counts,
            key_variances: self.key_variances,
            global_offset: self.global_offset,
            total_observations: self.total_observations,
            lm_scale: self.lm_scale,
            revert_ewma: self.revert_ewma,
        }
    }

    fn restore_portrait(&mut self, bucket: OrientationCalibration) {
        self.key_offsets = bucket.key_offsets;
        self.key_counts = bucket.key_counts;
        self.key_variances = bucket.key_variances;
        self.global_offset = bucket.global_offset;
        self.total_observations = bucket.total_observations;
        self.lm_scale = bucket.lm_scale;
        self.revert_ewma = bucket.revert_ewma;
    }

    fn observations_for_posture(&self, posture: GlidePosture) -> u32 {
        match posture {
            GlidePosture::Portrait => self.total_observations,
            other => self
                .extra_bucket(other)
                .map_or(0, |b| b.total_observations),
        }
    }

    /// 是否有尚未落盘的新校准更新。
    pub fn is_dirty(&self) -> bool {
        self.dirty_updates > 0
    }

    /// 达到批量落盘阈值时返回 `true`。
    pub fn should_flush(&self) -> bool {
        self.dirty_updates >= SAVE_BATCH_SIZE
    }

    /// 计算第 `letter_idx` 个字母键在竖屏下的有效偏移（兼容既有单测调用）。
    #[allow(dead_code)]
    pub fn effective_offset(&self, letter_idx: usize) -> (f32, f32) {
        self.effective_offset_for(letter_idx, false)
    }

    /// 按竖屏/横屏姿态计算第 `letter_idx` 个字母键此刻应施加的有效偏移（兼容既有调用）。
    pub fn effective_offset_for(&self, letter_idx: usize, landscape: bool) -> (f32, f32) {
        self.effective_offset_for_posture(letter_idx, GlidePosture::from_landscape(landscape))
    }

    /// 按四握姿分桶计算第 `letter_idx` 个字母键此刻应施加的有效偏移（归一化键宽/键高单位）。
    pub fn effective_offset_for_posture(
        &self,
        letter_idx: usize,
        posture: GlidePosture,
    ) -> (f32, f32) {
        if posture != GlidePosture::Portrait {
            return self
                .extra_bucket(posture)
                .map_or((0.0, 0.0), |b| b.effective_offset(letter_idx));
        }
        if self.total_observations < MIN_TOTAL_OBSERVATIONS || letter_idx >= 26 {
            return (0.0, 0.0);
        }
        let key_blend = (f32::from(self.key_counts[letter_idx]) / KEY_CONFIDENCE_RAMP).min(1.0);
        let global_blend =
            ((self.total_observations as f32) / GLOBAL_CONFIDENCE_RAMP).min(1.0) * GLOBAL_MAX_WEIGHT;
        let (gx, gy) = self.global_offset;
        let (kx, ky) = self.key_offsets[letter_idx];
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

    /// 一次性导出当前姿态（竖屏或横屏）26 个字母键的有效归一化偏移（键宽/键高单位），供外部滑行引擎（如 GlideBeam）同步施加；
    /// 尚未达到起效样本门槛或所有偏移接近 0 时返回 `None`。
    pub fn effective_offsets_for_all(&self, landscape: bool) -> Option<[(f32, f32); 26]> {
        self.effective_offsets_for_posture(GlidePosture::from_landscape(landscape))
    }

    pub fn effective_offsets_for_posture(&self, posture: GlidePosture) -> Option<[(f32, f32); 26]> {
        if self.observations_for_posture(posture) < MIN_TOTAL_OBSERVATIONS {
            return None;
        }
        let mut offsets = [(0.0f32, 0.0f32); 26];
        let mut any_nonzero = false;
        for (idx, slot) in offsets.iter_mut().enumerate() {
            let (ox, oy) = self.effective_offset_for_posture(idx, posture);
            if ox.abs() > 1e-4 || oy.abs() > 1e-4 {
                any_nonzero = true;
            }
            *slot = (ox, oy);
        }
        any_nonzero.then_some(offsets)
    }

    /// 返回叠加了当前握姿学习偏移后的虚拟键盘坐标，供 `GlideMatcher` / `ShuangpinGlideMatcher` 解码使用。
    pub fn apply(&self, keyboard: &GlideKeyboard) -> GlideKeyboard {
        let posture = keyboard.resolved_posture();
        if self.observations_for_posture(posture) < MIN_TOTAL_OBSERVATIONS || !keyboard.is_valid() {
            return keyboard.clone();
        }
        let mut calibrated = keyboard.clone();
        for (idx, center) in calibrated.centers.iter_mut().enumerate() {
            let (ox, oy) = self.effective_offset_for_posture(idx, posture);
            center.0 += ox * keyboard.key_width;
            center.1 += oy * keyboard.key_height;
        }
        calibrated
    }

    /// 用一次已确认上屏词的对齐结果更新竖屏偏移模型（兼容既有调用）。
    #[allow(dead_code)]
    pub fn observe_alignment(
        &mut self,
        aligned: &[(usize, f32, f32)],
        raw_centers: &[(f32, f32); 26],
    ) -> bool {
        self.observe_alignment_for_posture(aligned, raw_centers, GlidePosture::Portrait)
    }

    /// 用一次已确认上屏词的对齐结果按竖屏/横屏分桶更新偏移模型（兼容既有调用）。
    #[allow(dead_code)]
    pub fn observe_alignment_for(
        &mut self,
        aligned: &[(usize, f32, f32)],
        raw_centers: &[(f32, f32); 26],
        landscape: bool,
    ) -> bool {
        self.observe_alignment_for_posture(
            aligned,
            raw_centers,
            GlidePosture::from_landscape(landscape),
        )
    }

    /// 带撤回快照记录的四握姿落点偏移更新：若同一提交内重复触及同一握姿，仅保留首次改前状态。
    pub fn observe_alignment_for_posture_tracked(
        &mut self,
        aligned: &[(usize, f32, f32)],
        raw_centers: &[(f32, f32); 26],
        posture: GlidePosture,
        undo: &mut GlideCalibrationUndo,
    ) -> bool {
        let already_recorded = undo.posture_snapshots.iter().any(|(p, _)| *p == posture);
        if !already_recorded {
            let snapshot = if posture == GlidePosture::Portrait {
                Some(self.portrait())
            } else {
                self.extra_bucket(posture).cloned()
            };
            undo.posture_snapshots.push((posture, snapshot));
        }
        if self.observe_alignment_for_posture(aligned, raw_centers, posture) {
            undo.dirty_delta = undo.dirty_delta.saturating_add(1);
            true
        } else {
            if !already_recorded {
                undo.posture_snapshots.pop();
            }
            false
        }
    }

    /// 用一次已确认上屏词的对齐结果按四握姿分桶更新偏移模型。
    pub fn observe_alignment_for_posture(
        &mut self,
        aligned: &[(usize, f32, f32)],
        raw_centers: &[(f32, f32); 26],
        posture: GlidePosture,
    ) -> bool {
        if let Some(bucket) = self.extra_bucket_mut(posture) {
            if bucket.observe_alignment(aligned, raw_centers) {
                self.dirty_updates = self.dirty_updates.saturating_add(1);
                return true;
            }
            return false;
        }
        let mut valid_dx = 0.0f32;
        let mut valid_dy = 0.0f32;
        let mut valid_count = 0usize;
        let mut per_stroke: [(usize, f32, f32); 32] = [(0, 0.0, 0.0); 32];
        for &(idx, sx, sy) in aligned {
            if idx >= 26 || !sx.is_finite() || !sy.is_finite() {
                continue;
            }
            let (cx, cy) = raw_centers[idx];
            let dx = sx - cx;
            let dy = sy - cy;
            if (dx * dx + dy * dy).sqrt() > MAX_SAMPLE_DISTANCE {
                continue;
            }
            let cdx = dx.clamp(-MAX_RESIDUAL, MAX_RESIDUAL);
            let cdy = dy.clamp(-MAX_RESIDUAL, MAX_RESIDUAL);
            if valid_count < per_stroke.len() {
                per_stroke[valid_count] = (idx, cdx, cdy);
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
        for &(idx, cdx, cdy) in &per_stroke[..valid_count.min(per_stroke.len())] {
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
        }
        self.total_observations = self.total_observations.saturating_add(1);
        self.dirty_updates = self.dirty_updates.saturating_add(1);
        true
    }

    /// 返回当前姿态下的自适应 `LM_SCALE`（兼容既有调用）。
    #[allow(dead_code)]
    pub fn adaptive_lm_scale(&self, landscape: bool) -> f32 {
        self.adaptive_lm_scale_for_posture(GlidePosture::from_landscape(landscape))
    }

    /// 返回指定握姿分桶下的自适应 `LM_SCALE`（冷启动期恒为 `1.0`，成熟期严格收敛在 `[0.82, 1.20]`）。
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

    /// 返回某键位在当前姿态下学到的落点方差 `(σx², σy²)`。
    #[cfg(test)]
    pub fn key_variance_for(&self, letter_idx: usize, landscape: bool) -> (f32, f32) {
        if letter_idx >= 26 {
            return (DEFAULT_KEY_VARIANCE, DEFAULT_KEY_VARIANCE);
        }
        if landscape {
            self.landscape
                .as_deref()
                .map_or((DEFAULT_KEY_VARIANCE, DEFAULT_KEY_VARIANCE), |l| {
                    l.key_variances[letter_idx]
                })
        } else {
            self.key_variances[letter_idx]
        }
    }

    /// 记录一次 26 键滑行确认结果（兼容既有调用）。
    #[allow(dead_code)]
    pub fn observe_outcome(&mut self, landscape: bool, reverted: bool) {
        self.observe_outcome_for_posture(GlidePosture::from_landscape(landscape), reverted);
    }

    /// 记录一次 26 键滑行在指定握姿下的确认或撤回结果，按空间离散度与撤回率温和回调 `LM_SCALE`。
    pub fn observe_outcome_for_posture(&mut self, posture: GlidePosture, reverted: bool) {
        let step = if reverted { 0.025 } else { 0.0 };
        if let Some(bucket) = self.extra_bucket_mut(posture) {
            update_adaptive_lm_scale(
                &mut bucket.lm_scale,
                &mut bucket.revert_ewma,
                &bucket.key_variances,
                &bucket.key_counts,
                reverted,
                step,
            );
        } else {
            update_adaptive_lm_scale(
                &mut self.lm_scale,
                &mut self.revert_ewma,
                &self.key_variances,
                &self.key_counts,
                reverted,
                step,
            );
        }
        self.dirty_updates = self.dirty_updates.saturating_add(1);
    }

    /// 记录一条用户通过滑行确认上屏的规范拼音读音（如 `"wo'men"`、`"ni'hao"`），累计个人滑行词频。
    pub fn observe_confirmed_word(&mut self, reading: &str) {
        let normalized = normalize_learned_reading(reading);
        if normalized.is_empty() {
            return;
        }
        if !self.word_counts.contains_key(&normalized) && self.word_counts.len() >= MAX_LEARNED_WORDS
        {
            self.prune_word_counts();
        }
        let entry = self.word_counts.entry(normalized).or_insert(0);
        *entry = entry.saturating_add(1).min(100_000);
        self.dirty_updates = self.dirty_updates.saturating_add(1);
    }

    /// 计算给定 `'` 分隔拼音键的个人滑行词频加分（`min(ln(count + 1) * 0.4, 1.2)`，无记录为 `0.0`）。
    #[inline]
    pub fn word_bonus(&self, reading: &str) -> f32 {
        let Some(&count) = self.word_counts.get(reading) else {
            return 0.0;
        };
        if count == 0 {
            return 0.0;
        }
        ((count as f32).ln_1p() * LEARNED_WORD_BONUS_SCALE).min(LEARNED_WORD_BONUS_MAX)
    }

    /// 供单测核查指定读音在个人滑行词频表中的累计次数。
    #[cfg(test)]
    pub fn learned_word_count(&self, reading: &str) -> u32 {
        self.word_counts.get(reading).copied().unwrap_or(0)
    }

    /// 带撤回快照记录的个人滑行词频累加：保留首次改前计数并收集因容量上限被淘汰的旧词，供秒删无损还原。
    pub fn observe_confirmed_word_tracked(
        &mut self,
        reading: &str,
        undo: &mut GlideCalibrationUndo,
    ) {
        let normalized = normalize_learned_reading(reading);
        if normalized.is_empty() {
            return;
        }
        if !undo.word_previous.iter().any(|(k, _)| k == &normalized) {
            let prev = self.word_counts.get(&normalized).copied();
            undo.word_previous.push((normalized.clone(), prev));
        }
        if !self.word_counts.contains_key(&normalized) && self.word_counts.len() >= MAX_LEARNED_WORDS
        {
            self.prune_word_counts_collecting(Some(&mut undo.evicted_words));
        }
        let entry = self.word_counts.entry(normalized).or_insert(0);
        *entry = entry.saturating_add(1).min(100_000);
        self.dirty_updates = self.dirty_updates.saturating_add(1);
        undo.dirty_delta = undo.dirty_delta.saturating_add(1);
    }

    /// 撤回单次确认提交带来的全部校准偏移、个人词频与被挤出旧词；若本次提交已触发落盘则同步修正磁盘文件。
    pub fn undo_confirmed_batch(&mut self, undo: GlideCalibrationUndo, path: &Path) {
        for (posture, snapshot) in undo.posture_snapshots.into_iter().rev() {
            match posture {
                GlidePosture::Portrait => self.restore_portrait(snapshot.unwrap_or_default()),
                GlidePosture::Landscape => self.landscape = snapshot.map(Box::new),
                GlidePosture::OneHandedLeft => self.one_handed_left = snapshot.map(Box::new),
                GlidePosture::OneHandedRight => self.one_handed_right = snapshot.map(Box::new),
            }
        }
        for (key, prev) in undo.word_previous.into_iter().rev() {
            if let Some(count) = prev {
                self.word_counts.insert(key, count);
            } else {
                self.word_counts.remove(&key);
            }
        }
        for (key, count) in undo.evicted_words {
            self.word_counts.insert(key, count);
        }
        if undo.flushed_to_disk || self.dirty_updates == 0 {
            self.dirty_updates = 1;
            self.save(path);
        } else {
            self.dirty_updates = self.dirty_updates.saturating_sub(undo.dirty_delta);
        }
    }

    /// 重置全部握姿校准偏移、自适应 `LM_SCALE` 与个人滑行词频至非个性化基线；若提供路径且文件存在则同步清理/覆写。
    #[allow(dead_code)]
    pub fn reset(&mut self, path: Option<&Path>) {
        *self = Self::default();
        if let Some(p) = path.filter(|p| !p.as_os_str().is_empty()) {
            let _ = std::fs::remove_file(p);
        }
    }

    /// 淘汰词频最低的旧条目，使个人滑行词频表长期稳定在上限以内。
    fn prune_word_counts(&mut self) {
        self.prune_word_counts_collecting(None);
    }

    fn prune_word_counts_collecting(&mut self, mut evicted_out: Option<&mut Vec<(String, u32)>>) {
        if self.word_counts.len() < MAX_LEARNED_WORDS {
            return;
        }
        let target = MAX_LEARNED_WORDS.saturating_sub(MAX_LEARNED_WORDS / 8);
        let mut pairs: Vec<(String, u32)> = self
            .word_counts
            .iter()
            .map(|(k, &v)| (k.clone(), v))
            .collect();
        pairs.sort_by(|a, b| a.1.cmp(&b.1).then_with(|| a.0.cmp(&b.0)));
        let drop_count = pairs.len().saturating_sub(target);
        for (key, count) in pairs.into_iter().take(drop_count) {
            self.word_counts.remove(&key);
            if let Some(out) = evicted_out.as_deref_mut() {
                out.push((key, count));
            }
        }
    }

    /// 从用户数据目录读取持久化的校准文件；缺失、非法或符号链接时静默回退默认空态。
    pub fn load(path: &Path) -> Self {
        if path.as_os_str().is_empty() {
            return Self::default();
        }
        let Ok(meta) = std::fs::symlink_metadata(path) else {
            return Self::default();
        };
        if !meta.file_type().is_file() || meta.len() > 128 * 1024 {
            return Self::default();
        }
        let Ok(bytes) = std::fs::read(path) else {
            return Self::default();
        };
        let mut loaded: Self = serde_json::from_slice(&bytes).unwrap_or_default();
        loaded.sanitize();
        loaded
    }

    /// 将当前校准状态落盘到 `path`；写失败时静默忽略，不阻塞输入。
    pub fn save(&mut self, path: &Path) {
        if path.as_os_str().is_empty() || self.dirty_updates == 0 {
            return;
        }
        let Some(parent) = path.parent() else {
            return;
        };
        if std::fs::create_dir_all(parent).is_err() {
            return;
        }
        let Ok(encoded) = serde_json::to_vec(self) else {
            return;
        };
        let tmp = path.with_extension("json.tmp");
        if std::fs::write(&tmp, encoded).is_ok() && std::fs::rename(&tmp, path).is_ok() {
            self.dirty_updates = 0;
        } else {
            let _ = std::fs::remove_file(&tmp);
        }
    }

    fn sanitize(&mut self) {
        if !self.global_offset.0.is_finite() || !self.global_offset.1.is_finite() {
            self.global_offset = (0.0, 0.0);
        } else {
            self.global_offset.0 = self.global_offset.0.clamp(-MAX_RESIDUAL, MAX_RESIDUAL);
            self.global_offset.1 = self.global_offset.1.clamp(-MAX_RESIDUAL, MAX_RESIDUAL);
        }
        for offset in &mut self.key_offsets {
            if !offset.0.is_finite() || !offset.1.is_finite() {
                *offset = (0.0, 0.0);
            } else {
                offset.0 = offset.0.clamp(-MAX_RESIDUAL, MAX_RESIDUAL);
                offset.1 = offset.1.clamp(-MAX_RESIDUAL, MAX_RESIDUAL);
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
        if let Some(landscape) = self.landscape.as_mut() {
            landscape.sanitize();
        }
        if let Some(left) = self.one_handed_left.as_mut() {
            left.sanitize();
        }
        if let Some(right) = self.one_handed_right.as_mut() {
            right.sanitize();
        }
        self.word_counts.retain(|key, count| {
            *count > 0
                && !key.is_empty()
                && key.len() <= 48
                && key
                    .bytes()
                    .all(|b| b.is_ascii_lowercase() || b == b'\'')
        });
        for count in self.word_counts.values_mut() {
            *count = (*count).min(100_000);
        }
        if self.word_counts.len() > MAX_LEARNED_WORDS {
            self.prune_word_counts();
        }
        self.dirty_updates = 0;
    }
}

/// 规范化用于个人滑行词频记录的拼音键（小写 ASCII 与 `'`，过滤多余标点或空段）。
fn normalize_learned_reading(reading: &str) -> String {
    let mut out = String::with_capacity(reading.len());
    let mut prev_sep = true;
    for b in reading.bytes() {
        if b.is_ascii_alphabetic() {
            out.push(char::from(b.to_ascii_lowercase()));
            prev_sep = false;
        } else if b == b'\'' && !prev_sep {
            out.push('\'');
            prev_sep = true;
        }
    }
    while out.ends_with('\'') {
        out.pop();
    }
    if out.len() > 48 {
        out.clear();
    }
    out
}

#[cfg(test)]
mod posture_tests {
    use super::*;

    #[test]
    fn one_handed_left_and_right_buckets_stay_isolated_from_portrait_and_round_trip() {
        let mut cal = GlideKeyCalibrator::default();
        let raw_centers = [(0.0f32, 0.0f32); 26];
        // 左单手偏左 (-0.30)，右单手偏右 (+0.30)，竖屏不偏。
        for _ in 0..4 {
            assert!(cal.observe_alignment_for_posture(
                &[(0, -0.30, 0.0), (1, -0.30, 0.0)],
                &raw_centers,
                GlidePosture::OneHandedLeft,
            ));
            assert!(cal.observe_alignment_for_posture(
                &[(0, 0.30, 0.0), (1, 0.30, 0.0)],
                &raw_centers,
                GlidePosture::OneHandedRight,
            ));
        }
        let (lx, _) = cal.effective_offset_for_posture(0, GlidePosture::OneHandedLeft);
        let (rx, _) = cal.effective_offset_for_posture(0, GlidePosture::OneHandedRight);
        let (px, _) = cal.effective_offset_for_posture(0, GlidePosture::Portrait);
        assert!(lx < -0.05, "左单手应学到左偏，实际 {lx}");
        assert!(rx > 0.05, "右单手应学到右偏，实际 {rx}");
        assert_eq!(px, 0.0, "全宽竖屏不应被单手样本污染");

        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("glide_cal.json");
        cal.save(&path);
        let loaded = GlideKeyCalibrator::load(&path);
        assert_eq!(
            loaded.effective_offset_for_posture(0, GlidePosture::OneHandedLeft),
            cal.effective_offset_for_posture(0, GlidePosture::OneHandedLeft)
        );
        assert_eq!(
            loaded.effective_offset_for_posture(0, GlidePosture::OneHandedRight),
            cal.effective_offset_for_posture(0, GlidePosture::OneHandedRight)
        );
    }

    #[test]
    fn eviction_rollback_and_posture_clamping_and_reset_restore_clean_baseline() {
        let mut cal = GlideKeyCalibrator::default();
        for i in 0..MAX_LEARNED_WORDS {
            let mut u = GlideCalibrationUndo::default();
            let a = char::from(b'a' + (i / 26) as u8);
            let b = char::from(b'a' + (i % 26) as u8);
            cal.observe_confirmed_word_tracked(&format!("ci{a}{b}"), &mut u);
        }
        let before = cal.word_counts.clone();
        let raw_centers = [(0.0f32, 0.0f32); 26];
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("cal_undo.json");

        // 触发容量淘汰并记录撤销快照，未落盘时不创建文件，撤回后完整恢复所有被挤出的旧词。
        let mut undo = GlideCalibrationUndo::default();
        cal.observe_confirmed_word_tracked("xin'ci", &mut undo);
        assert!(cal.observe_alignment_for_posture_tracked(
            &[(0, 0.45, -0.45), (1, 0.45, -0.45)],
            &raw_centers,
            GlidePosture::Portrait,
            &mut undo,
        ));
        assert!(!undo.evicted_words.is_empty());
        cal.undo_confirmed_batch(undo, &path);
        assert_eq!(cal.word_counts, before);
        assert_eq!(cal.total_observations(), 0);
        assert!(!path.exists(), "未触发落盘的撤回不得写磁盘文件");

        // 极端偏置样本必须受 MAX_EFFECTIVE_OFFSET (0.35) 硬封顶保护，且四握姿互相隔离。
        for posture in [
            GlidePosture::Portrait,
            GlidePosture::Landscape,
            GlidePosture::OneHandedLeft,
            GlidePosture::OneHandedRight,
        ] {
            for _ in 0..16 {
                assert!(cal.observe_alignment_for_posture(
                    &[(0, 0.50, -0.50), (1, 0.50, -0.50)],
                    &raw_centers,
                    posture,
                ));
            }
            let (ox, oy) = cal.effective_offset_for_posture(0, posture);
            assert!(
                ox.abs() <= MAX_EFFECTIVE_OFFSET + 1e-6 && oy.abs() <= MAX_EFFECTIVE_OFFSET + 1e-6,
                "posture={posture:?} 偏移超限: ({ox}, {oy})"
            );
        }

        cal.save(&path);
        assert!(path.exists());
        cal.reset(Some(&path));
        assert!(!path.exists());
        assert_eq!(cal.total_observations(), 0);
        for posture in [
            GlidePosture::Portrait,
            GlidePosture::Landscape,
            GlidePosture::OneHandedLeft,
            GlidePosture::OneHandedRight,
        ] {
            assert_eq!(cal.effective_offset_for_posture(0, posture), (0.0, 0.0));
            assert_eq!(cal.adaptive_lm_scale_for_posture(posture), 1.0);
        }
    }
}
