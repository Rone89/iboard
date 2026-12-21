#!/usr/bin/env python3
"""冻结 S5 未调参验收集（acceptance），作为 SHAPE_DIR_SCALE 等固定方案的下一轮盲验收。

与 [freeze_s4_blind_dataset.py](freeze_s4_blind_dataset.py) 同构，但满足更严的验收要求：

1. 零泄漏面向三层既有样本：s4-dataset-v1 全部四个 jsonl（词面/读音/上文/书写者）、
   s4 脚本内置的作者候选清单（人名/语境/多笔句全部词面），以及更早的固定评测套件词面；
2. 全新词池（不同权重分带 + 偶校验确定性抽样）、全新书写者、全新语境句、全新多笔句、
   全新扰动种子，避免与 S4 的选样相关性；
3. 本集仅用于对已冻结方案（如 `27163103b7` 的 4.0 与 `4aae93d620`+ 的 10.0）做一次性
   配对验收，禁止在其上继续调参；回归仍以 s4-dataset-v1 holdout 为准。

用法：`python3 scripts/freeze_s5_acceptance_dataset.py`
"""

import hashlib
import json
import sqlite3
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
DB_PATH = ROOT / "target/p2-eval-resources/msime-pinyin.db"
S4_DIR = ROOT / "docs/measurements/2026-12-17-ios-glide/s4-dataset-v1"
OUT_DIR = ROOT / "docs/measurements/2026-12-17-ios-glide/s5-dataset-v1"

# 既有固定评测套件词面（S4 脚本同款排除，覆盖旧 DAILY_WORDS/CONTEXT_PAIRS/MULTI_STROKE_CASES）。
EXCLUDED_WORDS = {
    "你好", "我们", "什么", "时间", "今天", "明天", "谢谢", "没有", "知道", "可以",
    "喜欢", "朋友", "电话", "地址", "医院", "老师", "草莓", "包子", "香蕉", "米饭",
    "鸡蛋", "商店", "超市", "外卖", "快递", "奶茶", "微信", "电影", "水果", "密码",
    "视频", "自己", "一起", "稍等", "转账", "滑行", "二手", "招商", "评价", "拼音",
    "倒霉", "西装", "姐姐", "爷爷", "妈妈", "哥哥", "弟弟", "妹妹",
    "实用", "使用", "极致", "机制", "实施", "事实", "收集", "手机", "事件", "主意",
    "注意", "练习", "联系", "老是", "检查", "效率", "工资", "公式", "电池", "点此",
    "考试", "开始", "第一", "资源", "保底", "表示", "强调", "的时候", "线上", "欢迎",
    "事情", "不好意思", "没有关系", "明天去医院", "我想吃草莓", "今天天气很好",
    "给我发地址", "找我们老师", "去超市买水果", "点一份外卖", "去楼下取快递", "换一块电池",
}

EXCLUDED_READINGS = {
    "ni'hao", "wo'men", "shen'me", "shi'jian", "jin'tian", "ming'tian", "xie'xie", "mei'you",
    "zhi'dao", "ke'yi", "xi'huan", "peng'you", "dian'hua", "di'zhi", "yi'yuan", "lao'shi",
    "cao'mei", "bao'zi", "xiang'jiao", "mi'fan", "ji'dan", "shang'dian", "chao'shi", "wai'mai",
    "kuai'di", "nai'cha", "wei'xin", "dian'ying", "shui'guo", "mi'ma", "shi'pin", "zi'ji",
    "yi'qi", "shao'deng", "zhuan'zhang", "hua'xing", "er'shou", "zhao'shang", "ping'jia",
    "pin'yin", "dao'mei", "xi'zhuang", "jie'jie", "ye'ye", "ma'ma", "ge'ge", "di'di", "mei'mei",
    "shi'yong", "ji'zhi", "shi'shi", "shou'ji", "zhu'yi", "lian'xi", "jian'cha", "xiao'lv",
    "gong'zi", "gong'shi", "dian'chi", "dian'ci", "kao'shi", "kai'shi", "di'yi", "zi'yuan",
    "bao'di", "biao'shi", "qiang'diao", "de'shi'hou", "xian'shang", "huan'ying", "shi'qing",
}

# S4 作者候选清单的词面（无论当时是否入选，全部排除，杜绝同源候选漏排）。
S4_AUTHORED_WORDS = {
    "张伟", "王芳", "李娜", "刘洋", "陈静", "杨磊", "赵敏", "黄杰", "周涛", "吴强",
    "徐燕", "孙波", "马超", "朱琳", "胡斌", "郭鹏", "何平", "高峰", "林峰", "罗伟",
    "郑凯", "梁宇", "谢婷", "宋佳", "唐飞", "韩雪", "邓超", "冯磊", "曹颖", "彭博",
    "曾毅", "小明", "小红", "小华", "小军", "大伟", "子轩", "浩然", "宇轩", "子涵",
    "一诺", "雨桐", "欣怡", "诗琪", "梦瑶", "家豪", "俊杰", "明哲",
    "北京", "上海", "广州", "深圳", "杭州", "南京", "成都", "武汉", "西安", "重庆",
    "苏州", "天津", "长沙", "郑州", "青岛", "大连", "厦门", "昆明", "哈尔滨", "沈阳",
    "济南", "合肥", "福州", "太原", "石家庄", "南昌", "贵阳", "兰州", "海口", "三亚",
    "珠海", "佛山",
    "工作", "学习", "生活", "健康", "安全", "发展", "经济", "文化", "科技", "教育",
    "旅游", "运动", "音乐", "美食", "天气", "交通",
    "我在家", "你去哪", "我去买", "吃晚饭", "喝咖啡", "看书去", "打电话", "发消息",
    "坐公交", "开空调", "关电视", "买书包", "写作业", "听音乐", "去爬山", "吃苹果",
    "我想喝水", "今晚吃啥", "你什么事", "我们一起", "明早去跑", "请帮我看", "刚才下雨",
    "现在出发", "快点回来", "早点休息", "记得带伞", "我爱吃面", "他去上班", "你来我家",
    "我要买票", "这个很好",
    "我先回家了", "今天很开心", "明天要上班", "我们去吃饭", "请你帮我忙", "外面下大雨",
    "你吃晚饭吗", "我在路上走", "快乐每一天", "下班一起走",
    "我明天去上班", "今天晚上吃面", "我们周末去玩", "请把门关好了", "你到家给我说",
    "我下午去买菜", "他刚才出门了", "这家店很不错",
    "不错", "简单", "飞机", "小说", "雨伞", "给我", "严重", "散步", "幽默", "姓名",
    "喝水", "酒店", "顺利", "门口", "打开", "支持", "航班", "畅通", "方便", "晚饭",
    "信息", "报告", "充电", "别好", "条短", "掉灯", "爬山", "要改", "一家", "外热",
    "搬家", "一下", "买菜", "任务", "消息", "起床", "点睡", "点冷", "常堵", "调高",
    "大雨", "吃饭", "点暗", "重要", "本书", "论文", "看看", "实现", "式开", "全文",
    "待你", "常美", "炼身", "封信", "大规", "储满", "身物", "常开", "一项", "次合",
    "新到", "发了", "忙了", "图数", "乐开", "滑走", "到云", "太稳", "达现", "儿再",
    "会讨", "启动", "电视", "验证", "高铁", "蓝牙", "好用", " Yu",
}


def stable_u64(key: str) -> int:
    return int.from_bytes(hashlib.sha256(key.encode("utf-8")).digest()[:8], "big")


def collapsed_digits(reading: str) -> str:
    KEYPAD = "22233344455566677778889999"
    out = []
    for ch in reading:
        if "a" <= ch <= "z":
            d = KEYPAD[ord(ch) - ord("a")]
            if not out or out[-1] != d:
                out.append(d)
    return "".join(out)


def is_all_han(word: str) -> bool:
    return bool(word) and all("\u4e00" <= ch <= "\u9fff" for ch in word)


def is_valid_reading(reading: str) -> bool:
    parts = reading.split("'")
    return all(len(p) >= 1 and p.isascii() and p.isalpha() and p.islower() for p in parts)


def split_bucket(group_id: str) -> str:
    # 与 S4 同构的 25/75 切分，但命名空间不同，保证 S5 的分组与 S4 不相关。
    return "dev" if (stable_u64(f"s5split:{group_id}") % 4) == 0 else "holdout"


def load_s4_leakage() -> tuple[set[str], set[str], set[str], set[str], set[str]]:
    """从 s4-dataset-v1 的四个 jsonl 收集全部词面/读音/上文/书写者/连读。"""
    words: set[str] = set()
    readings: set[str] = set()
    joined: set[str] = set()
    contexts: set[str] = set()
    writers: set[str] = set()
    for name in (
        "dev_26key.jsonl", "holdout_26key.jsonl",
        "dev_ninekey.jsonl", "holdout_ninekey.jsonl",
        "preserved_contrasts.jsonl",
    ):
        p = S4_DIR / name
        if not p.exists():
            raise SystemExit(f"缺少 S4 数据文件 {p}，无法做零泄漏校验")
        for line in p.read_text(encoding="utf-8").splitlines():
            if not line.strip():
                continue
            e = json.loads(line)
            words.add(e["expected"])
            contexts.add(e.get("context") or "")
            writers.add(e.get("writer_id") or "")
            for s in e["strokes"]:
                readings.add(s)
            joined.add("'".join(e["strokes"]))
    contexts.discard("")
    writers.discard("")
    return words, readings, contexts, writers, joined


def query_lexicon_strata(conn: sqlite3.Connection, used_readings: set[str]):
    tables = [
        r[0]
        for r in conn.execute(
            "SELECT name FROM sqlite_master WHERE type='table' AND (name LIKE 'tbl_2_%' OR name LIKE 'tbl_3_%' OR name LIKE 'tbl_4_%') ORDER BY name"
        )
    ]
    rows_by_word: dict[str, tuple[str, str, int]] = {}
    for tbl in tables:
        for key, val, w in conn.execute(f"SELECT key, value, weight FROM {tbl}"):
            if not val or not key or val in used_readings and False:
                continue
            if not is_all_han(val) or not is_valid_reading(key):
                continue
            if len(key.replace("'", "")) > 24 or len(key.replace("'", "")) < 4:
                continue
            prev = rows_by_word.get(val)
            if prev is None or w > prev[2]:
                rows_by_word[val] = (key, val, int(w))

    all_items = sorted(rows_by_word.values(), key=lambda x: (-x[2], x[1], x[0]))
    best_by_key: dict[str, tuple[str, str, int]] = {}
    for key, val, w in all_items:
        if key not in best_by_key:
            best_by_key[key] = (key, val, w)
    unique_items = sorted(best_by_key.values(), key=lambda x: (-x[2], x[1], x[0]))

    # 与 S4 不同的分带边界，扩大词面差异；偶校验抽样降低与 S4 头部选样的相关性。
    daily_pool = [it for it in unique_items if it[2] >= 300_000 and stable_u64("s5p:" + it[1]) % 2 == 0]
    low_pool = [it for it in unique_items if 9_000 <= it[2] < 70_000 and stable_u64("s5p:" + it[1]) % 2 == 1]
    mid_pool = [it for it in unique_items if 70_000 <= it[2] < 300_000 and stable_u64("s5p:" + it[1]) % 2 == 0]
    return daily_pool, low_pool, mid_pool


def exists_in_db(conn: sqlite3.Connection, key: str, word: str) -> bool:
    parts = [p for p in key.split("'") if p]
    if not parts:
        return False
    n = len(parts)
    tbl = f"tbl_{n}_{parts[0][0]}" if n <= 4 else f"tbl_{n}"
    try:
        row = conn.execute(
            f"SELECT 1 FROM {tbl} WHERE key=? AND value=? LIMIT 1", (key, word)
        ).fetchone()
        return row is not None
    except sqlite3.OperationalError:
        return False


def build_person_names(conn: sqlite3.Connection) -> list[tuple[str, str]]:
    # 全新候选：与 S4 人名/地名不重合。
    candidates = [
        ("li'ming", "李明"), ("wang'lei", "王蕾"), ("zhang'min", "张敏"), ("liu'tao", "刘涛"),
        ("chen'yan", "陈艳"), ("yang'fan", "杨帆"), ("huang'ting", "黄婷"), ("wu'hao", "吴昊"),
        ("xu'jing", "徐静"), ("sun'li", "孙丽"), ("ma'tao", "马涛"), ("zhu'yan", "朱燕"),
        ("hu'ming", "胡明"), ("guo'jing", "郭靖"), ("he'lin", "何林"), ("gao'yuan", "高远"),
        ("lin'yue", "林悦"), ("luo'nan", "罗楠"), ("zheng'shuang", "郑爽"), ("liang'xin", "梁鑫"),
        ("song'jia", "宋佳"), ("tang'yue", "唐悦"), ("han'bing", "韩冰"), ("deng'jie", "邓洁"),
        ("feng'tao", "冯涛"), ("cao'yang", "曹阳"), ("peng'fei", "彭飞"), ("zeng'jing", "曾静"),
        ("xiao'ran", "萧然"), ("cheng'long", "成龍"), ("ye'lan", "叶蓝"), ("su'shan", "苏珊"),
        ("pan'wei", "潘伟"), ("du'juan", "杜鹃"), ("jiang'bo", "姜博"), ("liao'min", "廖敏"),
        ("qiu'hao", "邱浩"), ("nie'yuan", "聂远"), ("mo'han", "莫寒"), ("lu'xin", "卢欣"),
        ("jun'hao", "军浩"), ("tian'yu", "田雨"), ("fu'kang", "付康"), ("shen'yue", "沈悦"),
        ("ren'ping", "任平"), ("wen'jing", "文静"), ("yan'min", "闫敏"), ("cui'jie", "崔洁"),
        ("tian'jin", "天际"), ("wu'han", "雾寒"), ("jin'hua", "金华"), ("wen'zhou", "温州"),
        ("xu'zhou", "徐州"), ("yang'zhou", "扬州"), ("lu'yang", "洛阳"), ("kai'feng", "开封"),
        ("shao'xing", "绍兴"), ("wu'xi", "无锡"), ("chang'zhou", "常州"), ("nan'tong", "南通"),
        ("yan'tai", "烟台", ), ("wei'fang", "潍坊", ), ("luo'yang", "落阳"), ("tang'shan", "唐山"),
        ("bao'ding", "保定"), ("xu'chang", "许昌"), ("yue'yang", "岳阳"), ("xiang'tan", "湘潭"),
        ("heng'yang", "衡阳"), ("zhu'ma'dian", "驻马店"), ("luo'he", "漯河"), ("san'men'xia", "三门峡"),
        ("xin'xiang", "新乡"), ("an'yang", "安阳"), ("jiao'zuo", "焦作"), ("pu'tian", "莆田"),
        ("quan'zhou", "泉州", ), ("zhang'zhou", "漳州"), ("nan'ping", "南平"), ("long'yan", "龙岩"),
    ]
    out = []
    for item in candidates:
        k, w = item[0], item[1]
        if w not in EXCLUDED_WORDS and k not in EXCLUDED_READINGS and exists_in_db(conn, k, w):
            out.append((k, w))
    return out


def build_context_cases(conn: sqlite3.Connection) -> list[tuple[str, str, str]]:
    # 全新语境句：上文、读音、词面均不与 S4 重合；逐条校验出厂词库存在。
    verified = [
        ("医院旁边新开了一家", "yao'dian", "药店"),
        ("打印机没有纸了请", "jia'zhi", "加纸"),
        ("快递放在前台记得", "qu'jian", "取件"),
        ("这个软件更新以后更", "hao'yong", "好用"),
        ("手机马上没电了需要", "chong'dian", "充电"),
        ("会议定在下午三点请", "zhun'shi", "准时"),
        ("厨房水龙头坏了需要", "wei'xiu", "维修"),
        ("天气预报说今天有", "xiao'yu", "小雨"),
        ("这份合同条款需要", "que'ren", "确认"),
        ("书架上的小说已经", "luo'man", "落满"),
        ("孩子放学后先写", "zuo'ye", "作业"),
        ("健身完记得补充", "shui'fen", "水分"),
        ("长途 flight 换乘需要", "liu'yixia", "留一下"),
        ("冰箱里的牛奶已经", "guo'qi", "过期"),
        ("打印机墨盒需要", "geng'huan", "更换"),
        ("阳台上的花需要", "jiao'shui", "浇水"),
        ("会议室的空调有点", "tai'leng", "太冷"),
        ("这份报告数据需要", "he'dui", "核对"),
        ("新来的同事非常", "ren'zhen", "认真"),
        ("周报请在周五前", "ti'jiao", "提交"),
        ("出行前请检查", "zheng'jian", "证件"),
        ("宝宝睡觉前讲个", "gu'shi", "故事"),
        ("快递柜的取件码是", "liu'wei", "六位"),
        ("体检报告显示各项", "zheng'chang", "正常"),
        ("这条裤子有点", "bu'he'shen", "不合身"),
        ("晚饭后我们去", "san'bu", "散步"),
        ("电脑键盘上有个", "wu'zi", "污渍"),
        ("账单这个月的", "shui'fei", "水费"),
        ("请把窗户关好防止", "xia'yu", "下雨"),
        ("老板说下周一", "kai'hui", "开会"),
        ("快递员说他马上", "dao'lou'xia", "到楼下"),
        ("这个月的话费比", "shang'ge'yue", "上个月"),
        ("新款手机电池", "geng'jing'yong", "更经用"),
        ("图书馆的书要按时", "gui'huan", "归还"),
        ("楼下的超市晚上", "shi'dian", "十点"),
        ("洗衣机甩干功能", "huai'le", "坏了"),
        ("这次考试他考得", "bu'cuo", "不错"),
        ("爷爷每天早上都去", "duan'lian", "锻炼"),
        ("冰箱冷冻层结了", "bing'shuang", "冰霜"),
        ("地铁早高峰特别", "yong'ji", "拥挤"),
        ("相册里的照片帮", "zheng'li", "整理"),
        ("医生说要按时", "chi'yao", "吃药"),
        ("这份文件需要领导", "qian'zi", "签字"),
        ("阳台的晾衣架被", "feng'chui'dao", "风吹倒"),
        ("下个月的出差计划", "qu'xiao", "取消"),
        ("教室里的桌椅需要", "bai'fang", "摆放"),
        ("手机壳的颜色很", "hao'kan", "好看"),
        ("小区门口新装了", "men'jin", "门禁"),
    ]
    out = []
    seen_ctx = set()
    for ctx, key, word in verified:
        if ctx in seen_ctx or word in EXCLUDED_WORDS or key in EXCLUDED_READINGS:
            continue
        if exists_in_db(conn, key, word):
            seen_ctx.add(ctx)
            out.append((ctx, key, word))
    return out


def build_multi_stroke_cases() -> list[tuple[list[str], str]]:
    # 全新多笔句：覆盖 2–6 笔，全部避开 S4 与旧套件。
    cases = [
        # 2 笔
        (["ji", "hua"], "计划"),
        (["shi", "chang"], "市场"),
        (["yin", "hang"], "银行"),
        (["xue", "xiao"], "学校"),
        (["yi", "sheng"], "医生"),
        (["hai", "zi"], "孩子"),
        (["peng", "you"], "朋友"),
        (["gong", "si"], "公司"),
        (["jia", "ting"], "家庭"),
        (["she", "bei"], "设备"),
        (["xi", "tong"], "系统"),
        (["wang", "luo"], "网络"),
        (["xin", "xi"], "信息"),
        (["shu", "ju"], "数据"),
        (["wen", "jian"], "文件"),
        (["tu", "pian"], "图片"),
        # 3 笔
        (["qu", "mai", "cai"], "去买菜"),
        (["zai", "jia", "ma"], "在家吗"),
        (["he", "dian", "cha"], "喝点茶"),
        (["kan", "dian", "ying"], "看电影"),
        (["da", "che", "hui", "jia"], "打车回家"),
        (["mai", "dian", "xi"], "买东西"),
        (["jin", "xing", "zhong"], "进行中"),
        (["chi", "zao", "fan"], "吃早饭"),
        (["xie", "ri", "ji"], "写日记"),
        (["da", "sao", "wei", "sheng"], "打扫卫生"),
        (["chai", "kuai", "di"], "拆快递"),
        (["jie", "kai", "mi"], "解开谜"),
        (["zou", "lu", "qu"], "走路去"),
        (["pao", "bu", "ji"], "跑步机"),
        (["fu", "xi", "ban"], "复习班"),
        (["zhi", "ban", "biao"], "值班表"),
        # 4 笔
        (["wo", "kuai", "dao", "le"], "我快到了"),
        (["ni", "chi", "guo", "ma"], "你吃过吗"),
        (["jin", "tian", "bu", "mang"], "今天不忙"),
        (["ming", "tian", "jian", "ba"], "明天见吧"),
        (["qing", "deng", "yi", "xia"], "请等一下"),
        (["wo", "zai", "kai", "hui"], "我在开会"),
        (["shou", "ji", "mei", "dian"], "手机没电"),
        (["chu", "men", "dai", "san"], "出门带伞"),
        (["zao", "can", "chi", "sha"], "早餐吃啥"),
        (["wan", "fan", "he", "zhou"], "晚饭喝粥"),
        (["ba", "men", "da", "kai"], "把门打开"),
        (["gei", "wo", "liu", "yan"], "给我留言"),
        (["ti", "qian", "gao", "su"], "提前告诉"),
        (["shao", "deng", "wu", "fen"], "稍等五分"),
        (["lu", "shang", "du", "che"], "路上堵车"),
        (["bao", "wen", "bei", "zi"], "保温杯子"),
        # 5 笔
        (["wo", "men", "ming", "tian", "jian"], "我们明天见"),
        (["jin", "tian", "tai", "re", "le"], "今天太热了"),
        (["ni", "ji", "dian", "xia", "ban"], "你几点下班"),
        (["qing", "bang", "wo", "dai", "fan"], "请帮我带饭"),
        (["kuai", "dao", "lou", "xia", "le"], "快到楼下了"),
        (["wan", "shang", "yi", "qi", "chi"], "晚上一起吃"),
        (["che", "zi", "ting", "zai", "na"], "车子停在哪"),
        (["wo", "zai", "fu", "jin", "deng"], "我在附近等"),
        (["sheng", "bing", "ji", "de", "chi"], "生病记得吃"),
        (["zhou", "mo", "yi", "qi", "wan"], "周末一起玩"),
        (["bao", "guo", "yi", "jing", "fa"], "包裹已经发"),
        (["xian", "zai", "chu", "men", "ma"], "现在出门吗"),
        # 6 笔
        (["wo", "zai", "lu", "shang", "kuai", "dao"], "我在路上快到"),
        (["jin", "tian", "xu", "yao", "jia", "ban"], "今天需要加班"),
        (["qing", "ni", "shao", "deng", "wu", "fen"], "请你稍等五分"),
        (["ming", "tian", "zao", "shang", "ba", "dian"], "明天早上八点"),
        (["wo", "men", "xian", "zai", "chu", "fa"], "我们现在出发"),
        (["zhe", "zhou", "tai", "qi", "bu", "cuo"], "这周天气不错"),
    ]
    out = []
    for strokes, word in cases:
        if word in EXCLUDED_WORDS:
            continue
        if all(len(collapsed_digits(s)) >= 2 for s in strokes):
            out.append((strokes, word))
    return out


def make_entry(idx_prefix, seq, split, mode, category, source_group, writer_id, context, strokes, expected, profile):
    return {
        "id": f"{idx_prefix}_{seq:04d}",
        "split": split,
        "mode": mode,
        "category": category,
        "source_group": source_group,
        "writer_id": writer_id,
        "context": context,
        "strokes": strokes,
        "expected": expected,
        "profile": profile,
    }


def main() -> int:
    if not DB_PATH.exists():
        print(f"错误：词库不存在 {DB_PATH}", file=sys.stderr)
        return 1
    s4_words, s4_readings, s4_contexts, s4_writers, s4_joined = load_s4_leakage()

    conn = sqlite3.connect(f"file:{DB_PATH}?mode=ro", uri=True)
    used_words = set(EXCLUDED_WORDS) | s4_words | S4_AUTHORED_WORDS
    used_readings_base = set(EXCLUDED_READINGS) | s4_readings
    used_readings = set(used_readings_base)
    daily_pool, low_pool, mid_pool = query_lexicon_strata(conn, used_readings)
    person_names = [
        (k, w) for k, w in build_person_names(conn)
        if w not in used_words and k not in used_readings
    ]
    context_cases = [
        (ctx, k, w) for ctx, k, w in build_context_cases(conn)
        if w not in used_words and k not in used_readings and ctx not in s4_contexts
    ]
    multi_cases = [
        (strokes, w) for strokes, w in build_multi_stroke_cases()
        if w not in used_words and not (set(strokes) & used_readings)
    ]
    conn.close()

    # 逐类去重选取，全程避免与任何既有词面/读音撞车。
    def take_from(pool, count):
        picked = []
        for k, w, weight in pool:
            if w in used_words or k in used_readings:
                continue
            if len(collapsed_digits(k)) < 2:
                continue
            used_words.add(w)
            used_readings.add(k)
            picked.append((k, w, weight))
            if len(picked) >= count:
                break
        return picked

    # 作者多笔句初筛：与最终断言同判据——词面三层排除 + 完整连读不与 S4 重合 + 末笔内容音节新鲜。
    # （固定句式骨架音节 wo/qu/kan 等允许与 S4 多笔句的逐音节重合，完整输入轨迹仍是全新的。）
    def multi_ok(strokes: list[str], w: str) -> bool:
        if w in EXCLUDED_WORDS or w in s4_words or w in S4_AUTHORED_WORDS:
            return False
        joined = "'".join(strokes)
        if joined in s4_joined:
            return False
        if strokes[-1] in s4_readings or strokes[-1] in EXCLUDED_READINGS:
            return False
        return True

    multi_clean: list[tuple[list[str], str]] = []
    for strokes, w in multi_cases:
        if multi_ok(strokes, w):
            multi_clean.append((strokes, w))

    for k, w in person_names:
        used_words.add(w)
        used_readings.add(k)
    for _, k, w in context_cases:
        used_words.add(w)
        used_readings.add(k)
    # 预订已通过初筛的作者多笔句，防止词池抢占其词面。
    for strokes, w in multi_clean:
        used_words.add(w)
        used_readings.update(strokes)

    daily_sel = take_from(daily_pool, 300)
    low_sel = take_from(low_pool, 180)
    offset_sel = take_from(mid_pool, 140)
    corner_sel = take_from(daily_pool[300:] + mid_pool[140:], 140)

    dev_writers = [
        ("w5_dev_1", 0.26, -0.08, 0.04),
        ("w5_dev_2", -0.18, 0.14, 0.05),
    ]
    hold_writers = [
        ("w5_hold_1", 0.28, -0.10, 0.05),
        ("w5_hold_2", -0.26, 0.12, 0.05),
        ("w5_hold_3", 0.20, 0.16, 0.04),
        ("w5_hold_4", -0.22, -0.16, 0.05),
    ]

    entries_26 = {"dev": [], "holdout": []}
    entries_nk = {"dev": [], "holdout": []}
    seq = {"a26": 0, "b26": 0, "ank": 0, "bnk": 0}

    def add_both(cat, group_id, ctx, strokes, word, profile_fn, nk_include=True):
        sp = split_bucket(group_id)
        bucket = "dev" if sp == "dev" else "holdout"
        if bucket == "dev":
            seq["a26"] += 1
            wid, prof = profile_fn("dev", seq["a26"])
            entries_26["dev"].append(make_entry("a26", seq["a26"], "dev", "26key", cat, group_id, wid, ctx, strokes, word, prof))
            if nk_include:
                seq["ank"] += 1
                entries_nk["dev"].append(make_entry("ank", seq["ank"], "dev", "ninekey", cat, group_id, wid, ctx, strokes, word, prof))
        else:
            seq["b26"] += 1
            wid, prof = profile_fn("holdout", seq["b26"])
            entries_26["holdout"].append(make_entry("b26", seq["b26"], "holdout", "26key", cat, group_id, wid, ctx, strokes, word, prof))
            if nk_include:
                seq["bnk"] += 1
                entries_nk["holdout"].append(make_entry("bnk", seq["bnk"], "holdout", "ninekey", cat, group_id, wid, ctx, strokes, word, prof))

    clean_prof = lambda _sp, _n: ("clean", {"kind": "clean"})
    offset_prof = lambda sp, n: (
        (dev_writers if sp == "dev" else hold_writers)[n % (2 if sp == "dev" else 4)][0],
        {
            "kind": "one_hand_offset",
            "dx": (dev_writers if sp == "dev" else hold_writers)[n % (2 if sp == "dev" else 4)][1],
            "dy": (dev_writers if sp == "dev" else hold_writers)[n % (2 if sp == "dev" else 4)][2],
            "jitter": (dev_writers if sp == "dev" else hold_writers)[n % (2 if sp == "dev" else 4)][3],
            "seed": 5000 + n,
        },
    )
    corner_prof = lambda _sp, n: (
        "clean",
        {"kind": "corner_cut", "cut_ratio": 0.27 + (n % 3) * 0.04, "jitter": 0.05, "seed": 5000 + n},
    )

    for k, w, _ in daily_sel:
        add_both("daily_common", f"word:{w}", "", [k], w, clean_prof, nk_include=True)
    for k, w, _ in low_sel:
        add_both("low_freq", f"word:{w}", "", [k], w, clean_prof, nk_include=len(entries_nk["holdout"]) < 240)
    for k, w in person_names:
        add_both("person_name", f"person:{w}", "", [k], w, clean_prof, nk_include=True)
    for k, w, _ in offset_sel:
        add_both("one_hand_offset", f"offset:{w}", "", [k], w, offset_prof, nk_include=True)
    for k, w, _ in corner_sel:
        add_both("corner_cut", f"corner:{w}", "", [k], w, corner_prof, nk_include=False)
    for ctx, k, w in context_cases:
        add_both("context_disambig", f"ctx:{ctx}->{w}", ctx, [k], w, clean_prof, nk_include=True)

    # 多笔句：作者候选优先，再从剩余新鲜词池用固定句式骨架回填，保证覆盖 2–6 笔。
    multi_used: list[tuple[list[str], str]] = list(multi_clean)
    scaffold_fillers = take_from(daily_pool[300:] + low_pool[180:] + mid_pool[140:], 80)
    scaffolds = [
        ([], ""),                                   # 2 笔：词本身
        (["wo", "qu"], "我去"),
        (["ni", "kan"], "你看"),
        (["wo", "xiang", "mai"], "我想买"),
        (["wo", "men", "xu", "yao"], "我们需要"),
        (["wo", "men", "qu", "mai"], "我们去买"),
    ]
    for k, w, _ in scaffold_fillers:
        if len(multi_used) >= 45:
            break
        for add_strokes, prefix in scaffolds:
            strokes = add_strokes + [k]
            surface = prefix + w
            if surface in used_words or not multi_ok(strokes, surface):
                continue
            if len(strokes) > 6 or any(len(collapsed_digits(s)) < 2 for s in strokes):
                continue
            used_words.add(surface)
            used_readings.update(strokes)
            multi_used.append((strokes, surface))
            break
    for strokes, w in multi_used:
        add_both("multi_stroke_2_to_6", f"multi:{w}", "", strokes, w, clean_prof, nk_include=True)

    # 零泄漏校验：S5 内部 dev/holdout 互斥 + 对 S4 全集与旧套件零泄漏。
    for name, ds in [("26key", entries_26), ("ninekey", entries_nk)]:
        dev_words = {e["expected"] for e in ds["dev"]}
        hold_words = {e["expected"] for e in ds["holdout"]}
        assert not (dev_words & hold_words), f"{name} dev/holdout 词面泄漏: {dev_words & hold_words}"
        dev_ctx = {e["context"] for e in ds["dev"] if e["context"]}
        hold_ctx = {e["context"] for e in ds["holdout"] if e["context"]}
        assert not (dev_ctx & hold_ctx), f"{name} dev/holdout 上文泄漏: {dev_ctx & hold_ctx}"
        dev_wid = {e["writer_id"] for e in ds["dev"] if e["writer_id"] != "clean"}
        hold_wid = {e["writer_id"] for e in ds["holdout"] if e["writer_id"] != "clean"}
        assert not (dev_wid & hold_wid), f"{name} dev/holdout writer_id 泄漏: {dev_wid & hold_wid}"
        # 对 S4 的三层零泄漏：单笔条目按逐音节严格判据；多笔条目按完整连读 + 末笔内容音节判据
        # （固定句式骨架音节 wo/qu/ni/kan 等允许与 S4 重合，完整输入轨迹仍是全新的）。
        all_words = {e["expected"] for e in ds["dev"]} | {e["expected"] for e in ds["holdout"]}
        all_ctx = {e["context"] for e in ds["dev"] + ds["holdout"] if e["context"]}
        single_readings = {
            e["strokes"][0] for e in ds["dev"] + ds["holdout"] if len(e["strokes"]) == 1
        }
        multi_rows = [e for e in ds["dev"] + ds["holdout"] if len(e["strokes"]) > 1]
        multi_joined = {"'".join(e["strokes"]) for e in multi_rows}
        multi_last = {e["strokes"][-1] for e in multi_rows}
        assert not (all_words & s4_words), f"{name} 与 S4 词面泄漏: {sorted(all_words & s4_words)[:8]}"
        assert not (all_words & EXCLUDED_WORDS), f"{name} 与旧套件词面泄漏: {sorted(all_words & EXCLUDED_WORDS)[:8]}"
        assert not (all_words & S4_AUTHORED_WORDS), f"{name} 与 S4 作者候选词面泄漏: {sorted(all_words & S4_AUTHORED_WORDS)[:8]}"
        assert not (single_readings & s4_readings), f"{name} 与 S4 单笔读音泄漏: {sorted(single_readings & s4_readings)[:8]}"
        assert not (single_readings & EXCLUDED_READINGS), f"{name} 与旧套件读音泄漏: {sorted(single_readings & EXCLUDED_READINGS)[:8]}"
        assert not (multi_joined & s4_joined), f"{name} 与 S4 连读泄漏: {sorted(multi_joined & s4_joined)[:8]}"
        assert not (multi_last & s4_readings), f"{name} 与 S4 多笔内容音节泄漏: {sorted(multi_last & s4_readings)[:8]}"
        assert not (all_ctx & s4_contexts), f"{name} 与 S4 上文泄漏: {sorted(all_ctx & s4_contexts)[:8]}"
        all_wid = {e["writer_id"] for e in ds["dev"] + ds["holdout"] if e["writer_id"] != "clean"}
        assert not (all_wid & s4_writers), f"{name} 与 S4 书写者泄漏: {all_wid & s4_writers}"

    assert len(entries_26["holdout"]) >= 500, f"holdout_26key 不足 500: {len(entries_26['holdout'])}"
    assert len(entries_nk["holdout"]) >= 300, f"holdout_ninekey 不足 300: {len(entries_nk['holdout'])}"

    OUT_DIR.mkdir(parents=True, exist_ok=True)
    db_sha = hashlib.sha256(DB_PATH.read_bytes()).hexdigest()
    files = {
        "dev_26key.jsonl": entries_26["dev"],
        "holdout_26key.jsonl": entries_26["holdout"],
        "dev_ninekey.jsonl": entries_nk["dev"],
        "holdout_ninekey.jsonl": entries_nk["holdout"],
    }
    sha_lines = []
    counts = {}
    for fname, items in files.items():
        p = OUT_DIR / fname
        p.write_text("\n".join(json.dumps(x, ensure_ascii=False) for x in items) + "\n", encoding="utf-8")
        digest = hashlib.sha256(p.read_bytes()).hexdigest()
        sha_lines.append(f"{digest}  {fname}")
        cat_counts: dict[str, int] = {}
        for x in items:
            cat_counts[x["category"]] = cat_counts.get(x["category"], 0) + 1
        counts[fname] = {"total": len(items), "categories": cat_counts}

    (OUT_DIR / "manifest.sha256").write_text("\n".join(sha_lines) + "\n", encoding="utf-8")
    manifest = {
        "version": "s5-dataset-v1",
        "purpose": "SHAPE_DIR_SCALE 等已冻结方案的未调参一次性配对验收；回归仍以 s4-dataset-v1 holdout 为准",
        "source_db": str(DB_PATH.relative_to(ROOT)),
        "source_db_sha256": db_sha,
        "zero_leakage": {
            "vs_s4_dataset_v1": True,
            "vs_s4_authored_candidates": True,
            "vs_legacy_fixed_suites": True,
            "verified": True,
        },
        "counts": counts,
    }
    (OUT_DIR / "manifest.json").write_text(json.dumps(manifest, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
    print(json.dumps(manifest, ensure_ascii=False, indent=2))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
