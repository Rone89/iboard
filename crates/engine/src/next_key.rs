//! 26 键与九键全拼真实下一键概率分布（供移动端动态热区 `DynamicKeyHitbox` 融合引擎后验）。
//!
//! 零磁盘 I/O、零额外查库，直接消费已经过词频、个人习惯与神经重排的候选读音：
//! - **组字态**：统计所有读音严格延伸当前输入前缀的候选下一字母/下一数字键，按排位衰减加权；
//! - **上屏联想态**：统计联想候选首字拼音的起音字母/起音数字键，在下一词第一击前温和提示高频起音键；
//! - 输出归一化至 `0..=255` 的 `[u8; 26]`（`a..=z`，九键按 2–9 映射展开到各键所属字母槽位），无信号时返回 `None`（JSON 省略）。

/// 参与下一键概率聚合的最多候选条数（已按综合排序降序排列）。
const MAX_CANDIDATES: usize = 32;

/// 九键 `2..=9`（下标 `0..8`）对应的全部小写字母，供 8 桶权重展开回 `[u8; 26]` 协议槽位。
const NINE_KEY_DIGIT_LETTERS: [&[u8]; 8] = [
    b"abc", b"def", b"ghi", b"jkl", b"mno", b"pqrs", b"tuv", b"wxyz",
];

/// 把 ASCII 字母（大小写不敏感）或数字 `'2'..='9'` 折叠为九键数字字节 `'2'..='9'`。
#[inline]
pub fn letter_to_nine_key_digit(byte: u8) -> Option<u8> {
    if (b'2'..=b'9').contains(&byte) {
        return Some(byte);
    }
    match byte.to_ascii_lowercase() {
        b'a'..=b'c' => Some(b'2'),
        b'd'..=b'f' => Some(b'3'),
        b'g'..=b'i' => Some(b'4'),
        b'j'..=b'l' => Some(b'5'),
        b'm'..=b'o' => Some(b'6'),
        b'p'..=b's' => Some(b'7'),
        b't'..=b'v' => Some(b'8'),
        b'w'..=b'z' => Some(b'9'),
        _ => None,
    }
}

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

/// 计算九键全拼当前状态下的下一数字键（`2..=9`）相对权重，并展开到 `[u8; 26]` 协议槽位（同一键所含字母共享相同权重，峰值归一到 `255`）。
///
/// - **上屏联想态**（`prediction && editing_text.is_empty()`）：消费 `candidate_codes`（联想候选首字拼音），折叠首字母到 `2..=9`。
/// - **组字态**（`!prediction && !editing_text.is_empty()`）：消费九键候选完整规范拼音（`canonical_pinyin`），
///   把每条候选读音折叠为 `2..=9` 数字串，仅统计严格延伸已输入数字串的下一数字键（自动跳过长度不足及简拼错位行）。
pub fn nine_key_next_key_weights(
    editing_text: &str,
    prediction: bool,
    candidate_codes: &[String],
) -> Option<[u8; 26]> {
    if candidate_codes.is_empty() {
        return None;
    }
    let mut digit_scores = [0.0f32; 8];

    if prediction && editing_text.is_empty() {
        for (rank, code) in candidate_codes.iter().take(MAX_CANDIDATES).enumerate() {
            let Some(digit) = code.bytes().find_map(letter_to_nine_key_digit) else {
                continue;
            };
            let idx = usize::from(digit - b'2');
            let rank_weight = 1.0 / (1.0 + 0.35 * rank as f32);
            digit_scores[idx] += rank_weight;
        }
    } else if !prediction && !editing_text.is_empty() {
        let raw_digits: Vec<u8> = editing_text
            .bytes()
            .filter(|b| (b'2'..=b'9').contains(b))
            .collect();
        if raw_digits.is_empty() {
            return None;
        }
        let raw_len = raw_digits.len();
        let mut flat = Vec::with_capacity(raw_len + 8);
        for (rank, code) in candidate_codes.iter().take(MAX_CANDIDATES).enumerate() {
            flat.clear();
            for b in code.bytes() {
                if let Some(digit) = letter_to_nine_key_digit(b) {
                    flat.push(digit);
                }
            }
            if flat.len() <= raw_len || !flat.starts_with(&raw_digits) {
                continue;
            }
            let next_digit = flat[raw_len];
            let idx = usize::from(next_digit - b'2');
            let top_boost = if rank < 3 { 1.35 } else { 1.0 };
            let rank_weight = top_boost / (1.0 + 0.30 * rank as f32);
            digit_scores[idx] += rank_weight;
        }
    } else {
        return None;
    }

    let max_score = digit_scores.iter().copied().fold(0.0f32, f32::max);
    if max_score <= 1e-6 || !max_score.is_finite() {
        return None;
    }
    let mut quantized = [0u8; 26];
    for (digit_idx, &score) in digit_scores.iter().enumerate() {
        if score > 0.0 {
            let q = ((score / max_score) * 255.0).round().clamp(1.0, 255.0) as u8;
            for &ch in NINE_KEY_DIGIT_LETTERS[digit_idx] {
                quantized[usize::from(ch - b'a')] = q;
            }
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

    #[test]
    fn nine_key_mid_composition_expands_digit_weights_uniformly_and_skips_jianpin() {
        // 644 -> ni'h / mi'g / ...；"na'ge"(6243) 不以 644 开头，必须被跳过。
        let codes: Vec<String> = vec![
            "ni'hao".into(), // 64426 -> next '2'
            "ni'hao'ma".into(), // 6442662 -> next '2'
            "ni'hui".into(), // 64484 -> next '8'
            "ni'he".into(),  // 6443 -> next '3'
            "na'ge".into(),  // 6243 -> prefix mismatch
        ];
        let weights = nine_key_next_key_weights("644", false, &codes).unwrap();
        // 数字 2 (a/b/c) 应为最高分 255，且键内三字母完全一致。
        assert_eq!(weights[usize::from(b'a' - b'a')], 255);
        assert_eq!(weights[usize::from(b'b' - b'a')], 255);
        assert_eq!(weights[usize::from(b'c' - b'a')], 255);
        // 数字 8 (t/u/v) 高于数字 3 (d/e/f)，数字 9 (w/x/y/z) 无信号为 0。
        let d8 = weights[usize::from(b't' - b'a')];
        let d3 = weights[usize::from(b'd' - b'a')];
        assert!(d8 > d3 && d3 > 0);
        assert_eq!(weights[usize::from(b'u' - b'a')], d8);
        assert_eq!(weights[usize::from(b'v' - b'a')], d8);
        assert_eq!(weights[usize::from(b'w' - b'a')], 0);
        assert_eq!(weights[usize::from(b'z' - b'a')], 0);
    }

    #[test]
    fn nine_key_prediction_mode_extracts_initial_digits() {
        let codes: Vec<String> = vec!["men".into(), "xi'huan".into(), "ming'tian".into()];
        let weights = nine_key_next_key_weights("", true, &codes).unwrap();
        // m->6 (rank 0 + rank 2), x->9 (rank 1)
        let d6 = weights[usize::from(b'm' - b'a')];
        let d9 = weights[usize::from(b'w' - b'a')];
        assert_eq!(d6, 255);
        assert_eq!(weights[usize::from(b'n' - b'a')], 255);
        assert_eq!(weights[usize::from(b'o' - b'a')], 255);
        assert!(d9 > 0 && d6 > d9);
        assert_eq!(weights[usize::from(b'x' - b'a')], d9);
    }

    #[test]
    fn nine_key_returns_none_without_extending_candidates() {
        let codes: Vec<String> = vec!["ni'hao".into()];
        assert!(nine_key_next_key_weights("64426", false, &codes).is_none());
        assert!(nine_key_next_key_weights("", false, &codes).is_none());
        assert!(nine_key_next_key_weights("1", false, &codes).is_none());
    }
}
