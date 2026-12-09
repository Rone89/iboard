import CoreGraphics
import Foundation

/// 语言模型驱动的 26 键与九键隐形动态热区预测器（对标 Gboard `GKBDynamicKeySizeHelper`）。
///
/// 视觉键帽保持纹丝不动，仅根据当前未闭合拼写上下文计算 26 个字母键（`a..z`）或九键 `2..9` 数字键的下一键续接概率，
/// 供 `DynamicKeyHitboxResolver` 在按键外缘与键缝区域做温和的判定偏移，从源头减少快打误触。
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

  /// 九键 `2..9`（下标 `0..<8`）各自包含的 26 槽字母下标。
  private static let nineKeyDigitLetters: [[Int]] = [
    [0, 1, 2],       // 2: a b c
    [3, 4, 5],       // 3: d e f
    [6, 7, 8],       // 4: g h i
    [9, 10, 11],     // 5: j k l
    [12, 13, 14],    // 6: m n o
    [15, 16, 17, 18],// 7: p q r s
    [19, 20, 21],    // 8: t u v
    [22, 23, 24, 25],// 9: w x y z
  ]

  /// 字母 `a..z`（下标 `0..<26`）折叠到九键数字字符 ASCII 字节 `'2'...'9'`。
  private static let letterToNineKeyDigitByte: [UInt8] = [
    50, 50, 50, 51, 51, 51, 52, 52, 52, 53, 53, 53, 54, 54, 54,
    55, 55, 55, 55, 56, 56, 56, 57, 57, 57, 57,
  ]

  /// 预编译九键全拼合法音节数字串集合与前缀下一键掩码（bit `0..<8` 对应数字键 `2...9`）。
  private static let nineKeyTables: (syllables: Set<String>, nextMaskByPrefix: [String: UInt8]) = {
    var syllables: Set<String> = []
    syllables.reserveCapacity(quanpinSyllables.count)
    var table: [String: UInt8] = [:]
    table.reserveCapacity(512)
    for syl in quanpinSyllables {
      var digits: [UInt8] = []
      digits.reserveCapacity(syl.utf8.count)
      for byte in syl.utf8 {
        let idx = Int(byte) - 97
        if (0..<26).contains(idx) {
          digits.append(letterToNineKeyDigitByte[idx])
        }
      }
      guard !digits.isEmpty else { continue }
      let digitString = String(bytes: digits, encoding: .ascii)!
      syllables.insert(digitString)
      for len in 0..<digits.count {
        let prefix = len == 0 ? "" : String(bytes: digits[0..<len], encoding: .ascii)!
        let nextBucket = Int(digits[len] - 50)
        if (0..<8).contains(nextBucket) {
          table[prefix, default: 0] |= (UInt8(1) << nextBucket)
        }
      }
    }
    return (syllables, table)
  }()

  /// 九键声母/零声母起音先验（按每个数字键上所含起音字母权重聚合，温和控制在 `0.28...0.52`）。
  private static let nineKeyInitialPrior: [Float] = {
    var raw = [Float](repeating: 0, count: 8)
    var peak: Float = 0
    for (bucket, letters) in nineKeyDigitLetters.enumerated() {
      let sum = letters.reduce(Float(0)) { $0 + quanpinInitialPrior[$1] }
      raw[bucket] = sum
      if sum > peak { peak = sum }
    }
    guard peak > 1e-6 else { return [Float](repeating: 0.35, count: 8) }
    return raw.map { 0.28 + 0.24 * ($0 / peak) }
  }()

  /// 将 8 桶九键数字权重（`2...9`）展开回长度 26 的字母槽位数组，便于复用 `blend` 与既有管线。
  private static func expandNineKeyWeights(_ digitWeights: [Float]) -> [Float] {
    var expanded = [Float](repeating: 0, count: 26)
    for (bucket, letters) in nineKeyDigitLetters.enumerated() where bucket < digitWeights.count {
      let w = max(0, min(1, digitWeights[bucket]))
      for idx in letters {
        expanded[idx] = w
      }
    }
    return expanded
  }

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

  /// 计算九键全拼当前已输入数字串（含可选分词符 `'`）后的下一键续接权重，并展开为 26 槽数组（`0...1`）。
  /// 输入不含 `2..9` 时返回 `nil`（空输入首键不施加静态偏向，由引擎联想权重或均匀点击决定）。
  static func nineKeyWeights(for rawDigits: String) -> [Float]? {
    let cleaned = rawDigits.filter { ($0 >= "2" && $0 <= "9") || $0 == "'" }
    guard cleaned.contains(where: { $0 >= "2" && $0 <= "9" }) else { return nil }
    // 手动分词符 `'` 之后开启新音节，直接返回温和声母起音先验。
    let tailSegment = cleaned.split(separator: "'", omittingEmptySubsequences: false).last ?? ""
    guard !tailSegment.isEmpty else {
      return expandNineKeyWeights(nineKeyInitialPrior)
    }
    let chars = Array(tailSegment)
    let tailMax = min(chars.count, 6)
    var digitWeights = [Float](repeating: 0, count: 8)
    var foundContinuation = false
    var canStartNewSyllable = false

    for len in stride(from: tailMax, through: 1, by: -1) {
      let suffix = String(chars[(chars.count - len)...])
      let isComplete = nineKeyTables.syllables.contains(suffix)
      if let mask = nineKeyTables.nextMaskByPrefix[suffix], mask != 0 {
        foundContinuation = true
        let boost: Float = len >= 2 ? 1.0 : 0.85
        for bucket in 0..<8 where (mask & (UInt8(1) << bucket)) != 0 {
          digitWeights[bucket] = max(digitWeights[bucket], boost)
        }
      }
      if isComplete {
        canStartNewSyllable = true
      }
    }

    if canStartNewSyllable || !foundContinuation {
      let scale: Float = foundContinuation ? 0.60 : 1.0
      for bucket in 0..<8 {
        digitWeights[bucket] = max(digitWeights[bucket], nineKeyInitialPrior[bucket] * scale)
      }
    }
    return expandNineKeyWeights(digitWeights)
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

  /// 融合引擎真实候选/联想下一键后验与前端静态语法兜底权重：
  /// - 两者俱在（组字中）：`0.72 * engine + 0.28 * fallback`，兼顾词频/语境先验与合法音节可达性；
  /// - 仅引擎有值（如中文上屏联想态、尚未输入新词首键）：保守按 `0.65 * engine` 温和提示高频起音键；
  /// - 引擎无值：平滑回退静态兜底表。
  static func blend(engineWeights: [Float]?, fallbackWeights: [Float]?) -> [Float]? {
    let validEngine = (engineWeights?.count == 26) ? engineWeights : nil
    let validFallback = (fallbackWeights?.count == 26) ? fallbackWeights : nil
    switch (validEngine, validFallback) {
    case let (engine?, fallback?):
      var merged = [Float](repeating: 0, count: 26)
      for i in 0..<26 {
        let e = max(0, min(1, engine[i]))
        let f = max(0, min(1, fallback[i]))
        merged[i] = min(1, e * 0.72 + f * 0.28)
      }
      return merged
    case let (engine?, nil):
      return engine.map { max(0, min(1, $0)) * 0.65 }
    case let (nil, fallback?):
      return fallback
    case (nil, nil):
      return nil
    }
  }

  /// 结合当前英文词典前缀补全候选计算下一字母真实权重，并与静态二/三元兜底融合。
  static func englishWeights(for wordBeforeCursor: String, completions: [String]) -> [Float]? {
    let fallback = englishWeights(for: wordBeforeCursor)
    let cleaned = wordBeforeCursor.lowercased().filter { $0 >= "a" && $0 <= "z" }
    guard !cleaned.isEmpty, !completions.isEmpty else { return fallback }
    var scores = [Float](repeating: 0, count: 26)
    var maxScore: Float = 0
    for (rank, candidate) in completions.prefix(12).enumerated() {
      let candLower = candidate.lowercased()
      guard candLower.count > cleaned.count, candLower.hasPrefix(cleaned) else { continue }
      let nextIdx = candLower.index(candLower.startIndex, offsetBy: cleaned.count)
      guard let scalar = candLower[nextIdx].unicodeScalars.first,
            scalar.value >= 97, scalar.value <= 122 else { continue }
      let bucket = Int(scalar.value - 97)
      let rankWeight: Float = 1.0 / (1.0 + 0.45 * Float(rank))
      scores[bucket] += rankWeight
      if scores[bucket] > maxScore { maxScore = scores[bucket] }
    }
    guard maxScore > 1e-6 else { return fallback }
    let normalized = scores.map { $0 / maxScore }
    return blend(engineWeights: normalized, fallbackWeights: fallback)
  }
}

/// 26 键与九键边缘动态热区裁决器（纯函数，无 UIKit 副作用，便于离线与模拟器单测）。
enum DynamicKeyHitboxResolver {
  /// 按键中心保护核比例（宽/高各 ±56% 内部绝不改判，保证刻意按任意键 100% 可达）。
  static let protectedCoreHalfRatio: CGFloat = 0.28
  /// 26 键相邻键 Voronoi 分割线最大平移比例（按单键宽度计 `0.16w`；扣除半键缝约 `0.08w` 后至多侵入邻键外缘 `~3pt`，对应距离差减免 `2× = 0.32w`）。
  static let maxBoundaryShiftRatio: CGFloat = 0.16
  /// 九键宽高比归一化模式下的最大分割线平移比例（水平/垂直各不超过 `0.12` 格宽/格高，避免宽扁键在垂直方向过度抢占邻行）。
  static let nineKeyMaxBoundaryShiftRatio: CGFloat = 0.12
  /// 邻键相对直接命中键的最低概率净优势，不足该阈值一律保持直接命中键。
  static let minimumWeightAdvantage: Float = 0.30

  /// 在直接命中键的外缘 22% 边缘带内，结合语言模型续接权重判断是否应修正为更可能的相邻键。
  /// - Parameter normalizeAspect: 九键等宽扁键布局传 `true`，改用归一化格距 `(dx/w, dy/h)` 测距，保证水平与垂直改判比例一致；26 键保持默认 `false`。
  static func resolveDirectHit(
    point: CGPoint,
    directIndex: Int,
    frames: [CGRect],
    weights: [Float],
    virtualOffsets: [CGVector]? = nil,
    normalizeAspect: Bool = false,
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
    if normalizeAspect {
      let invW = 1.0 / directFrame.width
      let invH = 1.0 / directFrame.height
      let directDist = hypot((point.x - directFrame.midX) * invW, (point.y - directFrame.midY) * invH)
      // 相邻格中心归一化距：同列/同行 ~1.08，对角 ~1.52，隔一格 ~2.15。
      let maxNeighborCenterDist: CGFloat = 1.55
      let maxTouchReach: CGFloat = 0.85
      let maxDeltaBonus = 2.0 * nineKeyMaxBoundaryShiftRatio

      var bestIndex = directIndex
      var bestScore = directDist
      for i in frames.indices where i != directIndex {
        let raw = frames[i]
        guard !raw.isEmpty else { continue }
        let advantage = weights[i] - directWeight
        guard advantage >= minimumWeightAdvantage else { continue }
        let off = (virtualOffsets?.indices.contains(i) == true) ? virtualOffsets![i] : .zero
        let candFrame = raw.offsetBy(dx: off.dx, dy: off.dy)
        let centerGap = hypot(
          (candFrame.midX - directFrame.midX) * invW,
          (candFrame.midY - directFrame.midY) * invH
        )
        guard centerGap <= maxNeighborCenterDist else { continue }
        let candDist = hypot(
          (point.x - candFrame.midX) * invW,
          (point.y - candFrame.midY) * invH
        )
        guard candDist <= maxTouchReach else { continue }

        let dampen = max(0, min(1, pairPenalties?(directIndex, i) ?? 0))
        let expansion = min(maxDeltaBonus, CGFloat(advantage) * 0.28) * CGFloat(1 - dampen)
        let score = candDist - expansion
        if score + 0.02 < bestScore {
          bestScore = score
          bestIndex = i
        }
      }
      return (bestIndex, bestIndex != directIndex)
    }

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
/// 当用户对某次边缘动态改判立即按 ⌫ 并重按原键时，自动衰减该键对的改判力度，并支持持久化到 App Group 跨会话保留（冷启温和衰减）。
struct DynamicHitboxRevertTracker: Equatable {
  struct PendingRemap: Equatable {
    let originalKey: Int
    let remappedKey: Int
    let timestamp: TimeInterval
  }

  static let defaultStorageKey = "keyboard.hitbox.revertPenaltiesV1"
  /// 九键数字键 `2...9` 在撤回惩罚字典中的命名空间偏移（映射为 `102...109`，与 26 键 `0..<26` 严格隔离且仍落在单字节内）。
  static let nineKeyNamespaceOffset = 100
  static func nineKeyRevertKey(forDigit digit: Int) -> Int {
    nineKeyNamespaceOffset + digit
  }
  /// 判定「紧接着按 ⌫ 是在撤回刚发生的边缘改判」的最大时间窗（秒）。
  static let backspaceWindow: TimeInterval = 1.4
  /// 按 ⌫ 后用户重按原键确认误改的最大时间窗（秒）。
  static let retypeWindow: TimeInterval = 1.2
  /// 跨键盘扩展重启时对历史误改惩罚施加的温和衰减系数，防止偶发历史误撤回永久锁死键对。
  static let sessionLoadDecay: Float = 0.85
  static let minimumPersistedPenalty: Float = 0.12
  static let maxPersistedPairs = 64

  private var lastRemap: PendingRemap?
  private var awaitingRetype: PendingRemap?
  /// `(originalKey << 8) | remappedKey` → 衰减系数 `[0, 1]`（每次确认误改 +0.5，两次即彻底静音该键对）。
  private var penalties: [Int: Float] = [:]
  private let defaults: UserDefaults?
  private let storageKey: String

  init(defaults: UserDefaults? = nil, storageKey: String = defaultStorageKey) {
    self.defaults = defaults
    self.storageKey = storageKey
    if let defaults {
      self.penalties = Self.load(from: defaults, key: storageKey)
    }
  }

  static func == (lhs: DynamicHitboxRevertTracker, rhs: DynamicHitboxRevertTracker) -> Bool {
    lhs.lastRemap == rhs.lastRemap
      && lhs.awaitingRetype == rhs.awaitingRetype
      && lhs.penalties == rhs.penalties
  }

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
    persistIfNeeded()
  }

  func penalty(original: Int, remapped: Int) -> Float {
    penalties[(original << 8) | remapped] ?? 0
  }

  mutating func clearPending() {
    lastRemap = nil
    awaitingRetype = nil
  }

  mutating func reset() {
    lastRemap = nil
    awaitingRetype = nil
    penalties.removeAll()
    defaults?.removeObject(forKey: storageKey)
  }

  private mutating func persistIfNeeded() {
    guard let defaults else { return }
    if penalties.count > Self.maxPersistedPairs {
      let keep = penalties.sorted { $0.value > $1.value }.prefix(Self.maxPersistedPairs)
      penalties = Dictionary(uniqueKeysWithValues: keep.map { ($0.key, $0.value) })
    }
    let wire = Dictionary(uniqueKeysWithValues: penalties.map { (String($0.key), $0.value) })
    if let data = try? JSONEncoder().encode(wire) {
      defaults.set(data, forKey: storageKey)
    }
  }

  private static func load(from defaults: UserDefaults, key: String) -> [Int: Float] {
    guard let data = defaults.data(forKey: key),
          let wire = try? JSONDecoder().decode([String: Float].self, from: data) else {
      return [:]
    }
    var loaded: [Int: Float] = [:]
    loaded.reserveCapacity(wire.count)
    for (rawKey, value) in wire {
      guard let pair = Int(rawKey), value.isFinite else { continue }
      let decayed = min(1.0, max(0.0, value * sessionLoadDecay))
      if decayed >= minimumPersistedPenalty {
        loaded[pair] = decayed
      }
    }
    return loaded
  }
}
