//! 基于已预热 64 字 ONNX KV-Cache 的两阶段开放域轻量生成式中文续写。
//!
//! 原理：
//! 1. 第一阶段在已编码的 `cache_h` 末位上批量评估全词表频次前 600 个常用汉字（并覆盖静态口语首字表）：
//!    由于单字候选不新增任何前缀节点（`prefix.rs::single_character_pages_need_no_new_node`），
//!    整个阶段运行零层 Transformer 前向、零 KV-Cache 增长，耗时 < 0.6ms。
//! 2. 第二阶段对得分最高的 6 个首字融合「静态口语短语 + 词典索引查出的高频 2–3 字真实词」（共享 ≤ 6 个首字节点），
//!    一次批量打分并按对数总分门槛严格过滤，兼顾开放域覆盖面与零生造词，额外模型内存占用为 0。

use std::collections::HashSet;
use std::sync::Arc;

use crate::{OnnxScorer, Vocabulary};
use msime_engine::ordering::CandidateScorer;

/// 第一阶段首字探测表：每个条目 `(首字, 该字开头的高频口语续写短语)`。
/// 保留常用句末语气词、高频代词、动词与口语固定搭配，既能补全长句也能在词库续写为空时给出自然下一词。
const STARTERS: &[(&str, &[&str])] = &[
    ("的", &["的话", "的确"]),
    ("了", &["了吗", "了解"]),
    ("吗", &[]),
    ("吧", &[]),
    ("呢", &[]),
    ("啊", &[]),
    ("呀", &[]),
    ("我", &["我们", "我也", "我在", "我想"]),
    ("你", &["你们", "你也", "你在", "你好"]),
    ("他", &["他们", "他也"]),
    ("她", &["她们", "她也"]),
    ("这", &["这个", "这样", "这么", "这里"]),
    ("那", &["那个", "那样", "那么", "那里"]),
    ("是", &["是的", "是不是", "什么"]),
    ("不", &["不是", "不错", "不用", "不过", "不好意思"]),
    ("没", &["没有", "没事", "没关系", "没问题"]),
    ("有", &["有点", "有空", "有时间", "有没有"]),
    ("在", &["在哪", "在干嘛", "在忙"]),
    ("要", &["要不要", "要不", "要是"]),
    ("会", &["会的", "不会"]),
    ("能", &["能不能", "能够"]),
    ("可", &["可以", "可能", "可是"]),
    ("想", &["想吃", "想去", "想问", "想你"]),
    ("去", &["去哪", "去吧", "去了"]),
    ("来", &["来了", "来吧", "来不及"]),
    ("看", &["看看", "看一下", "看见"]),
    ("说", &["说的", "说话", "说明"]),
    ("做", &["做什么", "做好"]),
    ("吃", &["吃饭", "吃东西", "吃了吗"]),
    ("喝", &["喝水", "喝点", "喝咖啡"]),
    ("买", &["买点", "买了", "买个"]),
    ("给", &["给你", "给我"]),
    ("发", &["发给", "发我", "发一下"]),
    ("问", &["问一下", "问题"]),
    ("找", &["找你", "找到"]),
    ("等", &["等一下", "等会", "等你"]),
    ("用", &["用一下", "用不着"]),
    ("开", &["开心", "开会", "开始"]),
    ("写", &["写完", "写一下"]),
    ("听", &["听说", "听见"]),
    ("见", &["见面", "见到"]),
    ("到", &["到了", "到时候", "到底"]),
    ("过", &["过来", "过去", "过会儿"]),
    ("得", &["得到", "行"]),
    ("很", &["很好", "很多", "很棒", "很开心"]),
    ("太", &["太好了", "太棒了", "太多"]),
    ("真", &["真的", "真棒", "真不错"]),
    ("好", &["好的", "好了", "好吃", "好看", "好久不见"]),
    ("大", &["大家", "大概"]),
    ("小", &["小心", "小时"]),
    ("多", &["多少", "多谢", "多吃点"]),
    ("快", &["快乐", "快点"]),
    ("新", &["新年", "新的"]),
    ("对", &["对不起", "对了", "对呀"]),
    ("别", &["别忘了", "别客气"]),
    ("都", &["都可以", "都是", "挺好"]),
    ("也", &["也是", "也可以"]),
    ("就", &["就是", "就好", "就行"]),
    ("还", &["还是", "还有", "还好"]),
    ("又", &["又是", "又来了"]),
    ("再", &["再见", "再说", "再看"]),
    ("先", &["先吃", "先睡", "先忙"]),
    ("一", &["一下", "一起", "一定", "一点"]),
    ("什", &["什么", "什么时候"]),
    ("怎", &["怎么", "怎么样", "怎么了"]),
    ("哪", &["哪里", "哪个"]),
    ("谢", &["谢谢", "谢谢你"]),
    ("晚", &["晚安", "晚上"]),
    ("早", &["早安", "早上好", "早点睡"]),
    ("加", &["加油"]),
    ("哈", &["哈哈", "哈哈哈"]),
    ("休", &["休息"]),
    ("回", &["回来", "回家", "回复"]),
    ("帮", &["帮我", "帮忙"]),
    ("麻", &["麻烦", "麻烦了"]),
    ("记", &["记得"]),
    ("喜", &["喜欢"]),
    ("辛", &["辛苦了"]),
    ("恭", &["恭喜"]),
    ("祝", &["祝你"]),
    ("生", &["生日", "生日快乐", "生活"]),
    ("差", &["差不多"]),
    ("稍", &["稍等"]),
    ("马", &["马上"]),
    ("现", &["现在"]),
    ("今", &["今天", "今晚"]),
    ("明", &["明天"]),
    ("昨", &["昨天"]),
    ("试", &["试试"]),
    ("知", &["知道"]),
    ("觉", &["觉得"]),
    ("应", &["应该"]),
    ("需", &["需要"]),
    ("已", &["已经"]),
];

/// 单字本身可直接作为自然续写上屏的集合（语气助词与高频虚词）。
const STANDALONE_CHARS: &[&str] = &[
    "的", "了", "吗", "吧", "呢", "啊", "呀", "是", "不", "在", "有", "我", "你", "他", "她",
    "这", "那", "也", "都", "就", "还", "再", "好", "对", "行",
];

const STAGE1_VOCAB_HANZI: usize = 600;
const TOP_STARTERS: usize = 6;
const MAX_OPEN_EXPANSIONS_PER_STARTER: usize = 4;
const MAX_STAGE2_PHRASES: usize = 32;
/// 虚词与高频语气单字独立续写门槛（概率 > e^-3.1 ≈ 4.5%）。
const STANDALONE_LOGP_FLOOR: f32 = -3.1;
/// 开放域实词单字（如「今天天气真」→「冷/热」）独立续写高置信门槛（概率 > e^-2.2 ≈ 11%）。
const OPEN_STANDALONE_LOGP_FLOOR: f32 = -2.2;
/// 多字短语总分门槛（按整词总对数概率计），严格剔除词典展开中的低相关词。
const PHRASE_TOTAL_FLOOR: f32 = -6.2;

fn is_cjk_hanzi(ch: char) -> bool {
    matches!(ch as u32, 0x4E00..=0x9FFF | 0x3400..=0x4DBF)
}

/// 启动加载模型时按词表频次一次性构造高频单汉字探测池（前 `STAGE1_VOCAB_HANZI` 个汉字并集静态首字表）。
pub(crate) fn build_open_starters(vocabulary: &Vocabulary) -> Arc<[String]> {
    let mut seen: HashSet<String> = HashSet::with_capacity(STAGE1_VOCAB_HANZI + STARTERS.len());
    let mut out: Vec<String> = Vec::with_capacity(STAGE1_VOCAB_HANZI + STARTERS.len());
    for ch in vocabulary.characters() {
        if out.len() >= STAGE1_VOCAB_HANZI {
            break;
        }
        if !is_cjk_hanzi(ch) {
            continue;
        }
        let s = ch.to_string();
        if seen.insert(s.clone()) {
            out.push(s);
        }
    }
    for &(starter, _) in STARTERS {
        let s = starter.to_owned();
        if seen.insert(s.clone()) {
            out.push(s);
        }
    }
    Arc::from(out)
}

fn static_expansions(ch: &str) -> &'static [&'static str] {
    STARTERS
        .iter()
        .find_map(|&(starter, expansions)| (starter == ch).then_some(expansions))
        .unwrap_or(&[])
}

/// 两阶段开放域生成式续写（无外部词典回调版本）。
pub(crate) fn propose_next_tokens(
    scorer: &mut OnnxScorer,
    context: &str,
    limit: usize,
) -> Vec<(String, f32)> {
    let mut no_expand = |_starter: &str, _max_items: usize| Vec::new();
    propose_next_tokens_with_expansions(scorer, context, limit, &mut no_expand)
}

/// 两阶段开放域生成式续写：阶段一对全词表高频首字零层打分，阶段二融合口语表与词典短词展开后一次性批打分。
pub(crate) fn propose_next_tokens_with_expansions(
    scorer: &mut OnnxScorer,
    context: &str,
    limit: usize,
    expand_starter: &mut dyn FnMut(&str, usize) -> Vec<String>,
) -> Vec<(String, f32)> {
    if context.is_empty() || limit == 0 || !scorer.scores_prediction_pool_within_keystroke_budget()
    {
        return Vec::new();
    }
    let open_starters = scorer.open_starters();
    if open_starters.is_empty() {
        return Vec::new();
    }
    let starter_refs: Vec<&str> = open_starters.iter().map(String::as_str).collect();
    let stage1 = scorer.log_probabilities(context, &starter_refs);
    if stage1.len() != starter_refs.len() {
        return Vec::new();
    }

    let mut ranked: Vec<(usize, f32)> = stage1
        .into_iter()
        .enumerate()
        .filter(|&(_, score)| score.is_finite() && score > -5.2)
        .collect();
    ranked.sort_by(|a, b| b.1.total_cmp(&a.1));
    ranked.truncate(TOP_STARTERS);
    if ranked.is_empty() {
        return Vec::new();
    }

    let mut proposals: Vec<(String, f32)> = Vec::with_capacity(limit + 8);
    let mut phrases: Vec<String> = Vec::with_capacity(MAX_STAGE2_PHRASES);
    let mut seen_phrases: HashSet<String> = HashSet::with_capacity(MAX_STAGE2_PHRASES * 2);

    for &(idx, score) in &ranked {
        let ch = open_starters[idx].as_str();
        let allow_standalone = (STANDALONE_CHARS.contains(&ch) && score >= STANDALONE_LOGP_FLOOR)
            || score >= OPEN_STANDALONE_LOGP_FLOOR;
        if allow_standalone {
            proposals.push((ch.to_owned(), score));
        }
        for &phrase in static_expansions(ch) {
            if phrases.len() >= MAX_STAGE2_PHRASES {
                break;
            }
            if seen_phrases.insert(phrase.to_owned()) {
                phrases.push(phrase.to_owned());
            }
        }
        if phrases.len() < MAX_STAGE2_PHRASES {
            for word in expand_starter(ch, MAX_OPEN_EXPANSIONS_PER_STARTER) {
                if phrases.len() >= MAX_STAGE2_PHRASES {
                    break;
                }
                if word.chars().count() >= 2 && seen_phrases.insert(word.clone()) {
                    phrases.push(word);
                }
            }
        }
    }

    if !phrases.is_empty() {
        let phrase_refs: Vec<&str> = phrases.iter().map(String::as_str).collect();
        let stage2 = scorer.log_probabilities(context, &phrase_refs);
        if stage2.len() == phrases.len() {
            for (phrase, mean_logp) in phrases.into_iter().zip(stage2) {
                if !mean_logp.is_finite() {
                    continue;
                }
                let chars = phrase.chars().count() as f32;
                let total = mean_logp * chars;
                if total >= PHRASE_TOTAL_FLOOR {
                    // 温和偏好完整多字短语（如「太好了」「火锅」「没问题」），避免总被单字语气词压过。
                    let rank_score = total + 0.35 * (chars - 1.0);
                    proposals.push((phrase, rank_score));
                }
            }
        }
    }

    proposals.sort_by(|a, b| b.1.total_cmp(&a.1).then_with(|| a.0.cmp(&b.0)));
    let mut deduped: Vec<(String, f32)> = Vec::with_capacity(limit);
    for (text, score) in proposals {
        if deduped.len() >= limit {
            break;
        }
        if !deduped.iter().any(|(existing, _)| existing == &text) {
            deduped.push((text, score));
        }
    }
    deduped
}
