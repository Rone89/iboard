import UIKit

/// 键盘候选条首位候选标识的样式与几何解析辅助。
///
/// 将「文字颜色 / 下划线 / 圆角底色 / 描边」四种选中效果的着色与测量逻辑从 `KeyboardViewController` 拆出，
/// 既避免继续膨胀主控文件，也便于独立单元测试覆盖各种边界场景。
@MainActor
enum CandidateSelectionRenderer {
  /// 当前皮肤和配置下使用的标识主色（自定义标识颜色优先，否则回落到皮肤 `candidateAccent`）。
  static func tintColor(
    config: CandidateSelectionConfiguration,
    skin: KeyboardTheme
  ) -> UIColor {
    config.resolvedCustomColor ?? skin.candidateAccent
  }

  /// 计算单个候选按钮在键盘配色模式下的前景色。
  ///
  /// 与 Y 键盘规则对齐：
  /// - 仅在「文字颜色」模式下给首位候选文字着色；
  /// - 「下划线 / 圆角底色 / 描边」模式下首位候选保持常规候选字色（`skin.keyForeground`），次位及后续候选同样保持常规字色（不再因固定排位或九键最近记忆 `pinned` 染成蓝色）；
  /// - 双拼/触点纠错首选（`confidentCorrection`）与显式覆盖的 `candidatePalette?.selectedText` 保持既有优先级。
  static func foregroundColor(
    config: CandidateSelectionConfiguration,
    skin: KeyboardTheme,
    palette: CandidatePalette?,
    primarySelected: Bool,
    pinned: Bool = false,
    confidentCorrection: Bool
  ) -> UIColor {
    _ = pinned
    let accent = palette?.accent ?? (primarySelected ? skin.candidateAccent : skin.accent)
    let onSelectedFill = palette != nil && primarySelected
    if let palette, !palette.usesKeyboardStyle {
      if confidentCorrection {
        return (onSelectedFill ? palette.selectedText : nil) ?? accent
      }
      return (primarySelected ? palette.selectedText : nil) ?? palette.text
    }

    if primarySelected {
      if let selectedOverride = palette?.selectedText {
        return selectedOverride
      }
      if confidentCorrection {
        return accent
      }
      if config.style == .text {
        return tintColor(config: config, skin: skin)
      }
      // `iBoard` 光学胶囊模式使用高对比蓝宝石首选字色，与胶囊蓝宝石细边和底部 2pt 聚焦条形成同源焦点。
      if skin.isIBoard && config.style == .capsule && config.capsuleColorMode == .key {
        return tintColor(config: config, skin: skin)
      }
      return palette?.text ?? skin.keyForeground
    }

    if confidentCorrection {
      return accent
    }
    return palette?.text ?? skin.keyForeground
  }

  private static let darkGlassCapsuleFill = UIColor(white: 1.0, alpha: 0.28)
  private static let lightGlassCapsuleFill = UIColor.white
  private static let adaptiveGlassCapsuleFill = UIColor { traits in
    traits.userInterfaceStyle == .dark ? darkGlassCapsuleFill : lightGlassCapsuleFill
  }
  private static let darkGlassCapsuleShadow = UIColor.black.withAlphaComponent(0.16)
  private static let lightGlassCapsuleShadow = UIColor.black.withAlphaComponent(0.09)
  private static let adaptiveGlassCapsuleShadow = UIColor { traits in
    traits.userInterfaceStyle == .dark ? darkGlassCapsuleShadow : lightGlassCapsuleShadow
  }

  /// 「圆角底色 · 按键颜色」模式在系统液态玻璃 / 跟随系统底板上的键帽填充色：
  /// `iBoard` 使用同源光学键帽胶囊填充；原生深色下使用 28% 亮白磨砂叠加、浅色下使用纯白键帽底色；自定义/彩色皮肤直接沿用 `skin.keyBackground`。
  static func capsuleKeyBackground(for skin: KeyboardTheme) -> UIColor {
    if skin.isIBoard { return IBoardKeyboardTokens.candidateCapsuleBackground }
    guard skin.drawsNativeBackground else { return skin.keyBackground }
    switch skin.appearance {
    case .dark: return darkGlassCapsuleFill
    case .light: return lightGlassCapsuleFill
    default: return adaptiveGlassCapsuleFill
    }
  }

  /// 「圆角底色 · 按键颜色」模式在原生/`iBoard`/跟随系统底板上的轻键帽投影色（仅承载透明度，由 `CandidateSelectionPillView` 转为标准 `shadowOpacity`）。
  private static func capsuleKeyShadow(for skin: KeyboardTheme) -> UIColor? {
    if skin.isIBoard { return IBoardKeyboardTokens.candidateCapsuleShadowColor }
    guard skin.drawsNativeBackground else { return nil }
    switch skin.appearance {
    case .dark: return darkGlassCapsuleShadow
    case .light: return lightGlassCapsuleShadow
    default: return adaptiveGlassCapsuleShadow
    }
  }

  /// 计算键盘配色模式下独立选中框（`CandidateSelectionPillView`）的视觉样式。
  static func pillStyle(
    config: CandidateSelectionConfiguration,
    converting: Bool,
    skin: KeyboardTheme,
    fontSize: CGFloat
  ) -> CandidateSelectionPillView.Style {
    let skinDefaultRadius = CandidateSelectionConfiguration.defaultCornerRadius

    if converting {
      return CandidateSelectionPillView.Style(
        backgroundColor: skin.accent.withAlphaComponent(0.22),
        cornerRadius: skinDefaultRadius,
        borderWidth: 0,
        borderColor: nil,
        barColor: nil,
        barLayout: nil,
        barFontSize: fontSize
      )
    }

    let tint = tintColor(config: config, skin: skin)

    switch config.style {
    case .text:
      return .hidden
    case .underline:
      let barHeight = config.resolvedLineMarkerHeight(for: .underline)
      return CandidateSelectionPillView.Style(
        backgroundColor: tint,
        cornerRadius: barHeight * 0.5,
        borderWidth: 0,
        borderColor: nil,
        barColor: nil,
        barLayout: nil,
        barFontSize: fontSize
      )
    case .rope:
      let ropeHeight = config.resolvedLineMarkerHeight(for: .rope)
      return CandidateSelectionPillView.Style(
        backgroundColor: .clear,
        cornerRadius: ropeHeight * 0.5,
        borderWidth: 0,
        borderColor: nil,
        barColor: nil,
        barLayout: nil,
        barFontSize: fontSize,
        ropeColor: tint
      )
    case .capsule:
      switch config.capsuleColorMode {
      case .key:
        let shadow = capsuleKeyShadow(for: skin)
        let defaultRadius = skin.isIBoard ? IBoardKeyboardTokens.candidateCapsuleCornerRadius : skinDefaultRadius
        return CandidateSelectionPillView.Style(
          backgroundColor: capsuleKeyBackground(for: skin),
          cornerRadius: config.nominalCornerRadius(skinDefault: defaultRadius),
          borderWidth: skin.isIBoard ? IBoardKeyboardTokens.standardBorderWidth : 0,
          borderColor: skin.isIBoard ? IBoardKeyboardTokens.candidateCapsuleBorderColor : nil,
          barColor: nil,
          barLayout: nil,
          barFontSize: fontSize,
          shadowColor: shadow,
          shadowRadius: shadow != nil ? 1.5 : 0,
          shadowOffset: shadow != nil ? CGSize(width: 0, height: 1) : .zero,
          focusBarColor: skin.isIBoard ? tint : nil
        )
      case .tint:
        return CandidateSelectionPillView.Style(
          backgroundColor: tint.withAlphaComponent(CandidateSelectionConfiguration.capsuleTintAlpha),
          cornerRadius: config.nominalCornerRadius(skinDefault: skinDefaultRadius),
          borderWidth: 0,
          borderColor: nil,
          barColor: nil,
          barLayout: nil,
          barFontSize: fontSize
        )
      }
    case .outline:
      return CandidateSelectionPillView.Style(
        backgroundColor: .clear,
        cornerRadius: config.nominalCornerRadius(skinDefault: CandidateSelectionConfiguration.defaultCornerRadius),
        borderWidth: config.clampedLineWidth(for: .outline),
        borderColor: tint,
        barColor: nil,
        barLayout: nil,
        barFontSize: fontSize
      )
    }
  }

  /// 计算首位候选标识在 `candidateScrollView` 中的目标矩形；返回 `nil` 时隐藏标识视图。
  static func pillFrame(
    config: CandidateSelectionConfiguration,
    converting: Bool,
    button: KeyboardKeyButton,
    rawFrame: CGRect,
    barHeight: CGFloat,
    glossLineCount: Int,
    compactTopBar: Bool,
    fallbackFont: UIFont
  ) -> CGRect? {
    if converting {
      return compactConvertingFrame(
        for: button,
        rawFrame: rawFrame,
        barHeight: barHeight,
        glossLineCount: glossLineCount,
        compactTopBar: compactTopBar
      )
    }
    guard config.style.showsMarker else { return nil }
    let textWidth = config.markerWidth == .text
      ? measuredTextWidth(of: button, fallbackFont: fallbackFont)
      : rawFrame.width
    let opticalOffset: CGFloat = (compactTopBar && glossLineCount == 0)
      ? LokeyLayoutMetrics.compactTopBarOpticalOffset
      : 0
    return config.markerFrame(
      cellFrame: rawFrame,
      textWidth: textWidth,
      barHeight: barHeight,
      glossLines: glossLineCount,
      opticalOffset: opticalOffset
    )
  }

  /// 测量候选按钮内实际展示的主词文本宽度（多行带释义时取首行宽），供「跟随文字长度」模式使用。
  static func measuredTextWidth(of button: KeyboardKeyButton, fallbackFont: UIFont) -> CGFloat {
    if let attributed = button.configuration?.attributedTitle {
      let nsAttributed = NSAttributedString(attributed)
      let firstLine = firstLineAttributedString(nsAttributed)
      let width = ceil(firstLine.size().width)
      if width > 0.5 { return min(width, button.bounds.width > 0 ? button.bounds.width : width) }
    }
    if let title = button.configuration?.title ?? button.currentTitle ?? button.titleLabel?.text, !title.isEmpty {
      let firstLine = title.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? title
      let font = button.titleLabel?.font ?? fallbackFont
      let width = ceil((firstLine as NSString).size(withAttributes: [.font: font]).width)
      if width > 0.5 { return min(width, button.bounds.width > 0 ? button.bounds.width : width) }
    }
    if let labelWidth = button.titleLabel?.bounds.width, labelWidth > 0.5 {
      return min(labelWidth, button.bounds.width > 0 ? button.bounds.width : labelWidth)
    }
    return button.bounds.width
  }

  private static func firstLineAttributedString(_ source: NSAttributedString) -> NSAttributedString {
    let string = source.string as NSString
    let newline = string.range(of: "\n")
    guard newline.location != NSNotFound else { return source }
    return source.attributedSubstring(from: NSRange(location: 0, length: newline.location))
  }

  private static func compactConvertingFrame(
    for button: KeyboardKeyButton,
    rawFrame: CGRect,
    barHeight: CGFloat,
    glossLineCount: Int,
    compactTopBar: Bool
  ) -> CGRect {
    guard glossLineCount == 0, (button.titleLineCount ?? 1) <= 1 else {
      return rawFrame
    }
    let minVisualHeight = min(max(barHeight - 8.0, 20.0), max(30.0, rawFrame.height - 4.0))
    let intrinsicHeight = button.intrinsicContentSize.height
    let desiredHeight = max(minVisualHeight, intrinsicHeight.isFinite && intrinsicHeight > 0 ? ceil(intrinsicHeight) : 0)
    guard rawFrame.height > desiredHeight + 1 else { return rawFrame }
    let pillHeight = min(rawFrame.height - 2, desiredHeight)
    let optical = compactTopBar ? LokeyLayoutMetrics.compactTopBarOpticalOffset : 0
    let minY = rawFrame.minY + max(1, min(rawFrame.height - pillHeight - 1, (rawFrame.height - pillHeight) / 2 + optical))
    return CGRect(x: rawFrame.minX, y: minY, width: rawFrame.width, height: pillHeight)
  }
}
