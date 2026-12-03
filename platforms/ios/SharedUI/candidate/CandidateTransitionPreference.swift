import CoreGraphics
import Foundation

/// 候选栏词语切换动画样式。
///
/// 仅影响候选栏词块在候选内容变化时的视觉过渡，不改变按钮命中区域或排版布局；
/// 开启系统「减弱动态效果」时，带位移、缩放或 3D 翻转的样式自动柔化为 `fade`。
enum CandidateTransitionStyle: String, CaseIterable, Hashable, Sendable {
  case none
  case morph
  case fade
  case rise
  case scale
  case slide
  case drop
  case zoom
  case flip
  case wave
  case sweep

  var title: String {
    switch self {
    case .none: return "关闭"
    case .morph: return "形变"
    case .fade: return "淡入"
    case .rise: return "上升"
    case .scale: return "弹出"
    case .slide: return "横移"
    case .drop: return "下落"
    case .zoom: return "缩入"
    case .flip: return "翻牌"
    case .wave: return "波浪"
    case .sweep: return "扫入"
    }
  }

  /// 开启系统「减弱动态效果」时去掉空间位移、缩放与 3D 变换，保留轻柔淡入；「关闭」保持关闭。
  func resolved(reduceMotion: Bool) -> CandidateTransitionStyle {
    guard self != .none else { return .none }
    return reduceMotion ? .fade : self
  }
}

/// 候选栏选中框（`selectionPill`）在各切换动画样式下的行为模式。
enum CandidateSelectionPillBehavior: Equatable, Sendable {
  /// 形变：选中框不生成退场替身、不压扁圆角；首次出现弹簧淡入，后续通过弹簧 `frame` 动画平滑伸缩至新词宽。
  case morphFrame
  /// 联动入退场（含淡入与所有动态样式，与 Y 键盘 `includeMarker = (style != .morph)` 一致）：
  /// 旧选中框随样式方向退场淡出，新选中框与当前首选词块同步弹簧入场。
  case syncWithSelectedWord
}

/// 候选栏旧选中框（及预览替身）的退场动画参数，与 Y 键盘退场闭包逐项对齐。
struct CandidateTransitionExitSpec: Equatable, Sendable {
  let duration: TimeInterval
  /// 相对高度的纵向退场位移系数（上升 `-0.35`，下落 `+0.35`，波浪 `-0.20`）。
  let verticalHeightFactor: CGFloat
  /// 相对宽度的横向退场位移系数（横移 `-0.5`）。
  let horizontalWidthFactor: CGFloat
  /// 横向退场位移绝对上限（横移 `-24`，`0` 表示无横向退场位移）。
  let maxHorizontalTranslation: CGFloat
  /// 退场缩放目标（弹出 `0.90`，缩入 `1.14`，其余 `1.0`）。
  let toScale: CGFloat
  /// 3D 翻牌退场绕 X 轴旋转弧度（`-75° ≈ -1.309 rad`）。
  let flipAngleX: CGFloat
  /// 3D 透视分量 `m34`（如 `-1 / 140`）。
  let flipPerspectiveM34: CGFloat

  func resolvedTranslationY(forHeight height: CGFloat) -> CGFloat {
    guard verticalHeightFactor != 0 else { return 0 }
    let referenceHeight = height > 1 ? height : CandidateTransitionPhysics.defaultReferenceHeight
    return verticalHeightFactor * referenceHeight
  }

  func resolvedTranslationX(forWidth width: CGFloat) -> CGFloat {
    guard horizontalWidthFactor != 0 else { return 0 }
    let raw = width * horizontalWidthFactor
    if maxHorizontalTranslation < 0 {
      return max(raw, maxHorizontalTranslation)
    } else if maxHorizontalTranslation > 0 {
      return min(raw, maxHorizontalTranslation)
    }
    return raw
  }

  static let fadeOnly = CandidateTransitionExitSpec(
    duration: 0.16,
    verticalHeightFactor: 0,
    horizontalWidthFactor: 0,
    maxHorizontalTranslation: 0,
    toScale: 1,
    flipAngleX: 0,
    flipPerspectiveM34: 0
  )

  static let morphFadeOnly = CandidateTransitionExitSpec(
    duration: 0.12,
    verticalHeightFactor: 0,
    horizontalWidthFactor: 0,
    maxHorizontalTranslation: 0,
    toScale: 1,
    flipAngleX: 0,
    flipPerspectiveM34: 0
  )

  /// 候选列表缩短时，被裁掉的尾部旧候选词向右轻扫淡出（与 Y 键盘 `0x1004cb044` + `0x1004d2754` 逐项对齐：`0.24s`、`min(width * 0.6, 36)`）。
  static let droppedTrailing = CandidateTransitionExitSpec(
    duration: 0.24,
    verticalHeightFactor: 0,
    horizontalWidthFactor: 0.6,
    maxHorizontalTranslation: 36,
    toScale: 1,
    flipAngleX: 0,
    flipPerspectiveM34: 0
  )
}

/// 候选栏切换动画的共享物理参数表（键盘扩展核心动画器与设置页实时预览共用同一份参数源）。
struct CandidateTransitionPhysics: Equatable, Sendable {
  /// 按钮尚未完成首次排版时用于纵向比例换算的参考高度（与默认候选栏高度一致）。
  static let defaultReferenceHeight: CGFloat = 42
  static let minimumResponse: TimeInterval = 0.05
  static let minimumDampingFraction: CGFloat = 0.05
  static let maximumDampingFraction: CGFloat = 1.0
  static let maximumSettlingDuration: TimeInterval = 2.0

  let response: TimeInterval
  let dampingFraction: CGFloat
  let stagger: TimeInterval
  let maxStaggerStep: Int
  let translationX: CGFloat
  /// 相对词块高度的纵向起始偏移系数（正值自下而上，负值自上而下）。
  let verticalHeightFactor: CGFloat
  let fromScale: CGFloat
  /// 3D 翻牌绕 X 轴的起始弧度（`0` 表示不启用 3D 旋转）。
  let flipAngleX: CGFloat
  /// 3D 透视分量 `m34`（如 `-1 / 140`）。
  let flipPerspectiveM34: CGFloat
  /// 是否启用前后帧 FLIP 水平形变过渡。
  let usesMorph: Bool
  let morphHorizontalInset: CGFloat
  let morphMinScaleX: CGFloat
  /// `.morph` 形变在存在上一帧槽位时的入场起始不透明度（与 Y 键盘 `0x1004ce010` 一致为 `0.35`，避免形变瞬间发暗闪烁）。
  let morphFromOpacity: Float
  let selectionPillBehavior: CandidateSelectionPillBehavior
  let exit: CandidateTransitionExitSpec

  var effectiveResponse: TimeInterval {
    max(response, Self.minimumResponse)
  }

  var effectiveDampingFraction: CGFloat {
    min(max(dampingFraction, Self.minimumDampingFraction), Self.maximumDampingFraction)
  }

  /// 由 `(response, dampingFraction)` 换算 `CASpringAnimation.stiffness = (2π / response)²`。
  var springStiffness: CGFloat {
    let omega = (2 * CGFloat.pi) / CGFloat(effectiveResponse)
    return omega * omega
  }

  /// 由 `(response, dampingFraction)` 换算 `CASpringAnimation.damping = (4π × ζ) / response`。
  var springDamping: CGFloat {
    (4 * CGFloat.pi * effectiveDampingFraction) / CGFloat(effectiveResponse)
  }

  func resolvedTranslationY(forHeight height: CGFloat) -> CGFloat {
    let referenceHeight = height > 1 ? height : Self.defaultReferenceHeight
    return verticalHeightFactor * referenceHeight
  }

  /// 各样式对应的弹簧与几何起点参数（`.none` 返回 `nil`）。
  static func parameters(for style: CandidateTransitionStyle) -> CandidateTransitionPhysics? {
    switch style {
    case .none:
      return nil
    case .morph:
      return CandidateTransitionPhysics(
        response: 0.32,
        dampingFraction: 0.86,
        stagger: 0.012,
        maxStaggerStep: 6,
        translationX: 0,
        verticalHeightFactor: 0,
        fromScale: 1,
        flipAngleX: 0,
        flipPerspectiveM34: 0,
        usesMorph: true,
        morphHorizontalInset: 9,
        morphMinScaleX: 0.2,
        morphFromOpacity: 0.35,
        selectionPillBehavior: .morphFrame,
        exit: .morphFadeOnly
      )
    case .fade:
      return CandidateTransitionPhysics(
        response: 0.28,
        dampingFraction: 1.0,
        stagger: 0.022,
        maxStaggerStep: 6,
        translationX: 0,
        verticalHeightFactor: 0,
        fromScale: 1,
        flipAngleX: 0,
        flipPerspectiveM34: 0,
        usesMorph: false,
        morphHorizontalInset: 0,
        morphMinScaleX: 1,
        morphFromOpacity: 0,
        selectionPillBehavior: .syncWithSelectedWord,
        exit: .fadeOnly
      )
    case .rise:
      return CandidateTransitionPhysics(
        response: 0.32,
        dampingFraction: 0.88,
        stagger: 0.022,
        maxStaggerStep: 6,
        translationX: 0,
        verticalHeightFactor: 0.45,
        fromScale: 1,
        flipAngleX: 0,
        flipPerspectiveM34: 0,
        usesMorph: false,
        morphHorizontalInset: 0,
        morphMinScaleX: 1,
        morphFromOpacity: 0,
        selectionPillBehavior: .syncWithSelectedWord,
        exit: CandidateTransitionExitSpec(
          duration: 0.16,
          verticalHeightFactor: -0.35,
          horizontalWidthFactor: 0,
          maxHorizontalTranslation: 0,
          toScale: 1,
          flipAngleX: 0,
          flipPerspectiveM34: 0
        )
      )
    case .scale:
      return CandidateTransitionPhysics(
        response: 0.26,
        dampingFraction: 0.68,
        stagger: 0.022,
        maxStaggerStep: 6,
        translationX: 0,
        verticalHeightFactor: 0,
        fromScale: 0.80,
        flipAngleX: 0,
        flipPerspectiveM34: 0,
        usesMorph: false,
        morphHorizontalInset: 0,
        morphMinScaleX: 1,
        morphFromOpacity: 0,
        selectionPillBehavior: .syncWithSelectedWord,
        exit: CandidateTransitionExitSpec(
          duration: 0.16,
          verticalHeightFactor: 0,
          horizontalWidthFactor: 0,
          maxHorizontalTranslation: 0,
          toScale: 0.90,
          flipAngleX: 0,
          flipPerspectiveM34: 0
        )
      )
    case .slide:
      return CandidateTransitionPhysics(
        response: 0.32,
        dampingFraction: 0.88,
        stagger: 0.022,
        maxStaggerStep: 6,
        translationX: 26,
        verticalHeightFactor: 0,
        fromScale: 1,
        flipAngleX: 0,
        flipPerspectiveM34: 0,
        usesMorph: false,
        morphHorizontalInset: 0,
        morphMinScaleX: 1,
        morphFromOpacity: 0,
        selectionPillBehavior: .syncWithSelectedWord,
        exit: CandidateTransitionExitSpec(
          duration: 0.16,
          verticalHeightFactor: 0,
          horizontalWidthFactor: -0.5,
          maxHorizontalTranslation: -24,
          toScale: 1,
          flipAngleX: 0,
          flipPerspectiveM34: 0
        )
      )
    case .drop:
      return CandidateTransitionPhysics(
        response: 0.32,
        dampingFraction: 0.88,
        stagger: 0.022,
        maxStaggerStep: 6,
        translationX: 0,
        verticalHeightFactor: -0.45,
        fromScale: 1,
        flipAngleX: 0,
        flipPerspectiveM34: 0,
        usesMorph: false,
        morphHorizontalInset: 0,
        morphMinScaleX: 1,
        morphFromOpacity: 0,
        selectionPillBehavior: .syncWithSelectedWord,
        exit: CandidateTransitionExitSpec(
          duration: 0.16,
          verticalHeightFactor: 0.35,
          horizontalWidthFactor: 0,
          maxHorizontalTranslation: 0,
          toScale: 1,
          flipAngleX: 0,
          flipPerspectiveM34: 0
        )
      )
    case .zoom:
      return CandidateTransitionPhysics(
        response: 0.30,
        dampingFraction: 0.84,
        stagger: 0.022,
        maxStaggerStep: 6,
        translationX: 0,
        verticalHeightFactor: 0,
        fromScale: 1.30,
        flipAngleX: 0,
        flipPerspectiveM34: 0,
        usesMorph: false,
        morphHorizontalInset: 0,
        morphMinScaleX: 1,
        morphFromOpacity: 0,
        selectionPillBehavior: .syncWithSelectedWord,
        exit: CandidateTransitionExitSpec(
          duration: 0.16,
          verticalHeightFactor: 0,
          horizontalWidthFactor: 0,
          maxHorizontalTranslation: 0,
          toScale: 1.14,
          flipAngleX: 0,
          flipPerspectiveM34: 0
        )
      )
    case .flip:
      return CandidateTransitionPhysics(
        response: 0.36,
        dampingFraction: 0.86,
        stagger: 0.022,
        maxStaggerStep: 6,
        translationX: 0,
        verticalHeightFactor: 0,
        fromScale: 1,
        flipAngleX: 1.427996660722633,
        flipPerspectiveM34: -1.0 / 140.0,
        usesMorph: false,
        morphHorizontalInset: 0,
        morphMinScaleX: 1,
        morphFromOpacity: 0,
        selectionPillBehavior: .syncWithSelectedWord,
        exit: CandidateTransitionExitSpec(
          duration: 0.16,
          verticalHeightFactor: 0,
          horizontalWidthFactor: 0,
          maxHorizontalTranslation: 0,
          toScale: 1,
          flipAngleX: -1.3089969389957472,
          flipPerspectiveM34: -1.0 / 140.0
        )
      )
    case .wave:
      return CandidateTransitionPhysics(
        response: 0.36,
        dampingFraction: 0.62,
        stagger: 0.045,
        maxStaggerStep: 6,
        translationX: 0,
        verticalHeightFactor: 0.55,
        fromScale: 1,
        flipAngleX: 0,
        flipPerspectiveM34: 0,
        usesMorph: false,
        morphHorizontalInset: 0,
        morphMinScaleX: 1,
        morphFromOpacity: 0,
        selectionPillBehavior: .syncWithSelectedWord,
        exit: CandidateTransitionExitSpec(
          duration: 0.16,
          verticalHeightFactor: -0.20,
          horizontalWidthFactor: 0,
          maxHorizontalTranslation: 0,
          toScale: 1,
          flipAngleX: 0,
          flipPerspectiveM34: 0
        )
      )
    case .sweep:
      return CandidateTransitionPhysics(
        response: 0.28,
        dampingFraction: 1.0,
        stagger: 0.045,
        maxStaggerStep: 6,
        translationX: -8,
        verticalHeightFactor: 0,
        fromScale: 1,
        flipAngleX: 0,
        flipPerspectiveM34: 0,
        usesMorph: false,
        morphHorizontalInset: 0,
        morphMinScaleX: 1,
        morphFromOpacity: 0,
        selectionPillBehavior: .syncWithSelectedWord,
        exit: .fadeOnly
      )
    }
  }
}

/// 候选栏词语切换动画偏好（本机 App Group 存储，不覆盖桌面端共享配置）。
enum CandidateTransitionPreference {
  static let key = "candidate.transitionAnimation"
  static let defaultStyle: CandidateTransitionStyle = .rise

  static var defaults: UserDefaults {
    InputSchemePreference.appGroupDefaults
  }

  static var style: CandidateTransitionStyle {
    get { parse(defaults.string(forKey: key)) }
    set { defaults.set(newValue.rawValue, forKey: key) }
  }

  /// 解析存储的样式值；缺省或未知字符串回落到默认样式。
  static func parse(_ rawValue: String?) -> CandidateTransitionStyle {
    guard let rawValue, let parsed = CandidateTransitionStyle(rawValue: rawValue) else {
      return defaultStyle
    }
    return parsed
  }
}
