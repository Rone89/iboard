import ObjectiveC.runtime
import UIKit
import XCTest

@MainActor
final class SpaceCandidateSwipeTests: XCTestCase {
  private var savedScheme: ChineseInputScheme!
  private var savedSpaceSwipeCandidate: Any?
  private var savedSensitivity: Any?
  private var savedTouchKeyStyle: TouchKeyLayoutStyle!
  private var savedNineKeyDocValue: Any?

  override func setUp() {
    super.setUp()
    enableAllInputSchemes()
    savedScheme = InputSchemePreference.scheme
    savedTouchKeyStyle = TouchKeyLayoutStyle.mirrored
    savedNineKeyDocValue = MetasequoiaInputSessionBridge.loadSharedPreferences()?[TouchKeyLayoutStyle.nineKeyDocumentKey]
    let defaults = KeyboardLayoutPreference.defaults
    savedSpaceSwipeCandidate = defaults.object(forKey: KeyboardLayoutPreference.spaceSwipeCandidateKey)
    savedSensitivity = defaults.object(forKey: KeyboardLayoutPreference.spaceCursorSensitivityKey)
    defaults.removeObject(forKey: KeyboardLayoutPreference.spaceSwipeCandidateKey)
    defaults.set(1.0, forKey: KeyboardLayoutPreference.spaceCursorSensitivityKey)
  }

  override func tearDown() {
    InputSchemePreference.scheme = savedScheme
    TouchKeyLayoutStyle.mirrored = savedTouchKeyStyle
    let savedDoc = savedNineKeyDocValue
    _ = MetasequoiaInputSessionBridge.updateSharedPreferences { doc in
      doc[TouchKeyLayoutStyle.nineKeyDocumentKey] = savedDoc
    }
    let defaults = KeyboardLayoutPreference.defaults
    if let savedSpaceSwipeCandidate {
      defaults.set(savedSpaceSwipeCandidate, forKey: KeyboardLayoutPreference.spaceSwipeCandidateKey)
    } else {
      defaults.removeObject(forKey: KeyboardLayoutPreference.spaceSwipeCandidateKey)
    }
    if let savedSensitivity {
      defaults.set(savedSensitivity, forKey: KeyboardLayoutPreference.spaceCursorSensitivityKey)
    } else {
      defaults.removeObject(forKey: KeyboardLayoutPreference.spaceCursorSensitivityKey)
    }
    super.tearDown()
  }

  // MARK: - 纯规则与步进器单测

  func testPreferenceDefaultsToEnabledAndPersistsToggle() {
    let defaults = KeyboardLayoutPreference.defaults
    defaults.removeObject(forKey: KeyboardLayoutPreference.spaceSwipeCandidateKey)
    XCTAssertTrue(KeyboardLayoutPreference.spaceSwipeCandidate, "新功能应默认开启")
    XCTAssertTrue(
      KeyboardLayoutPreference.touchEnhancementLocalKeys.contains(KeyboardLayoutPreference.spaceSwipeCandidateKey),
      "重置所有设置应覆盖该偏好键"
    )
    KeyboardLayoutPreference.spaceSwipeCandidate = false
    XCTAssertFalse(KeyboardLayoutPreference.spaceSwipeCandidate)
    KeyboardLayoutPreference.spaceSwipeCandidate = true
    XCTAssertTrue(KeyboardLayoutPreference.spaceSwipeCandidate)
  }

  func testStepperAccumulatesReversesAndRejectsInvalidInput() {
    var stepper = SpaceCandidateSwipeStepper(baseStepDistance: 24, minimumStepDistance: 16, maximumStepDistance: 36)
    stepper.begin(at: 0, sensitivity: 1.0)
    XCTAssertTrue(stepper.isActive)
    XCTAssertEqual(stepper.advance(to: 12), 0)
    XCTAssertEqual(stepper.advance(to: 25), 1)
    XCTAssertTrue(stepper.didStep)
    XCTAssertEqual(stepper.advance(to: 50), 1)
    // 反向拖动立即清零反方向残留余量：50 -> 26 (-24pt) 立刻触发 -1 步，无粘滞死区。
    XCTAssertEqual(stepper.advance(to: 26), -1)
    XCTAssertEqual(stepper.advance(to: .nan), 0)
    XCTAssertFalse(stepper.isActive)

    stepper.begin(at: 0, sensitivity: 1.5)
    XCTAssertEqual(stepper.resolvedStepDistance(forSensitivity: 1.5), 16, accuracy: 0.01)
    XCTAssertEqual(stepper.advance(to: 32), 2)
    XCTAssertEqual(stepper.advance(to: 10000), 0)
    XCTAssertFalse(stepper.isActive)
  }

  func testPolicyStepsCandidatesAndSpellingsWithSafeClamping() {
    XCTAssertTrue(SpaceCandidateSwipePolicy.canSwipeSpaceCandidates(
      enabled: true, supportsLayout: true, panelOpen: false, candidateCount: 2))
    XCTAssertFalse(SpaceCandidateSwipePolicy.canSwipeSpaceCandidates(
      enabled: false, supportsLayout: true, panelOpen: false, candidateCount: 5))
    XCTAssertFalse(SpaceCandidateSwipePolicy.canSwipeSpaceCandidates(
      enabled: true, supportsLayout: true, panelOpen: false, candidateCount: 1))
    XCTAssertFalse(SpaceCandidateSwipePolicy.canSwipeSpaceCandidates(
      enabled: true, supportsLayout: true, panelOpen: true, candidateCount: 5))

    XCTAssertEqual(SpaceCandidateSwipePolicy.steppedCandidateIndex(current: nil, delta: 1, count: 4), 1)
    XCTAssertEqual(SpaceCandidateSwipePolicy.steppedCandidateIndex(current: 1, delta: 5, count: 4), 3)
    XCTAssertEqual(SpaceCandidateSwipePolicy.steppedCandidateIndex(current: 1, delta: -5, count: 4), 0)
    XCTAssertNil(SpaceCandidateSwipePolicy.steppedCandidateIndex(current: 0, delta: 0, count: 4))

    // 九键候选拼音：未选中时右滑第 1 步落到第 0 项，左滑安全落到第 0 项；选中后左右夹紧在有效区间。
    XCTAssertEqual(SpaceCandidateSwipePolicy.steppedSpellingIndex(current: nil, delta: 1, count: 4), 0)
    XCTAssertEqual(SpaceCandidateSwipePolicy.steppedSpellingIndex(current: nil, delta: 2, count: 4), 1)
    XCTAssertEqual(SpaceCandidateSwipePolicy.steppedSpellingIndex(current: nil, delta: -1, count: 4), 0)
    XCTAssertEqual(SpaceCandidateSwipePolicy.steppedSpellingIndex(current: 0, delta: 1, count: 4), 1)
    XCTAssertEqual(SpaceCandidateSwipePolicy.steppedSpellingIndex(current: 2, delta: -1, count: 4), 1)
    XCTAssertEqual(SpaceCandidateSwipePolicy.steppedSpellingIndex(current: 0, delta: -1, count: 4), 0)
    XCTAssertEqual(SpaceCandidateSwipePolicy.steppedSpellingIndex(current: 3, delta: 1, count: 4), 3)

    // 多音节点击「选拼音」确认判定：仅在未锁数字大于目标音节位数时确认锁定，单音节返回 nil。
    let items = [
      NineKeySpellingCyclePolicy.DisplayedItem(title: "ni", raw: "ni", engineIndex: 0),
      NineKeySpellingCyclePolicy.DisplayedItem(title: "mi", raw: "mi", engineIndex: 1),
    ]
    XCTAssertNil(SpaceCandidateSwipePolicy.confirmMultiSyllableSpellingTarget(
      in: items, currentDisplayed: 1, unlockedDigits: 2, lockedSegmentCount: 0, reading: "mi"),
      "单音节 64（未锁 2 位 == mi 长度 2）不应确认锁定")
    XCTAssertEqual(SpaceCandidateSwipePolicy.confirmMultiSyllableSpellingTarget(
      in: items, currentDisplayed: 1, unlockedDigits: 5, lockedSegmentCount: 0, reading: "mi'hao"),
      items[1],
      "多音节 64426 已滑选 mi 时点击应确认高亮项 mi")
    XCTAssertEqual(SpaceCandidateSwipePolicy.confirmMultiSyllableSpellingTarget(
      in: items, currentDisplayed: nil, unlockedDigits: 5, lockedSegmentCount: 0, reading: "mi'hao"),
      items[1],
      "多音节未手动滑选时点击应优先确认与当前读音首段匹配的项")
    XCTAssertNil(SpaceCandidateSwipePolicy.confirmMultiSyllableSpellingTarget(
      in: [NineKeySpellingCyclePolicy.DisplayedItem(title: "hao", raw: "hao", engineIndex: 0)],
      currentDisplayed: 0, unlockedDigits: 3, lockedSegmentCount: 1, reading: "mi'hao"),
      "锁定前段后仅剩最后单音节 426（未锁 3 位 == hao 长度 3）不应再次锁定")
  }

  // MARK: - 26 键与九键控制器端到端集成测试

  func testTwentySixKeySpaceSwipeHighlightsCandidateAndSpaceCommitsIt() throws {
    InputSchemePreference.scheme = .quanpin
    let (controller, proxy) = try makeController()
    try tapLetter("n", in: controller)
    try tapLetter("i", in: controller)
    controller.view.layoutIfNeeded()

    let chips = candidateButtons(in: controller)
    XCTAssertGreaterThanOrEqual(chips.count, 3, "输入 ni 后应有至少 3 个候选词")
    let thirdWord = try XCTUnwrap(candidateWord(of: chips[2]))

    let space = try button("spaceKey", in: controller)
    let pan = SimulatedPan()
    pan.name = "spaceCursorPan"
    space.addGestureRecognizer(pan)
    let selector = NSSelectorFromString("handleSpacePan:")

    pan.phase = .began
    pan.position = 0
    pan.velocityX = 240
    controller.perform(selector, with: pan)
    XCTAssertEqual(space.configuration?.title, "选候选词")

    // 向右滑动 2 步：0 -> 2
    pan.phase = .changed
    pan.position = 52
    controller.perform(selector, with: pan)
    XCTAssertTrue(chips[2].accessibilityTraits.contains(.selected), "滑过 2 步后第 3 个候选词应高亮")

    // 松手后保持高亮而不提前上屏
    pan.phase = .ended
    controller.perform(selector, with: pan)
    XCTAssertTrue(proxy.insertions.isEmpty, "松手应保持高亮，不直接上屏")
    XCTAssertTrue(candidateButtons(in: controller)[2].accessibilityTraits.contains(.selected), "松手后第 3 个候选词应保持高亮")

    // 轻点空格确认上屏当前高亮候选
    space.sendActions(for: .primaryActionTriggered)
    XCTAssertEqual(proxy.insertions, [thirdWord], "轻点空格应上屏刚才滑选的第 3 个候选词")
  }

  func testTwentySixKeySpaceSwipeDuringChinesePredictionAllowsPickingPredictionWhilePlainSpaceStillInsertsSpace() throws {
    let savedPredictionEnabled = MetasequoiaInputSessionBridge.loadSharedPreferences()?[NextWordPredictionButtons.enabledKey]
    addTeardownBlock {
      _ = MetasequoiaInputSessionBridge.updateSharedPreferences { doc in
        doc[NextWordPredictionButtons.enabledKey] = savedPredictionEnabled
      }
    }
    XCTAssertTrue(MetasequoiaInputSessionBridge.updateSharedPreferences { doc in
      doc[NextWordPredictionButtons.enabledKey] = true
    })
    InputSchemePreference.scheme = .quanpin
    let (controller, proxy) = try makeController()

    func triggerPredictions() throws -> [UIButton] {
      try tapLetter("n", in: controller)
      try tapLetter("i", in: controller)
      controller.view.layoutIfNeeded()
      let firstCompose = try XCTUnwrap(candidateButtons(in: controller).first)
      firstCompose.sendActions(for: .primaryActionTriggered)
      controller.view.layoutIfNeeded()
      proxy.insertions.removeAll()
      return candidateButtons(in: controller)
    }

    let space = try button("spaceKey", in: controller)

    // 1. 未滑选联想词时轻点空格仍应只插空格、不选首位联想词
    let initialPredictions = try triggerPredictions()
    XCTAssertGreaterThanOrEqual(initialPredictions.count, 2, "开启联想后上屏「你」应给出至少 2 个中文联想词")
    space.sendActions(for: .primaryActionTriggered)
    XCTAssertEqual(proxy.insertions, [" "], "未滑选时联想态按空格仍应插入空格")

    // 2. 滑动空格右移 1 步选到第 2 个联想词，松手保持高亮，再轻点空格应上屏该联想词
    let predictions = try triggerPredictions()
    XCTAssertGreaterThanOrEqual(predictions.count, 2)
    let secondPrediction = try XCTUnwrap(candidateWord(of: predictions[1]))

    let pan = SimulatedPan()
    pan.name = "spaceCursorPan"
    space.addGestureRecognizer(pan)
    let selector = NSSelectorFromString("handleSpacePan:")

    pan.phase = .began
    pan.position = 0
    pan.velocityX = 240
    controller.perform(selector, with: pan)

    pan.phase = .changed
    pan.position = 28
    controller.perform(selector, with: pan)
    XCTAssertTrue(predictions[1].accessibilityTraits.contains(.selected), "联想态右滑 1 步后第 2 个联想词应高亮")

    pan.phase = .ended
    controller.perform(selector, with: pan)
    XCTAssertTrue(proxy.insertions.isEmpty, "联想态松手同样不应提前上屏")

    space.sendActions(for: .primaryActionTriggered)
    XCTAssertEqual(proxy.insertions, [secondPrediction], "联想态滑选后再轻点空格应上屏所选联想词")
  }

  func testDisabledSettingFallsBackToCursorMovementDuringComposition() throws {
    KeyboardLayoutPreference.spaceSwipeCandidate = false
    InputSchemePreference.scheme = .quanpin
    let (controller, _) = try makeController()
    try tapLetter("n", in: controller)
    try tapLetter("i", in: controller)
    controller.view.layoutIfNeeded()

    let space = try button("spaceKey", in: controller)
    let pan = SimulatedPan()
    pan.name = "spaceCursorPan"
    space.addGestureRecognizer(pan)
    let selector = NSSelectorFromString("handleSpacePan:")

    pan.phase = .began
    pan.position = 0
    pan.velocityX = 240
    controller.perform(selector, with: pan)
    XCTAssertEqual(space.configuration?.title, "移动拼音光标", "关闭开关后组字时滑空格应回退为移动拼音光标")

    pan.phase = .ended
    controller.perform(selector, with: pan)
  }

  func testNineKeySpellingTapDoesNotUseAnIndexFromThePreviousFrame() throws {
    InputSchemePreference.scheme = .nineKey
    TouchKeyLayoutStyle.mirrored = TouchKeyLayoutStyle(nineKey: .standard)
    XCTAssertTrue(MetasequoiaInputSessionBridge.updateSharedPreferences { doc in
      doc[TouchKeyLayoutStyle.nineKeyDocumentKey] = TouchNineKeyStyle.standard.rawValue
    })
    let (controller, proxy) = try makeController()
    defer { controller.viewWillDisappear(false); controller.viewDidDisappear(false) }
    controller.asynchronousInputEnabled = false
    controller.handleCharacter("6")
    let oldFrame = try XCTUnwrap(controller.visibleInputGeneration)
    let oldItem = try XCTUnwrap(controller.visibleTopBarNineKeySpellings.first)

    controller.asynchronousInputEnabled = true
    controller.handleCharacter("4")
    XCTAssertTrue(controller.hasPendingAsynchronousInput)
    XCTAssertEqual(controller.visibleInputGeneration, oldFrame)
    // 点击下标来自仍在屏幕上的 "6"；选择回调会同步排空 "4"。
    controller.chooseVisibleNineKeySpelling(at: UInt(oldItem.engineIndex))
    XCTAssertNotEqual(controller.visibleInputGeneration, oldFrame)
    XCTAssertEqual(controller.currentNineKeyPreedit, "64")
    XCTAssertNil(controller.lastChosenNineKeySpelling)
    XCTAssertTrue(proxy.insertions.isEmpty)

    let freshItem = try XCTUnwrap(controller.visibleTopBarNineKeySpellings.first)
    XCTAssertNotEqual(freshItem.title, oldItem.title)
    controller.chooseVisibleNineKeySpelling(at: UInt(freshItem.engineIndex))
    XCTAssertNotEqual(controller.currentNineKeyPreedit, "64", "新一帧的拼音仍可以正常点选")
  }

  func testNineKeySpellingPressCannotLockReplacementBeforeLift() throws {
    InputSchemePreference.scheme = .nineKey
    TouchKeyLayoutStyle.mirrored = TouchKeyLayoutStyle(nineKey: .iosNative)
    XCTAssertTrue(MetasequoiaInputSessionBridge.updateSharedPreferences { doc in
      doc[TouchKeyLayoutStyle.nineKeyDocumentKey] = TouchNineKeyStyle.iosNative.rawValue
    })
    let (controller, proxy) = try makeController()
    controller.asynchronousInputEnabled = false
    let bar = controller.nativeNineKeyTopSpellingBar
    func firstOption() throws -> UIButton {
      XCTAssertFalse(bar.isHidden)
      return try XCTUnwrap(nodes(bar).compactMap { $0 as? UIButton }.first { !$0.isHidden })
    }

    controller.handleCharacter("6")
    let button = try firstOption()
    let oldTitle = button.configuration?.title
    button.sendActions(for: .touchDown)
    controller.handleCharacter("4")
    XCTAssertTrue(button === (try firstOption()), "需要覆盖同一个控件被复用")
    XCTAssertNotEqual(button.configuration?.title, oldTitle)
    button.sendActions(for: .primaryActionTriggered)
    XCTAssertEqual(controller.currentNineKeyPreedit, "64", "不能锁定抬手时才出现的拼音")
    XCTAssertNil(controller.lastChosenNineKeySpelling)
    XCTAssertTrue(proxy.insertions.isEmpty)

    let fresh = try firstOption()
    fresh.sendActions(for: .touchDown)
    // 宿主已换输入框，但旧画面还没被换掉。单独验证文档身份，不靠候选列表刷新。
    proxy.documentIdentifier = UUID()
    XCTAssertEqual(controller.currentNineKeyPreedit, "64")
    fresh.sendActions(for: .primaryActionTriggered)
    XCTAssertEqual(controller.currentNineKeyPreedit, "64", "不能跨输入框沿用旧手势，即使拼音一样")

    let oldForNewTouch = try firstOption()
    oldForNewTouch.sendActions(for: .touchDown)
    oldForNewTouch.sendActions(for: .primaryActionTriggered)
    XCTAssertTrue(controller.currentNineKeyPreedit.isEmpty, "新手势也不能采用另一个输入框的拼音")
    XCTAssertTrue(proxy.insertions.isEmpty)

    controller.textDidChange(nil)
    controller.handleCharacter("6")
    controller.handleCharacter("4")
    let current = try firstOption()
    current.sendActions(for: .touchDown)
    current.sendActions(for: .primaryActionTriggered)
    XCTAssertEqual(controller.currentNineKeyPreedit, "ni", "新输入框的新组字仍能选拼音")
    controller.render(controller.discardComposition())
    controller.handleCharacter("6")
    controller.handleCharacter("4")
    let direct = try firstOption()
    direct.sendActions(for: .touchDown)
    direct.sendActions(for: .touchCancel)
    direct.sendActions(for: .primaryActionTriggered)
    XCTAssertEqual(controller.currentNineKeyPreedit, "ni", "读屏可以直接激活当前项")
  }

  func testNineKeySpaceSwipeSelectsCandidateAndSpellingButtonSwipeSwitchesSpellingsLeftAndRight() throws {
    InputSchemePreference.scheme = .nineKey
    TouchKeyLayoutStyle.mirrored = TouchKeyLayoutStyle(nineKey: .iosNative)
    XCTAssertTrue(MetasequoiaInputSessionBridge.updateSharedPreferences { doc in
      doc[TouchKeyLayoutStyle.nineKeyDocumentKey] = TouchNineKeyStyle.iosNative.rawValue
    })
    let (controller, proxy) = try makeController()
    let nativeView = try XCTUnwrap(nodes(controller.view).first { $0 is IOSNativeNineKeyView } as? IOSNativeNineKeyView)

    // 九键输入 6(MNO) + 4(GHI) 产生多个候选拼音（如 ni / mi / ...）和多个候选词
    try XCTUnwrap(nativeView.digitButtons[6]).sendActions(for: .primaryActionTriggered)
    try XCTUnwrap(nativeView.digitButtons[4]).sendActions(for: .primaryActionTriggered)
    controller.view.layoutIfNeeded()

    let spellingButton = nativeView.spellingToggleButton
    XCTAssertTrue(
      spellingButton.gestureRecognizers?.contains { $0.name == "nineKeySpellingPan" } == true,
      "原生九键「选拼音」按钮应已挂载横向滑动切拼音手势"
    )

    // 1. 左右滑动「选拼音」按钮切换候选拼音
    let spellingPan = SimulatedPan()
    spellingPan.name = "nineKeySpellingPan"
    spellingButton.addGestureRecognizer(spellingPan)
    let spellingSelector = NSSelectorFromString("handleNineKeySpellingPan:")
    XCTAssertTrue(controller.responds(to: spellingSelector))
    XCTAssertTrue(controller.gestureRecognizerShouldBegin(spellingPan))

    spellingPan.phase = .began
    spellingPan.position = 0
    spellingPan.velocityX = 240
    controller.perform(spellingSelector, with: spellingPan)

    // 右滑 1 步选中第 1 个拼音
    spellingPan.phase = .changed
    spellingPan.position = 24
    controller.perform(spellingSelector, with: spellingPan)
    let firstSpellingTitle = spellingButton.accessibilityLabel

    // 继续右滑 1 步切到第 2 个拼音
    spellingPan.phase = .changed
    spellingPan.position = 48
    controller.perform(spellingSelector, with: spellingPan)
    let secondSpellingTitle = spellingButton.accessibilityLabel
    XCTAssertNotEqual(firstSpellingTitle, secondSpellingTitle, "向右滑「选拼音」应切换到下一个候选拼音")

    // 向左滑 1 步退回第 1 个拼音
    spellingPan.phase = .changed
    spellingPan.position = 24
    controller.perform(spellingSelector, with: spellingPan)
    XCTAssertEqual(spellingButton.accessibilityLabel, firstSpellingTitle, "向左滑「选拼音」应回退到上一个候选拼音")

    // 松手还原按钮标题
    spellingPan.phase = .ended
    controller.perform(spellingSelector, with: spellingPan)
    XCTAssertEqual(spellingButton.accessibilityLabel, "选择拼音", "松手后「选拼音」按钮无障碍标题应还原")

    // 2. 九键下左右滑空格切换候选词，松手保持高亮，轻点空格上屏所选词
    controller.view.layoutIfNeeded()
    let chips = candidateButtons(in: controller)
    XCTAssertGreaterThanOrEqual(chips.count, 2, "九键组字后应有至少 2 个候选词")
    let secondWord = try XCTUnwrap(candidateWord(of: chips[1]))

    let spaceButton = nativeView.spaceButton
    let spacePan = SimulatedPan()
    spacePan.name = "spaceCursorPan"
    spaceButton.addGestureRecognizer(spacePan)
    let spaceSelector = NSSelectorFromString("handleSpacePan:")

    spacePan.phase = .began
    spacePan.position = 0
    spacePan.velocityX = 240
    controller.perform(spaceSelector, with: spacePan)
    XCTAssertEqual(spaceButton.accessibilityLabel, "选候选词")

    spacePan.phase = .changed
    spacePan.position = 28
    controller.perform(spaceSelector, with: spacePan)
    XCTAssertTrue(chips[1].accessibilityTraits.contains(.selected), "九键滑空格后第 2 个候选词应高亮")

    spacePan.phase = .ended
    controller.perform(spaceSelector, with: spacePan)
    XCTAssertEqual(spaceButton.accessibilityLabel, "空格", "松手后九键空格标题应还原")
    XCTAssertTrue(proxy.insertions.isEmpty, "松手不直接上屏")

    spaceButton.sendActions(for: .primaryActionTriggered)
    XCTAssertEqual(proxy.insertions, [secondWord], "九键轻点空格应上屏刚才滑选的第 2 个候选词")
  }

  func testStandardNineKeySpaceSwipeCancellationRestoresOnlyThePreviousCompletedSelection() throws {
    try verifyNineKeySpaceSwipeCancellation(style: .standard)
  }

  func testNativeNineKeySpaceSwipeCancellationRestoresOnlyThePreviousCompletedSelection() throws {
    try verifyNineKeySpaceSwipeCancellation(style: .iosNative)
  }

  private func verifyNineKeySpaceSwipeCancellation(style: TouchNineKeyStyle) throws {
    InputSchemePreference.scheme = .nineKey
    TouchKeyLayoutStyle.mirrored = TouchKeyLayoutStyle(nineKey: style)
    XCTAssertTrue(MetasequoiaInputSessionBridge.updateSharedPreferences {
      $0[TouchKeyLayoutStyle.nineKeyDocumentKey] = style.rawValue
    })
    let (controller, proxy) = try makeController()
    XCTAssertEqual(controller.activeKeyLayoutStyle.nineKey, style)
    func tap(_ digits: String) throws {
      for digit in digits {
        try XCTUnwrap(controller.nineKeyTapDigitButton(for: String(digit))).sendActions(for: .primaryActionTriggered)
      }
      controller.view.layoutIfNeeded()
    }
    let identifier = style == .iosNative ? "iosNativeNineKeySpace" : "spaceKey"
    let space = try XCTUnwrap(nodes(controller.view).compactMap { $0 as? UIButton }.first {
      $0.accessibilityIdentifier == identifier && sequence(first: $0 as UIView, next: \.superview).allSatisfy { !$0.isHidden }
    })
    let pan = SimulatedPan()
    pan.name = "spaceCursorPan"
    space.addGestureRecognizer(pan)
    func act(_ state: UIGestureRecognizer.State, _ position: CGFloat) {
      pan.phase = state
      pan.position = position
      controller.handleSpacePan(pan)
    }
    for baseline in [nil, 1] as [Int?] {
      for nextInput in [false, true] {
        controller.render(controller.discardComposition())
        try tap("64")
        XCTAssertGreaterThanOrEqual(controller.activeStripCandidateCount, 3)
        let writesBefore = proxy.insertions.count
        if baseline != nil {
          act(.began, 0); act(.changed, 28); act(.ended, 28)
        }
        XCTAssertEqual(controller.spaceHighlightedCandidateIndex, baseline)
        act(.began, 0); act(.changed, 28)
        XCTAssertEqual(controller.spaceHighlightedCandidateIndex, (baseline ?? 0) + 1)
        if nextInput { try tap("4") }
        act(.cancelled, 28)
        let expectedIndex = nextInput ? nil : baseline
        XCTAssertFalse(controller.spaceCandidateSwipe.isActive)
        XCTAssertEqual(controller.spaceHighlightedCandidateIndex, expectedIndex)
        XCTAssertEqual(proxy.insertions.count, writesBefore)
        let expected = controller.visibleCandidates[expectedIndex ?? 0]
        space.sendActions(for: .primaryActionTriggered)
        XCTAssertEqual(Array(proxy.insertions.dropFirst(writesBefore)), [expected])
      }
    }
  }

  func testNineKeySpellingButtonSwipesEvenWhenSpaceSwipeDisabledAndTapConfirmsOnlyMultiSyllable() throws {
    KeyboardLayoutPreference.spaceSwipeCandidate = false
    InputSchemePreference.scheme = .nineKey
    TouchKeyLayoutStyle.mirrored = TouchKeyLayoutStyle(nineKey: .iosNative)
    XCTAssertTrue(MetasequoiaInputSessionBridge.updateSharedPreferences { doc in
      doc[TouchKeyLayoutStyle.nineKeyDocumentKey] = TouchNineKeyStyle.iosNative.rawValue
    })
    let (controller, _) = try makeController()
    let nativeView = try XCTUnwrap(nodes(controller.view).first { $0 is IOSNativeNineKeyView } as? IOSNativeNineKeyView)
    let spellingButton = nativeView.spellingToggleButton
    let topSpellingBar = try XCTUnwrap(nodes(controller.view).first { $0.accessibilityIdentifier == "iosNativeNineKeyTopSpellingBar" })
    let lockedBubble = try XCTUnwrap(nodes(topSpellingBar).first { $0.accessibilityIdentifier == "iosNativeNineKeyTopSpellingBar_lockedPrefixBubble" })
    let lockedLabel = try XCTUnwrap(nodes(topSpellingBar).first { $0.accessibilityIdentifier == "iosNativeNineKeyTopSpellingBar_readingPrefix" } as? UILabel)

    // 1. 单音节 64：关闭空格滑选开关后，「选拼音」仍支持左右滑切拼音；但轻点「选拼音」不应锁定收起拼音条
    for d in [6, 4] {
      try XCTUnwrap(nativeView.digitButtons[d]).sendActions(for: .primaryActionTriggered)
    }
    controller.view.layoutIfNeeded()
    let spellingPan = SimulatedPan()
    spellingPan.name = "nineKeySpellingPan"
    spellingButton.addGestureRecognizer(spellingPan)
    let spellingSelector = NSSelectorFromString("handleNineKeySpellingPan:")
    XCTAssertTrue(controller.gestureRecognizerShouldBegin(spellingPan), "关闭空格滑选候选词开关后，九键「选拼音」仍应支持滑动切拼音")

    spellingPan.phase = .began; spellingPan.position = 0; spellingPan.velocityX = 240
    controller.perform(spellingSelector, with: spellingPan)
    spellingPan.phase = .changed; spellingPan.position = 48
    controller.perform(spellingSelector, with: spellingPan)
    spellingPan.phase = .ended
    controller.perform(spellingSelector, with: spellingPan)
    controller.view.layoutIfNeeded()

    // 单音节下点按「选拼音」不锁定进气泡
    spellingButton.sendActions(for: .primaryActionTriggered)
    controller.view.layoutIfNeeded()
    XCTAssertTrue(lockedBubble.isHidden, "单音节 64 点击「选拼音」不应误锁定进入气泡")

    // 清空上一轮单音节组字（避免把 64 的浏览态带进下一轮），从头输入多音节 64426
    try button("iosNativeNineKeyMiddle", in: controller).sendActions(for: .primaryActionTriggered)
    controller.view.layoutIfNeeded()

    // 2. 输入多音节 64426：先滑动切到第 2 个候选拼音，再轻点「选拼音」确认锁定并切到下一音节
    for d in [6, 4, 4, 2, 6] {
      try XCTUnwrap(nativeView.digitButtons[d]).sendActions(for: .primaryActionTriggered)
    }
    controller.view.layoutIfNeeded()
    XCTAssertTrue(lockedBubble.isHidden, "刚输入多音节 64426 时气泡应隐藏")

    spellingPan.phase = .began; spellingPan.position = 0; spellingPan.velocityX = 240
    controller.perform(spellingSelector, with: spellingPan)
    spellingPan.phase = .changed; spellingPan.position = 24
    controller.perform(spellingSelector, with: spellingPan)
    spellingPan.phase = .changed; spellingPan.position = 48
    controller.perform(spellingSelector, with: spellingPan)
    let browsedTitle = try XCTUnwrap(spellingButton.accessibilityLabel)
    spellingPan.phase = .ended
    controller.perform(spellingSelector, with: spellingPan)
    controller.view.layoutIfNeeded()
    XCTAssertTrue(lockedBubble.isHidden, "滑动原地浏览阶段不应提前锁定气泡")

    // 多音节时点击「选拼音」确认当前滑选拼音
    spellingButton.sendActions(for: .primaryActionTriggered)
    controller.view.layoutIfNeeded()
    XCTAssertFalse(lockedBubble.isHidden, "多音节点击「选拼音」应正式锁定当前候选拼音进入气泡")
    XCTAssertEqual(lockedLabel.text, browsedTitle, "锁定气泡应显示刚才滑选确认的音节")

    // 锁定首音节后，顶栏应切换出剩余 426 的候选拼音（如 hao/gao）
    let remainingTitles = nodes(topSpellingBar)
      .compactMap { $0 as? UIButton }
      .filter { !$0.isHidden }
      .compactMap { $0.configuration?.title }
    XCTAssertFalse(remainingTitles.isEmpty, "确认锁定首音节后顶栏应切到下一音节候选拼音")
    XCTAssertTrue(remainingTitles.contains { $0 == "hao" || $0 == "gao" || $0 == "han" }, "剩余 426 应展示对应音节：\(remainingTitles)")

    // 此时仅剩最后单音节 426，再次点击「选拼音」不应再把最后单音节锁进气泡隐藏拼音条
    spellingButton.sendActions(for: .primaryActionTriggered)
    controller.view.layoutIfNeeded()
    XCTAssertEqual(lockedLabel.text, browsedTitle, "最后单音节点击「选拼音」不应继续追加锁定")

    // 3. 验证多音节不先滑选、直接点击「选拼音」也能锁定当前首选音节并切到下一音节
    try button("iosNativeNineKeyMiddle", in: controller).sendActions(for: .primaryActionTriggered)
    controller.view.layoutIfNeeded()
    for d in [6, 4, 4, 2, 6] {
      try XCTUnwrap(nativeView.digitButtons[d]).sendActions(for: .primaryActionTriggered)
    }
    controller.view.layoutIfNeeded()
    spellingButton.sendActions(for: .primaryActionTriggered)
    controller.view.layoutIfNeeded()
    XCTAssertFalse(lockedBubble.isHidden, "多音节直接点击「选拼音」应确认锁定当前首选首段音节")
    XCTAssertEqual(lockedLabel.text, "ni", "64426 直接点击「选拼音」应锁定首选首段 ni")
  }

  // MARK: - 测试辅助

  private final class RecordingProxy: NSObject, UITextDocumentProxy {
    var documentIdentifier = UUID()
    var insertions: [String] = []
    var offsets: [Int] = []
    var documentContextBeforeInput: String? { insertions.joined() }
    var documentContextAfterInput: String? { nil }
    var selectedText: String? { nil }
    var documentInputMode: UITextInputMode? { nil }
    var hasText: Bool { !insertions.isEmpty }
    func insertText(_ text: String) { insertions.append(text) }
    func deleteBackward() {
      if !insertions.isEmpty { insertions.removeLast() }
    }
    func adjustTextPosition(byCharacterOffset offset: Int) { offsets.append(offset) }
    func setMarkedText(_ text: String, selectedRange: NSRange) {}
    func unmarkText() {}
  }

  private final class SimulatedPan: UIPanGestureRecognizer {
    var phase: UIGestureRecognizer.State = .possible
    var position: CGFloat = 0
    var velocityX: CGFloat = 240
    override var state: UIGestureRecognizer.State {
      get { phase }
      set { phase = newValue }
    }
    override func translation(in view: UIView?) -> CGPoint { CGPoint(x: position, y: 0) }
    override func velocity(in view: UIView?) -> CGPoint { CGPoint(x: velocityX, y: 0) }
  }

  private func makeController() throws -> (KeyboardViewController, RecordingProxy) {
    let proxy = RecordingProxy()
    let selector = #selector(getter: UIInputViewController.textDocumentProxy)
    let inherited = try XCTUnwrap(class_getInstanceMethod(UIInputViewController.self, selector))
    let original = method_getImplementation(inherited)
    let block: @convention(block) (AnyObject) -> AnyObject = { _ in proxy }
    let replacement = imp_implementationWithBlock(block)
    if !class_addMethod(KeyboardViewController.self, selector, replacement, method_getTypeEncoding(inherited)) {
      method_setImplementation(try XCTUnwrap(class_getInstanceMethod(KeyboardViewController.self, selector)), replacement)
    }
    addTeardownBlock {
      if let method = class_getInstanceMethod(KeyboardViewController.self, selector) {
        method_setImplementation(method, original)
      }
      imp_removeBlock(replacement)
    }
    let controller = KeyboardViewController()
    controller.loadViewIfNeeded()
    controller.view.frame = CGRect(x: 0, y: 0, width: 390, height: KeyboardViewController.defaultKeyboardHeight)
    controller.viewWillAppear(false)
    controller.view.layoutIfNeeded()
    addTeardownBlock { controller.viewDidDisappear(false) }
    return (controller, proxy)
  }

  private func nodes(_ root: UIView) -> [UIView] {
    [root] + root.subviews.flatMap(nodes)
  }

  private func button(_ identifier: String, in controller: KeyboardViewController) throws -> UIButton {
    try XCTUnwrap(
      nodes(controller.view).first { $0.accessibilityIdentifier == identifier } as? UIButton,
      "未找到按钮 \(identifier)"
    )
  }

  private func tapLetter(_ letter: String, in controller: KeyboardViewController) throws {
    let expected = "字母 \(letter.uppercased())"
    let target = try XCTUnwrap(
      nodes(controller.view).first { view in
        guard let button = view as? UIButton, !button.isHidden else { return false }
        return button.accessibilityLabel == expected
      } as? UIButton,
      "未找到字母键 \(letter)"
    )
    target.sendActions(for: .primaryActionTriggered)
  }

  private func candidateButtons(in controller: KeyboardViewController) -> [UIButton] {
    nodes(controller.view).compactMap { view -> (Int, UIButton)? in
      guard let button = view as? UIButton, !button.isHidden,
            let id = button.accessibilityIdentifier, id.hasPrefix("candidate-"),
            let idx = Int(id.dropFirst("candidate-".count)) else { return nil }
      return (idx, button)
    }
    .sorted { $0.0 < $1.0 }
    .map(\.1)
  }

  private func candidateWord(of button: UIButton) -> String? {
    if let title = button.configuration?.title, !title.isEmpty { return title }
    if let attr = button.configuration?.attributedTitle { return String(attr.characters) }
    return button.title(for: .normal)
  }
}
