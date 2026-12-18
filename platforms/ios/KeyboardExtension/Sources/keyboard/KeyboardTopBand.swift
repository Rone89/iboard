import Darwin
import Foundation
import ObjectiveC.runtime
import UIKit

/// `_UIKeyboardArbiterClient` 上报的一次系统键盘窗口快照。
struct KeyboardTopBandArbiterReading: Equatable {
  /// 系统仲裁器上报的完整键盘容器在屏幕坐标系下的外框（包含底部安全区与可能存在的 17 pt 顶部系统带）。
  let keyboardPosition: CGRect
  /// 当前持有键盘焦点的宿主应用进程 PID（`processIdentifier`）。
  let hostPID: Int32
  /// 键盘当前是否处于系统认定的在屏状态。
  let onScreen: Bool
  /// 单调递增读数序号，用于去重与离场返回新鲜度比对。
  let sequence: UInt64
  /// 仲裁器回报的 `hostProcessIdentifier`（与 `processIdentifier` 区分，供真机核对宿主归属）。
  let arbiterHostPID: Int32
  /// 仲裁器回报的 `keyboardIAVHeight`（系统助手栏或输入附件栏高度）。
  let iavHeight: CGFloat
  /// 仲裁器回报的 `keyboardPositionWithIAV.height`。
  let positionWithIAVHeight: CGFloat
  /// 仲裁器回报的 `keyboardPositionWithRemoteIAV.height`。
  let positionWithRemoteIAVHeight: CGFloat

  init(
    keyboardPosition: CGRect,
    hostPID: Int32,
    onScreen: Bool,
    sequence: UInt64,
    arbiterHostPID: Int32 = 0,
    iavHeight: CGFloat = 0,
    positionWithIAVHeight: CGFloat = 0,
    positionWithRemoteIAVHeight: CGFloat = 0
  ) {
    self.keyboardPosition = keyboardPosition
    self.hostPID = hostPID
    self.onScreen = onScreen
    self.sequence = sequence
    self.arbiterHostPID = arbiterHostPID
    self.iavHeight = iavHeight
    self.positionWithIAVHeight = positionWithIAVHeight
    self.positionWithRemoteIAVHeight = positionWithRemoteIAVHeight
  }
}

/// 单个宿主进程是否存在 iOS 26/27 顶部 17 pt 系统带的判定结果。
enum KeyboardTopBandDecision: Equatable {
  /// 确认无顶部系统带（如 Spotlight 或旧容器宿主），顶部带高 `0 pt`。
  case unpadded
  /// 确认存在 17 pt 顶部系统带。
  case padded
  /// 当前读数存在自定义 `inputAccessoryView`、浮动/非贴底或过渡态，无法确定，必须忽略防误判。
  case inconclusive

  var stripHeight: CGFloat? {
    switch self {
    case .unpadded: return 0
    case .padded: return KeyboardTopBandClassifier.systemStripHeight
    case .inconclusive: return nil
    }
  }
}

/// iOS 26/27 顶部系统带几何判定纯函数集合，完全无 UIKit 私有依赖，便于单元测试逐分支验证。
enum KeyboardTopBandClassifier {
  /// iOS 26/27 竖屏 iPhone 宿主注入的顶部系统条带高度（pt）。
  static let systemStripHeight: CGFloat = 17.0
  /// `UIKeyboardImpl.deviceSpecificPaddingForInterfaceOrientation:inputMode:` 不可用时的 Face ID 机型兜底值（pt）。
  static let defaultDeviceBottomPadding: CGFloat = 75.0
  /// 几何比对允许的像素取整容差（pt）。
  static let tolerance: CGFloat = 0.5
  /// `early` 规则 1 的高度上界（pt）：扩展视图尚未就位时，仲裁器仅上报 `0 pt` 或 `17 pt`。
  static let earlyStripThreshold: CGFloat = 17.5

  /// 将 `UIKeyboardImpl` 上报的竖屏底部边距归一化为不含顶部 17 pt 系统带的纯底部安全区高度（Face ID 机型：`75 → 58 pt`）。
  static func normalizedBaseBottomPadding(rawDeviceBottomPadding: CGFloat) -> CGFloat {
    guard rawDeviceBottomPadding.isFinite, rawDeviceBottomPadding > 0 else {
      return defaultDeviceBottomPadding - systemStripHeight
    }
    if abs(rawDeviceBottomPadding - defaultDeviceBottomPadding) < tolerance {
      return rawDeviceBottomPadding - systemStripHeight
    }
    return rawDeviceBottomPadding
  }

  /// 校验仲裁器上报的键盘外框是否为贴底满宽停靠态（排除浮动、分屏或动画中离屏矩形）。
  static func isDockedFullWidthBottom(_ rect: CGRect, viewportSize: CGSize) -> Bool {
    guard viewportSize.width > 0, viewportSize.height > 0, rect.height > 0 else { return false }
    guard abs(rect.minX) < tolerance else { return false }
    guard abs(rect.maxX - viewportSize.width) < tolerance else { return false }
    guard abs(rect.maxY - viewportSize.height) < tolerance else { return false }
    return true
  }

  /// 首帧前抢判规则（`__hostReady` / `viewWillAppear` 时扩展自身 `bounds.height` 尚未稳定）：
  /// - 规则 1：若 `keyboardPosition.height < 17.5`，`≈ 0` 判为无死区、`≈ 17.0` 立刻判为有 17 pt 顶部带；
  /// - 规则 2/3：若已出现完整高度，依次用该宿主最近请求过的高度及当前候选参考高度比对 `gap` 是否命中 `baseBottomPad` 或 `baseBottomPad + 17`。
  ///   当多条参考高度互相矛盾时返回 `.inconclusive`，交由稳态实测兜底。
  static func classifyEarly(
    keyboardPosition: CGRect,
    viewportSize: CGSize,
    rawDeviceBottomPadding: CGFloat,
    lastKnownHeight: CGFloat?,
    expectedHeights: [CGFloat]
  ) -> KeyboardTopBandDecision {
    guard viewportSize.width > 0, viewportSize.height > 0 else { return .inconclusive }
    guard abs(keyboardPosition.minX) < tolerance,
          abs(keyboardPosition.maxX - viewportSize.width) < tolerance,
          abs(keyboardPosition.maxY - viewportSize.height) < tolerance else {
      return .inconclusive
    }

    // 规则 1：系统刚创建键盘容器但扩展视图高度仍为 0 时，带顶部带的宿主会先报出 17 pt 空带，无顶部带的宿主报 0 pt。
    if keyboardPosition.height < earlyStripThreshold {
      if keyboardPosition.height < tolerance { return .unpadded }
      if abs(keyboardPosition.height - systemStripHeight) < tolerance { return .padded }
      return .inconclusive
    }

    let baseBottom = normalizedBaseBottomPadding(rawDeviceBottomPadding: rawDeviceBottomPadding)

    // 规则 2：优先信任该宿主最近一次实测落定的请求高度，避免被相差 17 pt 的候选假设高度互相抵消。
    if let lastKnownHeight, lastKnownHeight > 0 {
      let lastDecision = classifyGap(
        containerHeight: keyboardPosition.height,
        extensionViewHeight: lastKnownHeight,
        baseBottomPadding: baseBottom
      )
      if lastDecision != .inconclusive {
        return lastDecision
      }
    }

    // 规则 3：回退到当前候选参考高度的一致性比对。
    var candidates: [CGFloat] = []
    for height in expectedHeights where height > 0 {
      if !candidates.contains(where: { abs($0 - height) < 0.01 }) {
        candidates.append(height)
      }
    }

    var matched: KeyboardTopBandDecision?
    for referenceHeight in candidates {
      let decision = classifyGap(
        containerHeight: keyboardPosition.height,
        extensionViewHeight: referenceHeight,
        baseBottomPadding: baseBottom
      )
      guard decision != .inconclusive else { continue }
      if let existing = matched, existing != decision {
        // 两条候选参考高度给出相反结论（例如高度差恰好接近 17 pt），此时宁可不抢判，交给稳态实测。
        return .inconclusive
      }
      matched = decision
    }
    return matched ?? .inconclusive
  }

  /// 稳态实测规则：当扩展自身 `view.bounds.height` 与当前请求高度误差 `< 0.5 pt` 且贴底满宽时，
  /// 计算 `gap = keyboardPosition.height - viewHeight`：
  /// - `|gap - baseBottomPad| < 0.5` → 无顶部带（`0 pt`）；
  /// - `|gap - (baseBottomPad + 17)| < 0.5` → 存在顶部带（`17 pt`）；
  /// - 其余差值（例如微信/Safari 自定义 `inputAccessoryView`）→ `.inconclusive`，绝不误判。
  static func classifySteadyState(
    keyboardPosition: CGRect,
    extensionViewHeight: CGFloat,
    viewportSize: CGSize,
    rawDeviceBottomPadding: CGFloat
  ) -> KeyboardTopBandDecision {
    guard extensionViewHeight > 0, isDockedFullWidthBottom(keyboardPosition, viewportSize: viewportSize) else {
      return .inconclusive
    }
    let baseBottom = normalizedBaseBottomPadding(rawDeviceBottomPadding: rawDeviceBottomPadding)
    return classifyGap(
      containerHeight: keyboardPosition.height,
      extensionViewHeight: extensionViewHeight,
      baseBottomPadding: baseBottom
    )
  }

  private static func classifyGap(
    containerHeight: CGFloat,
    extensionViewHeight: CGFloat,
    baseBottomPadding: CGFloat
  ) -> KeyboardTopBandDecision {
    let gap = containerHeight - extensionViewHeight
    if abs(gap - baseBottomPadding) < tolerance {
      return .unpadded
    }
    if abs(gap - (baseBottomPadding + systemStripHeight)) < tolerance {
      return .padded
    }
    return .inconclusive
  }

  /// 判断 `early` 阶段的高度读数是否命中系统默认键盘占位高度（不含自定义工具栏时约 `263 + rawBottomPadding`，Pro Max `75 pt` 底距下为 `338 pt`）；
  /// 已知带 `17 pt` 顶部带的宿主在进场前可能先吐出该占位残影，此时不得将其当作真实 `0 pt` 宿主降级，而像 `h=335` 这类非重合读数应正常放行。
  static func isAmbiguousSystemDefaultHeight(_ height: CGFloat, rawDeviceBottomPadding: CGFloat) -> Bool {
    guard height.isFinite, height > 0 else { return false }
    let resolvedBottom = rawDeviceBottomPadding.isFinite && rawDeviceBottomPadding > 0
      ? rawDeviceBottomPadding
      : defaultDeviceBottomPadding
    let systemPlaceholder = 263.0 + resolvedBottom
    return abs(height - systemPlaceholder) < 1.5
  }
}

/// 按系统开机时间（`kern.boottime`）隔离的宿主 PID 探测缓存。
///
/// PID 在设备重启后会重新分配，因此持久化字典同时记录开机时间戳；重启后超过 30 秒差值即自动作废，
/// 防止将旧启动周期里别的进程 PID 错判给当前宿主。
@MainActor
final class KeyboardTopBandHostStore {
  static let storageKey = "KeyboardTopBand.hosts"
  static let schemaVersion = 2
  static let maxPersistedPIDs = 48
  static let maxLastHeightEntries = 32
  static let rebootToleranceSeconds: TimeInterval = 30.0

  private let defaults: UserDefaults
  private let bootTimeProvider: () -> TimeInterval
  private var loaded = false
  /// 已确认存在 17 pt 顶部系统带的宿主 PID（按最近使用顺序保存，持久化到 `UserDefaults`）。
  private var paddedPIDs: [Int32] = []
  /// 已确认无顶部系统带（0 pt，如 Spotlight）的宿主 PID（同开机周期持久化，避免扩展进程重启后退回 6 pt 兜底）。
  private var unpaddedPIDs: [Int32] = []
  /// 本进程生命周期内已做过明确判定的宿主 PID（包含 `padded` 与 `unpadded`）。
  private var measuredPIDs: Set<Int32> = []
  /// 最近一次向各宿主请求过的扩展高度（供 `early` 规则比对）。
  private var lastHeights: [(pid: Int32, height: CGFloat, sequence: UInt64)] = []
  /// 离场收起时登记的宿主 PID 与当时仲裁器序号，供返回时判断是否收到新鲜读数。
  private var pendingReturns: [(pid: Int32, leaveSequence: UInt64)] = []
  /// 返场预置 `17 pt` 后需跳过的离场前过期读数序号上限（收到更大序号后自动清除）。
  private var returnStaleSequenceFloors: [(pid: Int32, leaveSequence: UInt64)] = []

  init(
    defaults: UserDefaults = .standard,
    bootTimeProvider: @escaping () -> TimeInterval = KeyboardTopBandHostStore.currentSystemBootTime
  ) {
    self.defaults = defaults
    self.bootTimeProvider = bootTimeProvider
  }

  /// 查询指定宿主 PID 当前已知的顶部系统带高度：`17.0`、`0.0`，或尚未判定时返回 `nil`。
  func knownStripHeight(for hostPID: Int32) -> CGFloat? {
    guard hostPID > 0 else { return nil }
    loadIfNeeded()
    if paddedPIDs.contains(hostPID) {
      return KeyboardTopBandClassifier.systemStripHeight
    }
    if unpaddedPIDs.contains(hostPID) || measuredPIDs.contains(hostPID) {
      return 0
    }
    return nil
  }

  /// 判断指定宿主 PID 是否已在 `padded` 集合中。
  func isPadded(_ hostPID: Int32) -> Bool {
    guard hostPID > 0 else { return false }
    loadIfNeeded()
    return paddedPIDs.contains(hostPID)
  }

  /// 记录对某宿主 PID 的明确判定；返回本次是否改变了该宿主的判定状态（用于决定是否立即同步重排与写盘）。
  @discardableResult
  func record(hostPID: Int32, padded: Bool) -> Bool {
    guard hostPID > 0 else { return false }
    loadIfNeeded()
    let newlyMeasured = measuredPIDs.insert(hostPID).inserted
    let wasPadded = paddedPIDs.contains(hostPID)
    let wasUnpadded = unpaddedPIDs.contains(hostPID)
    var listChanged = false

    if padded {
      if wasUnpadded {
        unpaddedPIDs.removeAll { $0 == hostPID }
        listChanged = true
      }
      if wasPadded {
        // 移至末尾维持 LRU 顺序。
        paddedPIDs.removeAll { $0 == hostPID }
        paddedPIDs.append(hostPID)
      } else {
        paddedPIDs.append(hostPID)
        if paddedPIDs.count > Self.maxPersistedPIDs {
          paddedPIDs.removeFirst(paddedPIDs.count - Self.maxPersistedPIDs)
        }
        listChanged = true
      }
    } else {
      if wasPadded {
        paddedPIDs.removeAll { $0 == hostPID }
        listChanged = true
      }
      if wasUnpadded {
        unpaddedPIDs.removeAll { $0 == hostPID }
        unpaddedPIDs.append(hostPID)
      } else {
        unpaddedPIDs.append(hostPID)
        if unpaddedPIDs.count > Self.maxPersistedPIDs {
          unpaddedPIDs.removeFirst(unpaddedPIDs.count - Self.maxPersistedPIDs)
        }
        listChanged = true
      }
    }

    if listChanged {
      persist()
    }
    return listChanged || (newlyMeasured && !wasPadded && !padded)
  }

  /// 登记该宿主最近一次向系统请求并落定的扩展高度。
  func recordLastRequestedHeight(_ height: CGFloat, for hostPID: Int32, sequence: UInt64) {
    guard hostPID > 0, height > 0 else { return }
    lastHeights.removeAll { $0.pid == hostPID }
    lastHeights.append((pid: hostPID, height: height, sequence: sequence))
    if lastHeights.count > Self.maxLastHeightEntries {
      lastHeights.removeFirst(lastHeights.count - Self.maxLastHeightEntries)
    }
  }

  /// 读取该宿主最近记录过的扩展高度。
  func lastRequestedHeight(for hostPID: Int32) -> (height: CGFloat, sequence: UInt64)? {
    guard hostPID > 0 else { return nil }
    guard let entry = lastHeights.last(where: { $0.pid == hostPID }) else { return nil }
    return (entry.height, entry.sequence)
  }

  /// 宿主退后台收起键盘时登记待返回核验条目。
  func markPendingReturn(for hostPID: Int32, sequence: UInt64) {
    guard hostPID > 0 else { return }
    returnStaleSequenceFloors.removeAll { $0.pid == hostPID }
    pendingReturns.removeAll { $0.pid == hostPID }
    pendingReturns.append((pid: hostPID, leaveSequence: sequence))
    if pendingReturns.count > Self.maxLastHeightEntries {
      pendingReturns.removeFirst(pendingReturns.count - Self.maxLastHeightEntries)
    }
  }

  /// 消费指定宿主的待返回核验条目，返回离场时记下的仲裁器序号。
  func consumePendingReturn(for hostPID: Int32) -> UInt64? {
    guard hostPID > 0 else { return nil }
    guard let index = pendingReturns.firstIndex(where: { $0.pid == hostPID }) else { return nil }
    return pendingReturns.remove(at: index).leaveSequence
  }

  /// 记录某宿主返场时应当忽略的过期仲裁器序号上限（仅跳过 `<= leaveSequence` 的离场前读数）。
  func recordReturnStaleSequenceFloor(_ leaveSequence: UInt64, for hostPID: Int32) {
    guard hostPID > 0, leaveSequence > 0 else { return }
    returnStaleSequenceFloors.removeAll { $0.pid == hostPID }
    returnStaleSequenceFloors.append((pid: hostPID, leaveSequence: leaveSequence))
    if returnStaleSequenceFloors.count > Self.maxLastHeightEntries {
      returnStaleSequenceFloors.removeFirst(returnStaleSequenceFloors.count - Self.maxLastHeightEntries)
    }
  }

  /// 判断当前仲裁器读数是否早于返场离场序号（若是则返回 true 予以跳过；一旦收到更新序号则自动解除屏蔽）。
  func isStaleReadingBeforeReturn(for hostPID: Int32, sequence: UInt64) -> Bool {
    guard hostPID > 0 else { return false }
    guard let index = returnStaleSequenceFloors.firstIndex(where: { $0.pid == hostPID }) else {
      return false
    }
    if sequence > returnStaleSequenceFloors[index].leaveSequence {
      returnStaleSequenceFloors.remove(at: index)
      return false
    }
    return true
  }

  private func loadIfNeeded() {
    guard !loaded else { return }
    loaded = true
    guard let payload = defaults.dictionary(forKey: Self.storageKey) else { return }
    let savedVersion = (payload["version"] as? NSNumber)?.intValue ?? 0
    guard savedVersion == Self.schemaVersion else {
      // 旧版无版本号或旧协议缓存可能残留误判的 unpadded 记录，直接清空重建。
      defaults.removeObject(forKey: Self.storageKey)
      return
    }
    guard let savedBoot = (payload["boot"] as? NSNumber)?.doubleValue else { return }
    let nowBoot = bootTimeProvider()
    guard nowBoot > 0, abs(savedBoot - nowBoot) < Self.rebootToleranceSeconds else {
      // 设备已重启，清空旧 PID 缓存。
      defaults.removeObject(forKey: Self.storageKey)
      return
    }
    let rawPadded = payload["padded"] as? [NSNumber] ?? []
    let rawUnpadded = payload["unpadded"] as? [NSNumber] ?? []
    var seenPadded: Set<Int32> = []
    var restoredPadded: [Int32] = []
    for number in rawPadded {
      let pid = number.int32Value
      if pid > 0, seenPadded.insert(pid).inserted {
        restoredPadded.append(pid)
      }
    }
    if restoredPadded.count > Self.maxPersistedPIDs {
      restoredPadded = Array(restoredPadded.suffix(Self.maxPersistedPIDs))
    }
    var seenUnpadded: Set<Int32> = seenPadded
    var restoredUnpadded: [Int32] = []
    for number in rawUnpadded {
      let pid = number.int32Value
      if pid > 0, seenUnpadded.insert(pid).inserted {
        restoredUnpadded.append(pid)
      }
    }
    if restoredUnpadded.count > Self.maxPersistedPIDs {
      restoredUnpadded = Array(restoredUnpadded.suffix(Self.maxPersistedPIDs))
    }
    paddedPIDs = restoredPadded
    unpaddedPIDs = restoredUnpadded
    measuredPIDs.formUnion(restoredPadded)
    measuredPIDs.formUnion(restoredUnpadded)
  }

  private func persist() {
    let boot = bootTimeProvider()
    guard boot > 0 else { return }
    let payload: [String: Any] = [
      "version": Self.schemaVersion,
      "boot": boot,
      "padded": paddedPIDs.map { NSNumber(value: $0) },
      "unpadded": unpaddedPIDs.map { NSNumber(value: $0) },
    ]
    defaults.set(payload, forKey: Self.storageKey)
  }

  /// 读取内核开机时间戳（秒）；失败时返回 `0`。
  static func currentSystemBootTime() -> TimeInterval {
    var tv = timeval()
    var size = MemoryLayout<timeval>.stride
    let status = sysctlbyname("kern.boottime", &tv, &size, nil, 0)
    guard status == 0, tv.tv_sec > 0 else { return 0 }
    return TimeInterval(tv.tv_sec) + TimeInterval(tv.tv_usec) / 1_000_000.0
  }
}

/// 安全的 Objective-C Runtime 签名检查与方法查找辅助，所有私有 API 均先核验参数个数与类型编码后再调用。
enum KeyboardObjCRuntime {
  private static let typeQualifiers: Set<Character> = ["r", "n", "N", "o", "O", "R", "V"]

  private static func strippedEncoding(_ raw: UnsafeMutablePointer<CChar>?) -> String? {
    guard let raw else { return nil }
    defer { free(raw) }
    var text = String(cString: raw)
    while let first = text.first, typeQualifiers.contains(first) {
      text.removeFirst()
    }
    return text
  }

  /// 验证 ObjC 方法的参数个数、返回值前缀及各显式参数（从索引 2 起）类型编码前缀。
  static func verifyMethod(
    _ method: Method?,
    returnPrefixes: [String],
    argumentPrefixes: [[String]] = []
  ) -> Method? {
    guard let method else { return nil }
    let expectedArgs = UInt32(2 + argumentPrefixes.count)
    guard method_getNumberOfArguments(method) == expectedArgs else { return nil }
    guard let ret = strippedEncoding(method_copyReturnType(method)),
          returnPrefixes.contains(where: { ret.hasPrefix($0) }) else {
      return nil
    }
    for (offset, prefixes) in argumentPrefixes.enumerated() {
      guard let arg = strippedEncoding(method_copyArgumentType(method, UInt32(2 + offset))),
            prefixes.contains(where: { arg.hasPrefix($0) }) else {
        return nil
      }
    }
    return method
  }
}

/// 监听 `_UIKeyboardArbiterClient.currentClientState` 的独立 KVO 代理对象，避免污染业务类继承链。
private final class KeyboardArbiterKVOObserver: NSObject {
  private let onChange: (AnyObject) -> Void

  init(onChange: @escaping (AnyObject) -> Void) {
    self.onChange = onChange
    super.init()
  }

  override func observeValue(
    forKeyPath keyPath: String?,
    of object: Any?,
    change: [NSKeyValueChangeKey: Any]?,
    context: UnsafeMutableRawPointer?
  ) {
    guard keyPath == "currentClientState", let target = object as AnyObject? else { return }
    onChange(target)
  }
}

/// 进程级 iOS 26/27 顶部系统带探测单例：
/// - 仅在真实键盘扩展进程（`.appex`）、iOS 26+、iPhone 上激活私有 UIKit 桥接；
/// - 单元测试宿主与主 App 中完全不触发任何私有 Swizzle；
/// - 全部监听回调均以弱引用登记，防止延长 `KeyboardViewController` 生命周期（守住 `#10944` 零内存泄漏）。
@MainActor
final class KeyboardTopBand {
  static let shared = KeyboardTopBand()

  /// App Group 紧急关闭键：默认 `false`（开启探测）。
  static let offPreferenceKey = "keyboard.topBand.off"
  /// App Group 离场自动收起键：未设置时默认 `true`。
  static let leavePreferenceKey = "keyboard.topBand.leave"

  let hostStore: KeyboardTopBandHostStore

  private var arbiterSwizzleAttempted = false
  private var arbiterEnabledSwizzled = false
  private var observationStarted = false
  private var arbiterClient: AnyObject?
  private var arbiterObserver: KeyboardArbiterKVOObserver?
  private var readingSequence: UInt64 = 0
  private(set) var latestReading: KeyboardTopBandArbiterReading?
  private var cachedDeviceBottomPadding: CGFloat?

  private struct WeakListener {
    weak var owner: AnyObject?
    let handler: (KeyboardTopBandArbiterReading) -> Void
  }
  private var listeners: [ObjectIdentifier: WeakListener] = [:]
  /// 当前有权执行首帧前 `early` 抢判的活动协调器弱引用，隔离尚未被系统回收的预热/旧控制器旁路干扰。
  private weak var activeEarlyProbeOwner: AnyObject?

  private let isSupportedOverride: Bool?
  private let hostPIDResolver: ((UIViewController) -> Int32)?
  private let hostBundleIDResolver: ((UIViewController) -> String?)?

  private static let isRunningInKeyboardExtension: Bool =
    Bundle.main.bundleURL.pathExtension == "appex"

  init(
    hostStore: KeyboardTopBandHostStore? = nil,
    isSupportedOverride: Bool? = nil,
    deviceBottomPaddingOverride: CGFloat? = nil,
    hostPIDResolver: ((UIViewController) -> Int32)? = nil,
    hostBundleIDResolver: ((UIViewController) -> String?)? = nil
  ) {
    self.hostStore = hostStore ?? KeyboardTopBandHostStore()
    self.isSupportedOverride = isSupportedOverride
    self.cachedDeviceBottomPadding = deviceBottomPaddingOverride
    self.hostPIDResolver = hostPIDResolver
    self.hostBundleIDResolver = hostBundleIDResolver
  }

  /// 当前运行环境是否满足启用顶部系统带探测的前置条件。
  var isSupportedEnvironment: Bool {
    if let isSupportedOverride {
      return isSupportedOverride
    }
    guard Self.isRunningInKeyboardExtension else { return false }
    guard ProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 26 else { return false }
    guard UIDevice.current.userInterfaceIdiom == .phone else { return false }
    return isFeatureEnabled
  }

  /// 是否允许启用顶部带探测（可通过 App Group `keyboard.topBand.off = true` 紧急关闭）。
  var isFeatureEnabled: Bool {
    !InputSchemePreference.appGroupDefaults.bool(forKey: Self.offPreferenceKey)
  }

  /// 是否允许宿主退后台离场时主动收起键盘，避免切回宿主后残留过期高度（默认开启）。
  var isLeaveDismissEnabled: Bool {
    guard isFeatureEnabled else { return false }
    if let raw = InputSchemePreference.appGroupDefaults.object(forKey: Self.leavePreferenceKey) as? NSNumber {
      return raw.boolValue
    }
    return true
  }

  /// 读取并缓存 `+[UIKeyboardImpl deviceSpecificPaddingForInterfaceOrientation:inputMode:].bottom`（竖屏，缺省 75 pt）。
  var deviceBottomPadding: CGFloat {
    if let cached = cachedDeviceBottomPadding { return cached }
    let resolved = queryDeviceSpecificBottomPadding() ?? KeyboardTopBandClassifier.defaultDeviceBottomPadding
    cachedDeviceBottomPadding = resolved
    return resolved
  }

  // Acceptance-only control: leave the system arbiter alone, including its enabled method and connection.
  var observesArbiter: Bool = Bundle.main.object(forInfoDictionaryKey: "MSIMEValidationLeaveArbiterAlone") as? Bool != true

  /// 启动 `_UIKeyboardArbiterClient` 开关覆写与 `currentClientState` KVO 监听（幂等，进程生命周期只安装一次）。
  func startIfNeeded() {
    guard observesArbiter, isSupportedEnvironment, Self.isRunningInKeyboardExtension else { return }
    installArbiterEnableHookIfNeeded()
    guard arbiterEnabledSwizzled, !observationStarted else { return }
    observationStarted = true

    guard let arbiterClass: AnyClass = NSClassFromString("_UIKeyboardArbiterClient") else { return }
    let sharedSel = NSSelectorFromString("automaticSharedArbiterClient")
    guard let sharedMethod = KeyboardObjCRuntime.verifyMethod(
      class_getClassMethod(arbiterClass, sharedSel),
      returnPrefixes: ["@"]
    ) else { return }

    typealias SharedClientIMP = @convention(c) (AnyClass, Selector) -> Unmanaged<AnyObject>?
    let imp = unsafeBitCast(method_getImplementation(sharedMethod), to: SharedClientIMP.self)
    guard let client = imp(arbiterClass, sharedSel)?.takeUnretainedValue() else { return }
    guard (client as? NSObject)?.responds(to: NSSelectorFromString("currentClientState")) == true else { return }

    invokeVoidMethod(on: client, selectorName: "checkConnection")

    let observer = KeyboardArbiterKVOObserver { [weak self] target in
      let snapshot = Self.extractClientState(from: target)
      if Thread.isMainThread {
        MainActor.assumeIsolated {
          self?.publishSnapshot(snapshot)
        }
      } else {
        DispatchQueue.main.async {
          self?.publishSnapshot(snapshot)
        }
      }
    }

    (client as? NSObject)?.addObserver(observer, forKeyPath: "currentClientState", options: [], context: nil)
    arbiterClient = client
    arbiterObserver = observer

    // 挂载后立即读取一次现有状态，避免错过已存在的首条读数。
    if let initial = Self.extractClientState(from: client) {
      publishSnapshot(initial)
    }
    DiagnosticLog.shared.write("topband_arbiter_started pad=\(Int(deviceBottomPadding.rounded()))")
  }

  /// 主动从 `_UIKeyboardArbiterClient.currentClientState` 拉取最新快照；若状态有变化则同步更新 `latestReading` 并广播。
  @discardableResult
  func refreshLatestReading() -> KeyboardTopBandArbiterReading? {
    guard observesArbiter, isSupportedEnvironment, Self.isRunningInKeyboardExtension, let client = arbiterClient else {
      return latestReading
    }
    guard let snapshot = Self.extractClientState(from: client) else { return latestReading }
    let changed: Bool = {
      guard let current = latestReading else { return true }
      return current.hostPID != snapshot.pid
        || current.arbiterHostPID != snapshot.arbiterHostPID
        || current.onScreen != snapshot.onScreen
        || abs(current.keyboardPosition.minX - snapshot.position.minX) > 0.01
        || abs(current.keyboardPosition.minY - snapshot.position.minY) > 0.01
        || abs(current.keyboardPosition.width - snapshot.position.width) > 0.01
        || abs(current.keyboardPosition.height - snapshot.position.height) > 0.01
        || abs(current.iavHeight - snapshot.iavHeight) > 0.01
        || abs(current.positionWithIAVHeight - snapshot.positionWithIAVHeight) > 0.01
        || abs(current.positionWithRemoteIAVHeight - snapshot.positionWithRemoteIAVHeight) > 0.01
    }()
    if changed {
      publishSnapshot(snapshot)
    }
    return latestReading
  }

  /// 检查仲裁器 XPC 连接是否存活；断连时依次尝试 `checkConnection` 与 `startConnection` 保活。
  func ensureArbiterConnectionAlive() {
    guard observesArbiter, isSupportedEnvironment, Self.isRunningInKeyboardExtension, let client = arbiterClient else { return }
    if !isArbiterConnected(client) {
      invokeVoidMethod(on: client, selectorName: "checkConnection")
      if !isArbiterConnected(client) {
        invokeVoidMethod(on: client, selectorName: "startConnection")
        DiagnosticLog.shared.write("topband_arbiter_reconnected ok=\(isArbiterConnected(client) ? 1 : 0)")
      }
    }
    _ = refreshLatestReading()
  }

  /// 声明当前协调器为有效的前期仲裁探测归属方，防止未退场的预热旧控制器在旁路误刷 `topband_early`。
  func claimEarlyProbeOwnership(owner: AnyObject) {
    activeEarlyProbeOwner = owner
  }

  /// 判断协调器是否仍处于前期 `early` 抢判归属权内。
  func isEarlyProbeOwner(_ owner: AnyObject) -> Bool {
    guard let activeEarlyProbeOwner else { return true }
    return activeEarlyProbeOwner === owner
  }

  /// 注册弱引用读数监听者；控制器释放后自动失效，不造成循环引用。
  func addReadingListener(owner: AnyObject, handler: @escaping (KeyboardTopBandArbiterReading) -> Void) {
    listeners[ObjectIdentifier(owner)] = WeakListener(owner: owner, handler: handler)
  }

  func removeReadingListener(owner: AnyObject) {
    listeners.removeValue(forKey: ObjectIdentifier(owner))
    if activeEarlyProbeOwner === owner {
      activeEarlyProbeOwner = nil
    }
  }

  /// 探测当前键盘控制器对应的宿主进程 PID：优先沿父控制器链读 `_hostPID` ivar，其次经 `extensionContext._auxiliaryConnection` 读取。
  func resolveHostPID(for controller: UIViewController) -> Int32 {
    guard isSupportedEnvironment else { return 0 }
    if let hostPIDResolver {
      return hostPIDResolver(controller)
    }
    guard Self.isRunningInKeyboardExtension else { return 0 }
    var cursor: UIViewController? = controller.parent
    while let ancestor = cursor {
      if let pid = readHostPIDIvar(from: ancestor), pid > 0 {
        return pid
      }
      cursor = ancestor.parent
    }
    if let context = controller.extensionContext,
       let pid = readAuxiliaryConnectionPID(from: context), pid > 0 {
      return pid
    }
    return 0
  }

  /// 探测当前键盘控制器对应的宿主 Bundle ID（沿父控制器链读取 `_UIViewServiceViewControllerOperator._hostBundleID`）。
  func resolveHostBundleID(for controller: UIViewController) -> String? {
    guard isSupportedEnvironment else { return nil }
    if let hostBundleIDResolver {
      return hostBundleIDResolver(controller)
    }
    guard Self.isRunningInKeyboardExtension else { return nil }
    var cursor: UIViewController? = controller.parent
    while let ancestor = cursor {
      if let bundleID = readHostBundleIDIvar(from: ancestor), !bundleID.isEmpty {
        return bundleID
      }
      cursor = ancestor.parent
    }
    return nil
  }

  // MARK: - 私有运行时桥接

  private func installArbiterEnableHookIfNeeded() {
    guard Self.isRunningInKeyboardExtension, !arbiterSwizzleAttempted else { return }
    arbiterSwizzleAttempted = true
    guard let arbiterClass: AnyClass = NSClassFromString("_UIKeyboardArbiterClient") else { return }
    let enabledSel = NSSelectorFromString("enabled")
    guard let method = KeyboardObjCRuntime.verifyMethod(
      class_getClassMethod(arbiterClass, enabledSel),
      returnPrefixes: ["B", "c"]
    ) else { return }

    let block: @convention(block) (AnyObject) -> Bool = { _ in true }
    let newIMP = imp_implementationWithBlock(block as Any)
    method_setImplementation(method, newIMP)
    arbiterEnabledSwizzled = true
  }

  private func queryDeviceSpecificBottomPadding() -> CGFloat? {
    guard Self.isRunningInKeyboardExtension else { return nil }
    guard let implClass: AnyClass = NSClassFromString("UIKeyboardImpl") else { return nil }
    let selector = NSSelectorFromString("deviceSpecificPaddingForInterfaceOrientation:inputMode:")
    guard let method = KeyboardObjCRuntime.verifyMethod(
      class_getClassMethod(implClass, selector),
      returnPrefixes: ["{UIEdgeInsets="],
      argumentPrefixes: [["q", "i", "l"], ["@"]]
    ) else { return nil }

    typealias PaddingIMP = @convention(c) (AnyClass, Selector, Int, AnyObject?) -> UIEdgeInsets
    let imp = unsafeBitCast(method_getImplementation(method), to: PaddingIMP.self)
    let insets = imp(implClass, selector, UIInterfaceOrientation.portrait.rawValue, nil)
    guard insets.bottom.isFinite, insets.bottom > 0, insets.bottom < 200 else { return nil }
    return insets.bottom
  }

  private func isArbiterConnected(_ client: AnyObject) -> Bool {
    guard let object = client as? NSObject else { return false }
    let sel = NSSelectorFromString("connection")
    guard object.responds(to: sel),
          KeyboardObjCRuntime.verifyMethod(class_getInstanceMethod(type(of: object), sel), returnPrefixes: ["@"]) != nil else {
      return true
    }
    return object.value(forKey: "connection") != nil
  }

  private func invokeVoidMethod(on target: AnyObject, selectorName: String) {
    let sel = NSSelectorFromString(selectorName)
    guard let method = KeyboardObjCRuntime.verifyMethod(
      class_getInstanceMethod(object_getClass(target), sel),
      returnPrefixes: ["v"]
    ) else { return }
    typealias VoidIMP = @convention(c) (AnyObject, Selector) -> Void
    let imp = unsafeBitCast(method_getImplementation(method), to: VoidIMP.self)
    imp(target, sel)
  }

  private func readHostPIDIvar(from object: NSObject) -> Int32? {
    guard let cls: AnyClass = object_getClass(object),
          let ivar = class_getInstanceVariable(cls, "_hostPID"),
          let encoding = ivar_getTypeEncoding(ivar),
          String(cString: encoding).hasPrefix("i") else {
      return nil
    }
    let offset = ivar_getOffset(ivar)
    guard offset >= MemoryLayout<Int>.size else { return nil }
    let base = Unmanaged.passUnretained(object).toOpaque()
    return base.advanced(by: offset).loadUnaligned(as: Int32.self)
  }

  private func readHostBundleIDIvar(from object: NSObject) -> String? {
    guard let cls: AnyClass = object_getClass(object),
          let ivar = class_getInstanceVariable(cls, "_hostBundleID"),
          let encoding = ivar_getTypeEncoding(ivar),
          String(cString: encoding).hasPrefix("@") else {
      return nil
    }
    return object_getIvar(object, ivar) as? String
  }

  private func readAuxiliaryConnectionPID(from extensionContext: NSExtensionContext) -> Int32? {
    let sel = NSSelectorFromString("_auxiliaryConnection")
    guard let method = KeyboardObjCRuntime.verifyMethod(
      class_getInstanceMethod(object_getClass(extensionContext), sel),
      returnPrefixes: ["@"]
    ) else { return nil }
    typealias AuxConnIMP = @convention(c) (AnyObject, Selector) -> Unmanaged<AnyObject>?
    let imp = unsafeBitCast(method_getImplementation(method), to: AuxConnIMP.self)
    guard let connection = imp(extensionContext, sel)?.takeUnretainedValue() as? NSXPCConnection else {
      return nil
    }
    return connection.processIdentifier
  }

  private struct ArbiterSnapshot {
    let position: CGRect
    let pid: Int32
    let onScreen: Bool
    let arbiterHostPID: Int32
    let iavHeight: CGFloat
    let positionWithIAVHeight: CGFloat
    let positionWithRemoteIAVHeight: CGFloat
  }

  private nonisolated static func extractClientState(
    from client: AnyObject
  ) -> ArbiterSnapshot? {
    guard let clientObj = client as? NSObject,
          clientObj.responds(to: NSSelectorFromString("currentClientState")),
          let state = clientObj.value(forKey: "currentClientState") as? NSObject else {
      return nil
    }
    guard state.responds(to: NSSelectorFromString("keyboardPosition")),
          state.responds(to: NSSelectorFromString("processIdentifier")),
          state.responds(to: NSSelectorFromString("keyboardOnScreen")) else {
      return nil
    }
    guard let rect = (state.value(forKey: "keyboardPosition") as? NSValue)?.cgRectValue,
          let pid = (state.value(forKey: "processIdentifier") as? NSNumber)?.int32Value,
          let onScreen = (state.value(forKey: "keyboardOnScreen") as? NSNumber)?.boolValue else {
      return nil
    }
    let arbiterHostPID: Int32 = state.responds(to: NSSelectorFromString("hostProcessIdentifier"))
      ? ((state.value(forKey: "hostProcessIdentifier") as? NSNumber)?.int32Value ?? 0)
      : 0
    let iavHeight: CGFloat = state.responds(to: NSSelectorFromString("keyboardIAVHeight"))
      ? CGFloat((state.value(forKey: "keyboardIAVHeight") as? NSNumber)?.doubleValue ?? 0)
      : 0
    let posWithIAVHeight: CGFloat = state.responds(to: NSSelectorFromString("keyboardPositionWithIAV"))
      ? ((state.value(forKey: "keyboardPositionWithIAV") as? NSValue)?.cgRectValue.height ?? 0)
      : 0
    let posWithRemoteIAVHeight: CGFloat = state.responds(to: NSSelectorFromString("keyboardPositionWithRemoteIAV"))
      ? ((state.value(forKey: "keyboardPositionWithRemoteIAV") as? NSValue)?.cgRectValue.height ?? 0)
      : 0
    return ArbiterSnapshot(
      position: rect,
      pid: pid,
      onScreen: onScreen,
      arbiterHostPID: arbiterHostPID,
      iavHeight: iavHeight,
      positionWithIAVHeight: posWithIAVHeight,
      positionWithRemoteIAVHeight: posWithRemoteIAVHeight
    )
  }

  /// 仅供单元测试注入模拟仲裁器读数并广播给已注册监听者，避免在宿主测试中触碰私有 ObjC 类。
  func applyReadingForTesting(_ reading: KeyboardTopBandArbiterReading) {
    readingSequence = max(readingSequence, reading.sequence)
    latestReading = reading
    notifyListeners(with: reading)
  }

  private func publishSnapshot(_ snapshot: ArbiterSnapshot?) {
    guard let snapshot else { return }
    readingSequence &+= 1
    let reading = KeyboardTopBandArbiterReading(
      keyboardPosition: snapshot.position,
      hostPID: snapshot.pid,
      onScreen: snapshot.onScreen,
      sequence: readingSequence,
      arbiterHostPID: snapshot.arbiterHostPID,
      iavHeight: snapshot.iavHeight,
      positionWithIAVHeight: snapshot.positionWithIAVHeight,
      positionWithRemoteIAVHeight: snapshot.positionWithRemoteIAVHeight
    )
    latestReading = reading
    notifyListeners(with: reading)
  }

  private func notifyListeners(with reading: KeyboardTopBandArbiterReading) {
    var staleKeys: [ObjectIdentifier] = []
    for (key, entry) in listeners {
      if entry.owner == nil {
        staleKeys.append(key)
      } else {
        entry.handler(reading)
      }
    }
    for key in staleKeys {
      listeners.removeValue(forKey: key)
    }
  }
}
