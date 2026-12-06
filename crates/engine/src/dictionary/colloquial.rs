//! 现代汉语口语合音词条的标准读音兼容召回（对标 Gboard `DirectMappingTokenExpander`）。
//!
//! 词库中大量高频口语短语仅收录在口语合音键下（如 `zhei'bu'qu`「这不去」、`zhei'li'mei`「这里没」、
//! `song'shei`「送谁」、`nei'tian`「那天」），导致输入标准读音 `zhe'bu'qu`、`song'shui`、`na'tian` 时查不到整词。
//!
//! 为杜绝同音异字串音（例如 `na'rong` 绝不能召回 `nei'rong`「内容」），每条召回结果都必须通过汉字位核验：
//! 被替换的那个音节位置上的汉字只能是对应的口语合音本字（`这/這`、`谁/誰`、`那/哪/吶`），
//! 且仅当标准键下尚未存在同词面条目时才以标准键补入。

use std::collections::BTreeMap;

use super::pinyin::PinyinDatabase;
use super::DictRow;
use crate::format::build_table_name;
use crate::pinyin::syllables::{canonical_lattice_syllable, has_only_complete_pinyin_segments};

/// 单个标准音节在给定词长下对应的口语合音音节及允许匹配的汉字集合。
/// - `shui -> shei` 覆盖 2–6 音节：单字「水」(261 万) 远高于「谁」(54 万)，二字词如「送谁」「谁选」必须靠词表召回；
/// - `zhe -> zhei` 与 `na -> nei` 覆盖 3–6 音节：二字定指词（这个、这件、那天、哪天）在标准键下已完整收录，
///   而 `zhei` 二字表含大量临时指代组合（如「这贴」「这脚」），放进二字跨度会抬高九键伪切分路径分；
///   三字及以上习语短语（如「这不去」「这里没」「这答案」「这得看」）则是标准键真正缺失的目标。
#[inline]
fn allophone_spec(syllable: &str, syllable_count: usize) -> Option<(&'static str, &'static [char])> {
    match syllable {
        "shui" if (2..=6).contains(&syllable_count) => Some(("shei", &['谁', '誰'])),
        "zhe" if (3..=6).contains(&syllable_count) => Some(("zhei", &['这', '這'])),
        "na" if (3..=6).contains(&syllable_count) => Some(("nei", &['那', '哪', '吶'])),
        _ => None,
    }
}

/// 快速判断多音节切分是否包含可扩展的口语合音标准音节；单音节或不含目标音节时零分配直接返回 `false`。
#[inline]
pub(crate) fn has_colloquial_allophone<S: AsRef<str>>(segments: &[S]) -> bool {
    let len = segments.len();
    (2..=6).contains(&len)
        && segments
            .iter()
            .any(|seg| allophone_spec(seg.as_ref(), len).is_some())
}

/// 一条待查的口语合音扩展项。
pub(crate) struct ColloquialExpansion {
    /// 用于查库的口语合音键（如 `"zhei'bu'qu"`）。
    pub colloquial_key: String,
    /// 还原给调用方的标准读音键（如 `"zhe'bu'qu"`）。
    pub standard_key: String,
    /// 发生替换的音节下标及该位置允许的汉字列表（最多记录 2 处替换）。
    guards: [(usize, &'static [char]); 2],
    guard_len: usize,
}

impl ColloquialExpansion {
    /// 核验词库行的汉字数与替换位汉字是否匹配口语合音本字。
    pub(crate) fn accepts_value(&self, syllable_count: usize, value: &str) -> bool {
        let mut chars = value.chars();
        let mut index = 0usize;
        while let Some(ch) = chars.next() {
            if index >= syllable_count {
                return false;
            }
            for &(pos, allowed) in &self.guards[..self.guard_len] {
                if pos == index && !allowed.contains(&ch) {
                    return false;
                }
            }
            index += 1;
        }
        index == syllable_count
    }
}

fn join_replaced<S: AsRef<str>>(segments: &[S], replace: &[(usize, &str)]) -> String {
    let mut out = String::with_capacity(segments.len() * 5);
    for (idx, seg) in segments.iter().enumerate() {
        if idx > 0 {
            out.push('\'');
        }
        if let Some(&(_, alt)) = replace.iter().find(|&&(p, _)| p == idx) {
            out.push_str(alt);
        } else {
            out.push_str(seg.as_ref());
        }
    }
    out
}

/// 为一条多音节标准切分生成口语合音查询扩展（最多覆盖前 2 个合音位及其组合）。
pub(crate) fn expand_segments<S: AsRef<str>>(segments: &[S]) -> Vec<ColloquialExpansion> {
    if !has_colloquial_allophone(segments) {
        return Vec::new();
    }
    let len = segments.len();
    let mut positions: [(usize, &'static str, &'static [char]); 2] = [(0, "", &[]); 2];
    let mut pos_count = 0usize;
    for (idx, seg) in segments.iter().enumerate() {
        if let Some((alt, allowed)) = allophone_spec(seg.as_ref(), len) {
            positions[pos_count] = (idx, alt, allowed);
            pos_count += 1;
            if pos_count == 2 {
                break;
            }
        }
    }
    if pos_count == 0 {
        return Vec::new();
    }
    let standard_key = join_replaced(segments, &[]);
    let mut result = Vec::with_capacity(if pos_count == 2 { 3 } else { 1 });
    for &(idx, alt, allowed) in &positions[..pos_count] {
        result.push(ColloquialExpansion {
            colloquial_key: join_replaced(segments, &[(idx, alt)]),
            standard_key: standard_key.clone(),
            guards: [(idx, allowed), (0, &[])],
            guard_len: 1,
        });
    }
    if pos_count == 2 {
        let (i0, a0, c0) = positions[0];
        let (i1, a1, c1) = positions[1];
        result.push(ColloquialExpansion {
            colloquial_key: join_replaced(segments, &[(i0, a0), (i1, a1)]),
            standard_key,
            guards: [(i0, c0), (i1, c1)],
            guard_len: 2,
        });
    }
    result
}

/// 将口语合音查出的候选行经过汉字位核验与标准键去重后并入 `target`。
/// `span_pruning` 为 `true`（整句词格跨度查询）时，若标准键下已有权重超过合音行 4 倍的同字头主词（如 `zhe'jiao` 已有「这叫」119480），不再向词格塞入低频合音词（如「这脚」3128），避免九键长句跨切分组合膨胀挤占候选上限；全词直查为 `false` 时完整保留。
/// 返回是否新增了至少一条候选行。
pub(crate) fn merge_colloquial_rows(
    target: &mut Vec<DictRow>,
    fetched: Vec<DictRow>,
    expansions: &[ColloquialExpansion],
    syllable_count: usize,
    span_pruning: bool,
) -> bool {
    let initial_len = target.len();
    let mut added = false;
    for mut row in fetched {
        let Some(exp) = expansions
            .iter()
            .find(|exp| exp.colloquial_key == row.key)
        else {
            continue;
        };
        if !exp.accepts_value(syllable_count, &row.value) {
            continue;
        }
        if span_pruning {
            let dominated_by_standard = target[..initial_len].iter().any(|existing| {
                existing.key == exp.standard_key
                    && exp.accepts_value(syllable_count, &existing.value)
                    && existing.weight > row.weight.saturating_mul(4)
            });
            if dominated_by_standard {
                continue;
            }
        }
        let already_present = target
            .iter()
            .any(|existing| existing.key == exp.standard_key && existing.value == row.value);
        if already_present {
            continue;
        }
        row.key.clone_from(&exp.standard_key);
        target.push(row);
        added = true;
    }
    added
}

/// 在单条完整切分查询（`query_segments_keyed_flat` / `query_fixed_tail_segments_keyed_flat`）上补充口语合音精确词条；含简拼前缀或不含合音音节时零分配返回。
pub(crate) fn append_single_cut_rows(
    db: &PinyinDatabase,
    segments: &[String],
    limit: usize,
    rows: &mut Vec<DictRow>,
) {
    if !has_colloquial_allophone(segments) || !has_only_complete_pinyin_segments(segments) {
        return;
    }
    let Some(table) = build_table_name(segments) else {
        return;
    };
    let exps = expand_segments(segments);
    if exps.is_empty() {
        return;
    }
    let query_keys: Vec<&str> = exps.iter().map(|e| e.colloquial_key.as_str()).collect();
    let fetched = db.batch_rows_for_colloquial(&table, &query_keys, limit);
    if !fetched.is_empty() {
        merge_colloquial_rows(rows, fetched, &exps, segments.len(), false);
    }
}

/// 在完整音节精确批量查询结果上按需补充口语合音词条；不含目标音节时零分配返回。
pub(crate) fn append_exact_rows(
    db: &PinyinDatabase,
    segmentations: &[Vec<String>],
    limit: usize,
    rows: &mut Vec<DictRow>,
) {
    if !segmentations.iter().any(|seg| has_colloquial_allophone(seg)) {
        return;
    }
    let mut by_table: BTreeMap<String, (usize, Vec<ColloquialExpansion>)> = BTreeMap::new();
    for segments in segmentations {
        if !has_only_complete_pinyin_segments(segments) || !has_colloquial_allophone(segments) {
            continue;
        }
        let Some(table) = build_table_name(segments) else {
            continue;
        };
        let exps = expand_segments(segments);
        if !exps.is_empty() {
            let entry = by_table
                .entry(table)
                .or_insert_with(|| (segments.len(), Vec::new()));
            entry.1.extend(exps);
        }
    }
    let mut any_added = false;
    for (table, (syllables, exps)) in &by_table {
        let mut query_keys: Vec<&str> = Vec::with_capacity(exps.len());
        for exp in exps {
            if !query_keys.contains(&exp.colloquial_key.as_str()) {
                query_keys.push(exp.colloquial_key.as_str());
            }
        }
        let fetched = db.batch_rows_for_colloquial(table, &query_keys, limit);
        if !fetched.is_empty() {
            any_added |= merge_colloquial_rows(rows, fetched, exps, *syllables, false);
        }
    }
    if any_added {
        rows.sort_by_key(|row| std::cmp::Reverse(row.weight));
    }
}

/// 在词格跨度查询结果上按需补充口语合音词条；不含目标音节时零分配返回。
pub(crate) fn append_span_rows(
    db: &PinyinDatabase,
    table: &str,
    span: &[String],
    span_limit: usize,
    rows: &mut Vec<DictRow>,
) {
    let len = span.len();
    if !(2..=6).contains(&len)
        || !span
            .iter()
            .any(|s| allophone_spec(canonical_lattice_syllable(s), len).is_some())
    {
        return;
    }
    let norm_segs: Vec<&str> = span.iter().map(|s| canonical_lattice_syllable(s)).collect();
    let exps = expand_segments(&norm_segs);
    if exps.is_empty() {
        return;
    }
    let query_keys: Vec<&str> = exps.iter().map(|e| e.colloquial_key.as_str()).collect();
    let fetched = db.batch_rows_for_colloquial(table, &query_keys, span_limit);
    if !fetched.is_empty() {
        merge_colloquial_rows(rows, fetched, &exps, len, true);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn expands_zhe_shui_na_and_rejects_unrelated_homophones() {
        assert!(!has_colloquial_allophone(&["zhe"]));
        assert!(!has_colloquial_allophone(&["ni", "hao"]));
        assert!(
            !has_colloquial_allophone(&["zhe", "tie"]),
            "二字 zhe 不做合音扩展，避免临时指代组合污染九键整句切分"
        );
        assert!(has_colloquial_allophone(&["song", "shui"]));

        let zhe_exps = expand_segments(&["zhe", "bu", "qu"]);
        assert_eq!(zhe_exps.len(), 1);
        assert_eq!(zhe_exps[0].colloquial_key, "zhei'bu'qu");
        assert_eq!(zhe_exps[0].standard_key, "zhe'bu'qu");
        assert!(zhe_exps[0].accepts_value(3, "这不去"));
        assert!(!zhe_exps[0].accepts_value(3, "着不去"));

        let na_exps = expand_segments(&["na", "rong", "yi"]);
        assert_eq!(na_exps.len(), 1);
        assert_eq!(na_exps[0].colloquial_key, "nei'rong'yi");
        assert!(na_exps[0].accepts_value(3, "那容易"));
        assert!(na_exps[0].accepts_value(3, "哪容易"));
        assert!(
            !na_exps[0].accepts_value(3, "内容一"),
            "na -> nei 绝不能把「内」误召回给 na"
        );

        let mut rows = vec![DictRow {
            key: "zhe'yang'de".into(),
            value: "这样的".into(),
            weight: 4_500_000,
        }];
        let yang_exps = expand_segments(&["zhe", "yang", "de"]);
        assert!(
            !merge_colloquial_rows(
                &mut rows,
                vec![DictRow {
                    key: "zhei'yang'de".into(),
                    value: "这样的".into(),
                    weight: 8_464,
                }],
                &yang_exps,
                3,
                false,
            ),
            "标准键下已有的同词面条目不得重复追加或覆盖原权重"
        );
        assert_eq!(rows.len(), 1);
        assert_eq!(rows[0].weight, 4_500_000);

        let mut buqu_rows = Vec::new();
        let changed = merge_colloquial_rows(
            &mut buqu_rows,
            vec![DictRow {
                key: "zhei'bu'qu".into(),
                value: "这不去".into(),
                weight: 1_656,
            }],
            &zhe_exps,
            3,
            false,
        );
        assert!(changed);
        assert_eq!(buqu_rows.len(), 1);
        assert_eq!(buqu_rows[0].key, "zhe'bu'qu");
        assert_eq!(buqu_rows[0].value, "这不去");

        // 词格跨度剪枝：标准键下已有权重远超 4 倍的「这简直」(11_123 > 2_000 * 4) 时跳过次要合音，无主词或差距不大时保留。
        let mut span_rows = vec![DictRow {
            key: "zhe'jian'zhi".into(),
            value: "这简直".into(),
            weight: 40_000,
        }];
        let span_exps: Vec<_> = expand_segments(&["zhe", "jian", "zhi"])
            .into_iter()
            .chain(expand_segments(&["song", "shui"]))
            .collect();
        let span_changed = merge_colloquial_rows(
            &mut span_rows,
            vec![DictRow {
                key: "zhei'jian'zhi".into(),
                value: "这兼职".into(),
                weight: 2_000,
            }],
            &span_exps[..1],
            3,
            true,
        );
        assert!(!span_changed);
        assert_eq!(span_rows.len(), 1);

        let mut shui_rows = vec![DictRow {
            key: "song'shui".into(),
            value: "送水".into(),
            weight: 4_306,
        }];
        let shui_changed = merge_colloquial_rows(
            &mut shui_rows,
            vec![DictRow {
                key: "song'shei".into(),
                value: "送谁".into(),
                weight: 2_760,
            }],
            &span_exps[1..],
            2,
            true,
        );
        assert!(shui_changed);
        assert_eq!(shui_rows.len(), 2);
        assert_eq!(shui_rows[1].value, "送谁");
    }
}
