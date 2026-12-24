//! 引擎内置的现代与职场高频补词表（不改动受 SHA-256 锁定的上游 `msime-pinyin.db`）。
//!
//! 仅在打开真实主词库（检测到 `metadata` 元信息表）时启用，避免干扰微型单元测试夹具；
//! 所收录词条均经验证在 `dict-v2.1.2` 的 `msime-pinyin.db` 中缺失，权重统一设为温和值 `14_000`，
//! 高于普通低频干扰词与 `INSERTED_WEIGHT`（`10_000`），但不压倒高频日常词。

use std::collections::HashMap;
use std::sync::OnceLock;

use super::DictRow;
use crate::pinyin::syllables::canonical_lattice_syllable;

/// 二字补词默认权重：温和提升到常见双字词前排（约 `tbl_2` 前 1.8 万档），不压制高频主词（如 `事情`、`基建`）。
pub(super) const SUPPLEMENT_WEIGHT: i64 = 14_000;
/// 三字补词默认权重：约 `tbl_3` 前 1.5 万档，高于 `msime-glide.bin` 三音节核心截断（`2,797`），不压制高频三字主词。
pub(super) const SUPPLEMENT_WEIGHT_3: i64 = 12_000;
/// 四字补词默认权重：约 `tbl_4` 前 1.2 万档，高于 `msime-glide.bin` 四音节核心截断（`3,174`），直入双端整词索引。
pub(super) const SUPPLEMENT_WEIGHT_4: i64 = 10_000;

pub(crate) struct SupplementEntry {
    pub(crate) key: &'static str,
    pub(crate) value: &'static str,
    pub(crate) weight: i64,
}

const fn entry(key: &'static str, value: &'static str, weight: i64) -> SupplementEntry {
    SupplementEntry { key, value, weight }
}

/// 经核对 `dict-v2.1.2` `msime-pinyin.db` 确实缺失的高频现代 2–4 字词表（176 条：23 双字 + 44 三字 + 109 四字）。
static SUPPLEMENT_ENTRIES: &[SupplementEntry] = &[
    // --- 一、职场与双字现代高频词（23 条，含原有 19 条）---
    entry("si'qing", "司庆", SUPPLEMENT_WEIGHT),
    entry("ji'jian", "机建", SUPPLEMENT_WEIGHT),
    entry("re'geng", "热更", SUPPLEMENT_WEIGHT),
    entry("feng'ban", "封版", SUPPLEMENT_WEIGHT),
    entry("zhong'mian", "终面", SUPPLEMENT_WEIGHT),
    entry("tan'xin", "谈薪", SUPPLEMENT_WEIGHT),
    entry("ti'xu", "提需", SUPPLEMENT_WEIGHT),
    entry("cu'huo", "促活", SUPPLEMENT_WEIGHT),
    entry("chao'chong", "超充", SUPPLEMENT_WEIGHT),
    entry("gong'yu", "公域", SUPPLEMENT_WEIGHT),
    entry("hu'guan", "互关", SUPPLEMENT_WEIGHT),
    entry("lan'jian", "揽件", SUPPLEMENT_WEIGHT),
    entry("ji'tu", "极兔", SUPPLEMENT_WEIGHT),
    entry("zeng'fen", "增粉", SUPPLEMENT_WEIGHT),
    entry("luo'pan", "落盘", SUPPLEMENT_WEIGHT),
    entry("la'tong", "拉通", SUPPLEMENT_WEIGHT),
    entry("dian'mian", "电面", SUPPLEMENT_WEIGHT),
    entry("er'mian", "二面", SUPPLEMENT_WEIGHT),
    entry("chun'zhao", "春招", SUPPLEMENT_WEIGHT),
    entry("la'qun", "拉群", SUPPLEMENT_WEIGHT),
    entry("qie'liu", "切流", SUPPLEMENT_WEIGHT),
    entry("shuang'huo", "双活", SUPPLEMENT_WEIGHT),
    entry("gong'hu", "公户", SUPPLEMENT_WEIGHT),
    // --- 二、支付、金融与消费（25 条）---
    entry("zhi'fu'mi'ma", "支付密码", SUPPLEMENT_WEIGHT_4),
    entry("wei'xin'zhuan'zhang", "微信转账", SUPPLEMENT_WEIGHT_4),
    entry("shou'kuan'ma", "收款码", SUPPLEMENT_WEIGHT_3),
    entry("fu'kuan'ma", "付款码", SUPPLEMENT_WEIGHT_3),
    entry("qu'jian'ma", "取件码", SUPPLEMENT_WEIGHT_3),
    entry("he'xiao'ma", "核销码", SUPPLEMENT_WEIGHT_3),
    entry("cheng'che'ma", "乘车码", SUPPLEMENT_WEIGHT_3),
    entry("hui'yuan'ma", "会员码", SUPPLEMENT_WEIGHT_3),
    entry("man'jian'quan", "满减券", SUPPLEMENT_WEIGHT_3),
    entry("tuan'gou'quan", "团购券", SUPPLEMENT_WEIGHT_3),
    entry("dian'zi'quan", "电子券", SUPPLEMENT_WEIGHT_3),
    entry("gong'jiao'ka", "公交卡", SUPPLEMENT_WEIGHT_3),
    entry("pin'dan'jia", "拼单价", SUPPLEMENT_WEIGHT_3),
    entry("dian'zi'fa'piao", "电子发票", SUPPLEMENT_WEIGHT_4),
    entry("zhang'dan'ming'xi", "账单明细", SUPPLEMENT_WEIGHT_4),
    entry("xiao'fei'ji'lu", "消费记录", SUPPLEMENT_WEIGHT_4),
    entry("yu'e'ti'xian", "余额提现", SUPPLEMENT_WEIGHT_4),
    entry("da'e'zhuan'zhang", "大额转账", SUPPLEMENT_WEIGHT_4),
    entry("ji'su'tui'kuan", "极速退款", SUPPLEMENT_WEIGHT_4),
    entry("tui'huo'tui'kuan", "退货退款", SUPPLEMENT_WEIGHT_4),
    entry("ren'gong'ke'fu", "人工客服", SUPPLEMENT_WEIGHT_4),
    entry("dui'gong'zhang'hu", "对公账户", SUPPLEMENT_WEIGHT_4),
    entry("ji'jin'ding'tou", "基金定投", SUPPLEMENT_WEIGHT_4),
    entry("hua'fei'chong'zhi", "话费充值", SUPPLEMENT_WEIGHT_4),
    entry("mian'xi'fen'qi", "免息分期", SUPPLEMENT_WEIGHT_4),
    // --- 三、通讯与社交（18 条）---
    entry("wei'xin'xiao'xi", "微信消息", SUPPLEMENT_WEIGHT_4),
    entry("wei'xin'hao'you", "微信好友", SUPPLEMENT_WEIGHT_4),
    entry("wei'xin'yu'yin", "微信语音", SUPPLEMENT_WEIGHT_4),
    entry("wei'xin'shi'pin", "微信视频", SUPPLEMENT_WEIGHT_4),
    entry("yu'yin'xiao'xi", "语音消息", SUPPLEMENT_WEIGHT_4),
    entry("yu'yin'tong'hua", "语音通话", SUPPLEMENT_WEIGHT_4),
    entry("gong'zuo'qun", "工作群", SUPPLEMENT_WEIGHT_3),
    entry("xiang'mu'qun", "项目群", SUPPLEMENT_WEIGHT_3),
    entry("xiao'qu'qun", "小区群", SUPPLEMENT_WEIGHT_3),
    entry("jia'ting'qun", "家庭群", SUPPLEMENT_WEIGHT_3),
    entry("qun'ni'cheng", "群昵称", SUPPLEMENT_WEIGHT_3),
    entry("fa'ding'wei", "发定位", SUPPLEMENT_WEIGHT_3),
    entry("da'yu'yin", "打语音", SUPPLEMENT_WEIGHT_3),
    entry("qun'er'wei'ma", "群二维码", SUPPLEMENT_WEIGHT_4),
    entry("hao'you'shen'qing", "好友申请", SUPPLEMENT_WEIGHT_4),
    entry("yi'du'hui'zhi", "已读回执", SUPPLEMENT_WEIGHT_4),
    entry("liao'tian'bei'jing", "聊天背景", SUPPLEMENT_WEIGHT_4),
    entry("zhi'ding'liao'tian", "置顶聊天", SUPPLEMENT_WEIGHT_4),
    // --- 四、办公、职场与学习（31 条）---
    entry("teng'xun'hui'yi", "腾讯会议", SUPPLEMENT_WEIGHT_4),
    entry("xian'shang'hui'yi", "线上会议", SUPPLEMENT_WEIGHT_4),
    entry("hui'yi'hao", "会议号", SUPPLEMENT_WEIGHT_3),
    entry("ru'hui'mi'ma", "入会密码", SUPPLEMENT_WEIGHT_4),
    entry("gong'xiang'ping'mu", "共享屏幕", SUPPLEMENT_WEIGHT_4),
    entry("gong'xiang'wen'dang", "共享文档", SUPPLEMENT_WEIGHT_4),
    entry("fei'shu'wen'dang", "飞书文档", SUPPLEMENT_WEIGHT_4),
    entry("teng'xun'wen'dang", "腾讯文档", SUPPLEMENT_WEIGHT_4),
    entry("jin'shan'wen'dang", "金山文档", SUPPLEMENT_WEIGHT_4),
    entry("kao'qin'da'ka", "考勤打卡", SUPPLEMENT_WEIGHT_4),
    entry("ding'ding'da'ka", "钉钉打卡", SUPPLEMENT_WEIGHT_4),
    entry("qing'jia'shen'qing", "请假申请", SUPPLEMENT_WEIGHT_4),
    entry("jia'ban'shen'qing", "加班申请", SUPPLEMENT_WEIGHT_4),
    entry("nian'jia'yu'e", "年假余额", SUPPLEMENT_WEIGHT_4),
    entry("shen'pi'liu", "审批流", SUPPLEMENT_WEIGHT_3),
    entry("zhou'bao'mo'ban", "周报模板", SUPPLEMENT_WEIGHT_4),
    entry("xiang'mu'pai'qi", "项目排期", SUPPLEMENT_WEIGHT_4),
    entry("xu'qiu'ping'shen", "需求评审", SUPPLEMENT_WEIGHT_4),
    entry("shang'xian'fa'bu", "上线发布", SUPPLEMENT_WEIGHT_4),
    entry("hui'gun'fang'an", "回滚方案", SUPPLEMENT_WEIGHT_4),
    entry("fu'pan'zong'jie", "复盘总结", SUPPLEMENT_WEIGHT_4),
    entry("zai'xian'kao'shi", "在线考试", SUPPLEMENT_WEIGHT_4),
    entry("zai'xian'bao'ming", "在线报名", SUPPLEMENT_WEIGHT_4),
    entry("wang'ke'ping'tai", "网课平台", SUPPLEMENT_WEIGHT_4),
    entry("cuo'ti'ben", "错题本", SUPPLEMENT_WEIGHT_3),
    entry("shua'ti'ku", "刷题库", SUPPLEMENT_WEIGHT_3),
    entry("cha'fen'ru'kou", "查分入口", SUPPLEMENT_WEIGHT_4),
    entry("zai'zhi'zheng'ming", "在职证明", SUPPLEMENT_WEIGHT_4),
    entry("xin'zi'liu'shui", "薪资流水", SUPPLEMENT_WEIGHT_4),
    entry("tou'ping'ma", "投屏码", SUPPLEMENT_WEIGHT_3),
    entry("gong'wei'hao", "工位号", SUPPLEMENT_WEIGHT_3),
    // --- 五、数码、手机与 AI/互联网（23 条）---
    entry("shou'ji'xiang'ce", "手机相册", SUPPLEMENT_WEIGHT_4),
    entry("shou'ji'nei'cun", "手机内存", SUPPLEMENT_WEIGHT_4),
    entry("kai'ji'mi'ma", "开机密码", SUPPLEMENT_WEIGHT_4),
    entry("suo'ping'mi'ma", "锁屏密码", SUPPLEMENT_WEIGHT_4),
    entry("mian'rong'jie'suo", "面容解锁", SUPPLEMENT_WEIGHT_4),
    entry("yun'duan'bei'fen", "云端备份", SUPPLEMENT_WEIGHT_4),
    entry("yun'xiang'ce", "云相册", SUPPLEMENT_WEIGHT_3),
    entry("ge'ren're'dian", "个人热点", SUPPLEMENT_WEIGHT_4),
    entry("wu'xian'tou'ping", "无线投屏", SUPPLEMENT_WEIGHT_4),
    entry("lan'ya'lian'jie", "蓝牙连接", SUPPLEMENT_WEIGHT_4),
    entry("kuai'chong'tou", "快充头", SUPPLEMENT_WEIGHT_3),
    entry("chong'dian'xian", "充电线", SUPPLEMENT_WEIGHT_3),
    entry("yun'dong'shou'biao", "运动手表", SUPPLEMENT_WEIGHT_4),
    entry("zhi'neng'shou'huan", "智能手环", SUPPLEMENT_WEIGHT_4),
    entry("po'bi'ji", "破壁机", SUPPLEMENT_WEIGHT_3),
    entry("suan'li'ka", "算力卡", SUPPLEMENT_WEIGHT_3),
    entry("xiang'liang'ku", "向量库", SUPPLEMENT_WEIGHT_3),
    entry("si'you'bu'shu", "私有部署", SUPPLEMENT_WEIGHT_4),
    entry("he'bing'qing'qiu", "合并请求", SUPPLEMENT_WEIGHT_4),
    entry("wang'pan'lian'jie", "网盘链接", SUPPLEMENT_WEIGHT_4),
    entry("ding'wei'quan'xian", "定位权限", SUPPLEMENT_WEIGHT_4),
    entry("xiang'ce'quan'xian", "相册权限", SUPPLEMENT_WEIGHT_4),
    entry("zhi'bo'hui'fang", "直播回放", SUPPLEMENT_WEIGHT_4),
    // --- 六、出行、旅游与本地生活（36 条）---
    entry("guo'qing'lv'you", "国庆旅游", SUPPLEMENT_WEIGHT_4),
    entry("wu'yi'lv'you", "五一旅游", SUPPLEMENT_WEIGHT_4),
    entry("shu'jia'lv'you", "暑假旅游", SUPPLEMENT_WEIGHT_4),
    entry("zhou'mo'chu'you", "周末出游", SUPPLEMENT_WEIGHT_4),
    entry("qin'zi'you", "亲子游", SUPPLEMENT_WEIGHT_3),
    entry("gao'tie'zhan", "高铁站", SUPPLEMENT_WEIGHT_3),
    entry("dong'che'zhan", "动车站", SUPPLEMENT_WEIGHT_3),
    entry("chong'dian'zhan", "充电站", SUPPLEMENT_WEIGHT_3),
    entry("ting'che'quan", "停车券", SUPPLEMENT_WEIGHT_3),
    entry("gai'qian'fei", "改签费", SUPPLEMENT_WEIGHT_3),
    entry("dai'jia'fei", "代驾费", SUPPLEMENT_WEIGHT_3),
    entry("hang'ban'xin'xi", "航班信息", SUPPLEMENT_WEIGHT_4),
    entry("zhi'ji'xuan'zuo", "值机选座", SUPPLEMENT_WEIGHT_4),
    entry("hou'bu'gou'piao", "候补购票", SUPPLEMENT_WEIGHT_4),
    entry("men'piao'yu'yue", "门票预约", SUPPLEMENT_WEIGHT_4),
    entry("jing'qu'yu'yue", "景区预约", SUPPLEMENT_WEIGHT_4),
    entry("jiu'dian'ru'zhu", "酒店入住", SUPPLEMENT_WEIGHT_4),
    entry("tui'fang'shi'jian", "退房时间", SUPPLEMENT_WEIGHT_4),
    entry("kuai'di'gui", "快递柜", SUPPLEMENT_WEIGHT_3),
    entry("wai'mai'gui", "外卖柜", SUPPLEMENT_WEIGHT_3),
    entry("wai'mai'dan", "外卖单", SUPPLEMENT_WEIGHT_3),
    entry("nai'cha'dian", "奶茶店", SUPPLEMENT_WEIGHT_3),
    entry("bing'mei'shi", "冰美式", SUPPLEMENT_WEIGHT_3),
    entry("sheng'ye'na'tie", "生椰拿铁", SUPPLEMENT_WEIGHT_4),
    entry("jian'bing'guo'zi", "煎饼果子", SUPPLEMENT_WEIGHT_4),
    entry("kuai'di'xin'xi", "快递信息", SUPPLEMENT_WEIGHT_4),
    entry("kuai'di'yi'zhan", "快递驿站", SUPPLEMENT_WEIGHT_4),
    entry("cai'niao'yi'zhan", "菜鸟驿站", SUPPLEMENT_WEIGHT_4),
    entry("shang'men'qu'jian", "上门取件", SUPPLEMENT_WEIGHT_4),
    entry("tong'cheng'shan'song", "同城闪送", SUPPLEMENT_WEIGHT_4),
    entry("pao'tui'xiao'ge", "跑腿小哥", SUPPLEMENT_WEIGHT_4),
    entry("dian'che'chong'dian", "电车充电", SUPPLEMENT_WEIGHT_4),
    entry("ming'tian'tian'qi", "明天天气", SUPPLEMENT_WEIGHT_4),
    entry("ming'tian'zao'shang", "明天早上", SUPPLEMENT_WEIGHT_4),
    entry("ming'tian'zhong'wu", "明天中午", SUPPLEMENT_WEIGHT_4),
    entry("jia'qi'yu'kuai", "假期愉快", SUPPLEMENT_WEIGHT_4),
    entry("zhu'yi'bao'nuan", "注意保暖", SUPPLEMENT_WEIGHT_4),
    // --- 七、医疗、政务与民生（19 条）---
    entry("ti'jian'bao'gao", "体检报告", SUPPLEMENT_WEIGHT_4),
    entry("gua'hao'yu'yue", "挂号预约", SUPPLEMENT_WEIGHT_4),
    entry("wang'shang'gua'hao", "网上挂号", SUPPLEMENT_WEIGHT_4),
    entry("yu'yue'gua'hao", "预约挂号", SUPPLEMENT_WEIGHT_4),
    entry("pu'tong'hao", "普通号", SUPPLEMENT_WEIGHT_3),
    entry("yi'bao'bao'xiao", "医保报销", SUPPLEMENT_WEIGHT_4),
    entry("jian'cha'bao'gao", "检查报告", SUPPLEMENT_WEIGHT_4),
    entry("men'zhen'tong'chou", "门诊统筹", SUPPLEMENT_WEIGHT_4),
    entry("yi'wang'tong'ban", "一网通办", SUPPLEMENT_WEIGHT_4),
    entry("zheng'wu'da'ting", "政务大厅", SUPPLEMENT_WEIGHT_4),
    entry("dian'zi'zheng'jian", "电子证件", SUPPLEMENT_WEIGHT_4),
    entry("dian'zi'jia'zhao", "电子驾照", SUPPLEMENT_WEIGHT_4),
    entry("she'bao'jiao'fei", "社保缴费", SUPPLEMENT_WEIGHT_4),
    entry("yi'bao'jiao'fei", "医保缴费", SUPPLEMENT_WEIGHT_4),
    entry("ge'shui'shen'bao", "个税申报", SUPPLEMENT_WEIGHT_4),
    entry("zhuan'xiang'kou'chu", "专项扣除", SUPPLEMENT_WEIGHT_4),
    entry("shang'zhuan'gong", "商转公", SUPPLEMENT_WEIGHT_3),
    entry("wang'qian'he'tong", "网签合同", SUPPLEMENT_WEIGHT_4),
    entry("bu'dong'chan'zheng", "不动产证", SUPPLEMENT_WEIGHT_4),
];

fn index_by_key() -> &'static HashMap<&'static str, Vec<&'static SupplementEntry>> {
    static INDEX: OnceLock<HashMap<&'static str, Vec<&'static SupplementEntry>>> = OnceLock::new();
    INDEX.get_or_init(|| {
        let mut map: HashMap<&'static str, Vec<&'static SupplementEntry>> =
            HashMap::with_capacity(SUPPLEMENT_ENTRIES.len());
        for entry in SUPPLEMENT_ENTRIES {
            map.entry(entry.key).or_default().push(entry);
        }
        map
    })
}

#[inline]
pub(super) fn entries_for_key(key: &str) -> &'static [&'static SupplementEntry] {
    index_by_key().get(key).map_or(&[], Vec::as_slice)
}

#[inline]
pub(crate) fn contains_key(key: &str) -> bool {
    index_by_key().contains_key(key)
}

#[inline]
pub(crate) fn contains_word(key: &str, word: &str) -> bool {
    entries_for_key(key).iter().any(|entry| entry.value == word)
}

#[inline]
pub(crate) fn all_entries() -> &'static [SupplementEntry] {
    SUPPLEMENT_ENTRIES
}

/// 将精确拼音键命中的补词去重插入 `rows` 并按权重降序截断至 `limit`。
pub(super) fn append_rows_for_key(key: &str, rows: &mut Vec<DictRow>, limit: usize) {
    if limit == 0 {
        return;
    }
    let entries = entries_for_key(key);
    if entries.is_empty() {
        return;
    }
    let mut inserted = false;
    for entry in entries {
        if rows.iter().any(|r| r.value == entry.value) {
            continue;
        }
        let pos = rows.partition_point(|r| r.weight >= entry.weight);
        if pos >= limit && rows.len() >= limit {
            continue;
        }
        rows.insert(
            pos,
            DictRow {
                key: entry.key.to_owned(),
                value: entry.value.to_owned(),
                weight: entry.weight,
            },
        );
        inserted = true;
    }
    if inserted && rows.len() > limit {
        rows.truncate(limit);
    }
}

/// 对精确切分音节列表命中的补词执行合并（用于 `query_segments_keyed_flat` 等入口）。
pub(super) fn append_rows_for_segments(segments: &[String], rows: &mut Vec<DictRow>, limit: usize) {
    if segments.len() < 2 || limit == 0 {
        return;
    }
    let key = join_canonical_segments(segments);
    append_rows_for_key(&key, rows, limit);
}

/// 将补词权重并入 `query_max_weights` 的结果表。
pub(super) fn merge_max_weights(keys: &[String], result: &mut HashMap<String, i64>) {
    for key in keys {
        let Some(max_w) = entries_for_key(key).iter().map(|e| e.weight).max() else {
            continue;
        };
        result
            .entry(key.clone())
            .and_modify(|slot| {
                if max_w > *slot {
                    *slot = max_w;
                }
            })
            .or_insert(max_w);
    }
}

/// 将补词行并入 `query_top_rows_per_key` / `query_exact_keys_per_key` 的结果表。
pub(super) fn merge_top_rows_per_key(
    keys: &[String],
    per_key_limit: usize,
    result: &mut HashMap<String, Vec<DictRow>>,
) {
    if per_key_limit == 0 {
        return;
    }
    for key in keys {
        let entries = entries_for_key(key);
        if entries.is_empty() {
            continue;
        }
        let slot = result.entry(key.clone()).or_default();
        append_rows_for_key(key, slot, per_key_limit);
    }
}

/// 将补词行并入词网格 `query_lattice_span`。
pub(super) fn append_span_rows(span: &[String], span_limit: usize, rows: &mut Vec<DictRow>) {
    append_rows_for_segments(span, rows, span_limit);
}

/// 将补词行并入多切分精确批量查询 `query_exact_segmentations_keyed_flat`。
pub(super) fn append_exact_segmentations(
    segmentations: &[Vec<String>],
    rows: &mut Vec<DictRow>,
) {
    let mut added = false;
    for segments in segmentations {
        if segments.len() < 2 {
            continue;
        }
        let key = join_canonical_segments(segments);
        for entry in entries_for_key(&key) {
            if rows
                .iter()
                .any(|r| r.key == entry.key && r.value == entry.value)
            {
                continue;
            }
            rows.push(DictRow {
                key: entry.key.to_owned(),
                value: entry.value.to_owned(),
                weight: entry.weight,
            });
            added = true;
        }
    }
    if added {
        rows.sort_by_key(|row| std::cmp::Reverse(row.weight));
    }
}

fn join_canonical_segments(segments: &[String]) -> String {
    let mut out = String::with_capacity(segments.iter().map(String::len).sum::<usize>() + segments.len());
    for (idx, seg) in segments.iter().enumerate() {
        if idx > 0 {
            out.push('\'');
        }
        out.push_str(canonical_lattice_syllable(seg));
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::dictionary::pinyin::PinyinDatabase;
    use tempfile::tempdir;

    #[test]
    fn append_rows_for_key_dedupes_and_sorts_by_weight() {
        let mut rows = vec![
            DictRow {
                key: "si'qing".to_owned(),
                value: "私情".to_owned(),
                weight: 4_618,
            },
            DictRow {
                key: "si'qing".to_owned(),
                value: "四清".to_owned(),
                weight: 4_388,
            },
        ];
        append_rows_for_key("si'qing", &mut rows, 3);
        assert_eq!(rows.len(), 3);
        assert_eq!(rows[0].value, "司庆");
        assert_eq!(rows[0].weight, SUPPLEMENT_WEIGHT);
        assert_eq!(rows[1].value, "私情");
        // 重复追加不得产生重复项
        append_rows_for_key("si'qing", &mut rows, 3);
        assert_eq!(rows.iter().filter(|r| r.value == "司庆").count(), 1);
    }

    #[test]
    fn supplement_only_activates_for_databases_with_metadata_table() {
        let dir = tempdir().unwrap();
        let tiny_path = dir.path().join("tiny.db");
        let conn = rusqlite::Connection::open(&tiny_path).unwrap();
        conn.execute_batch(
            "CREATE TABLE tbl_2_s(key TEXT, jp TEXT, value TEXT, weight INTEGER);\
             INSERT INTO tbl_2_s VALUES('si''qing','sq','私情',4618);",
        )
        .unwrap();
        drop(conn);

        let tiny_db = PinyinDatabase::open(&tiny_path);
        assert!(!tiny_db.supplement_enabled);
        let tiny_rows = tiny_db.query_top_rows_per_key(&["si'qing".to_owned()], 5);
        assert_eq!(
            tiny_rows["si'qing"].iter().map(|r| r.value.as_str()).collect::<Vec<_>>(),
            vec!["私情"]
        );

        let real_path = dir.path().join("real.db");
        let conn = rusqlite::Connection::open(&real_path).unwrap();
        conn.execute_batch(
            "CREATE TABLE metadata(name TEXT, value TEXT);\
             CREATE TABLE tbl_2_s(key TEXT, jp TEXT, value TEXT, weight INTEGER);\
             INSERT INTO tbl_2_s VALUES('si''qing','sq','私情',4618);\
             CREATE TABLE tbl_2_j(key TEXT, jp TEXT, value TEXT, weight INTEGER);",
        )
        .unwrap();
        drop(conn);

        let real_db = PinyinDatabase::open(&real_path);
        assert!(real_db.supplement_enabled);
        let keys = vec!["si'qing".to_owned(), "ji'jian".to_owned()];
        let top_rows = real_db.query_top_rows_per_key(&keys, 5);
        assert_eq!(top_rows["si'qing"][0].value, "司庆");
        assert_eq!(top_rows["ji'jian"][0].value, "机建");
        let max_w = real_db.query_max_weights(&keys);
        assert_eq!(max_w.get("si'qing").copied(), Some(SUPPLEMENT_WEIGHT));
        assert_eq!(max_w.get("ji'jian").copied(), Some(SUPPLEMENT_WEIGHT));
        let span = real_db.query_lattice_span(&["si".to_owned(), "qing".to_owned()], 5);
        assert_eq!(span[0].value, "司庆");
    }

    #[test]
    fn lookup_helpers_report_supplement_keys_and_words() {
        assert!(contains_key("si'qing"));
        assert!(contains_word("si'qing", "司庆"));
        assert!(contains_word("zhi'fu'mi'ma", "支付密码"));
        assert!(contains_word("shou'kuan'ma", "收款码"));
        assert!(contains_word("teng'xun'hui'yi", "腾讯会议"));
        assert!(!contains_word("si'qing", "私情"));
        assert!(!contains_key("wei'hua'bing"));
        assert_eq!(all_entries().len(), SUPPLEMENT_ENTRIES.len());
    }

    #[test]
    fn all_supplement_entries_are_canonical_unique_and_tiered() {
        use std::collections::HashSet;
        let mut seen = HashSet::with_capacity(SUPPLEMENT_ENTRIES.len());
        for item in SUPPLEMENT_ENTRIES {
            assert!(
                seen.insert((item.key, item.value)),
                "duplicate supplement entry: {} -> {}",
                item.key,
                item.value
            );
            let parts: Vec<&str> = item.key.split('\'').collect();
            let char_count = item.value.chars().count();
            assert!(
                (2..=4).contains(&parts.len()),
                "unexpected syllable count for {}: {}",
                item.value,
                item.key
            );
            assert_eq!(
                parts.len(),
                char_count,
                "syllable/char count mismatch: {} -> {}",
                item.key,
                item.value
            );
            for part in &parts {
                assert!(
                    crate::pinyin::syllables::is_intact(part),
                    "non-intact syllable `{part}` in {}",
                    item.key
                );
                assert_eq!(
                    canonical_lattice_syllable(part),
                    *part,
                    "non-canonical syllable `{part}` in {}",
                    item.key
                );
            }
            for ch in item.value.chars() {
                assert!(
                    matches!(ch as u32, 0x3400..=0x4DBF | 0x4E00..=0x9FFF | 0xF900..=0xFAFF),
                    "non-hanzi char `{ch}` in {}",
                    item.value
                );
            }
            let expected_weight = match char_count {
                2 => SUPPLEMENT_WEIGHT,
                3 => SUPPLEMENT_WEIGHT_3,
                4 => SUPPLEMENT_WEIGHT_4,
                _ => unreachable!(),
            };
            assert_eq!(
                item.weight, expected_weight,
                "unexpected weight tier for {}",
                item.value
            );
        }
    }

    #[test]
    fn exact_segmentations_include_multi_char_supplements_only_with_metadata() {
        let dir = tempdir().unwrap();
        let real_path = dir.path().join("real.db");
        let conn = rusqlite::Connection::open(&real_path).unwrap();
        conn.execute_batch(
            "CREATE TABLE metadata(name TEXT, value TEXT);\
             CREATE TABLE tbl_3_s(key TEXT, jp TEXT, value TEXT, weight INTEGER);\
             CREATE TABLE tbl_4_z(key TEXT, jp TEXT, value TEXT, weight INTEGER);",
        )
        .unwrap();
        drop(conn);

        let real_db = PinyinDatabase::open(&real_path);
        let segs = vec![
            vec!["zhi".to_owned(), "fu".to_owned(), "mi".to_owned(), "ma".to_owned()],
            vec!["shou".to_owned(), "kuan".to_owned(), "ma".to_owned()],
        ];
        let rows = real_db.query_exact_segmentations_keyed_flat(&segs, 8);
        assert_eq!(rows.len(), 2);
        assert_eq!(rows[0].value, "收款码");
        assert_eq!(rows[1].value, "支付密码");
    }
}
