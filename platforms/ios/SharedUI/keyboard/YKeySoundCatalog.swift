import Foundation

/// Y 键盘内置按键音效的 11 个原生分类，顺序与中文标题与原版一致。
enum YKeySoundGroup: Int, CaseIterable, Identifiable, Sendable {
  case keys = 0
  case folk = 1
  case world = 2
  case percussion = 3
  case nature = 4
  case animal = 5
  case life = 6
  case china = 7
  case retro = 8
  case play = 9
  case fantasy = 10

  var id: Int { rawValue }

  var title: String {
    switch self {
    case .keys: return "键盘开关"
    case .folk: return "民乐"
    case .world: return "乐器"
    case .percussion: return "打击"
    case .nature: return "自然"
    case .animal: return "动物"
    case .life: return "生活"
    case .china: return "中国风"
    case .retro: return "复古"
    case .play: return "游戏运动"
    case .fantasy: return "奇幻"
    }
  }
}

/// Y 键盘内置单款音效的元数据定义。
struct YKeySoundBuiltIn: Equatable, Hashable, Identifiable, Sendable {
  let id: String
  let title: String
  let blurb: String
  let group: YKeySoundGroup
  /// 为 `true` 时表示固定音高音色（如电话拨号音、钢琴、部分乐器），播放时不叠加随机音高微扰。
  let fixedPitch: Bool

  /// 在 `plugins.key_sound.pack` 中使用的完整标识，带 `y-` 前缀以免与水杉自有音效包冲突且符合 Rust `safe_id` 校验规则。
  var packID: String { YKeySoundCatalog.packPrefix + id }
  var isPiano: Bool { id == "piano" }
}

/// 钢琴音效的音源选择：真琴采样（Salamander Grand Piano V3）或合成音色。
enum YKeySoundPianoSource: String, CaseIterable, Sendable {
  case recorded
  case synthesized

  var title: String {
    switch self {
    case .recorded: return "真琴采样"
    case .synthesized: return "合成音色"
    }
  }
}

/// 钢琴音效的音色明暗选择：柔音（踩弱音踏板）或正常。
enum YKeySoundPianoTone: String, CaseIterable, Sendable {
  case mellow
  case normal

  var title: String {
    switch self {
    case .mellow: return "柔音"
    case .normal: return "正常"
    }
  }
}

/// 音效选择页的列表展示样式：紧凑胶囊网格或带简介的详细列表。
enum YKeySoundPickerLayout: String, CaseIterable, Sendable {
  case pills
  case list

  var title: String {
    switch self {
    case .pills: return "胶囊"
    case .list: return "列表"
    }
  }
}

/// Y 键盘全部 123 款内置音效目录及本地 `KeySounds/` 资源定位入口。
enum YKeySoundCatalog {
  /// 选择系统原生按键声（`UIDevice.current.playInputClick()`）时使用的偏好标识。
  static let systemPackID = "system"
  /// Y 键盘内置音效在偏好文档中的统一前缀（仅含小写字母与连字符，满足 Rust `safe_id` 校验）。
  static let packPrefix = "y-"
  /// 随包打包的 ZKS1 二进制音效目录名。
  static let directoryName = "KeySounds"

  static let all: [YKeySoundBuiltIn] = [
    YKeySoundBuiltIn(id: "blue", title: "青轴", blurb: "清脆的两段「咔哒」，松手还有一小声回弹", group: .keys, fixedPitch: false),
    YKeySoundBuiltIn(id: "cream", title: "奶油轴", blurb: "润过的轴，又低又圆的「哒」", group: .keys, fixedPitch: false),
    YKeySoundBuiltIn(id: "topre", title: "静电容", blurb: "闷闷软软的「噗噗」", group: .keys, fixedPitch: false),
    YKeySoundBuiltIn(id: "lamp", title: "透光", blurb: "三种按下和回弹的声音轮着响", group: .keys, fixedPitch: true),
    YKeySoundBuiltIn(id: "buckling", title: "屈簧", blurb: "响亮的「咔」后面带一声弹簧的「嗡」", group: .keys, fixedPitch: false),
    YKeySoundBuiltIn(id: "membrane", title: "薄膜", blurb: "办公室键盘软塌塌的「噗嗒」", group: .keys, fixedPitch: false),
    YKeySoundBuiltIn(id: "scissor", title: "剪刀脚", blurb: "笔记本键盘又短又轻的「嗒」", group: .keys, fixedPitch: false),
    YKeySoundBuiltIn(id: "ceramic", title: "陶瓷键帽", blurb: "瓷键帽清亮的「叩」，回车是瓷片轻碰", group: .keys, fixedPitch: false),
    YKeySoundBuiltIn(id: "calculator", title: "计算器", blurb: "小橡胶键的「嗒」，回车按「=」会「嘀」", group: .keys, fixedPitch: false),
    YKeySoundBuiltIn(id: "register", title: "收银机", blurb: "大按键「咔哐」，回车是铃响和钱箱弹出", group: .keys, fixedPitch: false),
    YKeySoundBuiltIn(id: "toggle", title: "拨动开关", blurb: "金属拨杆的「啪嗒」，回车拨上一排", group: .keys, fixedPitch: false),
    YKeySoundBuiltIn(id: "pen", title: "圆珠笔", blurb: "按动圆珠笔的「咔」「哒」两下", group: .keys, fixedPitch: false),
    YKeySoundBuiltIn(id: "dtmf", title: "按键电话", blurb: "拨号的双音「嘟」，回车接一声回铃", group: .keys, fixedPitch: true),
    YKeySoundBuiltIn(id: "shutter", title: "相机快门", blurb: "机械快门的「咔嚓」，回车带过片声", group: .keys, fixedPitch: false),
    YKeySoundBuiltIn(id: "guzheng", title: "古筝", blurb: "五声音阶的拨弦，回车是一下刮奏", group: .folk, fixedPitch: true),
    YKeySoundBuiltIn(id: "muyu", title: "木鱼", blurb: "空心木头的「笃笃」，回车是一声磬", group: .folk, fixedPitch: false),
    YKeySoundBuiltIn(id: "bianzhong", title: "编钟", blurb: "青铜编钟「当」的一声，一个钟里有两个音", group: .folk, fixedPitch: true),
    YKeySoundBuiltIn(id: "pipa", title: "琵琶", blurb: "钢丝弦亮亮地一拨，回车是一串轮指", group: .folk, fixedPitch: true),
    YKeySoundBuiltIn(id: "yangqin", title: "扬琴", blurb: "竹槌敲钢弦，几根弦一起亮晶晶地颤", group: .folk, fixedPitch: true),
    YKeySoundBuiltIn(id: "guqin", title: "古琴", blurb: "清清亮亮的泛音，空格是低沉的散音", group: .folk, fixedPitch: true),
    YKeySoundBuiltIn(id: "bangzi", title: "梆子", blurb: "两根硬木对敲，又高又脆的「梆」", group: .folk, fixedPitch: false),
    YKeySoundBuiltIn(id: "kuaiban", title: "快板", blurb: "竹板「嗒啦」一碰，回车打一串花点", group: .folk, fixedPitch: false),
    YKeySoundBuiltIn(id: "xiaoluo", title: "小锣", blurb: "京剧小锣「台」，敲下去音往上一翘", group: .folk, fixedPitch: false),
    YKeySoundBuiltIn(id: "pengling", title: "碰铃", blurb: "两只小铜铃一碰，又高又纯轻轻地颤", group: .folk, fixedPitch: true),
    YKeySoundBuiltIn(id: "dizi", title: "笛子", blurb: "竹笛的短吐音，带一层笛膜的沙沙", group: .folk, fixedPitch: true),
    YKeySoundBuiltIn(id: "xun", title: "埙", blurb: "陶埙又暗又圆的「呜」，带着气声", group: .folk, fixedPitch: true),
    YKeySoundBuiltIn(id: "musicbox", title: "八音盒", blurb: "亮晶晶的小簧片，打字像在放一段小曲", group: .world, fixedPitch: true),
    YKeySoundBuiltIn(id: "piano", title: "钢琴", blurb: "柔音踏板的音色，每个键一个琴键：字母是三排白键，数字 1–7 是简谱的 do re mi", group: .world, fixedPitch: true),
    YKeySoundBuiltIn(id: "epiano", title: "电钢琴", blurb: "温温的电钢琴音，回车是一个和弦", group: .world, fixedPitch: true),
    YKeySoundBuiltIn(id: "marimba", title: "马林巴", blurb: "木琴条配共鸣管，暖暖圆圆的「咚」", group: .world, fixedPitch: true),
    YKeySoundBuiltIn(id: "celesta", title: "钢片琴", blurb: "小槌敲钢片，比八音盒圆润温柔", group: .world, fixedPitch: true),
    YKeySoundBuiltIn(id: "kalimba", title: "卡林巴", blurb: "拇指拨钢片「叮」，带一点点嗡嗡", group: .world, fixedPitch: true),
    YKeySoundBuiltIn(id: "steelpan", title: "钢鼓", blurb: "加勒比钢鼓，软软的金属「哇」", group: .world, fixedPitch: true),
    YKeySoundBuiltIn(id: "harp", title: "竖琴", blurb: "指肚拨弦，柔柔的，回车是一下刮奏", group: .world, fixedPitch: true),
    YKeySoundBuiltIn(id: "ukulele", title: "尤克里里", blurb: "小琴箱尼龙弦，亮亮的，空格扫个和弦", group: .world, fixedPitch: true),
    YKeySoundBuiltIn(id: "vibraphone", title: "颤音琴", blurb: "铝条的长音一起一伏，回车是大七和弦", group: .world, fixedPitch: true),
    YKeySoundBuiltIn(id: "handpan", title: "手碟", blurb: "手指拍钢壳，又长又暖的「咚——」", group: .world, fixedPitch: true),
    YKeySoundBuiltIn(id: "panflute", title: "排箫", blurb: "吹竹管的气声，起头有个「噗」", group: .world, fixedPitch: true),
    YKeySoundBuiltIn(id: "handdrum", title: "手鼓", blurb: "手拍鼓面的「嘭嗒」，空格是低鼓，回车带一下铃鼓", group: .percussion, fixedPitch: false),
    YKeySoundBuiltIn(id: "drumkit", title: "电子鼓", blurb: "镲和边击，空格是底鼓，回车是拍手", group: .percussion, fixedPitch: false),
    YKeySoundBuiltIn(id: "shaker", title: "沙锤", blurb: "豆子在葫芦里「沙」地一甩，回车是沙沙沙", group: .percussion, fixedPitch: false),
    YKeySoundBuiltIn(id: "cowbell", title: "牛铃", blurb: "木棒敲铜铃的「当」，回车是「当-当」", group: .percussion, fixedPitch: false),
    YKeySoundBuiltIn(id: "triangle", title: "三角铁", blurb: "轻轻一敲的「叮」，空格让它整个响开", group: .percussion, fixedPitch: false),
    YKeySoundBuiltIn(id: "castanets", title: "响板", blurb: "两片硬木一合的「嗒」，回车是一串滚奏", group: .percussion, fixedPitch: false),
    YKeySoundBuiltIn(id: "snap", title: "响指", blurb: "干脆的一声「啪」，回车再搓一下手指", group: .percussion, fixedPitch: false),
    YKeySoundBuiltIn(id: "tapdance", title: "踢踏舞", blurb: "铁片鞋尖点地板的「嗒」，空格是脚跟一跺", group: .percussion, fixedPitch: false),
    YKeySoundBuiltIn(id: "clap", title: "拍手", blurb: "屋子里真人拍手的「啪」，空格是一群人", group: .percussion, fixedPitch: false),
    YKeySoundBuiltIn(id: "tabla", title: "塔布拉", blurb: "印度小鼓的「叮」，空格是大鼓往上滑", group: .percussion, fixedPitch: true),
    YKeySoundBuiltIn(id: "drop", title: "水滴", blurb: "落进水里的「叮咚」", group: .nature, fixedPitch: false),
    YKeySoundBuiltIn(id: "bubble", title: "气泡", blurb: "圆圆的一声「啵」，回车是一串泡泡", group: .nature, fixedPitch: false),
    YKeySoundBuiltIn(id: "rainleaf", title: "雨打芭蕉", blurb: "大雨点打在宽叶子上的「啪嗒」，回车是一阵雨", group: .nature, fixedPitch: false),
    YKeySoundBuiltIn(id: "ice", title: "冰块", blurb: "杯子里冰块碰冰块的「咔啦」，回车是摇一摇杯子", group: .nature, fixedPitch: false),
    YKeySoundBuiltIn(id: "snow", title: "踩雪", blurb: "新雪被踩实的「咯吱」，回车是走两步", group: .nature, fixedPitch: false),
    YKeySoundBuiltIn(id: "leaves", title: "落叶", blurb: "踩碎干叶子的「咔嚓」，回车是一脚踩进叶子堆", group: .nature, fixedPitch: false),
    YKeySoundBuiltIn(id: "campfire", title: "篝火", blurb: "木柴在火里「噼啪」爆开，回车是噼里啪啦一串", group: .nature, fixedPitch: false),
    YKeySoundBuiltIn(id: "bamboo", title: "竹筒", blurb: "敲空竹筒的「空空」，回车是三根依次敲", group: .nature, fixedPitch: false),
    YKeySoundBuiltIn(id: "pebble", title: "石子", blurb: "两颗鹅卵石碰一下的「咔」，回车是撒一把石子", group: .nature, fixedPitch: false),
    YKeySoundBuiltIn(id: "icecrack", title: "冰裂", blurb: "冰封的湖面传来「啾」的一声，像激光又像回声", group: .nature, fixedPitch: false),
    YKeySoundBuiltIn(id: "tinroof", title: "雨打铁皮", blurb: "雨点打在铁皮屋顶上的「嗒嗡」，回车是一阵雨", group: .nature, fixedPitch: false),
    YKeySoundBuiltIn(id: "cat", title: "小猫", blurb: "真小猫的「喵」，回车是一声长长的「喵呜——」", group: .animal, fixedPitch: false),
    YKeySoundBuiltIn(id: "fakecat", title: "人装猫", blurb: "人捏着嗓子学猫叫的「咪」，回车是一声长的「喵——」", group: .animal, fixedPitch: false),
    YKeySoundBuiltIn(id: "bird", title: "小鸟", blurb: "枝头小鸟的「啾啾」，回车是一句鸟鸣", group: .animal, fixedPitch: false),
    YKeySoundBuiltIn(id: "cricket", title: "蟋蟀", blurb: "草丛里的「唧唧」，回车是叫两串", group: .animal, fixedPitch: false),
    YKeySoundBuiltIn(id: "frog", title: "赛博蛤蟆", blurb: "电子味的蛤蟆「咕」「呱」，回车是「呱呱」", group: .animal, fixedPitch: false),
    YKeySoundBuiltIn(id: "woodpecker", title: "啄木鸟", blurb: "啄木鸟敲树干「笃笃笃」，回车是一长串", group: .animal, fixedPitch: false),
    YKeySoundBuiltIn(id: "duck", title: "小黄鸭", blurb: "捏一下橡皮小黄鸭的「吱」，回车是「吱吱」", group: .animal, fixedPitch: false),
    YKeySoundBuiltIn(id: "dolphin", title: "海豚", blurb: "海豚的「嘀嗒」声纳，空格是一声往上弯的哨", group: .animal, fixedPitch: false),
    YKeySoundBuiltIn(id: "dove", title: "人装鸽子", blurb: "人鼓着嘴学鸽子的「咕咕」，回车是「咕咕——咕」", group: .animal, fixedPitch: false),
    YKeySoundBuiltIn(id: "cuckoo", title: "布谷鸟", blurb: "林子里柔柔的「布谷」，回车叫两声", group: .animal, fixedPitch: true),
    YKeySoundBuiltIn(id: "owl", title: "猫头鹰", blurb: "夜里猫头鹰低低的「呼——」，圆圆软软", group: .animal, fixedPitch: false),
    YKeySoundBuiltIn(id: "glass", title: "玻璃", blurb: "指甲敲玻璃杯的「叮」，回车是碰杯", group: .life, fixedPitch: false),
    YKeySoundBuiltIn(id: "paper", title: "纸笔", blurb: "铅笔划纸的「沙沙」，删除是橡皮，回车是翻页", group: .life, fixedPitch: false),
    YKeySoundBuiltIn(id: "bowl", title: "筷子敲碗", blurb: "筷子敲碗的「叮叮」，回车在碗沿上一滚", group: .life, fixedPitch: true),
    YKeySoundBuiltIn(id: "coin", title: "硬币", blurb: "硬币落桌的「叮」，回车是硬币越转越快", group: .life, fixedPitch: false),
    YKeySoundBuiltIn(id: "keyring", title: "钥匙串", blurb: "一串钥匙晃出的「叮铃」，回车插锁一拧", group: .life, fixedPitch: false),
    YKeySoundBuiltIn(id: "bubblewrap", title: "泡泡纸", blurb: "捏破泡泡纸的「啪」，回车是一排连着啪", group: .life, fixedPitch: false),
    YKeySoundBuiltIn(id: "popcandy", title: "跳跳糖", blurb: "亮亮的小「啾」噼噼啪啪，回车是「咔——嘶」一大把", group: .life, fixedPitch: false),
    YKeySoundBuiltIn(id: "zipper", title: "拉链", blurb: "拉链一拉的「嗞」，回车一口气拉到头", group: .life, fixedPitch: false),
    YKeySoundBuiltIn(id: "bikebell", title: "自行车铃", blurb: "拇指一拨的「叮」，回车是「叮铃铃」", group: .life, fixedPitch: false),
    YKeySoundBuiltIn(id: "stapler", title: "订书机", blurb: "订书机的「咔嚓」，删除是拔钉器", group: .life, fixedPitch: false),
    YKeySoundBuiltIn(id: "latch", title: "门锁", blurb: "锁舌弹进锁扣的「咔哒」，空格是关门", group: .life, fixedPitch: false),
    YKeySoundBuiltIn(id: "gavel", title: "惊堂木", blurb: "说书人拍案的「啪」！回车带茶馆回声", group: .china, fixedPitch: false),
    YKeySoundBuiltIn(id: "fan", title: "折扇", blurb: "轻扇的「呼」，回车「唰」地打开再合上", group: .china, fixedPitch: false),
    YKeySoundBuiltIn(id: "seal", title: "印章", blurb: "石章按在宣纸上的闷「嗒」，回车摇一摇", group: .china, fixedPitch: false),
    YKeySoundBuiltIn(id: "abacus", title: "算盘", blurb: "拨算珠的「嗒」，回车是哗啦一下清盘", group: .china, fixedPitch: false),
    YKeySoundBuiltIn(id: "eavebell", title: "檐铃", blurb: "屋檐下铜铃的「叮」，回车是一阵风", group: .china, fixedPitch: true),
    YKeySoundBuiltIn(id: "gaiwan", title: "茶杯盖", blurb: "瓷盖碰杯沿的「叮」，回车是刮茶沫", group: .china, fixedPitch: false),
    YKeySoundBuiltIn(id: "firecracker", title: "鞭炮", blurb: "小鞭炮的「啪」，回车是一串噼里啪啦", group: .china, fixedPitch: false),
    YKeySoundBuiltIn(id: "rattledrum", title: "拨浪鼓", blurb: "拨浪鼓一转「咚咚」，回车是摇几下", group: .china, fixedPitch: false),
    YKeySoundBuiltIn(id: "brush", title: "毛笔", blurb: "毛笔擦过宣纸的「沙」，回车是一捺", group: .china, fixedPitch: false),
    YKeySoundBuiltIn(id: "bambooblind", title: "竹帘", blurb: "细竹条碰出的「哗啦」，回车是帘子落下", group: .china, fixedPitch: false),
    YKeySoundBuiltIn(id: "typewriter", title: "打字机", blurb: "铅字敲纸的「啪」，回车是换行的铃和滑架", group: .retro, fixedPitch: false),
    YKeySoundBuiltIn(id: "telegraph", title: "电报", blurb: "「滴滴答滴」的电码声，空格只有电键的咔嗒", group: .retro, fixedPitch: true),
    YKeySoundBuiltIn(id: "clock", title: "钟表", blurb: "一下「嘀」一下「嗒」，回车敲一声钟", group: .retro, fixedPitch: false),
    YKeySoundBuiltIn(id: "arcade", title: "游戏机", blurb: "老游戏机的方波「嘀嘟」", group: .retro, fixedPitch: true),
    YKeySoundBuiltIn(id: "handheld", title: "掌机", blurb: "压电蜂鸣片又细又尖的「嘀」", group: .retro, fixedPitch: false),
    YKeySoundBuiltIn(id: "watch", title: "电子表", blurb: "小按钮的「咔」，回车是整点报时「嘀嘀」", group: .retro, fixedPitch: false),
    YKeySoundBuiltIn(id: "cassette", title: "磁带机", blurb: "大按键压到底的「咔嗵」，回车是弹仓门", group: .retro, fixedPitch: false),
    YKeySoundBuiltIn(id: "radio", title: "收音机", blurb: "调台的「嗒」带一丝「沙沙」和啸叫", group: .retro, fixedPitch: false),
    YKeySoundBuiltIn(id: "sonar", title: "声纳", blurb: "水下的「叮——」，后面拖着回声", group: .retro, fixedPitch: false),
    YKeySoundBuiltIn(id: "robot", title: "机器人", blurb: "小机器人嘀嘀咕咕的「哔啵」", group: .retro, fixedPitch: false),
    YKeySoundBuiltIn(id: "synth", title: "合成器", blurb: "模拟合成器厚厚的「啵呜」", group: .retro, fixedPitch: true),
    YKeySoundBuiltIn(id: "vinyl", title: "黑胶", blurb: "唱片上的小爆豆「噼」，回车是搓碟", group: .retro, fixedPitch: false),
    YKeySoundBuiltIn(id: "crt", title: "老电视", blurb: "换台旋钮沉沉的「咔哒」，回车是关机", group: .retro, fixedPitch: false),
    YKeySoundBuiltIn(id: "mahjong", title: "麻将", blurb: "牌拍在桌上的「啪嗒」，回车是胡牌那一拍", group: .play, fixedPitch: false),
    YKeySoundBuiltIn(id: "pingpong", title: "乒乓球", blurb: "小球打在球台上的「乒」，回车是一个来回", group: .play, fixedPitch: false),
    YKeySoundBuiltIn(id: "billiards", title: "台球", blurb: "硬球相碰清脆的「嗒」，回车是开球", group: .play, fixedPitch: false),
    YKeySoundBuiltIn(id: "weiqi", title: "围棋", blurb: "石子落在木棋盘上清亮的「啪」", group: .play, fixedPitch: false),
    YKeySoundBuiltIn(id: "dice", title: "骰子", blurb: "骰子落桌的「嗒啦」，回车是摇一碗", group: .play, fixedPitch: false),
    YKeySoundBuiltIn(id: "marbles", title: "弹珠", blurb: "玻璃弹珠一碰的「叮」，回车撒一把", group: .play, fixedPitch: false),
    YKeySoundBuiltIn(id: "cards", title: "扑克", blurb: "弹一张牌的「啪」，回车是洗牌", group: .play, fixedPitch: false),
    YKeySoundBuiltIn(id: "basketball", title: "篮球", blurb: "运球的「咚」，回车是空心进网「唰」", group: .play, fixedPitch: false),
    YKeySoundBuiltIn(id: "blocks", title: "积木", blurb: "木头积木碰在一起的「嗒」，回车是一座塔倒下来", group: .play, fixedPitch: false),
    YKeySoundBuiltIn(id: "scifi", title: "科幻", blurb: "飞船面板的「咻」", group: .fantasy, fixedPitch: false),
    YKeySoundBuiltIn(id: "spring", title: "弹簧", blurb: "Q 弹的一声「嘣」", group: .fantasy, fixedPitch: false),
    YKeySoundBuiltIn(id: "magic", title: "魔法", blurb: "魔法棒一挥撒出的「叮铃铃」，回车是一大把", group: .fantasy, fixedPitch: true),
    YKeySoundBuiltIn(id: "crystal", title: "水晶", blurb: "敲水晶的「叮——」，余音慢慢地拍", group: .fantasy, fixedPitch: true),
    YKeySoundBuiltIn(id: "twinkle", title: "星星", blurb: "远处的星星眨眼，很高很轻的一闪", group: .fantasy, fixedPitch: true),
    YKeySoundBuiltIn(id: "singingbowl", title: "颂钵", blurb: "铜钵轻轻一敲，余音「哇哇」地起伏", group: .fantasy, fixedPitch: true),
    YKeySoundBuiltIn(id: "heartbeat", title: "心跳", blurb: "隔着胸口听的「咚-咚」", group: .fantasy, fixedPitch: false),
    YKeySoundBuiltIn(id: "jelly", title: "果冻", blurb: "Q 弹的「啵嘤」，音高晃几下才停", group: .fantasy, fixedPitch: false),
    YKeySoundBuiltIn(id: "bamboochime", title: "竹风铃", blurb: "几根竹管被风吹得「空空」地碰", group: .fantasy, fixedPitch: false),
    YKeySoundBuiltIn(id: "dream", title: "梦境", blurb: "软软的拨弦，后面跟着远远的回声", group: .fantasy, fixedPitch: true),
  ]

  static let byID: [String: YKeySoundBuiltIn] = Dictionary(uniqueKeysWithValues: all.map { ($0.id, $0) })

  static func items(in group: YKeySoundGroup) -> [YKeySoundBuiltIn] {
    all.filter { $0.group == group }
  }

  static func isSystemPack(_ packID: String) -> Bool {
    packID == systemPackID
  }

  static func isYPack(_ packID: String) -> Bool {
    packID.hasPrefix(packPrefix)
  }

  static func builtIn(forPackID packID: String) -> YKeySoundBuiltIn? {
    guard packID.hasPrefix(packPrefix) else { return nil }
    let rawID = String(packID.dropFirst(packPrefix.count))
    return byID[rawID]
  }

  /// 返回在设置项、选择器中展示的音效中文名称。
  static func displayName(forPackID packID: String, pluginPacks: [KeySoundPackPolicy.Pack] = []) -> String {
    if isSystemPack(packID) { return "系统按键音" }
    if let builtIn = builtIn(forPackID: packID) { return builtIn.title }
    if let plugin = pluginPacks.first(where: { $0.id == packID }) { return plugin.name }
    return packID
  }

  /// 根据内置条目与钢琴子选项返回对应的 `.bin` 文件名。
  static func binaryFileName(
    for builtIn: YKeySoundBuiltIn,
    pianoSource: YKeySoundPianoSource = .recorded,
    pianoTone: YKeySoundPianoTone = .mellow
  ) -> String {
    guard builtIn.isPiano else { return "\(builtIn.id).bin" }
    switch (pianoSource, pianoTone) {
    case (.recorded, .mellow): return "piano-recorded-mellow.bin"
    case (.recorded, .normal): return "piano-recorded.bin"
    case (.synthesized, .mellow): return "piano-mellow.bin"
    case (.synthesized, .normal): return "piano.bin"
    }
  }

  /// 定位随包内置的 `KeySounds/` 目录：键盘扩展与测试宿主直接读取自身资源目录；主 App 从内嵌 `.appex` 读取同一份。
  static func bundledDirectory(in bundle: Bundle = .main) -> URL? {
    let fm = FileManager.default
    let own = bundle.resourceURL?.appendingPathComponent(directoryName, isDirectory: true)
    let plugins = bundle.builtInPlugInsURL.flatMap {
      try? fm.contentsOfDirectory(at: $0, includingPropertiesForKeys: nil)
    }?.filter { $0.pathExtension == "appex" }
      .map { $0.appendingPathComponent(directoryName, isDirectory: true) } ?? []
    return ([own].compactMap { $0 } + plugins).first {
      fm.isReadableFile(atPath: $0.appendingPathComponent("blue.bin").path)
    }
  }
}
