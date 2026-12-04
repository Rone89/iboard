import CoreGraphics
import Foundation
import UIKit

/// 首位候选词的标识样式，与 Y 键盘 Build 25「首位候选标识」五种样式逐项对齐。
enum CandidateSelectionStyle: String, CaseIterable, Hashable, Sendable {
  /// 仅用标识颜色突出首位候选文字，不绘制底层标识图形。
  case text
  /// 在首位候选文字下方绘制圆头下划线。
  case underline
  /// 在首位候选文字下方绘制双股正弦交织立体高光绞绳（与 Y 键盘 Build 25 `rope` 同源）。
  case rope
  /// 在首位候选文字下方绘制圆角底色胶囊（按键颜色或 22% 标识色）。
  case capsule
  /// 在首位候选文字周围绘制圆角描边框。
  case outline

  var title: String {
    switch self {
    case .text: return "文字颜色"
    case .underline: return "下划线"
    case .rope: return "绞绳下划线"
    case .capsule: return "圆角底色"
    case .outline: return "描边"
    }
  }

  /// 是否需要在底层绘制独立的标识图形视图。
  var showsMarker: Bool {
    self != .text
  }

  /// 是否属于底边线型标识（普通下划线或绞绳下划线）。
  var isLineStyle: Bool {
    self == .underline || self == .rope
  }

  /// 是否显示「标识圆角」滑块。
  var showsCornerRadius: Bool {
    self == .capsule || self == .outline
  }

  /// 是否显示「标识上下内距」滑块。
  var showsVerticalInset: Bool {
    self == .capsule || self == .outline
  }

  /// 是否显示线宽滑块（下划线粗细 / 绞绳粗细 / 标识描边宽）。
  var showsLineWidth: Bool {
    self == .underline || self == .rope || self == .outline
  }

  /// 是否显示「下划线长度」滑块。
  var showsUnderlineLength: Bool {
    self == .underline || self == .rope
  }

  /// 是否显示「圆角底色的颜色」选项。
  var showsCapsuleColorMode: Bool {
    self == .capsule
  }

  var lineWidthTitle: String {
    switch self {
    case .underline: return "下划线粗细"
    case .rope: return "绞绳粗细"
    case .outline, .text, .capsule: return "标识描边宽"
    }
  }

  var lineWidthRange: ClosedRange<Double> {
    isLineStyle ? 1.0...8.0 : 0.0...8.0
  }
}

/// 候选栏相邻候选词之间的隔断样式，与 Y 键盘 Build 25 `CandidateDivider` 对齐。
enum CandidateDividerStyle: String, CaseIterable, Hashable, Sendable {
  /// 不绘制隔断。
  case none
  /// 在候选词之间绘制细竖线。
  case line
  /// 在候选词之间绘制小圆点。
  case dot

  var title: String {
    switch self {
    case .none: return "无"
    case .line: return "竖线"
    case .dot: return "圆点"
    }
  }

  static let infoText = "在候选栏相邻候选词之间绘制竖线或圆点隔断，靠近首选胶囊或描边时自动避让。"
}

/// 面向设置页的一键可视化风格预设：保留用户自定义颜色与隔断等偏好，仅切换核心选中风格与对应经典比例。
enum CandidateSelectionPreset: String, CaseIterable, Identifiable, Sendable {
  case keyCapsule
  case tintCapsule
  case ropeUnderline
  case underline
  case outline
  case textTint

  var id: String { rawValue }

  var title: String {
    switch self {
    case .keyCapsule: return "按键胶囊"
    case .tintCapsule: return "柔色胶囊"
    case .ropeUnderline: return "绞绳下划线"
    case .underline: return "经典下划线"
    case .outline: return "精致描边"
    case .textTint: return "纯文字高亮"
    }
  }

  func matches(_ config: CandidateSelectionConfiguration) -> Bool {
    switch self {
    case .keyCapsule:
      return config.style == .capsule && config.capsuleColorMode == .key
    case .tintCapsule:
      return config.style == .capsule && config.capsuleColorMode == .tint
    case .ropeUnderline:
      return config.style == .rope
    case .underline:
      return config.style == .underline
    case .outline:
      return config.style == .outline
    case .textTint:
      return config.style == .text
    }
  }

  func apply(to config: inout CandidateSelectionConfiguration) {
    switch self {
    case .keyCapsule:
      config.style = .capsule
      config.capsuleColorMode = .key
      config.cornerRadius = nil
      config.markerWidth = .cell
    case .tintCapsule:
      config.style = .capsule
      config.capsuleColorMode = .tint
      config.cornerRadius = 10.0
      config.markerWidth = .cell
    case .ropeUnderline:
      config.style = .rope
      config.lineWidth = 2.0
      config.underlineLength = 0.72
      config.markerWidth = .text
    case .underline:
      config.style = .underline
      config.lineWidth = 2.5
      config.underlineLength = 0.68
      config.markerWidth = .text
    case .outline:
      config.style = .outline
      config.lineWidth = 1.5
      config.cornerRadius = CandidateSelectionConfiguration.defaultCornerRadius
      config.markerWidth = .cell
    case .textTint:
      config.style = .text
    }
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

/// 1:1 复刻 Y 键盘 Build 25（`sub_100c0f544` → `sub_100c0a5b8`）绞绳下划线渲染器，供键盘扩展与设置页预览共用。
enum CandidateRopeRenderer {
  /// 绘制双股相位差 π 交织正弦绳，每条主色描边（0.95 / 0.62 透明度）上方偏移 `-0.2 × 线宽` 叠加 0.32 白色立体高光脊线。
  static func image(size: CGSize, color: UIColor, scale: CGFloat) -> UIImage? {
    guard size.width > 0.5, size.height > 0.5 else { return nil }
    let format = UIGraphicsImageRendererFormat()
    format.scale = max(scale, 1.0)
    format.opaque = false
    let renderer = UIGraphicsImageRenderer(size: size, format: format)
    return renderer.image { context in
      let ctx = context.cgContext
      ctx.setLineCap(.round)
      ctx.setLineJoin(.round)
      let width = size.width
      let height = size.height
      let strandWidth = max(height * 0.32, 0.8)
      let amplitude = max((height - strandWidth) * 0.42, 0.4)
      let wavelength = max(height * 2.4, 5.0)
      let startX = strandWidth * 0.5
      let endX = width - startX
      let midY = height * 0.5
      let highlightOffsetY = -0.2 * strandWidth
      let highlightWidth = max(strandWidth * 0.24, 0.35)
      let step: CGFloat = 0.35
      let passes: [(phase: CGFloat, alpha: CGFloat)] = [
        (0.0, 0.95),
        (.pi, 0.62),
      ]
      for pass in passes {
        let path = CGMutablePath()
        if startX <= endX {
          var x = startX
          var isFirst = true
          while x <= endX {
            let y = midY + sin((2.0 * .pi * x) / wavelength + pass.phase) * amplitude
            if isFirst {
              path.move(to: CGPoint(x: x, y: y))
              isFirst = false
            } else {
              path.addLine(to: CGPoint(x: x, y: y))
            }
            x += step
          }
        }
        ctx.addPath(path)
        ctx.setStrokeColor(color.withAlphaComponent(pass.alpha).cgColor)
        ctx.setLineWidth(strandWidth)
        ctx.strokePath()

        ctx.saveGState()
        ctx.translateBy(x: 0, y: highlightOffsetY)
        ctx.addPath(path)
        ctx.setStrokeColor(UIColor.white.withAlphaComponent(0.32).cgColor)
        ctx.setLineWidth(highlightWidth)
        ctx.strokePath()
        ctx.restoreGState()
      }
    }
  }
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
  static let defaultDividerStyle: CandidateDividerStyle = .none
  static let defaultGlossInsideMarker: Bool = true
  static let defaultSyncToolbarSelection: Bool = false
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
  /// 相邻候选词之间的隔断样式（无 / 竖线 / 圆点）。
  var dividerStyle: CandidateDividerStyle = Self.defaultDividerStyle
  /// 带释义/译文的多行候选下，首选标识是否一并包住译文（`true`：底色里面；`false`：底色外面，仅包住主词）。
  var glossInsideMarker: Bool = Self.defaultGlossInsideMarker
  /// 工具栏激活图标是否跟随首位候选标识样式（底色/描边在图标后方，下划线/绞绳在图标下方，文字颜色着图标色）。
  var syncToolbarSelection: Bool = Self.defaultSyncToolbarSelection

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

  /// 按当前样式夹紧线宽（下划线与绞绳最小 `1pt`，描边允许 `0pt`）。
  func clampedLineWidth(for style: CandidateSelectionStyle? = nil) -> CGFloat {
    let target = style ?? self.style
    let range = target.isLineStyle ? Self.underlineLineWidthRange : Self.outlineLineWidthRange
    return Self.clamp(lineWidth, to: range)
  }

  /// 计算底边线型标识（普通下划线 / 绞绳下划线）的物理绘制高度（与 Y 键盘 `sub_100bfd028` 一致）。
  func resolvedLineMarkerHeight(for style: CandidateSelectionStyle? = nil) -> CGFloat {
    let target = style ?? self.style
    let width = clampedLineWidth(for: target)
    return target == .rope ? max(width * 2.0, 3.0) : max(width, 1.0)
  }

  /// 夹紧到 `0.2...1.0` 的下划线/绞绳长度比例。
  var clampedUnderlineLength: CGFloat {
    Self.clamp(underlineLength, to: Self.underlineLengthRange)
  }

  /// 未夹紧到图形尺寸前的名义圆角值（供设置页滑块与样式传递使用）。
  func nominalCornerRadius(skinDefault: CGFloat) -> CGFloat {
    switch style {
    case .text:
      return 0
    case .underline, .rope:
      return resolvedLineMarkerHeight(for: style) * 0.5
    case .capsule:
      return Self.clamp(cornerRadius ?? skinDefault, to: Self.cornerRadiusRange)
    case .outline:
      return Self.clamp(cornerRadius ?? Self.defaultCornerRadius, to: Self.cornerRadiusRange)
    }
  }

  /// 结合实际图形尺寸夹紧后的圆角半径，保证大圆角（最高 `40pt`）自动收缩为标准全胶囊。
  func resolvedCornerRadius(for size: CGSize, skinDefault: CGFloat) -> CGFloat {
    let nominal = nominalCornerRadius(skinDefault: skinDefault)
    if style.isLineStyle {
      return size.height > 0 ? size.height * 0.5 : nominal
    }
    let maxRadius = min(size.width, size.height) * 0.5
    return maxRadius > 0 ? min(nominal, maxRadius) : nominal
  }

  /// 计算首位候选标识在候选滚动容器中的精确几何矩形；「文字颜色」模式无底层图形，返回 `nil`。
  ///
  /// 公式逐项对齐 Y 键盘 Build 25（`sub_100bfd028` 与 `0x1004d23f8`）：
  /// - 水平：`cell` 两侧各精修内缩 `2pt`，`text` 为 `min(textWidth + 2 * horizontalInset, cellFrame.width)` 并水平居中；
  /// - 垂直：单行先按基准栏高扣减 `2 * verticalInset` 再夹紧至 `cellFrame.height - 4`；多行带释义按 `glossInsideMarker` 决定包住整块或仅包住顶部主词行；
  /// - 下划线：`barH = max(lineWidth, 1)`，绞绳下划线：`barH = max(lineWidth * 2, 3)`，`barW = max(baseWidth * underlineLength, barH)`。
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
    // 带释义且选用「底色外面」时，把标识限定在顶部主词区域，让下方释义行留在标识外侧。
    let glossOutsidePrimaryHeight: CGFloat = {
      let reservedGlossHeight = CGFloat(max(glossLines, 1)) * 13.0 + 4.0
      return min(max(cellFrame.height - reservedGlossHeight, 22.0), maxAvailableHeight)
    }()

    if style.isLineStyle {
      let barH = resolvedLineMarkerHeight(for: style)
      let barW = min(max(baseWidth * clampedUnderlineLength, barH), cellFrame.width)
      let barX = baseX + (baseWidth - barW) * 0.5
      let rawBarY: CGFloat
      if glossLines > 0 && !glossInsideMarker {
        rawBarY = cellFrame.minY + glossOutsidePrimaryHeight - barH * 0.5
      } else {
        rawBarY = cellFrame.minY + (cellFrame.height + effectiveHeight) * 0.5 - 2.0 + (glossLines > 0 ? 0 : opticalOffset)
      }
      let barY = min(max(rawBarY, cellFrame.minY), max(cellFrame.minY, cellFrame.maxY - barH))
      return CGRect(x: barX, y: barY, width: barW, height: barH)
    }

    let boxHeight: CGFloat
    let boxY: CGFloat
    if glossLines > 0 {
      if glossInsideMarker {
        // 「底色里面」：完整包裹主词与释义行，垂直内距限制在安全范围内避免裁切文字。
        let appliedInset = min(safeVerticalInset, max((cellFrame.height - 24.0) * 0.5, 0.0))
        boxHeight = max(cellFrame.height - 2.0 * appliedInset, 2.0)
        boxY = cellFrame.minY + (cellFrame.height - boxHeight) * 0.5
      } else {
        // 「底色外面」：仅包裹顶部主词行，下方译文/释义留在选中框外侧。
        let appliedInset = min(safeVerticalInset * 0.5, 2.0)
        boxHeight = max(glossOutsidePrimaryHeight - appliedInset, 20.0)
        boxY = cellFrame.minY + max(1.0, appliedInset)
      }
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
  static let dividerStyleKey = "msime.ios.candidateSelection.dividerStyle"
  static let glossInsideMarkerKey = "msime.ios.candidateSelection.glossInsideMarker"
  static let syncToolbarSelectionKey = "msime.ios.candidateSelection.syncToolbarSelection"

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
    dividerStyleKey,
    glossInsideMarkerKey,
    syncToolbarSelectionKey,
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

  static func parseDividerStyle(_ raw: String?) -> CandidateDividerStyle {
    guard let raw, let parsed = CandidateDividerStyle(rawValue: raw) else {
      return CandidateSelectionConfiguration.defaultDividerStyle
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
    let dividerStyle = parseDividerStyle(store.string(forKey: dividerStyleKey))
    let glossInsideMarker = store.object(forKey: glossInsideMarkerKey) as? Bool
      ?? CandidateSelectionConfiguration.defaultGlossInsideMarker
    let syncToolbarSelection = store.object(forKey: syncToolbarSelectionKey) as? Bool
      ?? CandidateSelectionConfiguration.defaultSyncToolbarSelection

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
      underlineLength: underlineLength,
      dividerStyle: dividerStyle,
      glossInsideMarker: glossInsideMarker,
      syncToolbarSelection: syncToolbarSelection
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
    store.set(config.dividerStyle.rawValue, forKey: dividerStyleKey)
    store.set(config.glossInsideMarker, forKey: glossInsideMarkerKey)
    store.set(config.syncToolbarSelection, forKey: syncToolbarSelectionKey)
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

/// 候选拼音（九键顶部已选定拼音气泡与当前选中候选拼音）的独立选中效果配置。
///
/// 出厂默认 `followsCandidate = true`（自动沿用「首位候选标识」）；
/// 关闭跟随后，由本结构体中的独立样式、颜色、圆角、线宽与下划线长度参数生成完整配置并驱动 `NineKeyStripSpellingBar`。
struct SpellingSelectionConfiguration: Equatable, Hashable, Sendable {
  static let defaultFollowsCandidate = true
  static let `default` = SpellingSelectionConfiguration()

  /// 是否跟随候选词的「首位候选标识」设置；为 `false` 时使用下方独立配置。
  var followsCandidate: Bool = Self.defaultFollowsCandidate
  var style: CandidateSelectionStyle = CandidateSelectionConfiguration.defaultStyle
  /// 独立自定义标识颜色（`#RRGGBB`）；为 `nil` 时跟随当前皮肤主题强调色。
  var colorHex: String? = nil
  var capsuleColorMode: CandidateCapsuleColorMode = CandidateSelectionConfiguration.defaultCapsuleColorMode
  /// 独立圆角；为 `nil` 时跟随默认圆角（`8pt`）。
  var cornerRadius: CGFloat? = nil
  var lineWidth: CGFloat = CandidateSelectionConfiguration.defaultLineWidth
  var underlineLength: CGFloat = CandidateSelectionConfiguration.defaultUnderlineLength

  /// 当前独立样式下标识颜色是否直接参与着色。
  var usesSelectionColor: Bool {
    style != .capsule || capsuleColorMode == .tint
  }

  /// 解析独立自定义标识颜色；未设置或非法时返回 `nil`。
  var resolvedCustomColor: UIColor? {
    ThemeColor.parse(colorHex)
  }

  /// 按当前样式夹紧线宽（普通下划线与绞绳最小 `1pt`，描边允许 `0pt`）。
  func clampedLineWidth(for targetStyle: CandidateSelectionStyle? = nil) -> CGFloat {
    let target = targetStyle ?? style
    let range = target.isLineStyle
      ? CandidateSelectionConfiguration.underlineLineWidthRange
      : CandidateSelectionConfiguration.outlineLineWidthRange
    return CandidateSelectionConfiguration.clamp(lineWidth, to: range)
  }

  /// 夹紧到 `0.2...1.0` 的下划线/绞绳长度比例。
  var clampedUnderlineLength: CGFloat {
    CandidateSelectionConfiguration.clamp(underlineLength, to: CandidateSelectionConfiguration.underlineLengthRange)
  }

  /// 转为临时 `CandidateSelectionConfiguration` 以便复用预设匹配与渲染逻辑。
  var asSelectionConfiguration: CandidateSelectionConfiguration {
    var config = CandidateSelectionConfiguration.default
    config.style = style
    config.colorHex = colorHex
    config.capsuleColorMode = capsuleColorMode
    config.cornerRadius = cornerRadius
    config.lineWidth = lineWidth
    config.underlineLength = underlineLength
    return config
  }

  /// 是否尚未自定义任何独立样式字段（用于首次开启独立设置时从当前候选词平滑继承起点）。
  var hasDefaultVisualValues: Bool {
    style == CandidateSelectionConfiguration.defaultStyle
      && colorHex == nil
      && capsuleColorMode == CandidateSelectionConfiguration.defaultCapsuleColorMode
      && cornerRadius == nil
      && abs(lineWidth - CandidateSelectionConfiguration.defaultLineWidth) < 0.001
      && abs(underlineLength - CandidateSelectionConfiguration.defaultUnderlineLength) < 0.001
  }

  /// 将独立配置与候选词基础配置合并：开启跟随时直接返回候选词配置，独立模式下覆盖拼音条用到的全部视觉字段。
  func resolvedConfiguration(fallback candidateConfig: CandidateSelectionConfiguration) -> CandidateSelectionConfiguration {
    guard !followsCandidate else { return candidateConfig }
    var resolved = candidateConfig
    resolved.style = style
    resolved.colorHex = colorHex
    resolved.capsuleColorMode = capsuleColorMode
    resolved.cornerRadius = cornerRadius
    resolved.lineWidth = lineWidth
    resolved.underlineLength = underlineLength
    return resolved
  }

  /// 从候选词配置复制一份视觉起点（不改 `followsCandidate`）。
  mutating func seed(from candidateConfig: CandidateSelectionConfiguration) {
    style = candidateConfig.style
    colorHex = candidateConfig.colorHex
    capsuleColorMode = candidateConfig.capsuleColorMode
    cornerRadius = candidateConfig.cornerRadius
    lineWidth = candidateConfig.lineWidth
    underlineLength = candidateConfig.underlineLength
  }

  /// 应用一款可视化预设，保留独立自定义颜色。
  mutating func applyPreset(_ preset: CandidateSelectionPreset) {
    var draft = asSelectionConfiguration
    preset.apply(to: &draft)
    style = draft.style
    capsuleColorMode = draft.capsuleColorMode
    cornerRadius = draft.cornerRadius
    lineWidth = draft.lineWidth
    underlineLength = draft.underlineLength
  }
}

/// 候选拼音选中效果的 App Group 持久化入口（由设置页写入、键盘扩展在 `viewWillAppear` 读取）。
enum SpellingSelectionPreference {
  static let followsCandidateKey = "spellingSelection.followsCandidate"
  static let styleKey = "spellingSelection.style"
  static let colorHexKey = "spellingSelection.colorHex"
  static let capsuleColorModeKey = "spellingSelection.capsuleColorMode"
  static let cornerRadiusKey = "spellingSelection.cornerRadius"
  static let lineWidthKey = "spellingSelection.lineWidth"
  static let underlineLengthKey = "spellingSelection.underlineLength"

  static let allLocalKeys: [String] = [
    followsCandidateKey,
    styleKey,
    colorHexKey,
    capsuleColorModeKey,
    cornerRadiusKey,
    lineWidthKey,
    underlineLengthKey,
  ]

  static var defaults: UserDefaults {
    InputSchemePreference.appGroupDefaults
  }

  static var current: SpellingSelectionConfiguration {
    get { load(from: defaults) }
    set { save(newValue, to: defaults) }
  }

  static func resolved(
    candidateConfig: CandidateSelectionConfiguration,
    in store: UserDefaults = defaults
  ) -> CandidateSelectionConfiguration {
    load(from: store).resolvedConfiguration(fallback: candidateConfig)
  }

  static func load(from store: UserDefaults = defaults) -> SpellingSelectionConfiguration {
    let followsCandidate = store.object(forKey: followsCandidateKey) as? Bool
      ?? SpellingSelectionConfiguration.defaultFollowsCandidate
    let style = CandidateSelectionPreference.parseStyle(store.string(forKey: styleKey))
    let colorHex = CandidateSelectionPreference.sanitizeColorHex(store.string(forKey: colorHexKey))
    let capsuleColorMode = CandidateSelectionPreference.parseCapsuleColorMode(store.string(forKey: capsuleColorModeKey))
    let cornerRadius = optionalCGFloat(forKey: cornerRadiusKey, in: store)
      .map { CandidateSelectionConfiguration.clamp($0, to: CandidateSelectionConfiguration.cornerRadiusRange) }
    let lineWidth = optionalCGFloat(forKey: lineWidthKey, in: store)
      .map { CandidateSelectionConfiguration.clamp($0, to: CandidateSelectionConfiguration.outlineLineWidthRange) }
      ?? CandidateSelectionConfiguration.defaultLineWidth
    let underlineLength = optionalCGFloat(forKey: underlineLengthKey, in: store)
      .map { CandidateSelectionConfiguration.clamp($0, to: CandidateSelectionConfiguration.underlineLengthRange) }
      ?? CandidateSelectionConfiguration.defaultUnderlineLength

    return SpellingSelectionConfiguration(
      followsCandidate: followsCandidate,
      style: style,
      colorHex: colorHex,
      capsuleColorMode: capsuleColorMode,
      cornerRadius: cornerRadius,
      lineWidth: lineWidth,
      underlineLength: underlineLength
    )
  }

  static func save(_ config: SpellingSelectionConfiguration, to store: UserDefaults = defaults) {
    store.set(config.followsCandidate, forKey: followsCandidateKey)
    store.set(config.style.rawValue, forKey: styleKey)
    if let sanitized = CandidateSelectionPreference.sanitizeColorHex(config.colorHex) {
      store.set(sanitized, forKey: colorHexKey)
    } else {
      store.removeObject(forKey: colorHexKey)
    }
    store.set(config.capsuleColorMode.rawValue, forKey: capsuleColorModeKey)
    if let cornerRadius = config.cornerRadius {
      store.set(
        Double(CandidateSelectionConfiguration.clamp(cornerRadius, to: CandidateSelectionConfiguration.cornerRadiusRange)),
        forKey: cornerRadiusKey
      )
    } else {
      store.removeObject(forKey: cornerRadiusKey)
    }
    store.set(
      Double(CandidateSelectionConfiguration.clamp(config.lineWidth, to: CandidateSelectionConfiguration.outlineLineWidthRange)),
      forKey: lineWidthKey
    )
    store.set(
      Double(CandidateSelectionConfiguration.clamp(config.underlineLength, to: CandidateSelectionConfiguration.underlineLengthRange)),
      forKey: underlineLengthKey
    )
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
