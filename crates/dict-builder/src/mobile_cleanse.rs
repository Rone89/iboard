//! 移动端中文词库去噪重加权与口语化 Bigram 增强（`msime-dict-build mobile-cleanse`）：
//! 1. 利用 OpenCC `traditional_to_simplified` 清除简体多字表里的繁体重复行，并压低粤语/非规范异形词；
//! 2. 消除老论坛/下载站模板词（阅读权限、软件类别、最后发表等）与古风/三国网文专名失真权重，拉回日常口语高频词水位；
//! 3. 补救 `ngram.rs` 贪心最长匹配把 `去医院`/`打电话`/`看电影`/`点外卖`/`取快递`/`发地址` 等吞成单条 3–4 字词造成的 Bigram 缺失：
//!    从清洗后的 3–4 字词按子词拆解并结合随包八股文 `.gram` 交叉验证，增量回补到 `msime-bigram.bin`（保持 `MSNG` v1 逐字节格式兼容）；
//! 4. 同步调用 `build_glide_lexicon_bin` 重建 `msime-glide.bin`，让 26 键与 9 键滑行即时受益。

use std::collections::{HashMap, HashSet};
use std::path::{Path, PathBuf};

use anyhow::{bail, Context, Result};
use clap::Args;
use msime_client_base::chinese_conversion::traditional_to_simplified;
use msime_engine::build_glide_lexicon_bin;
use msime_engine::octagram::{GramConfig, GramDb};
use rusqlite::{params, Connection};

const MSNG_MAGIC: &[u8; 4] = b"MSNG";
const MSNG_VERSION: u32 = 1;
const BIGRAM_CLAMP: f32 = 3.0;

/// 粤语专属常用字：简体普通话多字词表里若混入这些字（如 `咗添`、`點解`、`邊個`），一律压至极低底分。
const CANTONESE_ONLY_CHARS: &[char] = &[
    '咗', '嘅', '啲', '佢', '喺', '唔', '咁', '嘢', '睇', '冇', '嚟', '嗰', '啩', '乜', '撚',
    '柒', '鳩',
];

/// 老论坛/下载站模板词、冷门异形词、古风虚词与三国/贴吧高污染专名的合理权重上限。
const WEIGHT_CAPS: &[(&str, i64)] = &[
    // 极端异形词（原权重 248 万几乎追平「什么」）
    ("甚么", 500),
    // Discuz 论坛与老软件下载站模板词（原权重 20–50 万）
    ("阅读权限", 2_000),
    ("软件类别", 2_000),
    ("软件大小", 2_000),
    ("软件语言", 2_000),
    ("软件授权", 2_000),
    ("软件评级", 1_500),
    ("软件性质", 1_500),
    ("最后发表", 3_000),
    ("发表回复", 3_000),
    ("查看完整版本", 1_000),
    ("积分规则", 2_000),
    ("在线时间", 5_000),
    ("注册时间", 8_000),
    ("解压密码", 6_000),
    ("下载地址", 12_000),
    ("运行环境", 8_000),
    ("论坛首页", 2_000),
    ("楼主", 18_000),
    ("顶贴", 4_000),
    ("沙发", 55_000),
    ("产品经理", 48_000),
    // 古风/网文高频书面虚词（避免碾压现代口语词如 超市/商店/外卖/快递）
    ("便是", 45_000),
    ("乃是", 28_000),
    ("亦是", 28_000),
    ("却是", 45_000),
    ("岂不", 22_000),
    ("何须", 15_000),
    ("须知", 18_000),
    ("莫非", 25_000),
    ("尔等", 8_000),
    ("吾等", 8_000),
    ("汝等", 5_000),
    ("皆因", 12_000),
    ("盖因", 6_000),
    // 三国/历史专名（原贴吧/三国杀语料导致张辽 20.5 万碾压香蕉 7.8 万）
    ("张辽", 25_000),
    ("曹操", 65_000),
    ("刘备", 55_000),
    ("孙权", 35_000),
    ("吕布", 40_000),
    ("关羽", 55_000),
    ("张飞", 45_000),
    ("赵云", 45_000),
    ("周瑜", 35_000),
    ("司马懿", 45_000),
    ("典韦", 18_000),
    ("许褚", 18_000),
    ("郭嘉", 22_000),
    ("荀彧", 18_000),
    ("貂蝉", 30_000),
    ("董卓", 25_000),
    ("袁绍", 20_000),
    ("马超", 25_000),
    ("黄忠", 20_000),
    ("魏延", 18_000),
    ("姜维", 18_000),
    ("孙策", 20_000),
    ("陆逊", 20_000),
    ("贾诩", 15_000),
    ("庞统", 18_000),
    ("徐晃", 15_000),
    ("甘宁", 18_000),
    ("吕蒙", 18_000),
    ("曹丕", 20_000),
    ("曹植", 20_000),
];

/// 现代移动日常口语核心词温和托底水位（仅做下限托底 `weight.max(floor)`，不破坏原本更高的日常词频）。
const SPOKEN_WEIGHT_FLOORS: &[(&str, i64)] = &[
    // 称谓与高频人际（修正「老是 > 老师」与家人称呼偏低）
    ("老师", 4_200_000),
    ("爸爸", 680_000),
    ("妈妈", 720_000),
    ("哥哥", 480_000),
    ("姐姐", 460_000),
    ("弟弟", 420_000),
    ("妹妹", 420_000),
    ("爷爷", 380_000),
    ("奶奶", 380_000),
    ("朋友", 1_600_000),
    ("同事", 550_000),
    ("同学", 650_000),
    // 高频聊天寒暄与状态（修正「前锋 > 稍等」、早晚安/困饿偏低）
    ("谢谢", 650_000),
    ("稍等", 180_000),
    ("早安", 120_000),
    ("晚安", 240_000),
    ("没事", 420_000),
    ("好的", 1_600_000),
    ("明天", 520_000),
    ("昨天", 520_000),
    ("周末", 380_000),
    ("上班", 480_000),
    ("下班", 380_000),
    ("回家", 560_000),
    ("睡觉", 440_000),
    ("起床", 300_000),
    ("洗澡", 280_000),
    ("吃饭", 680_000),
    ("困了", 140_000),
    ("饿了", 180_000),
    ("累了", 220_000),
    ("开心", 520_000),
    ("哈哈", 650_000),
    // 饮食高频词（修正 报废/保费/奥迪/保底>草莓、博弈/案子/板子>包子、张辽>香蕉）
    ("水果", 420_000),
    ("蔬菜", 280_000),
    ("草莓", 240_000),
    ("香蕉", 240_000),
    ("苹果", 580_000),
    ("西瓜", 260_000),
    ("葡萄", 200_000),
    ("橙子", 180_000),
    ("蓝莓", 150_000),
    ("桃子", 180_000),
    ("包子", 240_000),
    ("饺子", 240_000),
    ("饼干", 200_000),
    ("米饭", 280_000),
    ("面条", 240_000),
    ("面包", 240_000),
    ("鸡蛋", 280_000),
    ("牛奶", 300_000),
    ("酸奶", 200_000),
    ("豆浆", 180_000),
    ("咖啡", 560_000),
    ("奶茶", 280_000),
    ("茶叶", 240_000),
    ("火锅", 320_000),
    ("烧烤", 240_000),
    ("外卖", 360_000),
    ("早饭", 180_000),
    ("午饭", 200_000),
    ("晚饭", 220_000),
    ("早餐", 220_000),
    // 生活场所、交通与事务（修正 便是>超市、专项/转向>转账）
    ("超市", 420_000),
    ("商店", 280_000),
    ("医院", 780_000),
    ("地址", 540_000),
    ("快递", 340_000),
    ("转账", 260_000),
    ("付款", 220_000),
    ("退款", 200_000),
    ("发票", 200_000),
    ("订单", 260_000),
    ("客服", 240_000),
    ("地铁", 320_000),
    ("高铁", 240_000),
    ("打车", 220_000),
    ("酒店", 360_000),
    ("民宿", 180_000),
    ("机场", 300_000),
    ("商场", 280_000),
    ("公园", 280_000),
    ("餐厅", 240_000),
    ("食堂", 200_000),
    ("消息", 650_000),
    ("电话", 580_000),
    ("微信", 800_000),
    ("邮件", 340_000),
    ("短信", 220_000),
    ("充电器", 180_000),
    ("充电宝", 180_000),
    ("数据线", 160_000),
    ("取件码", 160_000),
    ("验证码", 220_000),
    // 现代高频口语与合理网络词
    ("避雷", 85_000),
    ("平替", 55_000),
    ("种草", 85_000),
    ("打卡", 140_000),
    ("测评", 120_000),
    ("社恐", 85_000),
    ("摆烂", 85_000),
    ("躺平", 120_000),
    ("内卷", 160_000),
    ("打工人", 140_000),
    ("显眼包", 35_000),
    ("哈基米", 25_000),
    ("性价比", 220_000),
    ("松弛感", 45_000),
    ("情绪价值", 55_000),
    ("氛围感", 55_000),
];

/// 单字常见动词/介词/人称/时间前缀：用于在 `.gram` 漏收较新移动端 3 字词（如 `取快递`/`发地址`/`点外卖`）时，安全许可 `1+2` 反吞词拆解。
const SPOKEN_PREFIX_CHARS: &[char] = &[
    '去', '来', '吃', '喝', '买', '卖', '点', '取', '发', '给', '帮', '找', '问', '打', '看', '玩',
    '写', '做', '开', '关', '送', '收', '坐', '住', '聊', '约', '请', '快', '很', '好', '太', '最',
    '想', '要', '能', '会', '在', '到', '回', '上', '下', '我', '你', '他', '她', '这', '那', '别',
    '没', '不', '先', '再', '刚', '还', '都', '就', '已', '正', '多', '少', '早', '晚',
];

/// 高频移动口语搭配补充（部分未以单条 3–4 字词出现在 `msime-pinyin.db` 中，经 `.gram` 交叉确认后补齐 `msime-bigram.bin`）。
const CURATED_SPOKEN_PAIRS: &[(&str, &str, f32)] = &[
    ("去", "医院", 2.80),
    ("去", "超市", 2.40),
    ("去", "商店", 1.90),
    ("去", "机场", 2.20),
    ("去", "公司", 2.20),
    ("去", "吃饭", 2.50),
    ("吃", "草莓", 2.40),
    ("吃", "包子", 2.20),
    ("吃", "香蕉", 2.20),
    ("吃", "饺子", 2.40),
    ("吃", "饼干", 1.90),
    ("吃", "米饭", 2.30),
    ("吃", "面条", 2.30),
    ("吃", "水果", 2.40),
    ("吃", "火锅", 2.50),
    ("吃", "烧烤", 2.20),
    ("吃", "外卖", 2.20),
    ("点", "外卖", 2.50),
    ("点", "奶茶", 2.20),
    ("点", "咖啡", 2.10),
    ("喝", "奶茶", 2.40),
    ("喝", "咖啡", 2.60),
    ("喝", "牛奶", 2.30),
    ("喝", "酸奶", 2.00),
    ("买", "水果", 2.40),
    ("买", "草莓", 2.10),
    ("买", "香蕉", 2.10),
    ("买", "包子", 2.00),
    ("买", "饺子", 2.00),
    ("买", "蔬菜", 2.20),
    ("买", "咖啡", 2.10),
    ("买", "奶茶", 2.10),
    ("取", "快递", 2.50),
    ("寄", "快递", 2.30),
    ("收", "快递", 2.20),
    ("发", "地址", 2.40),
    ("发", "微信", 2.50),
    ("发", "消息", 2.50),
    ("发", "邮件", 2.30),
    ("发", "照片", 2.30),
    ("发", "视频", 2.10),
    ("打", "电话", 2.80),
    ("看", "电影", 2.60),
    ("找", "老师", 2.30),
    ("问", "老师", 2.40),
    ("请", "稍等", 2.40),
    ("坐", "地铁", 2.50),
    ("坐", "高铁", 2.40),
    ("坐", "飞机", 2.30),
    ("订", "酒店", 2.40),
    ("住", "酒店", 2.20),
    ("我", "下班", 2.10),
    ("我", "回家", 2.20),
    ("我", "上班", 2.00),
    ("快", "睡觉", 2.30),
    ("早点", "睡觉", 2.40),
    ("好", "困了", 2.10),
    ("好", "饿了", 2.10),
    ("好", "累了", 2.10),
    ("明天", "上班", 2.30),
    ("明天", "休息", 2.10),
    ("周末", "休息", 2.10),
    ("给", "转账", 1.90),
    ("申请", "退款", 2.30),
    ("开发", "发票", 1.60),
    ("联系", "客服", 2.40),
];

#[derive(Args)]
pub(crate) struct MobileCleanseArgs {
    /// 待清洗的 `msime-pinyin.db`（原地事务更新）。
    #[arg(long, value_name = "PATH")]
    pub pinyin_db: PathBuf,
    /// 可选的 `msime-english.db`，用于重建 `msime-glide.bin`。
    #[arg(long, value_name = "PATH")]
    pub english_db: Option<PathBuf>,
    /// 原有 `msime-bigram.bin`，保留其全部已有二元组并增量回补口语子词搭配。
    #[arg(long, value_name = "PATH")]
    pub bigram_in: PathBuf,
    /// 内置八股文 `.gram` 模型路径，用于现代汉语搭配交叉验证。
    #[arg(long, value_name = "PATH")]
    pub gram_model: PathBuf,
    /// 输出 `msime-bigram.bin` 路径（未指定时仅在 `--probe` 下只读探测）。
    #[arg(long, value_name = "PATH")]
    pub bigram_out: Option<PathBuf>,
    /// 输出 `msime-glide.bin` 路径（指定时从清洗后的词库重建）。
    #[arg(long, value_name = "PATH")]
    pub glide_out: Option<PathBuf>,
    /// 只读探测 `.gram` 在典型失真词与口语搭配上的实际打分，不修改任何文件。
    #[arg(long)]
    pub probe: bool,
}

pub(crate) fn run(args: &MobileCleanseArgs) -> Result<()> {
    let gram = GramDb::load(&args.gram_model)
        .with_context(|| format!("加载语法模型失败: {}", args.gram_model.display()))?;
    if args.probe {
        run_probe(&args.pinyin_db, &gram)?;
        return Ok(());
    }
    let Some(bigram_out) = args.bigram_out.as_deref() else {
        bail!("非探测模式必须指定 --bigram-out");
    };
    let stats = cleanse_pinyin_db(&args.pinyin_db)?;
    println!(
        "Cleaned msime-pinyin.db: trad_deleted={} trad_or_cantonese_demoted={} boilerplate_capped={} spoken_boosted={}",
        stats.trad_deleted,
        stats.trad_or_cantonese_demoted,
        stats.boilerplate_capped,
        stats.spoken_boosted
    );
    let bigram_stats = augment_bigram_bin(&args.pinyin_db, &args.bigram_in, bigram_out, &gram)?;
    println!(
        "Built {}: base_entries={} subphrase_added={} curated_added={} total_entries={}",
        bigram_out.display(),
        bigram_stats.base_entries,
        bigram_stats.subphrase_added,
        bigram_stats.curated_added,
        bigram_stats.total_entries
    );
    if let Some(glide_out) = args.glide_out.as_deref() {
        let en = args.english_db.as_deref().filter(|p| p.exists());
        let gstats = build_glide_lexicon_bin(&args.pinyin_db, en, glide_out)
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
    Ok(())
}

/// 查询上下文 `prev` 接续 `next` 在 `.gram` 中的搭配增益（高于 `non_collocation_penalty` 的差值）。
fn gram_pair_gain(gram: &GramDb, prev: &str, next: &str, cfg: &GramConfig) -> f64 {
    let score = gram.query(prev, next, false, cfg);
    (score - cfg.non_collocation_penalty).max(0.0)
}

fn fnv1a64_pair(a: &str, b: &str) -> u64 {
    let mut digest: u64 = 0xcbf2_9ce4_8422_2325;
    for byte in a.as_bytes().iter().chain(&[0u8]).chain(b.as_bytes()) {
        digest = (digest ^ u64::from(*byte)).wrapping_mul(0x100_0000_01b3);
    }
    digest
}

fn is_han_word(s: &str) -> bool {
    !s.is_empty() && s.chars().all(|c| ('\u{4e00}'..='\u{9fff}').contains(&c))
}

fn has_cantonese_only_char(s: &str) -> bool {
    s.chars().any(|c| CANTONESE_ONLY_CHARS.contains(&c))
}

fn run_probe(pinyin_db: &Path, gram: &GramDb) -> Result<()> {
    let conn = Connection::open(pinyin_db)?;
    let cfg = GramConfig::default();
    let pairs = [
        ("去", "医院"),
        ("去", "资源"),
        ("吃", "草莓"),
        ("吃", "保底"),
        ("吃", "包子"),
        ("吃", "博弈"),
        ("吃", "香蕉"),
        ("吃", "张辽"),
        ("点", "外卖"),
        ("取", "快递"),
        ("喝", "奶茶"),
        ("发", "地址"),
        ("找", "老师"),
        ("请", "稍等"),
        ("打", "电话"),
        ("看", "电影"),
    ];
    println!("=== GramDb spoken pair gain probe ===");
    for (a, b) in pairs {
        let gain = gram_pair_gain(gram, a, b, &cfg);
        println!("  {a:4} -> {b:4} : gain={gain:+.3}");
    }
    let count: i64 = conn.query_row(
        "SELECT COUNT(*) FROM sqlite_master WHERE type='table' AND name LIKE 'tbl_%'",
        [],
        |r| r.get(0),
    )?;
    println!("pinyin_db tables={count}");
    Ok(())
}

pub(crate) struct CleanseStats {
    pub trad_deleted: usize,
    pub trad_or_cantonese_demoted: usize,
    pub boilerplate_capped: usize,
    pub spoken_boosted: usize,
}

/// 对 `msime-pinyin.db` 执行确定性、可复现的移动端清洗与口语权重校正。
pub(crate) fn cleanse_pinyin_db(pinyin_db: &Path) -> Result<CleanseStats> {
    let mut conn = Connection::open(pinyin_db)
        .with_context(|| format!("打开拼音词库失败: {}", pinyin_db.display()))?;
    let tables: Vec<String> = {
        let mut stmt = conn.prepare(
            "SELECT name FROM sqlite_master WHERE type='table' AND name LIKE 'tbl_%' ORDER BY name",
        )?;
        let out = stmt
            .query_map([], |r| r.get(0))?
            .collect::<std::result::Result<Vec<_>, _>>()?;
        out
    };

    let cap_map: HashMap<&str, i64> = WEIGHT_CAPS.iter().copied().collect();
    let floor_map: HashMap<&str, i64> = SPOKEN_WEIGHT_FLOORS.iter().copied().collect();

    let mut stats = CleanseStats {
        trad_deleted: 0,
        trad_or_cantonese_demoted: 0,
        boilerplate_capped: 0,
        spoken_boosted: 0,
    };

    let tx = conn.transaction()?;
    for table in &tables {
        // 单字表（`tbl_1_*`）保留全部字形（繁简单字均由单字表支撑），只清洗多字词表。
        if table.starts_with("tbl_1_") {
            continue;
        }
        let rows: Vec<(i64, String, String, i64)> = {
            let mut stmt = tx.prepare(&format!("SELECT rowid, key, value, weight FROM {table}"))?;
            let out = stmt
                .query_map([], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?)))?
                .collect::<std::result::Result<Vec<_>, _>>()?;
            out
        };
        if rows.is_empty() {
            continue;
        }
        let existing_pairs: HashSet<(String, String)> = rows
            .iter()
            .map(|(_, k, v, _)| (k.clone(), v.clone()))
            .collect();

        let mut to_delete: Vec<i64> = Vec::new();
        let mut to_update: Vec<(i64, i64)> = Vec::new();

        for (rowid, key, value, weight) in &rows {
            let simp = traditional_to_simplified(value);
            if simp != *value {
                // 1) 同全拼键下已存在对应简体词的繁体重复行（如 `電話`/`喫飯`/`一個`/`時候`），直接删除。
                if existing_pairs.contains(&(key.clone(), simp)) {
                    to_delete.push(*rowid);
                    stats.trad_deleted += 1;
                    continue;
                }
                // 2) 无同键简体对应的繁体/粤语词（如 `點解`/`邊個`），压低到兜底水位。
                if *weight > 50 {
                    to_update.push((*rowid, 50));
                    stats.trad_or_cantonese_demoted += 1;
                }
                continue;
            }
            if has_cantonese_only_char(value) {
                if *weight > 50 {
                    to_update.push((*rowid, 50));
                    stats.trad_or_cantonese_demoted += 1;
                }
                continue;
            }

            let mut new_weight = *weight;
            if let Some(&cap) = cap_map.get(value.as_str()) {
                if new_weight > cap {
                    new_weight = cap;
                    stats.boilerplate_capped += 1;
                }
            }
            if let Some(&floor) = floor_map.get(value.as_str()) {
                if new_weight < floor {
                    new_weight = floor;
                    stats.spoken_boosted += 1;
                }
            }
            if new_weight != *weight {
                to_update.push((*rowid, new_weight));
            }
        }

        if !to_delete.is_empty() {
            let mut del = tx.prepare(&format!("DELETE FROM {table} WHERE rowid = ?1"))?;
            for rowid in to_delete {
                del.execute(params![rowid])?;
            }
        }
        if !to_update.is_empty() {
            let mut upd = tx.prepare(&format!("UPDATE {table} SET weight = ?1 WHERE rowid = ?2"))?;
            for (rowid, w) in to_update {
                upd.execute(params![w, rowid])?;
            }
        }
    }
    tx.commit()?;
    conn.execute_batch("VACUUM; ANALYZE;")?;
    Ok(stats)
}

pub(crate) struct BigramStats {
    pub base_entries: usize,
    pub subphrase_added: usize,
    pub curated_added: usize,
    pub total_entries: usize,
}

fn read_msng_bin(path: &Path) -> Result<HashMap<u64, f32>> {
    let data = std::fs::read(path)
        .with_context(|| format!("读取 bigram 文件失败: {}", path.display()))?;
    if data.len() < 16 || &data[0..4] != MSNG_MAGIC {
        bail!("非法 MSNG 文件头: {}", path.display());
    }
    let version = u32::from_le_bytes(data[4..8].try_into()?);
    if version != MSNG_VERSION {
        bail!("不支持的 MSNG 版本: {version}");
    }
    let count = u32::from_le_bytes(data[8..12].try_into()?) as usize;
    let expected_len = 16 + count * 12;
    if data.len() != expected_len {
        bail!("MSNG 长度异常: actual={} expected={expected_len}", data.len());
    }
    let keys_off = 16usize;
    let vals_off = 16 + count * 8;
    let mut map = HashMap::with_capacity(count + 128_000);
    for i in 0..count {
        let k = u64::from_le_bytes(data[keys_off + i * 8..keys_off + (i + 1) * 8].try_into()?);
        let v = f32::from_le_bytes(data[vals_off + i * 4..vals_off + (i + 1) * 4].try_into()?);
        map.insert(k, v);
    }
    Ok(map)
}

fn write_msng_bin(path: &Path, map: &HashMap<u64, f32>) -> Result<usize> {
    let mut pairs: Vec<(u64, f32)> = map.iter().map(|(&k, &v)| (k, v)).collect();
    pairs.sort_unstable_by_key(|&(k, _)| k);
    let count = pairs.len();
    let mut out = Vec::with_capacity(16 + count * 12);
    out.extend_from_slice(MSNG_MAGIC);
    out.extend_from_slice(&MSNG_VERSION.to_le_bytes());
    out.extend_from_slice(&(count as u32).to_le_bytes());
    out.extend_from_slice(&0u32.to_le_bytes());
    for &(k, _) in &pairs {
        out.extend_from_slice(&k.to_le_bytes());
    }
    for &(_, v) in &pairs {
        out.extend_from_slice(&v.to_le_bytes());
    }
    let tmp = path.with_extension("bin.tmp");
    std::fs::write(&tmp, &out)?;
    std::fs::rename(&tmp, path)?;
    Ok(count)
}

/// 在原有 `msime-bigram.bin` 基础上，从清洗后的 `msime-pinyin.db` 3–4 字词拆解合法子词搭配，
/// 并用随包八股文 `.gram` 交叉验证，系统性回补被贪心最长匹配吞掉的日常口语二元搭配。
pub(crate) fn augment_bigram_bin(
    pinyin_db: &Path,
    bigram_in: &Path,
    bigram_out: &Path,
    gram: &GramDb,
) -> Result<BigramStats> {
    let mut map = read_msng_bin(bigram_in)?;
    let base_entries = map.len();

    let conn = Connection::open(pinyin_db)?;
    let tables: Vec<String> = {
        let mut stmt = conn.prepare(
            "SELECT name FROM sqlite_master WHERE type='table' AND name LIKE 'tbl_%'",
        )?;
        let out = stmt
            .query_map([], |r| r.get(0))?
            .collect::<std::result::Result<Vec<_>, _>>()?;
        out
    };

    // 1. 加载全部 1–2 字常见词集合作为合法子词表。
    let mut valid_subwords: HashMap<String, i64> = HashMap::with_capacity(180_000);
    for table in &tables {
        if !table.starts_with("tbl_1_") && !table.starts_with("tbl_2_") {
            continue;
        }
        let mut stmt =
            conn.prepare(&format!("SELECT value, weight FROM {table} WHERE weight >= 1000"))?;
        let rows = stmt.query_map([], |r| Ok((r.get::<_, String>(0)?, r.get::<_, i64>(1)?)))?;
        for row in rows {
            let (word, w) = row?;
            if is_han_word(&word) {
                let entry = valid_subwords.entry(word).or_insert(0);
                if w > *entry {
                    *entry = w;
                }
            }
        }
    }

    // 2. 扫描全部 3 字词（weight >= 300）与 4 字词（weight >= 1500），拆解 (1+2)/(2+1)/(2+2) 并结合 .gram 验证回补。
    let cfg = GramConfig::default();
    let mut subphrase_added = 0usize;
    let upsert = |map: &mut HashMap<u64, f32>, a: &str, b: &str, bonus: f32| -> bool {
        let k = fnv1a64_pair(a, b);
        let clamped = bonus.clamp(0.30, BIGRAM_CLAMP);
        match map.get_mut(&k) {
            Some(existing) if *existing >= clamped => false,
            Some(existing) => {
                *existing = clamped;
                true
            }
            None => {
                map.insert(k, clamped);
                true
            }
        }
    };

    for table in &tables {
        let is_3 = table.starts_with("tbl_3_");
        let is_4 = table.starts_with("tbl_4_");
        if !is_3 && !is_4 {
            continue;
        }
        let min_w = if is_3 { 300i64 } else { 1_500i64 };
        let mut stmt = conn.prepare(&format!(
            "SELECT value, MAX(weight) FROM {table} WHERE weight >= {min_w} GROUP BY value"
        ))?;
        let rows = stmt.query_map([], |r| Ok((r.get::<_, String>(0)?, r.get::<_, i64>(1)?)))?;
        for row in rows {
            let (phrase, weight) = row?;
            if !is_han_word(&phrase) {
                continue;
            }
            let char_count = phrase.chars().count();
            if is_3 && char_count == 3 {
                // 1+2（如 去+医院、打+电话、点+外卖、取+快递、发+地址）与 2+1（如 明天+去、老师+好）
                for split_chars in [1usize, 2usize] {
                    let byte_idx = split_chars * 3;
                    let (a, b) = phrase.split_at(byte_idx);
                    if !valid_subwords.contains_key(a) || !valid_subwords.contains_key(b) {
                        continue;
                    }
                    let gain = gram_pair_gain(gram, a, b, &cfg);
                    let bonus_opt = if gain >= 0.45 {
                        Some((gain as f32 * 0.48 + (weight as f32).ln_1p() * 0.06).min(BIGRAM_CLAMP))
                    } else if split_chars == 1
                        && a.chars().next().is_some_and(|c| SPOKEN_PREFIX_CHARS.contains(&c))
                        && weight >= 300
                    {
                        Some((0.70 + (weight as f32).ln_1p() * 0.13).clamp(0.85, 2.35))
                    } else {
                        None
                    };
                    if let Some(bonus) = bonus_opt {
                        if upsert(&mut map, a, b, bonus) {
                            subphrase_added += 1;
                        }
                    }
                }
            } else if is_4 && char_count == 4 {
                // 2+2（如 今天+晚上、周末+休息、明天+上班）
                let (a, b) = phrase.split_at(6);
                if !valid_subwords.contains_key(a) || !valid_subwords.contains_key(b) {
                    continue;
                }
                let gain = gram_pair_gain(gram, a, b, &cfg);
                if gain >= 0.65 {
                    let bonus =
                        (gain as f32 * 0.45 + (weight as f32).ln_1p() * 0.05).min(BIGRAM_CLAMP);
                    if upsert(&mut map, a, b, bonus) {
                        subphrase_added += 1;
                    }
                }
            }
        }
    }

    // 3. 补齐高频口语搭配（覆盖尚未合词的日常动宾组合，如 吃→草莓、喝→奶茶、请→稍等）
    let mut curated_added = 0usize;
    for &(a, b, base_bonus) in CURATED_SPOKEN_PAIRS {
        let gain = gram_pair_gain(gram, a, b, &cfg);
        let bonus = if gain > 0.5 {
            (gain as f32 * 0.52).clamp(base_bonus, BIGRAM_CLAMP)
        } else {
            base_bonus
        };
        if upsert(&mut map, a, b, bonus) {
            curated_added += 1;
        }
    }

    let total_entries = write_msng_bin(bigram_out, &map)?;
    Ok(BigramStats {
        base_entries,
        subphrase_added,
        curated_added,
        total_entries,
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use tempfile::tempdir;

    #[test]
    fn cleanse_removes_traditional_duplicates_caps_boilerplate_and_boosts_spoken_words() {
        let dir = tempdir().unwrap();
        let db = dir.path().join("msime-pinyin.db");
        let conn = Connection::open(&db).unwrap();
        conn.execute_batch(
            "CREATE TABLE tbl_2_d(key TEXT, jp TEXT, value TEXT, weight INTEGER);
             INSERT INTO tbl_2_d VALUES('dian''hua','dh','电话',400000),('dian''hua','dh','電話',7948),('dian''jie','dj','點解',19463);
             CREATE TABLE tbl_2_s(key TEXT, jp TEXT, value TEXT, weight INTEGER);
             INSERT INTO tbl_2_s VALUES('shen''me','sm','什么',2600000),('shen''me','sm','甚么',2481580),('shao''deng','sd','稍等',5833);
             CREATE TABLE tbl_2_l(key TEXT, jp TEXT, value TEXT, weight INTEGER);
             INSERT INTO tbl_2_l VALUES('lao''shi','ls','老是',3765174),('lao''shi','ls','老师',3753706);
             CREATE TABLE tbl_4_y(key TEXT, jp TEXT, value TEXT, weight INTEGER);
             INSERT INTO tbl_4_y VALUES('yue''du''quan''xian','ydqx','阅读权限',501939);",
        )
        .unwrap();
        drop(conn);

        let stats = cleanse_pinyin_db(&db).unwrap();
        assert_eq!(stats.trad_deleted, 1);
        assert_eq!(stats.trad_or_cantonese_demoted, 1);
        assert_eq!(stats.boilerplate_capped, 2);
        assert!(stats.spoken_boosted >= 2);

        let conn = Connection::open(&db).unwrap();
        let trad_cnt: i64 = conn
            .query_row("SELECT COUNT(*) FROM tbl_2_d WHERE value='電話'", [], |r| {
                r.get(0)
            })
            .unwrap();
        assert_eq!(trad_cnt, 0, "同键繁体重复词应被删除");
        let dianjie: i64 = conn
            .query_row("SELECT weight FROM tbl_2_d WHERE value='點解'", [], |r| {
                r.get(0)
            })
            .unwrap();
        assert!(dianjie <= 50, "粤语繁体词应被压低");
        let shenme_alt: i64 = conn
            .query_row("SELECT weight FROM tbl_2_s WHERE value='甚么'", [], |r| {
                r.get(0)
            })
            .unwrap();
        assert_eq!(shenme_alt, 500);
        let ydqx: i64 = conn
            .query_row("SELECT weight FROM tbl_4_y WHERE value='阅读权限'", [], |r| {
                r.get(0)
            })
            .unwrap();
        assert_eq!(ydqx, 2_000);
        let laoshi: i64 = conn
            .query_row("SELECT weight FROM tbl_2_l WHERE value='老师'", [], |r| {
                r.get(0)
            })
            .unwrap();
        let laoshi_old: i64 = conn
            .query_row("SELECT weight FROM tbl_2_l WHERE value='老是'", [], |r| {
                r.get(0)
            })
            .unwrap();
        assert!(laoshi > laoshi_old, "清洗后「老师」应高于「老是」");
        let shaodeng: i64 = conn
            .query_row("SELECT weight FROM tbl_2_s WHERE value='稍等'", [], |r| {
                r.get(0)
            })
            .unwrap();
        assert!(shaodeng >= 180_000);
    }

    #[test]
    fn msng_round_trip_preserves_sorted_keys_and_values() {
        let dir = tempdir().unwrap();
        let path = dir.path().join("msime-bigram.bin");
        let mut map = HashMap::new();
        map.insert(fnv1a64_pair("去", "医院"), 2.8f32);
        map.insert(fnv1a64_pair("吃", "草莓"), 2.4f32);
        let written = write_msng_bin(&path, &map).unwrap();
        assert_eq!(written, 2);
        let loaded = read_msng_bin(&path).unwrap();
        assert_eq!(loaded.len(), 2);
        assert_eq!(loaded[&fnv1a64_pair("去", "医院")], 2.8f32);
        assert_eq!(loaded[&fnv1a64_pair("吃", "草莓")], 2.4f32);
    }
}
