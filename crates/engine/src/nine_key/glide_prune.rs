//! 九键滑行剪枝、重键席位保护与同码前文重排辅助模块。
//!
//! 为避免继续膨胀 `nine_key/glide.rs`，将三块独立可测策略拆至本模块：
//! 1. 几何假设筛选（`select_diverse_hypotheses`）：在 `hypothesis_limit` 预算内为主干最优路径与同折叠键序的重键/边界变体各自保留独立席位，
//!    防止无重键短切分把 `226634`（草莓）、`22694`（包子）、`2464426`（饼干）、`34944`（地址）或 `24/224/244`、`74/744`、`64|426` 提前挤出；
//! 2. 词前缀树引导的拼音展开（`expand_pinyin_sequences_with_trie`）：利用零拷贝 `msime-glide.bin` 音节词前缀树与音节二元表优先保留真实词前缀，
//!    同时固定预留长尾/人名/组合词/跨笔保留席位，既提召回又大幅削减无效 SQLite 键查询；
//! 3. 同数字串候选前文重排（`rerank_same_digit_candidates_by_context`）：存在明确上文时，对覆盖全长数字串的同码词（如「医院/资源」「老师/老是」）
//!    应用词级语境加成重排，绝不干扰置顶/固定位与无上文基线。

use std::collections::HashSet;

use crate::pinyin::glide::GlideLexiconBin;
use crate::types::WordItem;

/// 折叠相邻重复数字（例如 `"226634"` → `"2634"`、`"64426"` → `"6426"`），用于识别共享同一物理滑动轨迹的重键变体。
pub(super) fn collapsed_digits(digits: &str) -> String {
    let mut out = String::with_capacity(digits.len());
    let mut prev: Option<u8> = None;
    for b in digits.bytes() {
        if prev != Some(b) {
            out.push(char::from(b));
            prev = Some(b);
        }
    }
    out
}

/// 在 `limit` 预算内对按 `geom_cost` 升序排列的几何假设做单遍早停去重与多样性筛选：
/// - 先取约 75% 席位给全局几何代价最优的去重数字串；
/// - 再在有界窗口（最多 `limit * 6` 条去重数字串）内优先补入与前 3 条主折叠键序共享物理路径的重键/边界变体（如 `226634`、`22694`、`2464426`、`34944`），填满立即 `break`；
/// - 若仍有剩余预算，按几何代价顺序由 `fallback` 补齐。
pub(super) fn select_diverse_hypotheses<T, F, K, FK>(
    sorted_completed: Vec<T>,
    limit: usize,
    digits_of: F,
    unique_key_of: FK,
) -> Vec<T>
where
    F: Fn(&T) -> &str,
    K: Eq + std::hash::Hash,
    FK: Fn(&T) -> K,
{
    if limit == 0 || sorted_completed.is_empty() {
        return Vec::new();
    }
    let primary_quota = ((limit * 3) / 4).max(1).min(limit);
    let reserve_quota = limit.saturating_sub(primary_quota);
    let max_unique_scan = (limit * 6).max(primary_quota + reserve_quota * 4);
    let mut deduped: Vec<T> = Vec::with_capacity(limit);
    let mut fallback: Vec<T> = Vec::with_capacity(reserve_quota);
    let mut seen_keys: HashSet<K> = HashSet::with_capacity(limit * 2);
    let mut top_collapsed: Vec<String> = Vec::with_capacity(3);
    let mut unique_seen = 0usize;

    for hyp in sorted_completed {
        if !seen_keys.insert(unique_key_of(&hyp)) {
            continue;
        }
        let digits = digits_of(&hyp);
        unique_seen += 1;

        if deduped.len() < primary_quota {
            if top_collapsed.len() < 3 {
                let col = collapsed_digits(digits);
                if !top_collapsed.iter().any(|existing| existing == &col) {
                    top_collapsed.push(col);
                }
            }
            deduped.push(hyp);
            if deduped.len() == limit {
                break;
            }
        } else {
            let col = collapsed_digits(digits);
            if top_collapsed.iter().any(|target| target == &col) {
                deduped.push(hyp);
                if deduped.len() == limit {
                    break;
                }
            } else if fallback.len() < reserve_quota {
                fallback.push(hyp);
            }
            if unique_seen >= max_unique_scan {
                break;
            }
        }
    }

    if deduped.len() < limit {
        for hyp in fallback {
            deduped.push(hyp);
            if deduped.len() == limit {
                break;
            }
        }
    }
    deduped
}

/// 音节槽的读音及对应的 `intact_pinyin_list` 下标，用于 O(log deg) 零拷贝词前缀树查询。
pub(super) struct SlotReadings<'a> {
    pub readings: &'a [&'static str],
    pub syl_ids: &'a [u16],
}

/// 一条展开后的拼音序列及是否已由零拷贝词前缀树确认为完整词条。
pub(super) struct ExpandedSequence {
    pub seq: Vec<&'static str>,
    /// `true` 表示词前缀树已确认该序列是完整词典词，后续无需为它向 SQLite 追加冗余组合拆词子键。
    pub on_word_trie: bool,
}

/// 使用词前缀树与音节二元表引导九键拼音序列展开，同时保留固定配额的离线兜底席位（覆盖人名、生僻词、组合短语与跨笔词）。
///
/// 当 `bin` 不存在或不含 `word_trie` 时，退回按槽读音名次和升序展开，保持与无二进制词表测试夹具的 100% 兼容。
#[cfg(test)]
pub(super) fn expand_pinyin_sequences_with_trie<'a>(
    slots: &[SlotReadings<'a>],
    output_limit: usize,
    bin: Option<&GlideLexiconBin>,
) -> Vec<ExpandedSequence> {
    expand_pinyin_sequences_with_trie_options(slots, output_limit, bin, false)
}

/// 带模糊音模式开关的词前缀树引导展开：当 `preserve_off_trie` 为真（开启模糊音）时，
/// 放宽树外兜底配额，避免非词典模糊源读音（如 `sen'me`/`li'hao`/`mi'han`）被树内高频词挤掉。
pub(super) fn expand_pinyin_sequences_with_trie_options<'a>(
    slots: &[SlotReadings<'a>],
    output_limit: usize,
    bin: Option<&GlideLexiconBin>,
    preserve_off_trie: bool,
) -> Vec<ExpandedSequence> {
    if slots.is_empty() || output_limit == 0 {
        return Vec::new();
    }
    let has_trie = bin.is_some_and(GlideLexiconBin::has_word_trie);
    if !has_trie || slots.len() == 1 {
        return expand_by_rank_sum(slots, output_limit);
    }
    let bin = bin.expect("checked has_word_trie");
    let has_bigram = bin.has_syllable_bigram();

    let per_slot = match slots.len() {
        2 => 6,
        3 => 5,
        _ => 4,
    };
    // 词前缀树已按真实整词稀疏度排序：常规每条假设取至多 10 条（7 树内 + 3 树外兜底）；
    // 开启模糊音时放宽至 14 条（8 树内 + 6 树外兜底），留住非词典源读音供后续模糊音规则展开。
    let effective_limit = output_limit.min(if preserve_off_trie { 14 } else { 10 });
    let fallback_slots = effective_limit.min(if preserve_off_trie { 6 } else { 3 });
    let trie_slots = effective_limit.saturating_sub(fallback_slots);
    let step_beam = (effective_limit * 3).max(24);
    let step_fallback = (fallback_slots * 2).max(6);

    #[derive(Clone)]
    struct ExpandState {
        seq: Vec<&'static str>,
        trie_node: Option<u32>,
        prev_syl: Option<u16>,
        rank_sum: u16,
        /// 在前缀树内时为 `[0.0, 6.0]`（越小越常见），脱树后按 `10.0 + rank_sum * 0.45 + bigram` 排序。
        score: f32,
        on_trie: bool,
    }

    let mut current: Vec<ExpandState> = vec![ExpandState {
        seq: Vec::with_capacity(slots.len()),
        trie_node: Some(0),
        prev_syl: None,
        rank_sum: 0,
        score: 0.0,
        on_trie: true,
    }];

    let last_slot_idx = slots.len() - 1;
    for (slot_idx, slot) in slots.iter().enumerate() {
        let mut on_trie_next: Vec<ExpandState> = Vec::new();
        let mut off_trie_next: Vec<ExpandState> = Vec::new();
        let is_last = slot_idx == last_slot_idx;

        for state in &current {
            for (r_idx, (&reading, &syl_id)) in slot
                .readings
                .iter()
                .zip(slot.syl_ids.iter())
                .take(per_slot)
                .enumerate()
            {
                let mut seq = Vec::with_capacity(state.seq.len() + 1);
                seq.extend_from_slice(&state.seq);
                seq.push(reading);
                let next_rank_sum = state.rank_sum + r_idx as u16;
                let bigram_pen = if has_bigram {
                    state.prev_syl.map_or(0.0, |prev| {
                        bin.syllable_bigram_penalty(usize::from(prev), usize::from(syl_id))
                    })
                } else {
                    0.0
                };

                let next_node = if syl_id != u16::MAX {
                    state
                        .trie_node
                        .and_then(|node| bin.word_trie_step(node, syl_id))
                } else {
                    None
                };

                if let Some(node) = next_node {
                    // 末槽优先看是否构成完整词条；中间槽看子树最小完整词代价（A* 下界）。
                    let trie_cost = if is_last {
                        bin.word_trie_word_cost(node)
                    } else {
                        bin.word_trie_best_cost(node)
                    };
                    if let Some(cost) = trie_cost {
                        on_trie_next.push(ExpandState {
                            seq,
                            trie_node: Some(node),
                            prev_syl: (syl_id != u16::MAX).then_some(syl_id),
                            rank_sum: next_rank_sum,
                            score: cost + next_rank_sum as f32 * 0.05,
                            on_trie: true,
                        });
                        continue;
                    }
                }

                // 脱树或末槽非完整词：进入有限兜底席位，覆盖组合短语（如 `wo'qu`）、人名与跨笔词。
                let base_off = if state.on_trie { 10.0 } else { state.score };
                let off_score = base_off + r_idx as f32 * 0.45 + bigram_pen * 0.35;
                off_trie_next.push(ExpandState {
                    seq,
                    trie_node: None,
                    prev_syl: (syl_id != u16::MAX).then_some(syl_id),
                    rank_sum: next_rank_sum,
                    score: off_score,
                    on_trie: false,
                });
            }
        }

        on_trie_next.sort_by(|a, b| {
            a.score
                .total_cmp(&b.score)
                .then_with(|| a.rank_sum.cmp(&b.rank_sum))
        });
        off_trie_next.sort_by(|a, b| {
            a.score
                .total_cmp(&b.score)
                .then_with(|| a.rank_sum.cmp(&b.rank_sum))
        });

        let keep_trie = if is_last { trie_slots } else { step_beam };
        let keep_off = if is_last {
            effective_limit.saturating_sub(on_trie_next.len().min(keep_trie))
        } else {
            step_fallback
        };

        let mut merged = Vec::with_capacity(keep_trie + keep_off);
        merged.extend(on_trie_next.into_iter().take(keep_trie));
        merged.extend(off_trie_next.into_iter().take(keep_off));
        current = merged;
    }

    current
        .into_iter()
        .map(|s| ExpandedSequence {
            seq: s.seq,
            on_word_trie: s.on_trie,
        })
        .collect()
}

fn expand_by_rank_sum<'a>(slots: &[SlotReadings<'a>], output_limit: usize) -> Vec<ExpandedSequence> {
    let per_slot = match slots.len() {
        1 => 6,
        2 => 6,
        3 => 5,
        _ => 4,
    };
    let expand_beam = (output_limit * 3).max(48);
    let mut current: Vec<(u16, Vec<&'static str>)> = vec![(0, Vec::with_capacity(slots.len()))];
    for slot in slots {
        let mut next: Vec<(u16, Vec<&'static str>)> = Vec::new();
        for (rank_sum, prefix) in &current {
            for (r_idx, &r) in slot.readings.iter().take(per_slot).enumerate() {
                let mut seq = Vec::with_capacity(prefix.len() + 1);
                seq.extend_from_slice(prefix);
                seq.push(r);
                next.push((*rank_sum + r_idx as u16, seq));
            }
        }
        if next.len() > expand_beam {
            next.sort_by_key(|(sum, _)| *sum);
            next.truncate(expand_beam);
        }
        current = next;
    }
    current.sort_by_key(|(sum, _)| *sum);
    current.truncate(output_limit);
    current
        .into_iter()
        .map(|(_, seq)| ExpandedSequence {
            seq,
            on_word_trie: false,
        })
        .collect()
}

/// 当存在明确上文时，对九键当前数字串前排覆盖全长的词典候选按词级语境加成重排（例如「医院/资源」「老师/老是」）。
///
/// 仅在存在非零语境加成时触发，且严格保留已有固定位（`fixed_position > 0`）与同位稳定顺序。
pub(super) fn rerank_same_digit_candidates_by_context<F>(
    candidates: &mut [WordItem],
    contests: &mut [u8],
    full_digit_len: usize,
    context_bonuses: F,
) where
    F: FnOnce(&[&str]) -> Vec<f32>,
{
    if candidates.len() < 2 || full_digit_len == 0 {
        return;
    }
    // 仅重排前排连续覆盖完整数字串的普通词典候选（排除固定位、整句行与非词典项）。
    let head_len = candidates
        .iter()
        .take(8)
        .take_while(|item| {
            item.source.is_dictionary()
                && !item.sentence_association
                && item.fixed_position == 0
                && item.weight > 0
                && item.pinyin.len() == full_digit_len
                && item.pinyin == candidates[0].pinyin
        })
        .count();
    if head_len < 2 {
        return;
    }
    let words: Vec<&str> = candidates[..head_len]
        .iter()
        .map(|item| item.word.as_ref())
        .collect();
    let bonuses = context_bonuses(&words);
    if bonuses.len() != head_len || bonuses.iter().all(|&b| b <= 1e-4) {
        return;
    }

    // 原顺序已包含滑行和学习信号。只有后项的前文优势能覆盖词频差时才允许超越，
    // 避免尾部一项得到加分就让整个列表退回静态词频排序。
    if bonuses.iter().any(|b| !b.is_finite()) {
        return;
    }
    let mut bonuses = bonuses;
    let mut scores = [0.0; 8];
    for i in 0..head_len {
        bonuses[i] = bonuses[i].max(0.0);
        scores[i] = (candidates[i].weight as f32).ln_1p() + bonuses[i] * 1.15;
    }
    for i in 1..head_len {
        let mut j = i;
        while j > 0 && bonuses[j] > bonuses[j - 1] && scores[j] > scores[j - 1] {
            candidates.swap(j, j - 1);
            if contests.len() == candidates.len() {
                contests.swap(j, j - 1);
            }
            scores.swap(j, j - 1);
            bonuses.swap(j, j - 1);
            j -= 1;
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::types::{CandidateSource, SchemeType};

    #[test]
    fn collapsed_digits_merges_consecutive_repeats() {
        assert_eq!(collapsed_digits("226634"), "2634");
        assert_eq!(collapsed_digits("64426"), "6426");
        assert_eq!(collapsed_digits("744"), "74");
        assert_eq!(collapsed_digits("2464426"), "246426");
    }

    #[test]
    fn diverse_hypothesis_selection_protects_repeat_variants_under_tight_budget() {
        // 构造主路径 `2634` 的非重键变体排第 0 位，大量噪声短串占据前排，而正确重键串 `226634` 排在预算之外（第 10 位）。
        let mut completed = vec![
            ("22634", 1.0f32),
            ("2634", 1.1),
            ("263", 1.2),
            ("264", 1.3),
            ("2534", 1.4),
            ("2564", 1.5),
            ("2364", 1.6),
            ("2354", 1.7),
            ("2694", 1.8),
            ("2684", 1.9),
            ("226634", 2.0),
        ];
        completed.sort_by(|a, b| a.1.total_cmp(&b.1));
        let selected = select_diverse_hypotheses(completed, 8, |item| item.0, |item| item.0);
        assert_eq!(selected.len(), 8);
        assert!(
            selected.iter().any(|item| item.0 == "226634"),
            "repeat variant 226634 sharing collapsed path 2634 should be protected: {selected:?}"
        );
    }

    #[test]
    fn context_only_promotes_supported_rows_and_keeps_contest_identity() {
        let mut rows = vec![
            WordItem::new("949826", "医院", 320_000, CandidateSource::Database, "yi'yuan"),
            WordItem::new("949826", "资源", 500_000, CandidateSource::Database, "zi'yuan"),
            WordItem::new("949826", "意愿", 180_000, CandidateSource::Database, "yi'yuan"),
            WordItem::new("526744", "老师", 900_000, CandidateSource::Database, "lao'shi"),
        ];
        let mut contests = [1, 0, 1, 0];
        for bonuses in [vec![0.0, 0.0, 0.1], vec![0.5; 3], vec![0.0, f32::NAN, 1.0]] {
            rerank_same_digit_candidates_by_context(&mut rows, &mut contests, 6, |words| {
                assert_eq!(words, ["医院", "资源", "意愿"]);
                bonuses
            });
            assert_eq!(rows[0].word.as_str(), "医院");
            assert_eq!(contests, [1, 0, 1, 0]);
        }
        rerank_same_digit_candidates_by_context(&mut rows, &mut contests, 6, |_| vec![0.0, 1.0, 0.0]);
        assert_eq!(rows[0].word.as_str(), "资源");
        assert_eq!(contests, [0, 1, 1, 0]);
        assert_eq!(rows[3].word.as_str(), "老师");
    }

    #[test]
    fn context_reranks_same_digit_candidates_without_moving_fixed_rows() {
        let mut rows = vec![
            WordItem::new("949826", "资源", 500_000, CandidateSource::Database, "zi'yuan"),
            WordItem::new("949826", "医院", 320_000, CandidateSource::Database, "yi'yuan"),
            WordItem::new("949826", "志愿", 180_000, CandidateSource::Database, "zhi'yuan"),
        ];
        for r in &mut rows {
            r.scheme = SchemeType::Quanpin;
        }
        rerank_same_digit_candidates_by_context(&mut rows, &mut [], 6, |words| {
            words
                .iter()
                .map(|&w| if w == "医院" { 1.2 } else { 0.0 })
                .collect()
        });
        assert_eq!(rows[0].word.as_ref(), "医院");
        assert_eq!(rows[1].word.as_ref(), "资源");
    }

    #[test]
    fn nine_key_glide_does_not_hallucinate_extra_syllables_for_two_syllable_strokes() {
        // 复现 `米饭(64326)` 被 `你的答案(64333226)`、`姐姐(543543)` 被 `记得记得(54335433)` 抢跑的幻觉插字问题。
        use crate::nine_key::glide::tests::{nine_key_keyboard, stroke_digits, test_session};
        let mut s = test_session(
            "CREATE TABLE tbl_1_n(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_1_n VALUES('ni','n','你',500000);\
             CREATE TABLE tbl_1_d(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_1_d VALUES('de','d','的',900000);\
             CREATE TABLE tbl_2_m(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_2_m VALUES('mi''fan','mf','米饭',180000);\
             CREATE TABLE tbl_4_n(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_4_n VALUES('ni''de''da''an','ndda','你的答案',220000);\
             CREATE TABLE tbl_2_j(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_2_j VALUES('jie''jie','jj','姐姐',260000);\
             CREATE TABLE tbl_4_j(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_4_j VALUES('ji''de''ji''de','jdjd','记得记得',200000);",
        );
        let kb = nine_key_keyboard();

        let mifan_pts = stroke_digits(&kb, "64326");
        assert!(s.session.glide(&kb, &mifan_pts).handled);
        let snap = s.session.snapshot();
        assert_eq!(snap.editing_text, "64326");
        assert_eq!(
            snap.candidates.first().map(|c| c.word.as_str()),
            Some("米饭")
        );

        s.session.command(crate::types::Command::Cancel);
        let jiejie_pts = stroke_digits(&kb, "543543");
        assert!(s.session.glide(&kb, &jiejie_pts).handled);
        let snap = s.session.snapshot();
        assert_eq!(snap.editing_text, "543543");
        assert_eq!(
            snap.candidates.first().map(|c| c.word.as_str()),
            Some("姐姐")
        );
    }

    #[test]
    fn nine_key_glide_same_digits_context_disambiguates_hospital_and_teacher() {
        // 成对前文回归：同数字串 `949826`（资源/医院）与 `526744`（老是/老师），
        // 无前文按静态词频，存在对应前文个人语境时目标词升至首位。
        use crate::nine_key::glide::tests::{nine_key_keyboard, stroke_digits, test_session};
        let mut s = test_session(
            "CREATE TABLE tbl_2_z(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_2_z VALUES('zi''yuan','zy','资源',600000);\
             CREATE TABLE tbl_2_y(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_2_y VALUES('yi''yuan','yy','医院',360000);\
             CREATE TABLE tbl_2_l(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_2_l VALUES('lao''shi','ls','老是',550000),('lao''shi','ls','老师',380000);",
        );
        let kb = nine_key_keyboard();
        let hospital_pts = stroke_digits(&kb, "949826");
        let teacher_pts = stroke_digits(&kb, "526744");

        // 1. 无前文基线
        assert!(s.session.glide(&kb, &hospital_pts).handled);
        assert_eq!(
            s.session
                .snapshot()
                .candidates
                .first()
                .map(|c| c.word.as_str()),
            Some("资源")
        );
        s.session.command(crate::types::Command::Cancel);

        // 2. 通过词典个人二元接口写入「去 → 医院」和「我的 → 老师」语境（不改静态权重）
        let transitions = [
            crate::lattice::personal::PersonalTransition {
                earlier: String::new(),
                previous: "去".to_owned(),
                word: "医院".to_owned(),
                times: 3,
            },
            crate::lattice::personal::PersonalTransition {
                earlier: String::new(),
                previous: "我的".to_owned(),
                word: "老师".to_owned(),
                times: 3,
            },
        ];
        s.session
            .dictionary
            .as_ref()
            .expect("opened dictionary")
            .record_personal_use(&transitions)
            .expect("record personal transitions");

        s.session.set_rescoring_context("生病去");
        assert!(s.session.glide(&kb, &hospital_pts).handled);
        let snap = s.session.snapshot();
        assert_eq!(snap.editing_text, "949826");
        assert_eq!(
            snap.candidates.first().map(|c| c.word.as_str()),
            Some("医院")
        );
        s.session.command(crate::types::Command::Cancel);

        s.session.set_rescoring_context("这是我的");
        assert!(s.session.glide(&kb, &teacher_pts).handled);
        let snap = s.session.snapshot();
        assert_eq!(snap.editing_text, "526744");
        assert_eq!(
            snap.candidates.first().map(|c| c.word.as_str()),
            Some("老师")
        );
    }

    #[test]
    fn word_trie_guided_expansion_prioritizes_real_phrases_and_keeps_fallback_slots() {
        // 用真实 `build_glide_lexicon_bin` 构造含 `MSGL` v2 词前缀树的临时二进制词表，
        // 验证：1) 高频词 `zao'shang'hao` 即使首槽名次靠后仍排入树内优先槽；2) 保留离线兜底席位供非整词组合使用。
        let dir = tempfile::tempdir().unwrap();
        let py_db = dir.path().join("py.db");
        let en_db = dir.path().join("en.db");
        let bin_path = dir.path().join("msime-glide.bin");
        rusqlite::Connection::open(&py_db)
            .unwrap()
            .execute_batch(
                "CREATE TABLE tbl_3_z(key TEXT, jp TEXT, value TEXT, weight INTEGER);\
                 INSERT INTO tbl_3_z VALUES('zao''shang''hao','zsh','早上好',800000);",
            )
            .unwrap();
        rusqlite::Connection::open(&en_db)
            .unwrap()
            .execute_batch(
                "CREATE TABLE english_words(word TEXT, display TEXT, weight INTEGER);\
                 INSERT INTO english_words VALUES('the','the',1000000);",
            )
            .unwrap();
        crate::pinyin::glide::build_glide_lexicon_bin(&py_db, Some(&en_db), &bin_path).unwrap();
        let bin = GlideLexiconBin::load(&bin_path).expect("load msime-glide.bin");
        assert!(bin.has_word_trie());

        let intact = crate::pinyin::syllables::intact_pinyin_list();
        let id_of = |s: &str| {
            intact
                .iter()
                .position(|&x| x == s)
                .expect("intact syllable") as u16
        };
        let r0 = ["wan", "yao", "zan", "zhan", "zao"];
        let id0: Vec<u16> = r0.iter().map(|s| id_of(s)).collect();
        let r1 = ["shang", "qiang", "xiang"];
        let id1: Vec<u16> = r1.iter().map(|s| id_of(s)).collect();
        let r2 = ["gao", "hao", "iao"];
        let id2: Vec<u16> = r2
            .iter()
            .map(|&s| intact.iter().position(|&x| x == s).map_or(u16::MAX, |i| i as u16))
            .collect();
        let slots = [
            SlotReadings {
                readings: &r0,
                syl_ids: &id0,
            },
            SlotReadings {
                readings: &r1,
                syl_ids: &id1,
            },
            SlotReadings {
                readings: &r2,
                syl_ids: &id2,
            },
        ];
        let expanded = expand_pinyin_sequences_with_trie(&slots, 10, Some(&bin));
        assert!(
            expanded
                .first()
                .is_some_and(|e| e.on_word_trie && e.seq == ["zao", "shang", "hao"]),
            "word_trie should lift real phrase zao'shang'hao to rank 0"
        );
        assert!(
            expanded.iter().any(|e| !e.on_word_trie),
            "fallback off-trie slots must be preserved for OOV/compositional phrases"
        );
    }
}
