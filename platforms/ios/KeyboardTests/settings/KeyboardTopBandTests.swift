import UIKit
import XCTest

/// iOS 26/27 顶部 17 pt 系统带探测、开机作用域宿主缓存、自尺寸根视图、背景负偏移裁切、首帧事务锁与 `heightNudge` 兜底修复的完整行为单测。
@MainActor
final class KeyboardTopBandTests: XCTestCase {

  func testHeightTraceDistinguishesControllerReuseFromAReplacement() {
    let first = KeyboardTopBandCoordinator(controller: UIViewController())
    let second = KeyboardTopBandCoordinator(controller: UIViewController())
    let firstNumber = first.validationControllerNumber
    XCTAssertNotEqual(firstNumber, second.validationControllerNumber)
    first.syncHostStripBeforeLayout()
    XCTAssertEqual(first.validationPresentation, 1)
    first.handleViewWillDisappear()
    first.syncHostStripBeforeLayout()
    XCTAssertEqual(first.validationPresentation, 2)
    XCTAssertEqual(second.validationPresentation, 0)
    XCTAssertEqual(first.validationControllerNumber, firstNumber)
  }

  // MARK: - 1. KeyboardInputView 自尺寸锁高与零泄漏契约

  func testKeyboardInputViewLocksSelfSizingHeightWhileStayingPlainUIView() {
    let view = KeyboardInputView()
    XCTAssertFalse(view is UIInputView, "根视图必须保持普通 UIView 以防回归 #10944 内存泄漏")
    XCTAssertFalse(view.clipsToBounds, "根视图不可开启 clipsToBounds，以免裁掉第一排按键放大气泡")

    view.targetKeyboardHeight = 283.5
    XCTAssertEqual(view.intrinsicContentSize.width, UIView.noIntrinsicMetric)
    XCTAssertEqual(view.intrinsicContentSize.height, 283.5, accuracy: 0.01)

    let fittedCompressed = view.systemLayoutSizeFitting(UIView.layoutFittingCompressedSize)
    XCTAssertEqual(fittedCompressed.height, 283.5, accuracy: 0.01)

    let fittedPriority = view.systemLayoutSizeFitting(
      CGSize(width: 440, height: 100),
      withHorizontalFittingPriority: .required,
      verticalFittingPriority: .fittingSizeLevel
    )
    XCTAssertEqual(fittedPriority.height, 283.5, accuracy: 0.01)
  }

  // MARK: - 2. KeyboardTopBandClassifier 几何分类器

  func testNormalizedBaseBottomPaddingSubtractsTopStripFrom75PtDeviceBaseline() {
    XCTAssertEqual(KeyboardTopBandClassifier.normalizedBaseBottomPadding(rawDeviceBottomPadding: 75.0), 58.0, accuracy: 0.01)
    XCTAssertEqual(KeyboardTopBandClassifier.normalizedBaseBottomPadding(rawDeviceBottomPadding: 75.2), 58.2, accuracy: 0.01)
    XCTAssertEqual(KeyboardTopBandClassifier.normalizedBaseBottomPadding(rawDeviceBottomPadding: 34.0), 34.0, accuracy: 0.01)
    XCTAssertEqual(KeyboardTopBandClassifier.normalizedBaseBottomPadding(rawDeviceBottomPadding: 0), 58.0, accuracy: 0.01)
    XCTAssertEqual(KeyboardTopBandClassifier.normalizedBaseBottomPadding(rawDeviceBottomPadding: .nan), 58.0, accuracy: 0.01)
  }

  func testObservedHostShellChangesWithoutAnExtensionHeightChange() {
    let viewport = CGSize(width: 440, height: 956)
    func classify(_ shellHeight: CGFloat) -> KeyboardTopBandDecision {
      KeyboardTopBandClassifier.classifySteadyState(
        keyboardPosition: CGRect(x: 0, y: viewport.height - shellHeight, width: viewport.width, height: shellHeight),
        extensionViewHeight: 284,
        viewportSize: viewport,
        rawDeviceBottomPadding: 75
      )
    }
    // On-device arbiter readings while the extension stayed at 284 pt:
    // 342 = 284 + 58; 359 = 284 + 58 + 17.
    XCTAssertEqual(classify(342), .unpadded)
    XCTAssertEqual(classify(359), .padded)
    // An additional 17 pt outside that known shell must not become a keyboard-layout update.
    XCTAssertEqual(classify(376), .inconclusive)
  }

  func testEarlyClassifierDistinguishesZeroAndSeventeenPointEmptyStripBeforeViewSettles() {
    let viewport = CGSize(width: 440, height: 956)

    // 规则 1：系统刚建壳、扩展高度尚未上报时，0 pt 判无死区，17 pt 判带 17 pt 顶部系统带，中间噪声忽略。
    XCTAssertEqual(
      KeyboardTopBandClassifier.classifyEarly(
        keyboardPosition: CGRect(x: 0, y: 956, width: 440, height: 0),
        viewportSize: viewport,
        rawDeviceBottomPadding: 75.0,
        lastKnownHeight: nil,
        expectedHeights: [296.5, 283.5]
      ),
      .unpadded
    )
    XCTAssertEqual(
      KeyboardTopBandClassifier.classifyEarly(
        keyboardPosition: CGRect(x: 0, y: 939, width: 440, height: 17.0),
        viewportSize: viewport,
        rawDeviceBottomPadding: 75.0,
        lastKnownHeight: nil,
        expectedHeights: [296.5, 283.5]
      ),
      .padded
    )
    XCTAssertEqual(
      KeyboardTopBandClassifier.classifyEarly(
        keyboardPosition: CGRect(x: 0, y: 946, width: 440, height: 10.0),
        viewportSize: viewport,
        rawDeviceBottomPadding: 75.0,
        lastKnownHeight: nil,
        expectedHeights: [296.5, 283.5]
      ),
      .inconclusive
    )

    // 规则 2/3：已有完整键盘高度（283.5 + 58 + 17 = 358.5），即便是 13 pt 实际扣减量也能精确判为 `.padded`。
    XCTAssertEqual(
      KeyboardTopBandClassifier.classifyEarly(
        keyboardPosition: CGRect(x: 0, y: 956 - 358.5, width: 440, height: 358.5),
        viewportSize: viewport,
        rawDeviceBottomPadding: 75.0,
        lastKnownHeight: 283.5,
        expectedHeights: [296.5, 283.5]
      ),
      .padded
    )

    // 浮动或未贴底外框必须忽略。
    XCTAssertEqual(
      KeyboardTopBandClassifier.classifyEarly(
        keyboardPosition: CGRect(x: 20, y: 939, width: 400, height: 17.0),
        viewportSize: viewport,
        rawDeviceBottomPadding: 75.0,
        lastKnownHeight: nil,
        expectedHeights: [296.5, 283.5]
      ),
      .inconclusive
    )
  }

  func testSteadyStateClassifierHandlesPaddedUnpaddedAndCustomAccessoryViews() {
    let viewport = CGSize(width: 440, height: 956)

    // 无顶部带：gap = 354.5 - 296.5 = 58.0 == baseBottomPad
    XCTAssertEqual(
      KeyboardTopBandClassifier.classifySteadyState(
        keyboardPosition: CGRect(x: 0, y: 956 - 354.5, width: 440, height: 354.5),
        extensionViewHeight: 296.5,
        viewportSize: viewport,
        rawDeviceBottomPadding: 75.0
      ),
      .unpadded
    )

    // 带 17 pt 顶部带：gap = 358.5 - 283.5 = 75.0 == baseBottomPad + 17
    XCTAssertEqual(
      KeyboardTopBandClassifier.classifySteadyState(
        keyboardPosition: CGRect(x: 0, y: 956 - 358.5, width: 440, height: 358.5),
        extensionViewHeight: 283.5,
        viewportSize: viewport,
        rawDeviceBottomPadding: 75.0
      ),
      .padded
    )

    // 宿主自定义 44 pt inputAccessoryView：gap = 102.0，不属于 58 或 75，必须返回 `.inconclusive` 防误判。
    XCTAssertEqual(
      KeyboardTopBandClassifier.classifySteadyState(
        keyboardPosition: CGRect(x: 0, y: 956 - 398.5, width: 440, height: 398.5),
        extensionViewHeight: 296.5,
        viewportSize: viewport,
        rawDeviceBottomPadding: 75.0
      ),
      .inconclusive
    )
  }

  // MARK: - 3. KeyboardTopBandHostStore 开机作用域缓存

  func testHostStorePersistsWithinSameBootInvalidatesAfterRebootAndCapsAt48PIDs() {
    let suiteName = "KeyboardTopBandTests.\(UUID().uuidString)"
    guard let defaults = UserDefaults(suiteName: suiteName) else {
      return XCTFail("无法创建隔离测试 UserDefaults")
    }
    defer { defaults.removePersistentDomain(forName: suiteName) }

    var fakeBootTime: TimeInterval = 1_760_000_000.0
    let store1 = KeyboardTopBandHostStore(defaults: defaults, bootTimeProvider: { fakeBootTime })
    XCTAssertNil(store1.knownStripHeight(for: 1001))

    XCTAssertTrue(store1.record(hostPID: 1001, padded: true))
    XCTAssertTrue(store1.record(hostPID: 1002, padded: false))
    XCTAssertEqual(store1.knownStripHeight(for: 1001), 17.0)
    XCTAssertEqual(store1.knownStripHeight(for: 1002), 0.0)

    // 同一次开机周期重新构造 store，应同时命中 padded（1001）与 unpadded（1002）持久化缓存，避免进程重启后退回 6 pt 兜底。
    fakeBootTime += 5.0
    let store2 = KeyboardTopBandHostStore(defaults: defaults, bootTimeProvider: { fakeBootTime })
    XCTAssertEqual(store2.knownStripHeight(for: 1001), 17.0)
    XCTAssertEqual(store2.knownStripHeight(for: 1002), 0.0)

    // 纠正 1001 为 unpadded：应从 padded 列表移入 unpadded 列表且持久化后仍为 0。
    XCTAssertTrue(store2.record(hostPID: 1001, padded: false))
    XCTAssertEqual(store2.knownStripHeight(for: 1001), 0.0)
    XCTAssertFalse(store2.isPadded(1001))

    // 写入 55 个 PID，仅保留最近 48 个。
    for pid: Int32 in 2001...2055 {
      store2.record(hostPID: pid, padded: true)
    }
    let store3 = KeyboardTopBandHostStore(defaults: defaults, bootTimeProvider: { fakeBootTime })
    XCTAssertNil(store3.knownStripHeight(for: 2001), "超出 48 上限的最旧 PID 应被淘汰")
    XCTAssertEqual(store3.knownStripHeight(for: 2055), 17.0)
    XCTAssertEqual(store3.knownStripHeight(for: 1001), 0.0)

    // 模拟设备重启（boottime 变化 >= 30s）：旧 PID 缓存（含 padded 与 unpadded）自动清空。
    fakeBootTime += 120.0
    let storeAfterReboot = KeyboardTopBandHostStore(defaults: defaults, bootTimeProvider: { fakeBootTime })
    XCTAssertNil(storeAfterReboot.knownStripHeight(for: 1001))
    XCTAssertNil(storeAfterReboot.knownStripHeight(for: 1002))
    XCTAssertNil(storeAfterReboot.knownStripHeight(for: 2055), "重启后旧 PID 缓存必须作废")

    // 模拟旧版无 version 字段的遗留缓存（即使 boottime 一致也必须自动清空，防止残留旧版误判的 unpadded 记录）。
    defaults.set(
      [
        "boot": fakeBootTime,
        "padded": [NSNumber(value: 4001)],
        "unpadded": [NSNumber(value: 4002)],
      ],
      forKey: KeyboardTopBandHostStore.storageKey
    )
    let storeFromLegacyPayload = KeyboardTopBandHostStore(defaults: defaults, bootTimeProvider: { fakeBootTime })
    XCTAssertNil(storeFromLegacyPayload.knownStripHeight(for: 4001))
    XCTAssertNil(storeFromLegacyPayload.knownStripHeight(for: 4002), "旧版无版本号缓存必须在首次读取时作废")
    XCTAssertNil(defaults.dictionary(forKey: KeyboardTopBandHostStore.storageKey))

    // 待返回核验与最近高度记录。
    storeAfterReboot.recordLastRequestedHeight(283.5, for: 3001, sequence: 7)
    XCTAssertEqual(storeAfterReboot.lastRequestedHeight(for: 3001)?.height, 283.5)
    storeAfterReboot.markPendingReturn(for: 3001, sequence: 9)
    XCTAssertEqual(storeAfterReboot.consumePendingReturn(for: 3001), 9)
    XCTAssertNil(storeAfterReboot.consumePendingReturn(for: 3001))
  }

  // MARK: - 4. KeyboardFirstFrameHold 首帧事务锁

  func testFirstFrameHoldBalancesBeginAndCommitExactlyOnce() {
    var beginCount = 0
    var commitCount = 0
    var onCommit: (() -> Void)?
    let hold = KeyboardFirstFrameHold(
      safetyTimeout: 0.05,
      transactionBegin: { beginCount += 1 },
      transactionCommitAndFlush: {
        commitCount += 1
        onCommit?()
      }
    )

    hold.begin()
    hold.begin()
    XCTAssertTrue(hold.isHolding)
    XCTAssertEqual(beginCount, 1, "重复 begin 不可叠加多余的 CATransaction.begin()")
    XCTAssertEqual(commitCount, 0)

    hold.releaseIfNeeded()
    hold.releaseIfNeeded()
    XCTAssertFalse(hold.isHolding)
    XCTAssertEqual(commitCount, 1, "重复释放必须幂等且只 commit 一次")

    // 异步主队列自动释放路径。
    let autoReleased = expectation(description: "firstFrameHold async release")
    onCommit = {
      if commitCount == 2 {
        autoReleased.fulfill()
      }
    }
    hold.begin()
    XCTAssertEqual(beginCount, 2)
    wait(for: [autoReleased], timeout: 2.0)
    XCTAssertFalse(hold.isHolding)
    XCTAssertEqual(commitCount, 2)
  }

  func testFirstFrameHoldTracksElapsedDurationUntilReleased() {
    var now: TimeInterval = 200.0
    let hold = KeyboardFirstFrameHold(
      safetyTimeout: 0.2,
      nowProvider: { now },
      transactionBegin: {},
      transactionCommitAndFlush: {}
    )

    hold.begin()
    now += 0.024
    XCTAssertEqual(hold.currentOrLastHoldDurationMs, 24)
    XCTAssertFalse(hold.lastHoldTimedOut)

    now += 0.012
    hold.releaseIfNeeded()
    XCTAssertFalse(hold.isHolding)
    XCTAssertEqual(hold.lastHoldDurationMs, 36)
    XCTAssertEqual(hold.currentOrLastHoldDurationMs, 36)
    XCTAssertFalse(hold.lastHoldTimedOut)
  }

  // MARK: - 5. KeyboardHeightGuard 四档巡检与 1 pt heightNudge

  func testCoordinatorDoesNotRepairFullscreenHostPlaceholder() {
    let vc = UIViewController()
    vc.loadViewIfNeeded()
    let viewport = UIScreen.main.bounds.size
    vc.view.frame = CGRect(origin: .zero, size: CGSize(
      width: min(viewport.width, viewport.height), height: max(viewport.width, viewport.height)
    ))
    let coordinator = KeyboardTopBandCoordinator(controller: vc)
    coordinator.isPresented = { true }
    coordinator.currentRequestedHeight = { 283.5 }
    var appliedNudges: [CGFloat] = []
    coordinator.onApplyHeightNudge = { appliedNudges.append($0) }
    defer { coordinator.heightGuard.cancel() }

    coordinator.heightGuard.performCheck()
    XCTAssertTrue(appliedNudges.isEmpty, "全屏挂载占位尺寸不是真实的键盘高度")
    XCTAssertEqual(coordinator.heightGuard.repairCount, 0)

    vc.view.frame.size.height = 260
    coordinator.heightGuard.performCheck()
    XCTAssertEqual(appliedNudges, [1.0], "真实的小尺寸失配仍可走修复")
    XCTAssertEqual(coordinator.heightGuard.repairCount, 1)
  }

  func testHeightGuardAppliesAndRevertsNudgeAndRespectsRepairLimitAndTransition() {
    var now: TimeInterval = 100.0
    var actualHeight: CGFloat = 260.0
    let expectedHeight: CGFloat = 283.5
    var transitioning = false
    var appliedNudges: [CGFloat] = []

    let guardHelper = KeyboardHeightGuard(
      checkDelays: [0.02],
      nudgeAmount: 1.0,
      nudgeDuration: 0.03,
      maxRepairs: 2,
      nowProvider: { now }
    )
    guardHelper.isActive = { true }
    guardHelper.isTransitioningSize = { transitioning }
    guardHelper.currentActualHeight = { actualHeight }
    guardHelper.currentExpectedHeight = { expectedHeight }
    guardHelper.onApplyNudge = { appliedNudges.append($0) }

    // 转屏过渡期内不触发微调。
    transitioning = true
    guardHelper.performCheck()
    XCTAssertEqual(appliedNudges, [])
    XCTAssertEqual(guardHelper.repairCount, 0)

    // 正常失配时施加 +1 pt，并在 nudgeDuration 后自动归零。
    transitioning = false
    var onRevert: (() -> Void)?
    guardHelper.onApplyNudge = { nudge in
      appliedNudges.append(nudge)
      if nudge == 0 { onRevert?() }
    }

    let firstRevert = expectation(description: "first nudge revert")
    onRevert = { firstRevert.fulfill() }
    guardHelper.performCheck()
    XCTAssertEqual(guardHelper.repairCount, 1)
    XCTAssertEqual(guardHelper.heightNudge, 1.0, accuracy: 0.01)
    XCTAssertEqual(appliedNudges, [1.0])

    wait(for: [firstRevert], timeout: 2.0)
    XCTAssertEqual(guardHelper.heightNudge, 0.0, accuracy: 0.01)
    XCTAssertEqual(appliedNudges, [1.0, 0.0])

    // 越过静默期后继续失配，最多修复 maxRepairs（2）次。
    now += 1.0
    let secondRevert = expectation(description: "second nudge revert")
    onRevert = { secondRevert.fulfill() }
    guardHelper.performCheck()
    XCTAssertEqual(guardHelper.repairCount, 2)
    wait(for: [secondRevert], timeout: 2.0)
    onRevert = nil
    now += 1.0
    guardHelper.performCheck()
    XCTAssertEqual(guardHelper.repairCount, 2, "超过上限后不可继续震荡微调")

    // 高度已吻合时 `scheduleChecks` 立即收敛。
    actualHeight = expectedHeight
    guardHelper.scheduleChecks()
    let deadline = Date().addingTimeInterval(2.0)
    while guardHelper.isChecking && Date() < deadline {
      RunLoop.main.run(until: Date().addingTimeInterval(0.01))
    }
    XCTAssertFalse(guardHelper.isChecking)
    XCTAssertEqual(guardHelper.repairCount, 0)
    guardHelper.cancel()
  }

  func testHeightGuardRevertsPendingNudgeEvenAfterReschedule() {
    var actualHeight: CGFloat = 260.0
    let expectedHeight: CGFloat = 283.5
    var appliedNudges: [CGFloat] = []

    let guardHelper = KeyboardHeightGuard(
      checkDelays: [0.08],
      nudgeAmount: 1.0,
      nudgeDuration: 0.03,
      maxRepairs: 2
    )
    guardHelper.isActive = { true }
    guardHelper.isTransitioningSize = { false }
    guardHelper.currentActualHeight = { actualHeight }
    guardHelper.currentExpectedHeight = { expectedHeight }

    let reverted = expectation(description: "pending nudge still reverts after reschedule")
    guardHelper.onApplyNudge = { nudge in
      appliedNudges.append(nudge)
      if nudge == 0 {
        reverted.fulfill()
      }
    }

    guardHelper.performCheck()
    XCTAssertEqual(guardHelper.heightNudge, 1.0, accuracy: 0.01)

    // 模拟宿主在微调尚未归零前重新触发巡检，`scheduleChecks()` 不可作废待执行的归零回调。
    actualHeight = expectedHeight
    guardHelper.scheduleChecks()
    wait(for: [reverted], timeout: 2.0)
    XCTAssertEqual(guardHelper.heightNudge, 0.0, accuracy: 0.01)
    XCTAssertEqual(appliedNudges, [1.0, 0.0])
    guardHelper.cancel()
  }

  // MARK: - 6. KeyboardViewController 负偏移背景与自尺寸同步集成

  func testInitialHeightUsesSharedDocumentBeforeReload() throws {
    let state = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let defaults = KeyboardFeedbackPreference.defaults
    let keys = [KeyboardLayoutPreference.heightAdjustmentKey, KeyboardLayoutPreference.keySpacingKey,
                KeyboardLayoutPreference.rowSpacingKey, KeyboardLayoutPreference.quickPunctuationSymbolsKey]
    let saved = keys.map { defaults.object(forKey: $0) }
    defer {
      for (key, value) in zip(keys, saved) { defaults.set(value, forKey: key) }
      try? FileManager.default.removeItem(at: state)
    }

    XCTAssertTrue(MetasequoiaInputSessionBridge.updateSharedPreferences(stateRoot: state) {
      $0["touch_keyboard_height_adjustment"] = 24
    })
    KeyboardLayoutPreference.heightAdjustment = 0 // 模拟已落盘的新文档和滞后的镜像。
    let controller = KeyboardViewController()
    controller.session = MetasequoiaInputSessionBridge(stateRoot: state, startsSuspended: true)
    controller.loadViewIfNeeded()
    let view = try XCTUnwrap(controller.view as? KeyboardInputView)
    let constraint = try XCTUnwrap(controller.keyboardHeightConstraint)
    XCTAssertEqual(controller.sharedKeyboardHeightAdjustment, 24)
    let firstHeight = constraint.constant
    XCTAssertEqual(view.intrinsicContentSize.height, firstHeight, accuracy: 0.01)
    XCTAssertEqual(controller.preferredContentSize.height, firstHeight, accuracy: 0.01)

    _ = controller.synchronizeSharedTouchPreferences()
    XCTAssertEqual(constraint.constant, firstHeight, accuracy: 0.01, "同一份偏好重读不应在首帧后再改高度")
  }

  func testIntrinsicOnlySizingKeepsContentHeightWithoutTouchingTheControllerSizeHint() throws {
    let control = KeyboardViewController()
    control.loadViewIfNeeded()
    let controller = KeyboardViewController()
    controller.configureTopBandCoordinator()
    try XCTUnwrap(controller.topBandCoordinator).useIntrinsicHeightOnly = true
    let originalHint = controller.preferredContentSize
    controller.loadViewIfNeeded()
    let view = try XCTUnwrap(controller.view as? KeyboardInputView)
    let height = try XCTUnwrap(controller.keyboardHeightConstraint).constant
    XCTAssertGreaterThan(height, 0)
    XCTAssertEqual(height, try XCTUnwrap(control.keyboardHeightConstraint).constant, accuracy: 0.01)
    XCTAssertEqual(view.intrinsicContentSize.height, height, accuracy: 0.01)
    XCTAssertEqual(view.targetKeyboardHeight, height, accuracy: 0.01)
    XCTAssertEqual(controller.preferredContentSize, originalHint)
  }

  func testControllerSyncsInputViewHeightAndNegativeTopBackdropFor17PtStrip() throws {
    let savedScheme = InputSchemePreference.scheme
    let savedEnabled = InputSchemePreference.enabledSchemes
    _ = InputSchemePreference.update { selection in
      selection.enabled = ChineseInputScheme.allCases
      selection.scheme = .quanpin
    }
    InputSchemePreference.scheme = .quanpin
    defer {
      _ = InputSchemePreference.update { selection in
        selection.enabled = savedEnabled
        selection.scheme = savedScheme
      }
      InputSchemePreference.scheme = savedScheme
    }

    let controller = KeyboardViewController()
    controller.overrideHostTopPaddingForTesting = 17.0
    controller.loadViewIfNeeded()
    let heightConstraint = try XCTUnwrap(controller.view.constraints.first { $0.identifier == "keyboardHeight" })
    let inputView = try XCTUnwrap(controller.view as? KeyboardInputView)
    XCTAssertEqual(inputView.targetKeyboardHeight, heightConstraint.constant, accuracy: 0.01)
    XCTAssertEqual(inputView.intrinsicContentSize.height, heightConstraint.constant, accuracy: 0.01)
    XCTAssertEqual(controller.preferredContentSize.width, 0, accuracy: 0.01)
    XCTAssertEqual(controller.preferredContentSize.height, heightConstraint.constant, accuracy: 0.01)

    controller.view.frame = CGRect(x: 0, y: 0, width: 440, height: heightConstraint.constant)
    controller.viewWillAppear(false)
    controller.view.layoutIfNeeded()

    let backdrop = try XCTUnwrap(allDescendants(of: controller.view).first { $0 is KeyboardSkinBackgroundView })
    let clipContainer = try XCTUnwrap(backdrop.superview)
    XCTAssertTrue(clipContainer.clipsToBounds, "皮肤背景应放在独立裁剪容器内，确保负偏移不溢出顶部")
    XCTAssertNotIdentical(clipContainer, controller.view)
    XCTAssertFalse(controller.view.clipsToBounds, "根视图保持不裁剪，保护顶部按键放大气泡")

    // 26 键 17 pt 顶距下完整扣减 17 pt（候选行 13 pt + 常驻拼音行 4 pt），背景上移 -17 pt 且完整高度保持全高（visible + 17 pt）。
    let backdropFrameInRoot = backdrop.convert(backdrop.bounds, to: controller.view)
    XCTAssertEqual(backdropFrameInRoot.minY, -17.0, accuracy: 0.5)
    XCTAssertEqual(backdropFrameInRoot.height, heightConstraint.constant + 17.0, accuracy: 0.5)

    controller.viewWillDisappear(false)
    controller.viewDidDisappear(false)
  }

  func testFull17PtCompensationKeepsTotalHeightIdenticalForQuanpinAndIOSNativeNineKey() throws {
    let savedScheme = InputSchemePreference.scheme
    let savedEnabled = InputSchemePreference.enabledSchemes
    let savedStyle = TouchKeyLayoutStyle.mirrored
    defer {
      _ = InputSchemePreference.update { selection in
        selection.enabled = savedEnabled
        selection.scheme = savedScheme
      }
      InputSchemePreference.scheme = savedScheme
      TouchKeyLayoutStyle.mirrored = savedStyle
    }

    func heightFor(scheme: ChineseInputScheme, style: TouchKeyLayoutStyle, pad: CGFloat) throws -> CGFloat {
      _ = InputSchemePreference.update { selection in
        selection.enabled = ChineseInputScheme.allCases
        selection.scheme = scheme
      }
      InputSchemePreference.scheme = scheme
      TouchKeyLayoutStyle.mirrored = style
      let vc = KeyboardViewController()
      vc.overrideHostTopPaddingForTesting = pad
      vc.loadViewIfNeeded()
      let h = try XCTUnwrap(vc.view.constraints.first { $0.identifier == "keyboardHeight" }?.constant)
      vc.viewWillDisappear(false)
      vc.viewDidDisappear(false)
      return h
    }

    // 26 键 Lokey 全拼：0 pt = 300.5，6 pt = 294.5，17 pt = 283.5（含 26pt 拼音行 + 6pt 行距，差值精确 17.0 pt）
    let q0 = try heightFor(scheme: .quanpin, style: TouchKeyLayoutStyle(twentySixKey: .lokey), pad: 0)
    let q6 = try heightFor(scheme: .quanpin, style: TouchKeyLayoutStyle(twentySixKey: .lokey), pad: 6)
    let q17 = try heightFor(scheme: .quanpin, style: TouchKeyLayoutStyle(twentySixKey: .lokey), pad: 17)
    XCTAssertEqual(q0, 300.5, accuracy: 0.01)
    XCTAssertEqual(q6, 294.5, accuracy: 0.01)
    XCTAssertEqual(q17, 283.5, accuracy: 0.01)
    XCTAssertEqual(q0 - q17, 17.0, accuracy: 0.01)

    // iOS 原生九键：0 pt = 301.0，6 pt = 293.0，17 pt = 284.0（含 26pt 拼音行 + 6pt 行距，差值精确 17.0 pt）
    let n0 = try heightFor(scheme: .nineKey, style: TouchKeyLayoutStyle(nineKey: .iosNative), pad: 0)
    let n6 = try heightFor(scheme: .nineKey, style: TouchKeyLayoutStyle(nineKey: .iosNative), pad: 6)
    let n17 = try heightFor(scheme: .nineKey, style: TouchKeyLayoutStyle(nineKey: .iosNative), pad: 17)
    XCTAssertEqual(n0, 301.0, accuracy: 0.01)
    XCTAssertEqual(n6, 293.0, accuracy: 0.01)
    XCTAssertEqual(n17, 284.0, accuracy: 0.01)
    XCTAssertEqual(n0 - n17, 17.0, accuracy: 0.01)
  }

  func testEarlyClassifierPrioritizesLastKnownHeightOverConflictingExpectedHeights() {
    let viewport = CGSize(width: 440, height: 956)
    // 当 expectedHeights 同时包含相差 17 pt 的高度时，lastKnownHeight=296.5 必须优先命中 .padded（371.5 - 296.5 = 75）。
    XCTAssertEqual(
      KeyboardTopBandClassifier.classifyEarly(
        keyboardPosition: CGRect(x: 0, y: 956 - 371.5, width: 440, height: 371.5),
        viewportSize: viewport,
        rawDeviceBottomPadding: 75.0,
        lastKnownHeight: 296.5,
        expectedHeights: [296.5, 279.5]
      ),
      .padded
    )
  }

  func testWillResignActiveFollowedByBackgroundStillDismissesAndMarksPendingReturn() {
    let vc = UIViewController()
    let coordinator = KeyboardTopBandCoordinator(controller: vc)
    var presented = true
    var dismissCount = 0
    coordinator.isPortraitPhone = { true }
    coordinator.isPresented = { presented }
    coordinator.isSecureInputField = { false }
    coordinator.onDismissForLeave = { dismissCount += 1 }

    // 模拟真实 iOS 27 顺序：WillResignActive（在屏）-> viewWillDisappear（presented = false）-> DidEnterBackground
    coordinator.handleHostWillResignActive()
    presented = false
    coordinator.handleHostDidEnterBackground()
    if KeyboardTopBand.shared.isSupportedEnvironment {
      XCTAssertEqual(dismissCount, 1)
    } else {
      XCTAssertEqual(dismissCount, 0, "单元测试宿主非 .appex，应保持静默")
    }

    // 若在 WillResignActive 前键盘已收起，则不应误触发。
    presented = false
    coordinator.handleHostWillResignActive()
    coordinator.handleHostDidEnterBackground()
    if KeyboardTopBand.shared.isSupportedEnvironment {
      XCTAssertEqual(dismissCount, 1)
    }
  }

  func testPendingReturnWithoutFreshReadingConservativelyPadsHostAndBlocksStaleReading() {
    let suiteName = "KeyboardTopBandTests.Return.\(UUID().uuidString)"
    guard let defaults = UserDefaults(suiteName: suiteName) else {
      return XCTFail("无法创建隔离测试 UserDefaults")
    }
    defer { defaults.removePersistentDomain(forName: suiteName) }

    let store = KeyboardTopBandHostStore(defaults: defaults, bootTimeProvider: { 1_760_000_000.0 })
    store.record(hostPID: 4242, padded: false)
    XCTAssertEqual(store.knownStripHeight(for: 4242), 0.0)

    let topBand = KeyboardTopBand(
      hostStore: store,
      isSupportedOverride: true,
      deviceBottomPaddingOverride: 75.0,
      hostPIDResolver: { _ in 4242 }
    )
    let vc = UIViewController()
    var logs: [String] = []
    let coordinator = KeyboardTopBandCoordinator(controller: vc, topBand: topBand, logSink: { logs.append($0) })
    coordinator.isPortraitPhone = { true }
    coordinator.isPresented = { true }
    coordinator.isSecureInputField = { false }
    coordinator.currentRequestedHeight = { 296.5 }
    coordinator.expectedHeightsForEarlyCheck = { [296.5, 279.5] }

    // 先产生离场前的旧在屏无带读数（sequence = 10），随后带键盘退后台登记 pendingReturn。
    topBand.applyReadingForTesting(
      KeyboardTopBandArbiterReading(
        keyboardPosition: CGRect(x: 0, y: 601.5, width: 440, height: 354.5),
        hostPID: 4242,
        onScreen: true,
        sequence: 10
      )
    )
    coordinator.handleHostDidEnterBackground()
    logs.removeAll()

    // 返场尚无更新读数（sequence <= 10）：首次恢复为 17 pt（topband_return_padded）；
    // 紧接着第二次进 syncHostStripBeforeLayout（模拟 hostReady 后紧随 viewWillAppear）也不得被 sequence=10 的旧读数翻回 0 pt。
    coordinator.syncHostStripBeforeLayout()
    XCTAssertEqual(store.knownStripHeight(for: 4242), 17.0)
    XCTAssertEqual(coordinator.resolvedStripHeight, 17.0)
    XCTAssertTrue(logs.contains("topband_return_padded host=4242 prev=0 seq=10"))

    logs.removeAll()
    coordinator.syncHostStripBeforeLayout()
    XCTAssertEqual(store.knownStripHeight(for: 4242), 17.0)
    XCTAssertEqual(coordinator.resolvedStripHeight, 17.0)
    XCTAssertFalse(logs.contains { $0.contains("topband_early") })
  }

  func testEarlyCheckIgnoresTransientZeroHeightForPreviouslyPaddedHost() {
    let suiteName = "KeyboardTopBandTests.ZeroGuard.\(UUID().uuidString)"
    guard let defaults = UserDefaults(suiteName: suiteName) else {
      return XCTFail("无法创建隔离测试 UserDefaults")
    }
    defer { defaults.removePersistentDomain(forName: suiteName) }

    let store = KeyboardTopBandHostStore(defaults: defaults, bootTimeProvider: { 1_760_000_000.0 })
    store.record(hostPID: 5151, padded: true)
    XCTAssertEqual(store.knownStripHeight(for: 5151), 17.0)

    let topBand = KeyboardTopBand(
      hostStore: store,
      isSupportedOverride: true,
      deviceBottomPaddingOverride: 75.0,
      hostPIDResolver: { _ in 5151 }
    )
    let vc = UIViewController()
    var logs: [String] = []
    let coordinator = KeyboardTopBandCoordinator(controller: vc, topBand: topBand, logSink: { logs.append($0) })
    coordinator.isPortraitPhone = { true }
    coordinator.isPresented = { false }
    coordinator.expectedHeightsForEarlyCheck = { [296.5, 279.5] }

    topBand.applyReadingForTesting(
      KeyboardTopBandArbiterReading(
        keyboardPosition: CGRect(x: 0, y: 956, width: 440, height: 0),
        hostPID: 5151,
        onScreen: true,
        sequence: 1
      )
    )
    coordinator.syncHostStripBeforeLayout()

    XCTAssertEqual(store.knownStripHeight(for: 5151), 17.0)
    XCTAssertEqual(coordinator.resolvedStripHeight, 17.0)
    XCTAssertTrue(logs.contains("topband_early_ignored_zero host=5151"))
  }

  func testReusedControllerReadsNewHostBeforeReportingHeight() {
    let suite = "KeyboardTopBandTests.HostHandoff.\(UUID().uuidString)"
    guard let defaults = UserDefaults(suiteName: suite) else { return XCTFail("isolated defaults") }
    defer { defaults.removePersistentDomain(forName: suite) }
    let store = KeyboardTopBandHostStore(defaults: defaults, bootTimeProvider: { 1_760_000_000.0 })
    store.record(hostPID: 8101, padded: false)
    store.record(hostPID: 8102, padded: true)
    var pid: Int32 = 8101
    let topBand = KeyboardTopBand(
      hostStore: store, isSupportedOverride: true,
      hostPIDResolver: { _ in pid },
      hostBundleIDResolver: { _ in pid == 8101 ? "com.apple.Spotlight" : "example.editor" }
    )
    let vc = UIViewController()
    let coordinator = KeyboardTopBandCoordinator(controller: vc, topBand: topBand, logSink: { _ in })
    coordinator.isPortraitPhone = { true }

    coordinator.handleViewWillAppear()
    XCTAssertEqual(coordinator.hostPID, 8101)
    XCTAssertEqual(coordinator.resolvedStripHeight, 0)
    coordinator.handleViewWillDisappear()

    pid = 8102
    coordinator.syncHostStripBeforeLayout()
    XCTAssertEqual(coordinator.hostPID, 8102, "must not keep the previous app PID")
    XCTAssertEqual(coordinator.hostBundleID, "example.editor")
    XCTAssertEqual(coordinator.resolvedStripHeight, 17, "the first height uses the new app profile")
    coordinator.handleViewWillDisappear()

    pid = 8101
    coordinator.handleViewServiceHostReady()
    XCTAssertEqual(coordinator.hostPID, 8101, "host-ready can precede viewWillAppear on the way back")
    XCTAssertEqual(coordinator.resolvedStripHeight, 0)
    coordinator.handleViewWillDisappear()
  }

  func testLateHostHandoffRebindsLockedHeightBeforeTheFirstVisibleFrame() {
    let suite = "KeyboardTopBandTests.LateHostHandoff.\(UUID().uuidString)"
    guard let defaults = UserDefaults(suiteName: suite) else { return XCTFail("isolated defaults") }
    defer { defaults.removePersistentDomain(forName: suite) }
    let store = KeyboardTopBandHostStore(defaults: defaults, bootTimeProvider: { 1_760_000_000.0 })
    store.record(hostPID: 8101, padded: false)
    store.record(hostPID: 8102, padded: true)
    var pid: Int32 = 8101
    let topBand = KeyboardTopBand(
      hostStore: store, isSupportedOverride: true,
      hostPIDResolver: { _ in pid },
      hostBundleIDResolver: { _ in pid == 8101 ? "com.apple.Spotlight" : "example.editor" }
    )
    let vc = UIViewController()
    let coordinator = KeyboardTopBandCoordinator(controller: vc, topBand: topBand, logSink: { _ in })
    coordinator.isPortraitPhone = { true }
    coordinator.currentHostTopPadding = { [weak coordinator] in coordinator?.resolvedStripHeight ?? 0 }
    var requested: CGFloat = 297
    var reapplications = 0
    coordinator.onEnsurePreferredHeightApplied = { [weak coordinator] in
      requested = 297 - (coordinator?.resolvedStripHeight ?? 0)
      reapplications += 1
    }

    coordinator.handleViewWillAppear()
    XCTAssertEqual(coordinator.lockedHostTopPadding, 0)
    // UIKit attaches the new host after viewWillAppear but before the visible layout pass.
    pid = 8102
    coordinator.handleViewIsAppearing()
    XCTAssertEqual(coordinator.hostPID, 8102)
    XCTAssertEqual(coordinator.lockedHostTopPadding, 17)
    XCTAssertEqual(requested, 280)
    coordinator.handleViewIsAppearing()
    XCTAssertEqual(reapplications, 1, "same host must not renegotiate the locked height")
  }

  func testVisibleKeyboardUsesNewHostWithoutAnAppearanceCycle() {
    let suite = "KeyboardTopBandTests.VisibleHandoff.\(UUID().uuidString)"
    guard let defaults = UserDefaults(suiteName: suite) else { return XCTFail("isolated defaults") }
    defer { defaults.removePersistentDomain(forName: suite) }
    let store = KeyboardTopBandHostStore(defaults: defaults, bootTimeProvider: { 1_760_000_000.0 })
    store.record(hostPID: 8101, padded: false)
    store.record(hostPID: 8102, padded: true)
    var pid: Int32 = 8102
    let topBand = KeyboardTopBand(
      hostStore: store, isSupportedOverride: true,
      hostPIDResolver: { _ in pid },
      hostBundleIDResolver: { _ in pid == 8101 ? "com.apple.Spotlight" : "example.editor" }
    )
    let vc = UIViewController()
    let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 440, height: 956))
    window.rootViewController = vc
    window.makeKeyAndVisible()
    if vc.view.window == nil { window.addSubview(vc.view) }
    defer { window.isHidden = true }
    let coordinator = KeyboardTopBandCoordinator(controller: vc, topBand: topBand, logSink: { _ in })
    coordinator.isPortraitPhone = { true }
    coordinator.isPresented = { true }
    coordinator.currentHostTopPadding = { [weak coordinator] in coordinator?.resolvedStripHeight ?? 0 }
    var requested: CGFloat = 280
    var reapplications = 0
    coordinator.onEnsurePreferredHeightApplied = { [weak coordinator] in
      requested = 297 - (coordinator?.resolvedStripHeight ?? 0)
      reapplications += 1
    }
    func emit(_ host: Int32, _ sequence: UInt64) {
      topBand.applyReadingForTesting(.init(keyboardPosition: .zero, hostPID: host, onScreen: true, sequence: sequence))
    }

    coordinator.handleViewWillAppear()
    coordinator.handleViewDidAppear()
    XCTAssertEqual(coordinator.lockedHostTopPadding, 17)

    // A reported host not yet attached to the view service must not unlock the current height.
    emit(8101, 1)
    XCTAssertEqual(reapplications, 0)
    pid = 8101
    emit(8101, 2)
    XCTAssertEqual(coordinator.lockedHostTopPadding, 0)
    XCTAssertEqual(requested, 297)

    // A separately prewarmed Spotlight controller may still own the last probe.
    // No disappear/willAppear pair when the existing keyboard returns to the editor.
    let oldOwner = NSObject()
    topBand.claimEarlyProbeOwnership(owner: oldOwner)
    pid = 8102
    coordinator.handleViewServiceHostReady()
    XCTAssertTrue(topBand.isEarlyProbeOwner(coordinator))
    XCTAssertEqual(coordinator.lockedHostTopPadding, 17)
    XCTAssertEqual(requested, 280)
    emit(8101, 3)
    emit(8102, 4)
    coordinator.handleHostDidBecomeActive()
    XCTAssertEqual(reapplications, 2, "same host and stale readings must not republish")
  }

  func testPresentationHeightLocksAfterPushAndDefersSteadyStateCorrectionToNextPresentation() {
    let suiteName = "KeyboardTopBandTests.Lock.\(UUID().uuidString)"
    guard let defaults = UserDefaults(suiteName: suiteName) else {
      return XCTFail("无法创建隔离测试 UserDefaults")
    }
    defer { defaults.removePersistentDomain(forName: suiteName) }

    let store = KeyboardTopBandHostStore(defaults: defaults, bootTimeProvider: { 1_760_000_000.0 })
    store.record(hostPID: 6161, padded: true)

    let container = UIViewController()
    let vc = UIViewController()
    let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 440, height: 956))
    if let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first {
      window.windowScene = scene
    }
    window.rootViewController = container
    window.makeKeyAndVisible()
    container.loadViewIfNeeded()
    container.addChild(vc)
    container.view.addSubview(vc.view)
    vc.didMove(toParent: container)
    defer {
      vc.willMove(toParent: nil)
      vc.view.removeFromSuperview()
      vc.removeFromParent()
      window.isHidden = true
      window.rootViewController = nil
    }

    let screenBounds = vc.view.window?.windowScene?.screen.bounds ?? UIScreen.main.bounds
    let viewport = CGSize(width: min(screenBounds.width, screenBounds.height), height: max(screenBounds.width, screenBounds.height))
    let viewHeight: CGFloat = 279.5
    vc.view.frame = CGRect(x: 0, y: 0, width: viewport.width, height: viewHeight)

    let topBand = KeyboardTopBand(
      hostStore: store,
      isSupportedOverride: true,
      deviceBottomPaddingOverride: 75.0,
      hostPIDResolver: { _ in 6161 }
    )
    var logs: [String] = []
    var stripChangeCallbacks = 0
    var presented = true
    let coordinator = KeyboardTopBandCoordinator(controller: vc, topBand: topBand, logSink: { logs.append($0) })
    coordinator.isPortraitPhone = { true }
    coordinator.isPresented = { presented }
    coordinator.isAdjustOverlayOpen = { false }
    coordinator.currentRequestedHeight = { viewHeight }
    coordinator.onStripHeightChanged = { stripChangeCallbacks += 1 }

    // 展示初期先解封并读取缓存（17 pt），推送后立刻锁定本轮展示高度。
    coordinator.syncHostStripBeforeLayout()
    XCTAssertFalse(coordinator.isPresentationHeightLocked)
    XCTAssertEqual(coordinator.resolvedStripHeight, 17.0)
    coordinator.pushHeightOnViewWillAppear()
    coordinator.handleViewDidAppear()
    XCTAssertTrue(coordinator.isPresentationHeightLocked)
    coordinator.handleViewDidAppear()
    XCTAssertTrue(coordinator.isPresentationHeightLocked)

    stripChangeCallbacks = 0
    logs.removeAll()

    // 在屏期间稳态实测发现宿主实际无顶部带（gap = 58 pt -> container = viewHeight + 58）。
    let unpaddedWinHeight = viewHeight + 58.0
    topBand.applyReadingForTesting(
      KeyboardTopBandArbiterReading(
        keyboardPosition: CGRect(x: 0, y: viewport.height - unpaddedWinHeight, width: viewport.width, height: unpaddedWinHeight),
        hostPID: 6161,
        onScreen: true,
        sequence: 10
      )
    )

    // 档案已更新为 0 pt 且记录 deferred=1，但当前屏幕仍锁定为 17 pt，绝不触发在屏回调跳变。
    XCTAssertEqual(store.knownStripHeight(for: 6161), 0.0)
    XCTAssertEqual(coordinator.resolvedStripHeight, 17.0)
    XCTAssertEqual(stripChangeCallbacks, 0)
    XCTAssertTrue(logs.contains { $0.contains("topband_measured host=6161 strip=0") && $0.contains("deferred=1") })

    // 离场解封并在下一次展示前同步，真值立刻生效。
    presented = false
    coordinator.handleViewWillDisappear()
    XCTAssertFalse(coordinator.isPresentationHeightLocked)
    presented = true
    coordinator.syncHostStripBeforeLayout()
    XCTAssertEqual(coordinator.resolvedStripHeight, 0.0)
    XCTAssertEqual(stripChangeCallbacks, 1)
    coordinator.handleViewWillDisappear()
  }

  func testHeightTelemetryFiltersNoiseLogsFrameJumpsAndSingleOfferSummary() {
    var now: TimeInterval = 50.0
    var logs: [String] = []
    let telemetry = KeyboardHeightTelemetry(nowProvider: { now }, logSink: { logs.append($0) })

    telemetry.beginPresentation()
    telemetry.sampleViewHeight(0, phase: "host_ready", hostPID: 7001, viewportHeight: 956)
    telemetry.sampleViewHeight(956, phase: "will_appear", hostPID: 7001, viewportHeight: 956)
    XCTAssertNil(telemetry.initialHeight)
    XCTAssertEqual(telemetry.jumpCount, 0)
    XCTAssertEqual(logs, [])

    telemetry.sampleViewHeight(267, phase: "will_appear", hostPID: 7001, viewportHeight: 956)
    telemetry.sampleViewHeight(267.2, phase: "layout", hostPID: 7001, viewportHeight: 956)
    telemetry.sampleViewHeight(267.51, phase: "layout", hostPID: 7001, viewportHeight: 956)
    XCTAssertEqual(telemetry.initialHeight, 267)
    XCTAssertEqual(telemetry.jumpCount, 0)
    XCTAssertEqual(logs, [])

    telemetry.sampleViewHeight(250, phase: "layout", hostPID: 7001, viewportHeight: 956)
    XCTAssertEqual(telemetry.jumpCount, 1)
    XCTAssertEqual(logs, ["height_frame host=7001 from=267 to=250 phase=layout"])

    now += 0.105
    telemetry.recordOfferIfNeeded(
      hostPID: 7001,
      stripHeight: 17.0,
      requestedHeight: 250.0,
      settledHeight: 250.0,
      holdDurationMs: 105,
      holdTimedOut: true
    )
    // 同轮展示重复调用应幂等忽略。
    telemetry.recordOfferIfNeeded(
      hostPID: 7001,
      stripHeight: 0.0,
      requestedHeight: 267.0,
      settledHeight: 267.0,
      holdDurationMs: 0,
      holdTimedOut: false
    )

    XCTAssertEqual(logs.count, 2)
    XCTAssertEqual(
      logs[1],
      "height_offer host=7001 strip=17 init=267 asked=250 settled=250 jumps=1 ms=105 holdMs=105 holdTimeout=1"
    )
  }

  func testHeightOfferDoesNotReportFullscreenPlaceholderAsSettled() {
    let vc = UIViewController()
    vc.loadViewIfNeeded()
    let viewport = UIScreen.main.bounds
    vc.view.frame.size.height = max(viewport.width, viewport.height)
    let topBand = KeyboardTopBand(isSupportedOverride: false)
    var logs: [String] = []
    let coordinator = KeyboardTopBandCoordinator(controller: vc, topBand: topBand, logSink: { logs.append($0) })
    coordinator.isPortraitPhone = { true }
    coordinator.currentRequestedHeight = { 283.5 }
    coordinator.handleViewWillAppear()
    coordinator.handleViewDidAppear()
    XCTAssertTrue(logs.contains { $0.contains("init=-1 asked=284 settled=-1 jumps=0") })
    coordinator.handleViewWillDisappear()
  }

  func testCoordinatorEmitsHeightOfferAndFrameLogsEvenWhenTopBandDisabled() {
    let suiteName = "KeyboardTopBandTests.TelemetryDisabled.\(UUID().uuidString)"
    guard let defaults = UserDefaults(suiteName: suiteName) else {
      return XCTFail("无法创建隔离测试 UserDefaults")
    }
    defer { defaults.removePersistentDomain(forName: suiteName) }

    let store = KeyboardTopBandHostStore(defaults: defaults, bootTimeProvider: { 1_760_000_000.0 })
    let topBand = KeyboardTopBand(hostStore: store, isSupportedOverride: false)
    let vc = UIViewController()
    vc.loadViewIfNeeded()
    vc.view.frame = CGRect(x: 0, y: 0, width: 440, height: 267)

    var logs: [String] = []
    let coordinator = KeyboardTopBandCoordinator(controller: vc, topBand: topBand, logSink: { logs.append($0) })
    coordinator.isPortraitPhone = { true }
    coordinator.currentRequestedHeight = { 250 }

    coordinator.handleViewWillAppear()
    XCTAssertTrue(coordinator.isPresentationHeightLocked)

    vc.view.frame = CGRect(x: 0, y: 0, width: 440, height: 250)
    coordinator.handleViewDidLayoutSubviews()
    coordinator.handleViewDidAppear()

    XCTAssertTrue(logs.contains("height_frame host=0 from=267 to=250 phase=layout"))
    XCTAssertTrue(logs.contains { $0.hasPrefix("height_offer host=0 strip=-1 init=267 asked=250 settled=250 jumps=1 ") })

    coordinator.handleViewWillDisappear()
    XCTAssertFalse(coordinator.isPresentationHeightLocked)
    XCTAssertFalse(coordinator.heightTelemetry.hasLoggedOffer)
  }

  func testViewIsAppearingSamplesFrameAndPreservesLockedHostTopPadding() {
    let suiteName = "KeyboardTopBandTests.IsAppearing.\(UUID().uuidString)"
    guard let defaults = UserDefaults(suiteName: suiteName) else {
      return XCTFail("无法创建隔离测试 UserDefaults")
    }
    defer { defaults.removePersistentDomain(forName: suiteName) }

    let store = KeyboardTopBandHostStore(defaults: defaults, bootTimeProvider: { 1_760_000_000.0 })
    let topBand = KeyboardTopBand(hostStore: store, isSupportedOverride: false)
    let vc = UIViewController()
    vc.loadViewIfNeeded()
    vc.view.frame = CGRect(x: 0, y: 0, width: 440, height: 224)

    var logs: [String] = []
    let coordinator = KeyboardTopBandCoordinator(controller: vc, topBand: topBand, logSink: { logs.append($0) })
    coordinator.isPortraitPhone = { true }
    coordinator.currentHostTopPadding = { 17.0 }
    coordinator.currentRequestedHeight = { 280.0 }

    coordinator.handleViewWillAppear()
    XCTAssertTrue(coordinator.isPresentationHeightLocked)
    XCTAssertEqual(coordinator.lockedHostTopPadding, 17.0)

    vc.view.frame = CGRect(x: 0, y: 0, width: 440, height: 280)
    coordinator.handleViewIsAppearing()
    XCTAssertTrue(coordinator.isPresentationHeightLocked)
    XCTAssertEqual(coordinator.lockedHostTopPadding, 17.0)
    XCTAssertTrue(logs.contains("height_frame host=0 from=224 to=280 phase=is_appearing"))

    coordinator.handleViewWillDisappear()
    XCTAssertNil(coordinator.lockedHostTopPadding)
    XCTAssertFalse(coordinator.isPresentationHeightLocked)
  }

  func testSafeAreaInsetsDidChangeDoesNotAlterLockedKeyboardHeightAfterWillAppear() throws {
    let savedScheme = InputSchemePreference.scheme
    let savedEnabled = InputSchemePreference.enabledSchemes
    let savedStyle = TouchKeyLayoutStyle.mirrored
    _ = InputSchemePreference.update { selection in
      selection.enabled = ChineseInputScheme.allCases
      selection.scheme = .quanpin
    }
    InputSchemePreference.scheme = .quanpin
    TouchKeyLayoutStyle.mirrored = TouchKeyLayoutStyle(twentySixKey: .lokey)
    defer {
      _ = InputSchemePreference.update { selection in
        selection.enabled = savedEnabled
        selection.scheme = savedScheme
      }
      InputSchemePreference.scheme = savedScheme
      TouchKeyLayoutStyle.mirrored = savedStyle
    }

    let container = UIViewController()
    let vc = KeyboardViewController()
    let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 440, height: 956))
    if let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first {
      window.windowScene = scene
    }
    window.rootViewController = container
    window.makeKeyAndVisible()
    container.loadViewIfNeeded()
    container.addChild(vc)
    vc.loadViewIfNeeded()
    let heightConstraint = try XCTUnwrap(vc.view.constraints.first { $0.identifier == "keyboardHeight" })
    vc.view.frame = CGRect(x: 0, y: 200, width: 440, height: heightConstraint.constant)
    container.view.addSubview(vc.view)
    vc.didMove(toParent: container)
    container.view.layoutIfNeeded()
    defer {
      vc.viewWillDisappear(false)
      vc.viewDidDisappear(false)
      vc.willMove(toParent: nil)
      vc.view.removeFromSuperview()
      vc.removeFromParent()
      window.isHidden = true
      window.rootViewController = nil
    }

    XCTAssertEqual(vc.view.safeAreaInsets.top, 0.0, accuracy: 0.1)
    vc.viewWillAppear(false)
    let lockedHeight = heightConstraint.constant
    XCTAssertEqual(vc.preferredContentSize.height, lockedHeight, accuracy: 0.01)

    // 模拟宿主在视图已锁定后迟到下发 17 pt 顶部安全区：本轮展示高度应保持不变。
    vc.additionalSafeAreaInsets = UIEdgeInsets(top: 17.0, left: 0, bottom: 0, right: 0)
    vc.view.layoutIfNeeded()
    XCTAssertEqual(vc.view.safeAreaInsets.top, 17.0, accuracy: 0.1)
    vc.viewSafeAreaInsetsDidChange()

    XCTAssertEqual(heightConstraint.constant, lockedHeight, accuracy: 0.01)
    XCTAssertEqual(vc.preferredContentSize.height, lockedHeight, accuracy: 0.01)

    // 离场解封后重新展示，迟到生效的 17 pt 安全区才应在新一轮首帧按 17 pt 扣减。
    vc.viewWillDisappear(false)
    vc.viewDidDisappear(false)
    vc.viewWillAppear(false)
    XCTAssertEqual(lockedHeight - heightConstraint.constant, 17.0, accuracy: 0.01)
    XCTAssertEqual(vc.preferredContentSize.height, heightConstraint.constant, accuracy: 0.01)
  }

  func testEarlyCheckIgnoresAmbiguous338ReadingForPreviouslyPaddedHost() {
    let suiteName = "KeyboardTopBandTests.Ambiguous338.\(UUID().uuidString)"
    guard let defaults = UserDefaults(suiteName: suiteName) else {
      return XCTFail("无法创建隔离测试 UserDefaults")
    }
    defer { defaults.removePersistentDomain(forName: suiteName) }

    let store = KeyboardTopBandHostStore(defaults: defaults, bootTimeProvider: { 1_760_000_000.0 })
    store.record(hostPID: 94378, padded: true)
    store.recordLastRequestedHeight(280.0, for: 94378, sequence: 1)

    let topBand = KeyboardTopBand(
      hostStore: store,
      isSupportedOverride: true,
      deviceBottomPaddingOverride: 75.0,
      hostPIDResolver: { _ in 94378 }
    )
    let vc = UIViewController()
    var logs: [String] = []
    let coordinator = KeyboardTopBandCoordinator(controller: vc, topBand: topBand, logSink: { logs.append($0) })
    coordinator.isPortraitPhone = { true }
    coordinator.isPresented = { false }
    coordinator.expectedHeightsForEarlyCheck = { [280.0, 297.0] }

    // 复现 `diagnostic_2.log` 中 94378 的 `h=338`（与系统键盘高度重合），不得在进场前将 17 pt 宿主误降级回 0 pt。
    topBand.applyReadingForTesting(
      KeyboardTopBandArbiterReading(
        keyboardPosition: CGRect(x: 0, y: 956 - 338, width: 440, height: 338),
        hostPID: 94378,
        onScreen: true,
        sequence: 2
      )
    )
    coordinator.syncHostStripBeforeLayout()

    XCTAssertEqual(store.knownStripHeight(for: 94378), 17.0)
    XCTAssertEqual(coordinator.resolvedStripHeight, 17.0)
    XCTAssertTrue(logs.contains("topband_early_ignored_unpadded host=94378 h=338"))
  }

  func testStalePrewarmedCoordinatorDoesNotRunEarlyProbeAfterNewOwnerClaims() {
    let suiteName = "KeyboardTopBandTests.EarlyOwner.\(UUID().uuidString)"
    guard let defaults = UserDefaults(suiteName: suiteName) else {
      return XCTFail("无法创建隔离测试 UserDefaults")
    }
    defer { defaults.removePersistentDomain(forName: suiteName) }

    let store = KeyboardTopBandHostStore(defaults: defaults, bootTimeProvider: { 1_760_000_000.0 })
    let topBand = KeyboardTopBand(
      hostStore: store,
      isSupportedOverride: true,
      deviceBottomPaddingOverride: 75.0,
      hostPIDResolver: { _ in 96096 }
    )

    let staleVC = UIViewController()
    var staleLogs: [String] = []
    let staleCoordinator = KeyboardTopBandCoordinator(controller: staleVC, topBand: topBand, logSink: { staleLogs.append($0) })
    staleCoordinator.isPortraitPhone = { true }
    staleCoordinator.isPresented = { false }
    staleCoordinator.expectedHeightsForEarlyCheck = { [289.0, 297.0, 280.0] }
    staleCoordinator.prepareOnViewDidLoad()

    let activeVC = UIViewController()
    var activeLogs: [String] = []
    let activeCoordinator = KeyboardTopBandCoordinator(controller: activeVC, topBand: topBand, logSink: { activeLogs.append($0) })
    activeCoordinator.isPortraitPhone = { true }
    activeCoordinator.isPresented = { false }
    activeCoordinator.expectedHeightsForEarlyCheck = { [289.0, 297.0, 280.0] }
    activeCoordinator.prepareOnViewDidLoad()

    topBand.applyReadingForTesting(
      KeyboardTopBandArbiterReading(
        keyboardPosition: CGRect(x: 0, y: 956 - 364, width: 440, height: 364),
        hostPID: 96096,
        onScreen: true,
        sequence: 5
      )
    )

    XCTAssertEqual(staleLogs, [])
    XCTAssertEqual(store.knownStripHeight(for: 96096), 17.0)
    XCTAssertTrue(activeLogs.contains("topband_early host=96096 strip=17 h=364"))
    staleCoordinator.handleViewWillDisappear()
    activeCoordinator.handleViewWillDisappear()
  }

  func testHostReadyAppliesPreferredHeightBeforeAsyncRetryAndStopsOnceLocked() {
    let suiteName = "KeyboardTopBandTests.HostReadyRetry.\(UUID().uuidString)"
    guard let defaults = UserDefaults(suiteName: suiteName) else {
      return XCTFail("无法创建隔离测试 UserDefaults")
    }
    defer { defaults.removePersistentDomain(forName: suiteName) }

    let store = KeyboardTopBandHostStore(defaults: defaults, bootTimeProvider: { 1_760_000_000.0 })
    store.record(hostPID: 7777, padded: true)
    let topBand = KeyboardTopBand(
      hostStore: store,
      isSupportedOverride: true,
      deviceBottomPaddingOverride: 75.0,
      hostPIDResolver: { _ in 7777 }
    )
    let vc = UIViewController()
    vc.loadViewIfNeeded()
    let coordinator = KeyboardTopBandCoordinator(controller: vc, topBand: topBand, logSink: { _ in })
    coordinator.isPortraitPhone = { true }

    var ensureAppliedCount = 0
    coordinator.onEnsurePreferredHeightApplied = { ensureAppliedCount += 1 }

    // 1) 未进 `viewWillAppear` 时，`hostReady` 应同步并排期主队列下一轮各应用一次目标高度。
    coordinator.handleViewServiceHostReady()
    XCTAssertEqual(ensureAppliedCount, 1)

    let asyncRan = expectation(description: "hostReady async retry")
    DispatchQueue.main.async {
      asyncRan.fulfill()
    }
    wait(for: [asyncRan], timeout: 1.0)
    XCTAssertEqual(ensureAppliedCount, 2)

    // 2) 若 `viewWillAppear` 已完成锁定，之前排期的异步重试应作废不再重复触发。
    ensureAppliedCount = 0
    coordinator.handleViewServiceHostReady()
    XCTAssertEqual(ensureAppliedCount, 1)
    coordinator.pushHeightOnViewWillAppear()
    coordinator.handleViewDidAppear()

    let lockedTurn = expectation(description: "locked async turn")
    DispatchQueue.main.async {
      lockedTurn.fulfill()
    }
    wait(for: [lockedTurn], timeout: 1.0)
    XCTAssertEqual(ensureAppliedCount, 1)
    coordinator.handleViewWillDisappear()
  }

  func testEarlyCheckAcceptsNonAmbiguous335UnpaddedReadingForPreviouslyPaddedHost() {
    let suiteName = "KeyboardTopBandTests.Unpadded335.\(UUID().uuidString)"
    guard let defaults = UserDefaults(suiteName: suiteName) else {
      return XCTFail("无法创建隔离测试 UserDefaults")
    }
    defer { defaults.removePersistentDomain(forName: suiteName) }

    let store = KeyboardTopBandHostStore(defaults: defaults, bootTimeProvider: { 1_760_000_000.0 })
    store.record(hostPID: 93174, padded: true)

    let topBand = KeyboardTopBand(
      hostStore: store,
      isSupportedOverride: true,
      deviceBottomPaddingOverride: 75.0,
      hostPIDResolver: { _ in 93174 }
    )
    let vc = UIViewController()
    var logs: [String] = []
    let coordinator = KeyboardTopBandCoordinator(controller: vc, topBand: topBand, logSink: { logs.append($0) })
    coordinator.isPortraitPhone = { true }
    coordinator.isPresented = { false }
    coordinator.expectedHeightsForEarlyCheck = { [277.0, 290.0] }

    // 复现 `host=93174` 的 `h=335`（`277 + 58`）：与系统占位 `338` 相差 3 pt，不应被误当成 `338` 拦截。
    topBand.applyReadingForTesting(
      KeyboardTopBandArbiterReading(
        keyboardPosition: CGRect(x: 0, y: 956 - 335, width: 440, height: 335),
        hostPID: 93174,
        onScreen: true,
        sequence: 2
      )
    )
    coordinator.syncHostStripBeforeLayout()

    XCTAssertEqual(store.knownStripHeight(for: 93174), 0.0)
    XCTAssertEqual(coordinator.resolvedStripHeight, 0.0)
    XCTAssertTrue(logs.contains("topband_early host=93174 strip=0 h=335"))
    XCTAssertFalse(logs.contains { $0.hasPrefix("topband_early_ignored_unpadded") })
  }

  func testHandleRequestedHeightChangedUpdatesLastHeightWithoutUnlockingTopPadding() {
    let suiteName = "KeyboardTopBandTests.RequestedHeightSync.\(UUID().uuidString)"
    guard let defaults = UserDefaults(suiteName: suiteName) else {
      return XCTFail("无法创建隔离测试 UserDefaults")
    }
    defer { defaults.removePersistentDomain(forName: suiteName) }

    let store = KeyboardTopBandHostStore(defaults: defaults, bootTimeProvider: { 1_760_000_000.0 })
    store.record(hostPID: 93174, padded: true)
    let topBand = KeyboardTopBand(
      hostStore: store,
      isSupportedOverride: true,
      deviceBottomPaddingOverride: 75.0,
      hostPIDResolver: { _ in 93174 }
    )
    let vc = UIViewController()
    vc.loadViewIfNeeded()
    let coordinator = KeyboardTopBandCoordinator(controller: vc, topBand: topBand, logSink: { _ in })
    var currentHeight: CGFloat = 277.0
    coordinator.isPortraitPhone = { true }
    coordinator.isPresented = { true }
    coordinator.currentHostTopPadding = { 17.0 }
    coordinator.currentRequestedHeight = { currentHeight }

    coordinator.handleViewWillAppear()
    XCTAssertTrue(coordinator.isPresentationHeightLocked)
    XCTAssertEqual(coordinator.lockedHostTopPadding, 17.0)

    currentHeight = 290.0
    coordinator.handleRequestedHeightChanged(from: 277.0, to: 290.0)
    XCTAssertEqual(coordinator.lockedHostTopPadding, 17.0)
    XCTAssertEqual(store.lastRequestedHeight(for: 93174)?.height ?? 0, 290.0, accuracy: 0.01)

    // 变化不足 0.5 pt 时不应重复写回覆盖。
    coordinator.handleRequestedHeightChanged(from: 290.0, to: 290.2)
    XCTAssertEqual(store.lastRequestedHeight(for: 93174)?.height ?? 0, 290.0, accuracy: 0.01)
    coordinator.handleViewWillDisappear()
  }

  func testExcessHostViewHeightDoesNotStretchNineKeyButtons() throws {
    let savedShared = MetasequoiaInputSessionBridge.loadSharedPreferences()
    let savedScheme = InputSchemePreference.scheme
    let savedEnabled = InputSchemePreference.enabledSchemes
    let savedStyle = TouchKeyLayoutStyle.mirrored
    let savedImeEnabled = KeyboardFeedbackPreference.defaults.object(forKey: ImeModeMemoryPreference.enabledKey)
    let savedImeLastChinese = KeyboardFeedbackPreference.defaults.object(forKey: ImeModeMemoryPreference.lastChineseKey)
    KeyboardFeedbackPreference.defaults.set(true, forKey: ImeModeMemoryPreference.enabledKey)
    KeyboardFeedbackPreference.defaults.set(true, forKey: ImeModeMemoryPreference.lastChineseKey)
    _ = InputSchemePreference.update { selection in
      selection.enabled = ChineseInputScheme.allCases
      selection.scheme = .nineKey
    }
    InputSchemePreference.enabledSchemes = ChineseInputScheme.allCases
    InputSchemePreference.scheme = .nineKey
    _ = TouchKeyLayoutStyle.save(nineKey: .standard)
    TouchKeyLayoutStyle.mirrored = TouchKeyLayoutStyle(nineKey: .standard)
    defer {
      if let savedShared {
        _ = MetasequoiaInputSessionBridge.updateSharedPreferences { $0 = savedShared }
      }
      if let savedImeEnabled {
        KeyboardFeedbackPreference.defaults.set(savedImeEnabled, forKey: ImeModeMemoryPreference.enabledKey)
      } else {
        KeyboardFeedbackPreference.defaults.removeObject(forKey: ImeModeMemoryPreference.enabledKey)
      }
      if let savedImeLastChinese {
        KeyboardFeedbackPreference.defaults.set(savedImeLastChinese, forKey: ImeModeMemoryPreference.lastChineseKey)
      } else {
        KeyboardFeedbackPreference.defaults.removeObject(forKey: ImeModeMemoryPreference.lastChineseKey)
      }
      InputSchemePreference.enabledSchemes = savedEnabled
      InputSchemePreference.scheme = savedScheme
      TouchKeyLayoutStyle.mirrored = savedStyle
    }

    let container = UIViewController()
    let vc = KeyboardViewController()
    let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 440, height: 956))
    if let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first {
      window.windowScene = scene
    }
    window.rootViewController = container
    window.makeKeyAndVisible()
    container.loadViewIfNeeded()
    container.addChild(vc)
    vc.loadViewIfNeeded()
    vc.view.translatesAutoresizingMaskIntoConstraints = false
    container.view.addSubview(vc.view)
    let heightConstraint = try XCTUnwrap(vc.view.constraints.first { $0.identifier == "keyboardHeight" })
    let hostWidthConstraint = vc.view.widthAnchor.constraint(equalToConstant: 440)
    let hostForcedHeight = vc.view.heightAnchor.constraint(equalToConstant: heightConstraint.constant)
    NSLayoutConstraint.activate([
      vc.view.leadingAnchor.constraint(equalTo: container.view.leadingAnchor),
      vc.view.bottomAnchor.constraint(equalTo: container.view.bottomAnchor),
      hostWidthConstraint,
      hostForcedHeight,
    ])
    vc.didMove(toParent: container)
    vc.viewWillAppear(false)
    container.view.layoutIfNeeded()
    defer {
      vc.viewWillDisappear(false)
      vc.viewDidDisappear(false)
      vc.willMove(toParent: nil)
      vc.view.removeFromSuperview()
      vc.removeFromParent()
      window.isHidden = true
      window.rootViewController = nil
    }

    let nineKey1 = try XCTUnwrap(allDescendants(of: vc.view).first { $0.accessibilityIdentifier == "nineKey1" })
    let topBar = try XCTUnwrap(allDescendants(of: vc.view).first { $0.accessibilityIdentifier == "candidateStrip" })
    let baselineKeyHeight = nineKey1.convert(nineKey1.bounds, to: vc.view).height
    let baselineTopY = topBar.convert(topBar.bounds, to: vc.view).minY

    // 模拟宿主强行多塞 48 pt 高度（例如系统默认 338 pt）：顶栏仍贴顶、按钮高度保持目标值而不被拉伸。
    hostForcedHeight.constant = heightConstraint.constant + 48.0
    container.view.layoutIfNeeded()

    XCTAssertEqual(vc.view.bounds.height, heightConstraint.constant + 48.0, accuracy: 0.5)
    let stretchedKeyHeight = nineKey1.convert(nineKey1.bounds, to: vc.view).height
    let stretchedTopY = topBar.convert(topBar.bounds, to: vc.view).minY
    XCTAssertEqual(stretchedKeyHeight, baselineKeyHeight, accuracy: 0.5)
    XCTAssertEqual(stretchedTopY, baselineTopY, accuracy: 0.5)
  }

  func testIOSNativeNineKeySwitchingToNumberPadPreservesButtonHeights() throws {
    let savedShared = MetasequoiaInputSessionBridge.loadSharedPreferences()
    let savedScheme = InputSchemePreference.scheme
    let savedEnabled = InputSchemePreference.enabledSchemes
    let savedStyle = TouchKeyLayoutStyle.mirrored
    let savedImeEnabled = KeyboardFeedbackPreference.defaults.object(forKey: ImeModeMemoryPreference.enabledKey)
    let savedImeLastChinese = KeyboardFeedbackPreference.defaults.object(forKey: ImeModeMemoryPreference.lastChineseKey)
    KeyboardFeedbackPreference.defaults.set(true, forKey: ImeModeMemoryPreference.enabledKey)
    KeyboardFeedbackPreference.defaults.set(true, forKey: ImeModeMemoryPreference.lastChineseKey)
    _ = InputSchemePreference.update { selection in
      selection.enabled = ChineseInputScheme.allCases
      selection.scheme = .nineKey
    }
    InputSchemePreference.enabledSchemes = ChineseInputScheme.allCases
    InputSchemePreference.scheme = .nineKey
    _ = TouchKeyLayoutStyle.save(nineKey: .iosNative)
    TouchKeyLayoutStyle.mirrored = TouchKeyLayoutStyle(nineKey: .iosNative)
    defer {
      if let savedShared {
        _ = MetasequoiaInputSessionBridge.updateSharedPreferences { $0 = savedShared }
      }
      if let savedImeEnabled {
        KeyboardFeedbackPreference.defaults.set(savedImeEnabled, forKey: ImeModeMemoryPreference.enabledKey)
      } else {
        KeyboardFeedbackPreference.defaults.removeObject(forKey: ImeModeMemoryPreference.enabledKey)
      }
      if let savedImeLastChinese {
        KeyboardFeedbackPreference.defaults.set(savedImeLastChinese, forKey: ImeModeMemoryPreference.lastChineseKey)
      } else {
        KeyboardFeedbackPreference.defaults.removeObject(forKey: ImeModeMemoryPreference.lastChineseKey)
      }
      InputSchemePreference.enabledSchemes = savedEnabled
      InputSchemePreference.scheme = savedScheme
      TouchKeyLayoutStyle.mirrored = savedStyle
    }

    let container = UIViewController()
    let vc = KeyboardViewController()
    let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 440, height: 956))
    if let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first {
      window.windowScene = scene
    }
    window.rootViewController = container
    window.makeKeyAndVisible()
    container.loadViewIfNeeded()
    container.addChild(vc)
    vc.loadViewIfNeeded()
    vc.view.translatesAutoresizingMaskIntoConstraints = false
    container.view.addSubview(vc.view)
    let heightConstraint = try XCTUnwrap(vc.view.constraints.first { $0.identifier == "keyboardHeight" })
    NSLayoutConstraint.activate([
      vc.view.leadingAnchor.constraint(equalTo: container.view.leadingAnchor),
      vc.view.trailingAnchor.constraint(equalTo: container.view.trailingAnchor),
      vc.view.bottomAnchor.constraint(equalTo: container.view.bottomAnchor),
    ])
    vc.didMove(toParent: container)
    vc.viewWillAppear(false)
    vc.viewIsAppearing(false)
    vc.viewDidAppear(false)
    container.view.layoutIfNeeded()
    defer {
      vc.viewWillDisappear(false)
      vc.viewDidDisappear(false)
      vc.willMove(toParent: nil)
      vc.view.removeFromSuperview()
      vc.removeFromParent()
      window.isHidden = true
      window.rootViewController = nil
    }

    let nativeToggle = try XCTUnwrap(
      allDescendants(of: vc.view).compactMap { $0 as? UIButton }.first {
        !$0.isHidden && $0.configuration?.title == "123"
      }
    )
    nativeToggle.sendActions(for: .primaryActionTriggered)
    container.view.layoutIfNeeded()

    let num1 = try XCTUnwrap(allDescendants(of: vc.view).first { $0.accessibilityIdentifier == "iosNativeNineKey1" })
    let num4 = try XCTUnwrap(allDescendants(of: vc.view).first { $0.accessibilityIdentifier == "iosNativeNineKey4" })
    let num7 = try XCTUnwrap(allDescendants(of: vc.view).first { $0.accessibilityIdentifier == "iosNativeNineKey7" })
    let num0 = try XCTUnwrap(allDescendants(of: vc.view).first { $0.accessibilityIdentifier == "iosNativeNineKey0" })
    let keyArea = try XCTUnwrap(allDescendants(of: vc.view).first { $0 is KeyAreaStackView })
    let h1 = num1.convert(num1.bounds, to: vc.view).height
    let h4 = num4.convert(num4.bounds, to: vc.view).height
    let h7 = num7.convert(num7.bounds, to: vc.view).height
    let h0 = num0.convert(num0.bounds, to: vc.view).height
    let diag = "view=\(vc.view.bounds.height) hc=\(heightConstraint.constant) root=\(keyArea.frame) h1=\(h1) h0=\(h0)"
    XCTAssertGreaterThan(h1, 45.0, diag)
    XCTAssertGreaterThan(h0, 45.0, diag)
    XCTAssertEqual(h1, h4, accuracy: 0.5, diag)
    XCTAssertEqual(h1, h7, accuracy: 0.5, diag)
    XCTAssertEqual(h1, h0, accuracy: 0.5, diag)
  }

  func testAppearStateMethodSignaturePassesObjCRuntimeVerifyMethodContract() {
    let sel = NSSelectorFromString("_appearState")
    let verified = KeyboardObjCRuntime.verifyMethod(
      class_getInstanceMethod(KeyboardViewController.self, sel),
      returnPrefixes: ["i", "I", "q", "Q"]
    )
    XCTAssertNotNil(verified, "UIViewController._appearState 的 ObjC 类型编码必须与 Bridge 返回值校验兼容")
  }

  func testUnknownHostDefaultsToPaddedStripAndRecordsUnpaddedOnSteadyState() throws {
    let suite = "group.test.topband.unknown.\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }

    let store = KeyboardTopBandHostStore(defaults: defaults, bootTimeProvider: { 1_700_000_000 })
    let topBand = KeyboardTopBand(
      hostStore: store,
      isSupportedOverride: true,
      deviceBottomPaddingOverride: 75,
      hostPIDResolver: { _ in 8212 }
    )
    let vc = UIViewController()
    let coordinator = KeyboardTopBandCoordinator(
      controller: vc,
      topBand: topBand,
      bridge: .shared,
      logSink: { _ in }
    )
    let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 440, height: 956))
    if let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first {
      window.windowScene = scene
    }
    window.rootViewController = vc
    window.makeKeyAndVisible()
    vc.loadViewIfNeeded()
    defer {
      window.isHidden = true
      window.rootViewController = nil
    }

    let requestedHeight: CGFloat = 280
    coordinator.isPortraitPhone = { true }
    coordinator.isPresented = { true }
    coordinator.currentRequestedHeight = { requestedHeight }
    coordinator.prepareOnViewDidLoad()

    XCTAssertNil(store.knownStripHeight(for: 8212))
    coordinator.syncHostStripBeforeLayout()
    XCTAssertEqual(coordinator.resolvedStripHeight, 17.0)
    coordinator.pushHeightOnViewWillAppear()
    coordinator.handleViewDidAppear()

    // 模拟稳态测得 0 pt（如 Spotlight），锁定期间记录为 unpadded，下一轮展示生效为 0 pt
    vc.view.frame = CGRect(x: 0, y: 0, width: 440, height: requestedHeight)
    let unpaddedWinHeight = requestedHeight + 58.0
    let reading = KeyboardTopBandArbiterReading(
      keyboardPosition: CGRect(x: 0, y: 956 - unpaddedWinHeight, width: 440, height: unpaddedWinHeight),
      hostPID: 8212,
      onScreen: true,
      sequence: 1
    )
    topBand.applyReadingForTesting(reading)
    XCTAssertEqual(store.knownStripHeight(for: 8212), 0.0)

    coordinator.syncHostStripBeforeLayout()
    XCTAssertEqual(coordinator.resolvedStripHeight, 0.0)
  }

  func testViewDidLayoutSubviewsBeforeDidAppearDoesNotDowngradePaddedHostWith338Reading() throws {
    let suite = "group.test.topband.preappear.\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }

    let store = KeyboardTopBandHostStore(defaults: defaults, bootTimeProvider: { 1_700_000_000 })
    store.record(hostPID: 8386, padded: true)
    let topBand = KeyboardTopBand(
      hostStore: store,
      isSupportedOverride: true,
      deviceBottomPaddingOverride: 75,
      hostPIDResolver: { _ in 8386 }
    )
    let vc = UIViewController()
    let coordinator = KeyboardTopBandCoordinator(
      controller: vc,
      topBand: topBand,
      bridge: .shared,
      logSink: { _ in }
    )
    let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 440, height: 956))
    if let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first {
      window.windowScene = scene
    }
    window.rootViewController = vc
    window.makeKeyAndVisible()
    vc.loadViewIfNeeded()
    defer {
      window.isHidden = true
      window.rootViewController = nil
    }

    let requestedHeight: CGFloat = 280
    coordinator.isPortraitPhone = { true }
    coordinator.isPresented = { true }
    coordinator.currentRequestedHeight = { requestedHeight }
    vc.view.frame = CGRect(x: 0, y: 0, width: 440, height: requestedHeight)

    topBand.applyReadingForTesting(
      KeyboardTopBandArbiterReading(
        keyboardPosition: CGRect(x: 0, y: 956 - 338, width: 440, height: 338),
        hostPID: 8386,
        onScreen: true,
        sequence: 1
      )
    )
    coordinator.syncHostStripBeforeLayout()
    coordinator.pushHeightOnViewWillAppear()
    // 在 `viewDidAppear` 之前触发 `viewDidLayoutSubviews`，不得拿 `h=338` 误降级 `17 pt` 宿主
    coordinator.handleViewDidLayoutSubviews()
    XCTAssertEqual(store.knownStripHeight(for: 8386), 17.0)
    // `viewDidAppear` 及之后若仲裁器序号仍停留在进场前 `sequence: 1`，同样不得拿该旧 `h=338` 误降级
    coordinator.handleViewDidAppear()
    coordinator.handleViewDidLayoutSubviews()
    XCTAssertEqual(store.knownStripHeight(for: 8386), 17.0)
    XCTAssertEqual(coordinator.resolvedStripHeight, 17.0)
  }

  func testSpotlightHostDefaultsToZeroAndSwitchesBetween372And338InEarly() throws {
    let suite = "group.test.topband.spotlight.\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }

    let store = KeyboardTopBandHostStore(defaults: defaults, bootTimeProvider: { 1_700_000_000 })
    let topBand = KeyboardTopBand(
      hostStore: store,
      isSupportedOverride: true,
      deviceBottomPaddingOverride: 75,
      hostPIDResolver: { _ in 8386 },
      hostBundleIDResolver: { _ in "com.apple.Spotlight" }
    )
    let vc = UIViewController()
    let coordinator = KeyboardTopBandCoordinator(
      controller: vc,
      topBand: topBand,
      bridge: .shared,
      logSink: { _ in }
    )
    coordinator.isPortraitPhone = { true }
    coordinator.isPresented = { false }
    coordinator.expectedHeightsForEarlyCheck = { [280.0, 297.0] }

    // 1. 首次打开 Spotlight 默认即为 0 pt（无需等到下次弹出）
    coordinator.syncHostStripBeforeLayout()
    XCTAssertEqual(coordinator.resolvedStripHeight, 0.0)
    store.recordLastRequestedHeight(297.0, for: 8386, sequence: 1)

    // 2. 在带 17 pt 顶部带的场景下（h = 297 + 58 + 17 = 372），early 立即切到 17 pt
    topBand.applyReadingForTesting(
      KeyboardTopBandArbiterReading(
        keyboardPosition: CGRect(x: 0, y: 956 - 372, width: 440, height: 372),
        hostPID: 8386,
        onScreen: true,
        sequence: 2
      )
    )
    coordinator.syncHostStripBeforeLayout()
    XCTAssertEqual(coordinator.resolvedStripHeight, 17.0)
    store.recordLastRequestedHeight(280.0, for: 8386, sequence: 2)

    // 3. 回到主屏 Spotlight（h = 280 + 58 = 338），不被 `isAmbiguousSystemDefaultHeight` 误拦，首帧立即回 0 pt
    topBand.applyReadingForTesting(
      KeyboardTopBandArbiterReading(
        keyboardPosition: CGRect(x: 0, y: 956 - 338, width: 440, height: 338),
        hostPID: 8386,
        onScreen: true,
        sequence: 3
      )
    )
    coordinator.syncHostStripBeforeLayout()
    XCTAssertEqual(coordinator.resolvedStripHeight, 0.0)
  }

  private func allDescendants(of root: UIView) -> [UIView] {
    [root] + root.subviews.flatMap { allDescendants(of: $0) }
  }
}
