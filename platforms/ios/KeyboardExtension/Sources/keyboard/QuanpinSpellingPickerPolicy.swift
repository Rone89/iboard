import Foundation

/// 26 键全拼候选拼音选择（收起态顶栏右侧 + 展开态三栏左栏）的纯状态与高亮匹配规则。
enum QuanpinSpellingPickerPolicy {
  /// 当前输入状态是否允许使用 26 键全拼候选拼音选择器。
  static func isActive(
    scheme: ChineseInputScheme,
    isChineseMode: Bool,
    hasComposition: Bool,
    isInLocalMode: Bool,
    showsSymbols: Bool
  ) -> Bool {
    scheme == .quanpin && isChineseMode && hasComposition && !isInLocalMode && !showsSymbols
  }

  /// 在 26 键全拼候选拼音列表中定位当前正在使用的项：
  /// - 滑行态返回带 `'` 分词的完整备选（如 `xuan'yuan`、`xiang'guan`），优先与 `preedit` / `editingText` 整串匹配，其次匹配尾段；
  /// - 点按态返回未锁定尾段的首音节切分与易混变体（如 `mei`、`nei`），匹配当前未锁定段的首音节。
  static func selectedIndex(
    in spellings: [String],
    preedit: String,
    editingText: String
  ) -> Int? {
    guard !spellings.isEmpty else { return nil }
    let normalizedEditing = editingText.lowercased()
    let normalizedPreedit = preedit.lowercased()
    let editingPlain = normalizedEditing.replacingOccurrences(of: "'", with: "")
    let preeditPlain = normalizedPreedit.replacingOccurrences(of: "'", with: "")

    if let idx = spellings.firstIndex(where: { $0.lowercased() == normalizedEditing }) {
      return idx
    }
    if let idx = spellings.firstIndex(where: { $0.lowercased() == normalizedPreedit }) {
      return idx
    }
    let editingTail = normalizedEditing.split(separator: "'").last.map(String.init) ?? normalizedEditing
    let preeditTail = normalizedPreedit.split(separator: "'").last.map(String.init) ?? normalizedPreedit
    let preeditTailFirst = preedit.lowercased().split(separator: "'").last.map(String.init) ?? ""

    if let idx = spellings.firstIndex(where: {
      let item = $0.lowercased()
      let itemPlain = item.replacingOccurrences(of: "'", with: "")
      return item == editingTail || item == preeditTail || (!itemPlain.isEmpty && itemPlain == editingPlain)
        || (!itemPlain.isEmpty && itemPlain == preeditPlain)
    }) {
      return idx
    }
    if let idx = spellings.firstIndex(where: {
      let item = $0.lowercased()
      return !item.contains("'") && (editingTail.hasPrefix(item) || preeditTailFirst.hasPrefix(item))
    }) {
      return idx
    }
    return 0
  }
}
