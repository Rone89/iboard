//! Gboard 研究原型（`Path.swift` / `Decoder.swift`）同公式的纯拼音路径锚点 DP 几何评分器。
//!
//! 仅对已有的有界拼音读音候选做几何打分与重排，不遍历全量词库、不改动现有内置默认排序。

use std::f64::consts::PI;

use super::{GlideKeyboard, GlidePoint};

/// 轨迹提取与单调对齐 DP 的默认权重（对齐 Gboard `PathBuilder` / `DecodeWeights`）。
#[derive(Debug, Clone, Copy)]
pub struct AnchorDpWeights {
    pub rdp_tolerance: f64,
    pub sample_step: f64,
    pub pass_through_weight: f64,
    pub angle_deg: f64,
    pub sigma: f64,
    pub skip_key: f64,
    pub stay_pen: f64,
    pub start_w: f64,
    pub end_w: f64,
}

impl Default for AnchorDpWeights {
    fn default() -> Self {
        Self {
            rdp_tolerance: 0.22,
            sample_step: 0.30,
            pass_through_weight: 0.65,
            angle_deg: 35.0,
            sigma: 0.55,
            skip_key: 0.08,
            stay_pen: 0.12,
            start_w: 0.9,
            end_w: 0.9,
        }
    }
}

/// 经锚点提取与分段重采样后的归一化滑行路径，可在同一笔的多个候选读音间复用。
#[derive(Debug, Clone)]
pub struct AnchorPath {
    pub key_width: f64,
    #[allow(dead_code)]
    pub anchor_points: Vec<(f64, f64)>,
    pub samples: Vec<(f64, f64)>,
    pub weights: Vec<f64>,
    pub arc: Vec<f64>,
    pub total_arc: f64,
}

/// 去除分词符 `'`、转小写并折叠相邻重复字母（与 Gboard 词典目标键规整一致）。
pub fn collapse_adjacent_letters(reading: &str) -> String {
    let mut out = String::with_capacity(reading.len());
    for byte in reading.bytes() {
        if byte == b'\'' {
            continue;
        }
        let lower = byte.to_ascii_lowercase();
        if !lower.is_ascii_lowercase() {
            continue;
        }
        if out.bytes().last() != Some(lower) {
            out.push(char::from(lower));
        }
    }
    out
}

fn collapse_polyline(points: &[GlidePoint], eps: f64) -> (Vec<(f64, f64)>, Vec<usize>) {
    let mut verts: Vec<(f64, f64)> = Vec::new();
    let mut dwell: Vec<usize> = Vec::new();
    for p in points {
        let x = f64::from(p.x);
        let y = f64::from(p.y);
        if !x.is_finite() || !y.is_finite() {
            continue;
        }
        if let Some(&(lx, ly)) = verts.last() {
            if (x - lx).abs() <= eps && (y - ly).abs() <= eps {
                if let Some(last_dwell) = dwell.last_mut() {
                    *last_dwell += 1;
                }
                continue;
            }
        }
        verts.push((x, y));
        dwell.push(1);
    }
    (verts, dwell)
}

fn rdp_collect(
    verts: &[(f64, f64)],
    a: usize,
    b: usize,
    tolerance: f64,
    keep: &mut [bool],
) {
    if b <= a + 1 {
        return;
    }
    let (ax, ay) = verts[a];
    let (bx, by) = verts[b];
    let dx = bx - ax;
    let dy = by - ay;
    let norm = dx.hypot(dy);
    let mut max_d = -1.0f64;
    let mut idx = None;
    for (i, &(px, py)) in verts.iter().enumerate().take(b).skip(a + 1) {
        let d = if norm < 1e-9 {
            (px - ax).hypot(py - ay)
        } else {
            (dy * px - dx * py + bx * ay - by * ax).abs() / norm
        };
        if d > max_d {
            max_d = d;
            idx = Some(i);
        }
    }
    if max_d > tolerance {
        if let Some(split) = idx {
            keep[split] = true;
            rdp_collect(verts, a, split, tolerance, keep);
            rdp_collect(verts, split, b, tolerance, keep);
        }
    }
}

fn detect_anchors(
    verts: &[(f64, f64)],
    dwell: &[usize],
    rdp_tolerance: f64,
    angle_deg: f64,
) -> Vec<usize> {
    let n = verts.len();
    if n <= 1 {
        return if n == 1 { vec![0] } else { Vec::new() };
    }
    let mut keep = vec![false; n];
    keep[0] = true;
    keep[n - 1] = true;
    for (i, &count) in dwell.iter().enumerate() {
        if count >= 2 {
            keep[i] = true;
        }
    }
    let cos_threshold = (angle_deg * PI / 180.0).cos();
    if n > 2 {
        for i in 1..(n - 1) {
            let (ax, ay) = verts[i - 1];
            let (bx, by) = verts[i];
            let (cx, cy) = verts[i + 1];
            let v1x = bx - ax;
            let v1y = by - ay;
            let v2x = cx - bx;
            let v2y = cy - by;
            let n1 = v1x.hypot(v1y);
            let n2 = v2x.hypot(v2y);
            if n1 < 1e-9 || n2 < 1e-9 {
                continue;
            }
            let cos_angle = (v1x * v2x + v1y * v2y) / (n1 * n2);
            if cos_angle < cos_threshold {
                keep[i] = true;
            }
        }
    }
    let initial: Vec<usize> = keep
        .iter()
        .enumerate()
        .filter_map(|(i, &k)| k.then_some(i))
        .collect();
    for pair in initial.windows(2) {
        rdp_collect(verts, pair[0], pair[1], rdp_tolerance, &mut keep);
    }
    keep.iter()
        .enumerate()
        .filter_map(|(i, &k)| k.then_some(i))
        .collect()
}

fn resample_segment(x0: f64, y0: f64, x1: f64, y1: f64, step: f64) -> Vec<(f64, f64)> {
    let seg = (x1 - x0).hypot(y1 - y0);
    if seg <= 1e-9 {
        return vec![(x1, y1)];
    }
    let n = (seg / step.max(1e-6)).ceil().max(1.0) as usize;
    let mut out = Vec::with_capacity(n);
    for k in 1..=n {
        let f = k as f64 / n as f64;
        out.push((x0 + (x1 - x0) * f, y0 + (y1 - y0) * f));
    }
    out
}

impl AnchorPath {
    /// 从键盘布局与原始轨迹点构造归一化锚点路径；`key_width` 非正或非有限时返回 `None`。
    pub fn build(points: &[GlidePoint], key_width: f64, weights: AnchorDpWeights) -> Option<Self> {
        if !key_width.is_finite() || key_width <= 0.0 {
            return None;
        }
        let (verts, dwell) = collapse_polyline(points, 1e-6);
        if verts.is_empty() {
            return Some(Self {
                key_width,
                anchor_points: Vec::new(),
                samples: Vec::new(),
                weights: Vec::new(),
                arc: vec![0.0],
                total_arc: 0.0,
            });
        }
        if verts.len() == 1 {
            let v = verts[0];
            return Some(Self {
                key_width,
                anchor_points: vec![v],
                samples: vec![v],
                weights: vec![1.0],
                arc: vec![0.0],
                total_arc: 0.0,
            });
        }
        let anchors = detect_anchors(&verts, &dwell, weights.rdp_tolerance * key_width, weights.angle_deg);
        let mut anchor_points = Vec::with_capacity(anchors.len());
        let mut samples = Vec::new();
        let mut sample_weights = Vec::new();
        for (ai, &vi) in anchors.iter().enumerate() {
            let a = verts[vi];
            anchor_points.push(a);
            if ai == 0 {
                samples.push(a);
                sample_weights.push(1.0);
                continue;
            }
            let p = verts[anchors[ai - 1]];
            let seg = resample_segment(p.0, p.1, a.0, a.1, weights.sample_step * key_width);
            let seg_len = seg.len();
            for (k, pt) in seg.into_iter().enumerate() {
                samples.push(pt);
                sample_weights.push(if k + 1 == seg_len {
                    1.0
                } else {
                    weights.pass_through_weight
                });
            }
        }
        let mut arc = Vec::with_capacity(samples.len());
        arc.push(0.0);
        for pair in samples.windows(2) {
            let step = (pair[1].0 - pair[0].0).hypot(pair[1].1 - pair[0].1) / key_width;
            let last = *arc.last().unwrap_or(&0.0);
            arc.push(last + step);
        }
        let total_arc = *arc.last().unwrap_or(&0.0);
        Some(Self {
            key_width,
            anchor_points,
            samples,
            weights: sample_weights,
            arc,
            total_arc,
        })
    }

    pub fn from_keyboard(
        keyboard: &GlideKeyboard,
        points: &[GlidePoint],
        weights: AnchorDpWeights,
    ) -> Option<Self> {
        Self::build(points, f64::from(keyboard.key_width), weights)
    }
}

/// 按单个轨迹缓存 26 个字母的 Gaussian 发射权重，避免在多个候选读音上重复计算 `exp`。
pub struct AnchorDpScorer {
    path: AnchorPath,
    weights: AnchorDpWeights,
    centers: [(f64, f64); 26],
    emissions: [Option<Vec<f64>>; 26],
    inv_two_sigma_sq: f64,
}

impl AnchorDpScorer {
    pub fn new(
        keyboard: &GlideKeyboard,
        points: &[GlidePoint],
        weights: AnchorDpWeights,
    ) -> Option<Self> {
        let path = AnchorPath::from_keyboard(keyboard, points, weights)?;
        let sigma_px = weights.sigma * path.key_width;
        if !sigma_px.is_finite() || sigma_px <= 0.0 {
            return None;
        }
        let centers = keyboard.centers.map(|(x, y)| (f64::from(x), f64::from(y)));
        Some(Self {
            path,
            weights,
            centers,
            emissions: std::array::from_fn(|_| None),
            inv_two_sigma_sq: 1.0 / (2.0 * sigma_px * sigma_px),
        })
    }

    #[cfg(test)]
    pub fn path(&self) -> &AnchorPath {
        &self.path
    }

    fn emission(&mut self, letter_idx: usize) -> &[f64] {
        if self.emissions[letter_idx].is_none() {
            let (cx, cy) = self.centers[letter_idx];
            let inv = self.inv_two_sigma_sq;
            let row: Vec<f64> = self
                .path
                .samples
                .iter()
                .zip(self.path.weights.iter())
                .map(|(&(sx, sy), &w)| {
                    let dx = sx - cx;
                    let dy = sy - cy;
                    w * (-(dx * dx + dy * dy) * inv).exp()
                })
                .collect();
            self.emissions[letter_idx] = Some(row);
        }
        self.emissions[letter_idx].as_deref().unwrap()
    }

    /// 对任意拼音读音计算 `[0.0, 1.0]` 归一化几何匹配分（自动去除 `'` 并折叠相邻同键字母）。
    pub fn score_reading(&mut self, reading: &str) -> f64 {
        let collapsed = collapse_adjacent_letters(reading);
        self.score_collapsed(&collapsed)
    }

    /// 对已去重折叠的小写字母串执行单调对齐 DP 评分。
    pub fn score_collapsed(&mut self, collapsed: &str) -> f64 {
        let m = self.path.samples.len();
        let l = collapsed.len();
        if l == 0 || m == 0 || self.path.total_arc < 1e-9 {
            return 0.0;
        }
        let bytes = collapsed.as_bytes();
        let mut prev = vec![0.0f64; m];
        let mut cur = vec![0.0f64; m];
        let w = self.weights;
        let first_idx = usize::from(bytes[0] - b'a');
        self.emission(first_idx);
        {
            let em0 = self.emissions[first_idx].as_deref().unwrap();
            for j in 0..m {
                prev[j] = em0[j] - w.start_w * self.path.arc[j];
            }
        }
        for &b in bytes.iter().skip(1) {
            let idx = usize::from(b - b'a');
            self.emission(idx);
            let em = self.emissions[idx].as_deref().unwrap();
            let mut best_before = -1e18f64;
            for j in 0..m {
                let mut trans = prev[j] - w.stay_pen;
                if j > 0 && best_before > -1e17 {
                    let cand = best_before - w.skip_key * self.path.arc[j];
                    if cand > trans {
                        trans = cand;
                    }
                }
                cur[j] = trans + em[j];
                let val = prev[j] + w.skip_key * self.path.arc[j];
                if val > best_before {
                    best_before = val;
                }
            }
            std::mem::swap(&mut prev, &mut cur);
        }
        let mut best = -1e18f64;
        for (j, &score) in prev.iter().enumerate() {
            let val = score - w.end_w * (self.path.total_arc - self.path.arc[j]);
            if val > best {
                best = val;
            }
        }
        (best / (l.max(1) as f64)).clamp(0.0, 1.0)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::GlidePosture;

    fn qwerty_kb() -> GlideKeyboard {
        let rows: [(&str, f32); 3] = [("qwertyuiop", 0.0), ("asdfghjkl", 0.5), ("zxcvbnm", 1.5)];
        let mut centers = [(0.0f32, 0.0f32); 26];
        for (r, (letters, indent)) in rows.iter().enumerate() {
            for (c, b) in letters.bytes().enumerate() {
                centers[usize::from(b - b'a')] = (
                    (c as f32 + indent + 0.5) * 32.0,
                    (r as f32 + 0.5) * 52.5,
                );
            }
        }
        GlideKeyboard {
            centers,
            key_width: 32.0,
            key_height: 52.5,
            semicolon: None,
            landscape: false,
            posture: GlidePosture::Portrait,
        }
    }

    fn trace(kb: &GlideKeyboard, word: &str, interp_per_seg: usize) -> Vec<GlidePoint> {
        let raw: Vec<(f32, f32)> = word
            .bytes()
            .map(|b| kb.centers[usize::from(b - b'a')])
            .collect();
        let mut pts = Vec::new();
        let mut t = 0u32;
        for (i, pair) in raw.windows(2).enumerate() {
            if i == 0 {
                pts.push(GlidePoint { x: pair[0].0, y: pair[0].1, time_ms: Some(t) });
                t += 30;
            }
            for k in 1..=interp_per_seg {
                let f = k as f32 / (interp_per_seg + 1) as f32;
                pts.push(GlidePoint {
                    x: pair[0].0 + (pair[1].0 - pair[0].0) * f,
                    y: pair[0].1 + (pair[1].1 - pair[0].1) * f,
                    time_ms: Some(t),
                });
                t += 10;
            }
            pts.push(GlidePoint { x: pair[1].0, y: pair[1].1, time_ms: Some(t) });
            t += 30;
        }
        pts
    }

    #[test]
    fn collapses_apostrophe_and_adjacent_duplicates() {
        assert_eq!(collapse_adjacent_letters("dian'nao"), "dianao");
        assert_eq!(collapse_adjacent_letters("zhong'guo"), "zhonguo");
        assert_eq!(collapse_adjacent_letters("PIN-YIN"), "pinyin");
    }

    #[test]
    fn scores_match_swift_reference_and_resist_interpolation() {
        let kb = qwerty_kb();
        for &(target, expected, distractors) in &[
            ("nihao", 0.708_488_711_716_249_5_f64, &["nhao", "zhongguo", "beijing"][..]),
            ("zhongguo", 0.797_356_560_905_763_8_f64, &["gongzuo", "pingguo", "beijing"][..]),
            ("tianqi", 0.597_261_804_285_535_1_f64, &["ta", "tianti", "qiantian"][..]),
            ("xianzai", 0.632_930_401_056_343_5_f64, &["shijian", "zaijian", "xihuan"][..]),
        ] {
            let pts0 = trace(&kb, target, 0);
            let pts2 = trace(&kb, target, 2);
            let mut s0 = AnchorDpScorer::new(&kb, &pts0, AnchorDpWeights::default()).unwrap();
            let mut s2 = AnchorDpScorer::new(&kb, &pts2, AnchorDpWeights::default()).unwrap();
            let g0 = s0.score_reading(target);
            let g2 = s2.score_reading(target);
            assert!(
                (g0 - expected).abs() < 1e-12,
                "{target}: swift={expected} rust={g0}"
            );
            assert!(
                (g0 - g2).abs() < 1e-6,
                "{target}: interpolation drift g0={g0} g2={g2}"
            );
            for &wrong in distractors {
                let w = s0.score_reading(wrong);
                assert!(g0 > w, "{target} ({g0}) should beat {wrong} ({w})");
            }
        }
    }

    #[test]
    fn handles_degenerate_inputs_without_panicking() {
        let kb = qwerty_kb();
        let single = [GlidePoint { x: 100.0, y: 100.0, time_ms: Some(0) }];
        let mut scorer = AnchorDpScorer::new(&kb, &single, AnchorDpWeights::default()).unwrap();
        assert_eq!(scorer.score_reading("nihao"), 0.0);
        assert_eq!(scorer.score_reading(""), 0.0);
        assert!(AnchorDpScorer::new(&kb, &[], AnchorDpWeights::default()).is_some());
        let mut bad_kb = kb;
        bad_kb.key_width = 0.0;
        assert!(AnchorDpScorer::new(&bad_kb, &single, AnchorDpWeights::default()).is_none());
    }
}
