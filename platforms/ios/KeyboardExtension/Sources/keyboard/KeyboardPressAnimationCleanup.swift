import UIKit

extension UIView {
  /// 清理控件离开窗口时可能残留的按压动画状态（兼容 2D 仿射变换与空格偏心 3D 透视变换）。
  func resetKeyboardPressAnimationAfterWindowRemoval() {
    layer.removeAllAnimations()
    layer.transform = CATransform3DIdentity
    transform = .identity
  }
}
