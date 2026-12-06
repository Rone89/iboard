//! 26 键全拼句中中英无缝混拼（如 `woyongmacbook -> 我用MacBook`、`kanyixiapdf -> 看一下PDF`、
//! `geinifagmail -> 给你发Gmail`、`dakaiapp -> 打开App`、`woyongiphonekanpdf -> 我用iPhone看PDF`）。
//!
//! 本模块不开启额外 SQLite 连接，也不构造第二份 `QuanpinEngine`：仅在原始全拼缺少未纠错的精确
//! 词典整词命中时，按精选高频科技/办公/日常英文词表切出 1–2 个英文片段，并用当前全拼引擎的
//! 词网格（`convert_pinned`）解码其余中文音节片段，按品牌标准大小写拼接为整句混拼候选。

use crate::pinyin::segment::cut_one_piece_min_segments;
use crate::pinyin::syllables::normalized_syllable;
use crate::types::{CandidateSource, SchemeType, WordItem};

/// 触发句中中英混拼的输入长度范围。
const MIN_INPUT_LEN: usize = 4;
const MAX_INPUT_LEN: usize = 36;
/// 每次查询最多插入的句中混拼候选数。
const MAX_INSERTED_CANDIDATES: usize = 2;

/// 句中混拼英文词项定义。
#[derive(Clone, Copy)]
struct InlineEnglishToken {
    /// 全小写 ASCII 触发串。
    code: &'static str,
    /// 上屏时的标准大小写（如 `MacBook`、`iPhone`、`PDF`、`WiFi`）。
    display: &'static str,
    /// 当整段输入本身也能切成完整合法汉语拼音时（如 `dakaiapi -> da'kai'a'pi`），
    /// 是否仍允许以次位备选身份出现；绝大多数词条保持 `false` 以确保零误触发。
    allow_when_pinyin_valid: bool,
}

impl InlineEnglishToken {
    const fn strict(code: &'static str, display: &'static str) -> Self {
        Self {
            code,
            display,
            allow_when_pinyin_valid: false,
        }
    }

    const fn allow_valid_pinyin(code: &'static str, display: &'static str) -> Self {
        Self {
            code,
            display,
            allow_when_pinyin_valid: true,
        }
    }
}

/// 精选高频句中中英混拼词表（纯小写 ASCII 键 + 规范展示大小写）。
const INLINE_ENGLISH_TOKENS: &[InlineEnglishToken] = &[
    // Apple / 硬件 / 外设
    InlineEnglishToken::strict("iphone", "iPhone"),
    InlineEnglishToken::strict("ipad", "iPad"),
    InlineEnglishToken::strict("ipados", "iPadOS"),
    InlineEnglishToken::strict("macbook", "MacBook"),
    InlineEnglishToken::strict("macos", "macOS"),
    InlineEnglishToken::strict("watchos", "watchOS"),
    InlineEnglishToken::strict("ios", "iOS"),
    InlineEnglishToken::strict("imac", "iMac"),
    InlineEnglishToken::strict("mac", "Mac"),
    InlineEnglishToken::strict("airpods", "AirPods"),
    InlineEnglishToken::strict("icloud", "iCloud"),
    InlineEnglishToken::strict("airdrop", "AirDrop"),
    InlineEnglishToken::strict("carplay", "CarPlay"),
    InlineEnglishToken::strict("apple", "Apple"),
    InlineEnglishToken::allow_valid_pinyin("siri", "Siri"),
    InlineEnglishToken::strict("watch", "Watch"),
    InlineEnglishToken::strict("pro", "Pro"),
    InlineEnglishToken::strict("max", "Max"),
    InlineEnglishToken::strict("mini", "mini"),
    InlineEnglishToken::strict("plus", "Plus"),
    InlineEnglishToken::strict("ultra", "Ultra"),
    InlineEnglishToken::strict("typec", "Type-C"),
    InlineEnglishToken::strict("bluetooth", "Bluetooth"),
    InlineEnglishToken::strict("oled", "OLED"),
    InlineEnglishToken::strict("hdr", "HDR"),
    InlineEnglishToken::strict("fps", "FPS"),
    InlineEnglishToken::strict("dpi", "DPI"),
    InlineEnglishToken::strict("rgb", "RGB"),
    InlineEnglishToken::strict("ssd", "SSD"),
    InlineEnglishToken::strict("hdd", "HDD"),
    InlineEnglishToken::strict("cpu", "CPU"),
    InlineEnglishToken::strict("gpu", "GPU"),
    InlineEnglishToken::strict("ram", "RAM"),
    InlineEnglishToken::strict("rom", "ROM"),
    InlineEnglishToken::strict("usb", "USB"),
    InlineEnglishToken::strict("hdmi", "HDMI"),
    InlineEnglishToken::strict("esim", "eSIM"),
    InlineEnglishToken::strict("sim", "SIM"),
    InlineEnglishToken::strict("nfc", "NFC"),
    InlineEnglishToken::strict("gps", "GPS"),
    // 应用 / 互联网 / AI
    InlineEnglishToken::strict("app", "App"),
    InlineEnglishToken::strict("wifi", "WiFi"),
    InlineEnglishToken::strict("wechat", "WeChat"),
    InlineEnglishToken::strict("gmail", "Gmail"),
    InlineEnglishToken::strict("email", "email"),
    InlineEnglishToken::strict("google", "Google"),
    InlineEnglishToken::strict("youtube", "YouTube"),
    InlineEnglishToken::strict("github", "GitHub"),
    InlineEnglishToken::strict("gitlab", "GitLab"),
    InlineEnglishToken::strict("figma", "Figma"),
    InlineEnglishToken::strict("notion", "Notion"),
    InlineEnglishToken::strict("slack", "Slack"),
    InlineEnglishToken::strict("zoom", "Zoom"),
    InlineEnglishToken::strict("steam", "Steam"),
    InlineEnglishToken::strict("switch", "Switch"),
    InlineEnglishToken::strict("tesla", "Tesla"),
    InlineEnglishToken::strict("chatgpt", "ChatGPT"),
    InlineEnglishToken::strict("openai", "OpenAI"),
    InlineEnglishToken::strict("gpt", "GPT"),
    InlineEnglishToken::strict("deepseek", "DeepSeek"),
    InlineEnglishToken::strict("claude", "Claude"),
    InlineEnglishToken::allow_valid_pinyin("gemini", "Gemini"),
    InlineEnglishToken::strict("grok", "Grok"),
    InlineEnglishToken::strict("cursor", "Cursor"),
    InlineEnglishToken::strict("iboard", "iBoard"),
    // 开发 / 技术
    InlineEnglishToken::allow_valid_pinyin("api", "API"),
    InlineEnglishToken::strict("sdk", "SDK"),
    InlineEnglishToken::strict("bug", "bug"),
    InlineEnglishToken::strict("git", "Git"),
    InlineEnglishToken::strict("xcode", "Xcode"),
    InlineEnglishToken::strict("vscode", "VSCode"),
    InlineEnglishToken::strict("swift", "Swift"),
    InlineEnglishToken::strict("rust", "Rust"),
    InlineEnglishToken::strict("python", "Python"),
    InlineEnglishToken::strict("java", "Java"),
    InlineEnglishToken::strict("docker", "Docker"),
    InlineEnglishToken::strict("linux", "Linux"),
    InlineEnglishToken::strict("windows", "Windows"),
    InlineEnglishToken::strict("android", "Android"),
    InlineEnglishToken::strict("https", "HTTPS"),
    InlineEnglishToken::strict("http", "HTTP"),
    InlineEnglishToken::strict("url", "URL"),
    InlineEnglishToken::strict("json", "JSON"),
    InlineEnglishToken::strict("yaml", "YAML"),
    InlineEnglishToken::strict("toml", "TOML"),
    InlineEnglishToken::strict("xml", "XML"),
    InlineEnglishToken::strict("sql", "SQL"),
    InlineEnglishToken::strict("html", "HTML"),
    InlineEnglishToken::strict("css", "CSS"),
    InlineEnglishToken::strict("ssh", "SSH"),
    InlineEnglishToken::strict("vpn", "VPN"),
    InlineEnglishToken::strict("dns", "DNS"),
    InlineEnglishToken::strict("cdn", "CDN"),
    InlineEnglishToken::strict("nas", "NAS"),
    InlineEnglishToken::strict("ota", "OTA"),
    InlineEnglishToken::strict("llm", "LLM"),
    InlineEnglishToken::strict("mcp", "MCP"),
    InlineEnglishToken::strict("cli", "CLI"),
    InlineEnglishToken::strict("gui", "GUI"),
    InlineEnglishToken::strict("ide", "IDE"),
    InlineEnglishToken::strict("code", "code"),
    InlineEnglishToken::strict("push", "push"),
    InlineEnglishToken::strict("pull", "pull"),
    InlineEnglishToken::strict("commit", "commit"),
    InlineEnglishToken::strict("merge", "merge"),
    InlineEnglishToken::strict("branch", "branch"),
    InlineEnglishToken::strict("debug", "debug"),
    InlineEnglishToken::strict("build", "build"),
    InlineEnglishToken::strict("test", "test"),
    InlineEnglishToken::strict("deploy", "deploy"),
    InlineEnglishToken::strict("server", "server"),
    InlineEnglishToken::strict("client", "client"),
    InlineEnglishToken::strict("token", "token"),
    InlineEnglishToken::strict("prompt", "prompt"),
    InlineEnglishToken::strict("agent", "agent"),
    InlineEnglishToken::strict("model", "model"),
    InlineEnglishToken::allow_valid_pinyin("demo", "demo"),
    InlineEnglishToken::strict("beta", "beta"),
    InlineEnglishToken::strict("alpha", "alpha"),
    InlineEnglishToken::strict("todo", "todo"),
    // 办公 / 文件格式 / 日常缩写
    InlineEnglishToken::strict("pdf", "PDF"),
    InlineEnglishToken::strict("pptx", "PPTX"),
    InlineEnglishToken::strict("ppt", "PPT"),
    InlineEnglishToken::strict("excel", "Excel"),
    InlineEnglishToken::strict("word", "Word"),
    InlineEnglishToken::strict("office", "Office"),
    InlineEnglishToken::strict("docs", "Docs"),
    InlineEnglishToken::strict("docx", "DOCX"),
    InlineEnglishToken::strict("doc", "DOC"),
    InlineEnglishToken::strict("png", "PNG"),
    InlineEnglishToken::strict("jpeg", "JPEG"),
    InlineEnglishToken::strict("jpg", "JPG"),
    InlineEnglishToken::strict("gif", "GIF"),
    InlineEnglishToken::strict("svg", "SVG"),
    InlineEnglishToken::strict("webp", "WebP"),
    InlineEnglishToken::strict("zip", "ZIP"),
    InlineEnglishToken::strict("dmg", "DMG"),
    InlineEnglishToken::strict("ipa", "IPA"),
    InlineEnglishToken::strict("apk", "APK"),
    InlineEnglishToken::strict("exe", "EXE"),
    InlineEnglishToken::strict("iso", "ISO"),
    InlineEnglishToken::strict("csv", "CSV"),
    InlineEnglishToken::strict("txt", "TXT"),
    InlineEnglishToken::strict("kpi", "KPI"),
    InlineEnglishToken::strict("okr", "OKR"),
    InlineEnglishToken::strict("ddl", "DDL"),
    InlineEnglishToken::strict("ceo", "CEO"),
    InlineEnglishToken::strict("cto", "CTO"),
    InlineEnglishToken::strict("cfo", "CFO"),
    InlineEnglishToken::strict("svip", "SVIP"),
    InlineEnglishToken::strict("vip", "VIP"),
    InlineEnglishToken::strict("atm", "ATM"),
    InlineEnglishToken::strict("ktv", "KTV"),
    InlineEnglishToken::strict("nba", "NBA"),
    InlineEnglishToken::strict("cba", "CBA"),
    InlineEnglishToken::strict("kfc", "KFC"),
    InlineEnglishToken::strict("bgm", "BGM"),
    InlineEnglishToken::strict("vlog", "vlog"),
    InlineEnglishToken::strict("blog", "blog"),
    InlineEnglishToken::strict("offer", "offer"),
    InlineEnglishToken::strict("logo", "logo"),
    InlineEnglishToken::strict("icon", "icon"),
    // 高频句中中英固定词（允许出现在整句任意位置，如 `qubzhan -> 去B站`）
    InlineEnglishToken::strict("bzhan", "B站"),
    InlineEnglishToken::strict("upzhu", "UP主"),
    InlineEnglishToken::strict("upan", "U盘"),
    InlineEnglishToken::strict("ptu", "P图"),
    InlineEnglishToken::strict("txu", "T恤"),
    InlineEnglishToken::strict("kge", "K歌"),
    InlineEnglishToken::strict("xguang", "X光"),
    InlineEnglishToken::strict("simka", "SIM卡"),
    InlineEnglishToken::strict("sdka", "SD卡"),
    InlineEnglishToken::strict("cwei", "C位"),
    InlineEnglishToken::strict("bchao", "B超"),
    InlineEnglishToken::strict("aazhi", "AA制"),
    InlineEnglishToken::strict("ipdizhi", "IP地址"),
];

#[derive(Clone, Copy)]
struct TokenMatch {
    start: usize,
    end: usize,
    token: &'static InlineEnglishToken,
}

#[derive(Clone)]
enum PlanPiece {
    Chinese(Vec<String>),
    English(&'static str),
}

#[derive(Clone)]
struct InlinePlan {
    pieces: Vec<PlanPiece>,
    token_count: usize,
    english_bytes: usize,
    chinese_syllables: usize,
    /// 是否全部是长度 <= 3 且形如「完整拼音 + 单尾声母」的短词（如 `bug`/`mac`）。
    short_tail_ambiguous: bool,
}

/// 单个短英文词条自身若形如「合法拼音 + 末尾单辅音」（如 `bug` = `bu`+`g`、`mac` = `ma`+`c`），
/// 当它紧跟在极短拼音之后且整串仍可能是未打完的中文前缀（如 `wobug` -> `我不敢`）时，需谨慎让位。
fn is_short_pinyin_plus_consonant(code: &str) -> bool {
    if code.len() > 3 || code.len() < 2 {
        return false;
    }
    let last = code.as_bytes()[code.len() - 1];
    let prefix = &code[..code.len() - 1];
    last.is_ascii_lowercase() && !cut_one_piece_min_segments(prefix, true).is_empty()
}

fn intact_syllables(slice: &str) -> Option<Vec<String>> {
    if slice.is_empty() {
        return Some(Vec::new());
    }
    let segments = cut_one_piece_min_segments(slice, true);
    if segments.is_empty() {
        return None;
    }
    Some(
        segments
            .into_iter()
            .map(|segment| normalized_syllable(&segment))
            .collect(),
    )
}

/// 规划 `raw` 对应的最佳句中中英混拼切分方案（1–2 个英文词段 + 至少 1 个合法完整中文拼音段）。
fn plan_inline_english(raw: &str, raw_is_intact_pinyin: bool) -> Vec<InlinePlan> {
    if !(MIN_INPUT_LEN..=MAX_INPUT_LEN).contains(&raw.len())
        || !raw.bytes().all(|byte| byte.is_ascii_lowercase())
    {
        return Vec::new();
    }

    let mut matches = Vec::new();
    for token in INLINE_ENGLISH_TOKENS {
        let len = token.code.len();
        if len >= raw.len() {
            continue;
        }
        if raw_is_intact_pinyin && !token.allow_when_pinyin_valid {
            continue;
        }
        let mut offset = 0;
        while let Some(pos) = raw[offset..].find(token.code) {
            let start = offset + pos;
            let end = start + len;
            matches.push(TokenMatch { start, end, token });
            offset = start + 1;
        }
    }
    if matches.is_empty() {
        return Vec::new();
    }

    // 同一位置有更长精确命中时（如 `macbook` 盖过 `mac`、`https` 盖过 `http`），过滤掉被包含的短命中。
    let filtered: Vec<TokenMatch> = matches
        .iter()
        .copied()
        .filter(|candidate| {
            !matches.iter().any(|other| {
                other.start <= candidate.start
                    && other.end >= candidate.end
                    && (other.end - other.start) > (candidate.end - candidate.start)
            })
        })
        .collect();

    let mut single_plans = Vec::new();
    for m in &filtered {
        let Some(left) = intact_syllables(&raw[..m.start]) else {
            continue;
        };
        let Some(right) = intact_syllables(&raw[m.end..]) else {
            continue;
        };
        let chinese_syllables = left.len() + right.len();
        if chinese_syllables == 0 {
            continue;
        }
        let mut pieces = Vec::with_capacity(3);
        if !left.is_empty() {
            pieces.push(PlanPiece::Chinese(left));
        }
        pieces.push(PlanPiece::English(m.token.display));
        if !right.is_empty() {
            pieces.push(PlanPiece::Chinese(right));
        }
        single_plans.push(InlinePlan {
            pieces,
            token_count: 1,
            english_bytes: m.end - m.start,
            chinese_syllables,
            short_tail_ambiguous: m.end == raw.len()
                && is_short_pinyin_plus_consonant(m.token.code),
        });
    }

    // 当 1 个英文段已经可以完整切出句中混拼，且不存在更长双英文覆盖需求时优先采用 1 段方案；
    // 若 1 段方案为空（例如 `woyongiphonekanpdf`、`pdfzhuanword`、`woyongmacbookpro`），尝试 2 段方案。
    let mut plans = single_plans;
    if plans.is_empty() && filtered.len() >= 2 {
        for (idx, first) in filtered.iter().enumerate() {
            let Some(left) = intact_syllables(&raw[..first.start]) else {
                continue;
            };
            for second in &filtered[idx + 1..] {
                if second.start < first.end {
                    continue;
                }
                let Some(mid) = intact_syllables(&raw[first.end..second.start]) else {
                    continue;
                };
                let Some(right) = intact_syllables(&raw[second.end..]) else {
                    continue;
                };
                let chinese_syllables = left.len() + mid.len() + right.len();
                if chinese_syllables == 0 {
                    continue;
                }
                let mut pieces = Vec::with_capacity(5);
                if !left.is_empty() {
                    pieces.push(PlanPiece::Chinese(left.clone()));
                }
                pieces.push(PlanPiece::English(first.token.display));
                if !mid.is_empty() {
                    pieces.push(PlanPiece::Chinese(mid));
                }
                pieces.push(PlanPiece::English(second.token.display));
                if !right.is_empty() {
                    pieces.push(PlanPiece::Chinese(right));
                }
                plans.push(InlinePlan {
                    pieces,
                    token_count: 2,
                    english_bytes: (first.end - first.start) + (second.end - second.start),
                    chinese_syllables,
                    short_tail_ambiguous: false,
                });
            }
        }
    }

    // 排序：英文覆盖字节更多者优先，其次中文音节数更少（更自然），再次英文段数更少。
    plans.sort_by(|a, b| {
        b.english_bytes
            .cmp(&a.english_bytes)
            .then_with(|| a.chinese_syllables.cmp(&b.chinese_syllables))
            .then_with(|| a.token_count.cmp(&b.token_count))
    });
    plans
}

/// 预先解码句中中英混拼结果，返回 `(合成文本, 是否允许争首位)` 列表。
#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) struct InlineMixedCandidate {
    pub word: String,
    pub may_lead: bool,
}

/// 对 `raw` 规划并解码句中中英混拼候选。`convert_chinese` 将一组完整拼音音节解码为最优汉字串。
pub(crate) fn synthesize_for_quanpin<F>(
    raw: &str,
    mut convert_chinese: F,
) -> Vec<InlineMixedCandidate>
where
    F: FnMut(&[String]) -> Option<String>,
{
    if !(MIN_INPUT_LEN..=MAX_INPUT_LEN).contains(&raw.len())
        || !raw.bytes().all(|byte| byte.is_ascii_lowercase())
    {
        return Vec::new();
    }
    let raw_is_intact_pinyin = !cut_one_piece_min_segments(raw, true).is_empty();
    let plans = plan_inline_english(raw, raw_is_intact_pinyin);
    if plans.is_empty() {
        return Vec::new();
    }

    let mut out: Vec<InlineMixedCandidate> = Vec::new();
    for plan in plans {
        if out.len() >= MAX_INSERTED_CANDIDATES {
            break;
        }
        let mut assembled = String::with_capacity(raw.len() + 8);
        let mut prev_was_english = false;
        let mut valid = true;
        for piece in &plan.pieces {
            match piece {
                PlanPiece::Chinese(syllables) => {
                    let Some(han) = convert_chinese(syllables) else {
                        valid = false;
                        break;
                    };
                    if han.is_empty() {
                        valid = false;
                        break;
                    }
                    assembled.push_str(&han);
                    prev_was_english = false;
                }
                PlanPiece::English(display) => {
                    if prev_was_english
                        && !assembled.is_empty()
                        && assembled
                            .as_bytes()
                            .last()
                            .is_some_and(u8::is_ascii_alphanumeric)
                        && display
                            .as_bytes()
                            .first()
                            .is_some_and(u8::is_ascii_alphanumeric)
                    {
                        assembled.push(' ');
                    }
                    assembled.push_str(display);
                    prev_was_english = true;
                }
            }
        }
        if !valid || assembled.is_empty() || out.iter().any(|item| item.word == assembled) {
            continue;
        }
        // 整段输入本身是完整中文拼音时永远只做次选；短尾歧义词（如 `wobug`/`womac` 仅 1 个中文音节）
        // 也保守退到次位，2 个及以上中文音节（如 `xiugebug`/`woyongmac`）允许占首位。
        let may_lead =
            !raw_is_intact_pinyin && !(plan.short_tail_ambiguous && plan.chinese_syllables < 2);
        out.push(InlineMixedCandidate {
            word: assembled,
            may_lead,
        });
    }
    out
}

/// 将预计算好的句中中英混拼候选按安全槽位插入最终候选列表。
pub(crate) fn insert_synthesized(
    raw: &str,
    synthesized: &[InlineMixedCandidate],
    items: &mut Vec<WordItem>,
) {
    if synthesized.is_empty() {
        return;
    }
    // 已有未纠错、非模糊的全覆盖中文词典词或全覆盖纯英文词时绝不抢首位。
    let has_exact_full_word = items.iter().any(|item| {
        let covers_raw = item.pinyin.bytes().filter(|&b| b != b'\'').count() == raw.len();
        (item.source.is_dictionary() && !item.fuzzy && item.corrected_from.is_empty() && covers_raw)
            || (item.source == CandidateSource::EnglishDictionary && item.pinyin == raw)
    });
    let has_full_typo_rescue = items.first().is_some_and(|item| {
        !item.corrected_from.is_empty()
            && item.source.is_dictionary()
            && item.pinyin.bytes().filter(|&b| b != b'\'').count() == raw.len()
    });
    // 保留固定位置候选与联系人行在前面。
    let reserved = items
        .iter()
        .rposition(|row| row.fixed_position > 0 || row.source == CandidateSource::Contact)
        .map_or(0, |index| index + 1);

    let mut to_insert = Vec::new();
    let mut lead = false;
    for candidate in synthesized {
        if items.iter().any(|existing| existing.word == candidate.word) {
            continue;
        }
        if to_insert.is_empty() {
            lead = candidate.may_lead && !has_exact_full_word && !has_full_typo_rescue;
        }
        let mut item = WordItem::new(raw, &candidate.word, 0, CandidateSource::Generated, "");
        item.scheme = SchemeType::Quanpin;
        to_insert.push(item);
    }
    if to_insert.is_empty() {
        return;
    }
    let base_slot = if lead { 0 } else { 1.min(items.len()) };
    let slot = base_slot.max(reserved).min(items.len());
    items.splice(slot..slot, to_insert);
}

#[cfg(test)]
mod tests {
    use super::*;

    fn mock_chinese(syllables: &[String]) -> Option<String> {
        let joined = syllables.join("'");
        let text = match joined.as_str() {
            "wo'yong" => "我用",
            "kan'yi'xia" => "看一下",
            "gei'ni'fa" => "给你发",
            "da'kai" => "打开",
            "lian'jie" => "连接",
            "xiu'ge" => "修个",
            "kan" => "看",
            "zhuan" => "转",
            "mi'ma" => "密码",
            "zen'me'yong" => "怎么用",
            "qu" => "去",
            "mai" => "买",
            "wo" => "我",
            _ => return None,
        };
        Some(text.to_owned())
    }

    #[test]
    fn token_table_is_clean_lowercase_ascii_and_no_accidental_valid_pinyin_leaks() {
        let mut seen = std::collections::HashSet::new();
        for token in INLINE_ENGLISH_TOKENS {
            assert!(
                token.code.len() >= 3 && token.code.bytes().all(|byte| byte.is_ascii_lowercase()),
                "词表触发串必须是长度 >= 3 的小写 ASCII: {}",
                token.code
            );
            assert!(
                seen.insert(token.code),
                "词表存在重复触发串: {}",
                token.code
            );
            let is_valid_pinyin = !cut_one_piece_min_segments(token.code, true).is_empty();
            if token.allow_when_pinyin_valid {
                assert!(
                    is_valid_pinyin,
                    "allow_when_pinyin_valid 仅用于自身恰好合法拼音的词条: {}",
                    token.code
                );
            }
        }
    }

    #[test]
    fn synthesizes_common_inline_chinese_english_sentences() {
        let cases = [
            ("woyongmacbook", "我用MacBook", true),
            ("kanyixiapdf", "看一下PDF", true),
            ("geinifagmail", "给你发Gmail", true),
            ("dakaiapp", "打开App", true),
            ("lianjiewifi", "连接WiFi", true),
            ("xiugebug", "修个bug", true),
            ("woyongiphonekanpdf", "我用iPhone看PDF", true),
            ("pdfzhuanword", "PDF转Word", true),
            ("wifimima", "WiFi密码", true),
            ("iphonezenmeyong", "iPhone怎么用", true),
            ("woyongmacbookpro", "我用MacBook Pro", true),
            ("qubzhan", "去B站", true),
            ("maiupan", "买U盘", true),
            // 合法拼音整串中 `api` 仅允许次位备选，不抢首位。
            ("dakaiapi", "打开API", false),
            // 短尾歧义 `wobug` 仅 1 个中文音节，保守不抢首位。
            ("wobug", "我bug", false),
            // 2 个中文音节 `woyongmac` 允许占首位。
            ("woyongmac", "我用Mac", true),
        ];

        for (raw, expected, expected_lead) in cases {
            let results = synthesize_for_quanpin(raw, mock_chinese);
            assert_eq!(
                results.first().map(|c| (c.word.as_str(), c.may_lead)),
                Some((expected, expected_lead)),
                "输入 {raw} 期望 ({expected}, {expected_lead})，实际: {results:?}"
            );
        }
    }

    #[test]
    fn pure_chinese_inputs_never_false_trigger_inline_english() {
        for raw in [
            "wodeai",
            "nihenbang",
            "mamacuole",
            "women",
            "meiyou",
            "henmini",
            "zaide",
            "haokan",
        ] {
            let results = synthesize_for_quanpin(raw, |_| Some("测".to_owned()));
            assert!(
                results.is_empty(),
                "纯中文合法拼音 {raw} 不应误触发句中混拼，实际: {results:?}"
            );
        }
    }

    #[test]
    fn insert_synthesized_respects_exact_dictionary_and_pinned_slots() {
        let synthesized = vec![InlineMixedCandidate {
            word: "我用MacBook".to_owned(),
            may_lead: true,
        }];
        let mut partial_only = vec![WordItem::new(
            "wo'yong",
            "我用",
            500,
            CandidateSource::Database,
            "wo'yong",
        )];
        insert_synthesized("woyongmacbook", &synthesized, &mut partial_only);
        assert_eq!(partial_only[0].word.as_ref(), "我用MacBook");
        assert_eq!(partial_only[0].pinyin.as_ref(), "woyongmacbook");
        assert!(partial_only[0].canonical_pinyin.is_empty());

        // 若已有精确全覆盖中文词典词，绝不抢占首位。
        let mut with_exact = vec![WordItem::new(
            "wo'bu'g",
            "我不敢",
            900,
            CandidateSource::Database,
            "wo'bu'g",
        )];
        let bug = vec![InlineMixedCandidate {
            word: "我bug".to_owned(),
            may_lead: false,
        }];
        insert_synthesized("wobug", &bug, &mut with_exact);
        assert_eq!(with_exact[0].word.as_ref(), "我不敢");
        assert_eq!(with_exact[1].word.as_ref(), "我bug");
    }

    #[test]
    fn session_end_to_end_composes_and_commits_inline_mixed_sentences() {
        use crate::quanpin::fixture::Fixture;
        use crate::session::{Session, SessionOptions};
        use crate::types::Command;

        let fixture = Fixture::new();
        fixture
            .insert("wo", "我", 900_000)
            .insert("yong", "用", 800_000)
            .insert("wo'yong", "我用", 850_000)
            .insert("kan", "看", 800_000)
            .insert("yi'xia", "一下", 750_000)
            .insert("kan'yi'xia", "看一下", 820_000)
            .insert("da'kai", "打开", 800_000)
            .insert("ni'hao", "你好", 900_000);

        let mut options = SessionOptions::new(fixture.paths.clone());
        options.english.mixed_candidates = true;
        let mut session = Session::new(options.clone()).unwrap();

        for byte in "woyongmacbook".bytes() {
            session.character(byte, false);
        }
        let snap = session.snapshot();
        assert_eq!(
            snap.candidates.first().map(|c| c.word.as_ref()),
            Some("我用MacBook"),
            "woyongmacbook 首选应为 我用MacBook，实际: {:?}",
            snap.candidates
                .iter()
                .take(5)
                .map(|c| c.word.as_ref())
                .collect::<Vec<_>>()
        );
        let commit = session.command(Command::CommitCandidate);
        assert_eq!(commit.commit.as_deref(), Some("我用MacBook"));
        assert!(
            session.snapshot().preedit.is_empty(),
            "整句混拼上屏后应完整清空组字"
        );

        for byte in "woyongiphonekanpdf".bytes() {
            session.character(byte, false);
        }
        let snap2 = session.snapshot();
        assert_eq!(
            snap2.candidates.first().map(|c| c.word.as_ref()),
            Some("我用iPhone看PDF")
        );
        let commit2 = session.command(Command::CommitCandidate);
        assert_eq!(commit2.commit.as_deref(), Some("我用iPhone看PDF"));
        assert!(session.snapshot().preedit.is_empty());

        // 关闭中英混输开关时静默不触发。
        let mut disabled_opts = options;
        disabled_opts.english.mixed_candidates = false;
        let mut disabled = Session::new(disabled_opts).unwrap();
        for byte in "woyongmacbook".bytes() {
            disabled.character(byte, false);
        }
        assert!(
            !disabled
                .snapshot()
                .candidates
                .iter()
                .any(|c| c.word.as_ref() == "我用MacBook"),
            "关闭 english.mixed_candidates 后不应生成句中中英混拼"
        );
    }
}
