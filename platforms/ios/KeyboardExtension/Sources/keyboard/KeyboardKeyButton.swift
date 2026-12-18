import UIKit

/// Animate the key itself without changing the stack view's layout or input timing.
final class KeyboardKeyButton: UIButton {
  var candidateGlossHold: CandidateStripGlossHold?
  override var accessibilityCustomActions: [UIAccessibilityCustomAction]? {
    get {
      if let candidateGlossHold { return candidateGlossHold.accessibilityActions() }
      return super.accessibilityCustomActions
    }
    set { super.accessibilityCustomActions = newValue }
  }

  static let glossColumns: CGFloat = 3

  static func glossColumnWidth(
    visible: CGFloat, spacing: CGFloat, insets: NSDirectionalEdgeInsets
  ) -> CGFloat {
    guard visible > 0 else { return 0 }
    return (visible - spacing * (glossColumns - 1)) / glossColumns
      - insets.leading - insets.trailing
  }

  /// 带释义的词块按内容取宽：候选字和最宽那行释义里更宽的那个，释义最多把词块撑到一栏（`column`，候选栏的三分之一），再长的释义由 `fittedGloss` 缩小或截断。原先带释义的词块一律至少一栏宽，「你好 / hello」这样的短候选也占去三分之一个候选栏。
  static func chipContentWidth(titleLine: CGFloat, glossLine: CGFloat, glossLines: Int, column: CGFloat) -> CGFloat {
    glossLines > 0 ? max(titleLine, min(glossLine, column)) : titleLine
  }

  static func chipWidth(
    titleLine: CGFloat, glossLine: CGFloat, glossLines: Int, column: CGFloat, insets: NSDirectionalEdgeInsets
  ) -> CGFloat {
    ceil(chipContentWidth(titleLine: titleLine, glossLine: glossLine, glossLines: glossLines, column: column)
      + insets.leading + insets.trailing)
  }

  static let minimumGlossFontSize: CGFloat = 9

  static func fittedGloss(_ text: String, font: UIFont, width: CGFloat) -> (text: String, font: UIFont) {
    func measure(_ value: String, _ candidateFont: UIFont) -> CGFloat {
      (value as NSString).size(withAttributes: [.font: candidateFont]).width
    }
    guard width > 0, !text.isEmpty else { return (text, font) }
    if measure(text, font) <= width { return (text, font) }
    var size = font.pointSize
    while size > minimumGlossFontSize {
      size = max(size - 0.5, minimumGlossFontSize)
      let smaller = font.withSize(size)
      if measure(text, smaller) <= width { return (text, smaller) }
    }
    // 整段在最小字号下也放不下：留下最长的、接上「…」还放得下的前缀（0 到少一个字符），连「…」都放不下时为空。按长度二分，每次只量一次。原来从末尾一个字一个字地删、每删一个量一次，单字候选的 Unihan 释义常要删掉几十个字符，每次按键每个词块都要量几十次。只记量过确实放得下的结果，所以字宽偶尔不随长度单调增长时也不会画出超宽的一行。
    let floorFont = font.withSize(minimumGlossFontSize)
    let characters = Array(text)
    var fitted = ""
    var low = 0
    var high = characters.count - 1
    while low <= high {
      let length = (low + high) / 2
      let shortened = String(characters[..<length]) + "…"
      if measure(shortened, floorFont) <= width {
        fitted = shortened
        low = length + 1
      } else {
        high = length - 1
      }
    }
    return (fitted, floorFont)
  }

  /// 按住按钮时给手指的反馈，取自设计稿的 `style-active` 规则。
  enum PressFeedback: Equatable {
    /// 按键：缩放到 .96、亮度降到 .86，亮度用叠在按键底色上的 .14 黑色画出。
    case key
    /// Lokey 风格按键：不缩放键帽（scale = 1），按下 0ms 瞬切至 Lokey 按下态配色（浅 `#DADDE4` / 深 `white 28%`）。
    case lokeyKey
    /// 只缩放，例如工具栏的 .92。
    case scale(CGFloat)
    /// 淡到这个不透明度，例如候选胶囊的 .6。
    case opacity(CGFloat)
    /// 把底色压暗到这个亮度，例如网格单元的 .88。
    case brightness(CGFloat)
  }

  /// 默认是按键的反馈；把这个按钮用作胶囊、工具栏项或网格单元的调用方各自选用自己的。
  var pressFeedback: PressFeedback = .key {
    didSet {
      guard pressFeedback != oldValue else { return }
      resetPressFeedback()
      updatePressFeedback()
    }
  }

  /// 需要立即反馈的按钮关闭过渡，默认保留原有动画。
  var animatesPressFeedback = true

  static let keyPressScale: CGFloat = 0.96
  /// 以这个透明度叠在底色上的黑色，看起来就是设计稿的 `brightness(.86)`。
  static let keyPressShade: CGFloat = 0.14
  static let pressDuration: TimeInterval = 0.06
  /// 极快盲打时键帽按下高亮的最小视觉保持时长（秒），参考 Y 键盘 `minimumFlash`：
  /// 仅延迟视觉复原、绝不延迟输入上屏与声振，避免 30ms 内抬手的轻点在屏幕上“一帧闪没”。
  static let minimumPressFlashDuration: TimeInterval = 0.055

  /// 计算松手时键帽视觉高亮还需补足的最小保持时长（秒）。
  static func remainingPressFlashDelay(
    pressBeganAt: CFTimeInterval,
    now: CFTimeInterval,
    minimumDuration: TimeInterval = minimumPressFlashDuration
  ) -> TimeInterval {
    guard pressBeganAt > 0, now.isFinite, minimumDuration > 0 else { return 0 }
    let elapsed = max(0, now - pressBeganAt)
    return max(0, minimumDuration - elapsed)
  }

  override var isHighlighted: Bool {
    didSet {
      guard isHighlighted != oldValue else { return }
      updatePressFeedback()
      updatePressPreview()
    }
  }

  private struct WeakKeyRef {
    weak var button: KeyboardKeyButton?
  }

  private struct RestingShadow {
    var color: CGColor?
    var opacity: Float
    var radius: CGFloat
    var offset: CGSize
  }

  /// 供单元测试校验按压遮罩、径向内高光与细边提亮图层的几何状态。
  var pressShadeLayerForTesting: CAShapeLayer? { pressShade }
  var pressGlowLayerForTesting: CAGradientLayer? { pressGlowLayer }
  var pressRimLayerForTesting: CAShapeLayer? { pressRimLayer }

  /// 根据当前键帽外观解析按下放大预览气泡的底座圆角：自定义表面读取设计圆角（胶囊按半高），否则取 configuration 圆角。
  var resolvedPressPreviewFootRadius: CGFloat {
    if let surface = configuration?.background.customView as? SkinKeySurfaceView {
      let design = surface.design.normalized
      if (design.keyShape ?? .rounded) == .capsule {
        return min(bounds.width, bounds.height) / 2
      }
      return max(CGFloat(design.cornerRadius) * surface.scale, 0)
    }
    return configuration?.background.cornerRadius ?? KeyPressPreviewView.bottomRadius
  }

  /// 生成与 `CALayer(.continuous)` 视觉一致的圆角投影路径：
  /// UIKit 的 `UIBezierPath(roundedRect:cornerRadius:)` 在 `cornerRadius > min(w, h) * 0.32` 时会退化为半高胶囊，
  /// 超过该阈值改用 `CGPath(roundedRect:cornerWidth:cornerHeight:transform:)` 保持真实圆角半径。
  static func roundedKeyShadowPath(in rect: CGRect, cornerRadius: CGFloat) -> CGPath {
    guard rect.width > 0, rect.height > 0 else { return CGPath(rect: rect, transform: nil) }
    let minSide = min(rect.width, rect.height)
    let clamped = max(min(cornerRadius, minSide / 2), 0)
    if clamped > minSide * 0.32 {
      return CGPath(roundedRect: rect, cornerWidth: clamped, cornerHeight: clamped, transform: nil)
    }
    return UIBezierPath(roundedRect: rect, cornerRadius: clamped).cgPath
  }

  /// 按住时叠在按键底色上的黑色/白色压暗提亮层。它是按钮的子图层，不属于 configuration 的背景，所以逐键改写背景的皮肤处理（`applyKeyboardSkin`）不会把它丢掉。
  private var pressShade: CAShapeLayer?
  private var appliedPressShadeRect = CGRect.zero
  private var appliedPressShadeRadius: CGFloat = -1
  /// 「玻璃微光」/「果冻弹润」/「空格轨道板」按需懒加载的径向内高光与细边提亮层（零常驻 Metal 纹理，用完归零透明度）。
  private var pressGlowLayer: CAGradientLayer?
  private var pressGlowMaskLayer: CAShapeLayer?
  private var pressRimLayer: CAShapeLayer?
  /// `.opacity` 调暗之前按钮的 alpha，松手时恢复。
  private var restingAlpha: CGFloat?
  /// 按钮静止态投影基准（由 `decorateKey` 经 `setRestingShadow` 写入，按压时动态收紧制造下沉纵深感）。
  private var restingShadow: RestingShadow?
  private var currentShadowCollapseFactor: CGFloat = 0
  /// 本次按压高亮起始时间（用于 `minimumPressFlashDuration` 视觉保底）。
  private var pressHighlightBeganAt: CFTimeInterval = 0
  private var pendingPressReleaseWork: DispatchWorkItem?
  /// 本次按压是否由真实触摸 `beginTracking` 触发（用于弹泡最小驻留同步，不改变程序化高亮切换的同步行为）。
  private var pressInitiatedByTouch = false
  /// 本次按压的归一化横向落点（`-1` 最左 ~ `+1` 最右），供空格偏心 3D 倾角与玻璃内高光中心定位。
  var pressNormalizedTouchX: CGFloat = 0
  /// 仅供单元测试显式开启弹泡最小驻留校验。
  var forcesMinimumPreviewHoldForTesting = false
  /// 当前是否处于视觉按压态及其规格（供组合变换与邻键微推互斥判定）。
  private var isVisuallyPressed = false
  private var currentPressedSpec: KeyboardPressTransformSpec?
  /// 当前图层是否应用了带透视 `m34` 的 3D 变换（避免与 `UIView.transform` 混用）。
  private var hasActive3DTransform = false
  /// 由相邻按键触发的横向微推偏移与来源键（弱引用防止快打连按互相覆盖）。
  private var neighborNudgeOffsetX: CGFloat = 0
  private weak var neighborNudgeSource: KeyboardKeyButton?
  private var nudgedNeighbors: [WeakKeyRef] = []

  /// 空格键是否正处于光标轨道板拖拽态（由 `KeyboardViewController.setSpaceCursorDimmed` 同步）。
  var isCursorTrackpadActive = false {
    didSet {
      guard isCursorTrackpadActive != oldValue else { return }
      applyCursorTrackpadVisuals(animated: window != nil && animatesPressFeedback)
    }
  }

  /// 更新按钮静止态投影参数（皮肤刷新时调用），若按键正处于按下状态则同步维持当前收紧比例。
  func setRestingShadow(color: CGColor?, opacity: Float, radius: CGFloat, offset: CGSize) {
    restingShadow = RestingShadow(color: color, opacity: opacity, radius: radius, offset: offset)
    layer.shadowColor = color
    layer.shadowOpacity = opacity
    if currentShadowCollapseFactor > 0, opacity > 0 {
      setShadowCollapse(currentShadowCollapseFactor, duration: 0)
    } else {
      layer.shadowRadius = radius
      layer.shadowOffset = offset
    }
  }

  /// 供测试与内部查询当前邻键横向偏移量。
  var activeNeighborNudgeOffsetX: CGFloat { neighborNudgeOffsetX }

  private func updatePressFeedback() {
    pendingPressReleaseWork?.cancel()
    pendingPressReleaseWork = nil
    let pressed = isHighlighted && isEnabled
    guard window != nil else {
      resetPressFeedback()
      return
    }
    let usesMinimumFlash = animatesPressFeedback && (pressFeedback == .key || pressFeedback == .lokeyKey)
    if pressed {
      pressHighlightBeganAt = usesMinimumFlash ? CACurrentMediaTime() : 0
      applyPressFeedbackVisuals(pressed: true)
      return
    }
    let remaining = usesMinimumFlash
      ? Self.remainingPressFlashDelay(pressBeganAt: pressHighlightBeganAt, now: CACurrentMediaTime())
      : 0
    pressHighlightBeganAt = 0
    if remaining > 0.002 {
      let work = DispatchWorkItem { [weak self] in
        guard let self, self.window != nil, !(self.isHighlighted && self.isEnabled) else { return }
        self.pendingPressReleaseWork = nil
        self.applyPressFeedbackVisuals(pressed: false)
      }
      pendingPressReleaseWork = work
      DispatchQueue.main.asyncAfter(deadline: .now() + remaining, execute: work)
    } else {
      applyPressFeedbackVisuals(pressed: false)
    }
  }

  private var isRaisedKeyMaterial: Bool {
    (configuration?.background.customView as? SkinKeySurfaceView)?.design.normalized.keyMaterial == .raised
  }

  private func applyPressFeedbackVisuals(pressed: Bool) {
    if pressFeedback == .key {
      let style = KeyboardFeedbackPreference.pressStyle(in: Self.sharedFeedbackDefaults)
      if pressed {
        let spec = KeyboardPressTransformSpec.resolve(
          style: style,
          keySize: bounds.size,
          role: pressSoundClass,
          normalizedTouchX: pressNormalizedTouchX,
          isRaisedMaterial: isRaisedKeyMaterial
        )
        isVisuallyPressed = true
        currentPressedSpec = spec
        applyComposedKeyTransform(duration: 0, damping: 1, velocity: 0)
        setPressShade(spec.shadeOpacity, duration: 0)
        setPressGlow(spec.glowOpacity, rimOpacity: spec.rimOpacity, duration: 0)
        setShadowCollapse(spec.shadowCollapseFactor, duration: 0)
        if style.supportsNeighborNudge,
           !sitsInScrollableContent,
           KeyboardFeedbackPreference.neighborNudgeEnabled(in: Self.sharedFeedbackDefaults) {
          applyNeighborNudges(style: style)
        }
      } else {
        let releaseSpec = currentPressedSpec ?? KeyboardPressTransformSpec.resolve(
          style: style,
          keySize: bounds.size,
          role: pressSoundClass,
          normalizedTouchX: 0,
          isRaisedMaterial: isRaisedKeyMaterial
        )
        isVisuallyPressed = false
        currentPressedSpec = nil
        pressNormalizedTouchX = 0
        clearNeighborNudges(releaseSpec: releaseSpec)
        if isCursorTrackpadActive {
          applyCursorTrackpadVisuals(animated: animatesPressFeedback)
          return
        }
        let duration = animatesPressFeedback ? releaseSpec.releaseDuration : 0
        applyComposedKeyTransform(
          duration: duration,
          damping: releaseSpec.releaseDamping,
          velocity: releaseSpec.releaseVelocity
        )
        setPressShade(0, duration: duration)
        setPressGlow(0, rimOpacity: 0, duration: duration)
        setShadowCollapse(0, duration: duration)
      }
      return
    }

    isVisuallyPressed = pressed
    currentPressedSpec = nil
    let scale: CGFloat, shade: CGFloat
    var opacity: CGFloat?
    switch pressFeedback {
    case .key:
      scale = pressed ? Self.keyPressScale : 1
      shade = pressed ? Self.keyPressShade : 0
    case .lokeyKey:
      scale = 1
      let isDark = traitCollection.userInterfaceStyle == .dark
      shade = pressed ? (isDark ? LokeyVisualStyle.darkPressOverlayAlpha : LokeyVisualStyle.lightPressOverlayAlpha) : 0
    case .scale(let value):
      scale = pressed ? value : 1
      shade = 0
    case .opacity(let value):
      scale = 1
      shade = 0
      if pressed {
        if restingAlpha == nil { restingAlpha = alpha }
        opacity = (restingAlpha ?? 1) * value
      } else if let resting = restingAlpha {
        opacity = resting
        restingAlpha = nil
      }
    case .brightness(let value):
      scale = 1
      shade = pressed ? 1 - value : 0
    }
    // 按下瞬间 0ms 立即反馈（零帧延迟），松手时保留顺滑复原动画。
    let duration = (pressed || !animatesPressFeedback) ? 0 : KeyPressMotion.duration(for: pressFeedback)
    KeyPressMotion.animate(self, scale: scale, duration: duration)
    setPressShade(shade, duration: duration)
    setPressGlow(0, rimOpacity: 0, duration: duration)
    setShadowCollapse(0, duration: duration)
    if let opacity {
      if duration == 0 {
        layer.removeAnimation(forKey: "opacity")
        UIView.performWithoutAnimation { self.alpha = opacity }
      } else {
        UIView.animate(withDuration: duration, delay: 0, options: [.allowUserInteraction, .beginFromCurrentState, .curveLinear]) {
          self.alpha = opacity
        }
      }
    }
  }

  private func applyCursorTrackpadVisuals(animated: Bool) {
    guard window != nil else {
      if !isCursorTrackpadActive { resetPressFeedback() }
      return
    }
    let style = KeyboardFeedbackPreference.pressStyle(in: Self.sharedFeedbackDefaults)
    let spec = KeyboardPressTransformSpec.spaceCursorDragSpec(style: style)
    let duration: TimeInterval = animated ? (isCursorTrackpadActive ? 0.12 : spec.releaseDuration) : 0
    if isCursorTrackpadActive {
      pressNormalizedTouchX = 0
      applyComposedKeyTransform(duration: duration, damping: 0.90, velocity: 0.2)
      setPressShade(spec.shadeOpacity, duration: duration)
      setPressGlow(spec.glowOpacity, rimOpacity: spec.rimOpacity, duration: duration)
      setShadowCollapse(spec.shadowCollapseFactor, duration: duration)
    } else if !isVisuallyPressed {
      applyComposedKeyTransform(
        duration: duration,
        damping: spec.releaseDamping,
        velocity: spec.releaseVelocity
      )
      setPressShade(0, duration: duration)
      setPressGlow(0, rimOpacity: 0, duration: duration)
      setShadowCollapse(0, duration: duration)
    }
  }

  /// 统一合成按键自身按压形变（2D 缩放/位移与空格 3D 倾角）、光标轨道板锁定态及邻键横向微推，避免不同效果互相踩踏变换矩阵。
  private func applyComposedKeyTransform(duration: TimeInterval, damping: CGFloat, velocity: CGFloat) {
    guard !UIAccessibility.isReduceMotionEnabled, window != nil else {
      layer.removeAnimation(forKey: "transform")
      layer.transform = CATransform3DIdentity
      transform = .identity
      hasActive3DTransform = false
      return
    }
    let scaleX: CGFloat
    let scaleY: CGFloat
    let tx: CGFloat
    let ty: CGFloat
    let tiltY: CGFloat
    if isCursorTrackpadActive {
      let spec = KeyboardPressTransformSpec.spaceCursorDragSpec(
        style: KeyboardFeedbackPreference.pressStyle(in: Self.sharedFeedbackDefaults)
      )
      scaleX = spec.scaleX
      scaleY = spec.scaleY
      tx = spec.translateX
      ty = spec.translateY
      tiltY = 0
    } else if isVisuallyPressed, let spec = currentPressedSpec {
      scaleX = spec.scaleX
      scaleY = spec.scaleY
      tx = spec.translateX
      ty = spec.translateY
      tiltY = spec.tiltYRadians
    } else {
      scaleX = 1
      scaleY = 1
      tx = neighborNudgeOffsetX
      ty = 0
      tiltY = 0
    }

    if abs(tiltY) > 0.0001 {
      var target3D = CATransform3DIdentity
      target3D.m34 = -1.0 / 520.0
      target3D = CATransform3DTranslate(target3D, tx, ty, 0)
      target3D = CATransform3DRotate(target3D, tiltY, 0, 1, 0)
      target3D = CATransform3DScale(target3D, scaleX, scaleY, 1)
      hasActive3DTransform = true
      KeyPressMotion.animate3D(self, transform: target3D, duration: duration, damping: damping, velocity: velocity)
      return
    }

    let isIdentity = scaleX == 1 && scaleY == 1 && tx == 0 && ty == 0
    let target2D = isIdentity
      ? CGAffineTransform.identity
      : CGAffineTransform(a: scaleX, b: 0, c: 0, d: scaleY, tx: tx, ty: ty)
    if hasActive3DTransform {
      let target3D = CATransform3DMakeAffineTransform(target2D)
      KeyPressMotion.animate3D(self, transform: target3D, duration: duration, damping: damping, velocity: velocity)
      hasActive3DTransform = false
      if duration == 0 {
        layer.transform = CATransform3DIdentity
        UIView.performWithoutAnimation { self.transform = target2D }
      }
      return
    }
    KeyPressMotion.animate(self, transform: target2D, duration: duration, damping: damping, velocity: velocity)
  }

  private func setShadowCollapse(_ factor: CGFloat, duration: TimeInterval) {
    let clamped = min(1, max(0, factor))
    if restingShadow == nil, layer.shadowOpacity > 0 {
      restingShadow = RestingShadow(
        color: layer.shadowColor,
        opacity: layer.shadowOpacity,
        radius: layer.shadowRadius,
        offset: layer.shadowOffset
      )
    }
    guard let rest = restingShadow, rest.opacity > 0 else {
      currentShadowCollapseFactor = 0
      return
    }
    currentShadowCollapseFactor = clamped
    let targetOffset = CGSize(
      width: rest.offset.width,
      height: rest.offset.height * (1 - 0.80 * clamped)
    )
    let targetRadius = rest.radius * (1 - 0.50 * clamped)
    let effectiveDuration = UIAccessibility.isReduceMotionEnabled ? 0 : duration
    if effectiveDuration == 0 {
      layer.removeAnimation(forKey: "msime.shadowOffset")
      layer.removeAnimation(forKey: "msime.shadowRadius")
      CATransaction.begin()
      CATransaction.setDisableActions(true)
      layer.shadowOffset = targetOffset
      layer.shadowRadius = targetRadius
      CATransaction.commit()
      return
    }
    let fromOffset = layer.presentation()?.shadowOffset ?? layer.shadowOffset
    let fromRadius = layer.presentation()?.shadowRadius ?? layer.shadowRadius
    let offsetAnim = CABasicAnimation(keyPath: "shadowOffset")
    offsetAnim.fromValue = NSValue(cgSize: fromOffset)
    offsetAnim.toValue = NSValue(cgSize: targetOffset)
    offsetAnim.duration = effectiveDuration
    offsetAnim.timingFunction = CAMediaTimingFunction(name: .easeOut)
    let radiusAnim = CABasicAnimation(keyPath: "shadowRadius")
    radiusAnim.fromValue = fromRadius
    radiusAnim.toValue = targetRadius
    radiusAnim.duration = effectiveDuration
    radiusAnim.timingFunction = CAMediaTimingFunction(name: .easeOut)
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    layer.shadowOffset = targetOffset
    layer.shadowRadius = targetRadius
    CATransaction.commit()
    layer.add(offsetAnim, forKey: "msime.shadowOffset")
    layer.add(radiusAnim, forKey: "msime.shadowRadius")
  }

  private var resolvedPressRimColor: CGColor {
    let isDarkSurface = pressShadeFillColor == .white
    let accent = KeyboardTheme.current.accent.resolvedColor(with: traitCollection)
    return (isDarkSurface
      ? UIColor.white.withAlphaComponent(0.65)
      : accent.withAlphaComponent(0.42)).cgColor
  }

  private func setPressGlow(_ glowOpacity: CGFloat, rimOpacity: CGFloat, duration: TimeInterval) {
    let wantsGlow = glowOpacity > 0.001 && hasVisibleFill
    let wantsRim = rimOpacity > 0.001 && hasVisibleFill
    let hasGlow = (pressGlowLayer?.opacity ?? 0) > 0.001
    let hasRim = (pressRimLayer?.opacity ?? 0) > 0.001
    guard wantsGlow || wantsRim || hasGlow || hasRim else { return }

    let isDarkSurface = pressShadeFillColor == .white
    var needsGeometryLayout = false
    if wantsGlow || hasGlow {
      let glow = pressGlowLayer ?? {
        let g = CAGradientLayer()
        g.type = .radial
        g.opacity = 0
        g.locations = [0, 0.58, 1]
        pressGlowLayer = g
        return g
      }()
      if wantsGlow {
        let accent = KeyboardTheme.current.accent.resolvedColor(with: traitCollection)
        glow.colors = isDarkSurface
          ? [
              UIColor.white.withAlphaComponent(0.55).cgColor,
              accent.withAlphaComponent(0.20).cgColor,
              UIColor.clear.cgColor,
            ]
          : [
              UIColor.white.withAlphaComponent(0.92).cgColor,
              accent.withAlphaComponent(0.22).cgColor,
              UIColor.clear.cgColor,
            ]
        let centerX = min(0.82, max(0.18, 0.5 + pressNormalizedTouchX * 0.24))
        glow.startPoint = CGPoint(x: centerX, y: 0.36)
        glow.endPoint = CGPoint(x: centerX + 0.68, y: 1.18)
        if layer.sublayers?.last !== glow { layer.addSublayer(glow) }
        needsGeometryLayout = true
      }
      CATransaction.begin()
      if duration == 0 {
        CATransaction.setDisableActions(true)
        glow.removeAnimation(forKey: "opacity")
      }
      CATransaction.setAnimationDuration(duration)
      CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(name: .easeOut))
      glow.opacity = wantsGlow ? Float(glowOpacity) : 0
      CATransaction.commit()
    }

    if wantsRim || hasRim {
      let rim = pressRimLayer ?? {
        let r = CAShapeLayer()
        r.fillColor = nil
        r.opacity = 0
        pressRimLayer = r
        return r
      }()
      if wantsRim {
        if layer.sublayers?.last !== rim { layer.addSublayer(rim) }
        needsGeometryLayout = true
      }
      CATransaction.begin()
      if duration == 0 {
        CATransaction.setDisableActions(true)
        rim.removeAnimation(forKey: "opacity")
      }
      CATransaction.setAnimationDuration(duration)
      CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(name: .easeOut))
      rim.opacity = wantsRim ? Float(rimOpacity) : 0
      CATransaction.commit()
    }

    if needsGeometryLayout {
      layoutPressGlowAndRim()
    }
  }

  private func layoutPressGlowAndRim() {
    let background = configuration?.background
    let surface = background?.customView as? SkinKeySurfaceView
    let insets = background?.backgroundInsets ?? .zero
    let rect = bounds.inset(by: UIEdgeInsets(top: insets.top, left: insets.leading, bottom: insets.bottom, right: insets.trailing))
    guard rect.width > 1, rect.height > 1 else { return }

    CATransaction.begin()
    CATransaction.setDisableActions(true)
    if let surface {
      let design = surface.design.normalized
      let depth: CGFloat = design.keyMaterial == .raised ? 3 * surface.scale : 0
      let face = rect.insetBy(dx: surface.scale, dy: surface.scale).inset(by: UIEdgeInsets(top: 0, left: 0, bottom: depth, right: 0))
      let shape = design.keyShape ?? .rounded
      let radius = min(design.cornerRadius * surface.scale, min(face.width, face.height) / 2)
      let path = SkinKeySurfaceView.path(in: face, shape: shape, radius: radius).cgPath
      if let glow = pressGlowLayer {
        // 统一复用 `SkinKeySurfaceView.path` 裁切，确保大圆角与全部异形键帽的微光边缘与键面完全重合。
        glow.frame = bounds
        glow.cornerRadius = 0
        glow.masksToBounds = false
        let mask = pressGlowMaskLayer ?? {
          let m = CAShapeLayer()
          m.fillColor = UIColor.black.cgColor
          pressGlowMaskLayer = m
          return m
        }()
        mask.frame = bounds
        mask.path = path
        glow.mask = mask
      }
      if let rim = pressRimLayer {
        rim.frame = bounds
        rim.cornerRadius = 0
        rim.borderWidth = 0
        rim.borderColor = nil
        rim.lineWidth = 0.85
        rim.strokeColor = resolvedPressRimColor
        rim.path = path
      }
    } else {
      let radius = background?.cornerRadius ?? KeyboardTheme.current.cornerRadius
      let clamped = max(min(radius, min(rect.width, rect.height) / 2), 0)
      if let glow = pressGlowLayer {
        glow.mask = nil
        glow.frame = rect
        glow.cornerRadius = clamped
        glow.cornerCurve = .continuous
        glow.masksToBounds = true
      }
      if let rim = pressRimLayer {
        // 与 `UIButton.Configuration` 一致采用 `CALayer` 连续圆角描边，避免大圆角时 `UIBezierPath` 退化为半高胶囊导致四角错位。
        rim.path = nil
        rim.strokeColor = nil
        rim.lineWidth = 0
        rim.frame = rect
        rim.cornerRadius = clamped
        rim.cornerCurve = .continuous
        rim.borderWidth = 0.85
        rim.borderColor = resolvedPressRimColor
      }
    }
    CATransaction.commit()
  }

  private func applyNeighborNudges(style: KeyboardPressStyle) {
    clearNeighborNudges(releaseSpec: nil)
    guard !UIAccessibility.isReduceMotionEnabled,
          let stack = superview as? UIStackView, stack.axis == .horizontal else { return }
    let siblings = stack.arrangedSubviews.compactMap { view -> KeyboardKeyButton? in
      guard !view.isHidden, let button = view as? KeyboardKeyButton, button.pressFeedback == .key else { return nil }
      return button
    }
    guard let index = siblings.firstIndex(where: { $0 === self }) else { return }
    for distance in 1...2 {
      if index - distance >= 0 {
        let offset = KeyboardPressTransformSpec.neighborNudgeOffset(style: style, distance: distance, direction: -1)
        if offset != 0 {
          let neighbor = siblings[index - distance]
          neighbor.receiveNeighborNudge(offsetX: offset, from: self)
          nudgedNeighbors.append(WeakKeyRef(button: neighbor))
        }
      }
      if index + distance < siblings.count {
        let offset = KeyboardPressTransformSpec.neighborNudgeOffset(style: style, distance: distance, direction: 1)
        if offset != 0 {
          let neighbor = siblings[index + distance]
          neighbor.receiveNeighborNudge(offsetX: offset, from: self)
          nudgedNeighbors.append(WeakKeyRef(button: neighbor))
        }
      }
    }
  }

  private func clearNeighborNudges(releaseSpec: KeyboardPressTransformSpec?) {
    guard !nudgedNeighbors.isEmpty else { return }
    let targets = nudgedNeighbors
    nudgedNeighbors.removeAll(keepingCapacity: true)
    let duration = releaseSpec.map { max($0.releaseDuration, 0.16) } ?? 0
    let damping = releaseSpec.map { min($0.releaseDamping, 0.80) } ?? 1
    let velocity = releaseSpec.map { max($0.releaseVelocity, 0.35) } ?? 0
    for ref in targets {
      ref.button?.releaseNeighborNudge(from: self, duration: duration, damping: damping, velocity: velocity)
    }
  }

  private func receiveNeighborNudge(offsetX: CGFloat, from source: KeyboardKeyButton) {
    guard window != nil, !UIAccessibility.isReduceMotionEnabled else { return }
    neighborNudgeSource = source
    neighborNudgeOffsetX = offsetX
    if !isVisuallyPressed && !isCursorTrackpadActive {
      applyComposedKeyTransform(duration: animatesPressFeedback ? 0.05 : 0, damping: 1.0, velocity: 0)
    }
  }

  private func releaseNeighborNudge(
    from source: KeyboardKeyButton,
    duration: TimeInterval,
    damping: CGFloat,
    velocity: CGFloat
  ) {
    guard neighborNudgeSource === source else { return }
    neighborNudgeSource = nil
    neighborNudgeOffsetX = 0
    if !isVisuallyPressed && !isCursorTrackpadActive {
      applyComposedKeyTransform(duration: animatesPressFeedback ? duration : 0, damping: damping, velocity: velocity)
    }
  }

  private func setPressShade(_ value: CGFloat, duration: TimeInterval) {
    guard value > 0 || (pressShade?.opacity ?? 0) > 0 else { return }
    // 自身没有底色的按键无从压暗，盖一块黑色上去反而像是底色。
    guard value == 0 || hasVisibleFill else { return }
    let shade = pressShade ?? {
      let layer = CAShapeLayer()
      layer.opacity = 0
      pressShade = layer
      return layer
    }()
    if value > 0 {
      // 保持在背景和标题之上，UIKit 可能在上次按下之后又插入了它们。
      if layer.sublayers?.last !== shade { layer.addSublayer(shade) }
      layoutPressShade()
    }
    CATransaction.begin()
    if duration == 0 {
      CATransaction.setDisableActions(true)
      shade.removeAnimation(forKey: "opacity")
    }
    CATransaction.setAnimationDuration(duration)
    CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(name: .linear))
    shade.opacity = Float(value)
    CATransaction.commit()
  }

  /// configuration 是否画了底色：皮肤设计的按键表面，或者不透明的背景色。
  private var hasVisibleFill: Bool {
    guard let background = configuration?.background else { return false }
    return background.customView is SkinKeySurfaceView || (background.backgroundColor?.cgColor.alpha ?? 0) > 0
  }

  private var cachedPressShade: (skin: KeyboardTheme, style: UIUserInterfaceStyle, raw: UIColor?, color: UIColor)?

  /// 按当前键帽底色（半透明键帽与键盘底色预混后）的感知亮度选择按压叠加色：
  /// 浅色键帽保持黑色压暗，深色或深色半透明液态玻璃键帽改为白色提亮，避免 17% 白键帽按下反而变黑。
  private var pressShadeFillColor: UIColor {
    if pressFeedback == .lokeyKey {
      return traitCollection.userInterfaceStyle == .dark
        ? LokeyVisualStyle.darkPressOverlayColor
        : LokeyVisualStyle.lightPressOverlayColor
    }
    let skin = KeyboardTheme.current
    let style = traitCollection.userInterfaceStyle
    let raw = (configuration?.background.customView as? SkinKeySurfaceView)?.fillColor
      ?? configuration?.background.backgroundColor
    if let cached = cachedPressShade, cached.skin == skin, cached.style == style, cached.raw == raw {
      return cached.color
    }
    let base = raw ?? skin.keyBackground
    let resolved = base.resolvedColor(with: traitCollection)
    var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
    let color: UIColor
    if resolved.getRed(&r, green: &g, blue: &b, alpha: &a) {
      if a < 0.999 {
        let back = skin.background.resolvedColor(with: traitCollection)
        var br: CGFloat = 0, bg: CGFloat = 0, bb: CGFloat = 0, ba: CGFloat = 0
        if back.getRed(&br, green: &bg, blue: &bb, alpha: &ba) {
          let inv = 1 - a
          r = r * a + br * inv
          g = g * a + bg * inv
          b = b * a + bb * inv
        }
      }
      let luminance = 0.2126 * r + 0.7152 * g + 0.0722 * b
      color = luminance < 0.45 ? .white : .black
    } else {
      color = style == .dark ? .white : .black
    }
    cachedPressShade = (skin, style, raw, color)
    return color
  }

  /// 按键底色的轮廓：皮肤设计自己的键形，或者 configuration 的连续圆角背景；尺寸与圆角未变时复用既有几何配置，避免大圆角下 `UIBezierPath` 与键帽圆角分叉。
  private func layoutPressShade() {
    guard let shade = pressShade else { return }
    let background = configuration?.background
    let surface = background?.customView as? SkinKeySurfaceView
    let insets = background?.backgroundInsets ?? .zero
    let rect = bounds.inset(by: UIEdgeInsets(top: insets.top, left: insets.leading, bottom: insets.bottom, right: insets.trailing))
    // 深浅色切换或换肤后按当前键帽亮度重算叠加色，保证深色半透明键帽按下提亮、浅色键帽按下压暗。
    let shadeColor = pressShadeFillColor.cgColor
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    if let surface {
      // 与 `SkinKeySurfaceView.draw` 填充的键面相同：按它的缩放内缩，再按凸起材质的厚度上移。
      let design = surface.design.normalized
      let depth: CGFloat = design.keyMaterial == .raised ? 3 * surface.scale : 0
      let face = rect.insetBy(dx: surface.scale, dy: surface.scale).inset(by: UIEdgeInsets(top: 0, left: 0, bottom: depth, right: 0))
      shade.backgroundColor = nil
      shade.cornerRadius = 0
      shade.frame = bounds
      shade.fillColor = shadeColor
      shade.path = SkinKeySurfaceView.path(in: face, shape: design.keyShape ?? .rounded, radius: design.cornerRadius * surface.scale).cgPath
      appliedPressShadeRect = .zero
      appliedPressShadeRadius = -1
    } else {
      let radius = background?.cornerRadius ?? KeyboardTheme.current.cornerRadius
      let clamped = max(min(radius, min(rect.width, rect.height) / 2), 0)
      // 与 `UIButton.Configuration` 一致采用 `CALayer` 连续圆角填充，避免大圆角时 `UIBezierPath` 退化为半高胶囊导致四角露白。
      shade.path = nil
      shade.fillColor = nil
      shade.backgroundColor = shadeColor
      if appliedPressShadeRect != rect || appliedPressShadeRadius != clamped {
        shade.frame = rect
        shade.cornerRadius = clamped
        shade.cornerCurve = .continuous
        appliedPressShadeRect = rect
        appliedPressShadeRadius = clamped
      }
    }
    CATransaction.commit()
  }

  /// 一次清掉按下留下的所有痕迹：变换、3D 倾角、遮罩、微光、阴影收紧、邻键微推和调暗的 alpha。
  private func resetPressFeedback() {
    pendingPressReleaseWork?.cancel()
    pendingPressReleaseWork = nil
    pressHighlightBeganAt = 0
    isVisuallyPressed = false
    currentPressedSpec = nil
    pressInitiatedByTouch = false
    pressNormalizedTouchX = 0
    neighborNudgeOffsetX = 0
    neighborNudgeSource = nil
    clearNeighborNudges(releaseSpec: nil)
    layer.removeAllAnimations()
    layer.transform = CATransform3DIdentity
    transform = .identity
    hasActive3DTransform = false
    if let shade = pressShade {
      shade.removeAllAnimations()
      CATransaction.begin()
      CATransaction.setDisableActions(true)
      shade.opacity = 0
      CATransaction.commit()
    }
    if let glow = pressGlowLayer {
      glow.removeAllAnimations()
      CATransaction.begin()
      CATransaction.setDisableActions(true)
      glow.opacity = 0
      CATransaction.commit()
    }
    if let rim = pressRimLayer {
      rim.removeAllAnimations()
      CATransaction.begin()
      CATransaction.setDisableActions(true)
      rim.opacity = 0
      CATransaction.commit()
    }
    if let rest = restingShadow {
      currentShadowCollapseFactor = 0
      CATransaction.begin()
      CATransaction.setDisableActions(true)
      layer.shadowOffset = rest.offset
      layer.shadowRadius = rest.radius
      CATransaction.commit()
    }
    if let resting = restingAlpha {
      alpha = resting
      restingAlpha = nil
    }
  }

  /// 滑行途中在拐点或驻留键上锁定音节锚点时的轻量表现层微脉冲（不修改模型层 `transform`、不触发气泡弹窗）。
  func pulseGlideAnchor() {
    guard window != nil, !UIAccessibility.isReduceMotionEnabled else { return }
    let pulse = CAKeyframeAnimation(keyPath: "transform.scale")
    pulse.values = [1.0, 0.955, 1.0]
    pulse.keyTimes = [0.0, 0.35, 1.0]
    pulse.duration = 0.11
    pulse.timingFunctions = [
      CAMediaTimingFunction(name: .easeOut),
      CAMediaTimingFunction(name: .easeInEaseOut),
    ]
    pulse.isRemovedOnCompletion = true
    layer.add(pulse, forKey: "msime.glideAnchorPulse")
  }

  override func didMoveToWindow() {
    super.didMoveToWindow()
    cachedPreviewHost = nil
    hasResolvedScrollAncestor = false
    enclosingScrollView = nil
    if window == nil {
      if Self.activeRolloverKey === self { Self.activeRolloverKey = nil }
      committedByRollover = false
      isCursorTrackpadActive = false
      resetPressFeedback()
      removePressPreview()
      resetCornerHint()
      _ = nineKeySwipe.finish()
      restoreNineKeySwipeFace()
      modifierSlideActive = false
      touchDownLocation = nil
      touchDownFromRealTouch = false
      pressFedBack = false
    }
  }

  override var isEnabled: Bool {
    didSet {
      if !isEnabled {
        updatePressFeedback()
        updatePressPreview()
      }
    }
  }

  /// Whether holding this key shows the iPhone system keyboard's magnified copy of it above the finger. Only keys that
  /// type their title turn it on: letters, the Microsoft Shuangpin `;` and the symbol layer. The iPad system keyboard
  /// shows none, so neither does this one there.
  var showsPressPreview = false
  /// 启用 Lokey 按键放大气泡几何与底色（头部宽 `max(keyW * 1.54, 48)`、高 `52pt`，底座圆角与当前键帽一致）。
  var usesLokeyPreviewStyle = false
  private weak var pressPreview: KeyPressPreviewView?

  /// 预览气泡代替按键标题显示的内容，例如在这个键上下滑会输入的字符；为 nil 时显示标题。
  var previewTitleOverride: String? {
    didSet {
      guard previewTitleOverride != oldValue, pressPreview != nil else { return }
      updatePressPreview()
    }
  }

  /// 手指沿设定方向滑动（`SwipeHintPolicy`）或按住 `cornerHintHoldDelay` 时，这个键代替自身动作输入的字符，即字母键的角标（`LetterHintTable`）。为 nil 时按键只响应普通点按。与 Android 的 `ImeLetterRows.bindLetterGestures` 一致：两种手势都会把预览切到角标，松手时输入它。
  var cornerHint: String? {
    didSet {
      if cornerHint == nil { resetCornerHint() }
    }
  }

  /// 松手时输入角标。触发它的触摸被取消而不是正常结束，所以按键自身的动作不会再执行一次。
  var onCornerHint: ((String) -> Void)?

  /// 滑动是否输入角标：「滑动输入符号」（`KeyboardLayoutPreference.swipeSymbols`）关掉时为假。长按不受它影响，与 Android 的 `bindLetterGestures` 一致。
  var swipesCornerHint = true
  var cornerHintSwipeDirection: KeyboardLayoutPreference.SwipeDirection = .up
  /// 为真时上滑、下滑都输入角标，不看 `cornerHintSwipeDirection`，纵向位移还要大于横向，按满 `cornerHintHoldDelay` 还没滑出去就不再起滑动（`SwipeHintPolicy.swipedEitherWay`）。「长空格」的逗号用它，与 Android 的 `ImeBottomRow.bindCommaSwipe` 一致。
  var cornerHintSwipesEitherWay = false
  /// 按住是否输入角标。为假时角标只靠滑动输入，按住留给按键自己的长按菜单（`menu`），例如 14 键「长空格」的逗号：上滑或下滑输入句号，长按仍打开常用标点。
  var holdsCornerHint = true

  /// UIKit 默认的长按时长，与九键长按用的半秒相同；Android 等的是系统的长按超时。
  static let cornerHintHoldDelay: TimeInterval = 0.5

  /// 是否记下按下点（#10018）：26 键的字母键和微软双拼的 `;`。其余按钮不记，按下时不必去找键区。
  var recordsTouchDown = false

  /// 这一次触摸按下时手指在键区（`KeyAreaStackView`）坐标里的位置：落在键距里被 `KeyGapRouting` 归给这个键的触摸也是手指的真实位置，不受按下缩放影响。松手输入时由按键的动作取走（`takeTouchDownLocation`）；触摸取消、改输角标或结束后都清掉，不会留给之后没有触摸的激活（`sendActions`、读屏）。
  var touchDownLocation: CGPoint? {
    didSet {
      if touchDownLocation == nil {
        touchDownFromRealTouch = false
        touchDownUptime = 0
      }
    }
  }
  /// 最近一次 `touchDownLocation` 是否来自真实手指 `beginTracking`（区分程序化 `sendActions` 测试注入，避免合成点污染个人触点学习）。
  private(set) var touchDownFromRealTouch = false
  /// 最近一次真实手指按下时的 `UITouch.timestamp`（单调时钟秒），供滑行抬手同末键微弹守卫判定。
  private(set) var touchDownUptime: TimeInterval = 0

  /// 取走并清掉这一次的按下点。
  func takeTouchDownLocation() -> CGPoint? {
    defer {
      touchDownLocation = nil
      touchDownFromRealTouch = false
      touchDownUptime = 0
    }
    return touchDownLocation
  }

  /// 取走按下点及是否来自真实触摸的标记。
  func takeTouchDownRecord() -> (point: CGPoint, isRealTouch: Bool)? {
    defer {
      touchDownLocation = nil
      touchDownFromRealTouch = false
      touchDownUptime = 0
    }
    guard let point = touchDownLocation else { return nil }
    return (point, touchDownFromRealTouch)
  }

  /// 取走按下点、是否来自真实触摸及按下单调时间戳。
  func takeTouchDownDetail() -> (point: CGPoint, isRealTouch: Bool, uptime: TimeInterval)? {
    defer {
      touchDownLocation = nil
      touchDownFromRealTouch = false
      touchDownUptime = 0
    }
    guard let point = touchDownLocation else { return nil }
    return (point, touchDownFromRealTouch, touchDownUptime)
  }

  // MARK: - 双指快打防颠倒（Key Rollover）

  /// 是否作为双指连打抢跑提交的先行键：26 键字母键与双拼 `;` 开启；
  /// 按下后手指尚未抬起、另一根手指按下后续键时立即按按下顺序提交先行键，避免快打出现 `ni -> in` 或 `nihao + 空格 -> 你哈o` 颠倒。
  var supportsRollover = false
  /// 按下本键时是否冲刷前一个仍按住的先行字母键（滚动容器内的按键不会触发）。
  var flushesPendingRollover = true
  private(set) var committedByRollover = false
  private static weak var activeRolloverKey: KeyboardKeyButton?

  /// 将当前按键登记为正在按住的先行字母键。
  func registerActiveRolloverForPress() {
    guard supportsRollover else { return }
    Self.activeRolloverKey = self
  }

  /// 后续键按下时，将仍处于有效按压态的先行字母键提前按序提交。
  static func flushActiveRollover(except incoming: KeyboardKeyButton? = nil) {
    guard let previous = activeRolloverKey, previous !== incoming else { return }
    activeRolloverKey = nil
    previous.commitByRollover()
  }

  /// 抢跑提交当前按住的先行键：沿用 `touchDownLocation` 与 `pressFedBack`（不重复出声/震动），并屏蔽该手指稍后抬手时的二次触发。
  @discardableResult
  func commitByRollover() -> Bool {
    guard supportsRollover, !committedByRollover, window != nil, isEnabled, isHighlighted,
          !cornerHintTriggered, nineKeySwipe.gesture == .none else { return false }
    committedByRollover = true
    if Self.activeRolloverKey === self { Self.activeRolloverKey = nil }
    resetCornerHint()
    isHighlighted = false
    Self.releasing(self) {
      sendActions(for: .primaryActionTriggered)
    }
    touchDownLocation = nil
    return true
  }

  // MARK: - 按下即反馈（#10768）

  /// 按下时播哪一类按键音：空格、退格、回车、功能各有一声，与它们的动作在 `playInputClick` 里用的类别相同。控制器造这几个键时设好。
  var pressSoundClass: KeySoundClass = .standard
  /// 按下时用于音高/槽位映射的键面文字（如钢琴音阶映射）；为 nil 时由控制器回退读取按钮标题或无障碍标签。
  var pressSoundKeyText: String?

  /// 这个键最近一次按下已经给过按键音和振动（`beginPressFeedback`），由下一次松手（`releasing`）取走。触摸被手势接管而取消时不清：滑动选假名、18 键横滑在手势结束时才上屏，那时仍算这次按下的松手。每次按下都会重写它，所以留下的标记只可能被同一次按下的松手取走。
  private(set) var pressFedBack = false

  /// 一次按下开始（`KeyboardViewController.keyPressFeedback` 在 touchDown 上调）：返回这次要不要现在就反馈，并照此重写 `pressFedBack`。滚得动的容器里的键不在按下时反馈，也要清掉上一次按下留下的标记，否则那次被取消的触摸留下的标记会让这次松手的动作不出声，这一下就什么反馈都没有。
  func beginPressFeedback() -> Bool {
    pressFedBack = !sitsInScrollableContent
    return pressFedBack
  }

  /// 正在处理的松手所属的那次按下已经反馈过。为真时 `playInputClick` 不再出声，一次按键只响一下、振一下。
  private(set) static var releasingPressThatFedBack = false

  /// 在一次松手的范围里执行 `body`：按键的 `touchesEnded`（点按、角标、九键滑动数字都在里面同步上屏），以及接管了按键触摸的手势在结束时上屏的那一段。`key` 这次按下反馈过时，`body` 里的按键反馈就不再发，并取走这个标记；不是按键、或这次按下没有反馈过（候选、面板、`sendActions`、读屏激活）时照常出声。范围只在 `body` 同步执行期间有效，结束就还原，不会留给之后的任何反馈。
  static func releasing<Result>(_ key: UIView?, _ body: () -> Result) -> Result {
    let outer = releasingPressThatFedBack
    let pressed = key as? KeyboardKeyButton
    releasingPressThatFedBack = pressed?.pressFedBack ?? false
    pressed?.pressFedBack = false
    defer { releasingPressThatFedBack = outer }
    return body()
  }

  /// 内容比可见区域大，也就是这个容器滚得动。差半点以内算放得下，免得排版的小数误差把放得下的列当成能滚。
  static func scrolls(contentSize: CGSize, boundsSize: CGSize) -> Bool {
    contentSize.width > boundsSize.width + 0.5 || contentSize.height > boundsSize.height + 0.5
  }

  /// 候选词块上用于双语英文半行限宽的约束弱引用，避免每次刷新候选条都线性扫描约束数组。
  weak var englishMaximumWidthConstraint: NSLayoutConstraint?

  private weak var enclosingScrollView: UIScrollView?
  private var hasResolvedScrollAncestor = false

  /// 按键在一个滚得动的容器里，例如九键左列的自定义符号表、九键面板的拼音栏：手指按下可能是在开始滚动，反馈仍留到松手时由动作发出，滑一下列表不振。
  /// 首次进窗口时缓存最近的 `UIScrollView` 祖先，后续每次按键热路径 O(1) 判断，不再逐层遍历父视图链。
  var sitsInScrollableContent: Bool {
    if !hasResolvedScrollAncestor {
      hasResolvedScrollAncestor = true
      var node = superview
      while let current = node {
        if let scroll = current as? UIScrollView {
          enclosingScrollView = scroll
          break
        }
        node = current.superview
      }
    }
    guard let scroll = enclosingScrollView, scroll.isScrollEnabled else { return false }
    return Self.scrolls(contentSize: scroll.contentSize, boundsSize: scroll.bounds.size)
  }

  /// 「九键滑动输入数字」（#10229）：九宫格 1–9 键的数字，为 nil 时这个键不接九键滑动。控制器建九宫格时设好；同一个键在数字层、九键双拼里也是它，那时 `nineKeySwipeMode` 返回关闭。
  var nineKeySwipeDigit: Int?
  /// 这个键有没有字母可弹：2–9 有，1 键是「@#」没有，反方向滑动什么也不做。
  var nineKeySwipeHasLetters = false
  /// 右上角的数字角标，输入数字时临时藏起来，松手或取消后还原。
  weak var nineKeySwipeHint: UIView?
  /// 此刻的设置，每次判定时现读：不在拼音九键字母层、长按菜单已经弹出、横滑移光标接管了触摸或读屏开着时由控制器返回关闭。
  var nineKeySwipeMode: (() -> NineKeySwipeDigits)?
  /// 判出反方向时立刻以 `.letters` 回调（弹出数字和字母）；沿设定方向的在松手时以 `.digit` 回调（输入数字）。触摸被取消时不回调。两种都不再执行按键自己的点按。
  var onNineKeySwipe: ((NineKeySwipePolicy.Gesture) -> Void)?
  /// 反方向滑出九键选项后继续横向拖选与松手时的窗口坐标回调（`ended == true` 表示松手）。
  var onNineKeySwipeDrag: ((CGPoint?, Bool) -> Void)?
  /// 反方向滑出九键选项后触摸被外部取消时回调。
  var onNineKeySwipeDragCancelled: (() -> Void)?
  private var nineKeySwipe = NineKeySwipeTracker()
  /// 输入数字期间被换下的键面标题和角标的显隐，松手或取消时原样还原（1 键的键面可能随组字状态变过）。
  private var nineKeySwipeRestingFace: (title: String?, hintHidden: Bool)?

  /// 当前这次触摸已经判出九键滑动。
  var nineKeySwipeGesture: NineKeySwipePolicy.Gesture { nineKeySwipe.gesture }

  /// 修饰键/切层键（`⇧`、`123`）按住组合与跨键滑选钩子（坐标统一在 `KeyAreaStackView` 键区坐标系下）：
  /// - `onModifierSlideBegan`：按下时上报键区坐标；
  /// - `onModifierSlideMove`：拖动时上报键区坐标，返回 `true` 表示进入跨键滑选模式并接管后续拖动；
  /// - `onModifierSlideEnd`：抬手或取消时回调 `(keyAreaPoint, cancelled)`，返回 `true` 表示已消费本次按压（取消按钮自身点按动作）。
  var onModifierSlideBegan: ((CGPoint) -> Void)?
  var onModifierSlideMove: ((CGPoint) -> Bool)?
  var onModifierSlideEnd: ((CGPoint?, Bool) -> Bool)?
  private var modifierSlideActive = false

  private func modifierSlideLocation(of touch: UITouch) -> CGPoint {
    touch.location(in: keyArea)
  }

  /// 被跟踪的手指按下的位置，用窗口坐标，免得按下缩放扭曲滑动距离。
  private var cornerHintDown: CGPoint = .zero
  /// 按下时的触摸时间戳（`UITouch.timestamp`），`cornerHintSwipesEitherWay` 用它判断这次触摸是否已经归长按。
  private var cornerHintDownTime: TimeInterval = 0
  private(set) var cornerHintTriggered = false
  private var cornerHintHold: Timer?

  override func beginTracking(_ touch: UITouch, with event: UIEvent?) -> Bool {
    if flushesPendingRollover && !sitsInScrollableContent {
      Self.flushActiveRollover(except: self)
    }
    committedByRollover = false
    modifierSlideActive = false
    // 必须在 `super.beginTracking` 触发 `isHighlighted = true` 之前记录触点横向位置与真实触摸标记。
    if bounds.width > 1 {
      let normalized = (touch.location(in: self).x / bounds.width) * 2 - 1
      pressNormalizedTouchX = min(1, max(-1, normalized))
    } else {
      pressNormalizedTouchX = 0
    }
    pressInitiatedByTouch = true
    let began = super.beginTracking(touch, with: event)
    if !began {
      pressInitiatedByTouch = false
      pressNormalizedTouchX = 0
    }
    resetCornerHint()
    touchDownLocation = began && recordsTouchDown ? keyArea.map { touch.location(in: $0) } : nil
    touchDownFromRealTouch = touchDownLocation != nil
    touchDownUptime = touchDownFromRealTouch ? touch.timestamp : 0
    restoreNineKeySwipeFace()
    _ = nineKeySwipe.finish()
    if began, nineKeySwipeDigit != nil { nineKeySwipe.begin(y: touch.location(in: nil).y) }
    if began {
      registerActiveRolloverForPress()
      onModifierSlideBegan?(modifierSlideLocation(of: touch))
    }
    guard began, cornerHint != nil else { return began }
    cornerHintDown = touch.location(in: nil)
    cornerHintDownTime = touch.timestamp
    guard holdsCornerHint else { return began }
    cornerHintHold = Timer.scheduledTimer(withTimeInterval: Self.cornerHintHoldDelay, repeats: false) { [weak self] _ in
      MainActor.assumeIsolated {
        // 滑出按键的手指不再算按住，对应 Android 检查 `isPressed()`。
        guard let self, self.isTracking, self.isHighlighted, !self.cornerHintTriggered, let hint = self.cornerHint else { return }
        self.triggerCornerHint(hint)
      }
    }
    return began
  }

  override func continueTracking(_ touch: UITouch, with event: UIEvent?) -> Bool {
    if let move = onModifierSlideMove {
      let active = move(modifierSlideLocation(of: touch))
      if active {
        if !modifierSlideActive {
          modifierSlideActive = true
          for hold in gestureRecognizers ?? [] where hold is UILongPressGestureRecognizer {
            let enabled = hold.isEnabled
            hold.isEnabled = false
            hold.isEnabled = enabled
          }
          isHighlighted = false
        }
        return true
      }
    }
    if nineKeySwipe.gesture == .letters {
      onNineKeySwipeDrag?(touch.location(in: nil), false)
      return true
    }
    if let digit = nineKeySwipeDigit, nineKeySwipe.gesture == .none, let mode = nineKeySwipeMode?(),
       let decided = nineKeySwipe.move(y: touch.location(in: nil).y, mode: mode, hasLetters: nineKeySwipeHasLetters) {
      beginNineKeySwipe(decided, digit: digit)
      if decided == .letters { onNineKeySwipeDrag?(touch.location(in: nil), false) }
      return true
    }
    if !cornerHintTriggered, swipesCornerHint, let hint = cornerHint, cornerHintSwiped(touch) {
      triggerCornerHint(hint)
    }
    return super.continueTracking(touch, with: event)
  }

  private func cornerHintSwiped(_ touch: UITouch) -> Bool {
    let current = touch.location(in: nil)
    guard cornerHintSwipesEitherWay else {
      return SwipeHintPolicy.swiped(direction: cornerHintSwipeDirection, down: cornerHintDown, current: current)
    }
    return SwipeHintPolicy.swipedEitherWay(down: cornerHintDown, current: current,
                                           elapsed: touch.timestamp - cornerHintDownTime, holdDelay: Self.cornerHintHoldDelay)
  }

  override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
    if modifierSlideActive {
      if let touch = touches.first { _ = onModifierSlideMove?(modifierSlideLocation(of: touch)) }
      return
    }
    if nineKeySwipe.gesture == .letters {
      if let touch = touches.first { onNineKeySwipeDrag?(touch.location(in: nil), false) }
      return
    }
    // 判出九键滑动之后这次触摸不再是点按：键停在判出时的样子（输入数字时保持按下，弹出字母时松开），不随手指进出按键变化。
    guard nineKeySwipe.gesture == .none else { return }
    super.touchesMoved(touches, with: event)
    if nineKeySwipe.gesture != .none { isHighlighted = nineKeySwipe.gesture == .digit }
  }

  /// 手指滑出按键后仍算作有效点击的最大容差（参考 KeyboardKit `releaseOutsideTolerance`），防止误滑出几十 pt 跨越他行时依然触发原按键。
  var releaseOutsideTolerance: CGFloat = 24

  func acceptsRelease(at location: CGPoint) -> Bool {
    bounds.insetBy(dx: -releaseOutsideTolerance, dy: -releaseOutsideTolerance).contains(location)
  }

  override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
    // 按下时已经出过声、振过，这次松手里执行的动作不再重复（#10768）。
    Self.releasing(self) { endTouches(touches, with: event) }
  }

  private func endTouches(_ touches: Set<UITouch>, with event: UIEvent?) {
    if Self.activeRolloverKey === self { Self.activeRolloverKey = nil }
    if let endHandler = onModifierSlideEnd {
      let wasSlide = modifierSlideActive
      modifierSlideActive = false
      if endHandler(touches.first.map { modifierSlideLocation(of: $0) }, false) || wasSlide {
        super.touchesCancelled(touches, with: event)
        resetCornerHint()
        touchDownLocation = nil
        return
      }
    }
    if committedByRollover {
      committedByRollover = false
      resetCornerHint()
      touchDownLocation = nil
      super.touchesCancelled(touches, with: event)
      return
    }
    let swiped = nineKeySwipe.finish()
    if swiped != .none {
      // 和角标一样取消而不是结束这次触摸，按键自己的点按不会再触发；还原键面之后再上屏，上屏引起的重画看到的是原来的键面。
      super.touchesCancelled(touches, with: event)
      restoreNineKeySwipeFace()
      resetCornerHint()
      touchDownLocation = nil
      if swiped == .digit { onNineKeySwipe?(.digit) }
      else if swiped == .letters { onNineKeySwipeDrag?(touches.first?.location(in: nil), true) }
      return
    }
    guard cornerHintTriggered, let hint = cornerHint else {
      resetCornerHint()
      if let touch = touches.first, !acceptsRelease(at: touch.location(in: self)) {
        super.touchesCancelled(touches, with: event)
        touchDownLocation = nil
        return
      }
      // 松手输入时按键的动作在这里面同步执行并取走按下点；手指大幅滑出容差后松开不再误输入。
      super.touchesEnded(touches, with: event)
      touchDownLocation = nil
      return
    }
    // 取消而不是结束这次触摸，与 Android 给按键发 `ACTION_CANCEL` 一样：按下反馈和预览消失，`touchUpInside` 不会触发。
    super.touchesCancelled(touches, with: event)
    resetCornerHint()
    touchDownLocation = nil
    onCornerHint?(hint)
  }

  override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
    if Self.activeRolloverKey === self { Self.activeRolloverKey = nil }
    committedByRollover = false
    if let endHandler = onModifierSlideEnd {
      modifierSlideActive = false
      _ = endHandler(nil, true)
    }
    // 触摸被滑行输入、横滑移光标或长按接管，或被系统取消时，什么也不输入；已经换成数字的键面还原。
    let wasLetters = nineKeySwipe.finish() == .letters
    restoreNineKeySwipeFace()
    resetCornerHint()
    touchDownLocation = nil
    super.touchesCancelled(touches, with: event)
    if wasLetters { onNineKeySwipeDragCancelled?() }
  }

  /// 判出九键滑动的那一刻：取消这个键的长按（之后不会再弹长按菜单），点按由 `touchesEnded` 改成取消。输入数字时键保持按下、键面换成数字、角标藏起；弹出字母时立刻回调。
  private func beginNineKeySwipe(_ gesture: NineKeySwipePolicy.Gesture, digit: Int) {
    touchDownLocation = nil
    for hold in gestureRecognizers ?? [] where hold is UILongPressGestureRecognizer {
      let enabled = hold.isEnabled
      hold.isEnabled = false
      hold.isEnabled = enabled
    }
    switch gesture {
    case .digit:
      if nineKeySwipeRestingFace == nil {
        nineKeySwipeRestingFace = (configuration?.title, nineKeySwipeHint?.isHidden ?? true)
      }
      configuration?.title = String(digit)
      nineKeySwipeHint?.isHidden = true
      previewTitleOverride = String(digit)
      isHighlighted = true
    case .letters:
      isHighlighted = false
      onNineKeySwipe?(.letters)
    case .none:
      break
    }
  }

  private func restoreNineKeySwipeFace() {
    guard let face = nineKeySwipeRestingFace else { return }
    nineKeySwipeRestingFace = nil
    configuration?.title = face.title
    nineKeySwipeHint?.isHidden = face.hintHidden
    previewTitleOverride = nil
  }

  /// 这个键所在的键区。按键的祖先里最近的 `KeyAreaStackView`；不在键区里（面板、候选栏）时为 nil。
  private var keyArea: KeyAreaStackView? {
    var node = superview
    while let current = node {
      if let area = current as? KeyAreaStackView { return area }
      node = current.superview
    }
    return nil
  }

  private func triggerCornerHint(_ hint: String) {
    if Self.activeRolloverKey === self { Self.activeRolloverKey = nil }
    // 这一下输入的是角标，不是字母，按下点不再有用。
    touchDownLocation = nil
    cornerHintTriggered = true
    cornerHintHold?.invalidate()
    cornerHintHold = nil
    previewTitleOverride = hint
  }

  private func resetCornerHint() {
    cornerHintHold?.invalidate()
    cornerHintHold = nil
    cornerHintTriggered = false
    previewTitleOverride = nil
  }

  private static let sharedFeedbackDefaults = KeyboardFeedbackPreference.defaults
  /// 复用按键放大预览视图（最多保留 4 个供多指连打），避免每次按键都重新分配 `UIView`/`CAShapeLayer`/`UILabel`。
  private static var previewPool: [KeyPressPreviewView] = []
  /// 当前正处于 55ms 最小驻留倒计时的弹泡所属按键；切按新键或内存告警时立即回收，防止重叠或残留。
  private static var pendingPreviewReleaseButtons: [WeakKeyRef] = []
  /// 当前缓存池中的空闲预览视图数量（供内存告警测试断言）。
  static var previewPoolCount: Int { previewPool.count }
  /// 按 `(皮肤, 明暗模式)` 缓存解析好的预览气泡颜色，避免每次按下都新建 3 个动态 `UIColor` 闭包。
  private static var cachedPreviewPalette: (
    skin: KeyboardTheme,
    style: UIUserInterfaceStyle,
    fill: UIColor,
    border: UIColor,
    text: UIColor,
    monospaced: Bool
  )?

  /// 内存告警或挂起前清空按键放大预览复用池与解析色缓存，归还常驻图层内存。
  static func clearCachesForMemoryPressure() {
    dismissPendingPressPreviews(except: nil)
    previewPool.removeAll(keepingCapacity: false)
    cachedPreviewPalette = nil
  }

  /// 立即收起其余按键尚未结束驻留的预览气泡并归还复用池，避免极快连打时多个弹泡重叠。
  private static func dismissPendingPressPreviews(except incoming: KeyboardKeyButton?) {
    guard !pendingPreviewReleaseButtons.isEmpty else { return }
    let refs = pendingPreviewReleaseButtons
    pendingPreviewReleaseButtons.removeAll(keepingCapacity: true)
    for ref in refs {
      guard let button = ref.button else { continue }
      if button === incoming {
        pendingPreviewReleaseButtons.append(ref)
        continue
      }
      button.removePressPreviewImmediate()
    }
  }

  private weak var cachedPreviewHost: UIView?
  private var pressPreviewBeganAt: CFTimeInterval = 0
  private var pendingPreviewReleaseWork: DispatchWorkItem?

  private func updatePressPreview() {
    let previewEnabled = KeyboardFeedbackPreference.keyPreviewEnabled(in: Self.sharedFeedbackDefaults)
    guard showsPressPreview, isHighlighted, isEnabled,
          traitCollection.userInterfaceIdiom == .phone,
          previewEnabled,
          let title = previewTitleOverride ?? configuration?.title, !title.isEmpty,
          let host = pressPreviewHost else {
      if !previewEnabled || !isEnabled || window == nil {
        pressInitiatedByTouch = false
        removePressPreviewImmediate()
      } else {
        scheduleOrRemovePressPreview()
      }
      return
    }
    pendingPreviewReleaseWork?.cancel()
    pendingPreviewReleaseWork = nil
    Self.dismissPendingPressPreviews(except: self)
    let wasAlreadyShowing = pressPreview != nil
    let preview = pressPreview ?? Self.previewPool.popLast() ?? KeyPressPreviewView()
    preview.layer.removeAllAnimations()
    preview.alpha = 1
    if preview.superview !== host {
      preview.removeFromSuperview()
      host.addSubview(preview)
    }
    preview.frame = host.bounds
    let skin = KeyboardTheme.current
    let style = traitCollection.userInterfaceStyle
    let palette: (fill: UIColor, border: UIColor, text: UIColor, monospaced: Bool)
    if usesLokeyPreviewStyle && skin.design == nil && (skin.isNative || skin.id == GlobalThemeCatalog.systemId) {
      palette = (
        LokeyVisualStyle.calloutFill.resolvedColor(with: traitCollection),
        LokeyVisualStyle.calloutBorder.resolvedColor(with: traitCollection),
        LokeyVisualStyle.foreground.resolvedColor(with: traitCollection),
        skin.usesMonospacedFont
      )
    } else if let cached = Self.cachedPreviewPalette, cached.skin == skin, cached.style == style {
      palette = (cached.fill, cached.border, cached.text, cached.monospaced)
    } else {
      let resolvedFill = skin.calloutBackground.resolvedColor(with: traitCollection)
      let resolvedBorder = skin.calloutBorder.resolvedColor(with: traitCollection)
      let resolvedText = skin.keyForeground.resolvedColor(with: traitCollection)
      let monospaced = skin.usesMonospacedFont
      Self.cachedPreviewPalette = (skin, style, resolvedFill, resolvedBorder, resolvedText, monospaced)
      palette = (resolvedFill, resolvedBorder, resolvedText, monospaced)
    }
    // 取未经变换的 frame：按键可能已经缩放到一半。
    let key = superview?.convert(untransformedFrame, to: host) ?? convert(bounds, to: host)
    let footRadius = resolvedPressPreviewFootRadius
    let pressStyle: KeyboardPressStyle = pressFeedback == .lokeyKey
      ? .crisp
      : KeyboardFeedbackPreference.pressStyle(in: Self.sharedFeedbackDefaults)
    preview.show(title, key: key, wide: KeyPressPreviewView.isWide(key: bounds.width, letter: rowLetterWidth),
                 fill: palette.fill, border: palette.border, text: palette.text, monospaced: palette.monospaced,
                 bottomRadius: footRadius, lokey: usesLokeyPreviewStyle,
                 pressStyle: pressStyle, animatePopIn: animatesPressFeedback && !wasAlreadyShowing)
    if !wasAlreadyShowing {
      pressPreviewBeganAt = CACurrentMediaTime()
    }
    pressPreview = preview
  }

  /// 按键静止时在父视图坐标系里的 frame，不受按下变换影响。
  private var untransformedFrame: CGRect {
    CGRect(x: center.x - bounds.width / 2, y: center.y - bounds.height / 2, width: bounds.width, height: bounds.height)
  }

  /// 这个键所在行里普通字母键的宽度，即显示预览的可见按键里最窄的那个。设计稿给伸展超过 1.2 个字母宽的按键加宽气泡，这个伸展是相对本行而言的。
  private var rowLetterWidth: CGFloat {
    var minimum = CGFloat.greatestFiniteMagnitude
    for view in superview?.subviews ?? [] {
      guard let key = view as? KeyboardKeyButton, key.showsPressPreview, !key.isHidden, key.bounds.width > 0 else { continue }
      if key.bounds.width < minimum { minimum = key.bounds.width }
    }
    return minimum.isFinite ? minimum : bounds.width
  }

  private func scheduleOrRemovePressPreview() {
    let initiatedByTouch = pressInitiatedByTouch || forcesMinimumPreviewHoldForTesting
    pressInitiatedByTouch = false
    guard pressPreview != nil else {
      pressPreviewBeganAt = 0
      return
    }
    let remaining = (initiatedByTouch && animatesPressFeedback)
      ? Self.remainingPressFlashDelay(pressBeganAt: pressPreviewBeganAt, now: CACurrentMediaTime())
      : 0
    pressPreviewBeganAt = 0
    guard remaining > 0.002 else {
      removePressPreviewImmediate()
      return
    }
    pendingPreviewReleaseWork?.cancel()
    Self.pendingPreviewReleaseButtons.removeAll { $0.button == nil || $0.button === self }
    Self.pendingPreviewReleaseButtons.append(WeakKeyRef(button: self))
    let work = DispatchWorkItem { [weak self] in
      guard let self else { return }
      self.pendingPreviewReleaseWork = nil
      Self.pendingPreviewReleaseButtons.removeAll { $0.button == nil || $0.button === self }
      guard !(self.isHighlighted && self.isEnabled) else { return }
      self.fadeOutAndRecyclePressPreview()
    }
    pendingPreviewReleaseWork = work
    DispatchQueue.main.asyncAfter(deadline: .now() + remaining, execute: work)
  }

  private func fadeOutAndRecyclePressPreview() {
    guard let preview = pressPreview else { return }
    let pressStyle = KeyboardFeedbackPreference.pressStyle(in: Self.sharedFeedbackDefaults)
    guard !UIAccessibility.isReduceMotionEnabled, pressStyle != .crisp, window != nil else {
      removePressPreviewImmediate()
      return
    }
    UIView.animate(
      withDuration: 0.04,
      delay: 0,
      options: [.beginFromCurrentState, .allowUserInteraction, .curveEaseOut],
      animations: { preview.alpha = 0 },
      completion: { [weak self, weak preview] finished in
        guard let self, let preview, self.pressPreview === preview else { return }
        if finished || !(self.isHighlighted && self.isEnabled) {
          self.removePressPreviewImmediate()
        }
      }
    )
  }

  private func removePressPreview() {
    removePressPreviewImmediate()
  }

  private func removePressPreviewImmediate() {
    pendingPreviewReleaseWork?.cancel()
    pendingPreviewReleaseWork = nil
    pressPreviewBeganAt = 0
    Self.pendingPreviewReleaseButtons.removeAll { $0.button == nil || $0.button === self }
    guard let preview = pressPreview else { return }
    preview.layer.removeAllAnimations()
    preview.alpha = 1
    preview.removeFromSuperview()
    pressPreview = nil
    if Self.previewPool.count < 4, !Self.previewPool.contains(where: { $0 === preview }) {
      Self.previewPool.append(preview)
    }
  }

  /// 外部弹出长按选择气泡（`KeyActionCalloutView`）时收起按键放大预览，避免两层气泡重叠。
  func cancelPressPreview() {
    removePressPreview()
  }

  /// The keyboard's root view: the callout reaches above the key's row, so it cannot live inside the row's stack view.
  private var pressPreviewHost: UIView? {
    if let cachedPreviewHost { return cachedPreviewHost }
    var responder: UIResponder? = next
    while let current = responder {
      if let controller = current as? UIViewController {
        cachedPreviewHost = controller.view
        return controller.view
      }
      responder = current.next
    }
    return nil
  }

  /// Shift, delete, 123, the symbol, globe, language and Tab keys: they take the theme's function-key fill (`kb.spec`) rather than the letter-key fill whenever the keyboard is recoloured.
  var isFunctionKey = false

  /// How many lines the title is allowed to take, or nil to leave UIKit's own choice alone.
  ///
  /// Assigning `titleLabel?.numberOfLines` right after a configuration does not hold: UIKit
  /// applies the configuration on its own schedule and rebuilds the title label while doing it,
  /// so the value is back to 0 by the time the button lays out. For a candidate chip that means
  /// wrapping onto a second line the strip has no room for -- the chip grows downward instead of
  /// truncating. Re-applying it on every layout pass is what makes the limit stick.
  var titleLineCount: Int? {
    didSet {
      guard titleLineCount != oldValue else { return }
      setNeedsLayout()
    }
  }

  private var appliedShadowBounds: CGRect?
  private var appliedShadowRadius: CGFloat?
  var bottomHintLabel: KeyboardBottomHintLabel?

  override func layoutSubviews() {
    super.layoutSubviews()
    bottomHintLabel?.layout(in: bounds)
    // 按钮自己的布局才能看到最终尺寸。控制器不再遍历整棵视图树重复更新阴影；
    // 按钮尺寸和圆角不变时，候选更新引发的布局也不必重建路径。
    if layer.shadowOpacity > 0 {
      let radius = configuration?.background.cornerRadius ?? KeyboardTheme.current.cornerRadius
      let clamped = max(min(radius, min(bounds.width, bounds.height) / 2), 0)
      if appliedShadowBounds != bounds || appliedShadowRadius != clamped || layer.shadowPath == nil {
        layer.shadowPath = Self.roundedKeyShadowPath(in: bounds, cornerRadius: clamped)
        appliedShadowBounds = bounds
        appliedShadowRadius = clamped
      }
    }
    if let shade = pressShade, shade.opacity > 0 { layoutPressShade() }
    if (pressGlowLayer?.opacity ?? 0) > 0 || (pressRimLayer?.opacity ?? 0) > 0 {
      layoutPressGlowAndRim()
    }
    guard let lines = titleLineCount else { return }
    if titleLabel?.numberOfLines != lines { titleLabel?.numberOfLines = lines }
  }
}

/// 按键气泡（参考 KeyboardKit `KeyboardCalloutStyle.standard`）：放大头部（圆角 `10pt`）经平滑颈部曲线（`curveSize 8×15`）
/// 一体化落入下方的 `9pt` 按键底座。它放在键盘的根视图里，才能伸到按键所在行的上方。
final class KeyPressPreviewView: UIView {
  struct Geometry: Equatable {
    /// 气泡。
    var head: CGRect
    /// 它所属的按键。
    var key: CGRect
  }

  static let height: CGFloat = 54
  /// 气泡下边缘向下压过按键上边缘的距离。
  static let overlap: CGFloat = 6
  /// 对齐 KeyboardKit `KeyboardCalloutStyle.standard`：头部圆角 `10pt`，底座与 Liquid Glass 按键一致 `9pt`，过渡曲线 `8×15`。
  static let topRadius: CGFloat = 10
  static let bottomRadius: CGFloat = 9
  static let curveSize = CGSize(width: 8, height: 15)
  static let fontSize: CGFloat = 30
  static let widthFactor: CGFloat = 1.38
  static let wideWidthFactor: CGFloat = 1.5
  /// 伸展宽度超过这么多个字母的按键用 `wideWidthFactor`。
  static let wideKeyThreshold: CGFloat = 1.2

  /// 在普通字母键宽 `letter` 点的行里，宽 `key` 点的按键是否算宽键。
  static func isWide(key: CGFloat, letter: CGFloat) -> Bool {
    letter > 0 && key > letter * wideKeyThreshold
  }

  /// `key` 的气泡位置，两者都在 `bounds` 的坐标系里：与按键居中对齐，在键盘左右边缘处向内收，下边缘比按键上边缘低 `overlap`。按键上方空间不够时气泡变矮：扩展的窗口止于 `bounds`，画到外面的部分会被系统裁掉。
  static func geometry(key: CGRect, in bounds: CGRect, wide: Bool = false, lokey: Bool = false) -> Geometry {
    let rawWidth: CGFloat = lokey
      ? max(key.width * LokeyVisualStyle.calloutWidthFactor, LokeyVisualStyle.calloutMinimumWidth)
      : key.width * (wide ? wideWidthFactor : widthFactor)
    let width = min(rawWidth, bounds.width)
    let x = min(max(key.midX - width / 2, bounds.minX), bounds.maxX - width)
    let bottom = key.minY + overlap
    let targetHeight = lokey ? LokeyVisualStyle.calloutHeight : Self.height
    let height = max(min(targetHeight, bottom - bounds.minY), 0)
    return Geometry(head: CGRect(x: x, y: bottom - height, width: width, height: height), key: key)
  }

  private let shape = CAShapeLayer()
  private let label = UILabel()
  private var lastFontSize: CGFloat = -1
  private var lastFontMonospaced = false

  override init(frame: CGRect) {
    super.init(frame: frame)
    isUserInteractionEnabled = false
    isAccessibilityElement = false
    accessibilityElementsHidden = true
    layer.addSublayer(shape)
    // 对齐 KeyboardKit `KeyboardCalloutStyle.standard`（shadowRadius 5）的轻盈原生投影与 0.5pt 细描边。
    shape.shadowColor = UIColor.black.cgColor
    shape.shadowOpacity = 0.14
    shape.shadowRadius = 5
    shape.shadowOffset = CGSize(width: 0, height: 2)
    shape.strokeColor = UIColor.black.withAlphaComponent(0.12).cgColor
    shape.lineWidth = 0.5
    label.textAlignment = .center
    label.adjustsFontSizeToFitWidth = true
    label.minimumScaleFactor = 0.5
    addSubview(label)
  }
  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  var text: String? { label.text }

  func show(_ title: String, key: CGRect, wide: Bool, fill: UIColor, border: UIColor, text: UIColor, monospaced: Bool,
            bottomRadius: CGFloat = KeyPressPreviewView.bottomRadius, lokey: Bool = false,
            pressStyle: KeyboardPressStyle = .native, animatePopIn: Bool = false) {
    let geometry = Self.geometry(key: key, in: bounds, wide: wide, lokey: lokey)
    let path = Self.path(for: geometry, bottomRadius: bottomRadius)
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    shape.frame = bounds
    shape.path = path
    shape.shadowPath = path
    shape.fillColor = fill.cgColor
    shape.strokeColor = border.cgColor
    CATransaction.commit()
    // 被窗口顶部压矮的气泡，字符仍留在气泡内。
    let size = min(Self.fontSize, geometry.head.height * 0.62)
    if size != lastFontSize || monospaced != lastFontMonospaced {
      label.font = monospaced ? .monospacedSystemFont(ofSize: size, weight: .regular) : .systemFont(ofSize: size, weight: .regular)
      lastFontSize = size
      lastFontMonospaced = monospaced
    }
    label.textColor = text
    if label.text != title { label.text = title }
    label.frame = geometry.head.insetBy(dx: 4, dy: 2)

    // 仅在表现层施加极短弹出微缩放，不修改模型层 `frame`/`transform`。
    if animatePopIn, !UIAccessibility.isReduceMotionEnabled, pressStyle != .crisp {
      let pop = CAKeyframeAnimation(keyPath: "transform.scale")
      if pressStyle == .jelly {
        pop.values = [0.92, 1.035, 1.0]
        pop.keyTimes = [0.0, 0.55, 1.0]
        pop.duration = 0.07
      } else {
        pop.values = [0.95, 1.0]
        pop.keyTimes = [0.0, 1.0]
        pop.duration = 0.045
      }
      pop.timingFunction = CAMediaTimingFunction(name: .easeOut)
      pop.isRemovedOnCompletion = true
      label.layer.add(pop, forKey: "msime.previewPop")
    }
  }

  /// 绘制由「放大气泡 + 平滑颈部曲线 + 底座按键」构成的一体化轮廓。
  static func path(for geometry: Geometry, bottomRadius: CGFloat = KeyPressPreviewView.bottomRadius) -> CGPath {
    let head = geometry.head, key = geometry.key
    guard !head.isEmpty, !key.isEmpty, key.height > 0 else {
      return UIBezierPath(roundedRect: head, cornerRadius: topRadius).cgPath
    }
    let headRadius = min(topRadius, min(head.width, head.height) / 2)
    let footRadius = min(bottomRadius, min(key.width, key.height) / 2)
    let leftFlare = max(0, key.minX - head.minX)
    let rightFlare = max(0, head.maxX - key.maxX)
    // 气泡下沿落在 key.minY + overlap 处，颈部曲线从 head 上缘略上方滑顺收敛到底座键宽。
    let neckTopY = max(head.minY + headRadius, key.minY - 2)
    let neckBottomY = min(key.maxY - footRadius, neckTopY + min(curveSize.height, max(8, key.height * 0.45)))

    let path = UIBezierPath()
    path.move(to: CGPoint(x: head.minX + headRadius, y: head.minY))
    path.addLine(to: CGPoint(x: head.maxX - headRadius, y: head.minY))
    path.addArc(withCenter: CGPoint(x: head.maxX - headRadius, y: head.minY + headRadius), radius: headRadius,
                startAngle: -.pi / 2, endAngle: 0, clockwise: true)

    // 右侧：从气泡头部外沿经 S 形曲线收敛到按键右沿。
    if rightFlare >= 1 {
      let rShoulder = min(headRadius * 0.6, max(2, neckTopY - (head.minY + headRadius)))
      let curveTop = max(head.minY + headRadius, neckTopY - rShoulder)
      path.addLine(to: CGPoint(x: head.maxX, y: curveTop))
      path.addCurve(
        to: CGPoint(x: key.maxX, y: neckBottomY),
        controlPoint1: CGPoint(x: head.maxX, y: curveTop + (neckBottomY - curveTop) * 0.6),
        controlPoint2: CGPoint(x: key.maxX, y: curveTop + (neckBottomY - curveTop) * 0.4))
    } else {
      path.addLine(to: CGPoint(x: key.maxX, y: neckBottomY))
    }

    path.addLine(to: CGPoint(x: key.maxX, y: key.maxY - footRadius))
    path.addArc(withCenter: CGPoint(x: key.maxX - footRadius, y: key.maxY - footRadius), radius: footRadius,
                startAngle: 0, endAngle: .pi / 2, clockwise: true)
    path.addLine(to: CGPoint(x: key.minX + footRadius, y: key.maxY))
    path.addArc(withCenter: CGPoint(x: key.minX + footRadius, y: key.maxY - footRadius), radius: footRadius,
                startAngle: .pi / 2, endAngle: .pi, clockwise: true)

    // 左侧：从按键左沿经 S 形曲线展开到气泡头部左沿。
    if leftFlare >= 1 {
      let lShoulder = min(headRadius * 0.6, max(2, neckTopY - (head.minY + headRadius)))
      let curveTop = max(head.minY + headRadius, neckTopY - lShoulder)
      path.addLine(to: CGPoint(x: key.minX, y: neckBottomY))
      path.addCurve(
        to: CGPoint(x: head.minX, y: curveTop),
        controlPoint1: CGPoint(x: key.minX, y: curveTop + (neckBottomY - curveTop) * 0.4),
        controlPoint2: CGPoint(x: head.minX, y: curveTop + (neckBottomY - curveTop) * 0.6))
    } else {
      path.addLine(to: CGPoint(x: head.minX, y: neckBottomY))
    }

    path.addLine(to: CGPoint(x: head.minX, y: head.minY + headRadius))
    path.addArc(withCenter: CGPoint(x: head.minX + headRadius, y: head.minY + headRadius), radius: headRadius,
                startAngle: .pi, endAngle: -.pi / 2, clockwise: true)
    path.close()
    return path.cgPath
  }
}

/// 长按/反滑弹出多选气泡（参考 KeyboardKit `KeyboardActionCallout` + `KeyboardCalloutStyle.standard`）：
/// 统一采用 10pt 圆角、`calloutBackground`/`calloutBorder` 配色与轻量投影，并在同一次按压中支持横向拖选与移出取消；
/// 仅在原地轻按并直接抬手时保留气泡等待点选，兼容原有点击交互与无障碍操作。
final class KeyActionCalloutView: UIStackView {
  static let dragActivationDistance: CGFloat = 8
  static let itemSize = CGSize(width: 36, height: 38)

  let options: [String]
  /// 拖选期间高亮项发生变化时回调，用于触发轻微的选格触感反馈。
  var onHighlightChanged: ((Int?) -> Void)?
  private(set) var optionButtons: [UIButton] = []
  private(set) var highlightedIndex: Int? {
    didSet {
      if oldValue != highlightedIndex {
        applyHighlightAppearance()
        onHighlightChanged?(highlightedIndex)
      }
    }
  }
  private(set) var hasEnteredSelection = false
  private var dragAnchorInCallout: CGPoint?
  private let skin: KeyboardTheme

  init(options: [String], skin: KeyboardTheme, onSelect: @escaping (String) -> Void) {
    self.options = options
    self.skin = skin
    super.init(frame: .zero)
    axis = .horizontal
    spacing = 4
    let hasWideOption = options.contains { $0.count > 1 }
    distribution = hasWideOption ? .fill : .fillEqually
    accessibilityIdentifier = "nineKeyHoldOptions"
    backgroundColor = skin.calloutBackground
    layer.cornerRadius = KeyPressPreviewView.topRadius
    layer.cornerCurve = .continuous
    layer.borderWidth = 0.5
    layer.shadowColor = UIColor.black.cgColor
    layer.shadowOpacity = 0.14
    layer.shadowRadius = 5
    layer.shadowOffset = CGSize(width: 0, height: 2)
    isLayoutMarginsRelativeArrangement = true
    layoutMargins = UIEdgeInsets(top: 5, left: 5, bottom: 5, right: 5)
    translatesAutoresizingMaskIntoConstraints = false
    heightAnchor.constraint(equalToConstant: Self.itemSize.height + 10).isActive = true

    for option in options {
      var config = UIButton.Configuration.plain()
      config.contentInsets = option.count > 1 ? NSDirectionalEdgeInsets(top: 0, leading: 6, bottom: 0, trailing: 6) : .zero
      config.baseForegroundColor = skin.keyForeground
      config.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
        var outgoing = incoming
        let size: CGFloat = option.count > 1 ? 15 : 20
        outgoing.font = skin.usesMonospacedFont
          ? .monospacedSystemFont(ofSize: size, weight: .regular)
          : .systemFont(ofSize: size, weight: .regular)
        return outgoing
      }
      let item = UIButton(configuration: config, primaryAction: UIAction(title: option) { _ in onSelect(option) })
      item.accessibilityIdentifier = "nineKeyHoldOption-\(option)"
      item.accessibilityLabel = "输入 \(option)"
      item.layer.cornerRadius = 7
      item.layer.cornerCurve = .continuous
      item.clipsToBounds = true
      item.widthAnchor.constraint(greaterThanOrEqualToConstant: Self.itemSize.width).isActive = true
      item.heightAnchor.constraint(equalToConstant: Self.itemSize.height).isActive = true
      optionButtons.append(item)
      addArrangedSubview(item)
    }
    applyHighlightAppearance()
  }

  @available(*, unavailable)
  required init(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  override func layoutSubviews() {
    super.layoutSubviews()
    layer.borderColor = skin.calloutBorder.resolvedColor(with: traitCollection).cgColor
    if !bounds.isEmpty {
      layer.shadowPath = UIBezierPath(roundedRect: bounds, cornerRadius: layer.cornerRadius).cgPath
    }
  }

  private func applyHighlightAppearance() {
    for (index, button) in optionButtons.enumerated() {
      let selected = index == highlightedIndex
      button.backgroundColor = selected ? skin.accent : .clear
      button.configuration?.baseForegroundColor = selected ? skin.onAccent : skin.keyForeground
    }
  }

  func beginDrag(at windowPoint: CGPoint?) {
    hasEnteredSelection = false
    highlightedIndex = nil
    dragAnchorInCallout = windowPoint.map { convert($0, from: nil) }
  }

  func trackDrag(at windowPoint: CGPoint?, ended: Bool, triggerKey: UIView,
                 onCommit: (String) -> Void, onCancel: () -> Void) {
    layoutIfNeeded()
    if let windowPoint {
      let point = convert(windowPoint, from: nil)
      if dragAnchorInCallout == nil {
        dragAnchorInCallout = point
        if !ended { return }
      }
      let anchor = dragAnchorInCallout ?? point
      let triggerFrame = triggerKey.superview?.convert(triggerKey.frame, to: self) ?? triggerKey.bounds
      highlightedIndex = Self.dragSelection(
        at: point,
        itemFrames: optionButtons.map(\.frame),
        calloutBounds: bounds,
        triggerKeyFrame: triggerFrame,
        dragAnchor: anchor,
        hasEntered: &hasEnteredSelection
      )
    }
    guard ended else { return }
    if hasEnteredSelection {
      if let index = highlightedIndex, options.indices.contains(index) {
        onCommit(options[index])
      } else {
        onCancel()
      }
    }
  }

  /// 纯几何拖选判定：当手指进入气泡矩形或相对锚点横向滑动 >= 8pt 时进入拖选；进入后按 X 列就近高亮，拖出容差区松手则取消。
  static func dragSelection(at point: CGPoint, itemFrames: [CGRect], calloutBounds: CGRect,
                            triggerKeyFrame: CGRect, dragAnchor: CGPoint, hasEntered: inout Bool) -> Int? {
    guard !itemFrames.isEmpty else { return nil }
    let minX = min(calloutBounds.minX, triggerKeyFrame.minX) - 28
    let maxX = max(calloutBounds.maxX, triggerKeyFrame.maxX) + 28
    let activeBounds = CGRect(
      x: minX,
      y: calloutBounds.minY - 32,
      width: maxX - minX,
      height: max(calloutBounds.maxY, triggerKeyFrame.maxY) - calloutBounds.minY + 56
    )
    if !hasEntered {
      let moved = hypot(point.x - dragAnchor.x, point.y - dragAnchor.y) >= dragActivationDistance
      let inStrip = moved && calloutBounds.insetBy(dx: -8, dy: -8).contains(point)
      let slidHorizontally = abs(point.x - dragAnchor.x) >= dragActivationDistance && activeBounds.contains(point)
      guard inStrip || slidHorizontally else { return nil }
      hasEntered = true
    }
    guard activeBounds.contains(point) else { return nil }
    if let direct = itemFrames.firstIndex(where: { $0.minX <= point.x && point.x <= $0.maxX }) {
      return direct
    }
    return itemFrames.enumerated().min(by: { abs($0.element.midX - point.x) < abs($1.element.midX - point.x) })?.offset
  }
}

/// 所有键盘按钮共用的按下形变：支持等比缩放、分轴果冻形变、位移微推与空格 3D 倾角，开启「减弱动态效果」或不在屏幕上时自动跳过。
enum KeyPressMotion {
  /// 设计稿里按键按下的动画时长为 .06s，工具栏的 `transform` 为 .1s。
  static func duration(for feedback: KeyboardKeyButton.PressFeedback) -> TimeInterval {
    if case .scale = feedback { return 0.1 }
    return KeyboardKeyButton.pressDuration
  }

  /// 在 `duration` 内把 `view` 等比缩放到 `scale`（1 为复原）。开启「减弱动态效果」或视图不在窗口中时，直接回到 identity，不留动画。
  static func animate(_ view: UIView, scale: CGFloat, duration: TimeInterval) {
    let target = scale == 1 ? CGAffineTransform.identity : CGAffineTransform(scaleX: scale, y: scale)
    animate(view, transform: target, duration: duration, damping: 0.86, velocity: 0.4)
  }

  /// 在 `duration` 内把 `view` 过渡到目标 2D 变换（支持分轴缩放、下沉与邻键微推），复原与弹性回位使用指定弹簧阻尼曲线。
  static func animate(
    _ view: UIView,
    transform target: CGAffineTransform,
    duration: TimeInterval,
    damping: CGFloat,
    velocity: CGFloat
  ) {
    guard !UIAccessibility.isReduceMotionEnabled, view.window != nil else {
      view.layer.removeAllAnimations()
      view.layer.transform = CATransform3DIdentity
      view.transform = .identity
      return
    }
    if duration == 0 {
      view.layer.removeAnimation(forKey: "transform")
      UIView.performWithoutAnimation { view.transform = target }
      return
    }
    guard view.transform != target else { return }
    if damping < 0.999 {
      UIView.animate(
        withDuration: max(duration, 0.14),
        delay: 0,
        usingSpringWithDamping: damping,
        initialSpringVelocity: velocity,
        options: [.allowUserInteraction, .beginFromCurrentState]
      ) {
        view.transform = target
      }
    } else {
      UIView.animate(
        withDuration: duration,
        delay: 0,
        options: [.allowUserInteraction, .beginFromCurrentState, .curveEaseOut]
      ) {
        view.transform = target
      }
    }
  }

  /// 空格键偏心按压 3D 透视倾角及其回弹（独立操作 `layer.transform`，避免与 2D `view.transform` 冲突）。
  static func animate3D(
    _ view: UIView,
    transform target: CATransform3D,
    duration: TimeInterval,
    damping: CGFloat,
    velocity: CGFloat
  ) {
    guard !UIAccessibility.isReduceMotionEnabled, view.window != nil else {
      view.layer.removeAllAnimations()
      view.layer.transform = CATransform3DIdentity
      view.transform = .identity
      return
    }
    if duration == 0 {
      view.layer.removeAnimation(forKey: "transform")
      CATransaction.begin()
      CATransaction.setDisableActions(true)
      view.layer.transform = target
      CATransaction.commit()
      return
    }
    let fromTransform = view.layer.presentation()?.transform ?? view.layer.transform
    let anim: CABasicAnimation
    if damping < 0.999 {
      let spring = CASpringAnimation(keyPath: "transform")
      let mass: CGFloat = 1.0
      let response = max(0.10, duration * 0.55)
      let stiffness = pow((2 * .pi) / response, 2)
      spring.mass = mass
      spring.stiffness = stiffness
      spring.damping = 2 * damping * sqrt(stiffness * mass)
      spring.initialVelocity = velocity
      spring.duration = max(duration, spring.settlingDuration)
      anim = spring
    } else {
      let basic = CABasicAnimation(keyPath: "transform")
      basic.duration = duration
      basic.timingFunction = CAMediaTimingFunction(name: .easeOut)
      anim = basic
    }
    anim.fromValue = NSValue(caTransform3D: fromTransform)
    anim.toValue = NSValue(caTransform3D: target)
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    view.layer.transform = target
    CATransaction.commit()
    view.layer.add(anim, forKey: "transform")
  }
}

/// Candidate chips highlight immediately, but a drag still belongs to the strip.
final class CandidateScrollView: UIScrollView {
  /// 每次布局结束后通知外部同步独立选中框几何（如屏幕旋转、候选栏高度缩放等场景）。
  var onLayoutSubviews: (() -> Void)?
  /// 边缘柔化遮罩配置（设为 `nil` 时禁用遮罩）。
  var edgeFadePreset: CandidateScrollEdgeFadeMask.Preset? = .standard {
    didSet {
      if let preset = edgeFadePreset {
        edgeFadeMask.preset = preset
        setNeedsLayout()
      } else {
        edgeFadeMask.detach(from: self)
      }
    }
  }
  private(set) lazy var edgeFadeMask = CandidateScrollEdgeFadeMask(axis: .horizontal, preset: .standard)

  override init(frame: CGRect) {
    super.init(frame: frame)
    delaysContentTouches = false
    disableEdgeEffects()
    layer.cornerRadius = 8
    layer.cornerCurve = .continuous
  }

  required init?(coder: NSCoder) {
    super.init(coder: coder)
    delaysContentTouches = false
    disableEdgeEffects()
    layer.cornerRadius = 8
    layer.cornerCurve = .continuous
  }

  override func layoutSubviews() {
    super.layoutSubviews()
    if let preset = edgeFadePreset {
      edgeFadeMask.preset = preset
      edgeFadeMask.update(for: self)
    }
    onLayoutSubviews?()
  }

  override func touchesShouldCancel(in view: UIView) -> Bool {
    if view is KeyboardKeyButton { return true }
    return super.touchesShouldCancel(in: view)
  }

}

/// 九键拼音列只在固定宽度内竖排按钮；内容变化不向整套键盘传播排列约束。
final class KeyboardSpellingScrollView: UIScrollView {
  var buttons: [UIButton] = [] { didSet { setNeedsLayout() } }
  private let edgeFadeMask = CandidateScrollEdgeFadeMask(axis: .vertical, preset: .standard)

  override func layoutSubviews() {
    super.layoutSubviews()
    var y: CGFloat = 0
    for button in buttons where !button.isHidden {
      let height = ceil(button.intrinsicContentSize.height)
      let frame = CGRect(x: 0, y: y, width: bounds.width, height: height)
      if button.frame != frame { button.frame = frame }
      y += height + 6
    }
    let size = CGSize(width: bounds.width, height: max(0, y - 6))
    if contentSize != size { contentSize = size }
    edgeFadeMask.update(for: self)
  }
}

/// 九键字母层用自定义符号表时的左列：每项等高，不超过一屏（`visibleRowLimit`，与九宫格三行对齐）时按实际项数均分左列高度，超过时一屏放满、其余上下滚动；每项会矮于 28pt（`NineKeySidebar.minRowHeight`）时少放几项。按帧排列，表变了不向整套键盘传播约束。
final class NineKeySidebarScrollView: UIScrollView {
  var buttons: [UIButton] = [] { didSet { setNeedsLayout() } }
  var visibleRowLimit = NineKeySidebar.letterVisibleRows { didSet { setNeedsLayout() } }

  override init(frame: CGRect) {
    super.init(frame: frame)
    configure()
  }

  required init?(coder: NSCoder) {
    super.init(coder: coder)
    configure()
  }

  private func configure() {
    // 与 `CandidateScrollView` 一样：按下当场有反馈，手指一滑就交给滚动。
    delaysContentTouches = false
    showsVerticalScrollIndicator = true
    showsHorizontalScrollIndicator = false
    disableEdgeEffects()
  }

  override func touchesShouldCancel(in view: UIView) -> Bool {
    if view is KeyboardKeyButton { return true }
    return super.touchesShouldCancel(in: view)
  }

  /// 此刻一屏放几项。
  var visibleRows: Int {
    NineKeySidebar.visibleRows(count: buttons.count, limit: visibleRowLimit, height: bounds.height)
  }

  override func layoutSubviews() {
    super.layoutSubviews()
    let rows = visibleRows
    let height = rows > 0 ? bounds.height / CGFloat(rows) : 0
    for (index, button) in buttons.enumerated() {
      let frame = CGRect(x: 0, y: CGFloat(index) * height, width: bounds.width, height: height)
      if button.frame != frame { button.frame = frame }
    }
    let size = CGSize(width: bounds.width, height: height * CGFloat(buttons.count))
    if contentSize != size { contentSize = size }
  }
}
