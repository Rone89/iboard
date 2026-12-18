import CoreGraphics
import Foundation

/// 已上屏词回点重选（Reconversion）纯策略层：
/// - 英文模式下光标回点到单词末尾时复用现有英文纠错/建议链路就地替换；
/// - 中文模式下用户框选 1–4 个纯汉字时，离线经 CoreFoundation 拼音转写 + 引擎只读预览查询同音候选，
///   点击候选直接调用 `insertText` 替换当前选区，不改动引擎会话状态、不增加任何 C ABI 符号。
enum ReconversionPolicy {
  static let maxChineseSelectionLength = 4

  /// 合成的标准 26 键矩形表（非九键几何），保证只读 `previewGlideAsync` 始终路由到全拼词典 + 上下文重排路径。
  static let synthetic26Frames: [CGRect] = (0..<26).map { index in
    let row = index / 10
    let col = index % 10
    return CGRect(x: CGFloat(col) * 36 + 2, y: CGFloat(row) * 44 + 2, width: 32, height: 40)
  }

  static let syntheticSamples: [GlideTyping.Sample] = [
    GlideTyping.Sample(x: 18, y: 22, milliseconds: 0),
    GlideTyping.Sample(x: 54, y: 22, milliseconds: 80),
  ]

  /// 校验当前选中文本是否适合触发中文同音重选（1–4 个纯 CJK 汉字）。
  static func selectedHanziToReconvert(_ selectedText: String?) -> String? {
    guard let selected = selectedText, !selected.isEmpty else { return nil }
    let count = selected.count
    guard count >= 1, count <= maxChineseSelectionLength else { return nil }
    guard selected.unicodeScalars.allSatisfy(isCJKHanzi) else { return nil }
    return selected
  }

  /// 使用系统内置 CoreFoundation 离线将 1–4 个中文汉字转为无声调小写 ASCII 全拼串（如 `以经` → `yijing`）。
  static func mandarinPinyin(for hanzi: String) -> String? {
    guard selectedHanziToReconvert(hanzi) != nil else { return nil }
    let mutable = NSMutableString(string: hanzi)
    guard CFStringTransform(mutable, nil, kCFStringTransformMandarinLatin, false) else {
      return nil
    }
    // 把 ǚ、ǜ 等先拆成 u + 分音符 + 声调。直接去掉所有附加符号会把「女」和「努」都变成 nu。
    let raw = (mutable as String).lowercased().decomposedStringWithCanonicalMapping
    var ascii = ""
    for scalar in raw.unicodeScalars {
      if scalar == "\u{0308}", ascii.last == "u" {
        ascii.removeLast()
        ascii.append("v")
      } else if ("a"..."z").contains(scalar) {
        ascii.unicodeScalars.append(scalar)
      }
    }
    guard !ascii.isEmpty, ascii.count <= 24 else { return nil }
    return ascii
  }

  /// 从引擎返回的只读同音预览候选中筛选与选中词等长、非原词的合法中文替换候选。
  static func filterHomophones(candidates: [String], original: String, limit: Int = 8) -> [String] {
    guard limit > 0 else { return [] }
    let targetLen = original.count
    var out: [String] = []
    out.reserveCapacity(min(limit, candidates.count))
    for word in candidates {
      guard word != original,
            word.count == targetLen,
            word.unicodeScalars.allSatisfy(isCJKHanzi),
            !out.contains(word) else {
        continue
      }
      out.append(word)
      if out.count >= limit { break }
    }
    return out
  }

  private static func isCJKHanzi(_ scalar: UnicodeScalar) -> Bool {
    (0x4E00...0x9FFF).contains(scalar.value) || (0x3400...0x4DBF).contains(scalar.value)
  }
}
