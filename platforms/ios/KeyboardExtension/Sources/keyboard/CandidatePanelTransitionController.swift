import QuartzCore
import UIKit

/// 展开候选面板开合、交互式垂直下拉阻尼与九键侧边拼音栏浮现控制器（对齐 Y 键盘 Build 25）。
///
/// - 收起面板时弃用耗时的离屏 `snapshotView`，直接对实景面板执行 `0.162s` `UIViewPropertyAnimator(.easeOut)` 快速收拢淡出，
///   同时以 `closeGeneration` 代际守卫确保中途重开或销毁安全无残留，底层键区同步以 `0.36s, damping: 0.9` 弹簧复位；
/// - 交互下拉超过满进度行程后按 `20 * d / (20 + 0.55 * d)` 施加橡皮筋过拉阻尼，松手时按打开（`0.36s, damping: 0.80` 继承手指速度）
///   或取消回弹（`0.20s, damping: 1.0`）分别收敛；
/// - 九键组字态左侧竖向拼音栏首次出现时，从 `+0.6 * height` 处以 `0.50s, damping: 0.86, velocity: 0.2` 弹簧上浮显形。
@MainActor
final class CandidatePanelTransitionController {
  /// 实景候选面板快速收起时长（对齐 Y 键盘 `0x100903d60` 的 `0.162s`）。
  static let livePanelCloseDuration: TimeInterval = 0.162
  static let reduceMotionCloseDuration: TimeInterval = 0.12
  /// 交互下拉释放展开时的弹簧参数（对齐 `PanelLiftDriver`：`0.36s, damping: 0.80`）。
  static let interactiveOpenDuration: TimeInterval = 0.36
  static let interactiveOpenDamping: CGFloat = 0.80
  /// 交互下拉未达阈值取消回弹时长（对齐 `PanelLiftDriver`：`0.20s, damping: 1.0`）。
  static let interactiveCancelDuration: TimeInterval = 0.20
  static let interactiveCancelDamping: CGFloat = 1.0
  /// 下拉过界橡皮筋参数（对齐 `0x100a6f2a4..0x100a6f2cc`：`maxExcess = 19.8, c = 20, k = 0.55`）。
  static let maxOverdragInput: CGFloat = 19.8
  static let rubberBandConstant: CGFloat = 20.0
  static let rubberBandResistance: CGFloat = 0.55
  /// 九键左侧拼音列入场弹簧参数（对齐 `SyllableRailView`：`0.50s, damping: 0.86, velocity: 0.2, y = +0.6h`）。
  static let sideRailResponse: CFTimeInterval = 0.50
  static let sideRailDamping: CGFloat = 0.86
  static let sideRailInitialVelocity: CGFloat = 0.20
  static let sideRailVerticalFactor: CGFloat = 0.60
  static let sideRailOpacityKey = "candidate.rail.opacity"
  static let sideRailTranslationYKey = "candidate.rail.translation.y"

  private(set) var closeGeneration: UInt64 = 0
  private(set) weak var closingPanel: UIView?
  private var closeAnimator: UIViewPropertyAnimator?
  private var wasShowingSideRailSpellings = false

  var isClosingPanel: Bool {
    closingPanel != nil
  }

  /// 计算交互下拉的归一化进度 `0...1` 以及超出满行程后的橡皮筋附加位移（pt）。
  static func interactivePullMetrics(
    translationY: CGFloat,
    dragDistance: CGFloat
  ) -> (progress: CGFloat, overdragOffsetY: CGFloat) {
    let effectiveDistance = max(dragDistance, 1)
    if translationY <= 0 {
      return (0, 0)
    }
    if translationY <= effectiveDistance {
      return (translationY / effectiveDistance, 0)
    }
    let excess = min(translationY - effectiveDistance, maxOverdragInput)
    let rubberOffset = (rubberBandConstant * excess)
      / (rubberBandConstant + rubberBandResistance * excess)
    return (1.0, rubberOffset)
  }

  /// 由手指纵向速度（pt/s）与剩余行程换算 `UIView.animate` 的归一化初始弹簧速度。
  static func normalizedInitialVelocity(
    velocityY: CGFloat,
    remainingDistance: CGFloat
  ) -> CGFloat {
    guard velocityY > 0 else { return 0 }
    let span = max(remainingDistance, 24)
    return min(max(velocityY / span, 0), 12)
  }

  /// 将交互下拉进度与过拉橡皮筋位移同步到展开候选面板。
  static func applyInteractivePull(
    to panel: KeyboardCandidatePanelView,
    translationY: CGFloat,
    dragDistance: CGFloat,
    reduceMotion: Bool = UIAccessibility.isReduceMotionEnabled
  ) -> CGFloat {
    let metrics = interactivePullMetrics(translationY: translationY, dragDistance: dragDistance)
    panel.applyInteractiveExpandProgress(metrics.progress, reduceMotion: reduceMotion)
    if !reduceMotion && metrics.overdragOffsetY > 0.01 {
      panel.transform = CGAffineTransform(translationX: 0, y: metrics.overdragOffsetY)
    }
    return metrics.progress
  }

  /// 执行交互下拉松手后的收敛动画（展开继承手指初速度，取消快速回弹）。
  static func animateInteractiveRelease(
    opening: Bool,
    velocityY: CGFloat,
    remainingDistance: CGFloat,
    reduceMotion: Bool = UIAccessibility.isReduceMotionEnabled,
    animations: @escaping () -> Void,
    completion: ((Bool) -> Void)? = nil
  ) {
    if reduceMotion {
      UIView.animate(
        withDuration: KeyboardCandidatePanelView.reduceMotionFadeDuration,
        delay: 0,
        options: [.allowUserInteraction, .beginFromCurrentState],
        animations: animations,
        completion: completion
      )
      return
    }
    if opening {
      let velocity = normalizedInitialVelocity(
        velocityY: velocityY,
        remainingDistance: remainingDistance
      )
      UIView.animate(
        withDuration: interactiveOpenDuration,
        delay: 0,
        usingSpringWithDamping: interactiveOpenDamping,
        initialSpringVelocity: velocity,
        options: [.allowUserInteraction, .beginFromCurrentState],
        animations: animations,
        completion: completion
      )
    } else {
      UIView.animate(
        withDuration: interactiveCancelDuration,
        delay: 0,
        usingSpringWithDamping: interactiveCancelDamping,
        initialSpringVelocity: 0,
        options: [.allowUserInteraction, .beginFromCurrentState],
        animations: animations,
        completion: completion
      )
    }
  }

  /// 立即取消并移除任何正在收起淡出的实景候选面板。
  func cancelActiveClose() {
    closeGeneration &+= 1
    if let animator = closeAnimator {
      animator.stopAnimation(true)
      closeAnimator = nil
    }
    if let panel = closingPanel {
      panel.layer.removeAllAnimations()
      panel.removeFromSuperview()
      closingPanel = nil
    }
  }

  /// 以 `0.162s` `UIViewPropertyAnimator(.easeOut)` 快速收起实景面板（无 `snapshotView` 同步截图开销）。
  func closeLivePanel(
    _ panel: KeyboardCandidatePanelView,
    animated: Bool,
    reduceMotion: Bool = UIAccessibility.isReduceMotionEnabled,
    alongsideKeyRestore: @escaping () -> Void
  ) {
    cancelActiveClose()

    guard animated, let superview = panel.superview, !panel.bounds.isEmpty else {
      panel.removeFromSuperview()
      alongsideKeyRestore()
      return
    }

    closeGeneration &+= 1
    let generation = closeGeneration
    // 立即锁定当前实景几何并脱离外部约束，同时摘除可点性与 `"candidatePanel"` 标识，使下层按键即刻恢复可按且不受高度约束回弹影响。
    let lockedFrame = panel.frame
    UIView.performWithoutAnimation {
      panel.removeFromSuperview()
      panel.translatesAutoresizingMaskIntoConstraints = true
      panel.frame = lockedFrame
      superview.addSubview(panel)
      panel.layoutIfNeeded()
    }
    panel.isUserInteractionEnabled = false
    panel.accessibilityElementsHidden = true
    panel.accessibilityIdentifier = "closingCandidatePanel"
    closingPanel = panel

    let duration = reduceMotion ? Self.reduceMotionCloseDuration : Self.livePanelCloseDuration
    let exitTransform = KeyboardCandidatePanelView.hiddenPanelTransform(reduceMotion: reduceMotion)
    let animator = UIViewPropertyAnimator(duration: duration, curve: .easeOut) {
      panel.alpha = 0
      panel.transform = exitTransform
    }
    animator.addCompletion { [weak self, weak panel] _ in
      guard let panel else { return }
      if let self, self.closeGeneration == generation {
        panel.removeFromSuperview()
        if self.closingPanel === panel {
          self.closingPanel = nil
        }
        self.closeAnimator = nil
      } else if panel.accessibilityIdentifier == "closingCandidatePanel" {
        panel.removeFromSuperview()
      }
    }
    closeAnimator = animator
    animator.startAnimation()
    alongsideKeyRestore()
  }

  /// 追踪标准九键左侧竖向拼音列的显隐，从非拼音态切入拼音态时挂载与 Y 键盘对齐的上浮弹簧动画。
  func syncSideSpellingRail(
    carriesSpellings: Bool,
    scrollView: UIScrollView,
    reduceMotion: Bool = UIAccessibility.isReduceMotionEnabled,
    forceAnimate: Bool = false
  ) {
    let becameActive = !wasShowingSideRailSpellings && carriesSpellings
    wasShowingSideRailSpellings = carriesSpellings

    guard carriesSpellings else {
      scrollView.layer.removeAnimation(forKey: Self.sideRailOpacityKey)
      scrollView.layer.removeAnimation(forKey: Self.sideRailTranslationYKey)
      return
    }

    guard becameActive,
          (forceAnimate || scrollView.window != nil),
          !reduceMotion else {
      return
    }

    let height = scrollView.bounds.height > 1 ? scrollView.bounds.height : 160
    let fromY = height * Self.sideRailVerticalFactor
    let omega = (2 * CGFloat.pi) / CGFloat(Self.sideRailResponse)
    let damping = (4 * CGFloat.pi * Self.sideRailDamping) / CGFloat(Self.sideRailResponse)
    let lowPowerMode = ProcessInfo.processInfo.isLowPowerModeEnabled

    let opacity = CASpringAnimation(keyPath: "opacity")
    opacity.fromValue = Float(0.0)
    opacity.toValue = Float(1.0)
    opacity.mass = 1.0
    opacity.stiffness = omega * omega
    opacity.damping = damping
    opacity.initialVelocity = 0
    opacity.duration = min(max(opacity.settlingDuration, Self.sideRailResponse), 1.5)
    opacity.fillMode = .backwards
    opacity.isRemovedOnCompletion = true

    let translateY = CASpringAnimation(keyPath: "transform.translation.y")
    translateY.fromValue = fromY
    translateY.toValue = CGFloat(0)
    translateY.mass = 1.0
    translateY.stiffness = omega * omega
    translateY.damping = damping
    translateY.initialVelocity = Self.sideRailInitialVelocity
    translateY.duration = min(max(translateY.settlingDuration, Self.sideRailResponse), 1.5)
    translateY.fillMode = .backwards
    translateY.isRemovedOnCompletion = true

    if lowPowerMode {
      let range = CAFrameRateRange(minimum: 15, maximum: 30, preferred: 30)
      opacity.preferredFrameRateRange = range
      translateY.preferredFrameRateRange = range
    }

    scrollView.layer.add(opacity, forKey: Self.sideRailOpacityKey)
    scrollView.layer.add(translateY, forKey: Self.sideRailTranslationYKey)
  }

  func reset(sideRailScrollView: UIScrollView? = nil) {
    cancelActiveClose()
    wasShowingSideRailSpellings = false
    sideRailScrollView?.layer.removeAnimation(forKey: Self.sideRailOpacityKey)
    sideRailScrollView?.layer.removeAnimation(forKey: Self.sideRailTranslationYKey)
  }
}
