//! 移动端英文触点空间替换代价、上下文 Bigram/Trigram 消歧与下一词预测。
//!
//! 全部查表与几何计算均为无锁纯函数、零外部模型依赖，内存占用低于 20 KB。

/// 返回小写 ASCII 字母在标准 QWERTY 键宽坐标系中的键心 `(x, y)`。
/// 第 0 行 `qwertyuiop` `y=0`，第 1 行 `asdfghjkl` `y=1, x+0.5`，第 2 行 `zxcvbnm` `y=2, x+1.5`。
#[inline]
pub(crate) fn qwerty_key_center(byte: u8) -> Option<(f64, f64)> {
    let lower = byte.to_ascii_lowercase();
    for (row, (letters, offset)) in [
        (b"qwertyuiop".as_slice(), 0.0_f64),
        (b"asdfghjkl".as_slice(), 0.5_f64),
        (b"zxcvbnm".as_slice(), 1.5_f64),
    ]
    .into_iter()
    .enumerate()
    {
        if let Some(col) = letters.iter().position(|&k| k == lower) {
            return Some((col as f64 + offset, row as f64));
        }
    }
    None
}

/// 根据键内归一化落点偏移 `(dx, dy)`（相对于所按键中心、以自身键宽/键高为单位）调整邻键替换代价。
///
/// - 无触点或触点正好落在键心 `(0, 0)` 时严格返回 `default_cost`，保证无触点路径与原规则零回归。
/// - 触点贴近目标邻键（如按 `i` 时偏右侧贴近 `o`）时最低降至 `0.42 × default_cost`；
/// - 触点偏向反方向时最高升至 `1.45 × default_cost`，避免把明确偏左的按键错纠到右侧邻键。
pub(crate) fn english_touch_sub_cost(
    typed: u8,
    cand: u8,
    touch: Option<(f32, f32)>,
    default_cost: f64,
) -> f64 {
    let Some((dx_raw, dy_raw)) = touch else {
        return default_cost;
    };
    if typed.eq_ignore_ascii_case(&cand) || !dx_raw.is_finite() || !dy_raw.is_finite() {
        return default_cost;
    }
    let (Some((tx, ty)), Some((cx, cy))) = (qwerty_key_center(typed), qwerty_key_center(cand))
    else {
        return default_cost;
    };
    let dx_nom = cx - tx;
    let dy_nom = cy - ty;
    // 只对物理邻键启用空间几何缩放；远距元音互换等拼写纠错保持默认代价。
    if dx_nom.abs() > 1.55 || dy_nom.abs() > 1.05 {
        return default_cost;
    }
    // 垂直行距略高于水平列距，使用温和的各向异性系数 1.12。
    const Y_SCALE: f64 = 1.12;
    let d_nom = dx_nom.hypot(dy_nom * Y_SCALE);
    if d_nom <= 1e-6 {
        return default_cost;
    }
    let dx = f64::from(dx_raw).clamp(-0.75, 0.75);
    let dy = f64::from(dy_raw).clamp(-0.75, 0.75);
    let d_cand = (cx - (tx + dx)).hypot((cy - (ty + dy)) * Y_SCALE);
    let ratio = d_cand / d_nom;
    let factor = (0.35 + 0.65 * ratio * ratio).clamp(0.42, 1.45);
    default_cost * factor
}

/// 高频英文三元上下文 `(prev2, prev) -> 候选后续词`（按自然对话概率降序）。
const TRIGRAMS: &[((&str, &str), &[&str])] = &[
    (("thank", "you"), &["so", "very", "for", "too", "again"]),
    (("thanks", "so"), &["much"]),
    (("thanks", "for"), &["the", "your", "letting", "helping", "sharing"]),
    (("how", "are"), &["you", "things", "we", "they"]),
    (("how", "do"), &["you", "we", "I"]),
    (("how", "about"), &["you", "this", "tomorrow", "we", "that"]),
    (("how", "much"), &["is", "does", "time", "do", "longer"]),
    (("let", "me"), &["know", "see", "check", "help", "try"]),
    (("please", "let"), &["me", "us", "him", "her", "them"]),
    (("looking", "forward"), &["to"]),
    (("forward", "to"), &["seeing", "hearing", "it", "the", "working"]),
    (("as", "soon"), &["as"]),
    (("soon", "as"), &["possible", "I", "we", "you"]),
    (("have", "a"), &["good", "great", "nice", "quick", "look"]),
    (("see", "you"), &["soon", "later", "tomorrow", "there", "then"]),
    (("talk", "to"), &["you", "me", "him", "her", "them"]),
    (("nice", "to"), &["meet", "see", "hear", "have"]),
    (("good", "to"), &["know", "see", "hear", "go"]),
    (("happy", "to"), &["help", "see", "hear", "join"]),
    (("sorry", "for"), &["the", "my", "being", "that"]),
    (("sorry", "about"), &["that", "the", "this"]),
    (("by", "the"), &["way", "end", "time"]),
    (("of", "course"), &["I", "not", "it", "we", "you"]),
    (("a", "lot"), &["of"]),
    (("lot", "of"), &["people", "time", "work", "things", "fun"]),
    (("no", "problem"), &["at", "I", "thanks", "see"]),
    (("sounds", "good"), &["to", "thanks", "see", "I'll"]),
    (("on", "the"), &["way", "phone", "other", "same", "list"]),
    (("on", "my"), &["way", "phone", "own", "side"]),
    (("in", "the"), &["morning", "same", "next", "future", "office"]),
    (("at", "the"), &["moment", "same", "end", "office", "time"]),
    (("for", "the"), &["update", "info", "delay", "first", "help"]),
    (("from", "the"), &["start", "team", "app", "other", "same"]),
    (("to", "the"), &["team", "office", "next", "point", "same"]),
    (("going", "to"), &["be", "do", "go", "have", "get"]),
    (("want", "to"), &["be", "go", "do", "see", "know"]),
    (("need", "to"), &["be", "do", "get", "check", "make"]),
    (("have", "to"), &["be", "go", "do", "check", "wait"]),
    (("would", "like"), &["to"]),
    (("like", "to"), &["see", "know", "go", "have", "join"]),
    (("able", "to"), &["get", "make", "do", "see", "join"]),
    (("try", "to"), &["get", "make", "find", "fix", "do"]),
    (("feel", "free"), &["to"]),
    (("make", "sure"), &["to", "you", "it", "that", "we"]),
    (("not", "sure"), &["if", "about", "what", "when", "how"]),
    (("right", "now"), &["I", "and", "but", "so"]),
    (("just", "a"), &["quick", "few", "little", "bit", "moment"]),
    (("can", "you"), &["please", "send", "help", "check", "let"]),
    (("could", "you"), &["please", "send", "help", "check", "let"]),
    (("do", "you"), &["want", "have", "know", "think", "need"]),
    (("are", "you"), &["going", "free", "sure", "okay", "ready"]),
    (("did", "you"), &["get", "see", "have", "find", "know"]),
    (("will", "you"), &["be", "come", "have", "go", "join"]),
    (("what", "is"), &["the", "your", "this", "that", "it"]),
    (("what", "do"), &["you", "we", "they"]),
    (("where", "are"), &["you", "we", "they"]),
    (("when", "are"), &["you", "we", "they"]),
    (("i", "am"), &["not", "so", "going", "in", "here"]),
    (("i", "have"), &["a", "to", "been", "no", "some"]),
    (("i", "want"), &["to", "a", "it", "some"]),
    (("i", "think"), &["it", "we", "that", "so", "you"]),
    (("i", "will"), &["be", "send", "let", "check", "do"]),
    (("i", "can"), &["do", "help", "send", "make", "check"]),
    (("i", "don't"), &["know", "think", "want", "have", "need"]),
    (("i", "didn't"), &["know", "see", "get", "mean", "have"]),
    (("i", "would"), &["like", "love", "be", "say", "prefer"]),
    (("i'm", "not"), &["sure", "going", "in", "available", "done"]),
    (("i'm", "on"), &["my", "the", "it"]),
    (("we", "can"), &["do", "meet", "check", "talk", "start"]),
    (("we", "need"), &["to", "a", "more", "some"]),
    (("you", "can"), &["use", "see", "check", "find", "do"]),
    (("you", "are"), &["welcome", "right", "so", "doing", "the"]),
    (("more", "than"), &["a", "one", "enough", "happy", "two"]),
    (("better", "than"), &["before", "expected", "nothing", "that"]),
    (("other", "than"), &["that", "the", "this"]),
];

/// 高频英文二元上下文 `prev -> 候选后续词`（按自然对话概率降序）。
const BIGRAMS: &[(&str, &[&str])] = &[
    ("i", &["am", "have", "think", "will", "want", "can"]),
    ("i'm", &["not", "so", "on", "going", "in", "good"]),
    ("i'll", &["be", "send", "check", "let", "do", "get"]),
    ("i've", &["been", "got", "already", "seen", "had"]),
    ("i'd", &["like", "love", "rather", "be"]),
    ("you", &["are", "can", "have", "want", "know", "need"]),
    ("you're", &["welcome", "right", "so", "going", "the"]),
    ("you'll", &["be", "need", "get", "see", "have"]),
    ("we", &["are", "can", "have", "need", "will", "should"]),
    ("we're", &["going", "not", "all", "ready", "in"]),
    ("we'll", &["be", "see", "do", "get", "have"]),
    ("they", &["are", "have", "will", "can", "were", "said"]),
    ("they're", &["not", "going", "all", "here", "good"]),
    ("he", &["is", "was", "has", "will", "said", "can"]),
    ("she", &["is", "was", "has", "will", "said", "can"]),
    ("it", &["is", "was", "will", "would", "looks", "works"]),
    ("it's", &["a", "not", "been", "so", "good", "fine"]),
    ("this", &["is", "was", "morning", "week", "time", "one"]),
    ("that", &["is", "was", "would", "sounds", "makes", "will"]),
    ("that's", &["a", "great", "good", "fine", "why", "true"]),
    ("there", &["is", "are", "was", "were", "will", "should"]),
    ("there's", &["a", "no", "nothing", "one", "still"]),
    ("here", &["is", "are", "we", "you", "for"]),
    ("here's", &["the", "a", "my", "what"]),
    ("what", &["is", "are", "do", "about", "a", "time"]),
    ("what's", &["up", "the", "going", "new", "your"]),
    ("where", &["are", "is", "do", "did", "we", "you"]),
    ("when", &["are", "is", "do", "did", "we", "you"]),
    ("why", &["not", "is", "are", "do", "did"]),
    ("who", &["is", "are", "was", "else", "knows"]),
    ("how", &["are", "do", "about", "much", "is", "long"]),
    ("thank", &["you", "god"]),
    ("thanks", &["for", "so", "a", "again", "everyone"]),
    ("please", &["let", "send", "check", "see", "note", "help"]),
    ("sorry", &["for", "about", "to", "I", "that"]),
    ("hello", &["everyone", "there", "world", "all"]),
    ("hi", &["there", "everyone", "all", "team"]),
    ("hey", &["there", "everyone", "how", "man", "guys"]),
    ("good", &["morning", "night", "afternoon", "evening", "idea", "luck"]),
    ("great", &["job", "idea", "work", "thanks", "to"]),
    ("nice", &["to", "work", "job", "day", "one"]),
    ("happy", &["birthday", "to", "new", "with", "about"]),
    ("see", &["you", "if", "what", "the", "it", "below"]),
    ("let", &["me", "us", "him", "her", "them", "it"]),
    ("let's", &["go", "do", "see", "meet", "try", "get"]),
    ("looking", &["forward", "for", "at", "good", "great"]),
    ("talk", &["to", "about", "soon", "later"]),
    ("go", &["to", "ahead", "back", "there", "home", "out"]),
    ("going", &["to", "on", "out", "back", "home", "there"]),
    ("come", &["from", "to", "back", "over", "here", "in"]),
    ("coming", &["from", "to", "back", "soon", "over"]),
    ("get", &["the", "a", "back", "it", "to", "some"]),
    ("got", &["it", "a", "the", "to", "some", "back"]),
    ("make", &["sure", "it", "a", "sense", "the"]),
    ("take", &["a", "care", "the", "it", "some", "time"]),
    ("give", &["me", "you", "us", "it", "a", "him"]),
    ("use", &["the", "this", "it", "a", "their", "your"]),
    ("send", &["me", "you", "it", "the", "over", "a"]),
    ("check", &["out", "the", "it", "if", "with", "your"]),
    ("know", &["if", "what", "that", "how", "when", "where"]),
    ("think", &["it", "we", "that", "so", "you", "about"]),
    ("want", &["to", "a", "it", "some", "more", "you"]),
    ("need", &["to", "a", "some", "more", "help", "the"]),
    ("have", &["a", "to", "been", "some", "no", "the"]),
    ("has", &["been", "a", "to", "the", "not"]),
    ("had", &["a", "to", "been", "some", "the"]),
    ("can", &["you", "be", "do", "we", "help", "get"]),
    ("can't", &["wait", "believe", "do", "find", "make", "get"]),
    ("could", &["you", "be", "have", "do", "not"]),
    ("couldn't", &["be", "find", "get", "make", "do"]),
    ("would", &["be", "like", "you", "love", "have", "not"]),
    ("wouldn't", &["be", "have", "mind", "want"]),
    ("should", &["be", "we", "have", "do", "not", "get"]),
    ("shouldn't", &["be", "have", "take"]),
    ("will", &["be", "have", "do", "get", "send", "let"]),
    ("won't", &["be", "have", "work", "let", "take"]),
    ("do", &["you", "not", "it", "that", "we", "this"]),
    ("don't", &["know", "think", "worry", "want", "have", "forget"]),
    ("does", &["it", "that", "not", "this", "anyone"]),
    ("doesn't", &["work", "matter", "make", "have", "look"]),
    ("did", &["you", "not", "it", "that", "we"]),
    ("didn't", &["know", "see", "get", "have", "mean", "work"]),
    ("is", &["a", "the", "not", "it", "that", "this"]),
    ("isn't", &["it", "that", "a", "this", "working"]),
    ("are", &["you", "we", "the", "they", "not", "there"]),
    ("aren't", &["you", "they", "we", "going"]),
    ("was", &["a", "the", "not", "just", "thinking", "going"]),
    ("were", &["you", "not", "in", "the", "going", "there"]),
    ("be", &["there", "able", "sure", "back", "a", "the"]),
    ("been", &["a", "working", "busy", "there", "trying"]),
    ("to", &["be", "the", "do", "see", "get", "go"]),
    ("in", &["the", "a", "my", "this", "time", "touch"]),
    ("on", &["the", "my", "it", "a", "time", "this"]),
    ("at", &["the", "all", "least", "work", "home", "this"]),
    ("for", &["the", "a", "you", "me", "your", "this"]),
    ("from", &["the", "my", "here", "you", "home", "work"]),
    ("with", &["the", "you", "me", "a", "this", "my"]),
    ("about", &["the", "it", "this", "that", "you", "to"]),
    ("of", &["the", "course", "a", "this", "that", "my"]),
    ("by", &["the", "way", "tomorrow", "then", "now"]),
    ("as", &["soon", "well", "a", "the", "much"]),
    ("into", &["the", "a", "it", "this"]),
    ("out", &["of", "the", "there", "for", "to"]),
    ("up", &["to", "with", "the", "for", "on", "in"]),
    ("back", &["to", "in", "home", "soon", "on", "from"]),
    ("over", &["there", "the", "here", "to", "it"]),
    ("the", &["same", "best", "first", "next", "new", "other"]),
    ("a", &["good", "lot", "few", "great", "little", "new"]),
    ("an", &["update", "email", "hour", "idea", "issue"]),
    ("my", &["way", "phone", "best", "name", "friend", "work"]),
    ("your", &["time", "help", "email", "message", "work", "turn"]),
    ("our", &["team", "meeting", "plan", "best", "next"]),
    ("their", &["own", "team", "work", "way", "time"]),
    ("more", &["than", "information", "time", "about", "details"]),
    ("better", &["than", "to", "now", "soon"]),
    ("rather", &["than", "not", "do", "be"]),
    ("other", &["than", "hand", "side", "day", "one"]),
    ("very", &["much", "good", "nice", "soon", "well"]),
    ("so", &["much", "far", "good", "sorry", "I", "we"]),
    ("too", &["much", "many", "late", "bad", "long"]),
    ("just", &["a", "wanted", "got", "now", "in", "let"]),
    ("also", &["have", "need", "want", "check", "let"]),
    ("still", &["working", "in", "have", "waiting", "not", "here"]),
    ("already", &["have", "done", "sent", "know", "got"]),
    ("really", &["good", "appreciate", "like", "nice", "need"]),
    ("not", &["sure", "yet", "a", "going", "the", "really"]),
    ("no", &["problem", "worries", "way", "one", "need"]),
    ("yes", &["I", "please", "that", "it", "we"]),
    ("sure", &["thing", "I", "no", "we", "that"]),
    ("okay", &["thanks", "sounds", "I'll", "got", "see"]),
    ("ok", &["thanks", "sounds", "got", "cool", "see"]),
    ("if", &["you", "it", "we", "there", "I", "possible"]),
    ("because", &["of", "I", "it", "the", "we", "they"]),
    ("but", &["I", "it", "we", "not", "the", "that"]),
    ("and", &["I", "the", "then", "also", "we", "you"]),
    ("or", &["not", "something", "we", "you", "the"]),
    ("then", &["we", "I", "you", "it", "let"]),
    ("than", &["the", "that", "before", "expected", "a"]),
    ("feel", &["free", "like", "good", "better"]),
    ("sounds", &["good", "great", "like", "fine"]),
    ("looks", &["good", "great", "like", "fine"]),
    ("fill", &["out", "in", "the", "form"]),
    ("right", &["now", "here", "there", "away"]),
    ("next", &["week", "time", "month", "year", "step"]),
    ("last", &["week", "night", "time", "month", "year"]),
    ("every", &["day", "time", "single", "one", "week"]),
    ("any", &["questions", "time", "updates", "idea", "other"]),
    ("some", &["time", "more", "of", "people", "things"]),
    ("all", &["the", "good", "set", "right", "of"]),
];

fn lookup_trigram(prev2: &str, prev: &str) -> Option<&'static [&'static str]> {
    let p2 = prev2.to_ascii_lowercase();
    let p1 = prev.to_ascii_lowercase();
    TRIGRAMS
        .iter()
        .find(|((a, b), _)| *a == p2 && *b == p1)
        .map(|(_, list)| *list)
}

fn lookup_bigram(prev: &str) -> Option<&'static [&'static str]> {
    let p1 = prev.to_ascii_lowercase();
    BIGRAMS
        .iter()
        .find(|(a, _)| *a == p1)
        .map(|(_, list)| *list)
}

/// 根据前一个词（及可选再前一个词）预测后续英文词，最多返回 `limit` 条。
pub(crate) fn english_next_words(
    prev: &str,
    prev2: Option<&str>,
    limit: usize,
) -> Vec<&'static str> {
    if prev.is_empty() || limit == 0 {
        return Vec::new();
    }
    let mut out: Vec<&'static str> = Vec::with_capacity(limit.min(8));
    let mut push_unique = |word: &'static str| {
        if out.len() < limit
            && !out
                .iter()
                .any(|existing| existing.eq_ignore_ascii_case(word))
        {
            out.push(word);
        }
    };
    if let Some(p2) = prev2.filter(|s| !s.is_empty()) {
        if let Some(list) = lookup_trigram(p2, prev) {
            for &word in list {
                push_unique(word);
            }
        }
    }
    if let Some(list) = lookup_bigram(prev) {
        for &word in list {
            push_unique(word);
        }
    }
    out
}

/// 返回候选词 `cand` 在上下文 `(prev2, prev)` 下的对数概率奖励（用于从多个纠错候选中消歧）。
///
/// 数值量级经过校准：三元命中给 `2.4..=4.6`，二元命中给 `1.2..=3.2`，
/// 足以区分近音/同距离拼写错误（如 `come fomr -> from`、`go ther -> there`），但不会压过明确的编辑距离差异。
pub(crate) fn english_context_bonus(
    prev: Option<&str>,
    prev2: Option<&str>,
    cand: &str,
) -> f64 {
    let Some(p1) = prev.filter(|s| !s.is_empty()) else {
        return 0.0;
    };
    if cand.is_empty() {
        return 0.0;
    }
    if let Some(p2) = prev2.filter(|s| !s.is_empty()) {
        if let Some(list) = lookup_trigram(p2, p1) {
            if let Some(rank) = list.iter().position(|w| w.eq_ignore_ascii_case(cand)) {
                return (4.6 - 0.55 * rank as f64).max(2.4);
            }
        }
    }
    if let Some(list) = lookup_bigram(p1) {
        if let Some(rank) = list.iter().position(|w| w.eq_ignore_ascii_case(cand)) {
            return (3.2 - 0.35 * rank as f64).max(1.2);
        }
    }
    0.0
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn touch_sub_cost_rewards_grazing_toward_candidate_and_penalizes_opposite() {
        // 无触点与键心落点均严格等于默认代价。
        assert_eq!(english_touch_sub_cost(b'i', b'o', None, 8.0), 8.0);
        assert!(
            (english_touch_sub_cost(b'i', b'o', Some((0.0, 0.0)), 8.0) - 8.0).abs() < 1e-6
        );
        // 按在 i 右边缘（偏向 o）：替换成 o 更便宜，替换成左侧 u 更昂贵。
        let toward_o = english_touch_sub_cost(b'i', b'o', Some((0.44, 0.0)), 8.0);
        let toward_u = english_touch_sub_cost(b'i', b'u', Some((0.44, 0.0)), 8.0);
        assert!(toward_o < 5.0, "toward_o={toward_o}");
        assert!(toward_u > 10.5, "toward_u={toward_u}");
    }

    #[test]
    fn next_words_prefers_trigram_then_falls_back_to_bigram() {
        let next = english_next_words("you", Some("thank"), 5);
        assert_eq!(next.first().copied(), Some("so"));
        assert!(next.contains(&"very"));
        let bigram = english_next_words("thank", None, 4);
        assert_eq!(bigram.first().copied(), Some("you"));
    }

    #[test]
    fn context_bonus_disambiguates_common_pairs() {
        let from_bonus = english_context_bonus(Some("come"), None, "from");
        let form_bonus = english_context_bonus(Some("come"), None, "form");
        assert!(from_bonus > form_bonus + 1.5);

        let form_after_fill = english_context_bonus(Some("fill"), None, "form");
        let from_after_fill = english_context_bonus(Some("fill"), None, "from");
        assert!(form_after_fill > from_after_fill + 1.0);
    }

    #[test]
    fn context_tables_have_unique_keys() {
        let mut seen_bi = std::collections::HashSet::new();
        for &(key, _) in BIGRAMS {
            assert!(seen_bi.insert(key), "重复二元键: {key}");
        }
        let mut seen_tri = std::collections::HashSet::new();
        for &(key, _) in TRIGRAMS {
            assert!(seen_tri.insert(key), "重复三元键: {key:?}");
        }
    }
}
