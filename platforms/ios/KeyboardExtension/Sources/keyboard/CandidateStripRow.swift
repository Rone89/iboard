import UIKit
import UIKit.UIGestureRecognizerSubclass

/// 候选栏垂直轻滑手势：未展开时向下轻滑展开候选面板，已展开时向上轻滑收起；
/// 锁定首个达到阈值的方向，避免横向浏览候选后手指上下偏移误触。
final class CandidateStripVerticalSwipeRecognizer: UIGestureRecognizer {
  enum Direction: Equatable {
    case down
    case up
  }

  static let activationDistance: CGFloat = 4
  var allowsDownward: () -> Bool = { true }
  var allowsUpward: () -> Bool = { false }
  /// 为 true 时，向下滑动进入交互式拖拽（`.began` -> `.changed` -> `.ended`），让候选面板 1:1 跟随手指渐显。
  var interactiveDownward = false
  private(set) var recognizedDirection: Direction?
  private(set) var isDirectionLockedOut = false
  private(set) var translationY: CGFloat = 0
  private(set) var velocityY: CGFloat = 0
  private var trackedTouch: UITouch?
  private var startLocation = CGPoint.zero
  private var lastLocation = CGPoint.zero
  private var lastTimestamp: TimeInterval = 0

  override init(target: Any?, action: Selector?) {
    super.init(target: target, action: action)
    name = "candidateStripVerticalSwipe"
    cancelsTouchesInView = true
    delaysTouchesBegan = false
    delaysTouchesEnded = true
  }

  override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
    guard trackedTouch == nil, touches.count == 1, let touch = touches.first else {
      reject()
      return
    }
    trackedTouch = touch
    startLocation = touch.location(in: view)
    lastLocation = startLocation
    lastTimestamp = event.timestamp
    translationY = 0
    velocityY = 0
    recognizedDirection = nil
    isDirectionLockedOut = false
  }

  override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
    guard let touch = trackedTouch, touches.contains(touch) else { return }
    if state == .began || state == .changed {
      updateInteractiveMotion(touch: touch, timestamp: event.timestamp)
      state = .changed
      return
    }
    guard state == .possible, !isDirectionLockedOut else { return }
    evaluate(touch: touch, timestamp: event.timestamp, ended: false)
  }

  override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
    if state == .began || state == .changed {
      if let touch = trackedTouch, touches.contains(touch) {
        updateInteractiveMotion(touch: touch, timestamp: event.timestamp)
      }
      state = .ended
      return
    }
    guard state == .possible else { return }
    if !isDirectionLockedOut, let touch = trackedTouch, touches.contains(touch) {
      evaluate(touch: touch, timestamp: event.timestamp, ended: true)
    } else {
      reject()
    }
  }

  override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
    if state == .began || state == .changed {
      state = .cancelled
      return
    }
    if state == .possible { reject() }
  }

  override func reset() {
    super.reset()
    trackedTouch = nil
    recognizedDirection = nil
    isDirectionLockedOut = false
    translationY = 0
    velocityY = 0
  }

  private func reject() {
    isDirectionLockedOut = true
    state = .failed
  }

  private func updateInteractiveMotion(touch: UITouch, timestamp: TimeInterval) {
    let location = touch.location(in: view)
    translationY = max(0, location.y - startLocation.y)
    let dt = timestamp - lastTimestamp
    if dt > 0.001 {
      velocityY = (location.y - lastLocation.y) / dt
    }
    lastLocation = location
    lastTimestamp = timestamp
  }

  private func evaluate(touch: UITouch, timestamp: TimeInterval, ended: Bool) {
    let location = touch.location(in: view)
    let dx = abs(location.x - startLocation.x)
    let dy = location.y - startLocation.y
    guard max(dx, abs(dy)) >= Self.activationDistance else {
      if ended { reject() }
      return
    }
    if dy > dx, allowsDownward() {
      recognizedDirection = .down
      if interactiveDownward && !ended {
        updateInteractiveMotion(touch: touch, timestamp: timestamp)
        state = .began
      } else {
        state = .recognized
      }
    } else if -dy > dx, allowsUpward() {
      recognizedDirection = .up
      state = .recognized
    } else {
      reject()
    }
  }
}

/// 候选按钮的内容宽度独立求解，横向栈只排列不带文字的容器；相邻候选隔断作为轻量覆盖层独立托管，不改变 `arrangedSubviews` 索引。
@MainActor
final class CandidateStripRow {
  let stack = UIStackView()
  private(set) var buttons: [KeyboardKeyButton] = []
  private var trailingConstraints: [NSLayoutConstraint] = []
  private(set) var dividerViews: [UIView] = []

  /// 画布的装饰留白让位于实际文字行高，避免手算字体回退和多行排版。
  var naturalContentHeight: CGFloat {
    buttons.lazy.filter { !$0.isHidden }.map { $0.intrinsicContentSize.height }.max() ?? 0
  }

  func add(_ button: KeyboardKeyButton) {
    let container = UIView()
    container.translatesAutoresizingMaskIntoConstraints = false
    button.translatesAutoresizingMaskIntoConstraints = false
    container.addSubview(button)
    let trailing = button.trailingAnchor.constraint(equalTo: container.trailingAnchor)
    NSLayoutConstraint.activate([
      button.leadingAnchor.constraint(equalTo: container.leadingAnchor),
      button.topAnchor.constraint(equalTo: container.topAnchor),
      button.bottomAnchor.constraint(equalTo: container.bottomAnchor),
      trailing,
    ])
    buttons.append(button)
    trailingConstraints.append(trailing)
    stack.addArrangedSubview(container)
  }

  /// 原生九键展开时只隐藏按钮，让容器保留宽度，避免横滑后左侧的词块消失导致整行左移。
  @discardableResult
  func setHidden(_ hidden: Bool, at index: Int, preservingSpace: Bool = false) -> Bool {
    let container = stack.arrangedSubviews[index]
    let collapse = hidden && !preservingSpace
    guard container.isHidden != collapse || buttons[index].isHidden != hidden else { return false }
    // 栈会把隐藏的容器设为零宽，先断开右边界，避免压缩按钮自身。
    trailingConstraints[index].isActive = !collapse
    buttons[index].isHidden = hidden
    container.isHidden = collapse
    return true
  }

  /// 按当前「候选词隔断」设置同步相邻可见候选词之间的竖线或圆点，并自动避让紧邻首选胶囊/描边外框的位置。
  func syncDividers(
    in scrollView: UIScrollView,
    style: CandidateDividerStyle,
    selectedIndex: Int?,
    pillFrame: CGRect?,
    hidesAdjacentToSelection: Bool,
    color: UIColor,
    opticalOffset: CGFloat
  ) {
    guard style != .none, !scrollView.isHidden else {
      for divider in dividerViews where !divider.isHidden {
        divider.isHidden = true
      }
      return
    }
    var visible: [(index: Int, frame: CGRect)] = []
    visible.reserveCapacity(buttons.count)
    for (index, button) in buttons.enumerated() where !button.isHidden {
      let frame = button.convert(button.bounds, to: scrollView)
      if frame.width > 1, frame.height > 1 {
        visible.append((index, frame))
      }
    }
    let pairCount = max(0, visible.count - 1)
    while dividerViews.count < pairCount {
      let view = UIView()
      view.isUserInteractionEnabled = false
      view.accessibilityElementsHidden = true
      view.accessibilityIdentifier = "candidateDivider-\(dividerViews.count)"
      view.isHidden = true
      scrollView.insertSubview(view, belowSubview: stack)
      dividerViews.append(view)
    }

    let scale = scrollView.traitCollection.displayScale > 0
      ? scrollView.traitCollection.displayScale
      : max(UIScreen.main.scale, 2.0)
    let lineWidth = 1.0 / scale
    let dividerColor = color.withAlphaComponent(style == .dot ? 0.34 : 0.22)

    for pairIndex in 0..<dividerViews.count {
      let view = dividerViews[pairIndex]
      guard pairIndex < pairCount else {
        if !view.isHidden { view.isHidden = true }
        continue
      }
      let left = visible[pairIndex]
      let right = visible[pairIndex + 1]
      let midX = (left.frame.maxX + right.frame.minX) * 0.5
      let adjacentSelected = hidesAdjacentToSelection && (
        selectedIndex == left.index
          || selectedIndex == right.index
          || (pillFrame.map { midX >= $0.minX - 1.5 && midX <= $0.maxX + 1.5 } ?? false)
      )
      if adjacentSelected {
        if !view.isHidden { view.isHidden = true }
        continue
      }
      let centerY = (left.frame.midY + right.frame.midY) * 0.5 + opticalOffset
      let size: CGSize
      let cornerRadius: CGFloat
      switch style {
      case .none:
        size = .zero
        cornerRadius = 0
      case .line:
        let height = min(max(min(left.frame.height, right.frame.height) * 0.42, 10.0), 16.0)
        size = CGSize(width: lineWidth, height: height)
        cornerRadius = lineWidth * 0.5
      case .dot:
        size = CGSize(width: 3.0, height: 3.0)
        cornerRadius = 1.5
      }
      view.frame = CGRect(
        x: midX - size.width * 0.5,
        y: centerY - size.height * 0.5,
        width: size.width,
        height: size.height
      )
      view.backgroundColor = dividerColor
      view.layer.cornerRadius = cornerRadius
      if view.isHidden { view.isHidden = false }
    }
  }
}
