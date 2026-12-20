import Foundation

/// 26 键全拼候选拼音选择（收起态与展开态均留在顶栏右侧，不单独高亮首个已选中项）的纯状态规则。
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
}
