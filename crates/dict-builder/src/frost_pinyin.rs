//! 从白霜词库（`gaboolic/rime-frost`）编译适配水杉引擎的精简、现代词频版 `msime-pinyin.db`（`msime-dict-build frost-pinyin`）：
//! 1. 解析白霜核心单字表（`8105`、`41448`）与现代清洗词库（`base`、`ext`、`others`），按实证比例将权重精准对齐到水杉引擎原生尺度（单字 ×29.58、词组 ×28.89），保证 `edge_log_prob` 词格与九键滑行门槛保持校准；
//! 2. 可选合入高价值细胞词库（地名/热词/计算机等轻量表与按权重门槛筛出的 `cn_dicts_cell/*.dict.yaml`），采用「只补缺词、不覆写核心词频」策略，避免长尾词条污染核心排序；
//! 3. 从基线 `msime-pinyin.db` 无损保留 `quick_parases`、`sentence_excluded` 与缺失单字读音（如 `n`/`ng`→`嗯`、`biang`→`𰻞` 及扩展区生僻字），施加仓库的 `pinyin-reading-corrections.txt` 读音纠错与移动端口语校准；
//! 4. 按 `msime_engine::format` 契约写入全部全拼分表、索引与 `metadata.format_version`，执行 `ANALYZE`、`VACUUM`、`journal_mode=DELETE` 与完整性校验，并可同步重建 `msime-glide.bin` 及更新清单摘要。

use std::collections::{BTreeMap, HashMap, HashSet};
use std::fs;
use std::path::{Path, PathBuf};

use anyhow::{bail, Context, Result};
use clap::{Args, ValueEnum};
use msime_engine::build_glide_lexicon_bin;
use msime_engine::format::{
    check_format_version, FORMAT_VERSION, METADATA_SCHEMA, SENTENCE_EXCLUDED_SCHEMA,
};
use msime_engine::{
    parse_offensive_words, OffensiveEntry, OffensiveWords, EMBEDDED_OFFENSIVE_WORDS,
};
use rusqlite::{params, Connection};
use sha2::{Digest, Sha256};

use crate::{mobile_cleanse, msime, sqlite};

/// 单字权重对齐系数：白霜 `8105` 与水杉已校准高频单字（的/和/是/了/在/我/也/就/对/而/有/但/中/你）的精确比值。
pub const DEFAULT_SINGLE_SCALE: f64 = 29.58;

/// 多字词权重对齐系数：白霜 `base`/`ext` 与水杉 2–4 字词共享词条的中位比值（`9.42 / 9.20` 与单字系数严格匹配）。
pub const DEFAULT_PHRASE_SCALE: f64 = 28.89;

/// 白霜核心单字词典文件。
const CORE_SINGLE_FILES: &[&str] = &["cn_dicts/8105.dict.yaml", "cn_dicts/41448.dict.yaml"];

/// 白霜核心词组词典文件。
const CORE_PHRASE_FILES: &[&str] = &[
    "cn_dicts/base.dict.yaml",
    "cn_dicts/ext.dict.yaml",
    "cn_dicts/others.dict.yaml",
];

/// 轻量且高日常价值的细胞词库（地名、热词、科技/行业、媒体/音乐等），开启 `--curated-cells` 时按低门槛合入。
const CURATED_CELL_FILES: &[&str] = &[
    "exthot.dict.yaml",
    "place.dict.yaml",
    "computer.dict.yaml",
    "industry_product.dict.yaml",
    "inputmethod.dict.yaml",
    "media.dict.yaml",
    "music.dict.yaml",
    "geography.dict.yaml",
];

/// 白霜里个别已知会被虚词碎片压过常用词的成对兜底上限（`must-outrank` 回归守卫，例如 `门的` 碎片压过 `闷的`）。
const FRAGMENT_KEY_CAPS: &[(&str, &str, i64)] = &[
    ("men'de", "门的", 1_500),
    ("huo'zai", "或在", 500),
];

const CREATE_QUANPIN_TABLE: &str = "\ncreate table if not exists {} (\n   \"key\" text, -- 全拼拼音\n   \"jp\" text, -- 全拼简拼\n   \"value\" text, -- 对应的汉字或者词组\n   \"weight\" integer default 0 -- 权重\n);\n";

const CREATE_QUICK_PHRASE_TABLE: &str = "\n            CREATE TABLE quick_parases (\n                \"key\" TEXT NOT NULL,\n                \"value\" TEXT NOT NULL,\n                \"weight\" INTEGER NOT NULL DEFAULT 0,\n                UNIQUE(\"key\", \"value\")\n            )\n            ";

/// 与基线库（含万象词频校准）在共享 2–4 字词上的权重融合策略。
/// 仅作用于两库比值落在 `[0.08, 12.0]` 之间的温和同音词（如 `会议/回忆`、`火灾/活在`、`放假/房价`、`主意/注意`、`点此`），
/// 绝不恢复白霜已大刀清洗的垃圾词（`< 0.05×`，如 `阅读权限`/`老是`/`车件`/`或在`），也不削弱白霜显著提权的词（`> 12×`）。
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, ValueEnum)]
pub(crate) enum WanxiangBlend {
    /// 纯白霜缩放权重，不参考基线多字词权重。
    None,
    /// 对温和区间的共享 2–4 字词取几何平均 `round(sqrt(frost * base))`。
    Geo,
    /// 对温和区间的共享 2–4 字词沿用基线（万象）校准权重，保留白霜的干净词表骨架与全部大幅清洗成果。
    #[default]
    Adopt,
}

const WANXIANG_BLEND_MIN_RATIO: f64 = 0.08;
const WANXIANG_BLEND_MAX_RATIO: f64 = 12.0;

#[derive(Args)]
pub(crate) struct FrostPinyinArgs {
    /// 白霜词库（`gaboolic/rime-frost`）检出目录。
    #[arg(long, value_name = "PATH")]
    pub frost: PathBuf,
    /// 输出 `msime-pinyin.db` 路径。
    #[arg(long, value_name = "PATH")]
    pub out: PathBuf,
    /// 可选基线 `msime-pinyin.db`：用于继承 `quick_parases`、`sentence_excluded` 与缺失单字读音（如 `n/ng->嗯`、`biang->𰻞`）。
    #[arg(long, value_name = "PATH")]
    pub base_db: Option<PathBuf>,
    /// 可选读音纠错表（`resources/dictionary-sources/pinyin-reading-corrections.txt`）。
    #[arg(long, value_name = "PATH")]
    pub reading_corrections: Option<PathBuf>,
    /// 是否合入轻量精选细胞词库（地名/热词/科技等）。
    #[arg(long, default_value_t = true, action = clap::ArgAction::Set)]
    pub curated_cells: bool,
    /// 轻量精选细胞词库的最低原始权重（默认 1，过滤零权噪声）。
    #[arg(long, default_value_t = 1)]
    pub curated_cell_min_weight: i64,
    /// 其余全部 `cn_dicts_cell/*.dict.yaml` 的最低原始权重门槛；设为 0 表示不导入其余细胞词库。
    #[arg(long, default_value_t = 80)]
    pub cell_min_weight: i64,
    /// 丢弃达到或超过该字数且白霜原始权重为 0 的多字长尾词（0 表示不丢弃）。
    #[arg(long, default_value_t = 5)]
    pub drop_zero_multi_min_len: usize,
    /// 单字权重缩放倍数。
    #[arg(long, default_value_t = DEFAULT_SINGLE_SCALE)]
    pub scale_single: f64,
    /// 多字词权重缩放倍数。
    #[arg(long, default_value_t = DEFAULT_PHRASE_SCALE)]
    pub scale_phrase: f64,
    /// 是否在建库后执行移动端去繁杂与口语权重校准（`mobile_cleanse::cleanse_pinyin_db`）。
    #[arg(long, default_value_t = true, action = clap::ArgAction::Set)]
    pub apply_mobile_cleanse: bool,
    /// 共享 2–4 字词的万象词频融合策略（需配合 `--base-db`）：`none` / `geo` / `adopt`（默认 `adopt`）。
    #[arg(long, value_enum, default_value_t = WanxiangBlend::Adopt)]
    pub wanxiang_blend: WanxiangBlend,
    /// 可选 `msime-english.db`，配合 `--glide-out` 重建 `msime-glide.bin`。
    #[arg(long, value_name = "PATH")]
    pub english_db: Option<PathBuf>,
    /// 可选输出 `msime-glide.bin` 路径。
    #[arg(long, value_name = "PATH")]
    pub glide_out: Option<PathBuf>,
    /// 可选更新 `msime-dictionary-manifest.json` 中 `msime-pinyin.db` 的摘要与大小。
    #[arg(long, value_name = "PATH")]
    pub manifest: Option<PathBuf>,
}

/// 建库统计摘要。
#[derive(Debug, Default)]
pub(crate) struct FrostBuildStats {
    pub single_rows: usize,
    pub core_phrase_rows: usize,
    pub cell_added_rows: usize,
    pub base_single_backfilled: usize,
    pub wanxiang_blended: usize,
    pub reading_corrections_applied: usize,
    pub vulgar_fragments_removed: usize,
    pub vulgar_capped: usize,
    pub dropped_zero_long: usize,
    pub total_rows: usize,
    pub db_bytes: u64,
}

fn is_cjk_han_or_zero(c: char) -> bool {
    matches!(
        c as u32,
        0x3007           // 〇
        | 0x3400..=0x4DBF // CJK Ext A
        | 0x4E00..=0x9FFF // CJK Unified Ideographs
        | 0xF900..=0xFAFF // CJK Compatibility Ideographs
        | 0x20000..=0x2A6DF // Ext B
        | 0x2A700..=0x2CEAF // Ext C/D/E
        | 0x2CEB0..=0x2EBEF // Ext F
        | 0x30000..=0x3347F // Ext G/H/I
    )
}

fn is_valid_han_word(word: &str) -> bool {
    !word.is_empty() && word.chars().all(is_cjk_han_or_zero)
}

fn scale_weight(raw: i64, factor: f64) -> i64 {
    if raw <= 0 {
        0
    } else {
        ((raw as f64) * factor).round().max(1.0) as i64
    }
}

fn jianpin(key: &str) -> Result<String> {
    key.split('\'')
        .map(|syl| {
            syl.chars()
                .next()
                .with_context(|| format!("拼音键 {key:?} 含空音节"))
        })
        .collect()
}

/// 解析一份 Rime `.dict.yaml` 的正文行，返回 `(key, value, raw_weight)`。
fn parse_rime_dict_file(path: &Path) -> Result<Vec<(String, String, i64)>> {
    let text = fs::read_to_string(path)
        .with_context(|| format!("读取白霜词典失败: {}", path.display()))?;
    let mut in_body = false;
    let mut rows = Vec::new();
    for line in text.lines() {
        let trimmed = line.trim();
        if !in_body {
            if trimmed == "..." {
                in_body = true;
            }
            continue;
        }
        if trimmed.is_empty() || trimmed.starts_with('#') {
            continue;
        }
        let mut fields = trimmed.split('\t');
        let Some(word) = fields.next().map(str::trim) else {
            continue;
        };
        let Some(reading) = fields.next().map(str::trim) else {
            continue;
        };
        if !is_valid_han_word(word) || reading.is_empty() {
            continue;
        }
        let syllables: Vec<&str> = reading.split_whitespace().collect();
        if syllables.is_empty() || syllables.len() != word.chars().count() {
            continue;
        }
        if !syllables
            .iter()
            .all(|s| !s.is_empty() && s.bytes().all(|b| b.is_ascii_lowercase()))
        {
            continue;
        }
        // 水杉全拼表统一用 `lve`/`nve`（与引擎音节规范一致），规整白霜里少量 `lue`/`nue`（如 `策略`/`疟疾`/`助纣为虐`）。
        let key = syllables
            .into_iter()
            .map(|s| match s {
                "lue" => "lve",
                "nue" => "nve",
                other => other,
            })
            .collect::<Vec<_>>()
            .join("'");
        if msime::pinyin_table(&key).is_none() {
            continue;
        }
        let raw_weight = fields
            .next()
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .and_then(|s| s.parse::<i64>().ok())
            .unwrap_or(0)
            .max(0);
        rows.push((key, word.to_owned(), raw_weight));
    }
    Ok(rows)
}

pub(crate) fn run(args: &FrostPinyinArgs) -> Result<()> {
    let stats = build_frost_pinyin(args)?;
    println!(
        "Built {}: total_rows={} (single={} core_phrase={} cell_added={} base_single_backfilled={} wanxiang_blended={} corrections={} vulgar_removed={} vulgar_capped={} dropped_zero_long={}) size={:.2} MB",
        args.out.display(),
        stats.total_rows,
        stats.single_rows,
        stats.core_phrase_rows,
        stats.cell_added_rows,
        stats.base_single_backfilled,
        stats.wanxiang_blended,
        stats.reading_corrections_applied,
        stats.vulgar_fragments_removed,
        stats.vulgar_capped,
        stats.dropped_zero_long,
        stats.db_bytes as f64 / (1024.0 * 1024.0)
    );
    Ok(())
}

pub(crate) fn build_frost_pinyin(args: &FrostPinyinArgs) -> Result<FrostBuildStats> {
    if !args.frost.is_dir() {
        bail!("白霜词库目录不存在: {}", args.frost.display());
    }
    let mut stats = FrostBuildStats::default();
    // (key, value) -> (scaled_weight, raw_weight)
    let mut entries: HashMap<(String, String), (i64, i64)> = HashMap::with_capacity(900_000);

    // 1. 读入核心单字表（8105 + 41448）
    for rel in CORE_SINGLE_FILES {
        let path = args.frost.join(rel);
        if !path.is_file() {
            bail!("缺少白霜核心单字表: {}", path.display());
        }
        for (key, value, raw) in parse_rime_dict_file(&path)? {
            let scaled = scale_weight(raw, args.scale_single);
            let slot = entries.entry((key, value)).or_insert((scaled, raw));
            if scaled > slot.0 {
                *slot = (scaled, raw);
            }
        }
    }
    stats.single_rows = entries.len();

    // 2. 读入核心词组表（base + ext + others）
    let before_phrases = entries.len();
    for rel in CORE_PHRASE_FILES {
        let path = args.frost.join(rel);
        if !path.is_file() {
            bail!("缺少白霜核心词库文件: {}", path.display());
        }
        for (key, value, raw) in parse_rime_dict_file(&path)? {
            let is_single = !key.contains('\'');
            let scaled = scale_weight(
                raw,
                if is_single {
                    args.scale_single
                } else {
                    args.scale_phrase
                },
            );
            let slot = entries.entry((key, value)).or_insert((scaled, raw));
            if scaled > slot.0 {
                *slot = (scaled, raw);
            }
        }
    }
    stats.core_phrase_rows = entries.len().saturating_sub(before_phrases);

    // 3. 可选合入细胞词库（只补缺词，绝不覆写核心词库已校准的权重）
    let cell_dir = args.frost.join("cn_dicts_cell");
    if cell_dir.is_dir() && (args.curated_cells || args.cell_min_weight > 0) {
        let curated_set: HashSet<&str> = CURATED_CELL_FILES.iter().copied().collect();
        let mut cell_paths: Vec<PathBuf> = fs::read_dir(&cell_dir)?
            .filter_map(Result::ok)
            .map(|e| e.path())
            .filter(|p| p.extension().is_some_and(|ext| ext == "yaml"))
            .collect();
        cell_paths.sort();

        // 细胞词库内部先按最大原始权重归并，再只向核心缺口补齐。
        let mut cell_candidates: HashMap<(String, String), i64> = HashMap::new();
        for path in cell_paths {
            let Some(file_name) = path.file_name().and_then(|n| n.to_str()) else {
                continue;
            };
            let is_curated = curated_set.contains(file_name);
            let min_w = if is_curated && args.curated_cells {
                args.curated_cell_min_weight
            } else if args.cell_min_weight > 0 {
                args.cell_min_weight
            } else {
                continue;
            };
            for (key, value, raw) in parse_rime_dict_file(&path)? {
                if raw < min_w {
                    continue;
                }
                let id = (key, value);
                if entries.contains_key(&id) {
                    continue;
                }
                let slot = cell_candidates.entry(id).or_insert(raw);
                if raw > *slot {
                    *slot = raw;
                }
            }
        }
        for ((key, value), raw) in cell_candidates {
            let is_single = !key.contains('\'');
            let scaled = scale_weight(
                raw,
                if is_single {
                    args.scale_single
                } else {
                    args.scale_phrase
                },
            );
            entries.insert((key, value), (scaled, raw));
            stats.cell_added_rows += 1;
        }
    }

    // 4. 从基线库补齐缺失单字读音，并读取 quick_parases / sentence_excluded
    let mut quick_phrases: Vec<(String, String, i64)> = Vec::new();
    let mut sentence_excluded: Vec<(String, i64)> = Vec::new();
    if let Some(base_db) = args.base_db.as_deref() {
        let base_conn = sqlite::open_read_only(base_db)
            .with_context(|| format!("打开基线拼音库失败: {}", base_db.display()))?;
        let single_tables: Vec<String> = {
            let mut stmt = base_conn.prepare(
                "SELECT name FROM sqlite_master WHERE type='table' AND name LIKE 'tbl_1_%' ORDER BY name",
            )?;
            let out = stmt
                .query_map([], |r| r.get(0))?
                .collect::<rusqlite::Result<Vec<_>>>()?;
            out
        };
        for table in single_tables {
            let mut stmt = base_conn.prepare(&format!("SELECT key, value, weight FROM {table}"))?;
            let rows = stmt.query_map([], |r| {
                Ok((r.get::<_, String>(0)?, r.get::<_, String>(1)?, r.get::<_, i64>(2)?))
            })?;
            for row in rows {
                let (key, value, weight) = row?;
                if msime::pinyin_table(&key).is_none() {
                    continue;
                }
                let id = (key, value);
                match entries.entry(id) {
                    std::collections::hash_map::Entry::Vacant(slot) => {
                        slot.insert((weight.max(0), 1));
                        stats.base_single_backfilled += 1;
                    }
                    std::collections::hash_map::Entry::Occupied(mut slot) => {
                        // 白霜 41448 里标 0 权的罕见单字（如 `fiao->覅`、`nun->黁`），若基线有正权重则承接，保证音节频度表覆盖全部标准音节。
                        if slot.get().0 == 0 && weight > 0 {
                            *slot.get_mut() = (weight, 1);
                            stats.base_single_backfilled += 1;
                        }
                    }
                }
            }
        }
        if table_exists(&base_conn, "quick_parases")? {
            let mut stmt =
                base_conn.prepare("SELECT key, value, weight FROM quick_parases ORDER BY rowid")?;
            let rows = stmt.query_map([], |r| {
                Ok((r.get::<_, String>(0)?, r.get::<_, String>(1)?, r.get::<_, i64>(2)?))
            })?;
            for row in rows {
                quick_phrases.push(row?);
            }
        }
        if table_exists(&base_conn, "sentence_excluded")? {
            let mut stmt =
                base_conn.prepare("SELECT value, exempt FROM sentence_excluded ORDER BY value")?;
            let rows = stmt.query_map([], |r| Ok((r.get::<_, String>(0)?, r.get::<_, i64>(1)?)))?;
            for row in rows {
                sentence_excluded.push(row?);
            }
        }
        // 可选：在共享 2–4 字词的温和比值区间 [0.08, 12.0] 内融合基线（万象）同音词校准权重。
        if args.wanxiang_blend != WanxiangBlend::None {
            let phrase_tables: Vec<String> = {
                let mut stmt = base_conn.prepare(
                    "SELECT name FROM sqlite_master WHERE type='table' AND (name LIKE 'tbl_2_%' OR name LIKE 'tbl_3_%' OR name LIKE 'tbl_4_%') ORDER BY name",
                )?;
                let out = stmt
                    .query_map([], |r| r.get(0))?
                    .collect::<rusqlite::Result<Vec<_>>>()?;
                out
            };
            for table in phrase_tables {
                let mut stmt =
                    base_conn.prepare(&format!("SELECT key, value, weight FROM {table}"))?;
                let rows = stmt.query_map([], |r| {
                    Ok((
                        r.get::<_, String>(0)?,
                        r.get::<_, String>(1)?,
                        r.get::<_, i64>(2)?,
                    ))
                })?;
                for row in rows {
                    let (key, value, base_w) = row?;
                    if base_w <= 0 {
                        continue;
                    }
                    let Some((frost_w, _raw)) = entries.get_mut(&(key, value)) else {
                        continue;
                    };
                    if *frost_w <= 0 {
                        continue;
                    }
                    let ratio = (*frost_w as f64) / (base_w as f64);
                    if (WANXIANG_BLEND_MIN_RATIO..=WANXIANG_BLEND_MAX_RATIO).contains(&ratio) {
                        let blended = match args.wanxiang_blend {
                            WanxiangBlend::None => *frost_w,
                            WanxiangBlend::Geo => {
                                ((*frost_w as f64) * (base_w as f64)).sqrt().round().max(1.0) as i64
                            }
                            WanxiangBlend::Adopt => base_w,
                        };
                        if blended != *frost_w {
                            *frost_w = blended;
                            stats.wanxiang_blended += 1;
                        }
                    }
                }
            }
        }
    }

    // 5. 施加读音纠错表（宽容模式：白霜已修好的跳过，仍存在错音的删旧并保底正确读音）
    if let Some(corr_path) = args.reading_corrections.as_deref() {
        let corr_text = fs::read_to_string(corr_path)
            .with_context(|| format!("读取读音纠错表失败: {}", corr_path.display()))?;
        for corr in msime::parse_reading_corrections(&corr_text)? {
            if let Some((old_w, old_raw)) = entries.remove(&(corr.wrong.clone(), corr.value.clone()))
            {
                stats.reading_corrections_applied += 1;
                let slot = entries
                    .entry((corr.correct, corr.value))
                    .or_insert((old_w, old_raw));
                if old_w > slot.0 {
                    *slot = (old_w, old_raw);
                }
            }
        }
    }

    // 6. 压制已知碎片词、清洗粗俗组合碎片并压低粗俗词本体权重、清理零权超长尾词
    for &(key, value, cap) in FRAGMENT_KEY_CAPS {
        if let Some((w, _)) = entries.get_mut(&(key.to_owned(), value.to_owned())) {
            if *w > cap {
                *w = cap;
            }
        }
    }
    sanitize_offensive_entries(&mut entries, &sentence_excluded, &mut stats)?;
    if args.drop_zero_multi_min_len >= 2 {
        let before = entries.len();
        entries.retain(|(key, _), &mut (_, raw)| {
            let syls = key.split('\'').count();
            !(syls >= args.drop_zero_multi_min_len && raw == 0)
        });
        stats.dropped_zero_long = before.saturating_sub(entries.len());
    }

    // 7. 按表分组并按 `(weight DESC, key ASC, value ASC)` 确定性排序，写入临时 SQLite 库
    let mut by_table: BTreeMap<String, Vec<(String, String, String, i64)>> = BTreeMap::new();
    for ((key, value), (weight, _)) in entries {
        let Some(table) = msime::pinyin_table(&key) else {
            continue;
        };
        let jp = jianpin(&key)?;
        by_table
            .entry(table)
            .or_default()
            .push((key, jp, value, weight));
    }
    for rows in by_table.values_mut() {
        rows.sort_unstable_by(|a, b| {
            b.3.cmp(&a.3)
                .then_with(|| a.0.cmp(&b.0))
                .then_with(|| a.2.cmp(&b.2))
        });
    }

    if let Some(parent) = args.out.parent() {
        fs::create_dir_all(parent)?;
    }
    let tmp_path = args.out.with_extension("db.frost.tmp");
    if tmp_path.exists() {
        fs::remove_file(&tmp_path)?;
    }

    {
        let mut conn = sqlite::open(&tmp_path)?;
        let tx = conn.transaction()?;
        let all_tables = msime::quanpin_tables();
        for table in &all_tables {
            tx.execute_batch(&CREATE_QUANPIN_TABLE.replace("{}", table))?;
            if let Some(rows) = by_table.get(table) {
                let mut stmt = tx.prepare(&format!(
                    "INSERT INTO {table} (key, jp, value, weight) VALUES (?1, ?2, ?3, ?4)"
                ))?;
                for (key, jp, value, weight) in rows {
                    stmt.execute(params![key, jp, value, weight])?;
                }
            }
            let suffix = table.trim_start_matches("tbl_");
            tx.execute_batch(&format!(
                "CREATE INDEX idx_key_{suffix} ON {table}(key); CREATE INDEX idx_jp_{suffix} ON {table}(jp);"
            ))?;
        }

        tx.execute_batch(CREATE_QUICK_PHRASE_TABLE)?;
        {
            let mut stmt = tx.prepare(
                "INSERT OR IGNORE INTO quick_parases (key, value, weight) VALUES (?1, ?2, ?3)",
            )?;
            for (k, v, w) in &quick_phrases {
                stmt.execute(params![k, v, w])?;
            }
        }
        tx.execute_batch(
            "CREATE INDEX idx_quick_parases_key_weight ON quick_parases(\"key\", \"weight\" DESC);",
        )?;

        if !sentence_excluded.is_empty() {
            tx.execute_batch(SENTENCE_EXCLUDED_SCHEMA)?;
            let mut stmt =
                tx.prepare("INSERT INTO sentence_excluded (value, exempt) VALUES (?1, ?2)")?;
            for (v, exempt) in &sentence_excluded {
                stmt.execute(params![v, exempt])?;
            }
        }

        tx.execute_batch(METADATA_SCHEMA)?;
        tx.execute(
            "INSERT OR REPLACE INTO metadata (name, value) VALUES ('format_version', ?1)",
            params![FORMAT_VERSION.to_string()],
        )?;
        tx.commit()?;
    }

    // 8. 可选运行移动端去繁杂与口语权重校准
    if args.apply_mobile_cleanse {
        let cstats = mobile_cleanse::cleanse_pinyin_db(&tmp_path)?;
        println!(
            "Applied mobile-cleanse: trad_deleted={} trad_or_cantonese_demoted={} boilerplate_capped={} spoken_boosted={}",
            cstats.trad_deleted,
            cstats.trad_or_cantonese_demoted,
            cstats.boilerplate_capped,
            cstats.spoken_boosted
        );
    }

    // 9. 统计索引、冻结为单文件 rollback-journal 格式并做完整性与格式版本校验
    {
        let conn = sqlite::open(&tmp_path)?;
        sqlite::analyze(&conn, false)?;
    }
    sqlite::freeze(&tmp_path)?;
    {
        let ro = sqlite::open_read_only(&tmp_path)?;
        sqlite::integrity_check(&ro)?;
        let version = check_format_version(&ro, "msime-pinyin.db")
            .map_err(|e| anyhow::anyhow!("校验 format_version 失败: {e}"))?;
        if version != FORMAT_VERSION {
            bail!("format_version 异常: {version} != {FORMAT_VERSION}");
        }
        let mut total = 0usize;
        for table in msime::quanpin_tables() {
            let cnt: i64 = ro.query_row(&format!("SELECT COUNT(*) FROM {table}"), [], |r| r.get(0))?;
            total += cnt as usize;
        }
        stats.total_rows = total;
    }

    fs::rename(&tmp_path, &args.out).with_context(|| {
        format!(
            "原子替换输出词库失败: {} -> {}",
            tmp_path.display(),
            args.out.display()
        )
    })?;
    stats.db_bytes = fs::metadata(&args.out)?.len();

    // 10. 可选联动重建 msime-glide.bin
    if let Some(glide_out) = args.glide_out.as_deref() {
        let en = args.english_db.as_deref().filter(|p| p.exists());
        let gstats = build_glide_lexicon_bin(&args.out, en, glide_out)
            .map_err(|e| anyhow::anyhow!("重建 msime-glide.bin 失败: {e}"))?;
        println!(
            "Rebuilt {}: quanpin={} english={} trie_nodes={} size={:.2} MB",
            glide_out.display(),
            gstats.quanpin_entries,
            gstats.english_entries,
            gstats.word_trie_nodes,
            gstats.total_bytes as f64 / (1024.0 * 1024.0)
        );
    }

    // 11. 可选同步更新 msime-dictionary-manifest.json 的摘要与体积
    if let Some(manifest_path) = args.manifest.as_deref() {
        update_manifest_pinyin_entry(manifest_path, &args.out, stats.db_bytes)?;
    }

    Ok(stats)
}

/// 按引擎内嵌粗俗词表与基线 `sentence_excluded` 的并集清洗白霜多字词：
/// - 含粗俗词的组合碎片（如 `最傻逼`/`楼主傻逼`/`别鸡巴`，非表内本体且未被豁免写法盖住）直接移除；
/// - 粗俗词本体权重封顶至 50，避免在前缀输入和九键歧义码首屏曝光，同时保留全拼完整输入时的可达性。
fn sanitize_offensive_entries(
    entries: &mut HashMap<(String, String), (i64, i64)>,
    sentence_excluded: &[(String, i64)],
    stats: &mut FrostBuildStats,
) -> Result<()> {
    let mut merged: BTreeMap<String, bool> = BTreeMap::new();
    for entry in parse_offensive_words(EMBEDDED_OFFENSIVE_WORDS)
        .map_err(|e| anyhow::anyhow!("解析内嵌粗俗词表失败: {e}"))?
    {
        merged.insert(entry.text, entry.exempt);
    }
    for (word, exempt) in sentence_excluded {
        merged.insert(word.clone(), *exempt != 0);
    }
    let exact_listed: HashSet<String> = merged
        .iter()
        .filter(|(_, &exempt)| !exempt)
        .map(|(w, _)| w.clone())
        .collect();
    let offensive_entries: Vec<OffensiveEntry> = merged
        .into_iter()
        .map(|(text, exempt)| OffensiveEntry { text, exempt })
        .collect();
    let Some(offensive) = OffensiveWords::from_entries(offensive_entries) else {
        return Ok(());
    };

    const OFFENSIVE_BASE_WEIGHT_CAP: i64 = 50;
    entries.retain(|(key, value), (weight, _)| {
        if !key.contains('\'') || !offensive.is_offensive(value) {
            return true;
        }
        if exact_listed.contains(value) {
            if *weight > OFFENSIVE_BASE_WEIGHT_CAP {
                *weight = OFFENSIVE_BASE_WEIGHT_CAP;
                stats.vulgar_capped += 1;
            }
            true
        } else {
            stats.vulgar_fragments_removed += 1;
            false
        }
    });
    Ok(())
}

fn table_exists(conn: &Connection, name: &str) -> Result<bool> {
    let exists: i64 = conn.query_row(
        "SELECT COUNT(*) FROM sqlite_master WHERE type='table' AND name=?1",
        params![name],
        |r| r.get(0),
    )?;
    Ok(exists > 0)
}

fn update_manifest_pinyin_entry(manifest_path: &Path, pinyin_db: &Path, size: u64) -> Result<()> {
    let raw = fs::read_to_string(manifest_path)
        .with_context(|| format!("读取词库清单失败: {}", manifest_path.display()))?;
    let mut doc: serde_json::Value = serde_json::from_str(&raw)?;
    let bytes = fs::read(pinyin_db)?;
    let sha = hex::encode(Sha256::digest(&bytes));
    if let Some(entry) = doc
        .pointer_mut("/files/msime-pinyin.db")
        .and_then(|v| v.as_object_mut())
    {
        entry.insert("sha256".to_owned(), serde_json::Value::String(sha));
        entry.insert("size".to_owned(), serde_json::Value::from(size));
    }
    let formatted = serde_json::to_string_pretty(&doc)? + "\n";
    let tmp = manifest_path.with_extension("json.tmp");
    fs::write(&tmp, formatted)?;
    fs::rename(&tmp, manifest_path)?;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use tempfile::tempdir;

    fn write_dict(path: &Path, body: &str) {
        if let Some(parent) = path.parent() {
            fs::create_dir_all(parent).unwrap();
        }
        fs::write(path, format!("---\nname: test\n...\n{body}\n")).unwrap();
    }

    #[test]
    fn frost_builder_scales_weights_merges_cells_without_overwriting_core_and_preserves_base_tables()
    {
        let dir = tempdir().unwrap();
        let frost = dir.path().join("rime-frost");
        write_dict(
            &frost.join("cn_dicts/8105.dict.yaml"),
            "的\tde\t10000\n好\thao\t500\n绿\tlv\t100",
        );
        write_dict(&frost.join("cn_dicts/41448.dict.yaml"), "〇\tling\t0");
        write_dict(
            &frost.join("cn_dicts/base.dict.yaml"),
            "老师\tlao shi\t1000\n老是\tlao shi\t100\n会议\thui yi\t5364\n回忆\thui yi\t15359\n阅读权限\tyue du quan xian\t13\n门的\tmen de\t1057\n闷的\tmen de\t100\n调优\tdiao you\t50\n调优\ttiao you\t60\n最傻逼\tzui sha bi\t300\n傻逼\tsha bi\t500",
        );
        write_dict(
            &frost.join("cn_dicts/ext.dict.yaml"),
            "测试零权长词\tce shi ling quan chang ci\t0",
        );
        write_dict(&frost.join("cn_dicts/others.dict.yaml"), "旅游\tlv you\t500");
        write_dict(
            &frost.join("cn_dicts_cell/exthot.dict.yaml"),
            // 尝试覆盖核心词「老师」的权重应被忽略，新增「物理机」应被收录
            "老师\tlao shi\t999999\n物理机\twu li ji\t90",
        );
        write_dict(
            &frost.join("cn_dicts_cell/composite.dict.yaml"),
            "高频细胞词\tgao pin xi bao ci\t50\n低频过滤词\tdi pin guo lv ci\t5",
        );

        // 构造基线库：包含 n->嗯、万象校准后的 会议>回忆、旧论坛污染词 阅读权限、quick_parases、sentence_excluded
        let base_db = dir.path().join("base.db");
        {
            let conn = sqlite::open(&base_db).unwrap();
            conn.execute_batch(
                "CREATE TABLE tbl_1_n(key TEXT, jp TEXT, value TEXT, weight INTEGER);
                 INSERT INTO tbl_1_n VALUES('n','n','嗯',6893754);
                 CREATE TABLE tbl_2_h(key TEXT, jp TEXT, value TEXT, weight INTEGER);
                 INSERT INTO tbl_2_h VALUES('hui''yi','hy','会议',443688),('hui''yi','hy','回忆',154946);
                 CREATE TABLE tbl_4_y(key TEXT, jp TEXT, value TEXT, weight INTEGER);
                 INSERT INTO tbl_4_y VALUES('yue''du''quan''xian','ydqx','阅读权限',501939);
                 CREATE TABLE quick_parases(key TEXT NOT NULL, value TEXT NOT NULL, weight INTEGER NOT NULL DEFAULT 0, UNIQUE(key,value));
                 INSERT INTO quick_parases VALUES('yyds','永远滴神',10);
                 CREATE TABLE sentence_excluded(value TEXT NOT NULL PRIMARY KEY, exempt INTEGER NOT NULL DEFAULT 0);
                 INSERT INTO sentence_excluded VALUES('测试脏词',0);",
            )
            .unwrap();
        }

        let corr = dir.path().join("corrections.txt");
        fs::write(&corr, "调优\tdiao'you\ttiao'you\n").unwrap();

        let out_db = dir.path().join("msime-pinyin.db");
        let args = FrostPinyinArgs {
            frost,
            out: out_db.clone(),
            base_db: Some(base_db),
            reading_corrections: Some(corr),
            curated_cells: true,
            curated_cell_min_weight: 1,
            cell_min_weight: 20,
            drop_zero_multi_min_len: 5,
            scale_single: DEFAULT_SINGLE_SCALE,
            scale_phrase: DEFAULT_PHRASE_SCALE,
            apply_mobile_cleanse: true,
            wanxiang_blend: WanxiangBlend::Adopt,
            english_db: None,
            glide_out: None,
            manifest: None,
        };

        let stats = build_frost_pinyin(&args).unwrap();
        assert_eq!(stats.base_single_backfilled, 1);
        assert_eq!(stats.reading_corrections_applied, 1);
        assert_eq!(stats.dropped_zero_long, 1);

        let conn = sqlite::open_read_only(&out_db).unwrap();
        assert_eq!(
            check_format_version(&conn, "msime-pinyin.db").unwrap(),
            FORMAT_VERSION
        );
        // 核对单字缩放与基线回填
        let de_w: i64 = conn
            .query_row(
                "SELECT weight FROM tbl_1_d WHERE key='de' AND value='的'",
                [],
                |r| r.get(0),
            )
            .unwrap();
        assert_eq!(de_w, 295_800);
        let en_w: i64 = conn
            .query_row(
                "SELECT weight FROM tbl_1_n WHERE key='n' AND value='嗯'",
                [],
                |r| r.get(0),
            )
            .unwrap();
        assert_eq!(en_w, 6_893_754);

        // 核对细胞词库不覆写核心词频（老师应被 mobile-cleanse 托底至 4_200_000 而非细胞词库的 999999*28.89）
        let laoshi_w: i64 = conn
            .query_row(
                "SELECT weight FROM tbl_2_l WHERE key='lao''shi' AND value='老师'",
                [],
                |r| r.get(0),
            )
            .unwrap();
        assert_eq!(laoshi_w, 4_200_000);

        // 核对细胞词库按门槛收录
        let wuliji: i64 = conn
            .query_row(
                "SELECT weight FROM tbl_3_w WHERE key='wu''li''ji' AND value='物理机'",
                [],
                |r| r.get(0),
            )
            .unwrap();
        assert_eq!(wuliji, scale_weight(90, DEFAULT_PHRASE_SCALE));

        let filtered_cnt: i64 = conn
            .query_row(
                "SELECT COUNT(*) FROM tbl_5_d WHERE value='低频过滤词'",
                [],
                |r| r.get(0),
            )
            .unwrap();
        assert_eq!(filtered_cnt, 0);

        // 核对读音纠错已删错音
        let wrong_cnt: i64 = conn
            .query_row(
                "SELECT COUNT(*) FROM tbl_2_d WHERE key='diao''you' AND value='调优'",
                [],
                |r| r.get(0),
            )
            .unwrap();
        assert_eq!(wrong_cnt, 0);

        // 核对碎片压制：闷的 > 门的
        let mende_good: i64 = conn
            .query_row(
                "SELECT weight FROM tbl_2_m WHERE key='men''de' AND value='闷的'",
                [],
                |r| r.get(0),
            )
            .unwrap();
        let mende_frag: i64 = conn
            .query_row(
                "SELECT weight FROM tbl_2_m WHERE key='men''de' AND value='门的'",
                [],
                |r| r.get(0),
            )
            .unwrap();
        assert!(mende_good > mende_frag);

        // 核对万象温和融合：会议/回忆（比值 0.35 / 2.86）恢复 会议 > 回忆；白霜已清洗的 阅读权限（比值 0.00075）绝不被旧库恢复
        let huiyi_meet: i64 = conn
            .query_row(
                "SELECT weight FROM tbl_2_h WHERE key='hui''yi' AND value='会议'",
                [],
                |r| r.get(0),
            )
            .unwrap();
        let huiyi_mem: i64 = conn
            .query_row(
                "SELECT weight FROM tbl_2_h WHERE key='hui''yi' AND value='回忆'",
                [],
                |r| r.get(0),
            )
            .unwrap();
        assert!(huiyi_meet > huiyi_mem, "温和区间同音词应吸收万象校准使 会议 > 回忆");
        let ydqx: i64 = conn
            .query_row(
                "SELECT weight FROM tbl_4_y WHERE key='yue''du''quan''xian' AND value='阅读权限'",
                [],
                |r| r.get(0),
            )
            .unwrap();
        assert_eq!(ydqx, scale_weight(13, DEFAULT_PHRASE_SCALE), "白霜已清洗的论坛模板词不得被旧库恢复");

        // 核对粗俗词碎片被剔除、粗俗词本体被压低
        assert_eq!(stats.vulgar_fragments_removed, 1);
        assert_eq!(stats.vulgar_capped, 1);
        let vulgar_frag: i64 = conn
            .query_row(
                "SELECT COUNT(*) FROM tbl_3_z WHERE value='最傻逼'",
                [],
                |r| r.get(0),
            )
            .unwrap();
        assert_eq!(vulgar_frag, 0, "含粗俗词的碎片应被剔除");
        let vulgar_base: i64 = conn
            .query_row(
                "SELECT weight FROM tbl_2_s WHERE key='sha''bi' AND value='傻逼'",
                [],
                |r| r.get(0),
            )
            .unwrap();
        assert!(vulgar_base <= 50, "粗俗词本体权重应被压低至 50 以下");

        // 核对辅助表保留
        let qp_cnt: i64 = conn
            .query_row("SELECT COUNT(*) FROM quick_parases", [], |r| r.get(0))
            .unwrap();
        assert_eq!(qp_cnt, 1);
        let se_cnt: i64 = conn
            .query_row("SELECT COUNT(*) FROM sentence_excluded", [], |r| r.get(0))
            .unwrap();
        assert_eq!(se_cnt, 1);
    }
}
