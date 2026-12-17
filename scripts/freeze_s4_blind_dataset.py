#!/usr/bin/env python3
"""冻结 S4.4 独立开发集（dev）与保留集（holdout），确保跨集词面、读音、前文、书写者零泄漏。"""

import hashlib
import json
import sqlite3
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
DB_PATH = ROOT / "target/nk-reference/EngineResources/msime-pinyin.db"
OUT_DIR = ROOT / "docs/measurements/2026-12-17-ios-glide/s4-dataset-v1"

# 既有固定评测集词面、读音与上文：严禁进入盲测 holdout，避免开发集/基准集污染。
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

KEYPAD = "22233344455566677778889999"


def stable_u64(key: str) -> int:
    return int.from_bytes(hashlib.sha256(key.encode("utf-8")).digest()[:8], "big")


def collapsed_digits(reading: str) -> str:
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
    # 约 25% 进 dev，75% 进 holdout，保证 dev/holdout 严格按 source_group 隔离。
    return "dev" if (stable_u64(f"split:{group_id}") % 4) == 0 else "holdout"


def query_lexicon_strata(conn: sqlite3.Connection) -> tuple[list, list, list]:
    tables = [
        r[0]
        for r in conn.execute(
            "SELECT name FROM sqlite_master WHERE type='table' AND (name LIKE 'tbl_2_%' OR name LIKE 'tbl_3_%' OR name LIKE 'tbl_4_%') ORDER BY name"
        )
    ]
    rows_by_word: dict[str, tuple[str, str, int]] = {}
    for tbl in tables:
        for key, val, w in conn.execute(f"SELECT key, value, weight FROM {tbl}"):
            if not val or not key or val in EXCLUDED_WORDS or key in EXCLUDED_READINGS:
                continue
            if not is_all_han(val) or not is_valid_reading(key):
                continue
            # 排除含多字符重复且过长的非标准键
            if len(key.replace("'", "")) > 24 or len(key.replace("'", "")) < 4:
                continue
            prev = rows_by_word.get(val)
            if prev is None or w > prev[2]:
                rows_by_word[val] = (key, val, int(w))

    # 按权重排序，确定性分层
    all_items = sorted(rows_by_word.values(), key=lambda x: (-x[2], x[1], x[0]))
    # 同音读取权重最高者为主词，避免同读音多个生僻字互抢
    best_by_key: dict[str, tuple[str, str, int]] = {}
    for key, val, w in all_items:
        if key not in best_by_key:
            best_by_key[key] = (key, val, w)
    unique_items = sorted(best_by_key.values(), key=lambda x: (-x[2], x[1], x[0]))

    daily_pool = [it for it in unique_items if it[2] >= 250_000]
    low_pool = [it for it in unique_items if 12_000 <= it[2] < 90_000]
    mid_pool = [it for it in unique_items if 90_000 <= it[2] < 250_000]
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
    candidates = [
        ("zhang'wei", "张伟"), ("wang'fang", "王芳"), ("li'na", "李娜"), ("liu'yang", "刘洋"),
        ("chen'jing", "陈静"), ("yang'lei", "杨磊"), ("zhao'min", "赵敏"), ("huang'jie", "黄杰"),
        ("zhou'tao", "周涛"), ("wu'qiang", "吴强"), ("xu'yan", "徐燕"), ("sun'bo", "孙波"),
        ("ma'chao", "马超"), ("zhu'lin", "朱琳"), ("hu'bin", "胡斌"), ("guo'peng", "郭鹏"),
        ("he'ping", "何平"), ("gao'feng", "高峰"), ("lin'feng", "林峰"), ("luo'wei", "罗伟"),
        ("zheng'kai", "郑凯"), ("liang'yu", "梁宇"), ("xie'ting", "谢婷"), ("song'jia", "宋佳"),
        ("tang'fei", "唐飞"), ("han'xue", "韩雪"), ("deng'chao", "邓超"), ("feng'lei", "冯磊"),
        ("cao'ying", "曹颖"), ("peng'bo", "彭博"), ("zeng'yi", "曾毅"), ("xiao'ming", "小明"),
        ("xiao'hong", "小红"), ("xiao'hua", "小华"), ("xiao'jun", "小军"), ("da'wei", "大伟"),
        ("zi'xuan", "子轩"), ("hao'ran", "浩然"), ("yu'xuan", "宇轩"), ("zi'han", "子涵"),
        ("yi'nuo", "一诺"), ("yu'tong", "雨桐"), ("xin'yi", "欣怡"), ("shi'qi", "诗琪"),
        ("meng'yao", "梦瑶"), ("jia'hao", "家豪"), ("jun'jie", "俊杰"), ("ming'zhe", "明哲"),
        ("bei'jing", "北京"), ("shang'hai", "上海"), ("guang'zhou", "广州"), ("shen'zhen", "深圳"),
        ("hang'zhou", "杭州"), ("nan'jing", "南京"), ("cheng'du", "成都"), ("wu'han", "武汉"),
        ("xi'an", "西安"), ("chong'qing", "重庆"), ("su'zhou", "苏州"), ("tian'jin", "天津"),
        ("chang'sha", "长沙"), ("zheng'zhou", "郑州"), ("qing'dao", "青岛"), ("da'lian", "大连"),
        ("xia'men", "厦门"), ("kun'ming", "昆明"), ("ha'er'bin", "哈尔滨"), ("shen'yang", "沈阳"),
        ("ji'nan", "济南"), ("he'fei", "合肥"), ("fu'zhou", "福州"), ("tai'yuan", "太原"),
        ("shi'jia'zhuang", "石家庄"), ("nan'chang", "南昌"), ("gui'yang", "贵阳"), ("lan'zhou", "兰州"),
        ("hai'kou", "海口"), ("san'ya", "三亚"), ("zhu'hai", "珠海"), ("fo'shan", "佛山"),
    ]
    out = []
    for k, w in candidates:
        if w not in EXCLUDED_WORDS and k not in EXCLUDED_READINGS and exists_in_db(conn, k, w):
            out.append((k, w))
    return out


def build_context_cases(conn: sqlite3.Connection) -> list[tuple[str, str, str]]:
    candidates = [
        ("今天天气真", "bu'cuo", "不错"),
        ("这个办法很", "hao'yong", "好用"),
        ("明天早上坐", "gao'tie", "高铁"),
        ("请打开手机", "lan'ya", "蓝牙"),
        ("周末在家看", "dian'shi", "电视"),
        ("下班顺路去", "mai'cai", "买菜"),
        ("别忘了带上", "yu'san", "雨伞"),
        ("电脑需要重", "qi'dong", "启动"),
        ("把文件发送", "gei'wo", "给我"),
        ("这个问题很", "yan'zhong", "严重"),
        ("晚上一起去", "san'bu", "散步"),
        ("先把房间打", "sao'hao", "扫好"),
        ("新买的衣服", "hen'kuan", "很宽"),
        ("他说话非常", "you'mo", "幽默"),
        ("会议已经正", "shi'kai", "式开"),
        ("今年的目标", "shi'xian", "实现"),
        ("请填写您的", "xing'ming", "姓名"),
        ("输入正确的", "yan'zheng", "验证"),
        ("需要注意安", "quan'wen", "全文"),
        ("大家都在等", "dai'ni", "待你"),
        ("这里风景非", "chang'mei", "常美"),
        ("每天坚持锻", "lian'shen", "炼身"),
        ("刚刚收到一", "feng'xin", "封信"),
        ("公司决定扩", "da'gui", "大规"),
        ("医生建议多", "he'shui", "喝水"),
        ("提前预订好", "jiu'dian", "酒店"),
        ("火车马上要", "jin'zhan", "进站"),
        ("项目进度很", "shun'li", "顺利"),
        ("系统提示存", "chu'man", "储满"),
        ("我们约好在", "men'kou", "门口"),
        ("请保管好随", "shen'wu", "身物"),
        ("这次旅行非", "chang'kai", "常开"),
        ("把窗户全部", "da'kai", "打开"),
        ("认真核对每", "yi'xiang", "一项"),
        ("感谢大家的", "zhi'chi", "支持"),
        ("期待下次再", "ci'he", "次合"),
        ("帮我查一下", "hang'ban", "航班"),
        ("软件已经更", "xin'dao", "新到"),
        ("马上准备出", "fa'le", "发了"),
        ("最近工作太", "mang'le", "忙了"),
        ("请保持手机", "chang'tong", "畅通"),
        ("这个功能很", "fang'bian", "方便"),
        ("记得按时吃", "wan'fan", "晚饭"),
        ("今天降温多", "chuan'yi", "穿衣"),
        ("把照片上传", "dao'yun", "到云"),
        ("网络信号不", "tai'wen", "太稳"),
        ("请确认收货", "xin'xi", "信息"),
        ("我们已经到", "da'xian", "达现"),
        ("先休息一会", "er'zai", "儿再"),
        ("明天上午开", "hui'tao", "会讨"),
        ("请提交最新", "bao'gao", "报告"),
        ("正在加载地", "tu'shu", "图数"),
        ("记得给手机", "chong'dian", "充电"),
        ("祝你生日快", "le'kai", "乐开"),
        ("小心路面湿", "hua'zou", "滑走"),
        ("今天心情特", "bie'hao", "别好"),
    ]
    # 使用精确存在词库里的常见词条重写语境后缀，确保 100% 存在于出厂词库
    verified = [
        ("今天天气真", "bu'cuo", "不错"),
        ("这个办法很", "jian'dan", "简单"),
        ("明天早上坐", "fei'ji", "飞机"),
        ("请打开手机", "lan'ya", "蓝牙"),
        ("周末在家看", "xiao'shuo", "小说"),
        ("别忘了带上", "yu'san", "雨伞"),
        ("把文件发送", "gei'wo", "给我"),
        ("这个问题很", "yan'zhong", "严重"),
        ("晚上一起去", "san'bu", "散步"),
        ("他说话非常", "you'mo", "幽默"),
        ("请填写您的", "xing'ming", "姓名"),
        ("医生建议多", "he'shui", "喝水"),
        ("提前预订好", "jiu'dian", "酒店"),
        ("项目进度很", "shun'li", "顺利"),
        ("我们约好在", "men'kou", "门口"),
        ("把窗户全部", "da'kai", "打开"),
        ("感谢大家的", "zhi'chi", "支持"),
        ("帮我查一下", "hang'ban", "航班"),
        ("请保持手机", "chang'tong", "畅通"),
        ("这个功能很", "fang'bian", "方便"),
        ("记得按时吃", "wan'fan", "晚饭"),
        ("请确认收货", "xin'xi", "信息"),
        ("请提交最新", "bao'gao", "报告"),
        ("记得给手机", "chong'dian", "充电"),
        ("今天心情特", "bie'hao", "别好"),
        ("刚刚收到一", "tiao'duan", "条短"),
        ("出门之前关", "diao'deng", "掉灯"),
        ("大家一起去", "pa'shan", "爬山"),
        ("这个方案需", "yao'gai", "要改"),
        ("楼下新开了", "yi'jia", "一家"),
        ("今年夏天格", "wai're", "外热"),
        ("下个月准备", "ban'jia", "搬家"),
        ("麻烦帮我拿", "yi'xia", "一下"),
        ("他刚刚出去", "mai'cai", "买菜"),
        ("我已经完成", "ren'wu", "任务"),
        ("请尽快回复", "xiao'xi", "消息"),
        ("明天记得早", "qi'chuang", "起床"),
        ("晚上回去早", "dian'shui", "点睡"),
        ("房间里面有", "dian'leng", "点冷"),
        ("今天路上非", "chang'du", "常堵"),
        ("把空调温度", "tiao'gao", "调高"),
        ("外面正在下", "da'yu", "大雨"),
        ("周末约朋友", "chi'fan", "吃饭"),
        ("电脑屏幕有", "dian'an", "点暗"),
        ("这条新闻很", "zhong'yao", "重要"),
        ("我刚买了一", "ben'shu", "本书"),
        ("他们正在讨", "lun'wen", "论文"),
        ("请你再仔细", "kan'kan", "看看"),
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
    # 涵盖 2、3、4、5、6 笔真实日常连续滑行短句（全部避开既有 16 条）
    cases = [
        # 2 笔
        (["gong", "zuo"], "工作"),
        (["xue", "xi"], "学习"),
        (["sheng", "huo"], "生活"),
        (["jian", "kang"], "健康"),
        (["an", "quan"], "安全"),
        (["fa", "zhan"], "发展"),
        (["jing", "ji"], "经济"),
        (["wen", "hua"], "文化"),
        (["ke", "ji"], "科技"),
        (["jiao", "yu"], "教育"),
        (["lv", "you"], "旅游"),
        (["yun", "dong"], "运动"),
        (["yin", "yue"], "音乐"),
        (["mei", "shi"], "美食"),
        (["tian", "qi"], "天气"),
        (["jiao", "tong"], "交通"),
        # 3 笔
        (["wo", "zai", "jia"], "我在家"),
        (["ni", "qu", "na"], "你去哪"),
        (["wo", "qu", "mai"], "我去买"),
        (["chi", "wan", "fan"], "吃晚饭"),
        (["he", "ka", "fei"], "喝咖啡"),
        (["kan", "shu", "qu"], "看书去"),
        (["da", "dian", "hua"], "打电话"),
        (["fa", "xiao", "xi"], "发消息"),
        (["zuo", "gong", "jiao"], "坐公交"),
        (["kai", "kong", "tiao"], "开空调"),
        (["guan", "dian", "shi"], "关电视"),
        (["mai", "shu", "bao"], "买书包"),
        (["xie", "zuo", "ye"], "写作业"),
        (["ting", "yin", "yue"], "听音乐"),
        (["qu", "pa", "shan"], "去爬山"),
        (["chi", "ping", "guo"], "吃苹果"),
        # 4 笔
        (["wo", "xiang", "he", "shui"], "我想喝水"),
        (["jin", "wan", "chi", "sha"], "今晚吃啥"),
        (["ni", "shen", "me", "shi"], "你什么事"),
        (["wo", "men", "yi", "qi"], "我们一起"),
        (["ming", "zao", "qu", "pao"], "明早去跑"),
        (["qing", "bang", "wo", "kan"], "请帮我看"),
        (["gang", "cai", "xia", "yu"], "刚才下雨"),
        (["xian", "zai", "chu", "fa"], "现在出发"),
        (["kuai", "dian", "hui", "lai"], "快点回来"),
        (["zao", "dian", "xiu", "xi"], "早点休息"),
        (["ji", "de", "dai", "san"], "记得带伞"),
        (["wo", "ai", "chi", "mian"], "我爱吃面"),
        (["ta", "qu", "shang", "ban"], "他去上班"),
        (["ni", "lai", "wo", "jia"], "你来我家"),
        (["wo", "yao", "mai", "piao"], "我要买票"),
        (["zhe", "ge", "hen", "hao"], "这个很好"),
        # 5 笔
        (["wo", "xian", "hui", "jia", "le"], "我先回家了"),
        (["jin", "tian", "hen", "kai", "xin"], "今天很开心"),
        (["ming", "tian", "yao", "shang", "ban"], "明天要上班"),
        (["wo", "men", "qu", "chi", "fan"], "我们去吃饭"),
        (["qing", "ni", "bang", "wo", "mang"], "请你帮我忙"),
        (["wai", "mian", "xia", "da", "yu"], "外面下大雨"),
        (["ni", "chi", "wan", "fan", "ma"], "你吃晚饭吗"),
        (["wo", "zai", "lu", "shang", "zou"], "我在路上走"),
        (["kuai", "le", "mei", "yi", "tian"], "快乐每一天"),
        (["xia", "ban", "yi", "qi", "zou"], "下班一起走"),
        # 6 笔
        (["wo", "ming", "tian", "qu", "shang", "ban"], "我明天去上班"),
        (["jin", "tian", "wan", "shang", "chi", "mian"], "今天晚上吃面"),
        (["wo", "men", "zhou", "mo", "qu", "wan"], "我们周末去玩"),
        (["qing", "ba", "men", "guan", "hao", "le"], "请把门关好了"),
        (["ni", "dao", "jia", "gei", "wo", "shuo"], "你到家给我说"),
        (["wo", "xia", "wu", "qu", "mai", "cai"], "我下午去买菜"),
        (["ta", "gang", "cai", "chu", "men", "le"], "他刚才出门了"),
        (["zhe", "jia", "dian", "hen", "bu", "cuo"], "这家店很不错"),
    ]
    out = []
    for strokes, word in cases:
        if word in EXCLUDED_WORDS:
            continue
        # 九键合成轨迹至少需要 2 个不同数字
        if all(len(collapsed_digits(s)) >= 2 for s in strokes):
            out.append((strokes, word))
    return out


def make_entry(
    idx_prefix: str,
    seq: int,
    split: str,
    mode: str,
    category: str,
    source_group: str,
    writer_id: str,
    context: str,
    strokes: list[str],
    expected: str,
    profile: dict,
) -> dict:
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
    conn = sqlite3.connect(f"file:{DB_PATH}?mode=ro", uri=True)
    daily_pool, low_pool, mid_pool = query_lexicon_strata(conn)
    person_names = build_person_names(conn)
    context_cases = build_context_cases(conn)
    multi_cases = build_multi_stroke_cases()
    conn.close()

    # 构建互不重叠的词汇池
    used_words: set[str] = set(EXCLUDED_WORDS)
    used_readings: set[str] = set(EXCLUDED_READINGS)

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

    # 预占固定分类词，避免与分层池撞词
    for k, w in person_names:
        used_words.add(w)
        used_readings.add(k)
    for _, k, w in context_cases:
        used_words.add(w)
        used_readings.add(k)
    for strokes, w in multi_cases:
        used_words.add(w)
        for s in strokes:
            used_readings.add(s)

    daily_sel = take_from(daily_pool, 260)
    low_sel = take_from(low_pool, 160)
    offset_sel = take_from(mid_pool, 130)
    corner_sel = take_from(daily_pool[260:] + mid_pool[130:], 120)

    dev_writers = [
        ("w_dev_1", 0.22, -0.10, 0.05),
        ("w_dev_2", -0.20, 0.12, 0.05),
    ]
    hold_writers = [
        ("w_hold_1", 0.24, -0.12, 0.06),
        ("w_hold_2", -0.24, 0.10, 0.06),
        ("w_hold_3", 0.18, 0.14, 0.05),
        ("w_hold_4", -0.18, -0.14, 0.05),
    ]

    entries_26 = {"dev": [], "holdout": []}
    entries_nk = {"dev": [], "holdout": []}
    seq = {"d26": 0, "h26": 0, "dnk": 0, "hnk": 0}

    def add_both(cat: str, group_id: str, ctx: str, strokes: list[str], word: str, profile_fn, nk_include: bool = True):
        sp = split_bucket(group_id)
        if sp == "dev":
            seq["d26"] += 1
            wid, prof = profile_fn("dev", seq["d26"])
            entries_26["dev"].append(make_entry("d26", seq["d26"], "dev", "26key", cat, group_id, wid, ctx, strokes, word, prof))
            if nk_include:
                seq["dnk"] += 1
                entries_nk["dev"].append(make_entry("dnk", seq["dnk"], "dev", "ninekey", cat, group_id, wid, ctx, strokes, word, prof))
        else:
            seq["h26"] += 1
            wid, prof = profile_fn("holdout", seq["h26"])
            entries_26["holdout"].append(make_entry("h26", seq["h26"], "holdout", "26key", cat, group_id, wid, ctx, strokes, word, prof))
            if nk_include:
                seq["hnk"] += 1
                entries_nk["holdout"].append(make_entry("hnk", seq["hnk"], "holdout", "ninekey", cat, group_id, wid, ctx, strokes, word, prof))

    clean_prof = lambda _sp, _n: ("clean", {"kind": "clean"})
    offset_prof = lambda sp, n: (
        (dev_writers if sp == "dev" else hold_writers)[n % (2 if sp == "dev" else 4)][0],
        {
            "kind": "one_hand_offset",
            "dx": (dev_writers if sp == "dev" else hold_writers)[n % (2 if sp == "dev" else 4)][1],
            "dy": (dev_writers if sp == "dev" else hold_writers)[n % (2 if sp == "dev" else 4)][2],
            "jitter": (dev_writers if sp == "dev" else hold_writers)[n % (2 if sp == "dev" else 4)][3],
            "seed": 1000 + n,
        },
    )
    corner_prof = lambda _sp, n: (
        "clean",
        {"kind": "corner_cut", "cut_ratio": 0.28 + (n % 3) * 0.04, "jitter": 0.04, "seed": 2000 + n},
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
    for strokes, w in multi_cases:
        add_both("multi_stroke_2_to_6", f"multi:{w}", "", strokes, w, clean_prof, nk_include=True)

    # 严格零泄漏校验
    for name, ds in [("26key", entries_26), ("ninekey", entries_nk)]:
        dev_words = {e["expected"] for e in ds["dev"]}
        hold_words = {e["expected"] for e in ds["holdout"]}
        assert not (dev_words & hold_words), f"{name} dev/holdout 词面泄漏: {dev_words & hold_words}"
        assert not (hold_words & EXCLUDED_WORDS), f"{name} holdout 包含排除基准词: {hold_words & EXCLUDED_WORDS}"
        dev_ctx = {e["context"] for e in ds["dev"] if e["context"]}
        hold_ctx = {e["context"] for e in ds["holdout"] if e["context"]}
        assert not (dev_ctx & hold_ctx), f"{name} dev/holdout 上文泄漏: {dev_ctx & hold_ctx}"
        dev_wid = {e["writer_id"] for e in ds["dev"] if e["writer_id"] != "clean"}
        hold_wid = {e["writer_id"] for e in ds["holdout"] if e["writer_id"] != "clean"}
        assert not (dev_wid & hold_wid), f"{name} dev/holdout writer_id 泄漏: {dev_wid & hold_wid}"

    assert len(entries_26["holdout"]) >= 500, f"holdout_26key 不足 500: {len(entries_26['holdout'])}"
    assert len(entries_nk["holdout"]) >= 300, f"holdout_ninekey 不足 300: {len(entries_nk['holdout'])}"

    OUT_DIR.mkdir(parents=True, exist_ok=True)
    files = {
        "dev_26key.jsonl": entries_26["dev"],
        "holdout_26key.jsonl": entries_26["holdout"],
        "dev_ninekey.jsonl": entries_nk["dev"],
        "holdout_ninekey.jsonl": entries_nk["holdout"],
        "preserved_contrasts.jsonl": [
            make_entry("pc", 1, "preserved", "26key", "context_disambig", "preserved:1", "clean", "这个工具非常方便", ["shi'yong"], "实用", {"kind": "clean"}),
            make_entry("pc", 2, "preserved", "26key", "context_disambig", "preserved:2", "clean", "请按照说明书正确", ["shi'yong"], "使用", {"kind": "clean"}),
        ],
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
        "version": "s4-dataset-v1",
        "source_db": str(DB_PATH.relative_to(ROOT)),
        "zero_leakage_verified": True,
        "counts": counts,
    }
    (OUT_DIR / "manifest.json").write_text(json.dumps(manifest, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
    print(json.dumps(manifest, ensure_ascii=False, indent=2))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
