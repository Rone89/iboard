import UIKit

/// 主键盘布局切换的视觉模式签名，仅当模式变化时触发进场动画。
enum KeyboardLayoutVisualMode: Equatable {
  case iosNativeNineKey
  case nineKey
  case letterRows
  case numberPad
  case symbolLayer
  case legacySymbols
  case handwriting
  case kana
  case fourteenKey
  case eighteenKey
  case zhuyin
  case stroke
  case other
}

/// 负责主键盘布局切换时的「旧布局瞬时消失 + 新布局柔和进场」动效。
/// 真实布局在无动画事务中瞬时落位，彻底消除 `UIButton.Configuration` 字符漂移且不阻塞连续按键输入。
@MainActor
final class KeyboardLayoutTransitionAnimator {
  static let enterAlphaDuration: TimeInterval = 0.26
  static let enterScaleDuration: TimeInterval = 0.34
  static let enterSpringDamping: CGFloat = 0.90
  static let reduceMotionDuration: TimeInterval = 0.16
  static let enterStartScale: CGFloat = 0.97

  private var generation: UInt64 = 0

  /// 在无动画事务中瞬时隐藏旧布局并落位新布局，随后仅对新布局播放进场动画。
  func performTransition(
    in hostView: UIView,
    targetView: UIView,
    applyLayoutWithoutAnimation: () -> Void
  ) {
    cancelActiveTransition(on: targetView)

    // 无动画瞬时落位新布局，隔离系统高度变化动画对键帽文字 frame 的隐式插值。
    UIView.performWithoutAnimation {
      applyLayoutWithoutAnimation()
      hostView.layoutIfNeeded()
    }

    generation &+= 1
    let currentGen = generation
    let reduceMotion = UIAccessibility.isReduceMotionEnabled

    // 新布局保持可交互，从透明与轻微缩放态立即柔和进场。
    targetView.layer.removeAllAnimations()
    targetView.alpha = 0
    targetView.transform = reduceMotion
      ? .identity
      : CGAffineTransform(scaleX: Self.enterStartScale, y: Self.enterStartScale)

    if reduceMotion {
      UIView.animate(
        withDuration: Self.reduceMotionDuration,
        delay: 0,
        options: [.curveEaseInOut, .beginFromCurrentState, .allowUserInteraction]
      ) {
        targetView.alpha = 1
        targetView.transform = .identity
      } completion: { [weak self] _ in
        guard self?.generation == currentGen else { return }
        targetView.alpha = 1
        targetView.transform = .identity
      }
    } else {
      UIView.animate(
        withDuration: Self.enterAlphaDuration,
        delay: 0,
        options: [.curveEaseInOut, .beginFromCurrentState, .allowUserInteraction]
      ) {
        targetView.alpha = 1
      }
      UIView.animate(
        withDuration: Self.enterScaleDuration,
        delay: 0,
        usingSpringWithDamping: Self.enterSpringDamping,
        initialSpringVelocity: 0,
        options: [.beginFromCurrentState, .allowUserInteraction]
      ) {
        targetView.transform = .identity
      } completion: { [weak self] _ in
        guard self?.generation == currentGen else { return }
        targetView.alpha = 1
        targetView.transform = .identity
      }
    }
  }

  /// 取消进行中的入场动画，恢复目标视图正常状态。
  func cancelActiveTransition(on targetView: UIView) {
    generation &+= 1
    targetView.layer.removeAllAnimations()
    targetView.alpha = 1
    targetView.transform = .identity
  }
}
