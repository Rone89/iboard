import Foundation
import ObjectiveC.runtime
import os
import QuartzCore
import UIKit

/// 供 `_UIViewServiceViewControllerOperator` 握手回调通知子键盘控制器的协议，避免桥接层反向耦合 `KeyboardViewController`。
@MainActor
protocol KeyboardViewServiceHostReadyObserver: AnyObject {
  func handleViewServiceHostReady()
}

/// ViewService 跨进程高度同步桥接器（仅在真实键盘扩展 `.appex`、iOS 18+ 生效）：
/// 1. 在 `KeyboardViewController` 子类上通过 `class_addMethod` 动态挂接 `_appearState`，仅在主动推送高度的同步调用期间瞬时返回 `1`（`Appearing`），其余时间原样透传父类实现；
/// 2. 包装 `_UIViewServiceViewControllerOperator.__hostReadyToReceiveMessagesFromServiceViewController`，在宿主通道就绪的第一瞬间触发子控制器的 `handleViewServiceHostReady()`，于首帧呈现前把扣减完 `topCut` 的精准高度推给宿主。
@MainActor
final class KeyboardViewServiceHeightBridge {
  static let shared = KeyboardViewServiceHeightBridge()

  private var hooksInstalled = false
  private(set) var appearStateHookInstalled = false
  private(set) var hostReadyHookInstalled = false

  /// 仅在 `notifyHostOfLayoutSizeChange` 同步调用期间短暂指向当前控制器，调用返回前经 `defer` 必清零，不持有任何长期强引用。
  private weak var spoofedAppearStateController: UIViewController?

  private static let isRunningInKeyboardExtension: Bool =
    Bundle.main.bundleURL.pathExtension == "appex"

  private init() {}

  var isSupportedEnvironment: Bool {
    Self.isRunningInKeyboardExtension && ProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 18
  }

  /// 为指定键盘控制器子类与 `_UIViewServiceViewControllerOperator` 安装协同 Hook（幂等，进程内仅执行一次）。
  func installHooksIfNeeded(controllerClass: UIViewController.Type) {
    guard isSupportedEnvironment, !hooksInstalled else { return }
    hooksInstalled = true
    installAppearStateHook(on: controllerClass)
    installHostReadyHook()
    DiagnosticLog.shared.write("topband_bridge_hooks appear=\(appearStateHookInstalled ? 1 : 0) host_ready=\(hostReadyHookInstalled ? 1 : 0)")
  }

  /// 主动调用父级 `_UIViewServiceViewControllerOperator.systemLayoutFittingSizeDidChangeForChildViewController:`，
  /// 将 `KeyboardInputView.systemLayoutSizeFitting` 的最新高度同步推送给宿主进程。
  @discardableResult
  func notifyHostOfLayoutSizeChange(for controller: UIViewController, force: Bool) -> Bool {
    guard isSupportedEnvironment, Thread.isMainThread else { return false }
    guard force || appearStateHookInstalled else { return false }
    guard let operatorClass: AnyClass = NSClassFromString("_UIViewServiceViewControllerOperator") else {
      return false
    }

    var cursor: UIViewController? = controller.parent
    var hostOperator: UIViewController?
    while let ancestor = cursor {
      if ancestor.isKind(of: operatorClass) {
        hostOperator = ancestor
        break
      }
      cursor = ancestor.parent
    }
    guard let hostOperator else { return false }

    let notifySel = NSSelectorFromString("systemLayoutFittingSizeDidChangeForChildViewController:")
    guard let opMethod = KeyboardObjCRuntime.verifyMethod(
      class_getInstanceMethod(object_getClass(hostOperator), notifySel),
      returnPrefixes: ["v"],
      argumentPrefixes: [["@"]]
    ) else { return false }

    // 确认 `_UIViewServiceViewControllerOperator` 确实覆写了该方法（而非空壳基类 `UIViewController` 实现）。
    if let baseMethod = class_getInstanceMethod(UIViewController.self, notifySel),
       method_getImplementation(baseMethod) == method_getImplementation(opMethod) {
      return false
    }

    typealias NotifyIMP = @convention(c) (AnyObject, Selector, UIViewController) -> Void
    let imp = unsafeBitCast(method_getImplementation(opMethod), to: NotifyIMP.self)

    if !force && appearStateHookInstalled {
      spoofedAppearStateController = controller
    }
    defer { spoofedAppearStateController = nil }
    let targetSize = controller.preferredContentSize
    if targetSize.height > 0 {
      if abs(hostOperator.preferredContentSize.height - targetSize.height) > 0.01
        || abs(hostOperator.preferredContentSize.width - targetSize.width) > 0.01 {
        hostOperator.preferredContentSize = targetSize
      }
      hostOperator.preferredContentSizeDidChange(forChildContentContainer: controller)
    }
    imp(hostOperator, notifySel, controller)
    return true
  }

  /// 读取父级 `_UIViewServiceViewControllerOperator` 当前视图高度与 `preferredContentSize` 高度（仅用于脱敏诊断快照）。
  func hostOperatorMetrics(for controller: UIViewController) -> (viewHeight: CGFloat, preferredHeight: CGFloat)? {
    guard isSupportedEnvironment,
          let operatorClass: AnyClass = NSClassFromString("_UIViewServiceViewControllerOperator") else {
      return nil
    }
    var cursor: UIViewController? = controller.parent
    while let ancestor = cursor {
      if ancestor.isKind(of: operatorClass) {
        return (ancestor.viewIfLoaded?.bounds.height ?? 0, ancestor.preferredContentSize.height)
      }
      cursor = ancestor.parent
    }
    return nil
  }

  // MARK: - 私有 Hook 安装

  private func installAppearStateHook(on controllerClass: UIViewController.Type) {
    let sel = NSSelectorFromString("_appearState")
    guard let method = KeyboardObjCRuntime.verifyMethod(
      class_getInstanceMethod(controllerClass, sel),
      returnPrefixes: ["i", "I", "q", "Q"]
    ) else { return }

    typealias AppearStateIMP = @convention(c) (AnyObject, Selector) -> Int32
    let original = unsafeBitCast(method_getImplementation(method), to: AppearStateIMP.self)
    let encoding = method_getTypeEncoding(method)

    let block: @convention(block) (AnyObject) -> Int32 = { receiver in
      if Thread.isMainThread {
        let shouldSpoof = MainActor.assumeIsolated {
          KeyboardViewServiceHeightBridge.shared.spoofedAppearStateController === (receiver as? UIViewController)
        }
        if shouldSpoof { return 1 }
      }
      return original(receiver, sel)
    }

    let newIMP = imp_implementationWithBlock(block as Any)
    appearStateHookInstalled = class_addMethod(controllerClass, sel, newIMP, encoding)
  }

  private func installHostReadyHook() {
    guard let operatorClass: AnyClass = NSClassFromString("_UIViewServiceViewControllerOperator") else { return }
    let sel = NSSelectorFromString("__hostReadyToReceiveMessagesFromServiceViewController")
    guard let method = KeyboardObjCRuntime.verifyMethod(
      class_getInstanceMethod(operatorClass, sel),
      returnPrefixes: ["v"]
    ) else { return }

    typealias HostReadyIMP = @convention(c) (AnyObject, Selector) -> Void
    let original = unsafeBitCast(method_getImplementation(method), to: HostReadyIMP.self)
    let encoding = method_getTypeEncoding(method)

    let block: @convention(block) (AnyObject) -> Void = { receiver in
      original(receiver, sel)
      guard Thread.isMainThread else { return }
      MainActor.assumeIsolated {
        guard let container = receiver as? UIViewController else { return }
        for child in container.children {
          (child as? KeyboardViewServiceHostReadyObserver)?.handleViewServiceHostReady()
        }
      }
    }

    let newIMP = imp_implementationWithBlock(block as Any)
    _ = class_replaceMethod(operatorClass, sel, newIMP, encoding)
    hostReadyHookInstalled = true
  }
}

/// 首帧原子渲染锁：在高度协商切换瞬间打开一层 `CATransaction`，避免半高/旧高度中间帧落到合成器，
/// 并在下一轮主队列或超时保护（默认 0.1 s）时原子 `commit()` + `flush()`。
@MainActor
final class KeyboardFirstFrameHold {
  private let safetyTimeout: TimeInterval
  private let nowProvider: () -> TimeInterval
  private let transactionBegin: () -> Void
  private let transactionCommitAndFlush: () -> Void

  private(set) var isHolding = false
  private(set) var lastHoldDurationMs = 0
  private(set) var lastHoldTimedOut = false
  private var holdStartedAt: TimeInterval = 0
  private var generation: UInt64 = 0
  private var timeoutWorkItem: DispatchWorkItem?

  init(
    safetyTimeout: TimeInterval = 0.1,
    nowProvider: @escaping () -> TimeInterval = { CACurrentMediaTime() },
    transactionBegin: @escaping () -> Void = { CATransaction.begin() },
    transactionCommitAndFlush: @escaping () -> Void = {
      CATransaction.commit()
      CATransaction.flush()
    }
  ) {
    self.safetyTimeout = safetyTimeout
    self.nowProvider = nowProvider
    self.transactionBegin = transactionBegin
    self.transactionCommitAndFlush = transactionCommitAndFlush
  }

  deinit {
    timeoutWorkItem?.cancel()
  }

  /// 打开首帧锁并排期自动释放（重复调用自动续期而不叠加多余 `begin()`）。
  func begin() {
    generation &+= 1
    let token = generation
    if !isHolding {
      isHolding = true
      holdStartedAt = nowProvider()
      lastHoldDurationMs = 0
      lastHoldTimedOut = false
      transactionBegin()
    }
    timeoutWorkItem?.cancel()
    let watchdog = DispatchWorkItem { [weak self] in
      self?.release(expectedGeneration: token, timedOut: true)
    }
    timeoutWorkItem = watchdog
    DispatchQueue.main.async { [weak self] in
      self?.release(expectedGeneration: token, timedOut: false)
    }
    DispatchQueue.main.asyncAfter(deadline: .now() + safetyTimeout, execute: watchdog)
  }

  /// 立即提交并释放当前首帧锁（幂等；离场或销毁前必调，防止未配对事务泄漏）。
  func releaseIfNeeded() {
    generation &+= 1
    timeoutWorkItem?.cancel()
    timeoutWorkItem = nil
    guard isHolding else { return }
    finishHold(timedOut: false)
  }

  /// 当前持锁耗时（毫秒）：仍在持锁中时按当前时间计算，已释放则返回最近一次完整持锁耗时。
  var currentOrLastHoldDurationMs: Int {
    guard isHolding, holdStartedAt > 0 else { return lastHoldDurationMs }
    return max(0, Int(((nowProvider() - holdStartedAt) * 1000.0).rounded()))
  }

  private func release(expectedGeneration: UInt64, timedOut: Bool) {
    guard isHolding, generation == expectedGeneration else { return }
    timeoutWorkItem?.cancel()
    timeoutWorkItem = nil
    finishHold(timedOut: timedOut)
  }

  private func finishHold(timedOut: Bool) {
    isHolding = false
    lastHoldTimedOut = timedOut
    if holdStartedAt > 0 {
      lastHoldDurationMs = max(0, Int(((nowProvider() - holdStartedAt) * 1000.0).rounded()))
    } else {
      lastHoldDurationMs = 0
    }
    transactionCommitAndFlush()
  }
}

/// 全屏挂载占位不是真实键盘帧，不能记为跳变或触发高度修复。
private func isMeasuredKeyboardHeight(_ height: CGFloat, viewportHeight: CGFloat) -> Bool {
  height.isFinite && height > 0 && (viewportHeight <= 0 || abs(height - viewportHeight) >= 2)
}

/// 单次键盘展示周期的高度协商与帧跳变遥测记录器：
/// 仅在检测到非全屏有效键盘高度之间发生 `>= 1 pt` 跳变时追加 `height_frame`，
/// 并在 `viewDidAppear` 落定时写入一条脱敏 ASCII `height_offer` 摘要供真机排障定位。
@MainActor
final class KeyboardHeightTelemetry {
  private let nowProvider: () -> TimeInterval
  private let logSink: (String) -> Void

  private var presentationStartedAt: TimeInterval = 0
  private(set) var initialHeight: Int?
  private var lastObservedHeight: CGFloat?
  private(set) var jumpCount = 0
  private(set) var hasLoggedOffer = false

  init(
    nowProvider: @escaping () -> TimeInterval = { CACurrentMediaTime() },
    logSink: @escaping (String) -> Void = { DiagnosticLog.shared.write($0) }
  ) {
    self.nowProvider = nowProvider
    self.logSink = logSink
  }

  /// 开始新一轮展示周期的采样计时与计数复位。
  func beginPresentation() {
    presentationStartedAt = nowProvider()
    initialHeight = nil
    lastObservedHeight = nil
    jumpCount = 0
    hasLoggedOffer = false
  }

  /// 采样当前视图高度；忽略 `<= 0` 或屏幕全高占位尺寸，仅在有效高度变化时记录 `height_frame`。
  func sampleViewHeight(_ height: CGFloat, phase: String, hostPID: Int32, viewportHeight: CGFloat) {
    guard isMeasuredKeyboardHeight(height, viewportHeight: viewportHeight) else { return }
    let rounded = Int(height.rounded())
    guard rounded > 0 else { return }
    guard let previous = lastObservedHeight else {
      initialHeight = rounded
      lastObservedHeight = height
      return
    }
    // 先比原始点数，再四舍五入显示，避免 267.49 → 267.51 被算成 1 pt。
    guard abs(height - previous) >= 1 else { return }
    jumpCount += 1
    lastObservedHeight = height
    logSink("height_frame host=\(hostPID) from=\(Int(previous.rounded())) to=\(rounded) phase=\(phase)")
  }

  /// 在展示落定后记录一次本次协商摘要（幂等）。
  func recordOfferIfNeeded(
    hostPID: Int32,
    stripHeight: CGFloat?,
    requestedHeight: CGFloat,
    settledHeight: CGFloat,
    holdDurationMs: Int,
    holdTimedOut: Bool
  ) {
    guard !hasLoggedOffer else { return }
    hasLoggedOffer = true
    let stripTag = stripHeight.map { Int($0.rounded()) } ?? -1
    let initTag = initialHeight ?? -1
    let askedTag = requestedHeight.isFinite && requestedHeight > 0 ? Int(requestedHeight.rounded()) : -1
    let settledTag = settledHeight.isFinite && settledHeight > 0 ? Int(settledHeight.rounded()) : -1
    let elapsedMs = presentationStartedAt > 0
      ? max(0, Int(((nowProvider() - presentationStartedAt) * 1000.0).rounded()))
      : 0
    logSink(
      "height_offer host=\(hostPID) strip=\(stripTag) init=\(initTag) asked=\(askedTag) settled=\(settledTag) jumps=\(jumpCount) ms=\(elapsedMs) holdMs=\(holdDurationMs) holdTimeout=\(holdTimedOut ? 1 : 0)"
    )
  }

  /// 离场或销毁时清空本轮状态。
  func reset() {
    presentationStartedAt = 0
    initialHeight = nil
    lastObservedHeight = nil
    jumpCount = 0
    hasLoggedOffer = false
  }
}

/// 键盘弹出后的四档高度自检与 `1 pt / 0.25 s` `heightNudge` 兜底修复器：
/// 防止极端宿主在首次或切回时忽略高度约束更新而卡在旧高度。
@MainActor
final class KeyboardHeightGuard {
  static let defaultCheckDelays: [TimeInterval] = [0.35, 1.0, 2.5, 4.0]
  static let defaultNudgeAmount: CGFloat = 1.0
  static let defaultNudgeDuration: TimeInterval = 0.25
  static let defaultMaxRepairs = 3
  static let tolerance: CGFloat = 0.5

  private let checkDelays: [TimeInterval]
  private let nudgeAmount: CGFloat
  private let nudgeDuration: TimeInterval
  private let maxRepairs: Int
  private let nowProvider: () -> TimeInterval

  private(set) var heightNudge: CGFloat = 0
  private(set) var repairCount = 0
  private(set) var isChecking = false
  private var checkGeneration: UInt64 = 0
  private var revertGeneration: UInt64 = 0
  private var quietUntil: TimeInterval = 0
  private var scheduledChecks: [DispatchWorkItem] = []
  private var revertWorkItem: DispatchWorkItem?

  /// 外部提供的状态读取与动作回调（全部不强引用宿主控制器）。
  var isActive: (() -> Bool)?
  var isTransitioningSize: (() -> Bool)?
  var currentActualHeight: (() -> CGFloat)?
  var currentExpectedHeight: (() -> CGFloat)?
  var onApplyNudge: ((CGFloat) -> Void)?

  init(
    checkDelays: [TimeInterval] = KeyboardHeightGuard.defaultCheckDelays,
    nudgeAmount: CGFloat = KeyboardHeightGuard.defaultNudgeAmount,
    nudgeDuration: TimeInterval = KeyboardHeightGuard.defaultNudgeDuration,
    maxRepairs: Int = KeyboardHeightGuard.defaultMaxRepairs,
    nowProvider: @escaping () -> TimeInterval = { CACurrentMediaTime() }
  ) {
    self.checkDelays = checkDelays
    self.nudgeAmount = nudgeAmount
    self.nudgeDuration = nudgeDuration
    self.maxRepairs = maxRepairs
    self.nowProvider = nowProvider
  }

  deinit {
    for item in scheduledChecks { item.cancel() }
    revertWorkItem?.cancel()
  }

  /// 排期新一轮高度巡检（会先取消旧轮次的定时器）。
  func scheduleChecks() {
    cancelChecksOnly()
    checkGeneration &+= 1
    repairCount = 0
    isChecking = true
    let generation = checkGeneration

    for delay in checkDelays {
      let item = DispatchWorkItem { [weak self] in
        self?.performCheck(generation: generation)
      }
      scheduledChecks.append(item)
      DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }
  }

  /// 暂停并清理所有巡检与未归零的微调（离场或销毁时调用）。
  func cancel() {
    cancelChecksOnly()
    revertGeneration &+= 1
    revertWorkItem?.cancel()
    revertWorkItem = nil
    if heightNudge != 0 {
      heightNudge = 0
      onApplyNudge?(0)
    }
  }

  /// 执行单次高度核验；偏离目标超过 `0.5 pt` 且未达上限时触发一次 `+1 pt` 微调并在 `0.25 s` 后自动还原。
  func performCheck(generation: UInt64? = nil) {
    if let generation, generation != checkGeneration { return }
    guard isActive?() == true else { return }
    guard isTransitioningSize?() != true else { return }

    // 处于微调生效或刚还原后的静默窗口内时延后复检，避免叠加震荡。
    if heightNudge != 0 || nowProvider() <= quietUntil {
      let currentGen = checkGeneration
      let retry = DispatchWorkItem { [weak self] in
        self?.performCheck(generation: currentGen)
      }
      scheduledChecks.append(retry)
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: retry)
      return
    }

    guard let actual = currentActualHeight?(), let expected = currentExpectedHeight?(),
          actual.isFinite, actual > 0, expected.isFinite, expected > 0 else {
      return
    }

    if abs(actual - expected) <= Self.tolerance {
      // 已稳态贴合目标高度，提前结束本轮巡检。
      cancelChecksOnly()
      return
    }

    guard repairCount < maxRepairs else {
      isChecking = false
      DiagnosticLog.shared.write("height_guard_exhausted actual=\(Int(actual.rounded())) expected=\(Int(expected.rounded()))")
      return
    }

    repairCount += 1
    DiagnosticLog.shared.write("height_guard_nudge count=\(repairCount) actual=\(Int(actual.rounded())) expected=\(Int(expected.rounded()))")
    triggerNudge()
  }

  private func triggerNudge() {
    revertGeneration &+= 1
    revertWorkItem?.cancel()
    heightNudge = nudgeAmount
    onApplyNudge?(nudgeAmount)

    let token = revertGeneration
    let revert = DispatchWorkItem { [weak self] in
      guard let self, self.revertGeneration == token else { return }
      self.heightNudge = 0
      self.quietUntil = self.nowProvider() + self.nudgeDuration
      self.onApplyNudge?(0)
    }
    revertWorkItem = revert
    DispatchQueue.main.asyncAfter(deadline: .now() + nudgeDuration, execute: revert)
  }

  private func cancelChecksOnly() {
    checkGeneration &+= 1
    isChecking = false
    for item in scheduledChecks { item.cancel() }
    scheduledChecks.removeAll()
  }
}

/// 挂接在每个 `KeyboardViewController` 实例上的顶部系统带与高度防跳变协调器。
/// 将全部状态机、宿主探测、首帧同步与兜底修复收口在独立类型中，保持 `KeyboardViewController.swift` 轻量。
@MainActor
final class KeyboardTopBandCoordinator {
  private weak var controller: UIViewController?
  private let topBand: KeyboardTopBand
  private let bridge: KeyboardViewServiceHeightBridge
  private let logSink: (String) -> Void

  private static let validationHeightTraceEnabled =
    Bundle.main.object(forInfoDictionaryKey: "MSIMEValidationHeightTrace") as? Bool == true
  private static let validationHeightLogger = Logger(subsystem: "com.rayc.corvid.validation", category: "KeyboardHeight")
  private enum HeightTracePhase: String {
    case ready, willAppear, didAppear, disappear, resign, active, handoff, arbiter, layout, push
  }
  private static let validationRun = UInt32.random(in: 1...UInt32.max)
  private static var nextValidationControllerNumber = 0
  private(set) lazy var validationControllerNumber: Int = {
    Self.nextValidationControllerNumber += 1
    return Self.nextValidationControllerNumber
  }()
  private(set) var validationPresentation = 0
  private var validationLockedInPresentation: Int?
  private var validationLockedSource: Int?
  private var validationStripFromCache = false
  var validationPaddingSample: (() -> (value: CGFloat, source: Int, cut: CGFloat?)?)?
  private var lastHeightTraceByPhase: [HeightTracePhase: String] = [:]
  var allowsValidationHeightTrace: (() -> Bool)?

  var useSystemHeightNegotiation = Bundle.main.object(forInfoDictionaryKey: "MSIMEValidationSystemSizing") as? Bool == true
  // Acceptance-only A/B: keep view fitting and constraints, but omit the separate controller size hint.
  var useIntrinsicHeightOnly = Bundle.main.object(forInfoDictionaryKey: "MSIMEValidationIntrinsicHeightOnly") as? Bool == true

  let firstFrameHold = KeyboardFirstFrameHold()
  let heightTelemetry: KeyboardHeightTelemetry
  let heightGuard = KeyboardHeightGuard()

  /// 当前宿主应用进程 PID（首次可见或 `hostReady` 时懒解析并缓存）。
  private(set) var hostPID: Int32 = 0
  /// 当前宿主 Bundle ID（由 `_UIViewServiceViewControllerOperator._hostBundleID` 懒解析，供精确识别 `com.apple.Spotlight`）。
  private(set) var hostBundleID: String?
  /// 本控制器当前生效的顶部系统带判定值：`0`、`17` 或尚未判定时的 `nil`。
  private(set) var resolvedStripHeight: CGFloat?
  /// 单次展示周期内外部总高度锁定标志：高度提交给宿主后置为 true，在屏期间禁止再修改外部高度。
  private(set) var isPresentationHeightLocked = false
  /// 单次展示周期内锁定的宿主顶部留白（pt）：防止在屏期间因 `viewSafeAreaInsetsDidChange` 延迟到来而二次改高。
  private(set) var lockedHostTopPadding: CGFloat?
  /// 最近一次已送入稳态判定的仲裁器序号，避免重复计算。
  private var measuredReadingSequence: UInt64 = 0
  /// `viewDidAppear` 完成前已存在的仲裁器读数序号上限：常规 App 不得拿进场前遗留的 `h ≈ 338` 占位读数做稳态降级。
  private var preAppearReadingSequence: UInt64 = 0
  /// 标记本轮展示是否已在 `hostReady` 启动遥测计时，避免 `viewWillAppear` 重复重置初始高度与跳变计数。
  private var hasStartedTelemetryFromHostReady = false
  /// 宿主退后台触发自动收起的时间戳，1 秒内防重入。
  private var dismissedForLeaveAt: TimeInterval = 0
  /// 记录收到 `NSExtensionHostWillResignActive` 时键盘是否仍在屏，防止 `viewWillDisappear` 抢先清零 `isPresented` 导致退后台收起漏触发。
  private var wasPresentedAtWillResignActive = false
  /// 稳态复检定时器列表（0.35 s 与 1.0 s），在动画落定后兜底验证宿主顶部带状态。
  private var steadyStateChecks: [DispatchWorkItem] = []
  /// 单次展示周期内仅记一次 `topband_inconclusive` 诊断日志，避免刷屏。
  private var hasLoggedInconclusiveForPresentation = false
  /// 仅在本控制器首次写入 `topband_bridge` 诊断摘要前为 `false`，用于真机确认 Hook 与推送状态。
  private var hasLoggedBridgeState = false
  /// 当前展示周期是否实际收到过 `__hostReadyToReceiveMessagesFromServiceViewController` 回调。
  private var didReceiveHostReadyForPresentation = false
  /// 当前展示周期是否已走完 `viewDidAppear`，未完成前禁止 `viewDidLayoutSubviews` 用进场前旧读数误降级。
  private var hasCompletedDidAppearForPresentation = false
  /// `hostReady` 异步复推代数标记，离场或正式进场推进后作废过期异步任务。
  private var hostReadyRetryGeneration: UInt64 = 0
  private var lastWillAppearNotifySucceeded: Bool?
  private var lastIsAppearingNotifySucceeded: Bool?
  /// 转屏尺寸过渡期标志：为 true 时暂停稳态测量与 `heightNudge`。
  var isTransitioningSize = false

  // MARK: - 控制器接线回调（均使用 weak self，不引入循环引用）

  var isPortraitPhone: (() -> Bool)?
  var isPresented: (() -> Bool)?
  var isAdjustOverlayOpen: (() -> Bool)?
  var isSecureInputField: (() -> Bool)?
  var currentHostTopPadding: (() -> CGFloat)?
  var currentRequestedHeight: (() -> CGFloat)?
  var expectedHeightsForEarlyCheck: (() -> [CGFloat])?
  var onStripHeightChanged: (() -> Void)?
  var onEnsurePreferredHeightApplied: (() -> Void)?
  var onApplyHeightNudge: ((CGFloat) -> Void)?
  var onDismissForLeave: (() -> Void)?
  /// 读取键盘根视图与顶栏在 `view` 坐标系中的纵向位置与高度（纯数值脱敏诊断，不暴露业务内容）。
  var currentLayoutGeometry: (() -> (rootMinY: CGFloat, rootHeight: CGFloat, barMinY: CGFloat, barHeight: CGFloat))?

  init(
    controller: UIViewController,
    topBand: KeyboardTopBand = .shared,
    bridge: KeyboardViewServiceHeightBridge = .shared,
    logSink: @escaping (String) -> Void = { DiagnosticLog.shared.write($0) }
  ) {
    self.controller = controller
    self.topBand = topBand
    self.bridge = bridge
    self.logSink = logSink
    self.heightTelemetry = KeyboardHeightTelemetry(logSink: logSink)

    heightGuard.isActive = { [weak self] in
      guard let self else { return false }
      return !self.useSystemHeightNegotiation
        && self.isPresented?() == true && self.isAdjustOverlayOpen?() != true
    }
    heightGuard.isTransitioningSize = { [weak self] in
      self?.isTransitioningSize == true
    }
    heightGuard.currentActualHeight = { [weak self] in
      guard let self, let height = self.controller?.viewIfLoaded?.bounds.height,
            isMeasuredKeyboardHeight(height, viewportHeight: self.viewportPortraitSize().height) else { return 0 }
      return height
    }
    heightGuard.currentExpectedHeight = { [weak self] in
      guard let self else { return 0 }
      let requested = self.currentRequestedHeight?() ?? 0
      return max(0, requested - self.heightGuard.heightNudge)
    }
    heightGuard.onApplyNudge = { [weak self] nudge in
      guard let self else { return }
      self.onApplyHeightNudge?(nudge)
      if let vc = self.controller {
        _ = self.bridge.notifyHostOfLayoutSizeChange(for: vc, force: !self.bridge.appearStateHookInstalled)
      }
    }
  }

  deinit {
    for item in steadyStateChecks { item.cancel() }
    // `topBand.listeners` 仅存弱引用，`firstFrameHold` 与 `heightGuard` 各自在 `deinit` 取消任务。
  }

  /// `viewDidLoad` 调用：安装进程级 Hook、注册弱引用仲裁监听，并在首帧约束生效前先做一次 `early`/缓存查表。
  func prepareOnViewDidLoad() {
    guard let controller else { return }
    if !useSystemHeightNegotiation {
      bridge.installHooksIfNeeded(controllerClass: type(of: controller))
    }
    topBand.startIfNeeded()
    guard topBand.isSupportedEnvironment else { return }

    topBand.claimEarlyProbeOwnership(owner: self)
    ensureReadingListenerRegistered()
    runEarlyAndReturnChecks()
    refreshCachedHostStrip(notifyIfChanged: false)
  }

  /// `_UIViewServiceViewControllerOperator.__hostReadyToReceiveMessagesFromServiceViewController` 回调：
  /// 在宿主刚就绪、首帧尚未提交前同步完成连接保活、`early` 抢判、高度应用与 ViewService 推送，
  /// 并追加一次主队列首轮复推（宿主在发送 `__hostReady...` 后才创建 `_sizeTrackingView`，同步推送会被丢弃）。
  func handleViewServiceHostReady() {
    guard let controller else { return }
    didReceiveHostReadyForPresentation = true
    traceValidationHeight(.ready)
    if hasCompletedDidAppearForPresentation, isPresented?() == true,
       controller.viewIfLoaded?.window != nil {
      // UIKit can retain the visible keyboard without starting another appearance cycle.
      // This callback targets the controller attached to the new host, not the previous owner.
      if topBand.isSupportedEnvironment { topBand.claimEarlyProbeOwnership(owner: self) }
      reconcileVisibleHost(reassertHeight: true)
      return
    }
    let portraitPhone = (isPortraitPhone?() == true)
    if portraitPhone {
      heightTelemetry.beginPresentation()
      hasStartedTelemetryFromHostReady = true
    }
    guard topBand.isSupportedEnvironment else { return }
    refreshHostIdentityForPresentation()
    topBand.claimEarlyProbeOwnership(owner: self)
    ensureReadingListenerRegistered()
    topBand.ensureArbiterConnectionAlive()
    runEarlyAndReturnChecks()
    refreshCachedHostStrip(notifyIfChanged: true)
    onEnsurePreferredHeightApplied?()

    _ = pushHeightToHost(for: controller)
    hostReadyRetryGeneration &+= 1
    let retryGeneration = hostReadyRetryGeneration
    DispatchQueue.main.async { [weak self] in
      guard let self,
            self.hostReadyRetryGeneration == retryGeneration,
            !self.isPresentationHeightLocked,
            self.topBand.isSupportedEnvironment,
            let vc = self.controller else { return }
      self.runEarlyAndReturnChecks()
      self.refreshCachedHostStrip(notifyIfChanged: true)
      self.onEnsurePreferredHeightApplied?()
      _ = self.pushHeightToHost(for: vc)
    }
    firstFrameHold.begin()
    if portraitPhone, let view = controller.viewIfLoaded {
      sampleTelemetryHeight(view.bounds.height, phase: "host_ready")
    }
  }

  /// `viewWillAppear` 前半段：在布局刷新与 `updateKeyboardLayoutIfNeeded()` 之前解封并同步宿主顶部带状态。
  func syncHostStripBeforeLayout() {
    validationPresentation += 1
    dismissedForLeaveAt = 0
    wasPresentedAtWillResignActive = false
    hasLoggedInconclusiveForPresentation = false
    isPresentationHeightLocked = false
    lockedHostTopPadding = nil
    hasCompletedDidAppearForPresentation = false
    preAppearReadingSequence = topBand.latestReading?.sequence ?? 0
    lastWillAppearNotifySucceeded = nil
    lastIsAppearingNotifySucceeded = nil
    if isPortraitPhone?() == true {
      if hasStartedTelemetryFromHostReady {
        hasStartedTelemetryFromHostReady = false
      } else {
        heightTelemetry.beginPresentation()
      }
    } else {
      hasStartedTelemetryFromHostReady = false
      heightTelemetry.reset()
    }
    guard topBand.isSupportedEnvironment else { return }
    refreshHostIdentityForPresentation()
    topBand.claimEarlyProbeOwnership(owner: self)
    ensureReadingListenerRegistered()
    topBand.ensureArbiterConnectionAlive()
    runEarlyAndReturnChecks()
    refreshCachedHostStrip(notifyIfChanged: true)
  }

  /// `viewWillAppear` 后半段：在布局与高度约束更新完成后，向 ViewService 同步推送首帧高度并锁定本轮展示高度。
  func pushHeightOnViewWillAppear() {
    hostReadyRetryGeneration &+= 1
    preAppearReadingSequence = max(preAppearReadingSequence, topBand.latestReading?.sequence ?? 0)
    if isPortraitPhone?() == true, let viewHeight = controller?.viewIfLoaded?.bounds.height {
      sampleTelemetryHeight(viewHeight, phase: "will_appear")
    }
    guard let controller else {
      lockPresentationHeight()
      return
    }
    if topBand.isSupportedEnvironment {
      lastWillAppearNotifySucceeded = pushHeightToHost(for: controller)
    }
    lockPresentationHeight()
    traceValidationHeight(.willAppear)
  }

  /// `viewIsAppearing` 调用：子视图已挂载入 `operator.view` 且首帧尚未提交，再次同步通知宿主以免 `addSubview`/`setFrame` 覆盖首帧高度。
  func handleViewIsAppearing() {
    // 父级连接可能在 viewWillAppear 后才切换。只在首帧前且宿主确实变化时重锁，
    // 同一宿主的迟到读数不允许改变已经提交的展示高度。
    if !hasCompletedDidAppearForPresentation,
       topBand.isSupportedEnvironment, isPortraitPhone?() == true,
       refreshHostIdentityForPresentation(requireResolvedChange: true) {
      isPresentationHeightLocked = false
      lockedHostTopPadding = nil
      runEarlyAndReturnChecks()
      refreshCachedHostStrip(notifyIfChanged: false)
      onEnsurePreferredHeightApplied?()
      lockPresentationHeight()
    }
    if isPortraitPhone?() == true, let viewHeight = controller?.viewIfLoaded?.bounds.height {
      sampleTelemetryHeight(viewHeight, phase: "is_appearing")
    }
    guard let controller, topBand.isSupportedEnvironment else { return }
    lastIsAppearingNotifySucceeded = pushHeightToHost(for: controller)
  }

  /// `viewWillAppear` 完整入口（兼容单测与直接调用）：依次完成顶部带同步与高度推送。
  func handleViewWillAppear() {
    syncHostStripBeforeLayout()
    pushHeightOnViewWillAppear()
  }

  /// `viewDidAppear` 调用：锁定在屏高度、写入单次展示高度协商遥测，并启动四档高度自检与稳态验证（真值仅用于下一轮出现）。
  func handleViewDidAppear() {
    let refreshedReading = topBand.isSupportedEnvironment ? topBand.refreshLatestReading() : nil
    preAppearReadingSequence = max(
      preAppearReadingSequence,
      refreshedReading?.sequence ?? topBand.latestReading?.sequence ?? 0
    )
    hasCompletedDidAppearForPresentation = true
    isPresentationHeightLocked = true
    if isPortraitPhone?() == true {
      resolveHostPIDIfNeeded()
      let viewHeight = controller?.viewIfLoaded?.bounds.height ?? 0
      sampleTelemetryHeight(viewHeight, phase: "did_appear")
      let requested = currentRequestedHeight?() ?? 0
      heightTelemetry.recordOfferIfNeeded(
        hostPID: hostPID,
        stripHeight: resolvedStripHeight,
        requestedHeight: requested,
        settledHeight: isMeasuredKeyboardHeight(viewHeight, viewportHeight: viewportPortraitSize().height) ? viewHeight : 0,
        holdDurationMs: firstFrameHold.currentOrLastHoldDurationMs,
        holdTimedOut: firstFrameHold.lastHoldTimedOut
      )
      if !hasLoggedBridgeState && topBand.isSupportedEnvironment {
        hasLoggedBridgeState = true
        let willTag = lastWillAppearNotifySucceeded.map { $0 ? 1 : 0 } ?? -1
        let appTag = lastIsAppearingNotifySucceeded.map { $0 ? 1 : 0 } ?? -1
        logSink(
          "topband_bridge host=\(hostPID) appear=\(bridge.appearStateHookInstalled ? 1 : 0) host_ready=\(bridge.hostReadyHookInstalled ? 1 : 0) ready_hit=\(didReceiveHostReadyForPresentation ? 1 : 0) push_will=\(willTag) push_app=\(appTag)"
        )
      }
    }
    guard topBand.isSupportedEnvironment else { return }
    logGeometrySnapshot(phase: "appear", reading: refreshedReading ?? topBand.latestReading)
    traceValidationHeight(.didAppear)
    heightGuard.scheduleChecks()
    if let reading = refreshedReading {
      evaluateSteadyState(with: reading)
    }
    scheduleSteadyStateRechecks()
  }

  /// 偏好异步重载（`preferences_applied`）或在屏切方案导致请求高度变化 >= 0.5 pt 时，
  /// 在保持本轮 `lockedHostTopPadding` 不变的前提下主动向宿主补推最新目标高度，避免延迟到后续布局阶段才改帧。
  func handleRequestedHeightChanged(from previousHeight: CGFloat, to newHeight: CGFloat) {
    guard newHeight.isFinite, newHeight > 0 else { return }
    let changed = !previousHeight.isFinite || previousHeight <= 0 || abs(newHeight - previousHeight) >= 0.5
    guard changed else { return }
    guard let controller, topBand.isSupportedEnvironment, isPresented?() == true else { return }
    _ = pushHeightToHost(for: controller)
    resolveHostPIDIfNeeded()
    if hostPID > 0 {
      let seq = topBand.latestReading?.sequence ?? 0
      topBand.hostStore.recordLastRequestedHeight(newHeight, for: hostPID, sequence: seq)
    }
  }

  /// `viewDidLayoutSubviews` 调用：采样真实视图高度变化并触发一次稳态几何验证（若已在屏则只记缓存、不改当前高度）。
  func handleViewDidLayoutSubviews() {
    traceValidationHeight(.layout)
    if isPortraitPhone?() == true, let viewHeight = controller?.viewIfLoaded?.bounds.height {
      sampleTelemetryHeight(viewHeight, phase: "layout")
    }
    guard topBand.isSupportedEnvironment else { return }
    if let reading = topBand.latestReading {
      evaluateSteadyState(with: reading)
    }
  }

  /// `viewWillDisappear` 调用：解除展示期高度锁定、重置遥测、释放首帧锁、停止巡检与监听，并记录宿主最后有效高度。
  func handleViewWillDisappear() {
    traceValidationHeight(.disappear)
    lastHeightTraceByPhase.removeAll(keepingCapacity: true)
    hostReadyRetryGeneration &+= 1
    isPresentationHeightLocked = false
    lockedHostTopPadding = nil
    hasCompletedDidAppearForPresentation = false
    preAppearReadingSequence = 0
    hasStartedTelemetryFromHostReady = false
    didReceiveHostReadyForPresentation = false
    lastWillAppearNotifySucceeded = nil
    lastIsAppearingNotifySucceeded = nil
    heightTelemetry.reset()
    firstFrameHold.releaseIfNeeded()
    heightGuard.cancel()
    cancelSteadyStateRechecks()
    topBand.removeReadingListener(owner: self)
    if topBand.isSupportedEnvironment, let height = currentRequestedHeight?(), height > 0 {
      resolveHostPIDIfNeeded()
      if hostPID > 0 {
        let seq = topBand.latestReading?.sequence ?? 0
        topBand.hostStore.recordLastRequestedHeight(height, for: hostPID, sequence: seq)
      }
    }
  }

  /// `NSExtensionHostWillResignActive` 调用：记录失活瞬间键盘是否在屏并预解析宿主 PID（不在此处直接收起，避免误伤控制/通知中心）。
  func handleHostWillResignActive() {
    traceValidationHeight(.resign)
    guard topBand.isSupportedEnvironment, topBand.isLeaveDismissEnabled else { return }
    guard isPresented?() == true, isPortraitPhone?() == true, isSecureInputField?() != true else {
      wasPresentedAtWillResignActive = false
      return
    }
    wasPresentedAtWillResignActive = true
    resolveHostPIDIfNeeded()
  }

  /// `NSExtensionHostDidBecomeActive` 调用：清零失活在屏标记。
  func handleHostDidBecomeActive() {
    wasPresentedAtWillResignActive = false
    reconcileVisibleHost(reassertHeight: true)
    traceValidationHeight(.active)
  }

  /// 宿主退后台离场调用：在 iOS 26/27 竖屏非密码框下主动收起键盘并登记待返回核验，防止切回宿主后残留旧高度。
  func handleHostDidEnterBackground() {
    let activeOrJustResigned = (isPresented?() == true) || wasPresentedAtWillResignActive
    wasPresentedAtWillResignActive = false
    guard topBand.isSupportedEnvironment, topBand.isLeaveDismissEnabled else { return }
    guard activeOrJustResigned, isPortraitPhone?() == true else { return }
    guard isSecureInputField?() != true else { return }
    let now = CACurrentMediaTime()
    guard dismissedForLeaveAt == 0 || (now - dismissedForLeaveAt) >= 1.0 else { return }

    resolveHostPIDIfNeeded()
    dismissedForLeaveAt = now
    let seq = topBand.refreshLatestReading()?.sequence ?? topBand.latestReading?.sequence ?? 0
    if hostPID > 0 {
      topBand.hostStore.markPendingReturn(for: hostPID, sequence: seq)
    }
    logSink("topband_leave_dismiss host=\(hostPID) presented=\(isPresented?() == true ? 1 : 0)")
    onDismissForLeave?()
  }

  // MARK: - 内部探测与同步流程

  @discardableResult
  private func pushHeightToHost(for controller: UIViewController) -> Bool {
    if let shell = controller.viewIfLoaded as? ValidationKeyboardSizingShell {
      shell.invalidateIntrinsicContentSize()
    } else {
      (controller.viewIfLoaded as? KeyboardInputView)?.invalidateIntrinsicContentSize()
    }
    let pushed = !useSystemHeightNegotiation
      && bridge.notifyHostOfLayoutSizeChange(for: controller, force: !bridge.appearStateHookInstalled)
    traceValidationHeight(.push, sent: pushed)
    return pushed
  }

  // Only the separately packaged validation keyboard emits this diagnostic. Neither
  // input context, host identifiers nor input text are recorded or sent anywhere.
  private func traceValidationHeight(_ phase: HeightTracePhase, sent: Bool? = nil) {
    guard Self.validationHeightTraceEnabled, allowsValidationHeightTrace?() == true,
          isPortraitPhone?() == true, let controller, let view = controller.viewIfLoaded else { return }
    let reading = topBand.latestReading
    let op = bridge.hostOperatorMetrics(for: controller)
    func pt(_ value: CGFloat?) -> String {
      guard let value, value.isFinite else { return "-" }
      return String(format: "%.1f", Double(value))
    }
    let hostKind = hostBundleID == nil ? 0 : (isSpotlightHost ? 1 : 2)
    let arbiterMatches = hostPID > 0 && reading?.hostPID == hostPID
    let liveHostMatches = hostPID > 0 && topBand.resolveHostPID(for: controller) == hostPID
    let shell = view as? ValidationKeyboardSizingShell
    let padding = validationPaddingSample?()
    // 0=无读数，1=尚未确认属于本轮，2=当前宿主在进场以后更新。
    let freshness = reading.map {
      arbiterMatches && $0.onScreen && $0.sequence > preAppearReadingSequence ? 2 : 1
    } ?? 0
    let snapshot = "host=\(hostKind) match=\(arbiterMatches ? 1 : 0) live=\(liveHostMatches ? 1 : 0) "
      + "on=\(reading?.onScreen == true ? 1 : 0) lock=\(isPresentationHeightLocked ? 1 : 0) "
      + "ask=\(pt(currentRequestedHeight?())) view=\(pt(view.bounds.height)) "
      + "sys=\(pt(reading?.keyboardPosition.height)) iav=\(pt(reading?.iavHeight)) "
      + "op=\(pt(op?.viewHeight))/\(pt(op?.preferredHeight)) pad=\(pt(lockedHostTopPadding ?? resolvedStripHeight)) "
      + "root=\(pt(currentLayoutGeometry?().rootHeight)) sent=\(sent.map { $0 ? 1 : 0 } ?? -1)"
      + " run=\(Self.validationRun) ctl=\(validationControllerNumber) pres=\(validationPresentation) "
      + " src=\(padding?.source ?? 0) used=\(pt(padding?.value)) cut=\(pt(padding?.cut)) "
      + " safe=\(pt(view.safeAreaInsets.top)) nudge=\(pt(heightGuard.heightNudge)) "
      + " cache=\(validationStripFromCache ? 1 : 0) fresh=\(freshness) "
      + " lockpres=\(lockedHostTopPadding == nil ? -1 : validationLockedInPresentation ?? -1) "
      + " locksrc=\(lockedHostTopPadding == nil ? 0 : validationLockedSource ?? 0)"
      + " native=\(shell == nil ? 0 : 1) target=\(pt(shell?.targetKeyboardHeight)) fit=\(shell?.fittingRequests ?? 0)"
    if phase == .layout || phase == .arbiter {
      guard snapshot != lastHeightTraceByPhase[phase] else { return }
      lastHeightTraceByPhase[phase] = snapshot
    }
    Self.validationHeightLogger.notice("IBOARD_HEIGHT_TRACE \(phase.rawValue, privacy: .public) \(snapshot, privacy: .public)")
  }

  private func lockPresentationHeight() {
    if lockedHostTopPadding == nil, isPortraitPhone?() == true {
      if Self.validationHeightTraceEnabled {
        validationLockedInPresentation = validationPresentation
        validationLockedSource = allowsValidationHeightTrace?() == true ? validationPaddingSample?()?.source : nil
      }
      lockedHostTopPadding = currentHostTopPadding?()
    }
    isPresentationHeightLocked = true
  }

  private func sampleTelemetryHeight(_ height: CGFloat, phase: String) {
    if hostPID <= 0, topBand.isSupportedEnvironment {
      resolveHostPIDIfNeeded()
    }
    heightTelemetry.sampleViewHeight(
      height,
      phase: phase,
      hostPID: hostPID,
      viewportHeight: viewportPortraitSize().height
    )
  }

  private func ensureReadingListenerRegistered() {
    topBand.addReadingListener(owner: self) { [weak self] reading in
      self?.handleArbiterReading(reading)
    }
  }

  private func scheduleSteadyStateRechecks() {
    cancelSteadyStateRechecks()
    for (index, delay) in [0.35, 1.0].enumerated() {
      let item = DispatchWorkItem { [weak self] in
        guard let self, self.topBand.isSupportedEnvironment else { return }
        guard self.isPresented?() == true else { return }
        self.topBand.ensureArbiterConnectionAlive()
        let latest = self.topBand.refreshLatestReading()
        if index == 0 {
          self.logGeometrySnapshot(phase: "steady", reading: latest)
        }
        if let reading = latest {
          self.evaluateSteadyState(with: reading)
        }
      }
      steadyStateChecks.append(item)
      DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }
  }

  /// 输出单行纯数值全链路几何快照，供真机对比「首次进 App」与「退后台重进」各层高度差异（不含任何文本或 Bundle ID）。
  private func logGeometrySnapshot(phase: String, reading: KeyboardTopBandArbiterReading?) {
    guard isPortraitPhone?() == true, let controller, let view = controller.viewIfLoaded else { return }
    resolveHostPIDIfNeeded()
    let rpid = reading?.hostPID ?? 0
    let hpid = reading?.arbiterHostPID ?? 0
    let on = (reading?.onScreen == true) ? 1 : 0
    let seq = reading?.sequence ?? 0
    let wx = Int((reading?.keyboardPosition.minX ?? 0).rounded())
    let wy = Int((reading?.keyboardPosition.minY ?? 0).rounded())
    let ww = Int((reading?.keyboardPosition.width ?? 0).rounded())
    let wh = Int((reading?.keyboardPosition.height ?? 0).rounded())
    let iav = Int((reading?.iavHeight ?? 0).rounded())
    let wIAV = Int((reading?.positionWithIAVHeight ?? 0).rounded())
    let wRIAV = Int((reading?.positionWithRemoteIAVHeight ?? 0).rounded())
    let vy = Int(view.frame.minY.rounded())
    let vh = Int(view.bounds.height.rounded())
    let sh = Int((view.superview?.bounds.height ?? 0).rounded())
    let ewh = Int((view.window?.bounds.height ?? 0).rounded())
    let op = bridge.hostOperatorMetrics(for: controller)
    let ovh = Int((op?.viewHeight ?? 0).rounded())
    let oph = Int((op?.preferredHeight ?? 0).rounded())
    let st = Int(view.safeAreaInsets.top.rounded())
    let sb = Int(view.safeAreaInsets.bottom.rounded())
    let layout = currentLayoutGeometry?()
    let ry = Int((layout?.rootMinY ?? -1).rounded())
    let rh = Int((layout?.rootHeight ?? -1).rounded())
    let by = Int((layout?.barMinY ?? -1).rounded())
    let bh = Int((layout?.barHeight ?? -1).rounded())
    let pad = Int((currentHostTopPadding?() ?? 0).rounded())
    logSink(
      "topband_geom phase=\(phase) host=\(hostPID) rpid=\(rpid) hpid=\(hpid) on=\(on) seq=\(seq) win=\(wx),\(wy),\(ww),\(wh) iav=\(iav) wIAV=\(wIAV) wRIAV=\(wRIAV) view=\(vy),\(vh) sup=\(sh) extWin=\(ewh) op=\(ovh),\(oph) safe=\(st),\(sb) root=\(ry),\(rh) bar=\(by),\(bh) pad=\(pad)"
    )
  }

  private func cancelSteadyStateRechecks() {
    for item in steadyStateChecks { item.cancel() }
    steadyStateChecks.removeAll()
  }

  private var isSpotlightHost: Bool {
    guard let hostBundleID else { return false }
    return hostBundleID.caseInsensitiveCompare("com.apple.Spotlight") == .orderedSame
  }

  /// 每次新展示先核对宿主：同一个控制器可能从 Spotlight 切到普通 App，不能继续用上次的顶部带。
  /// 新连接若尚未给出 PID，也不能拿旧 App 的 PID 兜底；本轮稍后仍可走原有的懒解析。
  @discardableResult
  private func refreshHostIdentityForPresentation(
    requireResolvedChange: Bool = false,
    matchingPID: Int32? = nil
  ) -> Bool {
    guard let controller else { return false }
    let pid = topBand.resolveHostPID(for: controller)
    guard matchingPID == nil || matchingPID == pid else { return false }
    let bundleID = topBand.resolveHostBundleID(for: controller)
    if requireResolvedChange,
       !(pid > 0 && pid != hostPID),
       !(bundleID != nil && bundleID != hostBundleID) {
      return false
    }
    let changed = pid != hostPID || bundleID != hostBundleID
    if changed { measuredReadingSequence = 0 }
    hostPID = pid
    hostBundleID = bundleID
    return changed
  }

  private func resolveHostPIDIfNeeded() {
    guard let controller else { return }
    if hostPID <= 0 {
      let pid = topBand.resolveHostPID(for: controller)
      if pid > 0 {
        hostPID = pid
      }
    }
    if hostBundleID == nil {
      hostBundleID = topBand.resolveHostBundleID(for: controller)
    }
  }

  private func viewportPortraitSize() -> CGSize {
    if let bounds = controller?.viewIfLoaded?.window?.windowScene?.screen.bounds {
      return CGSize(width: min(bounds.width, bounds.height), height: max(bounds.width, bounds.height))
    }
    let bounds = UIScreen.main.bounds
    return CGSize(width: min(bounds.width, bounds.height), height: max(bounds.width, bounds.height))
  }

  private func refreshCachedHostStrip(notifyIfChanged: Bool) {
    if !isPresentationHeightLocked { validationStripFromCache = false }
    guard isPortraitPhone?() == true else {
      applyResolvedStrip(nil, notifyIfChanged: notifyIfChanged)
      return
    }
    resolveHostPIDIfNeeded()
    let defaultPrior: CGFloat = isSpotlightHost ? 0 : KeyboardTopBandClassifier.systemStripHeight
    guard hostPID > 0 else {
      applyResolvedStrip(defaultPrior, notifyIfChanged: notifyIfChanged)
      return
    }
    // iOS 26/27 上绝大多数常规 App 均带 17 pt 顶部系统带，Spotlight（`com.apple.Spotlight`）默认无顶部带；
    // 按宿主类型给定先验默认值，避免冷启动常规 App 出现 17 pt 死区或 `viewDidLoad` 先按 297 pt 滑出。
    let known = topBand.hostStore.knownStripHeight(for: hostPID)
    if !isPresentationHeightLocked { validationStripFromCache = known != nil }
    applyResolvedStrip(known ?? defaultPrior, notifyIfChanged: notifyIfChanged)
  }

  private func applyResolvedStrip(_ newStrip: CGFloat?, notifyIfChanged: Bool) {
    guard !isPresentationHeightLocked else { return }
    let changed: Bool = {
      switch (resolvedStripHeight, newStrip) {
      case (nil, nil): return false
      case let (lhs?, rhs?): return abs(lhs - rhs) > 0.01
      default: return true
      }
    }()
    guard changed else { return }
    resolvedStripHeight = newStrip
    if notifyIfChanged {
      onStripHeightChanged?()
    }
  }

  private func runEarlyAndReturnChecks() {
    guard isPortraitPhone?() == true else { return }
    resolveHostPIDIfNeeded()
    guard hostPID > 0 else { return }

    // 1) `early` 抢判：用最新仲裁器读数（含 0 pt vs 17 pt 空带规则）提前分类新宿主；
    //    跳过比返场离场序号更早的过期读数，且若已知宿主存在 `17 pt` 顶部带，忽略窗口尚未填充时的瞬时 `h ≈ 0` 读数。
    if let reading = topBand.latestReading,
       reading.onScreen,
       reading.hostPID == hostPID,
       !topBand.hostStore.isStaleReadingBeforeReturn(for: hostPID, sequence: reading.sequence) {
      let lastKnown = topBand.hostStore.lastRequestedHeight(for: hostPID)?.height
      let expected = expectedHeightsForEarlyCheck?() ?? []
      let decision = KeyboardTopBandClassifier.classifyEarly(
        keyboardPosition: reading.keyboardPosition,
        viewportSize: viewportPortraitSize(),
        rawDeviceBottomPadding: topBand.deviceBottomPadding,
        lastKnownHeight: lastKnown,
        expectedHeights: expected
      )
      if decision != .inconclusive {
        // 进场前窗口尚未填充时的瞬时 `h ≈ 0` 读数不能作为 `strip=0` 依据（无论已知 17 pt 还是未知新宿主），
        // 仅当已知或未知宿主拿到非零且不与系统默认高度重合的读数时才写入 `strip=0`。
        if decision == .unpadded {
          let effectiveKnown = topBand.hostStore.knownStripHeight(for: hostPID)
            ?? (isSpotlightHost ? 0 : KeyboardTopBandClassifier.systemStripHeight)
          if reading.keyboardPosition.height < KeyboardTopBandClassifier.tolerance {
            logSink("topband_early_ignored_zero host=\(hostPID)")
          } else if !isSpotlightHost,
                    effectiveKnown == KeyboardTopBandClassifier.systemStripHeight,
                    KeyboardTopBandClassifier.isAmbiguousSystemDefaultHeight(
                      reading.keyboardPosition.height,
                      rawDeviceBottomPadding: topBand.deviceBottomPadding
                    ) {
            logSink("topband_early_ignored_unpadded host=\(hostPID) h=\(Int(reading.keyboardPosition.height.rounded()))")
          } else {
            let changed = topBand.hostStore.record(hostPID: hostPID, padded: false)
            if changed {
              logSink("topband_early host=\(hostPID) strip=0 h=\(Int(reading.keyboardPosition.height.rounded()))")
            }
          }
        } else {
          let padded = (decision == .padded)
          let changed = topBand.hostStore.record(hostPID: hostPID, padded: padded)
          if changed {
            logSink("topband_early host=\(hostPID) strip=\(padded ? 17 : 0) h=\(Int(reading.keyboardPosition.height.rounded()))")
          }
        }
      }
    }

    // 2) `return` 复核：带键盘退后台后重新唤醒时，若仲裁器尚未传回比离场更晚的新读数，
    //    常规 App 在 iOS 27 返场首帧通常会重新加回 `17 pt` 顶部带；保守按 `padded = true` 预置（Spotlight 除外），
    //    并记下离场序号屏障隔离过期旧读数，避免首帧按旧 `0 pt` 弹出后再于 `early`/稳态时突降 `17 pt`。
    if let leaveSeq = topBand.hostStore.consumePendingReturn(for: hostPID) {
      let hasFreshReading: Bool = {
        guard let reading = topBand.latestReading else { return false }
        return reading.onScreen && reading.hostPID == hostPID && reading.sequence > leaveSeq
      }()
      if !hasFreshReading && !isSpotlightHost {
        topBand.hostStore.recordReturnStaleSequenceFloor(leaveSeq, for: hostPID)
        let prevTag = topBand.hostStore.knownStripHeight(for: hostPID).map { Int($0.rounded()) } ?? -1
        let changed = topBand.hostStore.record(hostPID: hostPID, padded: true)
        if changed {
          logSink("topband_return_padded host=\(hostPID) prev=\(prevTag) seq=\(leaveSeq)")
        }
      }
    }
  }

  /// Re-own the locked height on a confirmed cross-app handoff that keeps this keyboard onscreen.
  /// An arbiter snapshot may still carry the outgoing app's geometry, so it cannot choose the new height.
  @discardableResult
  private func reconcileVisibleHost(expectedPID: Int32? = nil, reassertHeight: Bool = false) -> Bool {
    guard topBand.isSupportedEnvironment, isPortraitPhone?() == true,
          hasCompletedDidAppearForPresentation, isPresentationHeightLocked,
          isPresented?() == true, topBand.isEarlyProbeOwner(self),
          !isTransitioningSize, isAdjustOverlayOpen?() != true,
          heightGuard.heightNudge == 0,
          let controller, let view = controller.viewIfLoaded, view.window != nil else { return false }

    if refreshHostIdentityForPresentation(requireResolvedChange: true, matchingPID: expectedPID) {
      validationPresentation += 1
      measuredReadingSequence = topBand.latestReading?.sequence ?? 0
      preAppearReadingSequence = measuredReadingSequence
      isPresentationHeightLocked = false
      lockedHostTopPadding = nil
      refreshCachedHostStrip(notifyIfChanged: false)
      onEnsurePreferredHeightApplied?()
      lockPresentationHeight()
      logSink("topband_visible_handoff")
      traceValidationHeight(.handoff)
    } else {
      let height = view.bounds.height
      let requested = currentRequestedHeight?() ?? 0
      guard reassertHeight, requested.isFinite, requested > 0,
            isMeasuredKeyboardHeight(height, viewportHeight: viewportPortraitSize().height),
            abs(height - requested) >= 0.5 else { return false }
    }

    _ = pushHeightToHost(for: controller)
    heightGuard.scheduleChecks()
    scheduleSteadyStateRechecks()
    return true
  }

  private func handleArbiterReading(_ reading: KeyboardTopBandArbiterReading) {
    traceValidationHeight(.arbiter)
    guard topBand.isSupportedEnvironment else { return }
    // 刚唤醒且尚未锁定本轮展示高度时（未呈现或视图尚未入窗），仅当前归属协调器允许执行 `early` 抢判，防止后台旧实例旁路干扰。
    if !isPresentationHeightLocked && (isPresented?() != true || controller?.viewIfLoaded?.window == nil) {
      guard topBand.isEarlyProbeOwner(self) else { return }
      runEarlyAndReturnChecks()
      refreshCachedHostStrip(notifyIfChanged: true)
      return
    }
    if !hasCompletedDidAppearForPresentation {
      preAppearReadingSequence = max(preAppearReadingSequence, reading.sequence)
      return
    }
    if reading.onScreen, reading.hostPID > 0, reading.hostPID != hostPID,
       reconcileVisibleHost(expectedPID: reading.hostPID) { return }
    evaluateSteadyState(with: reading)
  }

  private func evaluateSteadyState(with reading: KeyboardTopBandArbiterReading) {
    guard hasCompletedDidAppearForPresentation else { return }
    guard reading.sequence != measuredReadingSequence else { return }
    guard reading.onScreen else { return }
    guard isPresented?() == true,
          let view = controller?.viewIfLoaded,
          view.window != nil else { return }
    guard !isTransitioningSize,
          heightGuard.heightNudge == 0,
          isAdjustOverlayOpen?() != true else { return }
    guard isPortraitPhone?() == true else { return }

    resolveHostPIDIfNeeded()
    guard hostPID > 0, reading.hostPID == hostPID else { return }
    guard !topBand.hostStore.isStaleReadingBeforeReturn(for: hostPID, sequence: reading.sequence) else {
      return
    }

    let viewHeight = view.bounds.height
    let requested = currentRequestedHeight?() ?? 0
    guard viewHeight > 0, requested > 0, abs(viewHeight - requested) < KeyboardTopBandClassifier.tolerance else {
      preAppearReadingSequence = max(preAppearReadingSequence, reading.sequence)
      return
    }

    let viewport = viewportPortraitSize()
    let decision = KeyboardTopBandClassifier.classifySteadyState(
      keyboardPosition: reading.keyboardPosition,
      extensionViewHeight: viewHeight,
      viewportSize: viewport,
      rawDeviceBottomPadding: topBand.deviceBottomPadding
    )
    guard decision != .inconclusive else {
      if !hasLoggedInconclusiveForPresentation,
         KeyboardTopBandClassifier.isDockedFullWidthBottom(reading.keyboardPosition, viewportSize: viewport) {
        hasLoggedInconclusiveForPresentation = true
        let pad = Int(KeyboardTopBandClassifier.normalizedBaseBottomPadding(rawDeviceBottomPadding: topBand.deviceBottomPadding).rounded())
        logSink(
          "topband_inconclusive host=\(hostPID) winH=\(Int(reading.keyboardPosition.height.rounded())) winY=\(Int(reading.keyboardPosition.minY.rounded())) viewH=\(Int(viewHeight.rounded())) pad=\(pad)"
        )
      }
      return
    }

    if decision == .unpadded,
       !isSpotlightHost,
       (hostBundleID != nil || reading.sequence <= preAppearReadingSequence),
       KeyboardTopBandClassifier.isAmbiguousSystemDefaultHeight(
         reading.keyboardPosition.height,
         rawDeviceBottomPadding: topBand.deviceBottomPadding
       ) {
      measuredReadingSequence = reading.sequence
      logSink("topband_steady_ignored_ambiguous host=\(hostPID) h=\(Int(reading.keyboardPosition.height.rounded()))")
      return
    }

    // 仅在得出明确结论后才消费该读数序号，避免动画未落定时的过渡读数把当前序号永久锁死。
    measuredReadingSequence = reading.sequence
    topBand.hostStore.recordLastRequestedHeight(viewHeight, for: hostPID, sequence: reading.sequence)

    let padded = (decision == .padded)
    let desiredStrip = decision.stripHeight
    let controllerMismatch: Bool = {
      switch (resolvedStripHeight, desiredStrip) {
      case (nil, nil): return false
      case let (lhs?, rhs?): return abs(lhs - rhs) > 0.01
      default: return true
      }
    }()
    let stateChanged = topBand.hostStore.record(hostPID: hostPID, padded: padded)
    if stateChanged || controllerMismatch {
      // 在屏高度锁定后仅刷新宿主档案给下一轮展示使用，绝不在当前已呈现画面上反向顶高或缩高。
      let deferred = isPresentationHeightLocked
      logSink(
        "topband_measured host=\(hostPID) strip=\(padded ? 17 : 0) winH=\(Int(reading.keyboardPosition.height.rounded())) viewH=\(Int(viewHeight.rounded())) sync=\(controllerMismatch && !stateChanged ? 1 : 0) deferred=\(deferred ? 1 : 0)"
      )
      guard !deferred else { return }
      refreshCachedHostStrip(notifyIfChanged: true)
      view.setNeedsLayout()
      view.layoutIfNeeded()
      if !useSystemHeightNegotiation, let controller {
        _ = bridge.notifyHostOfLayoutSizeChange(for: controller, force: true)
      }
    }
  }
}
