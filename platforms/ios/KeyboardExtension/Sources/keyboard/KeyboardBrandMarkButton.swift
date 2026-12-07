import UIKit

/// 工具栏左上角功能入口按钮：使用 SF Symbol `command` 图标，与工具栏其他图标保持一致的配色、缩放与激活态胶囊底托。
/// 图像覆盖整个按钮，透明边缘保留整格系统键盘点击范围，按压仅在图像内部缩放（不对 `imageView` 做 transform）。
final class KeyboardBrandMarkButton: UIButton {
  static let discSide: CGFloat = 36
  static let markSide: CGFloat = 24
  static let symbolName = "command"
  static let pressScale: CGFloat = 0.92
  private static let disabledAlpha: CGFloat = 0.4

  private var renderedSize = CGSize.zero
  private var renderedDark: Bool?
  private var renderedActive: Bool?
  private var renderedSkinID: String?
  private var renderedSelectionConfig: CandidateSelectionConfiguration?
  private var skin = KeyboardTheme.current
  private var selectionConfig: CandidateSelectionConfiguration = .default
  var contentScaleBaseline: CGFloat = KeyboardViewController.topRowMinimumHeight {
    didSet {
      guard abs(contentScaleBaseline - oldValue) > 0.01 else { return }
      renderIfNeeded(force: true)
    }
  }
  var verticalOpticalOffset: CGFloat = 0 {
    didSet {
      guard abs(verticalOpticalOffset - oldValue) > 0.01 else { return }
      renderIfNeeded(force: true)
    }
  }

  var isActive = false {
    didSet {
      guard isActive != oldValue else { return }
      accessibilityTraits = isActive ? [.button, .selected] : .button
      renderIfNeeded(force: true)
    }
  }

  override init(frame: CGRect) {
    super.init(frame: frame)
    backgroundColor = .clear
    accessibilityLabel = "功能"
    accessibilityTraits = .button
    registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (button: KeyboardBrandMarkButton, _: UITraitCollection) in
      button.renderIfNeeded(force: true)
    }
    apply(skin: KeyboardTheme.current)
    imageView?.accessibilityIdentifier = "keyboardBrandIcon"
  }

  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  /// 换皮肤、明暗变化或候选选中样式变更时同步重绘 `command` 图标与激活态底托。
  func apply(skin: KeyboardTheme, selectionConfig: CandidateSelectionConfiguration? = nil) {
    self.skin = skin
    if let selectionConfig {
      self.selectionConfig = selectionConfig
    }
    renderIfNeeded(force: true)
  }

  override var isEnabled: Bool {
    didSet {
      alpha = isEnabled ? 1 : Self.disabledAlpha
    }
  }

  override func didMoveToWindow() {
    super.didMoveToWindow()
    if window == nil {
      imageView?.resetKeyboardPressAnimationAfterWindowRemoval()
    } else {
      renderIfNeeded(force: false)
    }
  }

  override func layoutSubviews() {
    super.layoutSubviews()
    if bounds.width > 0, bounds.height > 0, renderedSize != bounds.size {
      renderIfNeeded(force: true)
      super.layoutSubviews()
    }
  }

  private func renderIfNeeded(force: Bool) {
    let size = bounds.width > 0 && bounds.height > 0 ? bounds.size : CGSize(width: Self.discSide, height: Self.discSide)
    let isDark = traitCollection.userInterfaceStyle == .dark
    guard force || renderedSize != size || renderedDark != isDark
            || renderedActive != isActive || renderedSkinID != skin.id
            || renderedSelectionConfig != selectionConfig else { return }
    renderMark(size: size, isDark: isDark)
  }

  /// 图像覆盖整个按钮，SF Symbol `command` 居中绘制，透明部分保留整格点击范围。
  private func renderMark(size: CGSize, isDark: Bool) {
    let syncSelection = selectionConfig.syncToolbarSelection
    let selectionTint = CandidateSelectionRenderer.tintColor(config: selectionConfig, skin: skin)
      .resolvedColor(with: traitCollection)
    let foreground: UIColor
    if isActive {
      if syncSelection {
        foreground = (selectionConfig.style == .text ? selectionTint : skin.keyForeground)
          .resolvedColor(with: traitCollection)
      } else {
        foreground = skin.accent.resolvedColor(with: traitCollection)
      }
    } else {
      foreground = skin.secondary.resolvedColor(with: traitCollection)
    }
    let activePadFill = skin.toolbarActiveBackground.resolvedColor(with: traitCollection)
    let activePadBorder = skin.calloutBorder.resolvedColor(with: traitCollection)
    let usesGlassPill = (skin.isNative || skin.isIBoard) && SystemKeyboardTokens.drawsLiquidGlassKeyboard
    let displayScale = traitCollection.displayScale > 0 ? traitCollection.displayScale : max(UIScreen.main.scale, 2.0)

    func glyph(scale: CGFloat) -> UIImage {
      let rowScale = KeyboardToolbarButton.contentScale(rowHeight: size.height, baseline: contentScaleBaseline)
      let padBase = usesGlassPill ? KeyboardToolbarButton.nativeGlassPadSide : KeyboardToolbarButton.padSide
      let padSide = min(padBase * rowScale, size.width, size.height) * scale
      let symbolSide = min(Self.markSide * rowScale, size.width, size.height) * scale
      let symbolConfig = UIImage.SymbolConfiguration(pointSize: symbolSide * 0.86, weight: .medium)
      let symbol = UIImage(systemName: Self.symbolName, withConfiguration: symbolConfig)?
        .withTintColor(foreground, renderingMode: .alwaysOriginal)

      return UIGraphicsImageRenderer(size: size).image { _ in
        if isActive {
          let padY = max(0, min(size.height - padSide, (size.height - padSide) / 2 + verticalOpticalOffset))
          let padRect = CGRect(
            x: (size.width - padSide) / 2,
            y: padY,
            width: padSide,
            height: padSide
          )
          if syncSelection {
            switch selectionConfig.style {
            case .text:
              break
            case .capsule:
              let nominal = selectionConfig.nominalCornerRadius(skinDefault: CandidateSelectionConfiguration.defaultCornerRadius)
              let radius = min(nominal, padSide / 2)
              let padPath = UIBezierPath(roundedRect: padRect, cornerRadius: radius)
              let fill: UIColor = selectionConfig.capsuleColorMode == .key
                ? CandidateSelectionRenderer.capsuleKeyBackground(for: skin).resolvedColor(with: traitCollection)
                : selectionTint.withAlphaComponent(CandidateSelectionConfiguration.capsuleTintAlpha)
              fill.setFill()
              padPath.fill()
            case .outline:
              let nominal = selectionConfig.nominalCornerRadius(skinDefault: CandidateSelectionConfiguration.defaultCornerRadius)
              let radius = min(nominal, padSide / 2)
              let lineWidth = selectionConfig.clampedLineWidth(for: .outline)
              if lineWidth > 0 {
                let insetRect = padRect.insetBy(dx: lineWidth * 0.5, dy: lineWidth * 0.5)
                let padPath = UIBezierPath(roundedRect: insetRect, cornerRadius: max(0, radius - lineWidth * 0.5))
                selectionTint.setStroke()
                padPath.lineWidth = lineWidth
                padPath.stroke()
              }
            case .underline, .rope:
              let rawH = selectionConfig.resolvedLineMarkerHeight(for: selectionConfig.style)
              let barH = selectionConfig.style == .rope ? min(rawH, 6.0) : min(rawH, 4.0)
              let barW = max(min(padSide * selectionConfig.clampedUnderlineLength * 0.72, max(size.width - 6, barH)), barH)
              let barY = min(max(size.height - barH - 1.0, 0), padRect.maxY - barH)
              let barRect = CGRect(x: (size.width - barW) * 0.5, y: barY, width: barW, height: barH)
              if selectionConfig.style == .rope,
                 let rope = CandidateRopeRenderer.image(size: barRect.size, color: selectionTint, scale: displayScale) {
                rope.draw(in: barRect)
              } else {
                let linePath = UIBezierPath(roundedRect: barRect, cornerRadius: barH * 0.5)
                selectionTint.setFill()
                linePath.fill()
              }
            }
          } else {
            let radius = usesGlassPill ? padSide / 2 : min(KeyboardToolbarButton.padRadius * rowScale, padSide / 2)
            let padPath = UIBezierPath(roundedRect: padRect, cornerRadius: radius)
            activePadFill.setFill()
            padPath.fill()
            if usesGlassPill {
              activePadBorder.setStroke()
              padPath.lineWidth = 0.5
              padPath.stroke()
            }
          }
        }
        if let symbol {
          let imageSize = symbol.size
          let fit = min(1, symbolSide / max(imageSize.width, imageSize.height, 1))
          let drawW = imageSize.width * fit
          let drawH = imageSize.height * fit
          let drawY = max(0, min(size.height - drawH, (size.height - drawH) / 2 + verticalOpticalOffset))
          let drawRect = CGRect(
            x: (size.width - drawW) / 2,
            y: drawY,
            width: drawW,
            height: drawH
          )
          symbol.draw(in: drawRect)
        }
      }.withRenderingMode(.alwaysOriginal)
    }

    renderedSize = size
    renderedDark = isDark
    renderedActive = isActive
    renderedSkinID = skin.id
    renderedSelectionConfig = selectionConfig
    let normal = glyph(scale: 1)
    setImage(normal, for: .normal)
    setImage(normal, for: .disabled)
    setImage(glyph(scale: Self.pressScale), for: .highlighted)
  }
}
