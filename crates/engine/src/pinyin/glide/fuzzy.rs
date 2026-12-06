//! 26 键全拼滑行的模糊音扩展与候选完整匹配判定。
//!
//! 当用户在设置中开启平翘舌（`z/zh`、`c/ch`、`s/sh`）、鼻边音（`n/l`）、唇齿音（`f/h`、`r/l`）或前后鼻音（`an/ang`、`en/eng`、`in/ing`、`ian/iang`、`uan/uang`）时：
//! - 词典重排阶段把读音的模糊等价键一并查频，按模糊替换音节数施加温和罚分（确保精确滑行始终优先，模糊滑行也能命中高频整词）；
//! - 候选完整覆盖判定放行与滑行拼写音节数相同且逐音节模糊等价的词典行（例如开启 `z/zh` 时 `zongguo` 完整匹配「中国」`zhong'guo`）。

use crate::pinyin::syllables::{canonical_lattice_syllable, is_intact, MAX_SYLLABLE_LENGTH};
use crate::types::{fuzzy_rule, FuzzyPinyinOptions};

/// 词典重排时每个发生模糊替换的音节施加的温和罚分（对数权重域）。
pub(crate) const FUZZY_SYLLABLE_WEIGHT_PENALTY: f32 = 0.75;

/// 列出单个合法全拼音节在给定模糊音开关下的所有合法模糊等价音节（不含自身，去重，输出词库规范拼写）。
pub(crate) fn fuzzy_syllable_variants(syl: &str, options: FuzzyPinyinOptions) -> Vec<String> {
    if options.rules == 0 || syl.is_empty() {
        return Vec::new();
    }
    let syl = canonical_lattice_syllable(syl);
    let mut initial_variants: Vec<String> = vec![syl.to_owned()];
    let push_unique = |list: &mut Vec<String>, candidate: String| {
        if !list.iter().any(|existing| existing == &candidate) {
            list.push(candidate);
        }
    };

    // 1. 声母模糊替换（z/zh、c/ch、s/sh、n/l、f/h、r/l）
    if options.enabled(fuzzy_rule::Z_ZH) {
        if let Some(rest) = syl.strip_prefix("zh") {
            push_unique(&mut initial_variants, format!("z{rest}"));
        } else if let Some(rest) = syl.strip_prefix('z') {
            push_unique(&mut initial_variants, format!("zh{rest}"));
        }
    }
    if options.enabled(fuzzy_rule::C_CH) {
        if let Some(rest) = syl.strip_prefix("ch") {
            push_unique(&mut initial_variants, format!("c{rest}"));
        } else if let Some(rest) = syl.strip_prefix('c') {
            push_unique(&mut initial_variants, format!("ch{rest}"));
        }
    }
    if options.enabled(fuzzy_rule::S_SH) {
        if let Some(rest) = syl.strip_prefix("sh") {
            push_unique(&mut initial_variants, format!("s{rest}"));
        } else if let Some(rest) = syl.strip_prefix('s') {
            push_unique(&mut initial_variants, format!("sh{rest}"));
        }
    }
    if options.enabled(fuzzy_rule::N_L) {
        if let Some(rest) = syl.strip_prefix('n') {
            push_unique(&mut initial_variants, format!("l{rest}"));
        } else if let Some(rest) = syl.strip_prefix('l') {
            push_unique(&mut initial_variants, format!("n{rest}"));
        }
    }
    if options.enabled(fuzzy_rule::F_H) {
        if let Some(rest) = syl.strip_prefix('f') {
            push_unique(&mut initial_variants, format!("h{rest}"));
        } else if let Some(rest) = syl.strip_prefix('h') {
            push_unique(&mut initial_variants, format!("f{rest}"));
        }
    }
    if options.enabled(fuzzy_rule::R_L) {
        if let Some(rest) = syl.strip_prefix('r') {
            push_unique(&mut initial_variants, format!("l{rest}"));
        } else if let Some(rest) = syl.strip_prefix('l') {
            push_unique(&mut initial_variants, format!("r{rest}"));
        }
    }

    // 2. 在声母展开结果上再叠加韵母前后鼻音替换（支持同音节声韵同时模糊，如 `nan <-> lang`）
    let mut all_variants = initial_variants.clone();
    for base in &initial_variants {
        if options.enabled(fuzzy_rule::IAN_IANG) {
            if let Some(stem) = base.strip_suffix("iang") {
                push_unique(&mut all_variants, format!("{stem}ian"));
            } else if let Some(stem) = base.strip_suffix("ian") {
                push_unique(&mut all_variants, format!("{stem}iang"));
            }
        }
        if options.enabled(fuzzy_rule::UAN_UANG) {
            if let Some(stem) = base.strip_suffix("uang") {
                push_unique(&mut all_variants, format!("{stem}uan"));
            } else if let Some(stem) = base.strip_suffix("uan") {
                push_unique(&mut all_variants, format!("{stem}uang"));
            }
        }
        if options.enabled(fuzzy_rule::AN_ANG) {
            if let Some(stem) = base.strip_suffix("ang") {
                if !base.ends_with("iang") && !base.ends_with("uang") {
                    push_unique(&mut all_variants, format!("{stem}an"));
                }
            } else if let Some(stem) = base.strip_suffix("an") {
                if !base.ends_with("ian") && !base.ends_with("uan") {
                    push_unique(&mut all_variants, format!("{stem}ang"));
                }
            }
        }
        if options.enabled(fuzzy_rule::EN_ENG) {
            if let Some(stem) = base.strip_suffix("eng") {
                push_unique(&mut all_variants, format!("{stem}en"));
            } else if let Some(stem) = base.strip_suffix("en") {
                push_unique(&mut all_variants, format!("{stem}eng"));
            }
        }
        if options.enabled(fuzzy_rule::IN_ING) {
            if let Some(stem) = base.strip_suffix("ing") {
                push_unique(&mut all_variants, format!("{stem}in"));
            } else if let Some(stem) = base.strip_suffix("in") {
                push_unique(&mut all_variants, format!("{stem}ing"));
            }
        }
    }

    let mut canonicalized: Vec<String> = Vec::with_capacity(all_variants.len());
    for candidate in all_variants {
        if !is_intact(&candidate) {
            continue;
        }
        let norm = canonical_lattice_syllable(&candidate);
        if norm != syl && !canonicalized.iter().any(|existing| existing == norm) {
            canonicalized.push(norm.to_owned());
        }
    }
    canonicalized
}

/// 生成 `'` 分隔全拼词典键的模糊等价键列表 `(fuzzy_key, fuzzy_syllable_count)`，至多返回 `max_variants` 条（优先单音节变换，再双音节组合，限制组合爆炸）。
pub(crate) fn fuzzy_key_variants(
    key: &str,
    options: FuzzyPinyinOptions,
    max_variants: usize,
) -> Vec<(String, u8)> {
    if options.rules == 0 || max_variants == 0 || key.is_empty() {
        return Vec::new();
    }
    let syls: Vec<&str> = key.split('\'').filter(|s| !s.is_empty()).collect();
    if syls.is_empty() || syls.len() > 6 {
        return Vec::new();
    }
    let per_syl: Vec<Vec<String>> = syls
        .iter()
        .map(|s| fuzzy_syllable_variants(s, options))
        .collect();
    if per_syl.iter().all(Vec::is_empty) {
        return Vec::new();
    }

    let mut out: Vec<(String, u8)> = Vec::with_capacity(max_variants.min(8));
    // 先枚举仅改动 1 个音节的变体
    for i in 0..syls.len() {
        for alt in &per_syl[i] {
            if out.len() >= max_variants {
                return out;
            }
            let mut joined = String::with_capacity(key.len() + 2);
            for (k, &orig) in syls.iter().enumerate() {
                if k > 0 {
                    joined.push('\'');
                }
                if k == i {
                    joined.push_str(alt);
                } else {
                    joined.push_str(orig);
                }
            }
            if !out.iter().any(|(existing, _)| existing == &joined) {
                out.push((joined, 1));
            }
        }
    }
    // 再枚举同时改动 2 个音节的变体（覆盖双音节全模糊词，如 `zong'sen -> zhong'sheng`）
    for i in 0..syls.len() {
        if per_syl[i].is_empty() {
            continue;
        }
        for j in (i + 1)..syls.len() {
            if per_syl[j].is_empty() {
                continue;
            }
            for alt_i in &per_syl[i] {
                for alt_j in &per_syl[j] {
                    if out.len() >= max_variants {
                        return out;
                    }
                    let mut joined = String::with_capacity(key.len() + 4);
                    for (k, &orig) in syls.iter().enumerate() {
                        if k > 0 {
                            joined.push('\'');
                        }
                        if k == i {
                            joined.push_str(alt_i);
                        } else if k == j {
                            joined.push_str(alt_j);
                        } else {
                            joined.push_str(orig);
                        }
                    }
                    if !out.iter().any(|(existing, _)| existing == &joined) {
                        out.push((joined, 2));
                    }
                }
            }
        }
    }
    out
}

/// 判断两个单音节在开启 `options` 时是否精确相等（含 `lue`/`lve` 等 ü 别名规范等价）或互为模糊音。
pub(crate) fn syllables_fuzzy_equivalent(a: &str, b: &str, options: FuzzyPinyinOptions) -> bool {
    let a = canonical_lattice_syllable(a);
    let b = canonical_lattice_syllable(b);
    if a == b {
        return true;
    }
    if options.rules == 0 {
        return false;
    }
    fuzzy_syllable_variants(a, options)
        .iter()
        .any(|variant| variant == b)
}

/// 递归检查无分隔符（或带 `'`）拼写串 `spelling` 是否存在一种合法全拼切分，使其逐音节与 `target_syllables` 模糊等价。
fn spelling_matches_target_syllables(
    spelling: &str,
    target_syllables: &[&str],
    options: FuzzyPinyinOptions,
) -> bool {
    if target_syllables.is_empty() {
        return spelling.is_empty();
    }
    if spelling.is_empty() {
        return false;
    }
    if let Some(rest) = spelling.strip_prefix('\'') {
        return spelling_matches_target_syllables(rest, target_syllables, options);
    }
    // 若当前位置后存在显式 `'`，本音节不能越过 `'`。
    let boundary = spelling.find('\'').unwrap_or(spelling.len());
    let max_len = boundary.min(MAX_SYLLABLE_LENGTH);
    for end in (1..=max_len).rev() {
        let piece = &spelling[..end];
        if is_intact(piece)
            && syllables_fuzzy_equivalent(piece, target_syllables[0], options)
            && spelling_matches_target_syllables(
                &spelling[end..],
                &target_syllables[1..],
                options,
            )
        {
            return true;
        }
    }
    false
}

/// 在开启模糊音时判断词典候选行是否完整覆盖了滑行拼写 `spelling`（不替用户补出未滑过的额外音节）。
pub(crate) fn canonical_matches_spelling_fuzzy(
    canonical_pinyin: &str,
    spelling: &str,
    options: FuzzyPinyinOptions,
) -> bool {
    if options.rules == 0 || canonical_pinyin.is_empty() || spelling.is_empty() {
        return false;
    }
    let targets: Vec<&str> = canonical_pinyin
        .split('\'')
        .filter(|s| !s.is_empty())
        .collect();
    if targets.is_empty() {
        return false;
    }
    spelling_matches_target_syllables(spelling, &targets, options)
}
