import UIKit
import XCTest

/// 落在键距、行距里的触摸归到最近的键，而不是被 stack view 接住丢掉；候选栏不受影响。
@MainActor
final class KeyGapRoutingTests: XCTestCase {
  private var savedLayout: [String: Any] = [:]
  private var savedTwentySixStyle: Any?
  private var savedNineKeyStyle: Any?
  private var savedMirroredStyle = TouchKeyLayoutStyle.mirrored
  private let layoutKeys = [KeyboardLayoutPreference.keySpacingKey, KeyboardLayoutPreference.rowSpacingKey]

  override func setUp() {
    super.setUp()
    enableAllInputSchemes()
    // 别的用例改过的键距会留在 App Group 里；这里按默认间距量空隙，并固定 26 键与九键为标准样式测试通用缝隙路由（Lokey / 原生九键专属路由由各自测试覆盖）。
    savedLayout = [:]
    for key in layoutKeys {
      savedLayout[key] = KeyboardLayoutPreference.defaults.object(forKey: key)
      KeyboardLayoutPreference.defaults.removeObject(forKey: key)
    }
    savedMirroredStyle = TouchKeyLayoutStyle.mirrored
    let doc = MetasequoiaInputSessionBridge.loadSharedPreferences()
    savedTwentySixStyle = doc?[TouchKeyLayoutStyle.twentySixKeyDocumentKey]
    savedNineKeyStyle = doc?[TouchKeyLayoutStyle.nineKeyDocumentKey]
    _ = MetasequoiaInputSessionBridge.updateSharedPreferences { doc in
      doc[TouchKeyLayoutStyle.twentySixKeyDocumentKey] = TouchTwentySixKeyStyle.standard.rawValue
      doc[TouchKeyLayoutStyle.nineKeyDocumentKey] = TouchNineKeyStyle.standard.rawValue
    }
    var style = TouchKeyLayoutStyle.mirrored
    style.twentySixKey = .standard
    style.nineKey = .standard
    TouchKeyLayoutStyle.mirrored = style
  }

  override func tearDown() {
    for key in layoutKeys {
      if let value = savedLayout[key] { KeyboardLayoutPreference.defaults.set(value, forKey: key) }
      else { KeyboardLayoutPreference.defaults.removeObject(forKey: key) }
    }
    _ = MetasequoiaInputSessionBridge.updateSharedPreferences { doc in
      doc[TouchKeyLayoutStyle.twentySixKeyDocumentKey] = savedTwentySixStyle
      doc[TouchKeyLayoutStyle.nineKeyDocumentKey] = savedNineKeyStyle
    }
    TouchKeyLayoutStyle.mirrored = savedMirroredStyle
    super.tearDown()
  }

  // MARK: - 纯几何

  func testNearestPicksTheCloserKeyOnEachSideOfAGap() {
    let left = CGRect(x: 0, y: 0, width: 30, height: 40)
    let right = CGRect(x: 36, y: 0, width: 30, height: 40)
    let reach = KeyGapRouting.reach(spacing: 6, axis: .horizontal, margins: nil)
    XCTAssertEqual(reach, 4)
    XCTAssertEqual(KeyGapRouting.nearest(to: CGPoint(x: 31, y: 20), in: [left, right], reach: reach), 0)
    XCTAssertEqual(KeyGapRouting.nearest(to: CGPoint(x: 35, y: 20), in: [left, right], reach: reach), 1)
    // 正中间一样近，取靠前的那个，结果是确定的。
    XCTAssertEqual(KeyGapRouting.nearest(to: CGPoint(x: 33, y: 20), in: [left, right], reach: reach), 0)
  }

  func testNearestLeavesPointsBeyondReachAlone() {
    let key = CGRect(x: 0, y: 0, width: 30, height: 40)
    XCTAssertNil(KeyGapRouting.nearest(to: CGPoint(x: 35, y: 20), in: [key], reach: 4))
    XCTAssertEqual(KeyGapRouting.nearest(to: CGPoint(x: 34, y: 20), in: [key], reach: 4), 0)
    // 斜角按真实距离算：(3, 3) 离角点约 4.24，超出 4。
    XCTAssertNil(KeyGapRouting.nearest(to: CGPoint(x: 33, y: 43), in: [key], reach: 4))
    XCTAssertNil(KeyGapRouting.nearest(to: .zero, in: [.null, .zero], reach: 10), "空矩形不参与")
  }

  func testReachCoversHalfTheSpacingAndTheWholeMargin() {
    XCTAssertEqual(KeyGapRouting.reach(spacing: 7, axis: .vertical, margins: nil), 4.5)
    // 居中字母行两侧 19pt 的空白整段归最外侧的键。
    let margins = UIEdgeInsets(top: 0, left: 19, bottom: 0, right: 19)
    XCTAssertEqual(KeyGapRouting.reach(spacing: 6, axis: .horizontal, margins: margins), 20)
    XCTAssertEqual(KeyGapRouting.reach(spacing: 6, axis: .vertical, margins: margins), 4)
  }

  func testReturnYieldsItsLeadingEdgeOnlyToAnAdjacentKey() {
    let language = CGRect(x: 0, y: 0, width: 34, height: 44)
    let enter = CGRect(x: 40, y: 0, width: 64, height: 44)
    let yield = KeyGapRouting.returnYield
    XCTAssertGreaterThan(yield, 0)
    XCTAssertLessThan(yield, enter.width / 4, "回车只让出几 pt，不是自己的一大块")
    func yields(_ x: CGFloat, receiver: CGRect = language, y: CGFloat = 20) -> Bool {
      KeyGapRouting.yieldsToLeft(CGPoint(x: x, y: y), yielding: enter, receiver: receiver, spacing: 6, yield: yield)
    }
    XCTAssertTrue(yields(enter.minX))
    XCTAssertTrue(yields(enter.minX + yield - 0.5))
    XCTAssertFalse(yields(enter.minX + yield), "让出的那一段之外仍是回车")
    XCTAssertTrue(yields(enter.minX - 1), "两键之间的键距整段归中/英，靠回车的那一半也是")
    XCTAssertTrue(yields(language.maxX))
    XCTAssertFalse(yields(language.maxX - 1), "中/英自己的键帽不归这里管")
    XCTAssertFalse(yields(enter.minX + 1, y: enter.maxY + 1))
    // 左边隔了不止一个键距，或不在同一行，就不是紧挨着的键。
    XCTAssertFalse(yields(enter.minX + 1, receiver: CGRect(x: 0, y: 0, width: 20, height: 44)))
    XCTAssertFalse(yields(enter.minX + 1, receiver: CGRect(x: 0, y: 50, width: 34, height: 44)))
    XCTAssertFalse(
      KeyGapRouting.yieldsToLeft(CGPoint(x: 41, y: 20), yielding: enter, receiver: language, spacing: 6, yield: 0))
  }

  // MARK: - 真实键盘

  private func controller(_ scheme: ChineseInputScheme) -> KeyboardViewController {
    InputSchemePreference.scheme = scheme
    let controller = KeyboardViewController()
    controller.loadViewIfNeeded()
    controller.view.frame = CGRect(x: 0, y: 0, width: 390, height: KeyboardViewController.defaultKeyboardHeight)
    controller.viewWillAppear(false)
    controller.view.layoutIfNeeded()
    return controller
  }

  private func descendants(_ view: UIView) -> [UIView] {
    [view] + view.subviews.flatMap { descendants($0) }
  }

  private func key(_ label: String, in controller: KeyboardViewController) throws -> UIButton {
    try XCTUnwrap(
      descendants(controller.view).first { ($0.accessibilityLabel == label || $0.accessibilityIdentifier == label) && !$0.isHidden }
        as? UIButton,
      "no key \(label)")
  }

  private func frame(_ view: UIView, in controller: KeyboardViewController) -> CGRect {
    view.convert(view.bounds, to: controller.view)
  }

  private func hit(_ point: CGPoint, in controller: KeyboardViewController) -> UIView? {
    controller.view.hitTest(point, with: nil)
  }

  func testLetterGapsGoToTheNearestKey() throws {
    let previous = InputSchemePreference.scheme
    defer { InputSchemePreference.scheme = previous }
    let controller = self.controller(.quanpin)
    let q = try key("字母 Q", in: controller), w = try key("字母 W", in: controller)
    let a = try key("字母 A", in: controller), s = try key("字母 S", in: controller)
    let qFrame = frame(q, in: controller), wFrame = frame(w, in: controller), sFrame = frame(s, in: controller)
    XCTAssertGreaterThan(wFrame.minX - qFrame.maxX, 2, "Q 与 W 之间要有空隙才测得到")
    XCTAssertGreaterThan(sFrame.minY - wFrame.maxY, 2, "两行之间要有空隙才测得到")

    // 改动前这些点命中的是行或根 stack view 本身，触摸被丢掉。
    let between = (qFrame.maxX + wFrame.minX) / 2
    XCTAssertTrue(hit(CGPoint(x: between - 1, y: qFrame.midY), in: controller) === q)
    XCTAssertTrue(hit(CGPoint(x: between + 1, y: qFrame.midY), in: controller) === w)
    let rowGap = (wFrame.maxY + sFrame.minY) / 2
    XCTAssertTrue(hit(CGPoint(x: wFrame.midX, y: rowGap - 1), in: controller) === w)
    XCTAssertTrue(hit(CGPoint(x: sFrame.midX, y: rowGap + 1), in: controller) === s)
    // 键内照旧由 UIKit 自己命中。
    XCTAssertTrue(hit(CGPoint(x: qFrame.midX, y: qFrame.midY), in: controller) === q)

    // 第二行两侧的边距归 A：居中字母行默认留出的半个键宽不再是死区。
    let aFrame = frame(a, in: controller)
    if aFrame.minX > 8 {
      XCTAssertTrue(hit(CGPoint(x: aFrame.minX - 3, y: aFrame.midY), in: controller) === a)
    }
  }

  func testAPressedKeyKeepsItsLayoutArea() throws {
    let previous = InputSchemePreference.scheme
    defer { InputSchemePreference.scheme = previous }
    let controller = self.controller(.quanpin)
    let w = try key("字母 W", in: controller)
    let wFrame = frame(w, in: controller)
    // 按下动画把键缩到 0.94，UIKit 的默认命中随之缩小；边缘这一圈仍要算这个键的。
    w.transform = CGAffineTransform(scaleX: 0.94, y: 0.94)
    defer { w.transform = .identity }
    XCTAssertTrue(hit(CGPoint(x: wFrame.minX + 0.5, y: wFrame.midY), in: controller) === w)
    XCTAssertTrue(hit(CGPoint(x: wFrame.maxX - 0.5, y: wFrame.midY), in: controller) === w)
  }

  /// 手机和九键的底行里中/英紧挨回车：回车键帽左边 `returnYield` 以内的触摸交给中/英，再往右才是回车。
  func testTheReturnKeyYieldsItsLeadingEdgeToTheLanguageKey() throws {
    let previous = InputSchemePreference.scheme
    defer { InputSchemePreference.scheme = previous }
    for scheme in [ChineseInputScheme.quanpin, .nineKey] {
      let controller = self.controller(scheme)
      let language = try key("bottomLanguageKey", in: controller), enter = try key("returnKey", in: controller)
      let languageFrame = frame(language, in: controller), enterFrame = frame(enter, in: controller)
      XCTAssertGreaterThan(enterFrame.minX, languageFrame.maxX, "\(scheme): 中/英在回车左边")
      XCTAssertLessThanOrEqual(enterFrame.minX - languageFrame.maxX, 7, "\(scheme): 两键之间只隔一个键距")
      let y = enterFrame.midY
      XCTAssertTrue(hit(CGPoint(x: (languageFrame.maxX + enterFrame.minX) / 2 + 1, y: y), in: controller) === language,
        "\(scheme): 键距里靠回车的那一半也归中/英")
      XCTAssertTrue(hit(CGPoint(x: enterFrame.minX + 1, y: y), in: controller) === language, "\(scheme)")
      XCTAssertTrue(
        hit(CGPoint(x: enterFrame.minX + KeyGapRouting.returnYield - 1, y: y), in: controller) === language,
        "\(scheme)")
      XCTAssertTrue(
        hit(CGPoint(x: enterFrame.minX + KeyGapRouting.returnYield + 1, y: y), in: controller) === enter,
        "\(scheme)")
      XCTAssertTrue(hit(CGPoint(x: enterFrame.midX, y: y), in: controller) === enter, "\(scheme)")
      XCTAssertTrue(hit(CGPoint(x: languageFrame.midX, y: y), in: controller) === language, "\(scheme)")
    }
  }

  /// 长按 123 打开符号面板的手势只在字母层开始；符号层里这个键是 ABC，长按仍当作点按。
  func testHoldingTheLayoutToggleOpensSymbolsOnlyFromTheLetters() throws {
    let previous = InputSchemePreference.scheme
    defer { InputSchemePreference.scheme = previous }
    let controller = self.controller(.quanpin)
    let toggle = try key("layoutToggleButton", in: controller)
    let hold = try XCTUnwrap(toggle.gestureRecognizers?.first { $0.name == "layoutToggleSymbolsHold" })
    XCTAssertTrue((hold as? UILongPressGestureRecognizer)?.cancelsTouchesInView ?? false, "长按会取消这次点按，不会再切层")
    XCTAssertTrue(controller.gestureRecognizerShouldBegin(hold))
    toggle.sendActions(for: .primaryActionTriggered)
    controller.view.layoutIfNeeded()
    XCTAssertFalse(controller.gestureRecognizerShouldBegin(hold))
  }

  func testNineKeyGapsGoToTheNearestKey() throws {
    let previous = InputSchemePreference.scheme
    defer { InputSchemePreference.scheme = previous }
    let controller = self.controller(.nineKey)
    let two = try key("nineKey2", in: controller), three = try key("nineKey3", in: controller)
    let five = try key("nineKey5", in: controller), delete = try key("nineKeyDelete", in: controller)
    let twoFrame = frame(two, in: controller), threeFrame = frame(three, in: controller)
    let fiveFrame = frame(five, in: controller), deleteFrame = frame(delete, in: controller)

    let between = (twoFrame.maxX + threeFrame.minX) / 2
    XCTAssertTrue(hit(CGPoint(x: between - 1, y: twoFrame.midY), in: controller) === two)
    XCTAssertTrue(hit(CGPoint(x: between + 1, y: twoFrame.midY), in: controller) === three)
    let rowGap = (twoFrame.maxY + fiveFrame.minY) / 2
    XCTAssertTrue(hit(CGPoint(x: fiveFrame.midX, y: rowGap + 1), in: controller) === five)
    // 网格与右侧删除列之间的空隙同样归最近的键。
    let columnGap = (threeFrame.maxX + deleteFrame.minX) / 2
    XCTAssertTrue(hit(CGPoint(x: columnGap + 1, y: deleteFrame.midY), in: controller) === delete)
  }

  func testCandidateStripIsNotACatchment() throws {
    let previous = InputSchemePreference.scheme
    defer { InputSchemePreference.scheme = previous }
    let controller = self.controller(.quanpin)
    let strip = try XCTUnwrap(descendants(controller.view).first { $0.accessibilityIdentifier == "candidateStrip" })
    let stripFrame = frame(strip, in: controller)
    let q = try key("字母 Q", in: controller)
    let qFrame = frame(q, in: controller)
    // 候选栏里面的点仍然命中候选栏自己的视图。
    let inside = try XCTUnwrap(hit(CGPoint(x: stripFrame.midX, y: stripFrame.midY), in: controller))
    XCTAssertTrue(inside.isDescendant(of: strip))
    // 紧贴候选栏下沿的点离第一行比离候选栏远，不交给第一行的键。
    let justBelowStrip = hit(CGPoint(x: qFrame.midX, y: stripFrame.maxY + 0.5), in: controller)
    XCTAssertFalse(justBelowStrip === q)
  }

  /// 横屏分离式键盘的中缝是死区：点在中缝里什么键也不按，只有紧贴两侧键的半个键距照旧归那个键；行距里正对中缝的地方也一样。
  func testTheSplitKeyboardGapSwallowsTouches() throws {
    let previous = InputSchemePreference.scheme
    let stored = KeyboardLayoutPreference.defaults.object(forKey: KeyboardLayoutPreference.tabletSplitKey)
    defer {
      InputSchemePreference.scheme = previous
      KeyboardLayoutPreference.defaults.set(stored, forKey: KeyboardLayoutPreference.tabletSplitKey)
    }
    InputSchemePreference.scheme = .quanpin
    KeyboardLayoutPreference.tabletSplit = true
    let controller = KeyboardViewController()
    controller.traitOverrides.userInterfaceIdiom = .pad
    controller.traitOverrides.horizontalSizeClass = .regular
    // 没有窗口场景时横屏按 compact 的竖直 size class 判断。
    controller.traitOverrides.verticalSizeClass = .compact
    controller.loadViewIfNeeded()
    controller.view.frame = CGRect(
      x: 0, y: 0, width: 1194,
      height: KeyboardViewController.keyboardHeight(.tablet, landscape: true, numberRow: true))
    controller.viewWillAppear(false)
    controller.view.layoutIfNeeded()

    let t = try key("字母 T", in: controller), y = try key("字母 Y", in: controller), h = try key("字母 H", in: controller)
    let tFrame = frame(t, in: controller), yFrame = frame(y, in: controller), hFrame = frame(h, in: controller)
    XCTAssertGreaterThan(yFrame.minX - tFrame.maxX, 200, "the gap is a quarter of the keyboard")
    let middle = (tFrame.maxX + yFrame.minX) / 2
    let gapHit = try XCTUnwrap(hit(CGPoint(x: middle, y: tFrame.midY), in: controller))
    XCTAssertFalse(gapHit is UIControl, "a tap in the gap presses nothing")
    XCTAssertEqual(gapHit.accessibilityIdentifier, "splitKeyboardGap")
    // 中缝两侧的键距：离键半个键距以内仍归那个键，再往里就是死区。
    let spacing = CGFloat(KeyboardLayoutPreference.keySpacing)
    XCTAssertTrue(hit(CGPoint(x: tFrame.maxX + 1, y: tFrame.midY), in: controller) === t)
    XCTAssertTrue(hit(CGPoint(x: yFrame.minX - 1, y: yFrame.midY), in: controller) === y)
    XCTAssertFalse(hit(CGPoint(x: tFrame.maxX + spacing - 0.5, y: tFrame.midY), in: controller) is UIControl)
    XCTAssertFalse(hit(CGPoint(x: tFrame.maxX + spacing + 2, y: tFrame.midY), in: controller) is UIControl)
    // 两排之间正对中缝的行距不交给任何键。
    let rowGap = (tFrame.maxY + hFrame.minY) / 2
    XCTAssertFalse(hit(CGPoint(x: middle, y: rowGap), in: controller) is UIControl)

    // 底部那一排两个空格之间也是死区，两个空格各自照常按下。
    let space = try key("spaceKey", in: controller), splitSpace = try key("splitSpaceKey", in: controller)
    let spaceFrame = frame(space, in: controller), splitSpaceFrame = frame(splitSpace, in: controller)
    XCTAssertFalse(hit(CGPoint(x: (spaceFrame.maxX + splitSpaceFrame.minX) / 2, y: spaceFrame.midY), in: controller) is UIControl)
    XCTAssertTrue(hit(CGPoint(x: spaceFrame.midX, y: spaceFrame.midY), in: controller) === space)
    XCTAssertTrue(hit(CGPoint(x: splitSpaceFrame.midX, y: splitSpaceFrame.midY), in: controller) === splitSpace)
  }

  func testNineKeyHoldWaitsHalfASecond() throws {
    let previous = InputSchemePreference.scheme
    defer { InputSchemePreference.scheme = previous }
    let controller = self.controller(.nineKey)
    for digit in 2...9 {
      let button = try key("nineKey\(digit)", in: controller)
      let hold = try XCTUnwrap(button.gestureRecognizers?.compactMap { $0 as? UILongPressGestureRecognizer }.first)
      XCTAssertEqual(hold.minimumPressDuration, KeyboardViewController.nineKeyHoldDuration)
    }
    XCTAssertEqual(KeyboardViewController.nineKeyHoldDuration, 0.5)
  }

  /// 手机 26 键第三排按 iOS 27 原生布局在 `⇧↔Z` 和 `M↔⌫` 拉开约 15–20pt 间距后，整段空隙仍可无缝路由给左右两侧相邻键，不能产生死区。
  @MainActor
  func testPhoneThirdRowEdgeGapsRouteToAdjacentKeysWithNoDeadZone() throws {
    let previous = InputSchemePreference.scheme
    defer { InputSchemePreference.scheme = previous }
    InputSchemePreference.scheme = .quanpin
    let spacing = CGFloat(KeyboardLayoutPreference.keySpacing)
    for width: CGFloat in [390, 440] {
      let controller = KeyboardViewController()
      controller.loadViewIfNeeded()
      controller.view.frame = CGRect(x: 0, y: 0, width: width, height: KeyboardViewController.keyboardHeight(letterKeys: true))
      controller.viewWillAppear(false)
      controller.view.layoutIfNeeded()
      let shift = try key("shiftButton", in: controller)
      let zKey = try key("字母 Z", in: controller)
      let mKey = try key("字母 M", in: controller)
      let delete = try key("letterDeleteKey", in: controller)
      let shiftFrame = frame(shift, in: controller)
      let zFrame = frame(zKey, in: controller)
      let mFrame = frame(mKey, in: controller)
      let deleteFrame = frame(delete, in: controller)
      XCTAssertGreaterThan(zFrame.minX - shiftFrame.maxX, spacing + 2, "width \(width) 应存在扩宽的 ⇧↔Z 间距")
      // 跨过 `⇧↔Z` 整条水平间隙（从靠 `⇧` 一侧到正中再到靠 `Z` 一侧）每一点都应命中其中一侧，无死区。
      let leftMid = (shiftFrame.maxX + zFrame.minX) / 2
      XCTAssertTrue(hit(CGPoint(x: shiftFrame.maxX + 1, y: zFrame.midY), in: controller) === shift)
      XCTAssertTrue(hit(CGPoint(x: leftMid - 0.5, y: zFrame.midY), in: controller) === shift)
      XCTAssertTrue(hit(CGPoint(x: leftMid + 0.5, y: zFrame.midY), in: controller) === zKey)
      XCTAssertTrue(hit(CGPoint(x: zFrame.minX - 1, y: zFrame.midY), in: controller) === zKey)
      // 跨过 `M↔⌫` 整条水平间隙同样无死区。
      let rightMid = (mFrame.maxX + deleteFrame.minX) / 2
      XCTAssertTrue(hit(CGPoint(x: mFrame.maxX + 1, y: mFrame.midY), in: controller) === mKey)
      XCTAssertTrue(hit(CGPoint(x: rightMid - 0.5, y: mFrame.midY), in: controller) === mKey)
      XCTAssertTrue(hit(CGPoint(x: rightMid + 0.5, y: mFrame.midY), in: controller) === delete)
      XCTAssertTrue(hit(CGPoint(x: deleteFrame.minX - 1, y: mFrame.midY), in: controller) === delete)
    }
  }

  func testOuterEdgeReachExtendsOnlyOuterHorizontalAndBottomMargins() {
    let frames = [
      CGRect(x: 6, y: 10, width: 32, height: 42),
      CGRect(x: 180, y: 10, width: 32, height: 42),
      CGRect(x: 352, y: 10, width: 32, height: 42),
    ]
    XCTAssertEqual(KeyGapRouting.outerEdgeReach(at: CGPoint(x: 1, y: 30), in: frames, baseReach: 3), 12)
    XCTAssertEqual(KeyGapRouting.outerEdgeReach(at: CGPoint(x: 389, y: 30), in: frames, baseReach: 3), 12)
    XCTAssertEqual(KeyGapRouting.outerEdgeReach(at: CGPoint(x: 196, y: 55), in: frames, baseReach: 3), 12)
    // 内部中缝与键盘顶缘之上（候选栏衔接带）不外扩。
    XCTAssertEqual(KeyGapRouting.outerEdgeReach(at: CGPoint(x: 100, y: 30), in: frames, baseReach: 3), 3)
    XCTAssertEqual(KeyGapRouting.outerEdgeReach(at: CGPoint(x: 196, y: 4), in: frames, baseReach: 3), 3)
  }

  func testOuterMarginsStillRouteWhenRowSpacingDropsBelowSixPoints() throws {
    let previous = InputSchemePreference.scheme
    defer { InputSchemePreference.scheme = previous }
    InputSchemePreference.scheme = .quanpin
    KeyboardLayoutPreference.rowSpacing = 4

    let controller = KeyboardViewController()
    controller.loadViewIfNeeded()
    controller.view.frame = CGRect(x: 0, y: 0, width: 390, height: KeyboardViewController.keyboardHeight(letterKeys: true))
    controller.viewWillAppear(false)
    controller.view.layoutIfNeeded()

    let qKey = try key("字母 Q", in: controller)
    let pKey = try key("字母 P", in: controller)
    let returnKey = try key("returnKey", in: controller)
    let qFrame = frame(qKey, in: controller)
    let pFrame = frame(pKey, in: controller)
    let returnFrame = frame(returnKey, in: controller)

    XCTAssertTrue(hit(CGPoint(x: 1, y: qFrame.midY), in: controller) === qKey)
    XCTAssertTrue(hit(CGPoint(x: 389, y: pFrame.midY), in: controller) === pKey)
    XCTAssertTrue(hit(CGPoint(x: returnFrame.midX, y: returnFrame.maxY + 2), in: controller) === returnKey)
    let strip = try XCTUnwrap(descendants(controller.view).first { $0.accessibilityIdentifier == "candidateStrip" })
    XCTAssertFalse(hit(CGPoint(x: 1, y: frame(strip, in: controller).midY), in: controller) === qKey)
  }

  // MARK: - Shift 组合/滑选与 123 滑选符号

  func testShiftChordAndSymbolSlideStateMachines() {
    // 1. 双指按住 Shift 连续输入大写，松手回落小写且吞掉按钮常规点击。
    var chord = ShiftChordSession()
    XCTAssertEqual(chord.beginHold(initialCase: .lowercase, origin: CGPoint(x: 20, y: 200)), .shifted)
    XCTAssertTrue(chord.noteTypedWhileHeld())
    XCTAssertEqual(chord.finishHold(hasSlideTarget: false, cancelled: false), .revertToLowercase)

    // 2. 轻点 Shift 未输入也未滑出：交回普通点按/双击锁定流程。
    XCTAssertEqual(chord.beginHold(initialCase: .lowercase, origin: CGPoint(x: 20, y: 200)), .shifted)
    XCTAssertEqual(chord.finishHold(hasSlideTarget: false, cancelled: false), .normalTap(restore: .lowercase))

    // 3. 单指从 Shift 拖到字母键松手：提交该大写字母并回落小写。
    XCTAssertEqual(chord.beginHold(initialCase: .lowercase, origin: CGPoint(x: 20, y: 200)), .shifted)
    XCTAssertFalse(chord.updateSlide(to: CGPoint(x: 28, y: 200), overTargetKey: false))
    XCTAssertTrue(chord.updateSlide(to: CGPoint(x: 50, y: 180), overTargetKey: true))
    XCTAssertEqual(chord.finishHold(hasSlideTarget: true, cancelled: false), .commitSlideAndRevert)

    // 4. 滑到空白处松手或系统取消：还原按下前状态。
    XCTAssertEqual(chord.beginHold(initialCase: .capsLock, origin: CGPoint(x: 20, y: 200)), nil)
    XCTAssertTrue(chord.updateSlide(to: CGPoint(x: 60, y: 150), overTargetKey: false))
    XCTAssertEqual(chord.finishHold(hasSlideTarget: false, cancelled: false), .restore(.capsLock))

    // 5. 123 滑选符号状态机。
    var symbolSlide = SymbolSlideSession()
    symbolSlide.begin(at: CGPoint(x: 20, y: 240))
    XCTAssertFalse(symbolSlide.update(to: CGPoint(x: 28, y: 235)))
    XCTAssertEqual(symbolSlide.finish(hasTarget: false, cancelled: false), .normalTap)

    symbolSlide.begin(at: CGPoint(x: 20, y: 240))
    XCTAssertTrue(symbolSlide.update(to: CGPoint(x: 60, y: 180)))
    XCTAssertEqual(symbolSlide.finish(hasTarget: true, cancelled: false), .commitAndReturnToLetters)

    symbolSlide.begin(at: CGPoint(x: 20, y: 240))
    XCTAssertTrue(symbolSlide.update(to: CGPoint(x: 60, y: 180)))
    XCTAssertEqual(symbolSlide.finish(hasTarget: true, cancelled: true), .returnToLettersOnly)
  }

  func testShiftHoldChordingAndLayoutToggleSlideOnKeyboard() throws {
    let previous = InputSchemePreference.scheme
    defer { InputSchemePreference.scheme = previous }
    let controller = self.controller(.quanpin)
    let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: KeyboardViewController.defaultKeyboardHeight))
    window.addSubview(controller.view)
    controller.view.layoutIfNeeded()
    let area = try XCTUnwrap(descendants(controller.view).first { $0 is KeyAreaStackView } as? KeyAreaStackView)
    let shift = try XCTUnwrap(try key("shiftButton", in: controller) as? KeyboardKeyButton)
    let keyA = try XCTUnwrap(try key("字母 A", in: controller) as? KeyboardKeyButton)
    let keyB = try XCTUnwrap(try key("字母 B", in: controller) as? KeyboardKeyButton)

    // 按住 Shift 瞬间键帽立即切大写，按住期间连续点按 A、B 均保持大写状态，松手后自动回落小写。
    let shiftFrame = KeyAreaStackView.layoutFrame(of: shift, in: area)
    let shiftOrigin = CGPoint(x: shiftFrame.midX, y: shiftFrame.midY)
    shift.onModifierSlideBegan?(shiftOrigin)
    XCTAssertEqual(keyA.accessibilityLabel, "大写 A")
    keyA.sendActions(for: .primaryActionTriggered)
    XCTAssertEqual(keyB.accessibilityLabel, "大写 B", "按住 Shift 期间输入首个字母后应继续保持大写")
    keyB.sendActions(for: .primaryActionTriggered)
    XCTAssertEqual(shift.onModifierSlideEnd?(shiftOrigin, false), true, "组合输入结束后松手应消费点击不再反转 Shift")
    XCTAssertEqual(keyA.accessibilityLabel, "字母 A", "松开 Shift 后自动回到小写")

    // 单指从 Shift 直接滑到字母 A：滑过时高亮目标键，松手后自动回落小写并清除高亮。
    let keyAFrame = KeyAreaStackView.layoutFrame(of: keyA, in: area)
    let keyACenter = CGPoint(x: keyAFrame.midX, y: keyAFrame.midY)
    shift.onModifierSlideBegan?(shiftOrigin)
    XCTAssertEqual(shift.onModifierSlideMove?(keyACenter), true)
    XCTAssertTrue(keyA.isHighlighted, "从 Shift 滑到字母 A 上方应高亮预览该字母")
    XCTAssertEqual(shift.onModifierSlideEnd?(keyACenter, false), true)
    XCTAssertFalse(keyA.isHighlighted)
    XCTAssertEqual(keyA.accessibilityLabel, "字母 A")

    // 按住 123 并拖出超过 18pt：自动懒建并展开 123 符号层，滑到数字键 1 上方高亮预览，松手后自动回到字母层。
    let toggle = try XCTUnwrap(try key("layoutToggleButton", in: controller) as? KeyboardKeyButton)
    let toggleFrame = KeyAreaStackView.layoutFrame(of: toggle, in: area)
    let toggleOrigin = CGPoint(x: toggleFrame.midX, y: toggleFrame.midY)
    toggle.onModifierSlideBegan?(toggleOrigin)
    let movedPoint = CGPoint(x: toggleOrigin.x + 30, y: toggleOrigin.y - 60)
    XCTAssertEqual(toggle.onModifierSlideMove?(movedPoint), true)
    XCTAssertTrue(keyA.isHidden || (keyA.superview?.isHidden ?? false), "拖出 123 后应临时切换到符号层")
    let symbolOne = try XCTUnwrap(descendants(controller.view).first {
      guard let button = $0 as? KeyboardKeyButton, !button.isHidden, !(button.superview?.isHidden ?? true) else { return false }
      return button.configuration?.title == "1"
    } as? KeyboardKeyButton)
    let oneFrame = KeyAreaStackView.layoutFrame(of: symbolOne, in: area)
    let oneCenter = CGPoint(x: oneFrame.midX, y: oneFrame.midY)
    XCTAssertEqual(toggle.onModifierSlideMove?(oneCenter), true)
    XCTAssertTrue(symbolOne.isHighlighted, "拖到 123 层数字键 1 上方应高亮该键")
    XCTAssertEqual(toggle.onModifierSlideEnd?(oneCenter, false), true)
    XCTAssertFalse(symbolOne.isHighlighted)
    XCTAssertFalse(keyA.isHidden || (keyA.superview?.isHidden ?? false), "松手提交符号后应自动切回字母层")
  }

  // MARK: - 触点偏心学习、命中容差、光标灵敏度与下滑收起

  func testTouchOffsetTrainerLearnsClampsPersistsAndResetsPerOrientation() throws {
    let suiteName = "TouchOffsetTrainerTests.\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
    defer { defaults.removePersistentDomain(forName: suiteName) }

    let trainer = TouchOffsetTrainer(defaults: defaults, storageKey: "test.offset.profile")
    let keyFrame = CGRect(x: 100, y: 100, width: 40, height: 50)

    // 前 4 次样本低于激活门槛（5 次），偏移应为 0。
    for _ in 0..<4 {
      trainer.record(key: "a", touchPoint: CGPoint(x: keyFrame.midX + 12, y: keyFrame.midY - 10),
                     keyFrame: keyFrame, landscape: false)
    }
    XCTAssertEqual(trainer.offset(forKey: "a", keyFrame: keyFrame, landscape: false), .zero)

    // 异常大偏离（> 0.65 键宽）应被直接忽略，不计入样本数。
    trainer.record(key: "a", touchPoint: CGPoint(x: keyFrame.midX + 40, y: keyFrame.midY),
                   keyFrame: keyFrame, landscape: false)
    XCTAssertEqual(trainer.totalSampleCount, 4)

    // 再记满至 20 次向右 +0.30、向下 -0.25 偏心，应激活且硬夹紧到 ±18%。
    for _ in 0..<16 {
      trainer.record(key: "a", touchPoint: CGPoint(x: keyFrame.midX + 12, y: keyFrame.midY - 12.5),
                     keyFrame: keyFrame, landscape: false)
    }
    let portraitBias = trainer.offset(forKey: "a", keyFrame: keyFrame, landscape: false)
    XCTAssertEqual(portraitBias.dx, keyFrame.width * CGFloat(TouchOffsetTrainer.maxClampedOffset), accuracy: 0.2)
    XCTAssertEqual(portraitBias.dy, -keyFrame.height * CGFloat(TouchOffsetTrainer.maxClampedOffset), accuracy: 0.2)
    // 横屏桶独立，不受竖屏学习影响。
    XCTAssertEqual(trainer.offset(forKey: "a", keyFrame: keyFrame, landscape: true), .zero)

    // 补偿函数从原始触点中扣除系统偏心，使其回到键心附近。
    let rawPoint = CGPoint(x: keyFrame.midX + portraitBias.dx, y: keyFrame.midY + portraitBias.dy)
    let compensated = trainer.compensatedTouchPoint(rawPoint, forKey: "a", keyFrame: keyFrame, landscape: false)
    XCTAssertEqual(compensated.x, keyFrame.midX, accuracy: 0.01)
    XCTAssertEqual(compensated.y, keyFrame.midY, accuracy: 0.01)

    // 持久化重读一致，重置后清零。
    trainer.flush()
    let reloaded = TouchOffsetTrainer(defaults: defaults, storageKey: "test.offset.profile")
    XCTAssertEqual(reloaded.totalSampleCount, 20)
    XCTAssertEqual(reloaded.offset(forKey: "a", keyFrame: keyFrame, landscape: false).dx, portraitBias.dx, accuracy: 0.01)
    reloaded.reset()
    XCTAssertEqual(reloaded.totalSampleCount, 0)
    XCTAssertEqual(reloaded.offset(forKey: "a", keyFrame: keyFrame, landscape: false), .zero)
  }

  func testTouchTargetToleranceVirtualOffsetsCursorSensitivityAndBoardDismissPolicy() {
    // 命中容差缩放。
    XCTAssertEqual(KeyGapRouting.effectiveReach(baseReach: 10, tolerance: .precise), 7.8, accuracy: 0.01)
    XCTAssertEqual(KeyGapRouting.effectiveReach(baseReach: 10, tolerance: .standard), 10.0, accuracy: 0.01)
    XCTAssertEqual(KeyGapRouting.effectiveReach(baseReach: 10, tolerance: .tolerant), 12.8, accuracy: 0.01)

    // 虚拟键心偏移向右挪动左侧键的判定边界后，原本靠近右键的缝隙点归给左键。
    let left = CGRect(x: 0, y: 0, width: 30, height: 40)
    let right = CGRect(x: 36, y: 0, width: 30, height: 40)
    let probe = CGPoint(x: 34.5, y: 20)
    XCTAssertEqual(KeyGapRouting.nearest(to: probe, in: [left, right], reach: 6), 1)
    XCTAssertEqual(
      KeyGapRouting.nearest(to: probe, in: [left, right], reach: 6, virtualOffsets: [CGVector(dx: 4, dy: 0), .zero]),
      0
    )

    // 光标滑动灵敏度：默认 1.0x 为 12pt/步，高灵敏度步距更短、低灵敏度步距更长。
    XCTAssertEqual(SpaceCursorMovement.stepDistance(forSensitivity: 1.0), 12, accuracy: 0.01)
    XCTAssertLessThan(SpaceCursorMovement.stepDistance(forSensitivity: 1.8), 7)
    XCTAssertEqual(SpaceCursorMovement.stepDistance(forSensitivity: 0.6), 20, accuracy: 0.01)
    var fastCursor = SpaceCursorMovement()
    let doc = UUID()
    fastCursor.begin(at: 0, document: doc, sensitivity: 1.8)
    XCTAssertGreaterThanOrEqual(fastCursor.advance(to: 24, document: doc), 3)
    var slowCursor = SpaceCursorMovement()
    slowCursor.begin(at: 0, document: doc, sensitivity: 0.6)
    XCTAssertEqual(slowCursor.advance(to: 24, document: doc), 1)

    // 下滑收起键盘裁决：垂直速度与向下占比达标才放行，组字/滑行/光标中一律拦截。
    XCTAssertTrue(BoardSwipeDismissPolicy.shouldBegin(
      velocity: CGPoint(x: 40, y: 600), enabled: true, hasComposition: false,
      isGliding: false, isMovingCursor: false, isInLocalMode: false, hasHandwritingInk: false))
    XCTAssertFalse(BoardSwipeDismissPolicy.shouldBegin(
      velocity: CGPoint(x: 40, y: 600), enabled: true, hasComposition: true,
      isGliding: false, isMovingCursor: false, isInLocalMode: false, hasHandwritingInk: false))
    XCTAssertFalse(BoardSwipeDismissPolicy.shouldBegin(
      velocity: CGPoint(x: 400, y: 600), enabled: true, hasComposition: false,
      isGliding: false, isMovingCursor: false, isInLocalMode: false, hasHandwritingInk: false))
    XCTAssertTrue(BoardSwipeDismissPolicy.shouldDismiss(
      translation: CGPoint(x: 10, y: 62), velocity: CGPoint(x: 10, y: 550), downwardCornerSwipeActive: false))
    XCTAssertFalse(BoardSwipeDismissPolicy.shouldDismiss(
      translation: CGPoint(x: 10, y: 62), velocity: CGPoint(x: 10, y: 550), downwardCornerSwipeActive: true))
    XCTAssertTrue(BoardSwipeDismissPolicy.shouldDismiss(
      translation: CGPoint(x: 10, y: 84), velocity: CGPoint(x: 10, y: 550), downwardCornerSwipeActive: true))

    // 新增本机触控偏好读写与恢复。
    let defaults = KeyboardLayoutPreference.defaults
    let keys = KeyboardLayoutPreference.touchEnhancementLocalKeys
    let saved = keys.map { defaults.object(forKey: $0) }
    defer {
      for (k, v) in zip(keys, saved) {
        if let v { defaults.set(v, forKey: k) } else { defaults.removeObject(forKey: k) }
      }
    }
    KeyboardLayoutPreference.touchTargetTolerance = .tolerant
    KeyboardLayoutPreference.adaptiveTouchOffset = false
    KeyboardLayoutPreference.spaceCursorSensitivity = 1.5
    KeyboardLayoutPreference.boardSwipeDismiss = false
    XCTAssertEqual(KeyboardLayoutPreference.touchTargetTolerance, .tolerant)
    XCTAssertFalse(KeyboardLayoutPreference.adaptiveTouchOffset)
    XCTAssertEqual(KeyboardLayoutPreference.spaceCursorSensitivity, 1.5, accuracy: 0.001)
    XCTAssertFalse(KeyboardLayoutPreference.boardSwipeDismiss)
  }

  func testKeyboardTouchOffsetRoutingShiftsRealKeyGapAndRespectsAdaptiveToggle() throws {
    let previousScheme = InputSchemePreference.scheme
    let savedAdaptive = KeyboardLayoutPreference.adaptiveTouchOffset
    let savedTolerance = KeyboardLayoutPreference.touchTargetTolerance
    let suiteName = "test.touch.offset.vc.\(UUID().uuidString)"
    let isolatedDefaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
    defer {
      InputSchemePreference.scheme = previousScheme
      KeyboardLayoutPreference.adaptiveTouchOffset = savedAdaptive
      KeyboardLayoutPreference.touchTargetTolerance = savedTolerance
      isolatedDefaults.removePersistentDomain(forName: suiteName)
    }

    let trainer = TouchOffsetTrainer(defaults: isolatedDefaults, storageKey: "profile")
    KeyboardLayoutPreference.adaptiveTouchOffset = true
    KeyboardLayoutPreference.touchTargetTolerance = .standard

    let controller = self.controller(.quanpin)
    controller.touchOffsetTrainer = trainer
    let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: KeyboardViewController.defaultKeyboardHeight))
    window.addSubview(controller.view)
    controller.view.layoutIfNeeded()
    controller.viewWillAppear(false)

    let root = try XCTUnwrap(descendants(controller.view).first { $0 is KeyAreaStackView } as? KeyAreaStackView)
    let q = try XCTUnwrap(try key("字母 Q", in: controller) as? KeyboardKeyButton)
    let w = try XCTUnwrap(try key("字母 W", in: controller) as? KeyboardKeyButton)
    let qFrame = KeyAreaStackView.layoutFrame(of: q, in: root)
    let wFrame = KeyAreaStackView.layoutFrame(of: w, in: root)
    // 缝隙中略偏 w 一侧的点：未学习前归属 w。
    let probe = CGPoint(x: wFrame.minX - (wFrame.minX - qFrame.maxX) * 0.25, y: qFrame.midY)
    XCTAssertTrue(root.hitTest(probe, with: nil) === w)

    // 连续记录 q 键系统性偏右后，虚拟判定中心右移，同一缝隙点应归属 q。
    for _ in 0..<20 {
      trainer.record(key: "q", touchPoint: CGPoint(x: qFrame.midX + qFrame.width * 0.25, y: qFrame.midY),
                     keyFrame: qFrame, landscape: false)
    }
    XCTAssertTrue(root.hitTest(probe, with: nil) === q)

    // 关闭自适应触点学习并重载偏好后，立即回退几何中分，不再偏移。
    KeyboardLayoutPreference.adaptiveTouchOffset = false
    KeyboardLayoutPreference.touchTargetTolerance = .tolerant
    controller.viewWillAppear(false)
    XCTAssertEqual(root.touchTargetTolerance, .tolerant)
    XCTAssertTrue(root.hitTest(probe, with: nil) === w)
  }
}
