import Foundation

/// 长按退格键的平滑加速、整词删降速与宿主耗时漂移补偿策略。
///
/// - 单字连删采用平滑指数加速（`0.10s → 0.055s`），避免旧两段阶跃的突兀变速；
/// - 持续长按切入英文按词删除后主动放慢到 `0.14s/词`，防止高速按词瞬间误删整段；
/// - 每次调度下一次定时器前扣除本次 `deleteBackward()` 的宿主 IPC 耗时，保证慢宿主里删字节奏依然稳定。
enum BackspaceRepeatPolicy {
  static let initialDelay: TimeInterval = 0.4
  static let startInterval: TimeInterval = 0.10
  static let floorInterval: TimeInterval = 0.055
  static let accelerationDecay: Double = 0.125
  static let wordDeleteInterval: TimeInterval = 0.14
  static let minimumScheduledDelay: TimeInterval = 0.001
  /// 保留历史常量别名供调用方参考。
  static let fastInterval: TimeInterval = 0.075
  static let acceleratedInterval: TimeInterval = 0.045
  static let acceleratedAfterSteps = 16
  static let wordDeleteAfterSteps = 18

  /// 第 `step` 次重复删除（从 1 开始）之后的目标触发间隔。
  /// 当本次已切入按词删除时主动放慢至 `wordDeleteInterval`（`0.14s`）；单字连删沿指数曲线从 `0.10s` 平滑收拢到 `0.055s`。
  static func interval(forStep step: Int, deletesWord: Bool = false) -> TimeInterval {
    if deletesWord { return wordDeleteInterval }
    let clampedStep = max(1, step)
    let decay = exp(-accelerationDecay * Double(clampedStep - 1))
    return floorInterval + (startInterval - floorInterval) * decay
  }

  /// 扣除本次宿主 `deleteBackward()` 实际耗时后的下次定时器延迟，防止慢宿主掉拍或负延迟。
  static func compensatedDelay(targetInterval: TimeInterval, hostElapsed: TimeInterval) -> TimeInterval {
    guard targetInterval.isFinite else { return floorInterval }
    let elapsed = hostElapsed.isFinite ? max(0, hostElapsed) : 0
    return max(minimumScheduledDelay, targetInterval - elapsed)
  }

  /// 当前这一次重复退格是否升级为按词删除：手写撤笔迹、组字中、就地组字方案或中文模式下保持单步/按音节删除；仅在纯英文/无组字正文连续长按达标后按词删。
  static func deletesWord(step: Int, hasComposition: Bool, composesInPlace: Bool, isChineseMode: Bool, hasInk: Bool) -> Bool {
    guard !hasInk, !hasComposition, !composesInPlace, !isChineseMode else { return false }
    return step >= wordDeleteAfterSteps
  }

  /// 从光标前文本末尾计算一次按词删除应退掉的字符数（至少为 1）。
  ///
  /// 规则与系统键盘接近：先吞掉末尾连续的空格/制表符，再吞掉紧邻的一个英文/数字词（含 `'` 与 `_`）；若紧邻的是换行或单个标点，则只删 1 个字符。
  static func wordDeleteCount(beforeCursor: String?) -> Int {
    guard let beforeCursor, !beforeCursor.isEmpty else { return 1 }
    let chars = Array(beforeCursor)
    var index = chars.count

    while index > 0 && (chars[index - 1] == " " || chars[index - 1] == "\t") {
      index -= 1
    }
    let trailingSpaces = chars.count - index

    var wordChars = 0
    while index > 0 && isWordCharacter(chars[index - 1]) {
      index -= 1
      wordChars += 1
    }

    if wordChars > 0 {
      return trailingSpaces + wordChars
    }
    return max(1, trailingSpaces)
  }

  private static func isWordCharacter(_ character: Character) -> Bool {
    character.unicodeScalars.allSatisfy { scalar in
      CharacterSet.alphanumerics.contains(scalar) || scalar == "'" || scalar == "_"
    }
  }
}
