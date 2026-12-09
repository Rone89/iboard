import XCTest
import UIKit

/// 按键反馈在按下时发、松手不重复（#10768）：按键记下这次按下已经反馈过，松手时执行的动作在 `KeyboardKeyButton.releasing` 里就不再出声；没有经过按下的激活（`sendActions`、读屏）照常出声。
@MainActor
final class KeyPressFeedbackTests: XCTestCase {
  override func setUp() {
    super.setUp()
    enableAllInputSchemes()
  }

  private func nodes(_ view: UIView) -> [UIView] { [view] + view.subviews.flatMap(nodes) }

  private func key(labelled label: String, in controller: UIViewController) throws -> KeyboardKeyButton {
    try XCTUnwrap(nodes(controller.view).first { $0.accessibilityLabel == label } as? KeyboardKeyButton,
                  "No key labelled \(label).")
  }

  private func makeController(_ scheme: ChineseInputScheme) -> KeyboardViewController {
    let previous = InputSchemePreference.scheme
    addTeardownBlock { InputSchemePreference.scheme = previous }
    InputSchemePreference.scheme = scheme
    let controller = KeyboardViewController()
    controller.loadViewIfNeeded()
    controller.view.frame = CGRect(x: 0, y: 0, width: 414, height: KeyboardViewController.defaultKeyboardHeight)
    controller.view.layoutIfNeeded()
    return controller
  }

  func testReleaseOfAPressThatFedBackIsSilent() {
    let key = KeyboardKeyButton(type: .system)
    XCTAssertTrue(key.beginPressFeedback())
    var silenced: Bool?
    KeyboardKeyButton.releasing(key) { silenced = KeyboardKeyButton.releasingPressThatFedBack }
    XCTAssertEqual(silenced, true)
    XCTAssertFalse(KeyboardKeyButton.releasingPressThatFedBack, "the scope ends with the release")
  }

  /// 一次按下只抵一次松手：同一个键之后再有松手（例如这一下被手势接管后又在手势结束时上屏）不再被吞掉。
  func testReleaseConsumesThePress() {
    let key = KeyboardKeyButton(type: .system)
    XCTAssertTrue(key.beginPressFeedback())
    KeyboardKeyButton.releasing(key) {}
    var silenced: Bool?
    KeyboardKeyButton.releasing(key) { silenced = KeyboardKeyButton.releasingPressThatFedBack }
    XCTAssertEqual(silenced, false)
  }

  /// 没有按下就执行的动作（`sendActions`、读屏激活）以及候选、面板这类不在按下时反馈的按钮，动作里照常出声。
  func testActivationWithoutAPressStillFeedsBack() {
    XCTAssertFalse(KeyboardKeyButton.releasingPressThatFedBack)
    var silenced: [Bool] = []
    KeyboardKeyButton.releasing(KeyboardKeyButton(type: .system)) { silenced.append(KeyboardKeyButton.releasingPressThatFedBack) }
    KeyboardKeyButton.releasing(UIButton(type: .system)) { silenced.append(KeyboardKeyButton.releasingPressThatFedBack) }
    KeyboardKeyButton.releasing(nil) { silenced.append(KeyboardKeyButton.releasingPressThatFedBack) }
    XCTAssertEqual(silenced, [false, false, false])
  }

  func testNestedReleaseRestoresTheOuterOne() {
    let pressed = KeyboardKeyButton(type: .system)
    XCTAssertTrue(pressed.beginPressFeedback())
    var seen: [Bool] = []
    KeyboardKeyButton.releasing(pressed) {
      KeyboardKeyButton.releasing(KeyboardKeyButton(type: .system)) { seen.append(KeyboardKeyButton.releasingPressThatFedBack) }
      seen.append(KeyboardKeyButton.releasingPressThatFedBack)
    }
    XCTAssertEqual(seen, [false, true])
  }

  /// 能滚动的容器里按下可能是在开始滚动，反馈留到松手；放得下、滚不动的容器照样按下即反馈。
  func testKeysInScrollableContentWaitForTheRelease() {
    XCTAssertTrue(KeyboardKeyButton.scrolls(contentSize: CGSize(width: 40, height: 120), boundsSize: CGSize(width: 40, height: 100)))
    XCTAssertTrue(KeyboardKeyButton.scrolls(contentSize: CGSize(width: 140, height: 40), boundsSize: CGSize(width: 100, height: 40)))
    XCTAssertFalse(KeyboardKeyButton.scrolls(contentSize: CGSize(width: 40, height: 100), boundsSize: CGSize(width: 40, height: 100)))
    XCTAssertFalse(KeyboardKeyButton.scrolls(contentSize: CGSize(width: 40, height: 100.4), boundsSize: CGSize(width: 40, height: 100)))

    let scroll = UIScrollView(frame: CGRect(x: 0, y: 0, width: 40, height: 100))
    let key = KeyboardKeyButton(type: .system)
    scroll.addSubview(key)
    scroll.contentSize = CGSize(width: 40, height: 100)
    XCTAssertFalse(key.sitsInScrollableContent)
    scroll.contentSize = CGSize(width: 40, height: 200)
    XCTAssertTrue(key.sitsInScrollableContent)
    scroll.isScrollEnabled = false
    XCTAssertFalse(key.sitsInScrollableContent)
  }

  /// 每次按下都重写标记：滚得动的容器里按下不在当时反馈，也要清掉上一次被取消的触摸留下的标记，否则这次松手的动作不出声，这一下就什么反馈都没有。
  func testPressInScrollableContentClearsAStaleMark() {
    let scroll = UIScrollView(frame: CGRect(x: 0, y: 0, width: 40, height: 100))
    let key = KeyboardKeyButton(type: .system)
    scroll.addSubview(key)
    scroll.contentSize = CGSize(width: 40, height: 100)
    XCTAssertTrue(key.beginPressFeedback())
    // 这次触摸被取消（手势接管、系统取消），标记留在键上；之后容器变得滚得动，同一个键再按下。
    scroll.contentSize = CGSize(width: 40, height: 200)
    XCTAssertFalse(key.beginPressFeedback())
    XCTAssertFalse(key.pressFedBack)
    var silenced: Bool?
    KeyboardKeyButton.releasing(key) { silenced = KeyboardKeyButton.releasingPressThatFedBack }
    XCTAssertEqual(silenced, false)
  }

  /// 九键候选面板右栏的 ⌫ 也是 `makeKey` 造的、按下就反馈，要按退格类出声；它的动作里删笔画、删拼音时的退格声在松手里不再出声。
  func testNineKeyPanelDeleteSoundsAsBackspace() throws {
    let columns = KeyboardNineKeyPanelColumns(makeKey: { title, label, _ in
      let button = KeyboardKeyButton(type: .system)
      button.setTitle(title, for: .normal)
      button.accessibilityLabel = label
      return button
    })
    let classes = try Dictionary(uniqueKeysWithValues: columns.trailing.arrangedSubviews.map { view in
      let key = try XCTUnwrap(view as? KeyboardKeyButton)
      return (try XCTUnwrap(key.accessibilityIdentifier), key.pressSoundClass)
    })
    XCTAssertEqual(classes["candidatePanelDelete"], .backspace)
    for identifier in ["candidatePanelBack", "candidatePanelClear", "candidatePanelStrokeToggle", "candidatePanelSingleToggle"] {
      XCTAssertEqual(classes[identifier], .standard, identifier)
    }
  }

  /// 键盘按键都在按下时反馈，空格、退格和回车按自己的声音类别出声。
  func testKeyboardKeysFeedBackOnPress() throws {
    let controller = makeController(.quanpin)
    let pressActions = { (button: UIButton) in button.actions(forTarget: controller, forControlEvent: .touchDown) ?? [] }
    for label in ["字母 Q", "字母 M", "大写", "空格", "删除", "换行"] {
      XCTAssertTrue(pressActions(try key(labelled: label, in: controller)).contains("keyPressFeedback:"), label)
    }
    XCTAssertEqual(try key(labelled: "字母 Q", in: controller).pressSoundClass, .standard)
    XCTAssertEqual(try key(labelled: "空格", in: controller).pressSoundClass, .space)
    XCTAssertEqual(try key(labelled: "删除", in: controller).pressSoundClass, .backspace)
    XCTAssertEqual(try key(labelled: "换行", in: controller).pressSoundClass, .enter)
  }

  /// 双指快打防颠倒：26 键字母键开启 `supportsRollover`，Shift/空格/退格/回车不开启；先行键在后续键按下瞬间按序提交且不重复反馈。
  func testKeyRolloverCommitsPreviousLetterInOrderWithoutDoubleFeedback() throws {
    let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 300))
    let first = KeyboardKeyButton(type: .system)
    let second = KeyboardKeyButton(type: .system)
    first.supportsRollover = true
    second.supportsRollover = true
    window.addSubview(first)
    window.addSubview(second)

    var sequence: [String] = []
    var firstSilenced: Bool?
    first.addAction(UIAction { _ in
      sequence.append("n")
      firstSilenced = KeyboardKeyButton.releasingPressThatFedBack
    }, for: .primaryActionTriggered)
    second.addAction(UIAction { _ in
      sequence.append("i")
    }, for: .primaryActionTriggered)

    XCTAssertTrue(first.beginPressFeedback())
    first.isHighlighted = true
    first.registerActiveRolloverForPress()
    // 第二根手指按下 i 时冲刷先行键 n，确保按按下顺序先提交 n 且沿用按下反馈不二次出声。
    KeyboardKeyButton.flushActiveRollover(except: second)
    XCTAssertEqual(sequence, ["n"])
    XCTAssertEqual(firstSilenced, true)
    XCTAssertTrue(first.committedByRollover)
    XCTAssertFalse(first.isHighlighted)
    // 同一次按压不能被重复抢跑提交。
    XCTAssertFalse(first.commitByRollover())
    XCTAssertEqual(sequence, ["n"])

    // 手指滑出按键取消高亮后，不再触发抢跑提交。
    second.isHighlighted = false
    second.registerActiveRolloverForPress()
    KeyboardKeyButton.flushActiveRollover(except: first)
    XCTAssertEqual(sequence, ["n"])

    // 功能键不作为抢跑先行键（保留按住 Shift 再按字母的组合行为）。
    let controller = makeController(.quanpin)
    XCTAssertTrue(try key(labelled: "字母 Q", in: controller).supportsRollover)
    XCTAssertTrue(try key(labelled: "字母 M", in: controller).supportsRollover)
    XCTAssertFalse(try key(labelled: "大写", in: controller).supportsRollover)
    XCTAssertFalse(try key(labelled: "空格", in: controller).supportsRollover)
    XCTAssertFalse(try key(labelled: "删除", in: controller).supportsRollover)
    XCTAssertFalse(try key(labelled: "换行", in: controller).supportsRollover)
  }

  /// 长按多选气泡横向拖选切换高亮项时，只在索引真实变化时触发回调。
  func testCalloutNotifiesHighlightChangesDuringDragSelection() {
    let skin = KeyboardTheme.current
    let callout = KeyActionCalloutView(options: ["，", "。", "？"], skin: skin) { _ in }
    callout.frame = CGRect(x: 0, y: 0, width: 130, height: 48)
    callout.layoutIfNeeded()
    var seen: [Int?] = []
    callout.onHighlightChanged = { seen.append($0) }
    let trigger = UIView(frame: CGRect(x: 40, y: 54, width: 40, height: 40))
    let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 300, height: 200))
    window.addSubview(callout)
    window.addSubview(trigger)
    callout.layoutIfNeeded()

    callout.beginDrag(at: CGPoint(x: 20, y: 24))
    callout.trackDrag(at: CGPoint(x: 65, y: 24), ended: false, triggerKey: trigger, onCommit: { _ in }, onCancel: {})
    callout.trackDrag(at: CGPoint(x: 66, y: 24), ended: false, triggerKey: trigger, onCommit: { _ in }, onCancel: {})
    callout.trackDrag(at: CGPoint(x: 110, y: 24), ended: false, triggerKey: trigger, onCommit: { _ in }, onCancel: {})
    XCTAssertEqual(seen, [1, 2])
  }

  /// 系统自定义短语索引支持大小写与拼音分词撇号归一化，并保持首次出现顺序且去重。
  func testSystemLexiconIndexedMatching() {
    let store = SystemLexiconStore()
    store.setEntriesForTests([
      .init(userInput: "OMW", documentText: "在路上了"),
      .init(userInput: "omw", documentText: "在路上了"),
      .init(userInput: "omw", documentText: "On my way!"),
      .init(userInput: "nihao", documentText: "你好呀"),
    ])
    XCTAssertEqual(store.matches(forInput: "omw"), ["在路上了", "On my way!"])
    XCTAssertEqual(store.matches(forInput: "", preedit: "ni'hao"), ["你好呀"])
    XCTAssertEqual(store.matches(forInput: "omw", preedit: "ni'hao"), ["在路上了", "On my way!", "你好呀"])
    store.setEntriesForTests([])
    XCTAssertEqual(store.matches(forInput: "omw"), [])
  }

  /// 极快轻点最小点亮保底（`minimumPressFlashDuration`）：短于 55ms 的抬手会补足剩余视觉时长，
  /// 超过 55ms 立即复原；离开窗口或重按会立刻取消挂起的复原任务。
  func testMinimumPressFlashDelayComputesRemainingHoldAndHandlesQuickTapCleanly() {
    XCTAssertEqual(
      KeyboardKeyButton.remainingPressFlashDelay(pressBeganAt: 10.000, now: 10.020),
      KeyboardKeyButton.minimumPressFlashDuration - 0.020,
      accuracy: 0.0001
    )
    XCTAssertEqual(
      KeyboardKeyButton.remainingPressFlashDelay(pressBeganAt: 10.000, now: 10.080),
      0,
      accuracy: 0.0001
    )
    XCTAssertEqual(KeyboardKeyButton.remainingPressFlashDelay(pressBeganAt: 0, now: 10.0), 0)
    XCTAssertEqual(KeyboardKeyButton.remainingPressFlashDelay(pressBeganAt: 10.0, now: .nan), 0)

    let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 200, height: 100))
    let key = KeyboardKeyButton(configuration: .filled())
    key.frame = CGRect(x: 10, y: 10, width: 40, height: 44)
    window.addSubview(key)
    key.isHighlighted = true
    key.isHighlighted = false
    XCTAssertFalse(key.isHighlighted)
    key.removeFromSuperview()
    XCTAssertEqual(key.transform, .identity)
  }

  /// 宽键物理像素内缩、果冻体积守恒限幅、玻璃微光零缩放与极速无形变规格校验。
  func testPressTransformSpecsCoverAllFourStylesAndKeyRoles() {
    let letterSize = CGSize(width: 34, height: 44)
    let spaceSize = CGSize(width: 180, height: 44)

    // 原生利落：空格横向缩放远克制于字母键，且支持偏心倾角死区与左右方向。
    let nativeLetter = KeyboardPressTransformSpec.resolve(style: .native, keySize: letterSize, role: .standard)
    let nativeSpaceCenter = KeyboardPressTransformSpec.resolve(style: .native, keySize: spaceSize, role: .space, normalizedTouchX: 0.1)
    let nativeSpaceRight = KeyboardPressTransformSpec.resolve(style: .native, keySize: spaceSize, role: .space, normalizedTouchX: 0.9)
    let nativeSpaceLeft = KeyboardPressTransformSpec.resolve(style: .native, keySize: spaceSize, role: .space, normalizedTouchX: -0.9)
    let nativeBackspace = KeyboardPressTransformSpec.resolve(style: .native, keySize: CGSize(width: 48, height: 44), role: .backspace)
    let nativeRaised = KeyboardPressTransformSpec.resolve(style: .native, keySize: letterSize, role: .standard, isRaisedMaterial: true)

    XCTAssertGreaterThan(nativeSpaceCenter.scaleX, nativeLetter.scaleX + 0.025, "空格横向缩放应按物理内缩显著收敛")
    XCTAssertGreaterThan(nativeSpaceCenter.scaleX, 0.985)
    XCTAssertEqual(nativeSpaceCenter.tiltYRadians, 0, accuracy: 0.0001, "空格中心死区内不应产生偏心倾角")
    XCTAssertGreaterThan(nativeSpaceRight.tiltYRadians, 0.03)
    XCTAssertLessThan(nativeSpaceLeft.tiltYRadians, -0.03)
    XCTAssertLessThan(nativeBackspace.translateX, -1.0, "退格键应带向左微后坐力位移")
    XCTAssertGreaterThan(nativeRaised.translateY, nativeLetter.translateY, "立体凸起键帽下沉位移应略大于平面键帽")

    // 果冻弹润：普通键横胀纵压，空格自动收敛外扩幅度防碰撞邻键。
    let jellyLetter = KeyboardPressTransformSpec.resolve(style: .jelly, keySize: letterSize, role: .standard)
    let jellySpace = KeyboardPressTransformSpec.resolve(style: .jelly, keySize: spaceSize, role: .space)
    XCTAssertGreaterThan(jellyLetter.scaleX, 1.025)
    XCTAssertLessThan(jellyLetter.scaleY, 0.91)
    XCTAssertLessThan(jellyLetter.releaseDamping, 0.75)
    XCTAssertGreaterThan(jellySpace.scaleX, 1.0)
    XCTAssertLessThan(jellySpace.scaleX, 1.02, "宽键果冻横向扩张必须收敛以防撞击邻键")

    // 玻璃微光：键帽不缩小，依靠径向内高光与细边提亮反馈。
    let glassLetter = KeyboardPressTransformSpec.resolve(style: .glassGlow, keySize: letterSize, role: .standard)
    XCTAssertEqual(glassLetter.scaleX, 1.0, accuracy: 0.0001)
    XCTAssertEqual(glassLetter.scaleY, 1.0, accuracy: 0.0001)
    XCTAssertGreaterThan(glassLetter.glowOpacity, 0.3)
    XCTAssertGreaterThan(glassLetter.rimOpacity, 0.3)

    // 极速无形变：零缩放、零位移、零倾角、零阴影收紧与零邻键微推。
    let crispSpace = KeyboardPressTransformSpec.resolve(style: .crisp, keySize: spaceSize, role: .space, normalizedTouchX: 1.0)
    let crispBackspace = KeyboardPressTransformSpec.resolve(style: .crisp, keySize: letterSize, role: .backspace)
    XCTAssertEqual(crispSpace.scaleX, 1.0)
    XCTAssertEqual(crispSpace.scaleY, 1.0)
    XCTAssertEqual(crispSpace.translateY, 0)
    XCTAssertEqual(crispSpace.tiltYRadians, 0)
    XCTAssertEqual(crispSpace.shadowCollapseFactor, 0)
    XCTAssertEqual(crispBackspace.translateX, 0)
    XCTAssertEqual(KeyboardPressTransformSpec.neighborNudgeOffset(style: .crisp, distance: 1, direction: 1), 0)
  }

  /// 阴影按压收紧与复原、空格 3D 偏心倾角及光标轨道板锁定态端到端校验。
  func testShadowCollapseSpaceLeanAndCursorTrackpadState() {
    let defaults = KeyboardFeedbackPreference.defaults
    let previousStyle = defaults.object(forKey: KeyboardFeedbackPreference.pressStyleKey)
    defer {
      if let previousStyle { defaults.set(previousStyle, forKey: KeyboardFeedbackPreference.pressStyleKey) }
      else { defaults.removeObject(forKey: KeyboardFeedbackPreference.pressStyleKey) }
    }
    defaults.set(KeyboardPressStyle.native.rawValue, forKey: KeyboardFeedbackPreference.pressStyleKey)

    let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 220))
    let space = KeyboardKeyButton(configuration: .filled())
    space.frame = CGRect(x: 80, y: 120, width: 180, height: 44)
    space.pressSoundClass = .space
    space.animatesPressFeedback = false
    space.setRestingShadow(color: UIColor.black.cgColor, opacity: 1, radius: 3, offset: CGSize(width: 0, height: 2))
    window.addSubview(space)

    // 偏心右按触发 3D 透视倾角与阴影收紧。
    space.pressNormalizedTouchX = 0.85
    space.isHighlighted = true
    XCTAssertLessThan(space.layer.shadowOffset.height, 1.0, "按下时底部投影偏移应明显收紧")
    XCTAssertLessThan(space.layer.shadowRadius, 2.5, "按下时投影模糊半径应收紧")
    if !UIAccessibility.isReduceMotionEnabled {
      XCTAssertNotEqual(space.layer.transform.m34, 0, "空格偏心按压应施加 3D 透视倾角")
    }

    // 松手立即复原投影与变换。
    space.isHighlighted = false
    XCTAssertEqual(space.layer.shadowOffset.height, 2.0, accuracy: 0.01)
    XCTAssertEqual(space.layer.shadowRadius, 3.0, accuracy: 0.01)
    XCTAssertEqual(space.transform, .identity)

    // 空格进入轨道板拖拽态时应用锁定微缩与阴影收紧，退出后复原。
    space.isCursorTrackpadActive = true
    XCTAssertLessThan(space.layer.shadowOffset.height, 1.0)
    if !UIAccessibility.isReduceMotionEnabled {
      XCTAssertLessThan(space.transform.d, 0.97)
    }
    space.isCursorTrackpadActive = false
    XCTAssertEqual(space.layer.shadowOffset.height, 2.0, accuracy: 0.01)
    XCTAssertEqual(space.transform, .identity)
    space.removeFromSuperview()
  }

  /// 邻键微推开关：开启后按下字母键只推开同行紧邻 1–2 个键并在松手复原；切到「极速无形变」后自动停用。
  func testNeighborKeyNudgePushesAdjacentKeysAndRecoversOnRelease() {
    let defaults = KeyboardFeedbackPreference.defaults
    let previousStyle = defaults.object(forKey: KeyboardFeedbackPreference.pressStyleKey)
    let previousNudge = defaults.object(forKey: KeyboardFeedbackPreference.neighborNudgeKey)
    defer {
      if let previousStyle { defaults.set(previousStyle, forKey: KeyboardFeedbackPreference.pressStyleKey) }
      else { defaults.removeObject(forKey: KeyboardFeedbackPreference.pressStyleKey) }
      if let previousNudge { defaults.set(previousNudge, forKey: KeyboardFeedbackPreference.neighborNudgeKey) }
      else { defaults.removeObject(forKey: KeyboardFeedbackPreference.neighborNudgeKey) }
    }
    defaults.set(KeyboardPressStyle.native.rawValue, forKey: KeyboardFeedbackPreference.pressStyleKey)
    defaults.set(true, forKey: KeyboardFeedbackPreference.neighborNudgeKey)

    let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 320, height: 100))
    let row = UIStackView(frame: CGRect(x: 0, y: 20, width: 220, height: 44))
    row.axis = .horizontal
    row.distribution = .fillEqually
    row.spacing = 6
    let keys = ["Q", "W", "E", "R"].map { title -> KeyboardKeyButton in
      var config = UIButton.Configuration.filled()
      config.title = title
      let btn = KeyboardKeyButton(configuration: config)
      btn.animatesPressFeedback = false
      return btn
    }
    keys.forEach { row.addArrangedSubview($0) }
    window.addSubview(row)
    row.layoutIfNeeded()

    keys[1].isHighlighted = true
    if !UIAccessibility.isReduceMotionEnabled {
      XCTAssertLessThan(keys[0].activeNeighborNudgeOffsetX, -1.0, "左紧邻应向左微推")
      XCTAssertGreaterThan(keys[2].activeNeighborNudgeOffsetX, 1.0, "右紧邻应向右微推")
      XCTAssertGreaterThan(keys[3].activeNeighborNudgeOffsetX, 0.2, "右次邻应有更轻的同向微推")
      XCTAssertLessThan(keys[3].activeNeighborNudgeOffsetX, keys[2].activeNeighborNudgeOffsetX)
    }
    keys[1].isHighlighted = false
    for key in keys {
      XCTAssertEqual(key.activeNeighborNudgeOffsetX, 0, accuracy: 0.001)
    }

    // 极速无形变模式下即使开关打开也不应触发邻键微推。
    defaults.set(KeyboardPressStyle.crisp.rawValue, forKey: KeyboardFeedbackPreference.pressStyleKey)
    keys[1].isHighlighted = true
    XCTAssertEqual(keys[0].activeNeighborNudgeOffsetX, 0, accuracy: 0.001)
    XCTAssertEqual(keys[2].activeNeighborNudgeOffsetX, 0, accuracy: 0.001)
    keys[1].isHighlighted = false
    row.removeFromSuperview()
  }

  /// 预览弹泡与 55ms 最小点亮时长同步，且快打切到下一个键时立即回收旧弹泡，不重叠残留。
  func testPressPreviewSynchronizesMinimumHoldAndDismissesOnNextKeyPress() throws {
    guard UIDevice.current.userInterfaceIdiom == .phone else {
      throw XCTSkip("按键放大预览仅在 iPhone 上启用")
    }
    let defaults = KeyboardFeedbackPreference.defaults
    let previousPreview = defaults.object(forKey: KeyboardFeedbackPreference.keyPreviewKey)
    defer {
      if let previousPreview { defaults.set(previousPreview, forKey: KeyboardFeedbackPreference.keyPreviewKey) }
      else { defaults.removeObject(forKey: KeyboardFeedbackPreference.keyPreviewKey) }
      KeyboardKeyButton.clearCachesForMemoryPressure()
    }
    defaults.set(true, forKey: KeyboardFeedbackPreference.keyPreviewKey)
    KeyboardKeyButton.clearCachesForMemoryPressure()

    let controller = KeyboardViewController()
    let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 300))
    window.rootViewController = controller
    window.isHidden = false
    defer {
      window.isHidden = true
      window.rootViewController = nil
    }

    func makePreviewKey(_ title: String, x: CGFloat) -> KeyboardKeyButton {
      var config = UIButton.Configuration.plain()
      config.title = title
      let key = KeyboardKeyButton(configuration: config)
      key.frame = CGRect(x: x, y: 120, width: 36, height: 44)
      key.showsPressPreview = true
      key.forcesMinimumPreviewHoldForTesting = true
      controller.view.addSubview(key)
      return key
    }
    func previews() -> [KeyPressPreviewView] {
      nodes(controller.view).compactMap { $0 as? KeyPressPreviewView }
    }

    let keyA = makePreviewKey("a", x: 30)
    let keyS = makePreviewKey("s", x: 76)

    // 极快轻点松手：弹泡在 55ms 保底窗口内保持可见，不会一帧闪没。
    keyA.isHighlighted = true
    XCTAssertEqual(previews().map(\.text), ["a"])
    keyA.isHighlighted = false
    XCTAssertEqual(previews().map(\.text), ["a"], "真实极快轻点松手后弹泡应随 55ms 保底短暂驻留")

    // 紧接着按下下一个键：旧弹泡立即回收复用，不出现双气泡重叠。
    keyS.isHighlighted = true
    XCTAssertEqual(previews().map(\.text), ["s"], "按下新键时应立即替换前一键驻留中的弹泡")

    keyS.forcesMinimumPreviewHoldForTesting = false
    keyS.isHighlighted = false
    XCTAssertTrue(previews().isEmpty)
    keyA.removeFromSuperview()
    keyS.removeFromSuperview()
  }

  /// 自定义皮肤大圆角下，按压遮罩、径向微光、细边提亮、阴影路径与弹泡底座圆角均须与键帽一致，
  /// 且在 `UIButton.Configuration`（原生九键圆角扁平皮肤）与 `SkinKeySurfaceView`（26 键或异形/特殊材质皮肤）间切换时不留脏状态。
  func testCustomSkinPressLayersAndPreviewFootMatchButtonCornerGeometry() throws {
    let defaults = KeyboardFeedbackPreference.defaults
    let previousStyle = defaults.object(forKey: KeyboardFeedbackPreference.pressStyleKey)
    defer {
      if let previousStyle { defaults.set(previousStyle, forKey: KeyboardFeedbackPreference.pressStyleKey) }
      else { defaults.removeObject(forKey: KeyboardFeedbackPreference.pressStyleKey) }
    }
    defaults.set(KeyboardPressStyle.glassGlow.rawValue, forKey: KeyboardFeedbackPreference.pressStyleKey)

    let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 220))
    var config = UIButton.Configuration.plain()
    config.cornerStyle = .fixed
    config.background.backgroundColor = .white
    config.background.cornerRadius = 20
    let button = KeyboardKeyButton(configuration: config)
    button.frame = CGRect(x: 20, y: 40, width: 74, height: 46)
    button.animatesPressFeedback = false
    button.setRestingShadow(color: UIColor.black.cgColor, opacity: 1, radius: 3, offset: CGSize(width: 0, height: 2))
    window.addSubview(button)
    button.layoutIfNeeded()
    defer { button.removeFromSuperview() }

    // 1. 单层 `UIButton.Configuration` 大圆角（20pt）：压暗层、微光层、细边层均走 `CALayer` 连续圆角而非 `UIBezierPath`。
    button.isHighlighted = true
    let shade = try XCTUnwrap(button.pressShadeLayerForTesting)
    let glow = try XCTUnwrap(button.pressGlowLayerForTesting)
    let rim = try XCTUnwrap(button.pressRimLayerForTesting)

    XCTAssertNil(shade.path, "UIButton.Configuration 模式压暗层不应走 UIBezierPath，以免大圆角退化为半高胶囊")
    XCTAssertNotNil(shade.backgroundColor)
    XCTAssertEqual(shade.cornerRadius, 20, accuracy: 0.01)
    XCTAssertEqual(shade.cornerCurve, .continuous)
    XCTAssertEqual(shade.frame, button.bounds)

    XCTAssertNil(glow.mask)
    XCTAssertEqual(glow.cornerRadius, 20, accuracy: 0.01)
    XCTAssertEqual(glow.cornerCurve, .continuous)
    XCTAssertEqual(glow.frame, button.bounds)

    XCTAssertNil(rim.path, "UIButton.Configuration 模式按压细边不应走 UIBezierPath，以免四角比键帽更圆而露白")
    XCTAssertEqual(rim.cornerRadius, 20, accuracy: 0.01)
    XCTAssertEqual(rim.cornerCurve, .continuous)
    XCTAssertGreaterThan(rim.borderWidth, 0.5)
    XCTAssertNotNil(rim.borderColor)
    XCTAssertEqual(rim.frame, button.bounds)

    // 大圆角阴影路径也应保持真实 20pt 圆角，不应在 `(14, 1)` 这类圆角外侧区间被 UIBezierPath 退化吞掉。
    let shadowPath = try XCTUnwrap(button.layer.shadowPath)
    XCTAssertTrue(
      shadowPath.contains(CGPoint(x: 15, y: 2)),
      "20pt 圆角在 74x46 按钮上 (15, 2) 仍在键帽内，阴影路径不应退化为 23pt 半高胶囊"
    )
    XCTAssertEqual(button.resolvedPressPreviewFootRadius, 20, accuracy: 0.01)

    // 尺寸变更时，可见的微光与细边图层应随 `layoutSubviews` 同步更新尺寸。
    button.frame = CGRect(x: 20, y: 40, width: 74, height: 34)
    button.layoutIfNeeded()
    XCTAssertEqual(shade.cornerRadius, 17, accuracy: 0.01)
    XCTAssertEqual(glow.cornerRadius, 17, accuracy: 0.01)
    XCTAssertEqual(rim.cornerRadius, 17, accuracy: 0.01)
    button.isHighlighted = false

    // 2. 切到 `SkinKeySurfaceView`（如 26 键自定义大圆角或异形皮肤）：压暗、微光遮罩与细边统一复用 `SkinKeySurfaceView.path`。
    button.frame = CGRect(x: 20, y: 40, width: 74, height: 46)
    var design = CustomKeyboardSkin.nativeBase()
    design.cornerRadius = 18
    design.keyShape = .rounded
    design.keyMaterial = .glass
    let surface = SkinKeySurfaceView()
    surface.design = design
    surface.fillColor = .white
    var surfaceConfig = button.configuration ?? .plain()
    surfaceConfig.background.customView = surface
    surfaceConfig.background.backgroundColor = .clear
    surfaceConfig.background.cornerRadius = 0
    button.configuration = surfaceConfig
    button.layoutIfNeeded()

    XCTAssertEqual(button.resolvedPressPreviewFootRadius, 18, accuracy: 0.01, "SkinKeySurfaceView 模式弹泡底座应取自定义设计圆角而非 0")

    button.isHighlighted = true
    XCTAssertNotNil(shade.path)
    XCTAssertNil(shade.backgroundColor)
    XCTAssertEqual(shade.cornerRadius, 0, accuracy: 0.01)
    let glowMask = try XCTUnwrap(glow.mask as? CAShapeLayer, "SkinKeySurfaceView 模式下微光层必须按同一条 SkinKeySurfaceView.path 裁切")
    XCTAssertNotNil(glowMask.path)
    XCTAssertNotNil(rim.path)
    XCTAssertEqual(rim.borderWidth, 0, accuracy: 0.001)
    XCTAssertGreaterThan(rim.lineWidth, 0.5)
    button.isHighlighted = false

    // 胶囊键形的弹泡底座圆角应取半高。
    design.keyShape = .capsule
    surface.design = design
    XCTAssertEqual(button.resolvedPressPreviewFootRadius, 23, accuracy: 0.01)

    // 3. 切回 `UIButton.Configuration` 后，旧 `SkinKeySurfaceView` 的 path/mask/strokeColor 应彻底清空。
    var restoredConfig = UIButton.Configuration.plain()
    restoredConfig.cornerStyle = .fixed
    restoredConfig.background.backgroundColor = .white
    restoredConfig.background.cornerRadius = 16
    button.configuration = restoredConfig
    button.layoutIfNeeded()

    button.isHighlighted = true
    XCTAssertNil(shade.path)
    XCTAssertNotNil(shade.backgroundColor)
    XCTAssertEqual(shade.cornerRadius, 16, accuracy: 0.01)
    XCTAssertNil(glow.mask)
    XCTAssertEqual(glow.cornerRadius, 16, accuracy: 0.01)
    XCTAssertNil(rim.path)
    XCTAssertNil(rim.strokeColor)
    XCTAssertEqual(rim.borderWidth, 0.85, accuracy: 0.01)
    XCTAssertEqual(rim.cornerRadius, 16, accuracy: 0.01)
    button.isHighlighted = false
  }
}
