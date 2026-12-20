//! 语境感知 OOV 双字神经拼词模块。
//!
//! 解决词库暂未收录现代/专名双字词（如 `si'qing -> 司庆`）时，即使用户滑行路径精确命中或已点选锁定首音节，
//! 仍被迫逐字翻选两次的痛点：
//! 1. **滑行抬手语境 OOV 拼词（`synthesize_contextual_oov_for_glide`）**：仅在非预览、存在有效从句前文且挂载神经 LM 时运行，
//!    用两阶段前缀缓存批打分筛选最多 2 个高置信度双字词，并以严格 PMI 与条件概率护栏防误出词；
//! 2. **锁首音节 OOV 拼词（`synthesize_oov_for_locked_spelling`）**：当用户已锁定首音节且剩余数字恰为单个合法音节时，
//!    把神经流畅度达标的最多 2 个 OOV 双字词插在已有整词之后、单字候选之前，一键点选即自动入个人词库。

use std::collections::{HashMap, HashSet};

use super::glide_lexicon::JointNineKeyCandidate;
use crate::glide_lm::{
    effective_glide_lm_context, fetch_uncond_log_probs, GlideLmBackend, PMI_UNCOND_BETA,
    PMI_UNCOND_FLOOR,
};
use crate::quanpin::dictionary::QuanpinDictionary;
use crate::types::{CandidateSource, SchemeType, SharedString, WordItem};

/// 滑行抬手 OOV 合成最多检查的几何领先双音节读音数。
const MAX_OOV_READINGS: usize = 3;
/// 滑行双音节读音相对领先几何代价的容忍上限。
const OOV_GEOM_GUARD: f32 = 0.55;
/// 每个单音节查取的单字上限。
const CHARS_PER_SYLLABLE: usize = 10;
/// Stage 1 去重首字打分上限。
const MAX_STAGE1_FIRST_CHARS: usize = 16;
/// Stage 2 候选词打分上限（还会与 `backend.pool_limit()` 取 min）。
const MAX_STAGE2_PAIRS: usize = 20;
/// 滑行与锁音节每次最多注入的 OOV 双字词数量。
const MAX_INJECTED_OOV: usize = 2;

#[inline]
fn is_particle_char(ch: char) -> bool {
    matches!(ch, '的' | '了' | '着' | '吗' | '呢' | '吧' | '啊' | '呀')
}

#[inline]
fn is_valid_single_han(word: &str) -> bool {
    let mut chars = word.chars();
    match (chars.next(), chars.next()) {
        (Some(ch), None) => !ch.is_ascii() && !is_particle_char(ch),
        _ => false,
    }
}

/// 在滑行抬手阶段尝试用神经 LM 与有效从句前文合成缺失的双字 OOV 词。
///
/// 返回是否向 `ranked` 注入了至少 1 条新候选。
pub(super) fn synthesize_contextual_oov_for_glide(
    ranked: &mut Vec<JointNineKeyCandidate>,
    reading_seeds: &[(String, String, f32)],
    dictionary: &QuanpinDictionary,
    context: &str,
    backend: &mut GlideLmBackend<'_>,
    uncond_cache: &mut HashMap<String, f32>,
) -> bool {
    let effective_ctx = effective_glide_lm_context(context);
    if effective_ctx.is_empty() || ranked.is_empty() || reading_seeds.is_empty() {
        return false;
    }
    let leader_geom = ranked[0].geom_cost;
    let pool_cap = backend.pool_limit();
    if pool_cap < 2 {
        return false;
    }

    // 挑选最多 3 个几何领先的不同双音节读音，优先保留目前缺少整词命中的读音。
    let mut existing_words: HashSet<&str> = HashSet::with_capacity(ranked.len());
    let mut readings_with_word: HashSet<&str> = HashSet::with_capacity(ranked.len());
    for c in ranked.iter() {
        existing_words.insert(c.word.as_str());
        if c.canonical_pinyin.contains('\'') {
            readings_with_word.insert(c.canonical_pinyin.as_str());
        }
    }

    let mut picked_readings: Vec<(&str, &str, &str, &str, f32, bool)> = Vec::new();
    let mut seen_reading: HashSet<&str> = HashSet::new();
    let mut ordered_seeds: Vec<&(String, String, f32)> = reading_seeds
        .iter()
        .filter(|(py, _, g)| {
            *g <= leader_geom + OOV_GEOM_GUARD && py.bytes().filter(|&b| b == b'\'').count() == 1
        })
        .collect();
    ordered_seeds.sort_by(|a, b| {
        let a_missing = !readings_with_word.contains(a.0.as_str());
        let b_missing = !readings_with_word.contains(b.0.as_str());
        b_missing
            .cmp(&a_missing)
            .then_with(|| a.2.total_cmp(&b.2))
            .then_with(|| a.0.cmp(&b.0))
    });
    for (py, digits, geom) in ordered_seeds {
        if !seen_reading.insert(py.as_str()) {
            continue;
        }
        let mut parts = py.split('\'');
        let (Some(s1), Some(s2), None) = (parts.next(), parts.next(), parts.next()) else {
            continue;
        };
        if s1.is_empty() || s2.is_empty() {
            continue;
        }
        let lacks_word = !readings_with_word.contains(py.as_str());
        picked_readings.push((py.as_str(), s1, s2, digits.as_str(), *geom, lacks_word));
        if picked_readings.len() >= MAX_OOV_READINGS {
            break;
        }
    }
    if picked_readings.is_empty() {
        return false;
    }

    // 单次批量查询全部候选单音节的高频单字。
    let mut unique_syls: Vec<String> = Vec::with_capacity(picked_readings.len() * 2);
    let mut seen_syl: HashSet<&str> = HashSet::new();
    for &(_, s1, s2, _, _, _) in &picked_readings {
        if seen_syl.insert(s1) {
            unique_syls.push(s1.to_owned());
        }
        if seen_syl.insert(s2) {
            unique_syls.push(s2.to_owned());
        }
    }
    let char_map = dictionary.exact_rows_for_keys(&unique_syls, CHARS_PER_SYLLABLE);

    // Stage 1：去重首字集合一次条件前向打分，为每个读音选出语境最契合的前 2 个首字。
    let mut c1_pool: Vec<String> = Vec::new();
    let mut c1_seen: HashSet<String> = HashSet::new();
    for &(_, s1, _, _, _, _) in &picked_readings {
        let Some(rows) = char_map.get(s1) else {
            continue;
        };
        for row in rows.iter().filter(|r| is_valid_single_han(&r.value)).take(6) {
            if c1_pool.len() >= MAX_STAGE1_FIRST_CHARS.min(pool_cap) {
                break;
            }
            if c1_seen.insert(row.value.clone()) {
                c1_pool.push(row.value.clone());
            }
        }
    }
    if c1_pool.is_empty() {
        return false;
    }
    let c1_refs: Vec<&str> = c1_pool.iter().map(String::as_str).collect();
    let Some(c1_scores) = backend.mean_log_probabilities(effective_ctx, &c1_refs) else {
        return false;
    };
    let c1_score_map: HashMap<&str, f32> = c1_refs
        .iter()
        .copied()
        .zip(c1_scores.into_iter())
        .collect();

    // Stage 2：每个读音取 `top-2 c1 × top-6 c2` 生成去重 OOV 双字词，连同 `ranked[0].word` 一次批算。
    let max_pairs = MAX_STAGE2_PAIRS.min(pool_cap.saturating_sub(1));
    if max_pairs == 0 {
        return false;
    }
    let mut pair_meta: Vec<(String, String, String, f32, bool)> = Vec::with_capacity(max_pairs);
    let mut seen_pair: HashSet<String> = HashSet::new();
    for &(py, s1, s2, digits, geom, lacks_word) in &picked_readings {
        let (Some(rows1), Some(rows2)) = (char_map.get(s1), char_map.get(s2)) else {
            continue;
        };
        let mut first_chars: Vec<(&str, f32)> = rows1
            .iter()
            .filter_map(|r| {
                if !is_valid_single_han(&r.value) {
                    return None;
                }
                let sc = c1_score_map.get(r.value.as_str()).copied()?;
                sc.is_finite().then_some((r.value.as_str(), sc))
            })
            .collect();
        first_chars.sort_by(|a, b| b.1.total_cmp(&a.1));
        first_chars.truncate(2);

        let second_chars: Vec<&str> = rows2
            .iter()
            .filter(|r| is_valid_single_han(&r.value))
            .take(6)
            .map(|r| r.value.as_str())
            .collect();

        for (c1, _) in first_chars {
            for &c2 in &second_chars {
                if pair_meta.len() >= max_pairs {
                    break;
                }
                let mut word = String::with_capacity(c1.len() + c2.len());
                word.push_str(c1);
                word.push_str(c2);
                if existing_words.contains(word.as_str()) || !seen_pair.insert(word.clone()) {
                    continue;
                }
                pair_meta.push((word, py.to_owned(), digits.to_owned(), geom, lacks_word));
            }
            if pair_meta.len() >= max_pairs {
                break;
            }
        }
    }
    if pair_meta.is_empty() {
        return false;
    }

    let leader_word = ranked[0].word.clone();
    let mut stage2_words: Vec<&str> = Vec::with_capacity(pair_meta.len() + 1);
    stage2_words.push(leader_word.as_str());
    for (word, _, _, _, _) in &pair_meta {
        stage2_words.push(word.as_str());
    }
    let Some(cond_scores) = backend.mean_log_probabilities(effective_ctx, &stage2_words) else {
        return false;
    };
    let leader_cond_lp = cond_scores[0];
    if !leader_cond_lp.is_finite() {
        return false;
    }

    // 取条件概率最流畅的前 3 个 OOV 词连同 `ranked[0]` 算贝叶斯 PMI，严格护栏防误出词。
    let mut scored_oov: Vec<(usize, f32)> = cond_scores[1..]
        .iter()
        .copied()
        .enumerate()
        .filter(|&(_, lp)| lp.is_finite() && lp >= -4.8)
        .collect();
    if scored_oov.is_empty() {
        return false;
    }
    scored_oov.sort_by(|a, b| b.1.total_cmp(&a.1));
    scored_oov.truncate(3);

    let mut pmi_words: Vec<&str> = Vec::with_capacity(scored_oov.len() + 1);
    pmi_words.push(leader_word.as_str());
    for &(idx, _) in &scored_oov {
        pmi_words.push(pair_meta[idx].0.as_str());
    }
    let Some(uncond_scores) = fetch_uncond_log_probs(&pmi_words, backend, uncond_cache) else {
        return false;
    };
    let leader_uncond = uncond_scores[0];
    if !leader_uncond.is_finite() {
        return false;
    }
    let leader_pmi = leader_cond_lp - PMI_UNCOND_BETA * leader_uncond.max(PMI_UNCOND_FLOOR);

    let leader_score = ranked[0].joint_score;
    let mut accepted: Vec<(JointNineKeyCandidate, bool)> = Vec::new();
    for (pos, &(idx, cond_lp)) in scored_oov.iter().enumerate() {
        let uncond_lp = uncond_scores[pos + 1];
        if !uncond_lp.is_finite() {
            continue;
        }
        let pmi = cond_lp - PMI_UNCOND_BETA * uncond_lp.max(PMI_UNCOND_FLOOR);
        let (ref word, ref py, ref digits, geom, lacks_word) = pair_meta[idx];
        let passes_guard = pmi >= leader_pmi + 0.25
            && (cond_lp >= leader_cond_lp + 0.45
                || (lacks_word && cond_lp >= -4.2 && cond_lp >= leader_cond_lp - 0.35));
        if !passes_guard {
            continue;
        }
        let promote_top2 = cond_lp >= leader_cond_lp + 0.95 && pmi >= leader_pmi + 0.65;
        let synthetic_score = if promote_top2 {
            leader_score - 0.05 + accepted.len() as f32 * 0.02
        } else {
            leader_score + 0.05 + accepted.len() as f32 * 0.02
        };
        accepted.push((
            JointNineKeyCandidate {
                word: word.clone(),
                canonical_pinyin: py.clone(),
                digits: digits.clone(),
                weight: 0,
                geom_cost: geom,
                joint_score: synthetic_score,
                fuzzy: false,
                is_oov_synthesized: true,
            },
            promote_top2,
        ));
        if accepted.len() >= MAX_INJECTED_OOV {
            break;
        }
    }
    if accepted.is_empty() {
        return false;
    }

    // 按位置保护插入：压倒性语义优势进第 2 槽，常规高置信度进第 2–3 槽，绝不轻易劫持稳健的词典 Top1。
    let mut insert_at = 1usize.min(ranked.len());
    for (cand, promote_top2) in accepted {
        let target = if promote_top2 {
            insert_at.min(ranked.len())
        } else {
            2usize.min(ranked.len()).max(insert_at)
        };
        ranked.insert(target, cand);
        insert_at = (target + 1).min(ranked.len());
    }
    true
}

/// 当用户已点选锁定首音节且剩余数字恰为单个合法音节（如 `locked = ["si"]`, `remaining = "7464"`）时，
/// 在已有整词之后、单字候选之前注入至多 2 个流畅的双字 OOV 词（`CandidateSource::NeuralKeyboard`）。
#[allow(clippy::too_many_arguments)]
pub(super) fn synthesize_oov_for_locked_spelling(
    locked_first: &str,
    tail_syllable: &str,
    full_digits: &str,
    candidates: &mut Vec<WordItem>,
    dictionary: &QuanpinDictionary,
    context: &str,
    backend: &mut GlideLmBackend<'_>,
    uncond_cache: &mut HashMap<String, f32>,
) -> bool {
    let pool_cap = backend.pool_limit();
    if locked_first.is_empty() || tail_syllable.is_empty() || full_digits.is_empty() || pool_cap < 2
    {
        return false;
    }
    let keys = vec![locked_first.to_owned(), tail_syllable.to_owned()];
    let char_map = dictionary.exact_rows_for_keys(&keys, 6);
    let (Some(rows1), Some(rows2)) = (char_map.get(locked_first), char_map.get(tail_syllable))
    else {
        return false;
    };

    let effective_ctx = effective_glide_lm_context(context);
    let has_ctx = !effective_ctx.is_empty();
    let existing_words: HashSet<&str> = candidates.iter().map(|c| c.word.as_str()).collect();

    let first_chars: Vec<String> = if has_ctx {
        let mut c1_pool: Vec<String> = rows1
            .iter()
            .filter(|r| is_valid_single_han(&r.value))
            .take(6)
            .map(|r| r.value.clone())
            .collect();
        if c1_pool.is_empty() {
            return false;
        }
        let c1_refs: Vec<&str> = c1_pool.iter().map(String::as_str).collect();
        if let Some(scores) = backend.mean_log_probabilities(effective_ctx, &c1_refs) {
            let mut scored: Vec<(String, f32)> = c1_pool
                .drain(..)
                .zip(scores.into_iter())
                .filter(|(_, s)| s.is_finite())
                .collect();
            scored.sort_by(|a, b| b.1.total_cmp(&a.1));
            scored.into_iter().take(3).map(|(w, _)| w).collect()
        } else {
            return false;
        }
    } else {
        rows1
            .iter()
            .filter(|r| is_valid_single_han(&r.value))
            .take(4)
            .map(|r| r.value.clone())
            .collect()
    };

    let second_take = if has_ctx { 6 } else { 5 };
    let second_chars: Vec<&str> = rows2
        .iter()
        .filter(|r| is_valid_single_han(&r.value))
        .take(second_take)
        .map(|r| r.value.as_str())
        .collect();
    if first_chars.is_empty() || second_chars.is_empty() {
        return false;
    }

    let max_pairs = MAX_STAGE2_PAIRS.min(pool_cap);
    let mut pairs: Vec<String> = Vec::with_capacity(max_pairs);
    let mut seen: HashSet<String> = HashSet::new();
    for c1 in &first_chars {
        for &c2 in &second_chars {
            if pairs.len() >= max_pairs {
                break;
            }
            let mut word = String::with_capacity(c1.len() + c2.len());
            word.push_str(c1);
            word.push_str(c2);
            if existing_words.contains(word.as_str()) || !seen.insert(word.clone()) {
                continue;
            }
            pairs.push(word);
        }
        if pairs.len() >= max_pairs {
            break;
        }
    }
    if pairs.is_empty() {
        return false;
    }

    let pair_refs: Vec<&str> = pairs.iter().map(String::as_str).collect();
    let Some(scores) = backend.mean_log_probabilities(effective_ctx, &pair_refs) else {
        return false;
    };
    let floor = if has_ctx { -4.8 } else { -5.2 };
    let mut ranked: Vec<(usize, f32)> = scores
        .into_iter()
        .enumerate()
        .filter(|&(_, lp)| lp.is_finite() && lp >= floor)
        .collect();
    if ranked.is_empty() {
        return false;
    }
    ranked.sort_by(|a, b| b.1.total_cmp(&a.1));
    ranked.truncate(MAX_INJECTED_OOV);

    let _ = uncond_cache;
    let canonical = SharedString::from(format!("{locked_first}'{tail_syllable}"));
    let digits = SharedString::from(full_digits);

    // 定位插入点：紧跟覆盖全部数字的已有整词之后、单字候选之前，绝不打乱已有词典整词顺序。
    let insert_pos = candidates
        .iter()
        .position(|c| !(c.pinyin.len() == full_digits.len() && c.word.chars().count() >= 2))
        .unwrap_or(candidates.len());

    let mut inserted = 0usize;
    for (idx, _) in ranked {
        let word = SharedString::from(pairs[idx].as_str());
        candidates.insert(
            insert_pos + inserted,
            WordItem {
                pinyin: digits.clone(),
                canonical_pinyin: canonical.clone(),
                word,
                weight: 0,
                source: CandidateSource::NeuralKeyboard,
                scheme: SchemeType::Quanpin,
                fixed_position: 0,
                fuzzy: false,
                corrected_from: SharedString::default(),
                sentence_association: false,
                sentence_words: Vec::new(),
                touch_supported: false,
                confident_correction: false,
            },
        );
        inserted += 1;
    }
    inserted > 0
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::nine_key::glide::tests::test_session;
    use crate::nine_key::open_dictionary;
    use crate::ordering::SentenceScorer;

    struct MockOovScorer {
        cond: HashMap<String, f32>,
        uncond: HashMap<String, f32>,
    }

    impl SentenceScorer for MockOovScorer {
        fn log_probabilities(&self, context: &str, candidates: &[&str]) -> Vec<f32> {
            let table = if context.is_empty() {
                &self.uncond
            } else {
                &self.cond
            };
            candidates
                .iter()
                .map(|&w| table.get(w).copied().unwrap_or(-6.5))
                .collect()
        }
    }

    fn test_dict() -> QuanpinDictionary {
        let harness = test_session(
            "CREATE TABLE tbl_1_s(key TEXT, jp TEXT, value TEXT, weight INTEGER);\
             INSERT INTO tbl_1_s VALUES('si','s','四',669216),('si','s','司',31359),('si','s','的',999999);\
             CREATE TABLE tbl_1_q(key TEXT, jp TEXT, value TEXT, weight INTEGER);\
             INSERT INTO tbl_1_q VALUES('qing','q','请',1153281),('qing','q','情',83763),('qing','q','庆',15232),('qing','q','了',999999);\
             CREATE TABLE tbl_2_s(key TEXT, jp TEXT, value TEXT, weight INTEGER);\
             INSERT INTO tbl_2_s VALUES('si''qing','sq','私情',4618),('shi''qing','sq','事情',563371);",
        );
        let options = harness.session.dictionary_options();
        open_dictionary(&harness.session.paths, options)
    }

    #[test]
    fn contextual_glide_oov_synthesizes_si_qing_and_skips_particles() {
        let dict = test_dict();
        let scorer = MockOovScorer {
            cond: HashMap::from([
                ("司".to_owned(), -2.0),
                ("四".to_owned(), -4.5),
                ("事情".to_owned(), -4.9),
                ("司庆".to_owned(), -2.8),
                ("的了".to_owned(), -0.1),
            ]),
            uncond: HashMap::from([("事情".to_owned(), -3.0), ("司庆".to_owned(), -5.5)]),
        };
        let mut backend = GlideLmBackend::Scorer(&scorer);
        let mut cache = HashMap::new();
        let mut ranked = vec![JointNineKeyCandidate {
            word: "事情".to_owned(),
            canonical_pinyin: "shi'qing".to_owned(),
            digits: "7447464".to_owned(),
            weight: 563_371,
            geom_cost: 0.40,
            joint_score: 0.40,
            fuzzy: false,
            is_oov_synthesized: false,
        }];
        let seeds = vec![("si'qing".to_owned(), "747464".to_owned(), 0.45)];
        assert!(synthesize_contextual_oov_for_glide(
            &mut ranked,
            &seeds,
            &dict,
            "公司准备办",
            &mut backend,
            &mut cache,
        ));
        assert!(ranked.iter().any(|c| c.word == "司庆" && c.is_oov_synthesized));
        assert!(!ranked.iter().any(|c| c.word == "的了"));
        // 压倒性语义优势允许进入第 2 槽，但不劫持 Top1。
        assert_eq!(ranked[1].word, "司庆");
    }

    #[test]
    fn locked_spelling_oov_inserts_after_whole_words_and_before_single_chars() {
        let dict = test_dict();
        let scorer = MockOovScorer {
            cond: HashMap::from([
                ("司".to_owned(), -2.2),
                ("司庆".to_owned(), -3.1),
            ]),
            uncond: HashMap::new(),
        };
        let mut backend = GlideLmBackend::Scorer(&scorer);
        let mut cache = HashMap::new();
        let mut candidates = vec![
            WordItem {
                pinyin: SharedString::from("747464"),
                canonical_pinyin: SharedString::from("si'qing"),
                word: SharedString::from("私情"),
                weight: 4_618,
                source: CandidateSource::Database,
                scheme: SchemeType::Quanpin,
                fixed_position: 0,
                fuzzy: false,
                corrected_from: SharedString::default(),
                sentence_association: false,
                sentence_words: Vec::new(),
                touch_supported: false,
                confident_correction: false,
            },
            WordItem {
                pinyin: SharedString::from("74"),
                canonical_pinyin: SharedString::from("si"),
                word: SharedString::from("四"),
                weight: 669_216,
                source: CandidateSource::Database,
                scheme: SchemeType::Quanpin,
                fixed_position: 0,
                fuzzy: false,
                corrected_from: SharedString::default(),
                sentence_association: false,
                sentence_words: Vec::new(),
                touch_supported: false,
                confident_correction: false,
            },
        ];
        assert!(synthesize_oov_for_locked_spelling(
            "si",
            "qing",
            "747464",
            &mut candidates,
            &dict,
            "参加公司",
            &mut backend,
            &mut cache,
        ));
        assert_eq!(candidates[0].word.as_str(), "私情");
        assert_eq!(candidates[1].word.as_str(), "司庆");
        assert_eq!(candidates[1].source, CandidateSource::NeuralKeyboard);
        assert_eq!(candidates[2].word.as_str(), "四");
    }
}
