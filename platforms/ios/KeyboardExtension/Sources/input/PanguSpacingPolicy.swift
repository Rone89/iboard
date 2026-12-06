import Foundation

/// 中英文（盘古）自动空格策略：在汉字与拉丁字母边界自动补齐单个半角空格，默认关闭。
///
/// 仅在提交文本的左边界（`beforeCursor` 末尾与本次上屏文本开头）生效，不改写候选词内部（避免把
/// 「B站」「U盘」「A股」拆开），也不在右边界注入尾随空格（避免句中逐字输入英文时每键插空格）。
enum PanguSpacingPolicy {
  /// 依据光标前文本与输入法状态，计算是否需要在 `text` 前补充单个半角空格。
  static func apply(
    inserting text: String,
    beforeCursor: String?,
    inlineMarkedText: String = "",
    enabled: Bool,
    isSensitiveOrStructuredField: Bool = false
  ) -> String {
    guard enabled, !isSensitiveOrStructuredField, !text.isEmpty else { return text }
    guard let textFirst = text.unicodeScalars.first else { return text }
    guard isHan(textFirst) || isAsciiLetter(textFirst) else { return text }

    guard var before = beforeCursor, !before.isEmpty else { return text }
    if !inlineMarkedText.isEmpty, before.hasSuffix(inlineMarkedText) {
      before.removeLast(inlineMarkedText.count)
    }
    guard let beforeLast = before.unicodeScalars.last else { return text }
    guard !isWhitespace(beforeLast) else { return text }

    // 紧邻 URL、邮箱、文件路径或代码标识符（含 `_` / `/` / `\` / `@` / `://` / 常见域名后缀）时绝不插空格。
    if looksLikeStructuredTokenTail(before) {
      return text
    }

    let needSpace =
      (isHan(beforeLast) && isAsciiLetter(textFirst))
      || (isAsciiLetter(beforeLast) && isHan(textFirst))
    return needSpace ? " " + text : text
  }

  /// 判断光标前最近一个连续非空白片段是否处于网址、邮箱、路径或代码标识符上下文。
  private static func looksLikeStructuredTokenTail(_ before: String) -> Bool {
    let tail = before.split(whereSeparator: { $0.isWhitespace || $0.isNewline }).last.map(String.init) ?? ""
    guard !tail.isEmpty else { return false }
    let lowered = tail.lowercased()
    if lowered.contains("://")
      || lowered.hasPrefix("www.")
      || lowered.contains("@")
      || lowered.contains("/")
      || lowered.contains("\\")
      || lowered.contains("_")
    {
      return true
    }
    for tld in [".com", ".cn", ".org", ".net", ".io", ".dev", ".app", ".ai", ".edu", ".gov"] {
      if lowered.hasSuffix(tld) {
        return true
      }
    }
    return false
  }

  private static func isAsciiLetter(_ scalar: UnicodeScalar) -> Bool {
    (0x41...0x5A).contains(scalar.value) || (0x61...0x7A).contains(scalar.value)
  }

  private static func isWhitespace(_ scalar: UnicodeScalar) -> Bool {
    CharacterSet.whitespacesAndNewlines.contains(scalar)
  }

  private static func isHan(_ scalar: UnicodeScalar) -> Bool {
    switch scalar.value {
    case 0x3400...0x4DBF,   // CJK Extension A
         0x4E00...0x9FFF,   // CJK Unified Ideographs
         0xF900...0xFAFF,   // CJK Compatibility Ideographs
         0x20000...0x2A6DF, // CJK Extension B
         0x2A700...0x2B73F, // CJK Extension C
         0x2B740...0x2B81F, // CJK Extension D
         0x2B820...0x2CEAF, // CJK Extension E/F
         0x30000...0x3134F: // CJK Extension G
      return true
    default:
      return false
    }
  }
}
