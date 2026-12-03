//! 单手拇指滑行落点偏移的轻量级在线自适应校准。
//!
//! 记录用户确认上屏词对应的真实触点残差（单位：归一化键宽/键高），通过带收缩与硬上限保护的指数滑动平均（EWMA）
//! 温和修正各字母键的虚拟解码中心，既能适应单手握持时的系统性偏右/偏下漂移，又避免偶发切弯或单次误滑污染键位。

use std::collections::HashMap;
use std::path::Path;

use serde::{Deserialize, Serialize};

use super::GlideKeyboard;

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

/// 单一姿态（竖屏或横屏）下的 26 键拇指落点偏移状态。
#[derive(Debug, Clone, Serialize, Deserialize)]
struct OrientationCalibration {
    #[serde(default = "default_offsets")]
    key_offsets: [(f32, f32); 26],
    #[serde(default = "default_counts")]
    key_counts: [u16; 26],
    #[serde(default)]
    global_offset: (f32, f32),
    #[serde(default)]
    total_observations: u32,
}

impl Default for OrientationCalibration {
    fn default() -> Self {
        Self {
            key_offsets: default_offsets(),
            key_counts: default_counts(),
            global_offset: (0.0, 0.0),
            total_observations: 0,
        }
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
            } else {
                self.key_offsets[idx].0 =
                    self.key_offsets[idx].0 * (1.0 - KEY_ALPHA) + cdx * KEY_ALPHA;
                self.key_offsets[idx].1 =
                    self.key_offsets[idx].1 * (1.0 - KEY_ALPHA) + cdy * KEY_ALPHA;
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
    }
}

/// 26 键拇指落点偏移与个人滑行词频状态（按竖屏/横屏独立分桶、归一化键宽/键高存储，向后兼容旧版单桶 JSON）。
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct GlideKeyCalibrator {
    #[serde(default = "default_offsets")]
    key_offsets: [(f32, f32); 26],
    #[serde(default = "default_counts")]
    key_counts: [u16; 26],
    #[serde(default)]
    global_offset: (f32, f32),
    #[serde(default)]
    total_observations: u32,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    landscape: Option<Box<OrientationCalibration>>,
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
            global_offset: (0.0, 0.0),
            total_observations: 0,
            landscape: None,
            word_counts: HashMap::new(),
            dirty_updates: 0,
        }
    }
}

impl GlideKeyCalibrator {
    /// 已确认的有效滑行校准样本总数（含竖屏与横屏）。
    #[cfg(test)]
    pub fn total_observations(&self) -> u32 {
        self.total_observations
            + self
                .landscape
                .as_deref()
                .map_or(0, |l| l.total_observations)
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

    /// 按竖屏/横屏姿态计算第 `letter_idx` 个字母键此刻应施加的有效偏移（归一化键宽/键高单位）。
    pub fn effective_offset_for(&self, letter_idx: usize, landscape: bool) -> (f32, f32) {
        if landscape {
            return self
                .landscape
                .as_deref()
                .map_or((0.0, 0.0), |l| l.effective_offset(letter_idx));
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
        let obs = if landscape {
            self.landscape
                .as_deref()
                .map_or(0, |l| l.total_observations)
        } else {
            self.total_observations
        };
        if obs < MIN_TOTAL_OBSERVATIONS {
            return None;
        }
        let mut offsets = [(0.0f32, 0.0f32); 26];
        let mut any_nonzero = false;
        for (idx, slot) in offsets.iter_mut().enumerate() {
            let (ox, oy) = self.effective_offset_for(idx, landscape);
            if ox.abs() > 1e-4 || oy.abs() > 1e-4 {
                any_nonzero = true;
            }
            *slot = (ox, oy);
        }
        any_nonzero.then_some(offsets)
    }

    /// 返回叠加了当前姿态（竖屏或横屏）学习偏移后的虚拟键盘坐标，供 `GlideMatcher` / `ShuangpinGlideMatcher` 解码使用。
    pub fn apply(&self, keyboard: &GlideKeyboard) -> GlideKeyboard {
        let obs = if keyboard.landscape {
            self.landscape
                .as_deref()
                .map_or(0, |l| l.total_observations)
        } else {
            self.total_observations
        };
        if obs < MIN_TOTAL_OBSERVATIONS || !keyboard.is_valid() {
            return keyboard.clone();
        }
        let mut calibrated = keyboard.clone();
        for (idx, center) in calibrated.centers.iter_mut().enumerate() {
            let (ox, oy) = self.effective_offset_for(idx, keyboard.landscape);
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
        self.observe_alignment_for(aligned, raw_centers, false)
    }

    /// 用一次已确认上屏词的对齐结果按竖屏/横屏分桶更新偏移模型。
    pub fn observe_alignment_for(
        &mut self,
        aligned: &[(usize, f32, f32)],
        raw_centers: &[(f32, f32); 26],
        landscape: bool,
    ) -> bool {
        if landscape {
            let bucket = self
                .landscape
                .get_or_insert_with(|| Box::new(OrientationCalibration::default()));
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
            } else {
                self.key_offsets[idx].0 =
                    self.key_offsets[idx].0 * (1.0 - KEY_ALPHA) + cdx * KEY_ALPHA;
                self.key_offsets[idx].1 =
                    self.key_offsets[idx].1 * (1.0 - KEY_ALPHA) + cdy * KEY_ALPHA;
            }
            self.key_counts[idx] = count.saturating_add(1);
        }
        self.total_observations = self.total_observations.saturating_add(1);
        self.dirty_updates = self.dirty_updates.saturating_add(1);
        true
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

    /// 淘汰词频最低的旧条目，使个人滑行词频表长期稳定在上限以内。
    fn prune_word_counts(&mut self) {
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
        for (key, _) in pairs.into_iter().take(drop_count) {
            self.word_counts.remove(&key);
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
        if let Some(landscape) = self.landscape.as_mut() {
            landscape.sanitize();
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
