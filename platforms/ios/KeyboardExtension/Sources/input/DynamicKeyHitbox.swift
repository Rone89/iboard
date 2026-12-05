import CoreGraphics
import Foundation

/// 语言模型驱动的 26 键隐形动态热区预测器（对标 Gboard `GKBDynamicKeySizeHelper`）。
///
/// 视觉键帽保持纹丝不动，仅根据当前未闭合拼写上下文计算 26 个字母键（`a..z`）的下一键续接概率，
/// 供 `DynamicKeyHitboxResolver` 在按键外缘 22% 与键缝区域做温和的判定偏移，从源头减少快打误触。
enum DynamicKeyHitboxPredictor {
  /// 标准普通话全拼全部合法音节集合（含 `v` 代替 `ü` 的 `lv`/`nv`/`lve`/`nve`）。
  private static let quanpinSyllables: Set<String> = [
    "a", "ai", "an", "ang", "ao",
    "ba", "bai", "ban", "bang", "bao", "bei", "ben", "beng", "bi", "bian", "biao", "bie", "bin", "bing", "bo", "bu",
    "ca", "cai", "can", "cang", "cao", "ce", "cen", "ceng", "cha", "chai", "chan", "chang", "chao", "che", "chen", "cheng", "chi", "chong", "chou", "chu", "chua", "chuai", "chuan", "chuang", "chui", "chun", "chuo", "ci", "cong", "cou", "cu", "cuan", "cui", "cun", "cuo",
    "da", "dai", "dan", "dang", "dao", "de", "dei", "den", "deng", "di", "dia", "dian", "diao", "die", "ding", "diu", "dong", "dou", "du", "duan", "dui", "dun", "duo",
    "e", "ei", "en", "eng", "er",
    "fa", "fan", "fang", "fei", "fen", "feng", "fiao", "fo", "fou", "fu",
    "ga", "gai", "gan", "gang", "gao", "ge", "gei", "gen", "geng", "gong", "gou", "gu", "gua", "guai", "guan", "guang", "gui", "gun", "guo",
    "ha", "hai", "han", "hang", "hao", "he", "hei", "hen", "heng", "hm", "hng", "hong", "hou", "hu", "hua", "huai", "huan", "huang", "hui", "hun", "huo",
    "ji", "jia", "jian", "jiang", "jiao", "jie", "jin", "jing", "jiong", "jiu", "ju", "juan", "jue", "jun",
    "ka", "kai", "kan", "kang", "kao", "ke", "kei", "ken", "keng", "kong", "kou", "ku", "kua", "kuai", "kuan", "kuang", "kui", "kun", "kuo",
    "la", "lai", "lan", "lang", "lao", "le", "lei", "leng", "li", "lia", "lian", "liang", "liao", "lie", "lin", "ling", "liu", "lo", "long", "lou", "lu", "luan", "lue", "lun", "luo", "lv", "lve",
    "m", "ma", "mai", "man", "mang", "mao", "me", "mei", "men", "meng", "mi", "mian", "miao", "mie", "min", "ming", "miu", "mo", "mou", "mu",
    "n", "na", "nai", "nan", "nang", "nao", "ne", "nei", "nen", "neng", "ng", "ni", "nian", "niang", "niao", "nie", "nin", "ning", "niu", "nong", "nou", "nu", "nuan", "nue", "nun", "nuo", "nv", "nve",
    "o", "ou",
    "pa", "pai", "pan", "pang", "pao", "pei", "pen", "peng", "pi", "pian", "piao", "pie", "pin", "ping", "po", "pou", "pu",
    "qi", "qia", "qian", "qiang", "qiao", "qie", "qin", "qing", "qiong", "qiu", "qu", "quan", "que", "qun",
    "ran", "rang", "rao", "re", "ren", "reng", "ri", "rong", "rou", "ru", "rua", "ruan", "rui", "run", "ruo",
    "sa", "sai", "san", "sang", "sao", "se", "sen", "seng", "sha", "shai", "shan", "shang", "shao", "she", "shei", "shen", "sheng", "shi", "shou", "shu", "shua", "shuai", "shuan", "shuang", "shui", "shun", "shuo", "si", "song", "sou", "su", "suan", "sui", "sun", "suo",
    "ta", "tai", "tan", "tang", "tao", "te", "tei", "teng", "ti", "tian", "tiao", "tie", "ting", "tong", "tou", "tu", "tuan", "tui", "tun", "tuo",
    "wa", "wai", "wan", "wang", "wei", "wen", "weng", "wo", "wu",
    "xi", "xia", "xian", "xiang", "xiao", "xie", "xin", "xing", "xiong", "xiu", "xu", "xuan", "xue", "xun",
    "ya", "yan", "yang", "yao", "ye", "yi", "yin", "ying", "yo", "yong", "you", "yu", "yuan", "yue", "yun",
    "za", "zai", "zan", "zang", "zao", "ze", "zei", "zen", "zeng", "zha", "zhai", "zhan", "zhang", "zhao", "zhe", "zhei", "zhen", "zheng", "zhi", "zhong", "zhou", "zhu", "zhua", "zhuai", "zhuan", "zhuang", "zhui", "zhun", "zhuo", "zi", "zong", "zou", "zu", "zuan", "zui", "zun", "zuo",
  ]

  /// 预编译全拼前缀到「下一合法字母掩码」的 O(1) 查表，启动一次生成（约 400 项）。
  private static let quanpinNextMaskByPrefix: [String: UInt32] = {
    var table: [String: UInt32] = [:]
    table.reserveCapacity(512)
    for syl in quanpinSyllables {
      let bytes = Array(syl.utf8)
      for len in 0..<bytes.count {
        let prefix = len == 0 ? "" : String(bytes: bytes[0..<len], encoding: .ascii)!
        let nextIdx = Int(bytes[len] - 97)
        if (0..<26).contains(nextIdx) {
          table[prefix, default: 0] |= (UInt32(1) << nextIdx)
        }
      }
    }
    return table
  }()

  /// 汉语高频声母/零声母起音权重（用于完整音节末尾，允许流畅起下一字）。
  private static let quanpinInitialPrior: [Float] = [
    // a     b     c     d     e     f     g     h     i     j     k     l     m
    0.18, 0.34, 0.28, 0.45, 0.14, 0.26, 0.36, 0.38, 0.00, 0.42, 0.28, 0.38, 0.34,
    // n     o     p     q     r     s     t     u     v     w     x     y     z
    0.34, 0.10, 0.22, 0.30, 0.22, 0.42, 0.34, 0.00, 0.00, 0.38, 0.36, 0.44, 0.40,
  ]

  /// 英文 26×26 字母 Bigram 频度表（`a..z` 紧随前一字母的高频续接集合，按相对显著度分级）。
  private static let englishNextByPrev: [[(Int, Float)]] = {
    let raw: [String] = [
      /* a */ "ntsrldmcvpgbyki",
      /* b */ "eoyulair",
      /* c */ "oehatiurlk",
      /* d */ "eioauyrs",
      /* e */ "rnstdlacmpyvwxg",
      /* f */ "orieautlf",
      /* g */ "eohrainusl",
      /* h */ "eaiouyt",
      /* i */ "ntscnoldmrgvfe",
      /* j */ "uoeai",
      /* k */ "einosayl",
      /* l */ "eioayludt",
      /* m */ "eaiopbuy",
      /* n */ "tdgeocsikay",
      /* o */ "nrutwlmfspvcgd",
      /* p */ "eolarpiuth",
      /* q */ "u",
      /* r */ "eoaiytdsnmcg",
      /* s */ "tehoiaupcmklw",
      /* t */ "heioarusywl",
      /* u */ "rnsltpgdcmbe",
      /* v */ "eioay",
      /* w */ "haieonrs",
      /* x */ "ptciea",
      /* y */ "oiesabtml",
      /* z */ "eoaiy",
    ]
    return raw.map { letters in
      let chars = Array(letters.utf8)
      return chars.enumerated().map { idx, byte in
        let weight = max(0.22, 1.0 - Float(idx) * 0.075)
        return (Int(byte - 97), weight)
      }
    }
  }()

  /// 英文高频双字母前缀的强三元续接加成（如 `th`→`e/i/a/o/r`、`in`→`g/t/d/e/s`、`qu`→`e/i/a/o`）。
  private static let englishTrigramBoosts: [String: String] = [
    "th": "eiaor",
    "in": "gtdes",
    "er": "esiat",
    "on": "elstg",
    "an": "dtycs",
    "re": "asdtcn",
    "en": "tdcsr",
    "at": "eiost",
    "st": "aeioru",
    "ch": "eaiot",
    "sh": "eoaiu",
    "wh": "aeioy",
    "qu": "eiao",
    "pr": "oeia",
    "tr": "aeio",
    "gh": "t",
    "co": "mnurld",
    "de": "srncvl",
    "un": "dterc",
    "al": "lsyto",
    "ou": "rntsg",
    "ea": "rtlsn",
    "it": "syieh",
    "is": "htse",
    "be": "eranc",
    "wi": "tlns",
    "fo": "ru",
    "yo": "u",
    "ha": "vtsdn",
    "wa": "syrt",
  ]

  /// 计算中文全拼当前未闭合拼音串后的 26 字母键续接权重（范围 `0...1`）。
  /// 输入为空时返回 `nil`（首键不做偏向，保持均匀点击）。
  static func quanpinWeights(for rawPrefix: String) -> [Float]? {
    let cleaned = rawPrefix.lowercased().filter { $0 >= "a" && $0 <= "z" }
    guard !cleaned.isEmpty else { return nil }
    let chars = Array(cleaned)
    let tailMax = min(chars.count, 6)
    var weights = [Float](repeating: 0, count: 26)
    var foundContinuation = false
    var canStartNewSyllable = false

    // 枚举末尾 1..=6 字母作为当前未闭合音节前缀，精确匹配合法延伸字母。
    for len in stride(from: tailMax, through: 1, by: -1) {
      let suffix = String(chars[(chars.count - len)...])
      let isCompleteSyllable = quanpinSyllables.contains(suffix)
      if let mask = quanpinNextMaskByPrefix[suffix], mask != 0 {
        foundContinuation = true
        // 越长的合法未闭合前缀（如 `zh`/`shua`/`xiang`）约束越强，延伸权重越高。
        let boost: Float = len >= 2 ? 1.0 : 0.85
        for i in 0..<26 where (mask & (UInt32(1) << i)) != 0 {
          weights[i] = max(weights[i], boost)
        }
      }
      if isCompleteSyllable {
        canStartNewSyllable = true
      }
    }

    // 若末尾已构成完整音节（或像 `z/c/s/b/p/...` 可作简拼），温和开放合法声母起音，绝不阻断下一字输入。
    if canStartNewSyllable || !foundContinuation {
      let scale: Float = foundContinuation ? 0.65 : 1.0
      for i in 0..<26 {
        weights[i] = max(weights[i], quanpinInitialPrior[i] * scale)
      }
    }
    return weights
  }

  /// 计算双拼当前未闭合按键后的 26 字母键续接权重。
  static func shuangpinWeights(for rawPrefix: String) -> [Float]? {
    let cleaned = rawPrefix.lowercased().filter { $0 >= "a" && $0 <= "z" }
    guard !cleaned.isEmpty else { return nil }
    // 奇数位刚按完声母，下一键几乎必为高频韵母键；偶数位重回声母起音，保持温和先验。
    if cleaned.count % 2 == 1 {
      var weights = [Float](repeating: 0.25, count: 26)
      // 高频韵母键（含主流小鹤/自然码/微软常用韵母落位 a/e/i/o/u/n/g/d/f/h/j/k/l/m/p/q/r/s/t/w/x/y/z）
      for ch in "aeioudhjklnfmrswxyz".utf8 {
        weights[Int(ch - 97)] = 0.75
      }
      return weights
    }
    return quanpinInitialPrior
  }

  /// 计算英文模式当前光标前未完单词的 26 字母键续接权重（范围 `0...1`）。
  static func englishWeights(for wordBeforeCursor: String) -> [Float]? {
    let cleaned = wordBeforeCursor.lowercased().filter { $0 >= "a" && $0 <= "z" }
    guard let lastScalar = cleaned.unicodeScalars.last,
          lastScalar.value >= 97, lastScalar.value <= 122 else { return nil }
    var weights = [Float](repeating: 0, count: 26)
    let prevIndex = Int(lastScalar.value - 97)
    for (idx, w) in englishNextByPrev[prevIndex] {
      weights[idx] = max(weights[idx], w * 0.85)
    }
    if cleaned.count >= 2 {
      let pair = String(cleaned.suffix(2))
      if let boosted = englishTrigramBoosts[pair] {
        for (rank, byte) in boosted.utf8.enumerated() {
          let idx = Int(byte - 97)
          let triWeight = max(0.55, 1.0 - Float(rank) * 0.08)
          weights[idx] = max(weights[idx], triWeight)
        }
      }
    }
    return weights
  }
}

/// 26 键边缘动态热区裁决器（纯函数，无 UIKit 副作用，便于离线与模拟器单测）。
enum DynamicKeyHitboxResolver {
  /// 按键中心保护核比例（宽/高各 ±56% 内部绝不改判，保证刻意按任意键 100% 可达）。
  static let protectedCoreHalfRatio: CGFloat = 0.28
  /// 相邻键 Voronoi 分割线最大平移比例（按单键宽度计 `0.16w`；扣除半键缝约 `0.08w` 后至多侵入邻键外缘 `~3pt`，对应距离差减免 `2× = 0.32w`）。
  static let maxBoundaryShiftRatio: CGFloat = 0.16
  /// 邻键相对直接命中键的最低概率净优势，不足该阈值一律保持直接命中键。
  static let minimumWeightAdvantage: Float = 0.30

  /// 在直接命中键的外缘 22% 边缘带内，结合语言模型续接权重判断是否应修正为更可能的相邻键。
  static func resolveDirectHit(
    point: CGPoint,
    directIndex: Int,
    frames: [CGRect],
    weights: [Float],
    virtualOffsets: [CGVector]? = nil,
    pairPenalties: ((_ originalIndex: Int, _ candidateIndex: Int) -> Float)? = nil
  ) -> (index: Int, remapped: Bool) {
    guard frames.indices.contains(directIndex),
          weights.count == frames.count else {
      return (directIndex, false)
    }
    let rawDirect = frames[directIndex]
    guard !rawDirect.isEmpty, rawDirect.width > 1, rawDirect.height > 1 else {
      return (directIndex, false)
    }
    let directOffset = (virtualOffsets?.indices.contains(directIndex) == true) ? virtualOffsets![directIndex] : .zero
    let directFrame = rawDirect.offsetBy(dx: directOffset.dx, dy: directOffset.dy)

    // 核心区保护：落点位于键帽中心 56%（半宽/半高 ±28%）内绝不触发动态改判。
    let relX = abs(point.x - directFrame.midX) / directFrame.width
    let relY = abs(point.y - directFrame.midY) / directFrame.height
    if relX <= protectedCoreHalfRatio && relY <= protectedCoreHalfRatio {
      return (directIndex, false)
    }

    let directWeight = weights[directIndex]
    let directDist = hypot(point.x - directFrame.midX, point.y - directFrame.midY)
    let keyW = directFrame.width
    let maxNeighborCenterDist = max(directFrame.width, directFrame.height) * 1.45
    let maxTouchReach = keyW * 0.82

    var bestIndex = directIndex
    var bestScore = directDist
    for i in frames.indices where i != directIndex {
      let raw = frames[i]
      guard !raw.isEmpty else { continue }
      let advantage = weights[i] - directWeight
      guard advantage >= minimumWeightAdvantage else { continue }
      let off = (virtualOffsets?.indices.contains(i) == true) ? virtualOffsets![i] : .zero
      let candFrame = raw.offsetBy(dx: off.dx, dy: off.dy)
      let centerGap = hypot(candFrame.midX - directFrame.midX, candFrame.midY - directFrame.midY)
      guard centerGap <= maxNeighborCenterDist else { continue }
      let candDist = hypot(point.x - candFrame.midX, point.y - candFrame.midY)
      guard candDist <= maxTouchReach else { continue }

      let dampen = max(0, min(1, pairPenalties?(directIndex, i) ?? 0))
      // Voronoi 边界向邻键移动 Δx 时，两点中心距差变化为 2·Δx，因此最大距离差减免为 `2 * maxBoundaryShiftRatio * keyW`。
      let maxDeltaBonus = 2.0 * maxBoundaryShiftRatio * keyW
      let expansion = min(maxDeltaBonus, CGFloat(advantage) * 0.34 * keyW) * CGFloat(1 - dampen)
      let score = candDist - expansion
      if score + 0.02 * keyW < bestScore {
        bestScore = score
        bestIndex = i
      }
    }
    return (bestIndex, bestIndex != directIndex)
  }
}

/// 动态热区误改撤回跟踪器（对标 Gboard `DynamicKeySizeRevertEvent:`）：
/// 当用户对某次边缘动态改判立即按 ⌫ 并重按原键时，自动衰减该键对在本会话的改判力度。
struct DynamicHitboxRevertTracker: Equatable {
  struct PendingRemap: Equatable {
    let originalKey: Int
    let remappedKey: Int
    let timestamp: TimeInterval
  }

  /// 判定「紧接着按 ⌫ 是在撤回刚发生的边缘改判」的最大时间窗（秒）。
  static let backspaceWindow: TimeInterval = 1.4
  /// 按 ⌫ 后用户重按原键确认误改的最大时间窗（秒）。
  static let retypeWindow: TimeInterval = 1.2

  private var lastRemap: PendingRemap?
  private var awaitingRetype: PendingRemap?
  /// `(originalKey << 8) | remappedKey` → 衰减系数 `[0, 1]`（每次确认误改 +0.5，两次即彻底静音该键对）。
  private var penalties: [Int: Float] = [:]

  mutating func recordRemap(original: Int, remapped: Int, now: TimeInterval) {
    lastRemap = PendingRemap(originalKey: original, remappedKey: remapped, timestamp: now)
    awaitingRetype = nil
  }

  mutating func noteBackspace(now: TimeInterval) {
    if let remap = lastRemap, now - remap.timestamp >= 0, now - remap.timestamp <= Self.backspaceWindow {
      awaitingRetype = PendingRemap(originalKey: remap.originalKey, remappedKey: remap.remappedKey, timestamp: now)
    } else {
      awaitingRetype = nil
    }
    lastRemap = nil
  }

  mutating func noteTypedKey(_ keyIndex: Int, now: TimeInterval) {
    defer { awaitingRetype = nil }
    guard let pending = awaitingRetype,
          now - pending.timestamp >= 0,
          now - pending.timestamp <= Self.retypeWindow,
          keyIndex == pending.originalKey else { return }
    let pair = (pending.originalKey << 8) | pending.remappedKey
    penalties[pair] = min(1.0, (penalties[pair] ?? 0) + 0.5)
  }

  func penalty(original: Int, remapped: Int) -> Float {
    penalties[(original << 8) | remapped] ?? 0
  }

  mutating func clearPending() {
    lastRemap = nil
    awaitingRetype = nil
  }
}
