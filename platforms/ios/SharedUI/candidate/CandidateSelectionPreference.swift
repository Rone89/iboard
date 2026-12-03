import CoreGraphics
import Foundation
import UIKit

/// 首位候选词的标识样式，与 Y 键盘「首位候选标识」四种样式对齐。
enum CandidateSelectionStyle: String, CaseIterable, Hashable, Sendable {
  /// 仅用标识颜色突出首位候选文字，不绘制底层标识图形。
  case text
  /// 在首位候选文字下方绘制圆头下划线。
  case underline
  /// 在首位候选文字下方绘制圆角底色胶囊（按键颜色或 22% 标识色）。
  case capsule
  /// 在首位候选文字周围绘制圆角描边框。
  case outline

  var title: String {
    switch self {
    case .text: return "文字颜色"
    case .underline: return "下划线"
    case .capsule: return "圆角底色"
    case .outline: return "描边"
    }
  }

  /// 是否需要在底层绘制独立的标识图形视图。
  var showsMarker: Bool {
    self != .text
  }

  /// 是否显示「标识圆角」滑块。
  var showsCornerRadius: Bool {
    self == .capsule || self == .outline
  }

  /// 是否显示「标识上下内距」滑块。
  var showsVerticalInset: Bool {
    self == .capsule || self == .outline
  }

  /// 是否显示线宽滑块（下划线粗细 / 标识描边宽）。
  var showsLineWidth: Bool {
    self == .underline || self == .outline
  }

  /// 是否显示「下划线长度」滑块。
  var showsUnderlineLength: Bool {
    self == .underline
  }

  /// 是否显示「圆角底色的颜色」选项。
  var showsCapsuleColorMode: Bool {
    self == .capsule
  }

  var lineWidthTitle: String {
    self == .underline ? "下划线粗细" : "标识描边宽"
  }

  var lineWidthRange: ClosedRange<Double> {
    self == .underline ? 1.0...8.0 : 0.0...8.0
  }
}

/// 首位候选标识的宽度计算方式，与 Y 键盘对齐。
enum CandidateMarkerWidth: String, CaseIterable, Hashable, Sendable {
  /// 填满候选词格宽度。
  case cell
  /// 按首选文字实际宽度加上左右内距计算（不超过候选词格宽）。
  case text

  var title: String {
    switch self {
    case .cell: return "跟随候选框"
    case .text: return "跟随文字长度"
    }
  }

  static let infoText = "跟随候选框：填满候选格；跟随文字长度：文字两侧保留标识内距。"
}

/// 「圆角底色」样式下的填充颜色来源。
enum CandidateCapsuleColorMode: String, CaseIterable, Hashable, Sendable {
  /// 使用当前皮肤的键帽质感底色（无描边，深色玻璃下提亮至与 Y 键盘一致的清晰对比度）。
  case key
  /// 使用 22% 透明度的标识颜色填充。
  case tint

  var title: String {
    switch self {
    case .key: return "按键颜色"
    case .tint: return "标识颜色"
    }
  }

  static let infoText = "按键颜色使用当前皮肤的键帽底色；标识颜色使用 22% 透明度的标识色填充。"
}

/// 首位候选标识的完整参数集合与纯几何计算引擎，供键盘扩展、设置页与实时预览共用。
struct CandidateSelectionConfiguration: Equatable, Sendable {
  static let defaultStyle: CandidateSelectionStyle = .capsule
  static let defaultMarkerWidth: CandidateMarkerWidth = .cell
  static let defaultCapsuleColorMode: CandidateCapsuleColorMode = .key
  static let defaultCornerRadius: CGFloat = 8.0
  static let defaultHorizontalInset: CGFloat = 8.0
  static let defaultVerticalInset: CGFloat = 4.0
  static let defaultLineWidth: CGFloat = 1.5
  static let defaultUnderlineLength: CGFloat = 1.0
  static let capsuleTintAlpha: CGFloat = 0.22

  static let cornerRadiusRange: ClosedRange<CGFloat> = 0.0...40.0
  static let horizontalInsetRange: ClosedRange<CGFloat> = 0.0...24.0
  static let verticalInsetRange: ClosedRange<CGFloat> = 0.0...20.0
  static let minimumMarkerHeight: CGFloat = 20.0
  static let underlineLineWidthRange: ClosedRange<CGFloat> = 1.0...8.0
  static let outlineLineWidthRange: ClosedRange<CGFloat> = 0.0...8.0
  static let underlineLengthRange: ClosedRange<CGFloat> = 0.2...1.0

  static let `default` = CandidateSelectionConfiguration()

  var style: CandidateSelectionStyle = Self.defaultStyle
  var markerWidth: CandidateMarkerWidth = Self.defaultMarkerWidth
  /// 自定义标识颜色（`#RRGGBB`）；为 `nil` 时跟随当前皮肤主题强调色。
  var colorHex: String? = nil
  var capsuleColorMode: CandidateCapsuleColorMode = Self.defaultCapsuleColorMode
  /// 自定义标识圆角；为 `nil` 时「圆角底色」跟随当前皮肤默认圆角，「描边」默认 `8pt`。
  var cornerRadius: CGFloat? = nil
  var horizontalInset: CGFloat = Self.defaultHorizontalInset
  var verticalInset: CGFloat = Self.defaultVerticalInset
  /// 自定义标识高度；为 `nil` 时自动按候选栏高度计算（`clamp(barHeight - 8, 20, max(barHeight - 4, 20))`）。
  var markerHeight: CGFloat? = nil
  var lineWidth: CGFloat = Self.defaultLineWidth
  var underlineLength: CGFloat = Self.defaultUnderlineLength

  /// 当前模式下标识颜色是否直接参与候选条着色（圆角底色使用按键颜色时不依赖标识颜色）。
  var usesSelectionColor: Bool {
    style != .capsule || capsuleColorMode == .tint
  }

  /// 解析用户自定义的标识颜色；未设置或格式非法时返回 `nil`。
  var resolvedCustomColor: UIColor? {
    ThemeColor.parse(colorHex)
  }

  /// 计算指定候选栏高度下的合法标识高度上限（至少 `20pt`）。
  static func maximumMarkerHeight(barHeight: CGFloat) -> CGFloat {
    max(barHeight - 4.0, minimumMarkerHeight)
  }

  /// 未手动设置标识高度时的默认高度：在 44pt 标准栏高下为 37pt，扣去默认 4pt 上下内距后得到 29pt 饱满键帽高度，贴齐 Y 键盘实机观感。
  static func defaultMarkerHeight(barHeight: CGFloat) -> CGFloat {
    let maxHeight = maximumMarkerHeight(barHeight: barHeight)
    return min(max(barHeight - 7.0, minimumMarkerHeight), maxHeight)
  }

  /// 解析当前候选栏高度下的实际标识高度，夹紧在 `[20, max(barHeight - 4, 20)]`。
  func resolvedMarkerHeight(barHeight: CGFloat) -> CGFloat {
    let maxHeight = Self.maximumMarkerHeight(barHeight: barHeight)
    let raw = markerHeight ?? Self.defaultMarkerHeight(barHeight: barHeight)
    return min(max(raw, Self.minimumMarkerHeight), maxHeight)
  }

  /// 按当前样式夹紧线宽（下划线最小 `1pt`，描边允许 `0pt`）。
  func clampedLineWidth(for style: CandidateSelectionStyle? = nil) -> CGFloat {
    let target = style ?? self.style
    let range = target == .underline ? Self.underlineLineWidthRange : Self.outlineLineWidthRange
    return Self.clamp(lineWidth, to: range)
  }

  /// 夹紧到 `0.2...1.0` 的下划线长度比例。
  var clampedUnderlineLength: CGFloat {
    Self.clamp(underlineLength, to: Self.underlineLengthRange)
  }

  /// 未夹紧到图形尺寸前的名义圆角值（供设置页滑块与样式传递使用）。
  func nominalCornerRadius(skinDefault: CGFloat) -> CGFloat {
    switch style {
    case .text:
      return 0
    case .underline:
      return max(clampedLineWidth(for: .underline), 1.0) * 0.5
    case .capsule:
      return Self.clamp(cornerRadius ?? skinDefault, to: Self.cornerRadiusRange)
    case .outline:
      return Self.clamp(cornerRadius ?? Self.defaultCornerRadius, to: Self.cornerRadiusRange)
    }
  }

  /// 结合实际图形尺寸夹紧后的圆角半径，保证大圆角（最高 `40pt`）自动收缩为标准全胶囊。
  func resolvedCornerRadius(for size: CGSize, skinDefault: CGFloat) -> CGFloat {
    let nominal = nominalCornerRadius(skinDefault: skinDefault)
    if style == .underline {
      return size.height > 0 ? size.height * 0.5 : nominal
    }
    let maxRadius = min(size.width, size.height) * 0.5
    return maxRadius > 0 ? min(nominal, maxRadius) : nominal
  }

  /// 计算首位候选标识在候选滚动容器中的精确几何矩形；「文字颜色」模式无底层图形，返回 `nil`。
  ///
  /// 公式逐项对齐 Y 键盘 `0x1004d23f8` 与 `0x1004d1868`：
  /// - 水平：`cell` 两侧各精修内缩 `2pt`（与 Y 键盘 `minX + 2`、`width - 4` 一致，单字比例更挺拔），`text` 为 `min(textWidth + 2 * horizontalInset, cellFrame.width)` 并水平居中；
  /// - 垂直：先按基准栏高扣减 `2 * verticalInset` 得到目标盒高，再按 `cellFrame.height - 4` 做最终安全夹紧（避免 iOS 26/27 紧凑顶栏发生双重扣减把标识压扁），垂直居中并叠加紧凑顶栏光学偏移；
  /// - 下划线：`barH = max(lineWidth, 1)`，`barW = max(baseRect.width * underlineLength, barH)`，位于 `minY + (cellH + effectiveH) * 0.5 - 2`。
  func markerFrame(
    cellFrame: CGRect,
    textWidth: CGFloat,
    barHeight: CGFloat,
    glossLines: Int = 0,
    opticalOffset: CGFloat = 0
  ) -> CGRect? {
    guard style.showsMarker, cellFrame.width > 0.5, cellFrame.height > 0.5 else {
      return nil
    }

    let safeHorizontalInset = Self.clamp(horizontalInset, to: Self.horizontalInsetRange)
    let safeVerticalInset = Self.clamp(verticalInset, to: Self.verticalInsetRange)

    let baseX: CGFloat
    let baseWidth: CGFloat
    switch markerWidth {
    case .cell:
      let horizontalTrim: CGFloat = cellFrame.width > 8.0 ? 2.0 : 0.0
      baseX = cellFrame.minX + horizontalTrim
      baseWidth = max(cellFrame.width - 2.0 * horizontalTrim, 2.0)
    case .text:
      let desiredWidth = max(textWidth, 0) + 2.0 * safeHorizontalInset
      baseWidth = min(max(desiredWidth, 2.0), cellFrame.width)
      baseX = cellFrame.midX - baseWidth * 0.5
    }

    let referenceBarHeight = barHeight > 0 ? barHeight : cellFrame.height
    let maxAvailableHeight = max(cellFrame.height - 4.0, 2.0)
    let targetMarkerHeight = resolvedMarkerHeight(barHeight: referenceBarHeight)
    let effectiveHeight: CGFloat = glossLines > 0
      ? maxAvailableHeight
      : min(targetMarkerHeight, maxAvailableHeight)

    if style == .underline {
      let barH = max(clampedLineWidth(for: .underline), 1.0)
      let barW = min(max(baseWidth * clampedUnderlineLength, barH), cellFrame.width)
      let barX = baseX + (baseWidth - barW) * 0.5
      let rawBarY = cellFrame.minY + (cellFrame.height + effectiveHeight) * 0.5 - 2.0 + (glossLines > 0 ? 0 : opticalOffset)
      let barY = min(max(rawBarY, cellFrame.minY), max(cellFrame.minY, cellFrame.maxY - barH))
      return CGRect(x: barX, y: barY, width: barW, height: barH)
    }

    let boxHeight: CGFloat
    let boxY: CGFloat
    if glossLines > 0 {
      // 多行带释义候选块优先完整包裹主词与释义行，垂直内距限制在安全范围内避免裁切文字。
      let appliedInset = min(safeVerticalInset, max((cellFrame.height - 24.0) * 0.5, 0.0))
      boxHeight = max(cellFrame.height - 2.0 * appliedInset, 2.0)
      boxY = cellFrame.minY + (cellFrame.height - boxHeight) * 0.5
    } else {
      let desiredBoxHeight = max(targetMarkerHeight - 2.0 * safeVerticalInset, 2.0)
      boxHeight = min(desiredBoxHeight, maxAvailableHeight)
      let rawY = cellFrame.midY - boxHeight * 0.5 + opticalOffset
      let minY = cellFrame.minY + 1.0
      let maxY = max(minY, cellFrame.maxY - boxHeight - 1.0)
      boxY = min(max(rawY, minY), maxY)
    }

    return CGRect(x: baseX, y: boxY, width: baseWidth, height: boxHeight)
  }

  /// 将数值按指定范围夹紧。
  static func clamp(_ value: CGFloat, to range: ClosedRange<CGFloat>) -> CGFloat {
    guard value.isFinite else { return range.lowerBound }
    return min(max(value, range.lowerBound), range.upperBound)
  }
}

/// 首位候选标识的本机 App Group 偏好存储（供设置 App 与键盘扩展共享）。
enum CandidateSelectionPreference {
  static let styleKey = "msime.ios.candidateSelection.style"
  static let markerWidthKey = "msime.ios.candidateSelection.markerWidth"
  static let colorHexKey = "msime.ios.candidateSelection.colorHex"
  static let capsuleColorModeKey = "msime.ios.candidateSelection.capsuleColorMode"
  static let cornerRadiusKey = "msime.ios.candidateSelection.cornerRadius"
  static let horizontalInsetKey = "msime.ios.candidateSelection.horizontalInset"
  static let verticalInsetKey = "msime.ios.candidateSelection.verticalInset"
  static let markerHeightKey = "msime.ios.candidateSelection.markerHeight"
  static let lineWidthKey = "msime.ios.candidateSelection.lineWidth"
  static let underlineLengthKey = "msime.ios.candidateSelection.underlineLength"

  /// 「重置本机设置」时一并清理的全部偏好键。
  static let allLocalKeys: [String] = [
    styleKey,
    markerWidthKey,
    colorHexKey,
    capsuleColorModeKey,
    cornerRadiusKey,
    horizontalInsetKey,
    verticalInsetKey,
    markerHeightKey,
    lineWidthKey,
    underlineLengthKey,
  ]

  static var defaults: UserDefaults {
    InputSchemePreference.appGroupDefaults
  }

  static var current: CandidateSelectionConfiguration {
    get { load(from: defaults) }
    set { save(newValue, to: defaults) }
  }

  static func parseStyle(_ raw: String?) -> CandidateSelectionStyle {
    guard let raw, let parsed = CandidateSelectionStyle(rawValue: raw) else {
      return CandidateSelectionConfiguration.defaultStyle
    }
    return parsed
  }

  static func parseMarkerWidth(_ raw: String?) -> CandidateMarkerWidth {
    guard let raw, let parsed = CandidateMarkerWidth(rawValue: raw) else {
      return CandidateSelectionConfiguration.defaultMarkerWidth
    }
    return parsed
  }

  static func parseCapsuleColorMode(_ raw: String?) -> CandidateCapsuleColorMode {
    guard let raw, let parsed = CandidateCapsuleColorMode(rawValue: raw) else {
      return CandidateSelectionConfiguration.defaultCapsuleColorMode
    }
    return parsed
  }

  static func sanitizeColorHex(_ raw: String?) -> String? {
    guard let raw, !raw.isEmpty, let color = ThemeColor.parse(raw) else { return nil }
    return ThemeColor.hex(color)
  }

  static func load(from store: UserDefaults = defaults) -> CandidateSelectionConfiguration {
    let style = parseStyle(store.string(forKey: styleKey))
    let markerWidth = parseMarkerWidth(store.string(forKey: markerWidthKey))
    let colorHex = sanitizeColorHex(store.string(forKey: colorHexKey))
    let capsuleColorMode = parseCapsuleColorMode(store.string(forKey: capsuleColorModeKey))
    let cornerRadius = optionalCGFloat(forKey: cornerRadiusKey, in: store)
      .map { CandidateSelectionConfiguration.clamp($0, to: CandidateSelectionConfiguration.cornerRadiusRange) }
    let horizontalInset = optionalCGFloat(forKey: horizontalInsetKey, in: store)
      .map { CandidateSelectionConfiguration.clamp($0, to: CandidateSelectionConfiguration.horizontalInsetRange) }
      ?? CandidateSelectionConfiguration.defaultHorizontalInset
    let verticalInset = optionalCGFloat(forKey: verticalInsetKey, in: store)
      .map { CandidateSelectionConfiguration.clamp($0, to: CandidateSelectionConfiguration.verticalInsetRange) }
      ?? CandidateSelectionConfiguration.defaultVerticalInset
    let markerHeight = optionalCGFloat(forKey: markerHeightKey, in: store)
      .map { max($0, CandidateSelectionConfiguration.minimumMarkerHeight) }
    let lineWidthRange = CandidateSelectionConfiguration.outlineLineWidthRange
    let lineWidth = optionalCGFloat(forKey: lineWidthKey, in: store)
      .map { CandidateSelectionConfiguration.clamp($0, to: lineWidthRange) }
      ?? CandidateSelectionConfiguration.defaultLineWidth
    let underlineLength = optionalCGFloat(forKey: underlineLengthKey, in: store)
      .map { CandidateSelectionConfiguration.clamp($0, to: CandidateSelectionConfiguration.underlineLengthRange) }
      ?? CandidateSelectionConfiguration.defaultUnderlineLength

    return CandidateSelectionConfiguration(
      style: style,
      markerWidth: markerWidth,
      colorHex: colorHex,
      capsuleColorMode: capsuleColorMode,
      cornerRadius: cornerRadius,
      horizontalInset: horizontalInset,
      verticalInset: verticalInset,
      markerHeight: markerHeight,
      lineWidth: lineWidth,
      underlineLength: underlineLength
    )
  }

  static func save(_ config: CandidateSelectionConfiguration, to store: UserDefaults = defaults) {
    store.set(config.style.rawValue, forKey: styleKey)
    store.set(config.markerWidth.rawValue, forKey: markerWidthKey)
    if let sanitized = sanitizeColorHex(config.colorHex) {
      store.set(sanitized, forKey: colorHexKey)
    } else {
      store.removeObject(forKey: colorHexKey)
    }
    store.set(config.capsuleColorMode.rawValue, forKey: capsuleColorModeKey)
    if let cornerRadius = config.cornerRadius {
      store.set(Double(CandidateSelectionConfiguration.clamp(cornerRadius, to: CandidateSelectionConfiguration.cornerRadiusRange)), forKey: cornerRadiusKey)
    } else {
      store.removeObject(forKey: cornerRadiusKey)
    }
    store.set(Double(CandidateSelectionConfiguration.clamp(config.horizontalInset, to: CandidateSelectionConfiguration.horizontalInsetRange)), forKey: horizontalInsetKey)
    store.set(Double(CandidateSelectionConfiguration.clamp(config.verticalInset, to: CandidateSelectionConfiguration.verticalInsetRange)), forKey: verticalInsetKey)
    if let markerHeight = config.markerHeight {
      store.set(Double(max(markerHeight, CandidateSelectionConfiguration.minimumMarkerHeight)), forKey: markerHeightKey)
    } else {
      store.removeObject(forKey: markerHeightKey)
    }
    store.set(Double(CandidateSelectionConfiguration.clamp(config.lineWidth, to: CandidateSelectionConfiguration.outlineLineWidthRange)), forKey: lineWidthKey)
    store.set(Double(CandidateSelectionConfiguration.clamp(config.underlineLength, to: CandidateSelectionConfiguration.underlineLengthRange)), forKey: underlineLengthKey)
  }

  static func reset(in store: UserDefaults = defaults) {
    for key in allLocalKeys {
      store.removeObject(forKey: key)
    }
  }

  private static func optionalCGFloat(forKey key: String, in store: UserDefaults) -> CGFloat? {
    guard let number = store.object(forKey: key) as? NSNumber else { return nil }
    let value = CGFloat(number.doubleValue)
    return value.isFinite ? value : nil
  }
}
