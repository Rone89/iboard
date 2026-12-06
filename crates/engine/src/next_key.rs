//! 26 键全拼真实下一键概率分布（供移动端动态热区 `DynamicKeyHitbox` 融合引擎后验）。
//!
//! 零磁盘 I/O、零额外查库，直接消费已经过词频、个人习惯与神经重排的 `candidate_codes`：
//! - **组字态**：统计所有读音严格延伸当前输入前缀的候选下一字母，按排位衰减加权；
//! - **上屏联想态**：统计联想候选首字拼音的起音字母，在下一词第一击前温和提示高频起音键；
//! - 输出归一化至 `0..=255` 的 `[u8; 26]`（`a..=z`），无信号时返回 `None`（JSON 省略）。

/// 参与下一键概率聚合的最多候选条数（已按综合排序降序排列）。
const MAX_CANDIDATES: usize = 32;

/// 计算 26 键全拼当前状态下的 26 字母下一键相对权重（`a..=z`，峰值归一到 `255`）。
pub fn quanpin_next_key_weights(
    editing_text: &str,
    prediction: bool,
    candidate_codes: &[String],
) -> Option<[u8; 26]> {
    if candidate_codes.is_empty() {
        return None;
    }
    let mut scores = [0.0f32; 26];

    if prediction && editing_text.is_empty() {
        // 上屏联想态：取各联想候选首字拼音的首字母，按排位衰减累加。
        for (rank, code) in candidate_codes.iter().take(MAX_CANDIDATES).enumerate() {
            let Some(first) = code
                .bytes()
                .find(|&b| b.is_ascii_alphabetic())
                .map(|b| b.to_ascii_lowercase())
            else {
                continue;
            };
            let idx = usize::from(first - b'a');
            let rank_weight = 1.0 / (1.0 + 0.35 * rank as f32);
            scores[idx] += rank_weight;
        }
    } else if !prediction && !editing_text.is_empty() {
        // 组字态：扁平化当前已输入小写字母，匹配严格延伸该前缀的候选读音下一字母。
        let raw_bytes: Vec<u8> = editing_text
            .bytes()
            .filter(|b| b.is_ascii_alphabetic())
            .map(|b| b.to_ascii_lowercase())
            .collect();
        if raw_bytes.is_empty() {
            return None;
        }
        let raw_len = raw_bytes.len();
        let mut flat = Vec::with_capacity(raw_len + 8);
        for (rank, code) in candidate_codes.iter().take(MAX_CANDIDATES).enumerate() {
            flat.clear();
            for b in code.bytes() {
                if b.is_ascii_alphabetic() {
                    flat.push(b.to_ascii_lowercase());
                }
            }
            if flat.len() <= raw_len || !flat.starts_with(&raw_bytes) {
                continue;
            }
            let next_byte = flat[raw_len];
            if !next_byte.is_ascii_lowercase() {
                continue;
            }
            let idx = usize::from(next_byte - b'a');
            let top_boost = if rank < 3 { 1.35 } else { 1.0 };
            let rank_weight = top_boost / (1.0 + 0.30 * rank as f32);
            scores[idx] += rank_weight;
        }
    } else {
        return None;
    }

    let max_score = scores.iter().copied().fold(0.0f32, f32::max);
    if max_score <= 1e-6 || !max_score.is_finite() {
        return None;
    }
    let mut quantized = [0u8; 26];
    for (slot, &score) in quantized.iter_mut().zip(&scores) {
        if score > 0.0 {
            *slot = ((score / max_score) * 255.0).round().clamp(1.0, 255.0) as u8;
        }
    }
    Some(quantized)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn mid_composition_weights_favor_top_ranked_continuations() {
        let codes: Vec<String> = vec![
            "ni'hao".into(),
            "ni'hao'ma".into(),
            "ni'hai".into(),
            "ni'han".into(),
        ];
        let weights = quanpin_next_key_weights("niha", false, &codes).unwrap();
        let o = weights[usize::from(b'o' - b'a')];
        let i = weights[usize::from(b'i' - b'a')];
        let n = weights[usize::from(b'n' - b'a')];
        assert_eq!(o, 255);
        assert!(o > i && i > n && n > 0);
        assert_eq!(weights[usize::from(b'z' - b'a')], 0);
    }

    #[test]
    fn prediction_mode_weights_extract_initial_letters() {
        let codes: Vec<String> = vec!["tian'qi".into(), "wan'shang".into(), "tian".into()];
        let weights = quanpin_next_key_weights("", true, &codes).unwrap();
        let t = weights[usize::from(b't' - b'a')];
        let w = weights[usize::from(b'w' - b'a')];
        assert_eq!(t, 255);
        assert!(w > 0 && t > w);
    }

    #[test]
    fn returns_none_when_no_candidate_extends_input() {
        let codes: Vec<String> = vec!["ni'hao".into()];
        assert!(quanpin_next_key_weights("nihao", false, &codes).is_none());
        assert!(quanpin_next_key_weights("", false, &codes).is_none());
    }
}
