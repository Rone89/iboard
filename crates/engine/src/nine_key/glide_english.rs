//! 九键纯英文与中英混滑（对标 Gboard `zh_pinyin_9key_with_english`）双通道滑行解码器。
//!
//! 1. **紧凑 `8×8` 折叠路径缓存（约 300KB，按需惰性构建一次）**：
//!    从零拷贝 `msime-glide.bin` 英文分桶（缺失时回退 `EnglishDictionary`）聚合高频英文词，
//!    按 `(first_9key, last_9key, collapsed_path_u64)` 去重归桶，每条物理轨迹仅算一次 DP/DTW 几何评分，
//!    将中文九键每次滑行的混滑英文扫描开销压至 `< 0.1ms`（对中文主路径零延迟拖累）；
//! 2. **纯英文九键模式（`english_only` / `!pinyin`）**：完整支持实时预览、抬手落字、连滑自动空格上屏与退格撤销；
//! 3. **中文九键中英混滑（显式 `bilingual` 开启）**：
//!    - 当轨迹无合理中文整词匹配（或中文严重绕路失配而高频英文精确命中）时，英文直接胜出首位；
//!    - 当轨迹存在清晰中文候选时，英文仅在极紧几何与高频门控下排入第 4 位起（绝不触碰中文 Top1–Top3）。

use std::collections::HashMap;
use std::time::{Duration, Instant};

use super::glide::{NineKeyDecoder, END_REPEAT_LOOP_BONUS, START_REPEAT_LOOP_BONUS};
use super::glide_lexicon::{
    collapsed_arc_mismatch_penalty, pack_collapsed_keys, score_collapsed_path_dual, ShapeContext,
    LEX_ENDPOINT_REACH, LEX_REACH,
};
use super::KEYPAD;
use crate::dictionary::english::EnglishDictionary;
use crate::pinyin::glide::GlideLexiconBin;

/// 索引内最多保留的英文高频词条数（覆盖日常前 ~1.6 万常用词与手工收录科技/品牌词，总内存 ~380KB）。
const MAX_INDEXED_ENGLISH_WORDS: usize = 16_000;
/// 每条唯一九键折叠路径保留的最高频词条上限（按词频降序截断）。
const MAX_WORDS_PER_PATH: usize = 8;

/// 九键英文滑行模式。
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) enum EnglishGlideMode {
    /// 纯英文九键（`english_only` 或关闭全拼）：宽词表召回，服务 2–16 字母英文词。
    Dedicated,
    /// 中文九键中英混滑：高频英文快扫且对中文零污染。
    Mixed,
}

/// 单条九键英文滑行命中结果。
#[derive(Debug, Clone)]
pub(super) struct NineKeyEnglishHit {
    /// 小写规范拼写（如 `"hello"`、`"iphone"`）。
    pub word: String,
    /// 词库推荐展示词形（如 `"hello"`、`"iPhone"`、`"OK"`）。
    pub display: String,
    /// 对应九键数字串（如 `"43556"`、`"474663"`）。
    pub digits: String,
    /// 英文词库原始权重。
    pub weight: i64,
    /// 纯几何代价（与中文九键 `geom_cost` 同尺度）。
    pub geom_cost: f32,
    /// 几何 + 词频综合分（越低越优）。
    pub score: f32,
}

#[derive(Debug, Clone)]
struct IndexedEnglishWord {
    word: String,
    display: String,
    weight: i64,
    starts_with_repeat: bool,
    ends_with_repeat: bool,
}

#[derive(Debug, Clone)]
struct IndexedEnglishPath {
    packed: u64,
    key_mask: u8,
    klen: u8,
    best_weight: i64,
    words: Vec<IndexedEnglishWord>,
}

/// 绑定在 `NineKeySession` 上的 `8×8` 折叠路径英文滑行紧凑缓存。
#[derive(Debug, Default)]
pub(super) struct NineKeyEnglishCache {
    initialized: bool,
    built_from_bin: bool,
    the_weight_est: f64,
    has_real_floor: bool,
    /// `buckets[sk * 8 + ek]` 按 `best_weight` 降序排列该起止九键下的唯一折叠路径。
    buckets: Vec<Vec<IndexedEnglishPath>>,
}

impl NineKeyEnglishCache {
    /// 内存紧缩时清空九键英文折叠路径缓存，下一次九键英文滑行按需重建。
    pub(super) fn clear(&mut self) {
        self.initialized = false;
        self.built_from_bin = false;
        self.buckets.clear();
        self.buckets.shrink_to_fit();
    }

    fn ensure_built(
        &mut self,
        bin: Option<&GlideLexiconBin>,
        english_dict: Option<&EnglishDictionary>,
    ) {
        let use_bin = bin.is_some_and(|b| b.english_entry_count() > 0);
        if self.initialized && (self.built_from_bin || !use_bin) {
            return;
        }
        if !use_bin && english_dict.is_none() {
            return;
        }

        let base_floor = bin
            .and_then(GlideLexiconBin::english_weight_floor)
            .unwrap_or(0);
        let has_real_floor = base_floor > 0;
        let the_weight_est = if has_real_floor {
            (base_floor.saturating_mul(1_000)).max(1) as f64
        } else {
            1_000_000.0
        };
        // 收集候选英文词，按小写词去重取最高权重展示词形；
        // 对 `msime-english.db` 中手工收录的零权重或驼峰/缩写科技品牌词（如 `iPhone`/`iPad`/`GitHub`/`WeChat`/`AirPods`/`WiFi`/`Xcode`）
        // 赋予合理有效权重底线，防止因缺 SCOWL 语料频次而被截断。
        let min_build_weight = if has_real_floor {
            (base_floor / 500).max(1)
        } else {
            1
        };
        let curated_brand_weight = if has_real_floor {
            (the_weight_est / 800.0) as i64
        } else {
            250_000
        };
        let curated_zero_weight = if has_real_floor {
            (the_weight_est / 4_000.0) as i64
        } else {
            60_000
        };
        let mut by_word: HashMap<String, (String, i64)> = HashMap::with_capacity(20_480);
        let mut record = |word: &str, display: &str, raw_weight: i64| {
            if !(2..=16).contains(&word.len()) {
                return;
            }
            if !word.bytes().all(|b| b.is_ascii_lowercase()) {
                return;
            }
            let is_camel_or_acronym = display.len() >= 2
                && display.bytes().skip(1).any(|b| b.is_ascii_uppercase());
            let effective_weight = if is_camel_or_acronym {
                raw_weight.max(curated_brand_weight)
            } else if raw_weight == 0 && display != word {
                curated_brand_weight
            } else if raw_weight == 0 {
                curated_zero_weight
            } else {
                raw_weight
            };
            if effective_weight < min_build_weight {
                return;
            }
            if let Some(existing) = by_word.get_mut(word) {
                if effective_weight > existing.1 {
                    existing.0.clear();
                    existing.0.push_str(display);
                    existing.1 = effective_weight;
                }
            } else {
                by_word.insert(word.to_owned(), (display.to_owned(), effective_weight));
            }
        };

        if use_bin {
            let bin = bin.expect("checked use_bin");
            for first in 0..26usize {
                for last in 0..26usize {
                    bin.for_each_english_bucket(first, last, |word, display, weight, _, _| {
                        record(word, display, weight);
                    });
                }
            }
        } else if let Some(english) = english_dict {
            let all_initials: Vec<u8> = (b'a'..=b'z').collect();
            english.with_glide_entries_for_initials(&all_initials, |bucket| {
                for last in 0..26usize {
                    for entry in bucket.entries_for_last(last) {
                        record(bucket.word(entry), bucket.display(entry), entry.weight);
                    }
                }
            });
        }

        let mut all_words: Vec<(String, String, i64)> = by_word
            .into_iter()
            .map(|(w, (d, wt))| (w, d, wt))
            .collect();
        all_words.sort_by(|a, b| b.2.cmp(&a.2).then_with(|| a.0.cmp(&b.0)));
        all_words.truncate(MAX_INDEXED_ENGLISH_WORDS);

        let mut grouped: Vec<HashMap<u64, IndexedEnglishPath>> =
            (0..64).map(|_| HashMap::new()).collect();
        for (word, display, weight) in all_words {
            let bytes = word.as_bytes();
            let mut keys = [0u8; 16];
            let mut klen = 0usize;
            let mut key_mask = 0u8;
            let mut first_d = 0u8;
            let mut second_d = 0u8;
            let mut prev_last_d = 0u8;
            let mut last_d = 0u8;
            let mut overflow = false;
            for (idx, &b) in bytes.iter().enumerate() {
                let d = KEYPAD[usize::from(b - b'a')] - b'2';
                if idx == 0 {
                    first_d = d;
                } else if idx == 1 {
                    second_d = d;
                }
                prev_last_d = last_d;
                last_d = d;
                if klen == 0 || keys[klen - 1] != d {
                    if klen >= 16 {
                        overflow = true;
                        break;
                    }
                    keys[klen] = d;
                    key_mask |= 1u8 << d;
                    klen += 1;
                }
            }
            if overflow || klen < 2 {
                continue;
            }
            let Some(packed) = pack_collapsed_keys(&keys[..klen]) else {
                continue;
            };
            let bucket_idx = usize::from(keys[0]) * 8 + usize::from(keys[klen - 1]);
            let entry = grouped[bucket_idx]
                .entry(packed)
                .or_insert_with(|| IndexedEnglishPath {
                    packed,
                    key_mask,
                    klen: klen as u8,
                    best_weight: weight,
                    words: Vec::with_capacity(2),
                });
            if weight > entry.best_weight {
                entry.best_weight = weight;
            }
            if entry.words.len() < MAX_WORDS_PER_PATH {
                let ends_with_repeat = bytes.len() >= 2 && last_d == prev_last_d;
                entry.words.push(IndexedEnglishWord {
                    word,
                    display,
                    weight,
                    starts_with_repeat: first_d == second_d,
                    ends_with_repeat,
                });
            }
        }

        let mut buckets: Vec<Vec<IndexedEnglishPath>> = Vec::with_capacity(64);
        for map in grouped {
            let mut list: Vec<IndexedEnglishPath> = map.into_values().collect();
            list.sort_by(|a, b| b.best_weight.cmp(&a.best_weight).then_with(|| a.packed.cmp(&b.packed)));
            buckets.push(list);
        }

        self.initialized = true;
        self.built_from_bin = use_bin;
        self.the_weight_est = the_weight_est;
        self.has_real_floor = has_real_floor;
        self.buckets = buckets;
    }

    /// 在已构建的 `NineKeyDecoder` 上高速解码九键英文候选（每条唯一折叠路径仅做一次 DP/DTW）。
    #[allow(clippy::too_many_arguments)]
    pub(super) fn score(
        &mut self,
        bin: Option<&GlideLexiconBin>,
        english_dict: Option<&EnglishDictionary>,
        decoder: &NineKeyDecoder,
        centers: [(f32, f32); 8],
        iso_x: f32,
        iso_y: f32,
        mode: EnglishGlideMode,
        min_letters: usize,
        limit: usize,
        is_preview: bool,
    ) -> Vec<NineKeyEnglishHit> {
        if limit == 0 || decoder.count < 2 {
            return Vec::new();
        }
        self.ensure_built(bin, english_dict);
        if self.buckets.len() != 64 {
            return Vec::new();
        }
        let debug_scale: u64 = if cfg!(debug_assertions) { 8 } else { 1 };
        let (per_bucket_cap, budget) = match (mode, is_preview) {
            (EnglishGlideMode::Mixed, true) => (80usize, Duration::from_millis(1 * debug_scale)),
            (EnglishGlideMode::Mixed, false) => (120usize, Duration::from_millis(2 * debug_scale)),
            (EnglishGlideMode::Dedicated, true) => (220usize, Duration::from_millis(3 * debug_scale)),
            (EnglishGlideMode::Dedicated, false) => (480usize, Duration::from_millis(6 * debug_scale)),
        };

        let last_idx = decoder.count - 1;
        let start_pt = (decoder.samples[0].x, decoder.samples[0].y);
        let end_pt = (decoder.samples[last_idx].x, decoder.samples[last_idx].y);
        let mut lex_start_mask = decoder.start_mask;
        let mut lex_end_mask = decoder.end_mask;
        let mut lex_present_mask = decoder.present_mask;
        for (k, &(cx, cy)) in centers.iter().enumerate() {
            if (start_pt.0 - cx).hypot(start_pt.1 - cy) <= LEX_ENDPOINT_REACH {
                lex_start_mask |= 1u8 << k;
            }
            if (end_pt.0 - cx).hypot(end_pt.1 - cy) <= LEX_ENDPOINT_REACH {
                lex_end_mask |= 1u8 << k;
            }
            if (lex_present_mask & (1u8 << k)) == 0
                && decoder
                    .samples
                    .iter()
                    .any(|s| (s.x - cx).hypot(s.y - cy) <= LEX_REACH)
            {
                lex_present_mask |= 1u8 << k;
            }
        }

        let mut bucket_pairs: Vec<(usize, usize, f32)> = Vec::with_capacity(16);
        for sk in 0..8usize {
            if (lex_start_mask & (1u8 << sk)) == 0 {
                continue;
            }
            let ds = (start_pt.0 - centers[sk].0).powi(2) + (start_pt.1 - centers[sk].1).powi(2);
            for ek in 0..8usize {
                if (lex_end_mask & (1u8 << ek)) == 0 {
                    continue;
                }
                let de = (end_pt.0 - centers[ek].0).powi(2) + (end_pt.1 - centers[ek].1).powi(2);
                bucket_pairs.push((sk, ek, ds + de));
            }
        }
        bucket_pairs.sort_by(|a, b| a.2.total_cmp(&b.2));
        if bucket_pairs.is_empty() {
            return Vec::new();
        }

        // 按轨迹弧长估算英文折叠键数保守上下界，快速跳过长度明显失配路径。
        let loop_allowance = if decoder.has_start_repeat { 0.65 } else { 0.0 }
            + if decoder.has_end_repeat { 0.65 } else { 0.0 };
        let eff_arc = (decoder.arc_length - loop_allowance).max(0.0);
        let min_collapsed = ((eff_arc / 2.45).floor() as usize).clamp(2, 12);
        let max_collapsed = ((decoder.arc_length / 0.55).ceil() as usize + 3).clamp(4, 16);

        let shape_ctx = ShapeContext::from_decoder(decoder, centers, iso_x, iso_y);
        let mut dp_buf = [f32::INFINITY; 96];
        let mut next_dp_buf = [f32::INFINITY; 96];

        let min_weight: i64 = if self.has_real_floor {
            match mode {
                EnglishGlideMode::Mixed => ((self.the_weight_est / 80_000.0) as i64).max(1),
                EnglishGlideMode::Dedicated => 1,
            }
        } else {
            1
        };
        let min_len = min_letters.max(2);
        let max_score_margin = match mode {
            EnglishGlideMode::Mixed => 4.2f32,
            EnglishGlideMode::Dedicated => 6.0f32,
        };
        let mut results: Vec<NineKeyEnglishHit> = Vec::with_capacity(limit * 2);
        let mut best_score = f32::INFINITY;
        let started = Instant::now();
        let mut evaluated = 0usize;

        'outer: for &(sk, ek, _) in &bucket_pairs {
            let bucket = &self.buckets[sk * 8 + ek];
            let mut checked_in_bucket = 0usize;
            for path in bucket {
                if path.best_weight < min_weight {
                    break;
                }
                let klen = usize::from(path.klen);
                if klen < min_collapsed
                    || klen > max_collapsed
                    || (path.key_mask & !lex_present_mask) != 0
                {
                    continue;
                }
                checked_in_bucket += 1;
                if checked_in_bucket > per_bucket_cap {
                    break;
                }
                evaluated += 1;
                if evaluated & 31 == 0 && !results.is_empty() && started.elapsed() >= budget {
                    break 'outer;
                }
                let mut keys = [0u8; 16];
                for (i, slot) in keys.iter_mut().take(klen).enumerate() {
                    *slot = ((path.packed >> (i * 3)) & 7) as u8;
                }
                let geom_ceiling = if best_score.is_finite() {
                    (best_score + max_score_margin + START_REPEAT_LOOP_BONUS + END_REPEAT_LOOP_BONUS)
                        .min(11.0)
                } else {
                    11.0
                };
                let Some(base_geom) = score_collapsed_path_dual(
                    &keys[..klen],
                    decoder,
                    &shape_ctx,
                    &mut dp_buf,
                    &mut next_dp_buf,
                    is_preview,
                    geom_ceiling,
                ) else {
                    continue;
                };
                for item in &path.words {
                    let allow_short_ok = mode == EnglishGlideMode::Mixed && item.word == "ok";
                    if item.weight < min_weight || (item.word.len() < min_len && !allow_short_ok) {
                        continue;
                    }
                    let mut geom = base_geom;
                    if decoder.has_start_repeat && item.starts_with_repeat {
                        geom -= START_REPEAT_LOOP_BONUS;
                    }
                    if decoder.has_end_repeat && item.ends_with_repeat {
                        geom -= END_REPEAT_LOOP_BONUS;
                    }
                    let pseudo_syls = (item.word.len() / 3).max(1);
                    let arc_pen = collapsed_arc_mismatch_penalty(&keys[..klen], pseudo_syls, decoder);
                    let hidden_repeats = item.word.len().saturating_sub(klen);
                    let free_repeats = if item.word.len() >= 4 { 2usize } else { 1usize }
                        + usize::from(decoder.has_start_repeat && item.starts_with_repeat)
                        + usize::from(decoder.has_end_repeat && item.ends_with_repeat);
                    let repeat_pen =
                        (hidden_repeats.saturating_sub(free_repeats) as f32 * 0.16).min(0.45);
                    let geom_cost = (geom + arc_pen + repeat_pen).max(0.0);
                    let freq_pen = if self.has_real_floor {
                        ((self.the_weight_est / item.weight.max(1) as f64).ln() as f32 * 0.28)
                            .clamp(0.0, 2.8)
                    } else {
                        (1.6 - (item.weight.max(1) as f64).ln() as f32 * 0.12).clamp(0.0, 1.6)
                    };
                    let score = geom_cost + freq_pen;
                    if best_score.is_finite() && score > best_score + max_score_margin {
                        continue;
                    }
                    if score < best_score {
                        best_score = score;
                    }
                    let mut digits = String::with_capacity(item.word.len());
                    for &b in item.word.as_bytes() {
                        digits.push(char::from(KEYPAD[usize::from(b - b'a')]));
                    }
                    results.push(NineKeyEnglishHit {
                        word: item.word.clone(),
                        display: item.display.clone(),
                        digits,
                        weight: item.weight,
                        geom_cost,
                        score,
                    });
                }
            }
        }

        results.sort_by(|a, b| {
            a.score
                .total_cmp(&b.score)
                .then_with(|| b.weight.cmp(&a.weight))
                .then_with(|| a.word.cmp(&b.word))
        });
        results.truncate(limit);
        results
    }
}

/// 判定在中文九键中英混滑模式下，高频英文是否应胜出首位：
/// 以「相对中文的几何净优势 + 合理绝对上界」为依据（适配真机拇指切角与偏移，不再用 `<= 1.1` 误杀正常人手英文轨迹）。
/// 当 `bilingual` 为真（用户显式开启「中英混合滑行」）时进一步放宽门槛，使英文更容易与中文直接竞逐首位。
pub(super) fn english_should_lead_mixed(
    best_en: &NineKeyEnglishHit,
    best_cn_geom: Option<f32>,
    cn_has_exact_word: bool,
    bilingual: bool,
) -> bool {
    let max_no_cn_geom = if bilingual { 4.8 } else { 4.2 };
    if !cn_has_exact_word {
        return best_en.geom_cost <= max_no_cn_geom;
    }
    let Some(cn_geom) = best_cn_geom else {
        return best_en.geom_cost <= max_no_cn_geom;
    };
    let len = best_en.word.len();
    if bilingual {
        let lead_margin = if len >= 5 {
            0.45
        } else if len == 4 {
            0.75
        } else {
            1.15
        };
        len >= 2
            && best_en.geom_cost <= 4.2
            && cn_geom > best_en.geom_cost + lead_margin
            && best_en.score <= cn_geom + 2.6
    } else {
        let lead_margin = if len >= 5 {
            1.45
        } else if len == 4 {
            1.75
        } else {
            2.15
        };
        len >= 3
            && best_en.geom_cost <= 3.4
            && cn_geom > best_en.geom_cost + lead_margin
            && best_en.score <= cn_geom + 1.9
    }
}

/// 筛选在已有清晰中文候选时可安全并入首屏的混滑英文候选：
/// - 普通中英混输（`bilingual == false`）：排入第 4 位（绝不触碰中文 Top1–Top3，仅插 1 槽保护第 5 位中文单字，除非第 2 词同样极贴合）；
/// - 显式「中英混合滑行」（`bilingual == true`）：排入第 2 位起，最多保留 3 个英文候选紧随首选中文。
pub(super) fn select_secondary_mixed_english<'a>(
    en_hits: &'a [NineKeyEnglishHit],
    best_cn_geom: f32,
    _best_cn_score: f32,
    bilingual: bool,
) -> Vec<&'a NineKeyEnglishHit> {
    let (min_len, max_abs_geom, max_rel_geom, max_rel_score, take_count) = if bilingual {
        (2usize, 4.6f32, 1.10f32, 3.8f32, 3usize)
    } else {
        (3usize, 4.0f32, 0.60f32, 3.2f32, 1usize)
    };
    en_hits
        .iter()
        .filter(|e| {
            (e.word.len() >= min_len || e.word == "ok")
                && e.geom_cost <= max_abs_geom
                && e.geom_cost <= best_cn_geom + max_rel_geom
                && e.score <= best_cn_geom + max_rel_score
        })
        .take(take_count)
        .collect()
}

#[cfg(test)]
mod tests {
    use rusqlite::Connection;

    use crate::assets;
    use crate::nine_key::glide::tests::{nine_key_keyboard, stroke_digits, test_session};
    use crate::types::CandidateSource;

    fn write_test_english_db(dir: &std::path::Path) {
        let db = dir.join(assets::ENGLISH_DICTIONARY);
        let conn = Connection::open(&db).unwrap();
        conn.execute_batch(
            "CREATE TABLE english_words(\
                 word TEXT COLLATE BINARY NOT NULL,\
                 display TEXT NOT NULL,\
                 weight INTEGER NOT NULL DEFAULT 0,\
                 PRIMARY KEY(word,display)\
             ) WITHOUT ROWID;\
             INSERT INTO english_words VALUES('hello','hello',900000);\
             INSERT INTO english_words VALUES('world','world',850000);\
             INSERT INTO english_words VALUES('apple','apple',820000);\
             INSERT INTO english_words VALUES('thanks','thanks',800000);\
             INSERT INTO english_words VALUES('good','good',920000);\
             INSERT INTO english_words VALUES('home','home',780000);\
             INSERT INTO english_words VALUES('iphone','iPhone',760000);\
             INSERT INTO english_words VALUES('ok','OK',910000);",
        )
        .unwrap();
    }

    #[test]
    fn nine_key_dedicated_english_glide_previews_commits_and_auto_spaces() {
        let mut harness = test_session(
            "CREATE TABLE tbl_2_n(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_2_n VALUES('ni''hao','nh','你好',500000);",
        );
        write_test_english_db(&harness.dir);
        harness.session.set_english_only(true);
        let kb = nine_key_keyboard();

        let hello_pts = stroke_digits(&kb, "4356");
        let preview = harness
            .session
            .preview_glide(&kb, &hello_pts)
            .expect("专用英文九键应返回预览");
        assert_eq!(preview.0, "hello");
        assert_eq!(preview.1.first().map(String::as_str), Some("hello"));

        let res1 = harness.session.glide(&kb, &hello_pts);
        assert!(res1.handled);
        assert!(res1.commit.is_none());
        let snap1 = harness.session.snapshot();
        assert_eq!(snap1.candidates.first().map(|c| c.word.as_ref()), Some("hello"));
        assert_eq!(
            snap1.candidates.first().map(|c| c.source),
            Some(CandidateSource::EnglishDictionary)
        );

        let world_pts = stroke_digits(&kb, "96753");
        let res2 = harness.session.glide(&kb, &world_pts);
        assert!(res2.handled);
        assert_eq!(res2.commit.as_deref(), Some("hello "));
        let snap2 = harness.session.snapshot();
        assert_eq!(snap2.candidates.first().map(|c| c.word.as_ref()), Some("world"));

        let sel = harness.session.select(0);
        assert_eq!(sel.commit.as_deref(), Some("world"));
        assert!(!harness.session.active());
    }

    #[test]
    fn nine_key_chinese_mixed_glide_surfaces_english_without_hijacking_chinese() {
        let mut harness = test_session(
            "CREATE TABLE tbl_1_n(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_1_n VALUES('ni','n','你',80000);\
             CREATE TABLE tbl_1_h(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_1_h VALUES('hao','h','好',90000);\
             CREATE TABLE tbl_2_n(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_2_n VALUES('ni''hao','nh','你好',500000);",
        );
        write_test_english_db(&harness.dir);
        harness.session.english_options.mixed_candidates = true;
        let kb = nine_key_keyboard();

        let apple_pts = stroke_digits(&kb, "2753");
        let preview = harness
            .session
            .preview_glide_with_bilingual(&kb, &apple_pts, true)
            .expect("中文九键开启中英混合滑行时应直接预览 apple");
        assert_eq!(preview.1.first().map(String::as_str), Some("apple"));

        let res_en = harness.session.glide_with_bilingual(&kb, &apple_pts, true);
        assert!(res_en.handled);
        assert_eq!(
            harness
                .session
                .snapshot()
                .candidates
                .first()
                .map(|c| c.word.as_ref()),
            Some("apple")
        );
        let sel_en = harness.session.select(0);
        assert_eq!(sel_en.commit.as_deref(), Some("apple"));
        assert!(!harness.session.active());

        let nihao_pts = stroke_digits(&kb, "6426");
        let res_cn = harness.session.glide_with_bilingual(&kb, &nihao_pts, true);
        assert!(res_cn.handled);
        assert_eq!(
            harness
                .session
                .snapshot()
                .candidates
                .first()
                .map(|c| c.word.as_ref()),
            Some("你好")
        );
    }

    #[test]
    fn nine_key_glide_without_bilingual_does_not_surface_english_even_when_mixed_candidates_enabled() {
        let mut harness = test_session(
            "CREATE TABLE tbl_1_n(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_1_n VALUES('ni','n','你',80000);\
             CREATE TABLE tbl_2_n(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_2_n VALUES('neng''li','nl','能力',500000);",
        );
        write_test_english_db(&harness.dir);
        harness.session.english_options.mixed_candidates = true;
        let kb = nine_key_keyboard();

        // 关闭中英混合滑行（bilingual = false）时，滑行 65 不得出现 OK。
        let ok_pts = stroke_digits(&kb, "65");
        if let Some((_, words)) = harness.session.preview_glide_with_bilingual(&kb, &ok_pts, false) {
            assert!(
                !words.iter().any(|w| w.eq_ignore_ascii_case("ok")),
                "关闭中英混合滑行时预览 65 不应出 OK：{words:?}"
            );
        }
        let res_ok = harness.session.glide_with_bilingual(&kb, &ok_pts, false);
        if res_ok.handled {
            let snap = harness.session.snapshot();
            assert!(
                !snap.candidates.iter().any(|c| c.source == CandidateSource::EnglishDictionary),
                "关闭中英混合滑行时滑行 65 不应包含英文候选：{:?}",
                snap.candidates.iter().map(|c| c.word.as_ref()).collect::<Vec<_>>()
            );
        }
        harness.session.command(crate::Command::Cancel);

        // 滑行 2753（apple）在关闭中英混合滑行时也不得混出英文。
        let apple_pts = stroke_digits(&kb, "2753");
        if let Some((_, words)) = harness.session.preview_glide_with_bilingual(&kb, &apple_pts, false) {
            assert!(
                !words.iter().any(|w| w.eq_ignore_ascii_case("apple")),
                "关闭中英混合滑行时预览 apple 不应出英文：{words:?}"
            );
        }
        let res_apple = harness.session.glide_with_bilingual(&kb, &apple_pts, false);
        if res_apple.handled {
            let snap = harness.session.snapshot();
            assert!(
                !snap.candidates.iter().any(|c| c.source == CandidateSource::EnglishDictionary),
                "关闭中英混合滑行时滑行 apple 不应包含英文候选：{:?}",
                snap.candidates.iter().map(|c| c.word.as_ref()).collect::<Vec<_>>()
            );
        }
    }

    #[test]
    fn nine_key_mixed_glide_ignores_prefix_limit_sets_reading_and_supports_bilingual_and_handoff() {
        let mut harness = test_session(
            "CREATE TABLE tbl_1_n(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_1_n VALUES('ni','n','你',80000);\
             CREATE TABLE tbl_1_h(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_1_h VALUES('hao','h','好',90000);\
             CREATE TABLE tbl_2_n(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_2_n VALUES('ni''hao','nh','你好',500000);",
        );
        write_test_english_db(&harness.dir);
        // 复现 iOS 真实默认参数：minimum_prefix = 5 时，开启中英混合滑行仍可滑出完整短英文词（如 4 字母 good）。
        harness.session.english_options.mixed_candidates = true;
        harness.session.english_options.minimum_prefix = 5;
        let kb = nine_key_keyboard();

        let good_pts = stroke_digits(&kb, "463");
        let res_good = harness.session.glide_with_bilingual(&kb, &good_pts, true);
        assert!(res_good.handled);
        let snap_good = harness.session.snapshot();
        assert_eq!(
            snap_good.candidates.first().map(|c| c.word.as_ref()),
            Some("good")
        );
        assert_eq!(
            snap_good.nine_key_reading, "good",
            "英文领跑时读音栏应展示英文词形而非数字串"
        );

        // 连滑第二笔英文（world）自动上屏 `good ` 并开始新英文词。
        let world_pts = stroke_digits(&kb, "96753");
        let res_world = harness.session.glide_with_bilingual(&kb, &world_pts, true);
        assert!(res_world.handled);
        assert_eq!(res_world.commit.as_deref(), Some("good "));
        assert_eq!(
            harness
                .session
                .snapshot()
                .candidates
                .first()
                .map(|c| c.word.as_ref()),
            Some("world")
        );

        // 紧接着滑中文（你好）自动上屏 `world` 并以全新空态承接中文滑行。
        let nihao_pts = stroke_digits(&kb, "6426");
        let res_cn = harness.session.glide_with_bilingual(&kb, &nihao_pts, true);
        assert!(res_cn.handled);
        assert_eq!(res_cn.commit.as_deref(), Some("world"));
        assert_eq!(
            harness
                .session
                .snapshot()
                .candidates
                .first()
                .map(|c| c.word.as_ref()),
            Some("你好")
        );
        harness.session.command(crate::Command::Cancel);

        // 即便关闭 `mixed_candidates`，显式 `bilingual = true` 仍可同时预览并滑出英文。
        harness.session.english_options.mixed_candidates = false;
        let hello_pts = stroke_digits(&kb, "4356");
        let preview = harness
            .session
            .preview_glide_with_bilingual(&kb, &hello_pts, true)
            .expect("显式双语预览应返回英文");
        assert_eq!(preview.0, "hello");
        let res_bi = harness.session.glide_with_bilingual(&kb, &hello_pts, true);
        assert!(res_bi.handled);
        assert_eq!(
            harness
                .session
                .snapshot()
                .candidates
                .first()
                .map(|c| c.word.as_ref()),
            Some("hello")
        );
    }
}
