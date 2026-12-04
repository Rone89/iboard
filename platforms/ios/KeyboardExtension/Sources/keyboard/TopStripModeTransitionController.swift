import QuartzCore
import UIKit

/// 顶栏「空闲常驻工具栏 ↔ 组字/联想候选栏」双向动画交接与展开按钮高亮控制器（对齐 Y 键盘 Build 25）。
///
/// - 模型态显隐（`isHidden`）始终同步立即落位，保证零布局抖动、零点击竞争且与无窗口同步单测完全兼容；
/// - 在屏且未关闭动画时：
///   - 工具栏 → 候选栏：可见工具栏图标以非交互轻量替身按当前切换样式方向 `0.12s`/`0.16s` `easeOut` 退场，同时候选词与展开按钮弹簧入场；
///   - 候选栏 → 工具栏：旧候选词与旧选中框在顶栏容器内播退场残影，工具栏各可见按钮按 `min(i, 6) * stagger` 挂载 `"candidate.*"` 弹簧级联入场；
/// - 展开按钮按下/抬起与切换时，背景高亮层以 `"candidateToggle"` 弹簧动画平滑过渡透明度。
@MainActor
final class TopStripModeTransitionController {
  static let toggleHighlightAnimationKey = "candidateToggle"
  static let expandControlEntryResponse: CFTimeInterval = 0.26
  static let expandControlEntryDamping: CGFloat = 0.86

  private var lastShowsCandidates: Bool?
  private var lastExpandControlsVisible = false
  private(set) var transitionGeneration: UInt64 = 0
  private(set) var activeTransientGhosts: [UIView] = []
  private weak var configuredExpandButton: UIButton?
  private var expandHighlightLayer: CAShapeLayer?

  /// 重置控制器追踪态并立即清理所有过渡残影与图层动画。
  func reset(shortcutBar: UIStackView? = nil, expandControls: [UIView] = []) {
    transitionGeneration &+= 1
    lastShowsCandidates = nil
    lastExpandControlsVisible = false
    clearTransientGhosts()
    if let shortcutBar {
      for subview in shortcutBar.arrangedSubviews {
        CandidateStripTransitionAnimator.removeCandidateAnimations(from: subview.layer)
      }
    }
    for control in expandControls {
      CandidateStripTransitionAnimator.removeCandidateAnimations(from: control.layer)
    }
    expandHighlightLayer?.removeAnimation(forKey: Self.toggleHighlightAnimationKey)
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    expandHighlightLayer?.opacity = 0
    CATransaction.commit()
  }

  /// 为展开候选按钮安装与 Y 键盘对齐的 `"candidateToggle"` 弹簧按压高亮底衬。
  func installExpandButtonHighlightIfNeeded(on button: UIButton) {
    guard configuredExpandButton !== button else { return }
    configuredExpandButton = button
    let layer = CAShapeLayer()
    layer.zPosition = -1
    layer.opacity = 0
    button.layer.insertSublayer(layer, at: 0)
    expandHighlightLayer = layer

    button.addTarget(self, action: #selector(handleExpandTouchDown(_:)), for: [.touchDown, .touchDragEnter])
    button.addTarget(
      self,
      action: #selector(handleExpandTouchUp(_:)),
      for: [.touchUpInside, .touchUpOutside, .touchCancel, .touchDragExit]
    )
  }

  /// 在展开按钮布局或主题变化时同步高亮底衬几何与填充色。
  func syncExpandButtonHighlightGeometry(on button: UIButton, tintColor: UIColor) {
    guard let highlight = expandHighlightLayer, configuredExpandButton === button else { return }
    let insetBounds = button.bounds.insetBy(dx: 5, dy: 5)
    guard insetBounds.width > 2, insetBounds.height > 2 else { return }
    let radius = min(10, min(insetBounds.width, insetBounds.height) * 0.5)
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    highlight.frame = button.bounds
    highlight.path = UIBezierPath(roundedRect: insetBounds, cornerRadius: radius).cgPath
    highlight.fillColor = tintColor.withAlphaComponent(0.14).resolvedColor(with: button.traitCollection).cgColor
    CATransaction.commit()
  }

  /// 驱动展开按钮按压/释放高亮透明度的 `"candidateToggle"` 弹簧过渡。
  func setExpandButtonHighlighted(
    _ highlighted: Bool,
    on button: UIButton,
    tintColor: UIColor? = nil,
    animated: Bool = true,
    reduceMotion: Bool = UIAccessibility.isReduceMotionEnabled
  ) {
    guard let highlight = expandHighlightLayer, configuredExpandButton === button else { return }
    if let tintColor {
      syncExpandButtonHighlightGeometry(on: button, tintColor: tintColor)
    } else if highlight.path == nil {
      let fallback = button.configuration?.baseForegroundColor ?? .secondaryLabel
      syncExpandButtonHighlightGeometry(on: button, tintColor: fallback)
    }
    let targetOpacity: Float = highlighted ? 1.0 : 0.0
    let currentOpacity = highlight.presentation()?.opacity ?? highlight.opacity

    CATransaction.begin()
    CATransaction.setDisableActions(true)
    highlight.opacity = targetOpacity
    CATransaction.commit()

    guard abs(currentOpacity - targetOpacity) > 0.001 else { return }
    guard animated && !reduceMotion else {
      highlight.removeAnimation(forKey: Self.toggleHighlightAnimationKey)
      return
    }

    let response: CFTimeInterval = 0.22
    let dampingFraction: CGFloat = 0.90
    let omega = (2 * CGFloat.pi) / CGFloat(response)
    let spring = CASpringAnimation(keyPath: "opacity")
    spring.fromValue = currentOpacity
    spring.toValue = targetOpacity
    spring.mass = 1.0
    spring.stiffness = omega * omega
    spring.damping = (4 * CGFloat.pi * dampingFraction) / CGFloat(response)
    spring.initialVelocity = 0
    spring.duration = min(max(spring.settlingDuration, response), 1.0)
    spring.fillMode = .backwards
    spring.isRemovedOnCompletion = true
    if ProcessInfo.processInfo.isLowPowerModeEnabled {
      spring.preferredFrameRateRange = CAFrameRateRange(minimum: 15, maximum: 30, preferred: 30)
    }
    highlight.add(spring, forKey: Self.toggleHighlightAnimationKey)
  }

  @objc private func handleExpandTouchDown(_ sender: UIButton) {
    setExpandButtonHighlighted(true, on: sender, animated: sender.window != nil)
  }

  @objc private func handleExpandTouchUp(_ sender: UIButton) {
    setExpandButtonHighlighted(false, on: sender, animated: sender.window != nil)
  }

  /// 同步顶栏互斥可见性，并在工具栏与候选栏发生模式切换时施加双向平滑过渡动画。
  func syncMode(
    showsCandidates: Bool,
    toolbarRowHidden: Bool,
    container: UIView?,
    shortcutBar: UIStackView,
    readingRow: UIView,
    candidateContent: UIView?,
    candidateScrollView: UIScrollView,
    previousStripSnapshot: CandidateStripSnapshot?,
    style: CandidateTransitionStyle,
    reduceMotion: Bool = UIAccessibility.isReduceMotionEnabled,
    forceAnimate: Bool = false
  ) {
    let previousMode = lastShowsCandidates
    lastShowsCandidates = showsCandidates

    let hideShortcutBar = showsCandidates || toolbarRowHidden
    let hideCandidateContent = !showsCandidates
    let modeChanged = previousMode != nil && previousMode != showsCandidates
    let canAnimate = modeChanged
      && !toolbarRowHidden
      && container != nil
      && (forceAnimate || container?.window != nil)
    let resolvedSpec = canAnimate ? CandidateStripTransitionAnimator.spec(for: style, reduceMotion: reduceMotion) : nil

    // 工具栏 → 候选栏：隐藏前先捕获可见工具栏按钮的视觉替身。
    var outgoingToolbarButtons: [(frame: CGRect, ghost: UIView)] = []
    if let container, let spec = resolvedSpec, previousMode == false && showsCandidates {
      outgoingToolbarButtons = captureToolbarButtonGhosts(from: shortcutBar, in: container)
      _ = spec
    }

    UIView.performWithoutAnimation {
      if shortcutBar.isHidden != hideShortcutBar {
        shortcutBar.isHidden = hideShortcutBar
      }
      if readingRow.isHidden != hideCandidateContent {
        readingRow.isHidden = hideCandidateContent
      }
      if let candidateContent, candidateContent.isHidden != hideCandidateContent {
        candidateContent.isHidden = hideCandidateContent
      }
    }

    guard let container, let spec = resolvedSpec else {
      if modeChanged {
        clearTransientGhosts()
      }
      return
    }

    transitionGeneration &+= 1
    let generation = transitionGeneration
    clearTransientGhosts()
    let lowPowerMode = ProcessInfo.processInfo.isLowPowerModeEnabled

    if previousMode == false && showsCandidates {
      // 工具栏 → 候选栏：可见工具栏按钮按样式方向 `0.12s`/`0.16s` easeOut 退场。
      for entry in outgoingToolbarButtons {
        let ghost = entry.ghost
        if let candidateContent, candidateContent.superview === container {
          container.insertSubview(ghost, belowSubview: candidateContent)
        } else {
          container.insertSubview(ghost, at: 0)
        }
        animateTransientGhost(
          ghost,
          exit: spec.exit,
          referenceWidth: entry.frame.width,
          referenceHeight: entry.frame.height,
          generation: generation,
          lowPowerMode: lowPowerMode
        )
      }
    } else if previousMode == true && !showsCandidates {
      // 候选栏 → 工具栏：旧候选词与旧选中框在顶栏内优雅退场，常驻工具栏按钮级联弹簧入场。
      if let snapshot = previousStripSnapshot {
        spawnOutgoingCandidateGhosts(
          from: snapshot,
          sourceScrollView: candidateScrollView,
          in: container,
          below: shortcutBar,
          spec: spec,
          generation: generation,
          lowPowerMode: lowPowerMode
        )
      }
      UIView.performWithoutAnimation {
        shortcutBar.layoutIfNeeded()
      }
      let baseTime = CACurrentMediaTime()
      var visualIndex = 0
      for subview in shortcutBar.arrangedSubviews {
        guard let button = subview as? UIButton,
              !button.isHidden,
              button.alpha > 0.01 else { continue }
        CandidateStripTransitionAnimator.applyEntryAnimations(
          to: button,
          index: visualIndex,
          spec: spec,
          cadenceScale: 1.0,
          lowPowerMode: lowPowerMode,
          baseTime: baseTime
        )
        visualIndex += 1
      }
    }
  }

  /// 在展开控件（右侧展开箭头、关闭联想按钮及竖向分割线）首次随候选栏显现时补上轻巧弹簧入场。
  func animateExpandControlsVisibilityIfNeeded(
    expandButton: UIView,
    closeButton: UIView,
    divider: UIView,
    style: CandidateTransitionStyle,
    reduceMotion: Bool = UIAccessibility.isReduceMotionEnabled,
    forceAnimate: Bool = false
  ) {
    let anyVisible = !expandButton.isHidden || !closeButton.isHidden
    let becameVisible = !lastExpandControlsVisible && anyVisible
    lastExpandControlsVisible = anyVisible

    guard becameVisible,
          style != .none,
          (forceAnimate || expandButton.window != nil || closeButton.window != nil) else {
      return
    }

    let lowPowerMode = ProcessInfo.processInfo.isLowPowerModeEnabled
    let baseTime = CACurrentMediaTime()
    let targets = [divider, closeButton, expandButton].filter { !$0.isHidden }
    for (idx, view) in targets.enumerated() {
      let delay = CFTimeInterval(idx) * 0.012
      let omega = (2 * CGFloat.pi) / CGFloat(Self.expandControlEntryResponse)
      let opacity = CASpringAnimation(keyPath: "opacity")
      opacity.fromValue = Float(0.0)
      opacity.toValue = Float(1.0)
      opacity.mass = 1.0
      opacity.stiffness = omega * omega
      opacity.damping = (4 * CGFloat.pi * Self.expandControlEntryDamping) / CGFloat(Self.expandControlEntryResponse)
      opacity.initialVelocity = 0
      opacity.duration = min(max(opacity.settlingDuration, Self.expandControlEntryResponse), 1.2)
      opacity.beginTime = view.layer.convertTime(baseTime + delay, from: nil)
      opacity.fillMode = .backwards
      opacity.isRemovedOnCompletion = true
      if lowPowerMode {
        opacity.preferredFrameRateRange = CAFrameRateRange(minimum: 15, maximum: 30, preferred: 30)
      }
      view.layer.add(opacity, forKey: CandidateStripTransitionAnimator.opacityAnimationKey)

      if !reduceMotion && view !== divider {
        let scale = CASpringAnimation(keyPath: "transform.scale")
        scale.fromValue = CGFloat(0.86)
        scale.toValue = CGFloat(1.0)
        scale.mass = 1.0
        scale.stiffness = omega * omega
        scale.damping = opacity.damping
        scale.initialVelocity = 0
        scale.duration = opacity.duration
        scale.beginTime = opacity.beginTime
        scale.fillMode = .backwards
        scale.isRemovedOnCompletion = true
        if lowPowerMode {
          scale.preferredFrameRateRange = CAFrameRateRange(minimum: 15, maximum: 30, preferred: 30)
        }
        view.layer.add(scale, forKey: CandidateStripTransitionAnimator.scaleAnimationKey)
      }
    }
  }

  private func clearTransientGhosts() {
    guard !activeTransientGhosts.isEmpty else { return }
    for ghost in activeTransientGhosts {
      ghost.layer.removeAllAnimations()
      ghost.removeFromSuperview()
    }
    activeTransientGhosts.removeAll()
  }

  private func captureToolbarButtonGhosts(
    from shortcutBar: UIStackView,
    in container: UIView
  ) -> [(frame: CGRect, ghost: UIView)] {
    guard !shortcutBar.isHidden else { return [] }
    var result: [(frame: CGRect, ghost: UIView)] = []
    for subview in shortcutBar.arrangedSubviews {
      guard let button = subview as? UIButton,
            !button.isHidden,
            button.alpha > 0.05,
            button.bounds.width > 1,
            button.bounds.height > 1 else { continue }
      let frameInContainer = button.convert(button.bounds, to: container)
      guard frameInContainer.width > 1, frameInContainer.height > 1,
            frameInContainer.intersects(container.bounds.insetBy(dx: -8, dy: -8)) else { continue }

      let ghost = makeToolbarButtonGhost(from: button, frame: frameInContainer)
      if let ghost {
        result.append((frame: frameInContainer, ghost: ghost))
      }
    }
    return result
  }

  private func makeToolbarButtonGhost(from button: UIButton, frame: CGRect) -> UIView? {
    let wrapper = UIView(frame: frame)
    wrapper.isUserInteractionEnabled = false
    wrapper.isAccessibilityElement = false
    wrapper.accessibilityElementsHidden = true
    wrapper.accessibilityIdentifier = "toolbarExitGhost"
    wrapper.alpha = CGFloat(button.layer.presentation()?.opacity ?? Float(button.alpha))

    if let imageView = button.imageView,
       let image = imageView.image ?? button.configuration?.image,
       imageView.bounds.width > 1,
       imageView.bounds.height > 1 {
      let iconFrame = imageView.convert(imageView.bounds, to: button)
      let copy = UIImageView(frame: iconFrame)
      copy.image = image
      copy.contentMode = imageView.contentMode
      copy.tintColor = imageView.tintColor ?? button.configuration?.baseForegroundColor ?? button.tintColor
      copy.preferredSymbolConfiguration = imageView.preferredSymbolConfiguration
      wrapper.addSubview(copy)
      return wrapper
    }

    if let titleLabel = button.titleLabel,
       let text = titleLabel.text ?? button.configuration?.title,
       !text.isEmpty {
      let labelFrame = titleLabel.bounds.width > 1
        ? titleLabel.convert(titleLabel.bounds, to: button)
        : wrapper.bounds
      let copy = UILabel(frame: labelFrame)
      copy.text = text
      copy.font = titleLabel.font
      copy.textColor = titleLabel.textColor ?? button.configuration?.baseForegroundColor
      copy.textAlignment = titleLabel.textAlignment
      wrapper.addSubview(copy)
      return wrapper
    }

    return nil
  }

  private func spawnOutgoingCandidateGhosts(
    from snapshot: CandidateStripSnapshot,
    sourceScrollView: UIScrollView,
    in container: UIView,
    below topSibling: UIView,
    spec: CandidateTransitionSpec,
    generation: UInt64,
    lowPowerMode: Bool
  ) {
    let scrollOriginInContainer: CGPoint
    if sourceScrollView.isDescendant(of: container) {
      scrollOriginInContainer = sourceScrollView.convert(CGPoint.zero, to: container)
    } else {
      scrollOriginInContainer = sourceScrollView.frame.origin
    }

    if spec.selectionPillBehavior == .syncWithSelectedWord,
       let pillSnapshot = snapshot.pill,
       pillSnapshot.visibleInViewport,
       pillSnapshot.opacity > CandidateStripTransitionAnimator.minimumGhostOpacity {
      let ghost = CandidateSelectionPillView.makeExitGhost(
        from: pillSnapshot,
        contentOffsetDeltaX: -pillSnapshot.scrollOffsetX,
        traits: container.traitCollection
      )
      ghost.accessibilityIdentifier = "candidateToToolbarPillExitGhost"
      ghost.center = CGPoint(
        x: scrollOriginInContainer.x + ghost.center.x,
        y: scrollOriginInContainer.y + ghost.center.y
      )
      if topSibling.superview === container {
        container.insertSubview(ghost, belowSubview: topSibling)
      } else {
        container.insertSubview(ghost, at: 0)
      }
      animateTransientGhost(
        ghost,
        exit: spec.exit,
        referenceWidth: ghost.bounds.width,
        referenceHeight: pillSnapshot.referenceHeight,
        generation: generation,
        lowPowerMode: lowPowerMode
      )
    }

    for wordSnapshot in snapshot.words where wordSnapshot.visibleInViewport {
      let ghost = wordSnapshot.makeExitGhost(contentOffsetDeltaX: -wordSnapshot.scrollOffsetX)
      ghost.accessibilityIdentifier = "candidateToToolbarWordExitGhost"
      ghost.center = CGPoint(
        x: scrollOriginInContainer.x + ghost.center.x,
        y: scrollOriginInContainer.y + ghost.center.y
      )
      if topSibling.superview === container {
        container.insertSubview(ghost, belowSubview: topSibling)
      } else {
        container.insertSubview(ghost, at: 0)
      }
      animateTransientGhost(
        ghost,
        exit: spec.exit,
        referenceWidth: wordSnapshot.referenceWidth,
        referenceHeight: wordSnapshot.referenceHeight,
        generation: generation,
        lowPowerMode: lowPowerMode
      )
    }
  }

  private func animateTransientGhost(
    _ ghost: UIView,
    exit: CandidateTransitionExitSpec,
    referenceWidth: CGFloat,
    referenceHeight: CGFloat,
    generation: UInt64,
    lowPowerMode: Bool
  ) {
    activeTransientGhosts.append(ghost)
    let duration = max(exit.duration, 0.05)
    let endTransform = CandidateStripTransitionAnimator.exitEndTransform(
      for: exit,
      bounds: ghost.bounds,
      referenceWidth: referenceWidth,
      referenceHeight: referenceHeight
    )
    var options: UIView.AnimationOptions = [.beginFromCurrentState, .allowUserInteraction, .curveEaseOut]
    if lowPowerMode {
      options.insert(.preferredFramesPerSecond30)
    }
    UIView.animate(
      withDuration: duration,
      delay: 0,
      options: options,
      animations: {
        ghost.alpha = 0
        if !CATransform3DIsIdentity(endTransform) {
          ghost.layer.transform = endTransform
        }
      },
      completion: { [weak self, weak ghost] _ in
        guard let ghost else { return }
        ghost.removeFromSuperview()
        guard let self, self.transitionGeneration == generation else {
          self?.activeTransientGhosts.removeAll { $0 === ghost }
          return
        }
        self.activeTransientGhosts.removeAll { $0 === ghost }
      }
    )
  }
}
