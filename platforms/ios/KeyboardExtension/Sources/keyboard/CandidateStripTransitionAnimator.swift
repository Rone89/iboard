import QuartzCore
import UIKit

/// 浮于候选词按钮下层的独立选中框视图。
///
/// 将选中气泡/胶囊/桌面主题选中条从首个候选按钮自身背景中拆分出来后：
/// - 「形变」模式下可直接用弹簧 `UIView.animate` 平滑伸缩 `frame`，不闪烁、不压扁圆角且连打保留动量；
/// - 其余样式（含「淡入」与所有动态样式）下旧选中框随样式方向退场淡出，新选中框与首选词同频同行程弹簧入场。
@MainActor
final class CandidateSelectionPillView: UIView {
  struct Style: Equatable {
    let backgroundColor: UIColor?
    let cornerRadius: CGFloat
    let borderWidth: CGFloat
    let borderColor: UIColor?
    let barColor: UIColor?
    let barLayout: CandidateSkinLayout?
    let barFontSize: CGFloat
    let shadowColor: UIColor?
    let shadowRadius: CGFloat
    let shadowOffset: CGSize

    init(
      backgroundColor: UIColor?,
      cornerRadius: CGFloat,
      borderWidth: CGFloat,
      borderColor: UIColor?,
      barColor: UIColor?,
      barLayout: CandidateSkinLayout?,
      barFontSize: CGFloat,
      shadowColor: UIColor? = nil,
      shadowRadius: CGFloat = 0,
      shadowOffset: CGSize = .zero
    ) {
      self.backgroundColor = backgroundColor
      self.cornerRadius = cornerRadius
      self.borderWidth = borderWidth
      self.borderColor = borderColor
      self.barColor = barColor
      self.barLayout = barLayout
      self.barFontSize = barFontSize
      self.shadowColor = shadowColor
      self.shadowRadius = shadowRadius
      self.shadowOffset = shadowOffset
    }

    static let hidden = Style(
      backgroundColor: nil,
      cornerRadius: 0,
      borderWidth: 0,
      borderColor: nil,
      barColor: nil,
      barLayout: nil,
      barFontSize: 18
    )
  }

  private(set) var appliedStyle: Style = .hidden
  private var barView: CandidateSelectionBarView?

  override init(frame: CGRect) {
    super.init(frame: frame)
    isUserInteractionEnabled = false
    isAccessibilityElement = false
    accessibilityIdentifier = "candidateSelectionPill"
    layer.cornerCurve = .continuous
    isHidden = true
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

  func apply(_ style: Style, traits: UITraitCollection) {
    let barChanged = barView == nil && style.barColor != nil
      || barView != nil && style.barColor == nil
      || appliedStyle.barColor != style.barColor
      || appliedStyle.barLayout != style.barLayout
      || abs(appliedStyle.barFontSize - style.barFontSize) > 0.01
    appliedStyle = style
    backgroundColor = style.backgroundColor
    updateResolvedCornerRadius()
    layer.borderWidth = style.borderWidth
    layer.borderColor = style.borderColor?.resolvedColor(with: traits).cgColor
    if let shadowColor = style.shadowColor {
      let resolved = shadowColor.resolvedColor(with: traits)
      let alpha = Float(resolved.cgColor.alpha)
      layer.shadowColor = resolved.withAlphaComponent(1).cgColor
      layer.shadowOpacity = alpha
      layer.shadowRadius = style.shadowRadius
      layer.shadowOffset = style.shadowOffset
    } else {
      layer.shadowColor = nil
      layer.shadowOpacity = 0
      layer.shadowRadius = 0
      layer.shadowOffset = .zero
    }
    if barChanged {
      barView?.removeFromSuperview()
      if let barColor = style.barColor {
        let bar = CandidateSelectionBarView(color: barColor, layout: style.barLayout, fontSize: style.barFontSize)
        bar.frame = bounds
        bar.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        addSubview(bar)
        barView = bar
      } else {
        barView = nil
      }
    }
  }

  override func layoutSubviews() {
    super.layoutSubviews()
    updateResolvedCornerRadius()
    if let barView, barView.frame != bounds {
      barView.frame = bounds
      barView.setNeedsDisplay()
    }
  }

  /// 将圆角夹紧到当前最短边的一半，使大圆角配置自动收缩为标准全胶囊并在形变动画期间保持平滑。
  private func updateResolvedCornerRadius() {
    let maxRadius = min(bounds.width, bounds.height) * 0.5
    layer.cornerRadius = maxRadius > 0 ? min(appliedStyle.cornerRadius, maxRadius) : appliedStyle.cornerRadius
  }

  /// 基于当前选中框外观与几何快照生成轻量退场替身，不依赖离屏 `snapshotView`，低内存且在单元测试中同样稳定。
  static func makeExitGhost(
    from snapshot: CandidateSelectionPillSnapshot,
    contentOffsetDeltaX: CGFloat,
    traits: UITraitCollection
  ) -> CandidateSelectionPillView {
    let ghostFrame = snapshot.frame.offsetBy(dx: contentOffsetDeltaX, dy: 0)
    let ghost = CandidateSelectionPillView(frame: .zero)
    ghost.accessibilityIdentifier = "candidateSelectionPillExitGhost"
    ghost.isHidden = false
    ghost.apply(snapshot.style, traits: traits)
    ghost.bounds = CGRect(origin: .zero, size: ghostFrame.size)
    ghost.center = CGPoint(x: ghostFrame.midX, y: ghostFrame.midY)
    ghost.alpha = snapshot.opacity
    ghost.layer.transform = snapshot.transform
    ghost.layoutIfNeeded()
    return ghost
  }
}

/// 候选栏更新前捕获的选中框视觉快照（含表现层位置、尺寸、透明度、变换及与首词锁定的参考高度）。
struct CandidateSelectionPillSnapshot {
  let frame: CGRect
  let referenceHeight: CGFloat
  let visibleInViewport: Bool
  let scrollOffsetX: CGFloat
  let opacity: CGFloat
  let transform: CATransform3D
  let style: CandidateSelectionPillView.Style

  init(
    frame: CGRect,
    referenceHeight: CGFloat? = nil,
    visibleInViewport: Bool,
    scrollOffsetX: CGFloat,
    opacity: CGFloat,
    transform: CATransform3D,
    style: CandidateSelectionPillView.Style
  ) {
    self.frame = frame
    self.referenceHeight = (referenceHeight ?? frame.height) >= 0.5 ? (referenceHeight ?? frame.height) : frame.height
    self.visibleInViewport = visibleInViewport
    self.scrollOffsetX = scrollOffsetX
    self.opacity = opacity
    self.transform = transform
    self.style = style
  }
}

/// 候选栏更新前捕获的单个旧候选词轻量文字快照，用于生成与 Y 键盘 `0x1004ca87c` 一致的 `UILabel` 退场残影。
struct CandidateWordSnapshot {
  let index: Int
  let frameInScrollView: CGRect
  let referenceWidth: CGFloat
  let referenceHeight: CGFloat
  let visibleInViewport: Bool
  let scrollOffsetX: CGFloat
  let opacity: CGFloat
  let transform: CATransform3D
  let attributedText: NSAttributedString?
  let text: String?
  let font: UIFont?
  let textColor: UIColor?
  let textAlignment: NSTextAlignment
  let numberOfLines: Int
  let lineBreakMode: NSLineBreakMode
  let adjustsFontSizeToFitWidth: Bool
  let minimumScaleFactor: CGFloat
  let baselineAdjustment: UIBaselineAdjustment

  @MainActor
  func makeExitGhost(contentOffsetDeltaX: CGFloat) -> UILabel {
    let ghostFrame = frameInScrollView.offsetBy(dx: contentOffsetDeltaX, dy: 0)
    let ghost = UILabel()
    ghost.accessibilityIdentifier = "candidateWordExitGhost"
    ghost.isUserInteractionEnabled = false
    ghost.isAccessibilityElement = false
    ghost.numberOfLines = numberOfLines
    if let font {
      ghost.font = font
    }
    if let textColor {
      ghost.textColor = textColor
    }
    if let attributedText, attributedText.length > 0 {
      ghost.attributedText = attributedText
    } else {
      ghost.text = text
    }
    ghost.textAlignment = textAlignment
    ghost.lineBreakMode = lineBreakMode
    ghost.adjustsFontSizeToFitWidth = adjustsFontSizeToFitWidth
    ghost.minimumScaleFactor = minimumScaleFactor
    ghost.baselineAdjustment = baselineAdjustment
    ghost.bounds = CGRect(origin: .zero, size: ghostFrame.size)
    ghost.center = CGPoint(x: ghostFrame.midX, y: ghostFrame.midY)
    ghost.alpha = opacity
    ghost.layer.transform = transform
    return ghost
  }
}

/// 候选栏更新前一次性采集的整栏视觉快照（包含旧选中框与全部可见旧候选词）。
struct CandidateStripSnapshot {
  let pill: CandidateSelectionPillSnapshot?
  let words: [CandidateWordSnapshot]
}

/// 候选栏单个词块切换动画的纯参数描述（便于单测断言各样式参数）。
struct CandidateTransitionSpec: Equatable {
  let effectiveStyle: CandidateTransitionStyle
  let physics: CandidateTransitionPhysics
  let fromOpacity: Float
  let springInitialVelocity: CGFloat

  var translationX: CGFloat { physics.translationX }
  var verticalHeightFactor: CGFloat { physics.verticalHeightFactor }
  var translationY: CGFloat { physics.resolvedTranslationY(forHeight: CandidateTransitionPhysics.defaultReferenceHeight) }
  var fromScale: CGFloat { physics.fromScale }
  var flipAngleX: CGFloat { physics.flipAngleX }
  var flipPerspectiveM34: CGFloat { physics.flipPerspectiveM34 }
  var usesMorph: Bool { physics.usesMorph }
  var morphHorizontalInset: CGFloat { physics.morphHorizontalInset }
  var morphMinScaleX: CGFloat { physics.morphMinScaleX }
  var morphFromOpacity: Float { physics.morphFromOpacity }
  var selectionPillBehavior: CandidateSelectionPillBehavior { physics.selectionPillBehavior }
  var exit: CandidateTransitionExitSpec { physics.exit }
  var response: CFTimeInterval { physics.effectiveResponse }
  var dampingFraction: CGFloat { physics.effectiveDampingFraction }
  var stagger: CFTimeInterval { physics.stagger }
  /// 级联延迟的最大步数上限：超出该序号的词块照常播放动画，只封顶延迟避免后排候选显得拖沓。
  var maxStaggerStep: Int { physics.maxStaggerStep }
  var usesSpring: Bool { true }
  var springStiffness: CGFloat { physics.springStiffness }
  var springDamping: CGFloat { physics.springDamping }

  func resolvedTranslationY(forHeight height: CGFloat) -> CGFloat {
    physics.resolvedTranslationY(forHeight: height)
  }

  /// 计算入场起始不透明度：`.morph` 在存在旧槽位时为 `0.35`（与 Y 键盘 `0x1004ce010` 对齐），其余情况为 `0.0`。
  func entryFromOpacity(hasPreviousFrame: Bool) -> Float {
    if usesMorph && hasPreviousFrame {
      return morphFromOpacity
    }
    return fromOpacity
  }
}

/// 候选栏词语与独立选中框切换动画器（与 Y 键盘 `CandidateStripView` 全链路对齐）。
///
/// - 每次候选刷新前采集旧选中框与可见旧候选词的 `presentationLayer` 快照；刷新时以轻量 `UILabel` 与选中框替身按样式方向同步退场（列表缩短时被裁掉的尾词以 `0.24s` 向右轻扫淡出）；
/// - 候选词文字按钮通过纯 `CALayer` 表现层 `CAAnimationGroup` 驱动入场，模型层始终处于最终落位，快速打字中途点击不丢命中；
/// - 独立选中框（`CandidateSelectionPillView`）与 Y 键盘逐项对齐：
///   - `.morph`：首次出现弹簧淡入，后续通过 `UIView.animate(usingSpringWithDamping:)` 平滑伸缩 `frame`，连打不打断已有弹簧速度、圆角不压扁；
///   - 其余样式（含 `.fade` 及全部动态样式）：旧选中框替身按样式退场，新选中框与首词共享同一 `baseTime` 与纵向参考高度，做到严格锁步入退场；
/// - 连续输入时按两次候选刷新间隔 `dt` 动态计算速度系数 `cadenceScale = clamp(dt / 0.30, 0.55, 1.0)`，同比加快 `response`、`stagger` 与退场时长。
@MainActor
final class CandidateStripTransitionAnimator {
  static let animationKey = "msime.candidateWordTransition"
  /// 连续打字节奏自适应的参考间隔（秒）：间隔小于该值时按比例加速 `response` 与 `stagger`。
  static let cadenceReferenceInterval: CFTimeInterval = 0.30
  /// 连续高速打字时 `response` 与 `stagger` 的最低缩放下限。
  static let minimumCadenceScale: CGFloat = 0.55
  /// 旧词残影采集的最低可见不透明度阈值（与 Y 键盘 `0x1004cabac` 的 `0.05` 一致）。
  static let minimumGhostOpacity: CGFloat = 0.05

  private var lastDisplayedWords: [String] = []
  /// 上一轮候选词块在 `scrollView` 坐标系中的可见矩形，供 `.morph` 形变与未变词平移计算位差与宽度缩放比。
  private var lastDisplayedFrames: [CGRect] = []
  /// 上一轮选中框的几何与样式快照（当调用方未在布局前显式传入时作为回退）。
  private var lastPillSnapshot: CandidateSelectionPillSnapshot?
  /// 上一轮候选词的轻量文字快照（当调用方未在布局前显式传入时作为回退）。
  private var lastWordSnapshots: [CandidateWordSnapshot] = []
  /// 上一轮高亮选中的候选下标。
  private var lastSelectedIndex: Int?
  /// 上一次实际触发候选切换动画的时间戳，用于计算连打节奏缩放系数。
  private var lastAnimationTimestamp: CFTimeInterval?
  private var wasShowingStrip = false
  /// 正在播退场动画的选中框与旧候选词替身视图，新一轮切换或重置时会立刻移除，避免连打叠影。
  private(set) var activeExitGhosts: [UIView] = []
  /// 最近一次 `.morph` 弹簧 `frame` 动画的目标矩形，用于保护 `layoutSubviews` 不打断进行中的形变。
  private var activePillMorphTargetFrame: CGRect?

  /// 正在播退场动画的旧候选词替身视图（便于测试断言）。
  var activeWordExitGhosts: [UIView] {
    activeExitGhosts.filter { $0.accessibilityIdentifier == "candidateWordExitGhost" }
  }

  /// 正在播退场动画的旧选中框替身视图（便于测试断言）。
  var activeSelectionPillExitGhosts: [UIView] {
    activeExitGhosts.filter { $0.accessibilityIdentifier == "candidateSelectionPillExitGhost" }
  }

  /// 检查选中框图层上是否正挂有正在进行的 `bounds`/`position` 弹簧形变动画。
  private static func hasActiveMorphAnimation(_ pill: UIView) -> Bool {
    let keys = pill.layer.animationKeys() ?? []
    return keys.contains { $0.contains("bounds") || $0.contains("position") }
  }

  /// 当前选中框是否正处于 `.morph` 弹簧 `frame` 动画中（且外部目标框未偏离本次动画目标）。
  func isMorphingSelectionPill(_ pill: UIView, toward targetFrame: CGRect) -> Bool {
    guard let morphTarget = activePillMorphTargetFrame,
          Self.rectsApproximatelyEqual(morphTarget, targetFrame) else {
      return false
    }
    return Self.hasActiveMorphAnimation(pill)
  }

  /// 在连打形变途中，是否应暂缓无动画强设 `pill.frame`，交由 `animateIfNeeded` 沿用已有弹簧速度平滑重定向。
  func shouldDeferPillFrameForActiveMorph(
    pill: CandidateSelectionPillView,
    style: CandidateTransitionStyle,
    stripVisible: Bool,
    suppressed: Bool,
    reduceMotion: Bool? = nil
  ) -> Bool {
    guard stripVisible, !suppressed, !pill.isHidden, wasShowingStrip else { return false }
    let effective = style.resolved(reduceMotion: reduceMotion ?? UIAccessibility.isReduceMotionEnabled)
    guard effective == .morph else { return false }
    return activePillMorphTargetFrame != nil && Self.hasActiveMorphAnimation(pill)
  }

  /// 根据两次候选切换之间的时间间隔计算速度缩放系数：`clamp(dt / 0.30, 0.55, 1.0)`。
  static func cadenceScale(elapsed: CFTimeInterval?) -> CGFloat {
    guard let elapsed, elapsed.isFinite, elapsed >= 0 else { return 1.0 }
    let ratio = elapsed / cadenceReferenceInterval
    return CGFloat(min(max(ratio, Double(minimumCadenceScale)), 1.0))
  }

  /// 新一笔滑行起手时调用；滑行实时预览与常规候选复用同一套增量差分与节奏缩放过渡，此处保留为兼容钩子。
  func beginGlideStroke() {}

  /// 在更新候选按钮和布局之前捕获当前选中框的表现层视觉快照。
  func captureSelectionPillSnapshot(
    pill: CandidateSelectionPillView?,
    in scrollView: UIScrollView,
    referenceHeight: CGFloat? = nil
  ) -> CandidateSelectionPillSnapshot? {
    guard let pill, !pill.isHidden else { return nil }
    let presentation = pill.layer.presentation()
    let resolvedFrame: CGRect
    if Self.hasActiveMorphAnimation(pill),
       let presentation,
       presentation.bounds.width > 1,
       presentation.bounds.height >= 0.5 {
      resolvedFrame = CGRect(
        x: presentation.position.x - presentation.bounds.width * 0.5,
        y: presentation.position.y - presentation.bounds.height * 0.5,
        width: presentation.bounds.width,
        height: presentation.bounds.height
      )
    } else {
      resolvedFrame = pill.frame
    }
    guard resolvedFrame.width > 1, resolvedFrame.height >= 0.5 else { return nil }
    let visibleRect = CGRect(origin: scrollView.contentOffset, size: scrollView.bounds.size)
    let visibleInViewport = scrollView.bounds.width <= 1 || resolvedFrame.intersects(visibleRect)
    return CandidateSelectionPillSnapshot(
      frame: resolvedFrame,
      referenceHeight: referenceHeight ?? resolvedFrame.height,
      visibleInViewport: visibleInViewport,
      scrollOffsetX: scrollView.contentOffset.x,
      opacity: CGFloat(presentation?.opacity ?? pill.layer.opacity),
      transform: presentation?.transform ?? pill.layer.transform,
      style: pill.appliedStyle
    )
  }

  /// 在更新候选按钮和布局之前一次性捕获旧选中框与全部可见旧候选词快照（与 Y 键盘 `0x1004ca87c` 对齐）。
  func captureStripSnapshot(
    buttons: [UIButton],
    pill: CandidateSelectionPillView?,
    selectedIndex: Int?,
    in scrollView: UIScrollView
  ) -> CandidateStripSnapshot {
    let selectedHeight: CGFloat? = {
      guard let selectedIndex, buttons.indices.contains(selectedIndex), !buttons[selectedIndex].isHidden else {
        return nil
      }
      let frame = Self.frameInScrollView(of: buttons[selectedIndex], scrollView: scrollView)
      return frame.height > 1 ? frame.height : nil
    }()
    let pillSnapshot = captureSelectionPillSnapshot(
      pill: pill,
      in: scrollView,
      referenceHeight: selectedHeight
    )
    let activeWordLimit = wasShowingStrip && !lastDisplayedWords.isEmpty ? lastDisplayedWords.count : buttons.count
    let wordSnapshots = Self.captureWordSnapshots(
      buttons: buttons,
      in: scrollView,
      maxCount: activeWordLimit,
      fallbackWords: lastDisplayedWords,
      usePresentationLayer: true
    )
    return CandidateStripSnapshot(pill: pillSnapshot, words: wordSnapshots)
  }

  /// 为当前可见候选按钮采集轻量文字快照（供退场 `UILabel` 克隆使用）。
  private static func captureWordSnapshots(
    buttons: [UIButton],
    in scrollView: UIScrollView,
    maxCount: Int,
    fallbackWords: [String],
    usePresentationLayer: Bool
  ) -> [CandidateWordSnapshot] {
    let limit = min(buttons.count, max(0, maxCount))
    guard limit > 0 else { return [] }
    let visibleRect = CGRect(origin: scrollView.contentOffset, size: scrollView.bounds.size)
    let scrollOffsetX = scrollView.contentOffset.x
    var snapshots: [CandidateWordSnapshot] = []
    snapshots.reserveCapacity(min(limit, 9))
    for index in 0..<limit {
      let button = buttons[index]
      guard !button.isHidden else { continue }
      let buttonFrame = frameInScrollView(of: button, scrollView: scrollView)
      guard buttonFrame.width > 1, buttonFrame.height > 1 else { continue }
      let sourceLayer: CALayer = usePresentationLayer ? (button.layer.presentation() ?? button.layer) : button.layer
      let opacity = CGFloat(sourceLayer.opacity)
      guard opacity > minimumGhostOpacity else { continue }
      let visibleInViewport = scrollView.bounds.width <= 1 || buttonFrame.intersects(visibleRect)

      let labelFrame: CGRect
      let attributedText: NSAttributedString?
      let text: String?
      let font: UIFont?
      let textColor: UIColor?
      let textAlignment: NSTextAlignment
      let numberOfLines: Int
      let lineBreakMode: NSLineBreakMode
      let adjustsFontSizeToFitWidth: Bool
      let minimumScaleFactor: CGFloat
      let baselineAdjustment: UIBaselineAdjustment

      if let titleLabel = button.titleLabel,
         titleLabel.isDescendant(of: scrollView),
         titleLabel.bounds.width > 1,
         titleLabel.bounds.height > 1,
         ((titleLabel.attributedText?.length ?? 0) > 0 || !(titleLabel.text ?? "").isEmpty) {
        labelFrame = titleLabel.convert(titleLabel.bounds, to: scrollView)
        attributedText = titleLabel.attributedText
        text = titleLabel.text
        font = titleLabel.font
        textColor = titleLabel.textColor
        textAlignment = titleLabel.textAlignment
        numberOfLines = titleLabel.numberOfLines
        lineBreakMode = titleLabel.lineBreakMode
        adjustsFontSizeToFitWidth = titleLabel.adjustsFontSizeToFitWidth
        minimumScaleFactor = titleLabel.minimumScaleFactor
        baselineAdjustment = titleLabel.baselineAdjustment
      } else {
        let configAttributed = button.configuration?.attributedTitle.map(NSAttributedString.init)
        let currentAttributed = button.currentAttributedTitle
        let resolvedAttributed = (configAttributed?.length ?? 0) > 0
          ? configAttributed
          : ((currentAttributed?.length ?? 0) > 0 ? currentAttributed : nil)
        let fallbackWord = fallbackWords.indices.contains(index) ? fallbackWords[index] : nil
        let resolvedText = button.configuration?.title ?? button.currentTitle ?? button.titleLabel?.text ?? fallbackWord
        guard resolvedAttributed != nil || !(resolvedText ?? "").isEmpty else { continue }
        labelFrame = buttonFrame
        attributedText = resolvedAttributed
        text = resolvedText
        font = button.titleLabel?.font
        textColor = button.configuration?.baseForegroundColor ?? button.currentTitleColor
        textAlignment = button.titleLabel?.textAlignment ?? .center
        numberOfLines = button.titleLabel?.numberOfLines ?? 1
        lineBreakMode = button.titleLabel?.lineBreakMode ?? .byTruncatingTail
        adjustsFontSizeToFitWidth = button.titleLabel?.adjustsFontSizeToFitWidth ?? false
        minimumScaleFactor = button.titleLabel?.minimumScaleFactor ?? 0
        baselineAdjustment = button.titleLabel?.baselineAdjustment ?? .alignBaselines
      }

      snapshots.append(CandidateWordSnapshot(
        index: index,
        frameInScrollView: labelFrame,
        referenceWidth: buttonFrame.width,
        referenceHeight: buttonFrame.height,
        visibleInViewport: visibleInViewport,
        scrollOffsetX: scrollOffsetX,
        opacity: opacity,
        transform: usePresentationLayer ? sourceLayer.transform : CATransform3DIdentity,
        attributedText: attributedText,
        text: text,
        font: font,
        textColor: textColor,
        textAlignment: textAlignment,
        numberOfLines: numberOfLines,
        lineBreakMode: lineBreakMode,
        adjustsFontSizeToFitWidth: adjustsFontSizeToFitWidth,
        minimumScaleFactor: minimumScaleFactor,
        baselineAdjustment: baselineAdjustment
      ))
    }
    return snapshots
  }

  /// 根据用户样式与系统「减弱动态效果」计算实际动画参数；`.none` 返回 `nil`。
  static func spec(for style: CandidateTransitionStyle, reduceMotion: Bool) -> CandidateTransitionSpec? {
    let effective = style.resolved(reduceMotion: reduceMotion)
    guard let physics = CandidateTransitionPhysics.parameters(for: effective) else {
      return nil
    }
    return CandidateTransitionSpec(
      effectiveStyle: effective,
      physics: physics,
      fromOpacity: 0,
      springInitialVelocity: 0
    )
  }

  /// 计算本轮需要播放切换动画的候选槽位下标：
  /// 候选条从隐藏或空列表出现时全部变化；持续组字期间仅对词面发生改变或新出现的槽位触发。
  static func changedOffsets(previous: [String], current: [String], stripWasHidden: Bool) -> [Int] {
    guard !current.isEmpty else { return [] }
    if stripWasHidden || previous.isEmpty {
      return Array(current.indices)
    }
    var changed: [Int] = []
    changed.reserveCapacity(current.count)
    for index in current.indices where !previous.indices.contains(index) || previous[index] != current[index] {
      changed.append(index)
    }
    return changed
  }

  /// 构造 `.morph` 形变的 FLIP 起始 `CATransform3D`（先平移至旧槽位中心，再按有效内容宽比缩放 X 轴，最小不低于 `minScaleX`）。
  static func morphStartTransform(
    previousFrame: CGRect,
    currentFrame: CGRect,
    horizontalInset: CGFloat,
    minScaleX: CGFloat,
    motionScale: CGFloat = 1.0
  ) -> CATransform3D? {
    guard previousFrame.width > 1, currentFrame.width > 1 else { return nil }
    let oldInnerWidth = previousFrame.width > horizontalInset * 2
      ? previousFrame.width - horizontalInset * 2
      : previousFrame.width
    let newInnerWidth = currentFrame.width > horizontalInset * 2
      ? currentFrame.width - horizontalInset * 2
      : currentFrame.width
    guard newInnerWidth > 1 else { return nil }
    let rawScaleX = max(oldInnerWidth / newInnerWidth, minScaleX)
    let startScaleX = 1.0 + (rawScaleX - 1.0) * motionScale
    let dx = (previousFrame.midX - currentFrame.midX) * motionScale
    var transform = CATransform3DIdentity
    transform = CATransform3DTranslate(transform, dx, 0, 0)
    transform = CATransform3DScale(transform, startScaleX, 1, 1)
    return transform
  }

  /// 构造 `.flip` 3D 翻牌的起始 `CATransform3D`（设置 `m34` 透视后绕 X 轴旋转）。
  static func flipStartTransform(
    angleX: CGFloat,
    perspectiveM34: CGFloat,
    motionScale: CGFloat = 1.0
  ) -> CATransform3D {
    var transform = CATransform3DIdentity
    transform.m34 = perspectiveM34
    return CATransform3DRotate(transform, angleX * motionScale, 1, 0, 0)
  }

  /// 构造选中框与旧候选词退场替身的终点 `CATransform3D`（与 Y 键盘 `0x1004d2708` 保持逐项一致）。
  static func exitEndTransform(
    for exit: CandidateTransitionExitSpec,
    bounds: CGRect,
    referenceWidth: CGFloat? = nil,
    referenceHeight: CGFloat? = nil
  ) -> CATransform3D {
    if exit.flipAngleX != 0 {
      return flipStartTransform(angleX: exit.flipAngleX, perspectiveM34: exit.flipPerspectiveM34)
    }
    if exit.toScale != 1 {
      return CATransform3DMakeScale(exit.toScale, exit.toScale, 1)
    }
    let width = (referenceWidth ?? bounds.width) > 1 ? (referenceWidth ?? bounds.width) : bounds.width
    let height = (referenceHeight ?? bounds.height) > 1 ? (referenceHeight ?? bounds.height) : bounds.height
    let dx = exit.resolvedTranslationX(forWidth: width)
    let dy = exit.resolvedTranslationY(forHeight: height)
    if dx != 0 || dy != 0 {
      return CATransform3DMakeTranslation(dx, dy, 0)
    }
    return CATransform3DIdentity
  }

  /// 与 Y 键盘 `0x100580a40` 一致：由 `(response * responseScale, dampingFraction)` 换算弹簧稳定时长供 `UIView.animate` 使用。
  static func springSettlingDuration(
    spec: CandidateTransitionSpec,
    responseScale: CFTimeInterval = 1.0
  ) -> TimeInterval {
    let effectiveResponse = max(spec.response * responseScale, CandidateTransitionPhysics.minimumResponse)
    let omega = (2 * CGFloat.pi) / CGFloat(effectiveResponse)
    let spring = CASpringAnimation(keyPath: "position")
    spring.mass = 1.0
    spring.stiffness = omega * omega
    spring.damping = (4 * CGFloat.pi * spec.dampingFraction) / CGFloat(effectiveResponse)
    spring.initialVelocity = spec.springInitialVelocity
    return min(
      max(spring.settlingDuration, effectiveResponse),
      CandidateTransitionPhysics.maximumSettlingDuration
    )
  }

  /// 候选栏收起、键盘消失或内存告警时重置追踪态并清理残留动画与退场替身。
  func reset(buttons: [UIView], selectionPill: UIView? = nil) {
    lastDisplayedWords = []
    lastDisplayedFrames = []
    lastPillSnapshot = nil
    lastWordSnapshots = []
    lastSelectedIndex = nil
    lastAnimationTimestamp = nil
    activePillMorphTargetFrame = nil
    wasShowingStrip = false
    clearActiveExitGhosts()
    for view in buttons {
      view.layer.removeAnimation(forKey: Self.animationKey)
      if let button = view as? UIButton {
        button.titleLabel?.layer.removeAnimation(forKey: Self.animationKey)
      }
    }
    selectionPill?.layer.removeAllAnimations()
  }

  /// 返回候选按钮的动画目标图层：直接作用于按钮整块 `button.layer`。
  static func animationTargetLayer(for button: UIButton) -> CALayer {
    button.layer
  }

  private func clearActiveExitGhosts() {
    guard !activeExitGhosts.isEmpty else { return }
    for ghost in activeExitGhosts {
      ghost.layer.removeAllAnimations()
      ghost.removeFromSuperview()
    }
    activeExitGhosts.removeAll()
  }

  private static func rectsApproximatelyEqual(_ lhs: CGRect, _ rhs: CGRect) -> Bool {
    abs(lhs.origin.x - rhs.origin.x) < 0.5
      && abs(lhs.origin.y - rhs.origin.y) < 0.5
      && abs(lhs.size.width - rhs.size.width) < 0.5
      && abs(lhs.size.height - rhs.size.height) < 0.5
  }

  /// 计算按钮在 `scrollView` 坐标系中的布局矩形，兼容容器嵌套（`CandidateStripRow`）与直接子视图。
  private static func frameInScrollView(of button: UIButton, scrollView: UIScrollView) -> CGRect {
    if button.isDescendant(of: scrollView) {
      return button.convert(button.bounds, to: scrollView)
    }
    return button.frame
  }

  /// 若调用方为了延续 `.morph` 动量暂缓了 `pill.frame` 同步，而在非形变/提前返回分支退出时需确保模型层最终贴齐目标框。
  private func settleDeferredPillFrameIfNeeded(
    pill: CandidateSelectionPillView?,
    targetFrame: CGRect?
  ) {
    guard let pill, let targetFrame, !pill.isHidden, pill.frame != targetFrame else { return }
    UIView.performWithoutAnimation {
      pill.frame = targetFrame
      pill.layoutIfNeeded()
    }
  }

  /// 比对前后候选词与选中框状态，对旧词残影、新候选词按钮与独立选中框施加与 Y 键盘对齐的过渡动画。
  func animateIfNeeded(
    words: [String],
    buttons: [UIButton],
    scrollView: UIScrollView,
    style: CandidateTransitionStyle,
    stripVisible: Bool,
    suppressed: Bool,
    isGlidePreview: Bool = false,
    selectionPill: CandidateSelectionPillView? = nil,
    selectedIndex: Int? = 0,
    previousPillSnapshot: CandidateSelectionPillSnapshot? = nil,
    previousStripSnapshot: CandidateStripSnapshot? = nil,
    targetPillFrame: CGRect? = nil,
    reduceMotion: Bool? = nil,
    now: CFTimeInterval = CACurrentMediaTime()
  ) {
    let reduceMotion = reduceMotion ?? UIAccessibility.isReduceMotionEnabled
    guard stripVisible, !words.isEmpty else {
      // 候选栏仍可见但词表清空（例如残留读音/提示态）：与 Y 键盘 `0x1004c6098 -> 0x1004caf6c` 一致，
      // 保留旧词与旧选中框按尾词退场淡出，再清空追踪态，避免整排旧词瞬间闪没。
      if stripVisible,
         words.isEmpty,
         wasShowingStrip,
         !suppressed,
         let spec = Self.spec(for: style, reduceMotion: reduceMotion) {
        let previousWords = lastDisplayedWords
        let resolvedPreviousPill = previousStripSnapshot?.pill ?? previousPillSnapshot ?? lastPillSnapshot
        let resolvedPreviousWords = previousStripSnapshot?.words ?? lastWordSnapshots
        let elapsed = lastAnimationTimestamp.map { max(0, now - $0) }
        let cadenceScale = Self.cadenceScale(elapsed: elapsed)
        let lowPowerMode = ProcessInfo.processInfo.isLowPowerModeEnabled
        clearActiveExitGhosts()
        var pillExitGhostAnchor: UIView?
        if spec.selectionPillBehavior == .syncWithSelectedWord,
           let previousPill = resolvedPreviousPill,
           previousPill.visibleInViewport {
          let pillOffsetDeltaX = scrollView.contentOffset.x - previousPill.scrollOffsetX
          pillExitGhostAnchor = spawnAndAnimateSelectionPillExitGhost(
            from: previousPill,
            above: selectionPill,
            in: scrollView,
            contentOffsetDeltaX: pillOffsetDeltaX,
            exit: spec.exit,
            cadenceScale: cadenceScale,
            lowPowerMode: lowPowerMode
          )
        }
        if !resolvedPreviousWords.isEmpty {
          spawnAndAnimateWordExitGhosts(
            from: resolvedPreviousWords,
            previousWordCount: previousWords.count,
            currentWordCount: 0,
            changedSet: [],
            above: pillExitGhostAnchor ?? selectionPill,
            in: scrollView,
            spec: spec,
            cadenceScale: cadenceScale,
            lowPowerMode: lowPowerMode
          )
        }
        lastDisplayedWords = []
        lastDisplayedFrames = []
        lastPillSnapshot = nil
        lastWordSnapshots = []
        lastSelectedIndex = nil
        activePillMorphTargetFrame = nil
        wasShowingStrip = false
        for button in buttons {
          button.layer.removeAnimation(forKey: Self.animationKey)
          button.titleLabel?.layer.removeAnimation(forKey: Self.animationKey)
        }
        selectionPill?.layer.removeAllAnimations()
        if !activeExitGhosts.isEmpty {
          lastAnimationTimestamp = now
        }
        return
      }
      reset(buttons: buttons, selectionPill: selectionPill)
      return
    }
    let stripWasHidden = !wasShowingStrip
    let previousWords = wasShowingStrip ? lastDisplayedWords : []
    let previousFrames = wasShowingStrip ? lastDisplayedFrames : []
    let previousSelectedIndex = wasShowingStrip ? lastSelectedIndex : nil
    let resolvedPreviousPill = wasShowingStrip ? (previousStripSnapshot?.pill ?? previousPillSnapshot ?? lastPillSnapshot) : nil
    let resolvedPreviousWords = wasShowingStrip ? (previousStripSnapshot?.words ?? lastWordSnapshots) : []
    let currentFrames: [CGRect] = words.indices.map { offset in
      guard buttons.indices.contains(offset), !buttons[offset].isHidden else { return .zero }
      return Self.frameInScrollView(of: buttons[offset], scrollView: scrollView)
    }
    let changed = Self.changedOffsets(previous: previousWords, current: words, stripWasHidden: stripWasHidden)
    let resolvedSelectedIndex: Int? = {
      guard let selectedIndex, words.indices.contains(selectedIndex),
            buttons.indices.contains(selectedIndex), !buttons[selectedIndex].isHidden else {
        return nil
      }
      return selectedIndex
    }()
    let selectedButtonHeight: CGFloat? = {
      guard let selectedIndex = resolvedSelectedIndex,
            currentFrames.indices.contains(selectedIndex),
            currentFrames[selectedIndex].height > 1 else {
        return nil
      }
      return currentFrames[selectedIndex].height
    }()
    let currentPillFrame: CGRect? = {
      guard let pill = selectionPill, !pill.isHidden else { return nil }
      let frame = targetPillFrame ?? pill.frame
      guard frame.width > 1, frame.height >= 0.5 else { return nil }
      return frame
    }()
    let currentPillSnapshot: CandidateSelectionPillSnapshot? = {
      guard let pill = selectionPill, let frame = currentPillFrame else { return nil }
      let visibleRect = CGRect(origin: scrollView.contentOffset, size: scrollView.bounds.size)
      return CandidateSelectionPillSnapshot(
        frame: frame,
        referenceHeight: selectedButtonHeight ?? frame.height,
        visibleInViewport: scrollView.bounds.width <= 1 || frame.intersects(visibleRect),
        scrollOffsetX: scrollView.contentOffset.x,
        opacity: 1,
        transform: CATransform3DIdentity,
        style: pill.appliedStyle
      )
    }()
    let currentWordSnapshots = Self.captureWordSnapshots(
      buttons: buttons,
      in: scrollView,
      maxCount: words.count,
      fallbackWords: words,
      usePresentationLayer: false
    )

    lastDisplayedWords = words
    lastDisplayedFrames = currentFrames
    lastPillSnapshot = currentPillSnapshot
    lastWordSnapshots = currentWordSnapshots
    lastSelectedIndex = resolvedSelectedIndex
    wasShowingStrip = true

    guard let spec = Self.spec(for: style, reduceMotion: reduceMotion) else {
      clearActiveExitGhosts()
      activePillMorphTargetFrame = nil
      settleDeferredPillFrameIfNeeded(pill: selectionPill, targetFrame: currentPillFrame)
      for button in buttons {
        button.layer.removeAnimation(forKey: Self.animationKey)
        button.titleLabel?.layer.removeAnimation(forKey: Self.animationKey)
      }
      selectionPill?.layer.removeAllAnimations()
      return
    }
    guard !suppressed else {
      clearActiveExitGhosts()
      activePillMorphTargetFrame = nil
      settleDeferredPillFrameIfNeeded(pill: selectionPill, targetFrame: currentPillFrame)
      return
    }

    let changedSet = Set(changed)
    let shiftedUnchangedOffsets: [Int] = {
      guard !previousFrames.isEmpty else { return [] }
      var shifted: [Int] = []
      for offset in words.indices where !changedSet.contains(offset) {
        guard previousFrames.indices.contains(offset), currentFrames.indices.contains(offset) else { continue }
        let prev = previousFrames[offset]
        let curr = currentFrames[offset]
        guard prev.width > 1, curr.width > 1 else { continue }
        if abs(prev.midX - curr.midX) >= 0.5 || (spec.usesMorph && abs(prev.width - curr.width) >= 0.5) {
          shifted.append(offset)
        }
      }
      return shifted
    }()
    let pillFrameChanged: Bool = {
      guard let target = currentPillFrame else { return false }
      guard let previous = resolvedPreviousPill else { return true }
      let offsetDeltaX = scrollView.contentOffset.x - previous.scrollOffsetX
      let adjustedPrevious = previous.frame.offsetBy(dx: offsetDeltaX, dy: 0)
      return !Self.rectsApproximatelyEqual(adjustedPrevious, target)
    }()
    let selectionIndexChanged = previousSelectedIndex != resolvedSelectedIndex
    let listShrank = !stripWasHidden && words.count < previousWords.count
    guard !changed.isEmpty || !shiftedUnchangedOffsets.isEmpty || pillFrameChanged || selectionIndexChanged || listShrank else {
      settleDeferredPillFrameIfNeeded(pill: selectionPill, targetFrame: currentPillFrame)
      return
    }

    let elapsed = lastAnimationTimestamp.map { max(0, now - $0) }
    let cadenceScale = Self.cadenceScale(elapsed: elapsed)
    let scaledStagger = spec.stagger * CFTimeInterval(cadenceScale)
    let lowPowerMode = ProcessInfo.processInfo.isLowPowerModeEnabled
    let orderedOffsets = shiftedUnchangedOffsets.isEmpty
      ? changed
      : (changed + shiftedUnchangedOffsets).sorted()
    // 单次采样公共起始时钟，与 Y 键盘 `0x1004cb778` 对齐：确保首词、选中框及后续级联波次严格锁定在同一帧时间基准。
    let baseTime = CACurrentMediaTime()

    // 发生词面变化或列表缩短、进入新一轮退场时清理旧残影并生成新一轮退场替身，滑行实时预览与常规候选保持一致；
    // 纯布局或注释微调（词数与词面均未变）不清理正在播放的退场替身，避免打断动画。
    let hasWordExitRound = !stripWasHidden && (!changed.isEmpty || listShrank)
    var pillExitGhostAnchor: UIView?
    if hasWordExitRound {
      clearActiveExitGhosts()
      let selectedWordChanged = resolvedSelectedIndex.map { changedSet.contains($0) } ?? false
      if spec.selectionPillBehavior == .syncWithSelectedWord,
         selectedWordChanged,
         let previousPill = resolvedPreviousPill,
         previousPill.visibleInViewport {
        let pillOffsetDeltaX = scrollView.contentOffset.x - previousPill.scrollOffsetX
        pillExitGhostAnchor = spawnAndAnimateSelectionPillExitGhost(
          from: previousPill,
          above: selectionPill,
          in: scrollView,
          contentOffsetDeltaX: pillOffsetDeltaX,
          exit: spec.exit,
          cadenceScale: cadenceScale,
          lowPowerMode: lowPowerMode
        )
      }
      if !resolvedPreviousWords.isEmpty {
        spawnAndAnimateWordExitGhosts(
          from: resolvedPreviousWords,
          previousWordCount: previousWords.count,
          currentWordCount: words.count,
          changedSet: changedSet,
          above: pillExitGhostAnchor ?? selectionPill,
          in: scrollView,
          spec: spec,
          cadenceScale: cadenceScale,
          lowPowerMode: lowPowerMode
        )
      }
    }

    // 不按布局前坐标裁切视口：长词切短词时，第 5–9 个词块在 `scrollView` 重排前可能仍停留在旧的屏外坐标，
    // 按旧 `frame` 过滤会漏掉当帧刚滑入视口的后排候选。单页候选数至多 9 个，全部挂载轻量 GPU 动画即可，仅封顶级联延迟步数。
    var animatedIndex = 0
    var selectedChipDelay: CFTimeInterval?
    for offset in orderedOffsets {
      guard buttons.indices.contains(offset) else { continue }
      let button = buttons[offset]
      guard !button.isHidden else { continue }
      let targetLayer = Self.animationTargetLayer(for: button)
      button.titleLabel?.layer.removeAnimation(forKey: Self.animationKey)
      let delay = CFTimeInterval(min(animatedIndex, spec.maxStaggerStep)) * scaledStagger
      let previousFrame = previousFrames.indices.contains(offset) ? previousFrames[offset] : nil
      let currentFrame = currentFrames.indices.contains(offset) ? currentFrames[offset] : targetLayer.bounds
      let isChanged = changedSet.contains(offset)
      let group: CAAnimationGroup
      if isChanged || spec.usesMorph {
        group = Self.makeAnimationGroup(
          spec: spec,
          delay: delay,
          layer: targetLayer,
          previousFrame: previousFrame,
          currentFrame: currentFrame,
          verticalReferenceHeight: currentFrame.height > 1 ? currentFrame.height : nil,
          fadeIn: isChanged,
          cadenceScale: cadenceScale,
          lowPowerMode: lowPowerMode,
          baseTime: baseTime
        )
      } else if let previousFrame {
        // 非形变样式中词面未变但被相邻词宽挤压发生横向平移：做轻量水平弹簧平移，避免未变词瞬间瞬移。
        group = Self.makeHorizontalShiftAnimationGroup(
          dx: previousFrame.midX - currentFrame.midX,
          spec: spec,
          delay: delay,
          layer: targetLayer,
          cadenceScale: cadenceScale,
          lowPowerMode: lowPowerMode,
          baseTime: baseTime
        )
      } else {
        continue
      }
      targetLayer.add(group, forKey: Self.animationKey)
      if resolvedSelectedIndex == offset {
        selectedChipDelay = delay
      }
      animatedIndex += 1
    }

    let pillAnimated = animateSelectionPillIfNeeded(
      pill: selectionPill,
      scrollView: scrollView,
      spec: spec,
      previousSnapshot: resolvedPreviousPill,
      targetFrame: currentPillFrame,
      verticalReferenceHeight: selectedButtonHeight,
      selectedIndex: resolvedSelectedIndex,
      selectedWordChanged: resolvedSelectedIndex.map { changedSet.contains($0) } ?? false,
      selectionIndexChanged: selectionIndexChanged,
      selectedChipDelay: selectedChipDelay ?? 0,
      cadenceScale: cadenceScale,
      lowPowerMode: lowPowerMode,
      baseTime: baseTime
    )

    if animatedIndex > 0 || pillAnimated || !activeExitGhosts.isEmpty {
      lastAnimationTimestamp = now
    }
  }

  /// 对独立选中框施加与 Y 键盘对齐的动画（`.morph` 弹簧 `frame` 形变、其余样式含 `.fade` 与首选词同频同行程入场）。
  @discardableResult
  private func animateSelectionPillIfNeeded(
    pill: CandidateSelectionPillView?,
    scrollView: UIScrollView,
    spec: CandidateTransitionSpec,
    previousSnapshot: CandidateSelectionPillSnapshot?,
    targetFrame: CGRect?,
    verticalReferenceHeight: CGFloat?,
    selectedIndex: Int?,
    selectedWordChanged: Bool,
    selectionIndexChanged: Bool,
    selectedChipDelay: CFTimeInterval,
    cadenceScale: CGFloat,
    lowPowerMode: Bool,
    baseTime: CFTimeInterval
  ) -> Bool {
    guard let pill, let targetFrame, selectedIndex != nil else {
      activePillMorphTargetFrame = nil
      return false
    }

    let responseScale = CFTimeInterval(min(max(cadenceScale, Self.minimumCadenceScale), 1.0))
    let offsetDeltaX = previousSnapshot.map { scrollView.contentOffset.x - $0.scrollOffsetX } ?? 0
    let adjustedPreviousFrame = previousSnapshot?.frame.offsetBy(dx: offsetDeltaX, dy: 0)
    let frameChanged = adjustedPreviousFrame.map { !Self.rectsApproximatelyEqual($0, targetFrame) } ?? true

    switch spec.selectionPillBehavior {
    case .morphFrame:
      guard let adjustedPreviousFrame else {
        // 形变模式首次出现（无旧框）：用弹簧 opacity 0 -> 1 淡入，与 Y 键盘 `0x1004ce3a4..0x1004ce72c` 对齐。
        activePillMorphTargetFrame = nil
        settleDeferredPillFrameIfNeeded(pill: pill, targetFrame: targetFrame)
        pill.layer.removeAnimation(forKey: Self.animationKey)
        let fadeOnlyGroup = Self.makeOpacityOnlyAnimationGroup(
          spec: spec,
          delay: selectedChipDelay,
          layer: pill.layer,
          cadenceScale: cadenceScale,
          lowPowerMode: lowPowerMode,
          baseTime: baseTime
        )
        pill.layer.add(fadeOnlyGroup, forKey: Self.animationKey)
        return true
      }
      guard frameChanged else {
        settleDeferredPillFrameIfNeeded(pill: pill, targetFrame: targetFrame)
        return false
      }
      animateSelectionPillMorphFrame(
        pill: pill,
        from: adjustedPreviousFrame,
        to: targetFrame,
        spec: spec,
        responseScale: responseScale,
        lowPowerMode: lowPowerMode
      )
      return true

    case .syncWithSelectedWord:
      activePillMorphTargetFrame = nil
      settleDeferredPillFrameIfNeeded(pill: pill, targetFrame: targetFrame)
      if selectedWordChanged || previousSnapshot == nil {
        let group = Self.makeAnimationGroup(
          spec: spec,
          delay: selectedChipDelay,
          layer: pill.layer,
          previousFrame: adjustedPreviousFrame,
          currentFrame: targetFrame,
          verticalReferenceHeight: verticalReferenceHeight ?? targetFrame.height,
          fadeIn: true,
          cadenceScale: cadenceScale,
          lowPowerMode: lowPowerMode,
          baseTime: baseTime
        )
        pill.layer.add(group, forKey: Self.animationKey)
        return true
      }
      // 词面未变，仅选中下标切换（如九键常用符号连按切换）或晚到注释撑宽首词：平滑形变跟随而非重播整套入场。
      if (selectionIndexChanged || frameChanged), let adjustedPreviousFrame, frameChanged {
        animateSelectionPillMorphFrame(
          pill: pill,
          from: adjustedPreviousFrame,
          to: targetFrame,
          spec: spec,
          responseScale: responseScale,
          lowPowerMode: lowPowerMode
        )
        return true
      }
      return false
    }
  }

  /// 通过 `UIView.animate(usingSpringWithDamping:)` 将选中框 `frame` 从旧框平滑弹簧形变到新框（与 Y 键盘 `0x1004ce4a4..0x1004ce888` 对齐，连打保留在途弹簧速度）。
  private func animateSelectionPillMorphFrame(
    pill: CandidateSelectionPillView,
    from previousFrame: CGRect,
    to targetFrame: CGRect,
    spec: CandidateTransitionSpec,
    responseScale: CFTimeInterval,
    lowPowerMode: Bool
  ) {
    let continuingActiveMorph = Self.hasActiveMorphAnimation(pill) && !Self.rectsApproximatelyEqual(pill.frame, targetFrame)
    activePillMorphTargetFrame = targetFrame
    pill.layer.removeAnimation(forKey: Self.animationKey)
    if !continuingActiveMorph {
      UIView.performWithoutAnimation {
        pill.frame = previousFrame
        pill.layoutIfNeeded()
      }
    }
    let duration = Self.springSettlingDuration(spec: spec, responseScale: responseScale)
    var options: UIView.AnimationOptions = [.beginFromCurrentState, .allowUserInteraction]
    if lowPowerMode {
      options.insert(.preferredFramesPerSecond30)
    }
    UIView.animate(
      withDuration: duration,
      delay: 0,
      usingSpringWithDamping: spec.dampingFraction,
      initialSpringVelocity: spec.springInitialVelocity,
      options: options,
      animations: {
        pill.frame = targetFrame
        pill.layoutIfNeeded()
      },
      completion: { [weak self] finished in
        guard let self, finished,
              let currentTarget = self.activePillMorphTargetFrame,
              Self.rectsApproximatelyEqual(currentTarget, targetFrame) else { return }
        self.activePillMorphTargetFrame = nil
      }
    )
  }

  /// 生成旧选中框退场替身并按样式对应方向淡出（与 Y 键盘 `0x1004ca87c` + `0x1004d2708` 对齐）。
  @discardableResult
  private func spawnAndAnimateSelectionPillExitGhost(
    from snapshot: CandidateSelectionPillSnapshot,
    above anchorView: UIView?,
    in scrollView: UIScrollView,
    contentOffsetDeltaX: CGFloat,
    exit: CandidateTransitionExitSpec,
    cadenceScale: CGFloat,
    lowPowerMode: Bool
  ) -> UIView {
    let ghost = CandidateSelectionPillView.makeExitGhost(
      from: snapshot,
      contentOffsetDeltaX: contentOffsetDeltaX,
      traits: scrollView.traitCollection
    )
    if let anchorView, anchorView.superview === scrollView {
      scrollView.insertSubview(ghost, aboveSubview: anchorView)
    } else {
      scrollView.insertSubview(ghost, at: 0)
    }
    animateExitGhost(
      ghost,
      exit: exit,
      referenceWidth: ghost.bounds.width,
      referenceHeight: snapshot.referenceHeight,
      cadenceScale: cadenceScale,
      lowPowerMode: lowPowerMode
    )
    return ghost
  }

  /// 为发生变化或因列表缩短而消失的旧候选词生成轻量 `UILabel` 退场残影并播放退场动画（与 Y 键盘 `0x1004cab48..0x1004cb560` 对齐）。
  private func spawnAndAnimateWordExitGhosts(
    from snapshots: [CandidateWordSnapshot],
    previousWordCount: Int,
    currentWordCount: Int,
    changedSet: Set<Int>,
    above anchorView: UIView?,
    in scrollView: UIScrollView,
    spec: CandidateTransitionSpec,
    cadenceScale: CGFloat,
    lowPowerMode: Bool
  ) {
    var topAnchor = anchorView
    for snapshot in snapshots where snapshot.visibleInViewport && snapshot.index < previousWordCount {
      let isDroppedTrailing = snapshot.index >= currentWordCount
      guard isDroppedTrailing || changedSet.contains(snapshot.index) else { continue }
      let offsetDeltaX = scrollView.contentOffset.x - snapshot.scrollOffsetX
      let ghost = snapshot.makeExitGhost(contentOffsetDeltaX: offsetDeltaX)
      if let anchor = topAnchor, anchor.superview === scrollView {
        scrollView.insertSubview(ghost, aboveSubview: anchor)
      } else {
        scrollView.insertSubview(ghost, at: 0)
      }
      topAnchor = ghost
      let exitSpec = isDroppedTrailing ? CandidateTransitionExitSpec.droppedTrailing : spec.exit
      animateExitGhost(
        ghost,
        exit: exitSpec,
        referenceWidth: snapshot.referenceWidth,
        referenceHeight: snapshot.referenceHeight,
        cadenceScale: cadenceScale,
        lowPowerMode: lowPowerMode
      )
    }
  }

  /// 统一驱动单个退场替身视图（选中框或旧候选词 `UILabel`）的 `easeOut` 退场淡出与自动回收。
  private func animateExitGhost(
    _ ghost: UIView,
    exit: CandidateTransitionExitSpec,
    referenceWidth: CGFloat,
    referenceHeight: CGFloat,
    cadenceScale: CGFloat,
    lowPowerMode: Bool
  ) {
    activeExitGhosts.append(ghost)
    let duration = max(exit.duration * TimeInterval(cadenceScale), 0.05)
    let endTransform = Self.exitEndTransform(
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
        self?.activeExitGhosts.removeAll { $0 === ghost }
      }
    )
  }

  /// 构造仅含弹簧 `opacity: 0 -> 1` 的动画组（供 `.morph` 首次出现时的选中框淡入）。
  static func makeOpacityOnlyAnimationGroup(
    spec: CandidateTransitionSpec,
    delay: CFTimeInterval,
    layer: CALayer,
    cadenceScale: CGFloat = 1.0,
    lowPowerMode: Bool = false,
    baseTime: CFTimeInterval? = nil
  ) -> CAAnimationGroup {
    let responseScale = CFTimeInterval(min(max(cadenceScale, minimumCadenceScale), 1.0))
    let opacity = makeSpringAnimation(
      keyPath: "opacity",
      fromValue: spec.fromOpacity,
      toValue: Float(1.0),
      spec: spec,
      responseScale: responseScale,
      lowPowerMode: lowPowerMode
    )
    let group = CAAnimationGroup()
    group.animations = [opacity]
    group.duration = opacity.duration
    group.isRemovedOnCompletion = true
    if lowPowerMode {
      group.preferredFrameRateRange = CAFrameRateRange(minimum: 15, maximum: 30, preferred: 30)
    }
    applyTiming(to: group, delay: delay, layer: layer, baseTime: baseTime)
    return group
  }

  /// 构造仅含水平平移弹簧的动画组（供非形变样式中词面未变但被挤开位置的候选词平滑归位，不触发闪烁淡入）。
  private static func makeHorizontalShiftAnimationGroup(
    dx: CGFloat,
    spec: CandidateTransitionSpec,
    delay: CFTimeInterval,
    layer: CALayer,
    cadenceScale: CGFloat,
    lowPowerMode: Bool,
    baseTime: CFTimeInterval
  ) -> CAAnimationGroup {
    let responseScale = CFTimeInterval(min(max(cadenceScale, minimumCadenceScale), 1.0))
    let shift = makeSpringAnimation(
      keyPath: "transform.translation.x",
      fromValue: dx,
      toValue: CGFloat(0),
      spec: spec,
      responseScale: responseScale,
      lowPowerMode: lowPowerMode
    )
    let group = CAAnimationGroup()
    group.animations = [shift]
    group.duration = shift.duration
    group.isRemovedOnCompletion = true
    if lowPowerMode {
      group.preferredFrameRateRange = CAFrameRateRange(minimum: 15, maximum: 30, preferred: 30)
    }
    applyTiming(to: group, delay: delay, layer: layer, baseTime: baseTime)
    return group
  }

  /// 为指定图层构造表现层 `CAAnimationGroup`。
  static func makeAnimationGroup(
    spec: CandidateTransitionSpec,
    delay: CFTimeInterval,
    layer: CALayer,
    previousFrame: CGRect? = nil,
    currentFrame: CGRect? = nil,
    verticalReferenceHeight: CGFloat? = nil,
    fadeIn: Bool = true,
    cadenceScale: CGFloat = 1.0,
    lowPowerMode: Bool = false,
    baseTime: CFTimeInterval? = nil
  ) -> CAAnimationGroup {
    var animations: [CAAnimation] = []
    let responseScale = CFTimeInterval(min(max(cadenceScale, minimumCadenceScale), 1.0))

    let morphTransform: CATransform3D? = {
      guard spec.usesMorph, let previousFrame else { return nil }
      let resolvedCurrentFrame = currentFrame ?? layer.bounds
      return morphStartTransform(
        previousFrame: previousFrame,
        currentFrame: resolvedCurrentFrame,
        horizontalInset: spec.morphHorizontalInset,
        minScaleX: spec.morphMinScaleX
      )
    }()

    if fadeIn {
      let startOpacity = spec.entryFromOpacity(hasPreviousFrame: morphTransform != nil)
      animations.append(makeSpringAnimation(
        keyPath: "opacity",
        fromValue: startOpacity,
        toValue: Float(1.0),
        spec: spec,
        responseScale: responseScale,
        lowPowerMode: lowPowerMode
      ))
    }

    if spec.usesMorph {
      if let startTransform = morphTransform {
        animations.append(makeSpringAnimation(
          keyPath: "transform",
          fromValue: NSValue(caTransform3D: startTransform),
          toValue: NSValue(caTransform3D: CATransform3DIdentity),
          spec: spec,
          responseScale: responseScale,
          lowPowerMode: lowPowerMode
        ))
      }
    } else if spec.flipAngleX != 0 {
      let startTransform = flipStartTransform(
        angleX: spec.flipAngleX,
        perspectiveM34: spec.flipPerspectiveM34
      )
      animations.append(makeSpringAnimation(
        keyPath: "transform",
        fromValue: NSValue(caTransform3D: startTransform),
        toValue: NSValue(caTransform3D: CATransform3DIdentity),
        spec: spec,
        responseScale: responseScale,
        lowPowerMode: lowPowerMode
      ))
    } else {
      if spec.verticalHeightFactor != 0 {
        let height: CGFloat
        if let verticalReferenceHeight, verticalReferenceHeight > 1 {
          height = verticalReferenceHeight
        } else if let currentHeight = currentFrame?.height, currentHeight > 1 {
          height = currentHeight
        } else {
          height = layer.bounds.height
        }
        let translationY = spec.resolvedTranslationY(forHeight: height)
        animations.append(makeSpringAnimation(
          keyPath: "transform.translation.y",
          fromValue: translationY,
          toValue: CGFloat(0),
          spec: spec,
          responseScale: responseScale,
          lowPowerMode: lowPowerMode
        ))
      }
      if spec.translationX != 0 {
        animations.append(makeSpringAnimation(
          keyPath: "transform.translation.x",
          fromValue: spec.translationX,
          toValue: CGFloat(0),
          spec: spec,
          responseScale: responseScale,
          lowPowerMode: lowPowerMode
        ))
      }
      if spec.fromScale != 1 {
        animations.append(makeSpringAnimation(
          keyPath: "transform.scale",
          fromValue: spec.fromScale,
          toValue: CGFloat(1.0),
          spec: spec,
          responseScale: responseScale,
          lowPowerMode: lowPowerMode
        ))
      }
    }

    let group = CAAnimationGroup()
    group.animations = animations
    group.duration = animations.map(\.duration).max() ?? max(spec.response * responseScale, CandidateTransitionPhysics.minimumResponse)
    group.isRemovedOnCompletion = true
    if lowPowerMode {
      group.preferredFrameRateRange = CAFrameRateRange(minimum: 15, maximum: 30, preferred: 30)
    }
    applyTiming(to: group, delay: delay, layer: layer, baseTime: baseTime)
    return group
  }

  private static func applyTiming(
    to group: CAAnimationGroup,
    delay: CFTimeInterval,
    layer: CALayer,
    baseTime: CFTimeInterval?
  ) {
    if let baseTime {
      group.beginTime = layer.convertTime(baseTime + delay, from: nil)
      group.fillMode = .backwards
    } else if delay > 0 {
      group.beginTime = layer.convertTime(CACurrentMediaTime(), from: nil) + delay
      group.fillMode = .backwards
    }
  }

  private static func makeSpringAnimation(
    keyPath: String,
    fromValue: Any,
    toValue: Any,
    spec: CandidateTransitionSpec,
    responseScale: CFTimeInterval,
    lowPowerMode: Bool
  ) -> CASpringAnimation {
    let effectiveResponse = max(spec.response * responseScale, CandidateTransitionPhysics.minimumResponse)
    let omega = (2 * CGFloat.pi) / CGFloat(effectiveResponse)
    let spring = CASpringAnimation(keyPath: keyPath)
    spring.fromValue = fromValue
    spring.toValue = toValue
    spring.mass = 1.0
    spring.stiffness = omega * omega
    spring.damping = (4 * CGFloat.pi * spec.dampingFraction) / CGFloat(effectiveResponse)
    spring.initialVelocity = spec.springInitialVelocity
    spring.duration = min(
      max(spring.settlingDuration, effectiveResponse),
      CandidateTransitionPhysics.maximumSettlingDuration
    )
    spring.fillMode = .both
    if lowPowerMode {
      spring.preferredFrameRateRange = CAFrameRateRange(minimum: 15, maximum: 30, preferred: 30)
    }
    return spring
  }
}
