//! 上下文短语到 Emoji 的轻量离线推荐表（< 15 KB，零磁盘 I/O、零模型内存）。
//!
//! 仅在用户开启 `mixed_candidates && expressive.emoji_candidates` 时挂在联想候选尾部，
//! 绝不抢占个人习惯行或高概率文本续写，也不改变任何默认设置。

/// 中文高频情感/场景后缀 -> 推荐 Emoji（按语义贴合度排序）。
const ZH_SUFFIX_EMOJIS: &[(&str, &[&str])] = &[
    // 祝福与节日
    ("生日快乐", &["🎂", "🎉"]),
    ("生日", &["🎂", "🎉"]),
    ("新年快乐", &["🧧", "🎉"]),
    ("新年", &["🧧", "🎉"]),
    ("圣诞快乐", &["🎄", "🎅"]),
    ("中秋快乐", &["🥮", "🌕"]),
    ("恭喜发财", &["🧧", "🎉"]),
    ("一路顺风", &["✈️", "🙏"]),
    ("早日康复", &["💪", "🙏"]),
    ("祝你好运", &["🍀", "🎉"]),
    // 情绪与大笑
    ("哈哈哈哈", &["😂", "🤣"]),
    ("哈哈哈", &["😂", "🤣"]),
    ("哈哈", &["😂", "😄"]),
    ("笑死", &["🤣", "😂"]),
    ("太好笑", &["😂", "🤣"]),
    ("搞笑", &["😂"]),
    ("好开心", &["😊", "🎉"]),
    ("真开心", &["😊", "🎉"]),
    ("开心", &["😊"]),
    ("高兴", &["😊"]),
    ("快乐", &["😄"]),
    ("太好了", &["🎉", "🙌"]),
    ("太棒了", &["🎉", "👍"]),
    ("真棒", &["👍", "🎉"]),
    ("恭喜", &["🎉", "👏"]),
    ("鼓掌", &["👏"]),
    // 表达爱意与感谢
    ("爱你", &["❤️", "🥰"]),
    ("喜欢你", &["❤️", "🥰"]),
    ("么么哒", &["😘", "❤️"]),
    ("抱抱", &["🤗"]),
    ("比心", &["🫶", "❤️"]),
    ("谢谢", &["🙏", "😊"]),
    ("多谢", &["🙏"]),
    ("感谢", &["🙏"]),
    ("辛苦了", &["🙏", "💪"]),
    ("麻烦了", &["🙏"]),
    ("拜托", &["🙏"]),
    ("保佑", &["🙏"]),
    // 鼓励与赞美
    ("加油", &["💪", "🔥"]),
    ("冲鸭", &["💪", "🔥"]),
    ("厉害", &["👍", "🔥"]),
    ("太强了", &["👍", "🔥"]),
    ("优秀", &["👍", "👏"]),
    ("点赞", &["👍"]),
    ("赞", &["👍"]),
    ("好的", &["👌"]),
    ("没问题", &["👌", "👍"]),
    ("收到", &["👌"]),
    // 负向情绪与道歉
    ("哭了", &["😭"]),
    ("想哭", &["😭", "🥺"]),
    ("难过", &["😢", "🫂"]),
    ("伤心", &["😢"]),
    ("委屈", &["🥺"]),
    ("生气", &["😤", "😠"]),
    ("气死了", &["😤", "💢"]),
    ("无语", &["😑", "🙄"]),
    ("崩溃", &["😫", "🤯"]),
    ("震惊", &["😱"]),
    ("惊讶", &["😮"]),
    ("吓死", &["😱"]),
    ("对不起", &["🙇", "🙏"]),
    ("不好意思", &["😅", "🙏"]),
    ("抱歉", &["🙇", "🙏"]),
    ("尴尬", &["😅"]),
    ("汗", &["😅"]),
    ("思考", &["🤔"]),
    ("想想", &["🤔"]),
    // 问候与作息
    ("晚安", &["🌙", "😴"]),
    ("早安", &["☀️", "🌅"]),
    ("早上好", &["☀️", "😊"]),
    ("下午好", &["☀️"]),
    ("晚上好", &["🌙"]),
    ("拜拜", &["👋"]),
    ("再见", &["👋"]),
    ("睡觉", &["😴", "🌙"]),
    ("困了", &["😴"]),
    ("熬夜", &["🦉", "😴"]),
    // 饮食与生活
    ("吃饭", &["🍚", "🍽️"]),
    ("干饭", &["🍚", "😋"]),
    ("饿了", &["😋", "🍜"]),
    ("好吃", &["😋", "👍"]),
    ("火锅", &["🍲"]),
    ("烧烤", &["🍢", "🔥"]),
    ("奶茶", &["🧋"]),
    ("咖啡", &["☕"]),
    ("喝酒", &["🍻"]),
    ("干杯", &["🍻"]),
    ("蛋糕", &["🎂"]),
    ("喝茶", &["🍵"]),
    ("拉面", &["🍜"]),
    ("寿司", &["🍣"]),
    ("披萨", &["🍕"]),
    ("汉堡", &["🍔"]),
    ("猫咪", &["🐱"]),
    ("狗狗", &["🐶"]),
    // 天气、出行与工作
    ("下雨", &["🌧️", "☔"]),
    ("下雪", &["❄️", "⛄"]),
    ("太热", &["🥵", "☀️"]),
    ("好冷", &["🥶", "❄️"]),
    ("坐飞机", &["✈️"]),
    ("旅行", &["✈️", "🧳"]),
    ("旅游", &["✈️", "📸"]),
    ("拍照", &["📸"]),
    ("跑步", &["🏃"]),
    ("健身", &["💪", "🏋️"]),
    ("加班", &["💻", "😫"]),
    ("开会", &["📅", "💻"]),
    ("下班", &["🎉", "🏃"]),
    ("放假", &["🎉", "🏖️"]),
    ("礼物", &["🎁"]),
    ("红包", &["🧧"]),
    ("音乐", &["🎵"]),
    ("电影", &["🎬"]),
    ("游戏", &["🎮"]),
];

/// 英文高频短语/词尾 -> 推荐 Emoji（大小写不敏感，按完整词边界匹配）。
const EN_PHRASE_EMOJIS: &[(&str, &[&str])] = &[
    ("happy birthday", &["🎂", "🎉"]),
    ("good morning", &["☀️", "😊"]),
    ("good night", &["🌙", "😴"]),
    ("thank you", &["🙏", "😊"]),
    ("sounds good", &["👍", "👌"]),
    ("love you", &["❤️", "🥰"]),
    ("miss you", &["🥺", "❤️"]),
    ("see you", &["👋"]),
    ("no problem", &["👌", "👍"]),
    ("good luck", &["🍀", "💪"]),
    ("congrats", &["🎉", "👏"]),
    ("congratulations", &["🎉", "👏"]),
    ("thanks", &["🙏"]),
    ("sorry", &["😅", "🙏"]),
    ("haha", &["😂"]),
    ("lmao", &["🤣"]),
    ("lol", &["😂"]),
    ("coffee", &["☕"]),
    ("pizza", &["🍕"]),
    ("awesome", &["🔥", "👍"]),
    ("fire", &["🔥"]),
    ("bye", &["👋"]),
];

/// 中文句末可安全剥离的语气助词，便于识别「去吃火锅了」「今天过生日呀」等口语句尾。
fn is_zh_trailing_particle(c: char) -> bool {
    matches!(
        c,
        '了' | '啊' | '呀' | '呢' | '吧' | '哦' | '喔' | '哈' | '啦' | '嘛' | '呐' | '咯' | '的'
            | '呗' | '哟' | '呦' | '哒'
    )
}

/// 句末常见标点与空白。
fn is_trailing_punctuation(c: char) -> bool {
    c.is_whitespace()
        || matches!(
            c,
            '!' | '！' | '?' | '？' | '.' | '。' | ',' | '，' | '~' | '～' | '…' | '、' | ';' | '；'
        )
}

/// 在给定文本上寻找最长中文精确后缀匹配。
fn match_zh_exact_suffix(text: &str) -> Option<&'static [&'static str]> {
    let mut best: Option<(usize, &'static [&'static str])> = None;
    for &(suffix, emojis) in ZH_SUFFIX_EMOJIS {
        if text.ends_with(suffix) {
            let len = suffix.len();
            if best.is_none_or(|(best_len, _)| len > best_len) {
                best = Some((len, emojis));
            }
        }
    }
    best.map(|(_, emojis)| emojis)
}

/// 在末尾 6 字滑动窗口内寻找最贴近句尾的高置信多字中文关键词（至少 2 字，防单字误触发）。
fn match_zh_sliding_window(text: &str) -> Option<&'static [&'static str]> {
    const WINDOW_CHARS: usize = 6;
    let total_chars = text.chars().count();
    let start_char = total_chars.saturating_sub(WINDOW_CHARS);
    let window_start = text
        .char_indices()
        .nth(start_char)
        .map_or(0, |(byte_idx, _)| byte_idx);
    let window = &text[window_start..];
    // 评分优先更贴近窗口末尾（end 字节位越大越好），同位置取最长关键词。
    let mut best: Option<(usize, usize, &'static [&'static str])> = None;
    for &(keyword, emojis) in ZH_SUFFIX_EMOJIS {
        if keyword.chars().count() < 2 {
            continue;
        }
        if let Some(pos) = window.rfind(keyword) {
            let end = pos + keyword.len();
            let len = keyword.len();
            if best.is_none_or(|(best_end, best_len, _)| {
                end > best_end || (end == best_end && len > best_len)
            }) {
                best = Some((end, len, emojis));
            }
        }
    }
    best.map(|(_, _, emojis)| emojis)
}

/// 按上文末尾短语推荐最多 `limit` 个高贴合 Emoji；
/// 依次尝试精确后缀、去标点后缀、去句末语气词后缀与末尾 6 字滑动窗口匹配，无命中返回空表。
pub fn suggest_context_emojis(context: &str, limit: usize) -> Vec<&'static str> {
    let trimmed = context.trim_end();
    if trimmed.is_empty() || limit == 0 {
        return Vec::new();
    }
    let mut out: Vec<&'static str> = Vec::with_capacity(limit.min(3));
    let mut push_unique = |emoji: &'static str| {
        if out.len() < limit && !out.contains(&emoji) {
            out.push(emoji);
        }
    };

    // 1. 中文匹配：先原始精确后缀（保证「太棒了」「哈哈」等含助词/叠字短语最先命中），
    //    再剥离句末标点与语气助词做后缀匹配，最后在末尾 6 字窗口内检索多字场景词。
    let punct_trimmed = trimmed.trim_end_matches(is_trailing_punctuation);
    let particle_trimmed = punct_trimmed.trim_end_matches(is_zh_trailing_particle);
    let zh_hit = match_zh_exact_suffix(trimmed)
        .or_else(|| (!punct_trimmed.is_empty()).then(|| match_zh_exact_suffix(punct_trimmed)).flatten())
        .or_else(|| {
            (!particle_trimmed.is_empty())
                .then(|| match_zh_exact_suffix(particle_trimmed))
                .flatten()
        })
        .or_else(|| {
            (!particle_trimmed.is_empty())
                .then(|| match_zh_sliding_window(particle_trimmed))
                .flatten()
        });
    if let Some(emojis) = zh_hit {
        for &emoji in emojis {
            push_unique(emoji);
        }
        return out;
    }

    // 2. 英文词边界匹配（忽略末尾常见标点）。
    let ascii_tail = trimmed
        .trim_end_matches(|c: char| matches!(c, '!' | '.' | '?' | ',' | '~' | ';' | ' '))
        .to_ascii_lowercase();
    let mut best_en: Option<(usize, &'static [&'static str])> = None;
    for &(phrase, emojis) in EN_PHRASE_EMOJIS {
        if let Some(prefix) = ascii_tail.strip_suffix(phrase) {
            let at_boundary = prefix.is_empty()
                || prefix
                    .as_bytes()
                    .last()
                    .is_some_and(|b| !b.is_ascii_alphanumeric());
            if at_boundary && best_en.is_none_or(|(best_len, _)| phrase.len() > best_len) {
                best_en = Some((phrase.len(), emojis));
            }
        }
    }
    if let Some((_, emojis)) = best_en {
        for &emoji in emojis {
            push_unique(emoji);
        }
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn chinese_suffix_prefers_longest_specific_phrase() {
        assert_eq!(suggest_context_emojis("祝你生日快乐", 2), vec!["🎂", "🎉"]);
        assert_eq!(suggest_context_emojis("明天晚安", 2), vec!["🌙", "😴"]);
        assert_eq!(suggest_context_emojis("哈哈哈哈", 2), vec!["😂", "🤣"]);
        assert_eq!(suggest_context_emojis("今天吃火锅", 2), vec!["🍲"]);
        assert!(suggest_context_emojis("这是一个普通句子", 2).is_empty());
    }

    #[test]
    fn chinese_sliding_window_handles_particles_punctuation_and_short_clauses() {
        assert_eq!(suggest_context_emojis("今晚去吃火锅了！", 2), vec!["🍲"]);
        assert_eq!(suggest_context_emojis("今天过生日呀~", 2), vec!["🎂", "🎉"]);
        assert_eq!(suggest_context_emojis("去买杯奶茶喝", 2), vec!["🧋"]);
        assert_eq!(suggest_context_emojis("好开心啊！", 2), vec!["😊", "🎉"]);
        // 超过 6 字窗口的远端历史词不再滞后误触发
        assert!(suggest_context_emojis("昨天吃火锅后来一直在家里看书", 2).is_empty());
        // 单字关键词（如「赞」「汗」）不在滑动窗口中误触发
        assert!(suggest_context_emojis("我出了一身汗水", 2).is_empty());
    }

    #[test]
    fn english_phrase_respects_word_boundaries() {
        assert_eq!(suggest_context_emojis("Happy birthday!", 2), vec!["🎂", "🎉"]);
        assert_eq!(suggest_context_emojis("Sounds good", 2), vec!["👍", "👌"]);
        // 非词边界不能误命中（`fire` 不应命中 `campfires` 或 `misfire`）。
        assert!(suggest_context_emojis("misfire", 2).is_empty());
    }
}
