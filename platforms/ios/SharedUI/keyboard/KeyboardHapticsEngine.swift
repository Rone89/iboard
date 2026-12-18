import CoreHaptics
import Foundation
import QuartzCore
import UIKit

/// 基于 `CoreHaptics`（Taptic Engine）的分键型与自定义细腻震动引擎（主 App 实时调参预览与键盘扩展共用）：
/// - 「跟随系统」继续走原生 `UIImpactFeedbackGenerator`；
/// - 「轻 / 中 / 强」按按键类别（普通字母、空格、回车、退格、起滑、光标、滑删、撤回）使用调教好的 `(intensity, sharpness)` 瞬态脉冲；
/// - 开启自定义手感后，基于二维 `(强度, 锐度)` 与角色相对偏移公式生成各按键脉冲，既保留空格沉稳、退格利落、光标棘轮的层次感，又支持关闭「分键层次」统一手感或开启「段落双脉冲」；
/// - 脉冲参数按 5% 步长（20 档）量化为 `PlayerCacheKey` 并配合上限 32 槽的 LRU 缓存池，连续拖动调参也不会泄漏播放器；
/// - 播放投递到独立高优先级串行队列，超过 `30ms` 仍未排到或已被更新请求顶替的震动直接丢弃，避免极速输入时产生延迟黏手感；
/// - 设 `playsHapticsOnly = true` 与 `isAutoShutdownEnabled = true`，不打断背景音乐、空闲自动休眠；设备不支持或引擎休眠时立即返回 `false` 让调用方回退零延迟原生反馈。
final class KeyboardHapticsEngine: @unchecked Sendable {
  struct Pulse: Equatable, Hashable, Sendable {
    let relativeTime: TimeInterval
    let intensity: Float
    let sharpness: Float
  }

  enum EventKind: Hashable, Sendable {
    case key(KeySoundClass)
    case glideStart
    case glideInflection
    case cursorTick
    case swipeDelete
    case undo
  }

  /// 5% 步长量化后的单脉冲键，把连续滑块值收敛到有限离散桶（0...20）。
  struct QuantizedPulse: Hashable, Sendable {
    let timeMs: Int
    let intensityBucket: Int
    let sharpnessBucket: Int

    init(_ pulse: Pulse) {
      let safeTime = pulse.relativeTime.isFinite ? max(0, pulse.relativeTime) : 0
      self.timeMs = Int((safeTime * 1000.0).rounded())
      self.intensityBucket = KeyboardHapticProfile.quantizedBucket(Double(pulse.intensity))
      self.sharpnessBucket = KeyboardHapticProfile.quantizedBucket(Double(pulse.sharpness))
    }

    var relativeTime: TimeInterval { TimeInterval(timeMs) / 1000.0 }
    var intensity: Float { Float(intensityBucket) / Float(KeyboardHapticProfile.quantizationSteps) }
    var sharpness: Float { Float(sharpnessBucket) / Float(KeyboardHapticProfile.quantizationSteps) }
  }

  struct PlayerCacheKey: Hashable, Sendable {
    let pulses: [QuantizedPulse]
  }

  struct Stats: Equatable, Sendable {
    let delivered: Int
    let dropped: Int
  }

  /// 连续触发的最小冷却间隔，防止极快连触或重复回调把 Taptic Engine 糊成一团。
  static let minimumCooldown: TimeInterval = 0.012
  /// 队列积压超过 30ms 的旧请求直接丢弃（宁可少震一下，绝不让震动迟到拖沓手感）。
  static let maxStaleDelay: TimeInterval = 0.030
  /// 量化后 `CHHapticPatternPlayer` 的 LRU 缓存上限。
  static let maxCachedPlayers: Int = 32
  /// 自定义模式开启「段落双脉冲」时的第二脉冲间隔（模拟机械轴触底回弹）。
  static let dualPulseOffset: TimeInterval = 0.012

  /// 兼容既有签名：按四档预设与按键类别返回马达脉冲表；`.system` 返回空数组交由原生 `UIImpactFeedbackGenerator`。
  static func pulses(for strength: KeyboardHapticStrength, event: EventKind) -> [Pulse] {
    pulses(for: KeyboardHapticProfile.preset(strength), event: event)
  }

  /// 按完整手感配置（预设或二维自定义 + 分键层次 + 段落双脉冲）计算瞬态脉冲表。
  static func pulses(for profile: KeyboardHapticProfile, event: EventKind) -> [Pulse] {
    guard profile.usesCoreHaptics else { return [] }
    if !profile.customEnabled {
      if profile.richHaptics {
        return presetRichPulses(for: profile.strength, event: event)
      }
      return uniformPulses(
        intensity: Float(profile.strength.canonicalFeel.intensity),
        sharpness: Float(profile.strength.canonicalFeel.sharpness),
        dualPulse: profile.strength.defaultDualPulse,
        event: event
      )
    }
    let userIntensity = Float(profile.effectiveIntensity)
    let userSharpness = Float(profile.effectiveSharpness)
    if !profile.richHaptics {
      return uniformPulses(
        intensity: userIntensity,
        sharpness: userSharpness,
        dualPulse: profile.effectiveDualPulse,
        event: event
      )
    }
    return customRichPulses(
      intensity: userIntensity,
      sharpness: userSharpness,
      dualPulse: profile.effectiveDualPulse,
      event: event
    )
  }

  /// 将脉冲列表按 5% 步长量化为缓存键组成，供单测和 Player 缓存共用。
  static func quantize(_ pulses: [Pulse]) -> [QuantizedPulse] {
    pulses.map(QuantizedPulse.init)
  }

  /// 距上次触发超过 `minimumCooldown` 时才放行；单测可直接校验门控逻辑。
  static func allowsTrigger(now: TimeInterval, last: TimeInterval, cooldown: TimeInterval = minimumCooldown) -> Bool {
    now - last >= cooldown
  }

  /// 请求在队列里等待超过 `maxDelay`（默认 30ms）判定为过期，应直接丢弃。
  static func isStale(enqueuedAt: TimeInterval, now: TimeInterval, maxDelay: TimeInterval = maxStaleDelay) -> Bool {
    now - enqueuedAt > maxDelay
  }

  /// 判断队列中的震动请求是否应被丢弃：过期（> 30ms）或非预览请求已被更新的按键序号顶替。
  static func shouldDropQueuedRequest(
    sequence: UInt64,
    latestSequence: UInt64,
    enqueuedAt: TimeInterval,
    now: TimeInterval,
    isPreview: Bool = false,
    maxDelay: TimeInterval = maxStaleDelay
  ) -> Bool {
    if isStale(enqueuedAt: enqueuedAt, now: now, maxDelay: maxDelay) { return true }
    if !isPreview && sequence != latestSequence { return true }
    return false
  }

  /// LRU 淘汰辅助：当缓存达到上限且插入新键时，移除 `lastUse` 最小的条目。
  static func evictLeastRecentlyUsed<Value>(
    in cache: inout [PlayerCacheKey: (value: Value, lastUse: TimeInterval)],
    capacity: Int = maxCachedPlayers
  ) {
    guard capacity > 0 else {
      cache.removeAll(keepingCapacity: false)
      return
    }
    while cache.count >= capacity {
      guard let oldest = cache.min(by: { $0.value.lastUse < $1.value.lastUse })?.key else { break }
      cache.removeValue(forKey: oldest)
    }
  }

  // MARK: - 预设与自定义脉冲曲线

  private static func clampUnit(_ value: Float, min lower: Float = 0.0, max upper: Float = 1.0) -> Float {
    guard value.isFinite else { return lower }
    return Swift.min(upper, Swift.max(lower, value))
  }

  private static func presetRichPulses(for strength: KeyboardHapticStrength, event: EventKind) -> [Pulse] {
    switch (strength, event) {
    case (.system, _):
      return []
    case (.light, .key(.standard)), (.light, .key(.function)):
      return [Pulse(relativeTime: 0, intensity: 0.42, sharpness: 0.85)]
    case (.light, .key(.space)), (.light, .key(.enter)):
      return [Pulse(relativeTime: 0, intensity: 0.52, sharpness: 0.55)]
    case (.light, .key(.backspace)):
      return [Pulse(relativeTime: 0, intensity: 0.38, sharpness: 0.90)]
    case (.light, .glideStart):
      return [Pulse(relativeTime: 0, intensity: 0.30, sharpness: 0.75)]
    case (.light, .glideInflection):
      return [Pulse(relativeTime: 0, intensity: 0.20, sharpness: 0.88)]
    case (.light, .cursorTick):
      return [Pulse(relativeTime: 0, intensity: 0.24, sharpness: 0.92)]
    case (.light, .swipeDelete):
      return [
        Pulse(relativeTime: 0, intensity: 0.44, sharpness: 0.72),
        Pulse(relativeTime: 0.018, intensity: 0.28, sharpness: 0.45),
      ]
    case (.light, .undo):
      return [
        Pulse(relativeTime: 0, intensity: 0.32, sharpness: 0.65),
        Pulse(relativeTime: 0.020, intensity: 0.46, sharpness: 0.88),
      ]

    case (.medium, .key(.standard)), (.medium, .key(.function)):
      return [Pulse(relativeTime: 0, intensity: 0.62, sharpness: 0.78)]
    case (.medium, .key(.space)), (.medium, .key(.enter)):
      return [Pulse(relativeTime: 0, intensity: 0.76, sharpness: 0.45)]
    case (.medium, .key(.backspace)):
      return [Pulse(relativeTime: 0, intensity: 0.56, sharpness: 0.85)]
    case (.medium, .glideStart):
      return [Pulse(relativeTime: 0, intensity: 0.40, sharpness: 0.75)]
    case (.medium, .glideInflection):
      return [Pulse(relativeTime: 0, intensity: 0.27, sharpness: 0.90)]
    case (.medium, .cursorTick):
      return [Pulse(relativeTime: 0, intensity: 0.34, sharpness: 0.94)]
    case (.medium, .swipeDelete):
      return [
        Pulse(relativeTime: 0, intensity: 0.64, sharpness: 0.72),
        Pulse(relativeTime: 0.018, intensity: 0.38, sharpness: 0.42),
      ]
    case (.medium, .undo):
      return [
        Pulse(relativeTime: 0, intensity: 0.45, sharpness: 0.65),
        Pulse(relativeTime: 0.020, intensity: 0.65, sharpness: 0.90),
      ]

    case (.strong, .key(.standard)), (.strong, .key(.function)):
      // 双脉冲：先一声高锐度触发点，12ms 后叠加略低沉的触底回弹，模拟机械段落轴。
      return [
        Pulse(relativeTime: 0, intensity: 0.82, sharpness: 0.85),
        Pulse(relativeTime: 0.012, intensity: 0.42, sharpness: 0.35),
      ]
    case (.strong, .key(.space)), (.strong, .key(.enter)):
      return [Pulse(relativeTime: 0, intensity: 0.95, sharpness: 0.35)]
    case (.strong, .key(.backspace)):
      return [Pulse(relativeTime: 0, intensity: 0.78, sharpness: 0.80)]
    case (.strong, .glideStart):
      return [Pulse(relativeTime: 0, intensity: 0.50, sharpness: 0.75)]
    case (.strong, .glideInflection):
      return [Pulse(relativeTime: 0, intensity: 0.35, sharpness: 0.92)]
    case (.strong, .cursorTick):
      return [Pulse(relativeTime: 0, intensity: 0.46, sharpness: 0.96)]
    case (.strong, .swipeDelete):
      return [
        Pulse(relativeTime: 0, intensity: 0.84, sharpness: 0.75),
        Pulse(relativeTime: 0.018, intensity: 0.50, sharpness: 0.40),
      ]
    case (.strong, .undo):
      return [
        Pulse(relativeTime: 0, intensity: 0.60, sharpness: 0.68),
        Pulse(relativeTime: 0.020, intensity: 0.82, sharpness: 0.92),
      ]
    }
  }

  /// 开启「分键层次」时的自定义手感公式：普通键 1:1 映射手感板 `(intensity, sharpness)`，其余按键通过比例强度与锐度加减偏移保持相对质感层次。
  private static func customRichPulses(
    intensity uI: Float,
    sharpness uS: Float,
    dualPulse: Bool,
    event: EventKind
  ) -> [Pulse] {
    let baseI = clampUnit(uI, min: Float(KeyboardHapticProfile.minCustomIntensity))
    let baseS = clampUnit(uS)
    switch event {
    case .key(.standard), .key(.function):
      if dualPulse {
        return [
          Pulse(relativeTime: 0, intensity: baseI, sharpness: baseS),
          Pulse(
            relativeTime: dualPulseOffset,
            intensity: clampUnit(baseI * 0.52, min: 0.05),
            sharpness: clampUnit(baseS - 0.45)
          ),
        ]
      }
      return [Pulse(relativeTime: 0, intensity: baseI, sharpness: baseS)]

    case .key(.space), .key(.enter):
      // 空格与回车略沉稳：强度上浮 18%（上限 1.0），锐度显著压低保持厚实回弹。
      return [
        Pulse(
          relativeTime: 0,
          intensity: clampUnit(baseI * 1.18, min: 0.05),
          sharpness: clampUnit(baseS * 0.75 - 0.14)
        ),
      ]

    case .key(.backspace):
      // 退格轻快利落：强度略收 10%，锐度上移 +0.08。
      return [
        Pulse(
          relativeTime: 0,
          intensity: clampUnit(baseI * 0.90, min: 0.05),
          sharpness: clampUnit(baseS + 0.08)
        ),
      ]

    case .glideStart:
      return [
        Pulse(
          relativeTime: 0,
          intensity: clampUnit(baseI * 0.65, min: 0.05),
          sharpness: clampUnit(baseS * 0.85 + 0.05)
        ),
      ]

    case .glideInflection:
      return [
        Pulse(
          relativeTime: 0,
          intensity: clampUnit(baseI * 0.44, min: 0.05),
          sharpness: clampUnit(baseS * 0.50 + 0.48)
        ),
      ]

    case .cursorTick:
      // 空格移动光标保持清晰高锐度棘轮感，随用户整体锐度微调。
      return [
        Pulse(
          relativeTime: 0,
          intensity: clampUnit(baseI * 0.55, min: 0.05),
          sharpness: clampUnit(baseS * 0.40 + 0.58)
        ),
      ]

    case .swipeDelete:
      return [
        Pulse(
          relativeTime: 0,
          intensity: clampUnit(baseI * 1.02, min: 0.05),
          sharpness: clampUnit(baseS * 0.80 + 0.08)
        ),
        Pulse(
          relativeTime: 0.018,
          intensity: clampUnit(baseI * 0.60, min: 0.05),
          sharpness: clampUnit(baseS * 0.60 - 0.05)
        ),
      ]

    case .undo:
      return [
        Pulse(
          relativeTime: 0,
          intensity: clampUnit(baseI * 0.72, min: 0.05),
          sharpness: clampUnit(baseS * 0.75 + 0.05)
        ),
        Pulse(
          relativeTime: 0.020,
          intensity: clampUnit(baseI * 1.02, min: 0.05),
          sharpness: clampUnit(baseS * 0.85 + 0.18)
        ),
      ]
    }
  }

  /// 关闭「分键层次」时：所有物理键（普通/空格/回车/退格）统一使用同一组 `(intensity, sharpness)`，手势微交互仍保持适度缩放以免过强。
  private static func uniformPulses(
    intensity uI: Float,
    sharpness uS: Float,
    dualPulse: Bool,
    event: EventKind
  ) -> [Pulse] {
    let baseI = clampUnit(uI, min: Float(KeyboardHapticProfile.minCustomIntensity))
    let baseS = clampUnit(uS)
    switch event {
    case .key:
      if dualPulse {
        return [
          Pulse(relativeTime: 0, intensity: baseI, sharpness: baseS),
          Pulse(
            relativeTime: dualPulseOffset,
            intensity: clampUnit(baseI * 0.52, min: 0.05),
            sharpness: clampUnit(baseS - 0.45)
          ),
        ]
      }
      return [Pulse(relativeTime: 0, intensity: baseI, sharpness: baseS)]

    case .glideStart:
      return [Pulse(relativeTime: 0, intensity: clampUnit(baseI * 0.70, min: 0.05), sharpness: baseS)]

    case .glideInflection:
      return [Pulse(relativeTime: 0, intensity: clampUnit(baseI * 0.50, min: 0.05), sharpness: baseS)]

    case .cursorTick:
      return [Pulse(relativeTime: 0, intensity: clampUnit(baseI * 0.58, min: 0.05), sharpness: baseS)]

    case .swipeDelete:
      return [
        Pulse(relativeTime: 0, intensity: baseI, sharpness: baseS),
        Pulse(relativeTime: 0.018, intensity: clampUnit(baseI * 0.60, min: 0.05), sharpness: clampUnit(baseS * 0.75)),
      ]

    case .undo:
      return [
        Pulse(relativeTime: 0, intensity: clampUnit(baseI * 0.72, min: 0.05), sharpness: baseS),
        Pulse(relativeTime: 0.020, intensity: baseI, sharpness: baseS),
      ]
    }
  }

  // MARK: - 运行时状态与异步播放队列

  private let supportsCoreHaptics: Bool
  private let hapticsQueue = DispatchQueue(label: "app.msime.ios.keyboard-haptics", qos: .userInteractive)
  private let stateLock = NSLock()

  // 以下轻量标量由 stateLock 保护，供热路径同步判断（微秒级无阻塞）。
  private var engineRunning = false
  private var engineStarting = false
  private var lastTriggerTime: TimeInterval = -.infinity
  private var latestSequence: UInt64 = 0
  private var deliveredCount = 0
  private var droppedCount = 0

  // 以下 CoreHaptics 对象仅在 hapticsQueue 串行队列内读写，零竞态。
  private var engine: CHHapticEngine?
  private var players: [PlayerCacheKey: (value: CHHapticPatternPlayer, lastUse: TimeInterval)] = [:]

  init(supportsCoreHaptics: Bool = CHHapticEngine.capabilitiesForHardware().supportsHaptics) {
    self.supportsCoreHaptics = supportsCoreHaptics
  }

  var stats: Stats {
    stateLock.lock()
    defer { stateLock.unlock() }
    return Stats(delivered: deliveredCount, dropped: droppedCount)
  }

  /// 兼容旧调用签名：按四档预设触发震动。
  @discardableResult
  func play(strength: KeyboardHapticStrength, event: EventKind, now: TimeInterval = CACurrentMediaTime()) -> Bool {
    play(profile: KeyboardHapticProfile.preset(strength), event: event, now: now)
  }

  /// 按完整配置触发一次 CoreHaptics 震动；返回 `true` 表示已接管，`false` 时调用方立即回退零延迟 `UIImpactFeedbackGenerator`。
  /// 绝不在调用线程同步启动引擎或创建播放器：所有 CoreHaptics I/O 均在独立串行队列完成，并带 30ms 过期丢弃保护。
  @discardableResult
  func play(
    profile: KeyboardHapticProfile,
    event: EventKind,
    now: TimeInterval = CACurrentMediaTime(),
    isPreview: Bool = false
  ) -> Bool {
    guard supportsCoreHaptics, profile.usesCoreHaptics else { return false }
    let pulses = Self.pulses(for: profile, event: event)
    guard !pulses.isEmpty else { return false }

    let cooldown = isPreview ? 0.0 : Self.minimumCooldown
    let sequence: UInt64
    stateLock.lock()
    if !Self.allowsTrigger(now: now, last: lastTriggerTime, cooldown: cooldown) {
      stateLock.unlock()
      return true
    }
    guard engineRunning else {
      stateLock.unlock()
      startAsyncIfNeeded(prewarming: profile)
      return false
    }
    lastTriggerTime = now
    latestSequence &+= 1
    sequence = latestSequence
    stateLock.unlock()

    let quantized = Self.quantize(pulses)
    let key = PlayerCacheKey(pulses: quantized)
    hapticsQueue.async { [weak self] in
      self?.executeQueuedPlay(key: key, quantized: quantized, sequence: sequence, enqueuedAt: now, isPreview: isPreview)
    }
    return true
  }

  /// 兼容旧调用签名：按四档预设异步预热。
  func warmUp(strength: KeyboardHapticStrength) {
    warmUp(profile: KeyboardHapticProfile.preset(strength))
  }

  /// 异步拉起 `CHHapticEngine` 并预编译高频按键播放器，不阻塞弹出动画或设置页交互。
  func warmUp(profile: KeyboardHapticProfile) {
    guard supportsCoreHaptics, profile.usesCoreHaptics else { return }
    startAsyncIfNeeded(prewarming: profile)
  }

  /// 键盘收起、页面消失或内存告警时停掉引擎并清掉缓存播放器，下次按需重建。
  func stop() {
    stateLock.lock()
    engineRunning = false
    engineStarting = false
    stateLock.unlock()
    hapticsQueue.async { [weak self] in
      guard let self else { return }
      self.players.removeAll(keepingCapacity: false)
      self.engine?.stop(completionHandler: nil)
    }
  }

  // MARK: - hapticsQueue 内部执行

  private func executeQueuedPlay(
    key: PlayerCacheKey,
    quantized: [QuantizedPulse],
    sequence: UInt64,
    enqueuedAt: TimeInterval,
    isPreview: Bool
  ) {
    let now = CACurrentMediaTime()
    stateLock.lock()
    let currentLatest = latestSequence
    let running = engineRunning
    if !running || Self.shouldDropQueuedRequest(
      sequence: sequence,
      latestSequence: currentLatest,
      enqueuedAt: enqueuedAt,
      now: now,
      isPreview: isPreview
    ) {
      droppedCount += 1
      stateLock.unlock()
      return
    }
    stateLock.unlock()

    guard let player = cachedPlayerOnQueue(for: key, quantized: quantized, now: now) else {
      stateLock.lock()
      droppedCount += 1
      stateLock.unlock()
      return
    }
    do {
      try player.start(atTime: CHHapticTimeImmediate)
      stateLock.lock()
      deliveredCount += 1
      stateLock.unlock()
    } catch {
      stateLock.lock()
      engineRunning = false
      droppedCount += 1
      stateLock.unlock()
      players.removeAll(keepingCapacity: true)
      startAsyncIfNeeded(prewarming: nil)
    }
  }

  private func startAsyncIfNeeded(prewarming profile: KeyboardHapticProfile?) {
    stateLock.lock()
    if engineRunning {
      stateLock.unlock()
      if let profile {
        hapticsQueue.async { [weak self] in self?.prewarmHotPlayersOnQueue(for: profile) }
      }
      return
    }
    if engineStarting {
      stateLock.unlock()
      return
    }
    engineStarting = true
    stateLock.unlock()

    hapticsQueue.async { [weak self] in
      guard let self else { return }
      if self.engine == nil {
        do {
          let created = try CHHapticEngine()
          created.playsHapticsOnly = true
          created.isAutoShutdownEnabled = true
          created.stoppedHandler = { [weak self] _ in
            self?.handleEngineInactive()
          }
          created.resetHandler = { [weak self] in
            self?.handleEngineInactive()
          }
          self.engine = created
        } catch {
          self.stateLock.lock()
          self.engineStarting = false
          self.engineRunning = false
          self.stateLock.unlock()
          return
        }
      }
      guard let engine = self.engine else {
        self.stateLock.lock()
        self.engineStarting = false
        self.stateLock.unlock()
        return
      }
      engine.start { [weak self] error in
        guard let self else { return }
        self.hapticsQueue.async {
          self.stateLock.lock()
          self.engineStarting = false
          self.engineRunning = (error == nil)
          self.stateLock.unlock()
          if error == nil, let profile {
            self.prewarmHotPlayersOnQueue(for: profile)
          }
        }
      }
    }
  }

  private func handleEngineInactive() {
    stateLock.lock()
    engineRunning = false
    engineStarting = false
    stateLock.unlock()
    hapticsQueue.async { [weak self] in
      self?.players.removeAll(keepingCapacity: true)
    }
  }

  private func prewarmHotPlayersOnQueue(for profile: KeyboardHapticProfile) {
    stateLock.lock()
    let running = engineRunning
    stateLock.unlock()
    guard running, profile.usesCoreHaptics else { return }
    let now = CACurrentMediaTime()
    let hotEvents: [EventKind] = [.key(.standard), .key(.space), .key(.backspace), .cursorTick]
    for event in hotEvents {
      let pulses = Self.pulses(for: profile, event: event)
      if !pulses.isEmpty {
        let quantized = Self.quantize(pulses)
        _ = cachedPlayerOnQueue(for: PlayerCacheKey(pulses: quantized), quantized: quantized, now: now)
      }
    }
  }

  private func cachedPlayerOnQueue(
    for key: PlayerCacheKey,
    quantized: [QuantizedPulse],
    now: TimeInterval
  ) -> CHHapticPatternPlayer? {
    if var existing = players[key] {
      existing.lastUse = now
      players[key] = existing
      return existing.value
    }
    guard let engine else { return nil }
    do {
      let events = quantized.map { pulse in
        CHHapticEvent(
          eventType: .hapticTransient,
          parameters: [
            CHHapticEventParameter(parameterID: .hapticIntensity, value: pulse.intensity),
            CHHapticEventParameter(parameterID: .hapticSharpness, value: pulse.sharpness),
          ],
          relativeTime: pulse.relativeTime
        )
      }
      let pattern = try CHHapticPattern(events: events, parameters: [])
      let player = try engine.makePlayer(with: pattern)
      Self.evictLeastRecentlyUsed(in: &players, capacity: Self.maxCachedPlayers)
      players[key] = (value: player, lastUse: now)
      return player
    } catch {
      return nil
    }
  }
}
