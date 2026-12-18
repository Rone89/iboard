import UIKit

/// 键盘控制器的根视图。UIKit checks the visible input view, not its controller, before playing input clicks, so the root adopts `UIInputViewAudioFeedback` itself.
///
/// 它是普通的 `UIView`，不是 `UIInputView`（#10944）。任何 `UIInputView` 都释放不掉：它和 UIKit 挂在它下面的两个 `_UIInputViewContent` 互相强引用（`_leftContentView` ↔ `_inputView`），iOS 18 和 27 都是这样，连一个刚建好、从没进过窗口的也是。控制器的根视图又是整套键盘约束所在布局引擎的宿主，引擎为四千来个变量长出来的存储表随根视图一起留下，摘掉子视图、停用约束也不缩回去：模拟器里每留一个根视图就多占 400–500 KB。系统每弹出一次键盘就新建一个控制器，iPhone XR 上这样弹出、收起 50 次，键盘扩展碰到上限被系统结束。普通视图随控制器释放，引擎和整棵键盘视图跟着一起释放。
///
/// 扩展里的 `UIInputView` 不画任何东西：键盘底板（iOS 26 起是 Liquid Glass）由系统在扩展窗口外面画。iOS 18.4 和 27.0 的模拟器里，原生皮肤下两种根视图的键盘截图除了光标和状态栏时钟逐像素相同，键盘高度也相同。
final class KeyboardInputView: UIView, UIInputViewAudioFeedback {
  var enableInputClicksWhenVisible: Bool { KeyboardFeedbackPreference.soundEnabled }

  /// 当前键盘视图期望上报给 UIKit / ViewService 的目标高度（pt）；`<= 0` 时退回系统默认测量。
  var targetKeyboardHeight: CGFloat = 0 {
    didSet {
      guard targetKeyboardHeight > 0, abs(oldValue - targetKeyboardHeight) > 0.01 else { return }
      invalidateIntrinsicContentSize()
    }
  }

  override var intrinsicContentSize: CGSize {
    guard targetKeyboardHeight > 0 else { return super.intrinsicContentSize }
    return CGSize(width: UIView.noIntrinsicMetric, height: targetKeyboardHeight)
  }

  override func systemLayoutSizeFitting(_ targetSize: CGSize) -> CGSize {
    var fitted = super.systemLayoutSizeFitting(targetSize)
    if targetKeyboardHeight > 0 {
      fitted.height = targetKeyboardHeight
    }
    return fitted
  }

  override func systemLayoutSizeFitting(
    _ targetSize: CGSize,
    withHorizontalFittingPriority horizontalFittingPriority: UILayoutPriority,
    verticalFittingPriority: UILayoutPriority
  ) -> CGSize {
    var fitted = super.systemLayoutSizeFitting(
      targetSize,
      withHorizontalFittingPriority: horizontalFittingPriority,
      verticalFittingPriority: verticalFittingPriority
    )
    if targetKeyboardHeight > 0 {
      fitted.height = targetKeyboardHeight
    }
    return fitted
  }
}

/// 验收包只把测量值交给 UIKit，不让它向按键树做约束拟合（#10944）。
final class ValidationKeyboardSizingShell: UIInputView, UIInputViewAudioFeedback {
  var enableInputClicksWhenVisible: Bool { KeyboardFeedbackPreference.soundEnabled }
  private(set) var fittingRequests = 0
  private(set) var targetKeyboardHeight: CGFloat = 0
  private weak var mountedContent: KeyboardInputView?

  func mount(_ content: KeyboardInputView) {
    mountedContent = content
    if content.superview !== self {
      content.translatesAutoresizingMaskIntoConstraints = true
      // 不用 flexibleHeight：过渡期间系统可先给占位尺寸，交给下面的有效布局再更新。
      content.autoresizingMask = []
      addSubview(content)
    }
    syncContentFrame()
  }

  override func layoutSubviews() {
    super.layoutSubviews()
    syncContentFrame()
  }

  private func syncContentFrame() {
    guard let content = mountedContent, content.superview === self else { return }
    let screenHeight = (window?.windowScene?.screen ?? UIScreen.main).bounds.height
    let size = bounds.size
    // 全屏和零高都不是键盘的有效布局。保留上次的矩形，下一次正常布局再跟随宽高变化。
    guard size.width.isFinite, size.height.isFinite, size.width > 0, size.height > 0,
          size.height < screenHeight - 1 else { return }
    if content.frame != bounds { content.frame = bounds }
  }

  func updateHeight(_ height: CGFloat) {
    guard height.isFinite, height > 0, abs(height - targetKeyboardHeight) > 0.01 else { return }
    targetKeyboardHeight = height
    invalidateIntrinsicContentSize()
  }

  override var intrinsicContentSize: CGSize {
    CGSize(width: UIView.noIntrinsicMetric, height: targetKeyboardHeight)
  }

  override func systemLayoutSizeFitting(_ targetSize: CGSize) -> CGSize {
    fittingRequests &+= 1
    return CGSize(width: targetSize.width > 0 ? targetSize.width : bounds.width, height: targetKeyboardHeight)
  }

  override func systemLayoutSizeFitting(
    _ targetSize: CGSize, withHorizontalFittingPriority horizontal: UILayoutPriority,
    verticalFittingPriority vertical: UILayoutPriority
  ) -> CGSize {
    fittingRequests &+= 1
    return CGSize(width: horizontal == .required ? targetSize.width : bounds.width, height: targetKeyboardHeight)
  }
}

/// Local to the validation keyboard. The extension owns the switch so it does
/// not depend on app-group access or Full Access.
enum ValidationCompactNineKey {
  static let available = Bundle.main.bundleIdentifier == "com.rayc.corvid.validation.keyboard"
  static let preferenceKey = "validation.compactNineKey"
  static var enabled: Bool {
    get { UserDefaults.standard.bool(forKey: preferenceKey) }
    set { UserDefaults.standard.set(newValue, forKey: preferenceKey) }
  }
  static let height: CGFloat = 224
}
