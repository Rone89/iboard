//! 基于已预热 64 字 ONNX KV-Cache 的两阶段轻量生成式中文续写。
//!
//! 原理：
//! 1. 第一阶段在已编码的 `cache_h` 末位上批量评估 ~90 个高频续写首字：
//!    由于单字候选不新增任何前缀节点（`prefix.rs::single_character_pages_need_no_new_node`），
//!    整个阶段运行零层 Transformer 前向、零 KV-Cache 增长，耗时 < 0.4ms。
//! 2. 第二阶段仅对得分最高的 6 个首字展开高频口语 2–3 字短语（共享 ≤ 6 个首字节点），
//!    一次批量打分即可得到上下文强相关的整词/短语续写，额外模型内存占用为 0。

use crate::OnnxScorer;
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

const TOP_STARTERS: usize = 6;
const MAX_STAGE2_PHRASES: usize = 24;
/// 单字独立续写门槛：仅在模型非常确信（概率 > e^-3.1 ≈ 4.5%）时才直接给出单字。
const STANDALONE_LOGP_FLOOR: f32 = -3.1;
/// 多字短语总分门槛（按整词总对数概率计）。
const PHRASE_TOTAL_FLOOR: f32 = -6.2;

/// 两阶段轻量生成式续写：返回按上下文匹配度降序排列的 `(候选文本, 排序分)`。
pub(crate) fn propose_next_tokens(
    scorer: &mut OnnxScorer,
    context: &str,
    limit: usize,
) -> Vec<(String, f32)> {
    if context.is_empty() || limit == 0 || !scorer.scores_prediction_pool_within_keystroke_budget() {
        return Vec::new();
    }
    let starters: Vec<&str> = STARTERS.iter().map(|&(ch, _)| ch).collect();
    let stage1 = scorer.log_probabilities(context, &starters);
    if stage1.len() != starters.len() {
        return Vec::new();
    }

    let mut ranked: Vec<(usize, f32)> = stage1
        .into_iter()
        .enumerate()
        .filter(|&(_, score)| score.is_finite() && score > -5.4)
        .collect();
    ranked.sort_by(|a, b| b.1.total_cmp(&a.1));
    ranked.truncate(TOP_STARTERS);
    if ranked.is_empty() {
        return Vec::new();
    }

    let mut proposals: Vec<(String, f32)> = Vec::with_capacity(limit + 8);
    let mut phrases: Vec<&'static str> = Vec::with_capacity(MAX_STAGE2_PHRASES);
    for &(idx, score) in &ranked {
        let (ch, expansions) = STARTERS[idx];
        if score >= STANDALONE_LOGP_FLOOR && STANDALONE_CHARS.contains(&ch) {
            proposals.push((ch.to_owned(), score));
        }
        for &phrase in expansions {
            if phrases.len() >= MAX_STAGE2_PHRASES {
                break;
            }
            if !phrases.contains(&phrase) {
                phrases.push(phrase);
            }
        }
    }

    if !phrases.is_empty() {
        let stage2 = scorer.log_probabilities(context, &phrases);
        if stage2.len() == phrases.len() {
            for (&phrase, mean_logp) in phrases.iter().zip(stage2) {
                if !mean_logp.is_finite() {
                    continue;
                }
                let chars = phrase.chars().count() as f32;
                let total = mean_logp * chars;
                if total >= PHRASE_TOTAL_FLOOR {
                    // 温和偏好完整多字口语短语（如「太好了」「没问题」），避免总被单字语气词压过。
                    let rank_score = total + 0.35 * (chars - 1.0);
                    proposals.push((phrase.to_owned(), rank_score));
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
