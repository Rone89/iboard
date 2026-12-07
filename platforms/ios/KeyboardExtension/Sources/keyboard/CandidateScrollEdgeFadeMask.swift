import QuartzCore
import UIKit

/// 候选栏、拼音条与展开候选网格共用的滚动边缘柔化遮罩（对齐 Y 键盘 `EdgeFadeMaskLayer`）。
///
/// - 仅在滚动视图内容实际超出视口且对应端存在被裁切内容时挂载 `CAGradientLayer` 遮罩；
/// - 两端均无溢出时立即卸载 `scrollView.layer.mask = nil`，避免常规短候选列表产生离屏渲染开销；
/// - 全程在 `CATransaction.setDisableActions(true)` 内同步跟随 `scrollView.bounds` 更新，杜绝隐式动画拖影。
@MainActor
final class CandidateScrollEdgeFadeMask {
  enum Axis: Equatable {
    case horizontal
    case vertical
  }

  struct Preset: Equatable {
    /// 单侧最大渐变羽化长度（pt）。
    let maxFadeLength: CGFloat
    /// 单侧羽化长度占视口跨度的最大比例上限。
    let maxViewportFraction: CGFloat
    /// 触发边缘羽化的最小溢出阈值（pt）。
    let scrollThreshold: CGFloat

    /// 候选栏横向滚动、工具栏滚动与展开候选网格纵向滚动共用的标准 `20pt` 羽化参数。
    static let standard = Preset(
      maxFadeLength: 20,
      maxViewportFraction: 0.5,
      scrollThreshold: 1.0
    )

    /// 顶栏紧凑候选拼音条（`NineKeyStripSpellingBar` 等）使用的 `min(0.25 * width, 12pt)` 羽化参数。
    static let compactSyllable = Preset(
      maxFadeLength: 12,
      maxViewportFraction: 0.25,
      scrollThreshold: 0.5
    )
  }

  let axis: Axis
  var preset: Preset {
    didSet {
      guard oldValue != preset else { return }
      lastAppliedSignature = nil
    }
  }

  private let gradientLayer = CAGradientLayer()
  private(set) var showsStartFade = false
  private(set) var showsEndFade = false
  private(set) var appliedLocations: [CGFloat] = []
  private var lastAppliedSignature: Signature?

  private struct Signature: Equatable {
    let bounds: CGRect
    let startFraction: CGFloat
    let endFraction: CGFloat
    let showsStart: Bool
    let showsEnd: Bool
  }

  init(axis: Axis, preset: Preset = .standard) {
    self.axis = axis
    self.preset = preset
    switch axis {
    case .horizontal:
      gradientLayer.startPoint = CGPoint(x: 0, y: 0.5)
      gradientLayer.endPoint = CGPoint(x: 1, y: 0.5)
    case .vertical:
      gradientLayer.startPoint = CGPoint(x: 0.5, y: 0)
      gradientLayer.endPoint = CGPoint(x: 0.5, y: 1)
    }
  }

  /// 当前遮罩是否已挂载到目标滚动视图图层上。
  func isAttached(to scrollView: UIScrollView) -> Bool {
    scrollView.layer.mask === gradientLayer
  }

  /// 卸载遮罩并清空缓存状态。
  func detach(from scrollView: UIScrollView) {
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    if scrollView.layer.mask === gradientLayer {
      scrollView.layer.mask = nil
    }
    CATransaction.commit()
    showsStartFade = false
    showsEndFade = false
    appliedLocations = []
    lastAppliedSignature = nil
  }

  /// 根据滚动视图当前 `bounds`、`contentSize` 与 `adjustedContentInset` 刷新边缘遮罩。
  func update(for scrollView: UIScrollView) {
    let bounds = scrollView.bounds
    let inset = scrollView.adjustedContentInset
    let viewportSpan: CGFloat
    let contentSpan: CGFloat
    let offset: CGFloat
    let leadingInset: CGFloat
    let trailingInset: CGFloat

    switch axis {
    case .horizontal:
      viewportSpan = bounds.width
      contentSpan = scrollView.contentSize.width
      offset = bounds.origin.x
      leadingInset = inset.left
      trailingInset = inset.right
    case .vertical:
      viewportSpan = bounds.height
      contentSpan = scrollView.contentSize.height
      offset = bounds.origin.y
      leadingInset = inset.top
      trailingInset = inset.bottom
    }

    guard viewportSpan > 1, contentSpan > 1 else {
      detach(from: scrollView)
      return
    }

    let totalScrollableSpan = contentSpan + leadingInset + trailingInset
    let canScroll = totalScrollableSpan > (viewportSpan + preset.scrollThreshold)
    guard canScroll || scrollView.isTracking || scrollView.isDecelerating else {
      detach(from: scrollView)
      return
    }

    let scrolledDistance = max(0, offset + leadingInset)
    let scrolledFromStart = scrolledDistance > preset.scrollThreshold
    let remainingToEnd = max(0, (contentSpan + trailingInset) - (offset + viewportSpan))
    let hasMoreAtEnd = remainingToEnd > preset.scrollThreshold

    guard scrolledFromStart || hasMoreAtEnd else {
      detach(from: scrollView)
      return
    }

    let fadeSpan = min(viewportSpan * preset.maxViewportFraction, preset.maxFadeLength)
    let startFadeSpan = scrolledFromStart ? min(fadeSpan, scrolledDistance) : 0
    let endFadeSpan = hasMoreAtEnd ? min(fadeSpan, remainingToEnd) : 0
    let startFraction = min(max(startFadeSpan / max(viewportSpan, 1), 0), 0.5)
    let endFraction = min(max(endFadeSpan / max(viewportSpan, 1), 0), 0.5)
    let signature = Signature(
      bounds: bounds,
      startFraction: startFraction,
      endFraction: endFraction,
      showsStart: scrolledFromStart,
      showsEnd: hasMoreAtEnd
    )

    guard signature != lastAppliedSignature || scrollView.layer.mask !== gradientLayer else {
      return
    }
    lastAppliedSignature = signature
    showsStartFade = scrolledFromStart
    showsEndFade = hasMoreAtEnd
    let locations: [CGFloat] = [0, startFraction, 1 - endFraction, 1]
    appliedLocations = locations

    let startColor = UIColor(white: 0, alpha: scrolledFromStart ? 0 : 1).cgColor
    let opaqueColor = UIColor.black.cgColor
    let endColor = UIColor(white: 0, alpha: hasMoreAtEnd ? 0 : 1).cgColor

    CATransaction.begin()
    CATransaction.setDisableActions(true)
    gradientLayer.frame = bounds
    gradientLayer.colors = [startColor, opaqueColor, opaqueColor, endColor]
    gradientLayer.locations = locations.map { NSNumber(value: Double($0)) }
    if scrollView.layer.mask !== gradientLayer {
      scrollView.layer.mask = gradientLayer
    }
    CATransaction.commit()
  }
}

/// 附带边缘柔化遮罩的轻量 `UIScrollView`（供读音行横向拼音条等非 `CandidateScrollView` 场景复用）。
@MainActor
final class EdgeFadingScrollView: UIScrollView {
  let edgeFadeMask: CandidateScrollEdgeFadeMask

  init(axis: CandidateScrollEdgeFadeMask.Axis, preset: CandidateScrollEdgeFadeMask.Preset = .standard) {
    self.edgeFadeMask = CandidateScrollEdgeFadeMask(axis: axis, preset: preset)
    super.init(frame: .zero)
    disableEdgeEffects()
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

  override func layoutSubviews() {
    super.layoutSubviews()
    edgeFadeMask.update(for: self)
  }
}

