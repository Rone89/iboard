import CoreFoundation
import Foundation
import QuartzCore

/// 一次 `render()` 调用内部的阶段耗时结果（纯数值，不携带任何输入、读音、候选文字或路径）。
struct RenderPhaseRecord: Equatable {
  let stateUpdateMs: Double
  let candidateMergeMs: Double
  /// 父阶段自身耗时与五个子阶段耗时之和。
  let candidateStripMs: Double
  let panelAnnotationsMs: Double
  let spellingStripMs: Double
  let glossesMs: Double
  let onlineCandidatesMs: Double
  let tailMs: Double
  let otherMs: Double
  /// chrome 父阶段自身耗时与四个子阶段耗时之和。
  let stripChromeMs: Double
  let stripChipsMs: Double
  let stripLayoutMs: Double
  let stripPillMs: Double
  let stripTransitionMs: Double
  let chromeSnapshotMs: Double
  let chromeTopbarMs: Double
  let chromeDecorMs: Double
  let chromeLayoutMs: Double

  init(
    stateUpdateMs: Double,
    candidateMergeMs: Double,
    candidateStripMs: Double,
    panelAnnotationsMs: Double,
    spellingStripMs: Double,
    glossesMs: Double,
    onlineCandidatesMs: Double,
    tailMs: Double,
    otherMs: Double,
    stripChromeMs: Double = 0,
    stripChipsMs: Double = 0,
    stripLayoutMs: Double = 0,
    stripPillMs: Double = 0,
    stripTransitionMs: Double = 0,
    chromeSnapshotMs: Double = 0,
    chromeTopbarMs: Double = 0,
    chromeDecorMs: Double = 0,
    chromeLayoutMs: Double = 0
  ) {
    self.stateUpdateMs = stateUpdateMs
    self.candidateMergeMs = candidateMergeMs
    self.candidateStripMs = candidateStripMs
    self.panelAnnotationsMs = panelAnnotationsMs
    self.spellingStripMs = spellingStripMs
    self.glossesMs = glossesMs
    self.onlineCandidatesMs = onlineCandidatesMs
    self.tailMs = tailMs
    self.otherMs = otherMs
    self.stripChromeMs = stripChromeMs
    self.stripChipsMs = stripChipsMs
    self.stripLayoutMs = stripLayoutMs
    self.stripPillMs = stripPillMs
    self.stripTransitionMs = stripTransitionMs
    self.chromeSnapshotMs = chromeSnapshotMs
    self.chromeTopbarMs = chromeTopbarMs
    self.chromeDecorMs = chromeDecorMs
    self.chromeLayoutMs = chromeLayoutMs
  }
}

/// 按固定槽位累加 `render()` 各阶段耗时的计时器，只在主线程使用。
///
/// 录制关闭时由调用方传入 `isRecording: false`：`begin` / `end` 直接返回，不读时钟、不分配集合；
/// `finish()` 返回 `nil`。`begin` 在上一阶段尚未结束时先结算上一阶段，`finish()` 会自动结算仍在进行的阶段，
/// 因此少写一次 `end()` 也不会把时间漏算进 `other`。
@MainActor
struct RenderPhaseTimeline {
  enum Phase: Int, CaseIterable {
    case stateUpdate
    case candidateMerge
    case candidateStrip
    case panelAnnotations
    case spellingStrip
    case glosses
    case onlineCandidates
    case tail
    case stripChrome
    case stripChips
    case stripLayout
    case stripPill
    case stripTransition
    case chromeSnapshot
    case chromeTopbar
    case chromeDecor
    case chromeLayout

    /// 子阶段的父阶段；顶层阶段返回 `nil`。
    var parent: Phase? {
      switch self {
      case .stripChrome, .stripChips, .stripLayout, .stripPill, .stripTransition:
        return .candidateStrip
      case .chromeSnapshot, .chromeTopbar, .chromeDecor, .chromeLayout:
        return .stripChrome
      default:
        return nil
      }
    }
  }

  /// 最近一次 `render()` 留下的结果；读取即清空，避免读到上一笔的旧值。
  static var pendingRecord: RenderPhaseRecord?

  /// 正在计时中的那一次 `render()` 的计时器，供 `render()` 调用的函数继续细分。
  ///
  /// 结构体是值类型，复制一份出来再 `begin` 会丢数据，因此这里是唯一存放处；
  /// 嵌套 `render()` 时保存并恢复上一层的值。
  static var current: RenderPhaseTimeline?

  /// 产生 `pendingRecord` 的那次 `render()` 调用令牌；始终与 `pendingRecord` 同步写入。
  static var pendingRecordToken: UInt64 = 0

  /// 每次进入 `render()` 递增的调用序号。手势记录方在抬手前取一次快照，
  /// 交付时用它筛选“本笔渲染”的子阶段，未渲染的笔不得消费残留记录。
  static private(set) var callToken: UInt64 = 0

  /// 进入一次 `render()`：递增并返回本次调用的令牌。
  static func beginCall() -> UInt64 {
    callToken &+= 1
    return callToken
  }

  /// 记录一次 `render()` 的结果及其调用令牌；`record` 为 `nil` 时同时清掉残留，
  /// 与旧写法一致：关闭采样时也不把上一笔结果留给下一笔。
  static func setPendingRecord(_ record: RenderPhaseRecord?, token: UInt64) {
    pendingRecordToken = token
    pendingRecord = record
  }

  /// 取走并清空 `pendingRecord`。
  static func takePendingRecord() -> RenderPhaseRecord? {
    defer { pendingRecord = nil }
    return pendingRecord
  }

  /// 仅当记录来自 `token` 之后开始的 `render()`（即本次手势交付期间发生的渲染）才取走；
  /// 否则保留现场返回 `nil`。跳过渲染的笔因此拿到 `nil`，不再混入上一笔或普通打字的子阶段。
  static func takePendingRecord(onOrAfter token: UInt64) -> RenderPhaseRecord? {
    guard let record = pendingRecord, pendingRecordToken > token else { return nil }
    pendingRecord = nil
    return record
  }

  private(set) var isRecording: Bool
  /// 仅测试注入假时钟；生产路径传 `nil`，不产生闭包分配。
  private let clock: (() -> CFTimeInterval)?
  private var startedAt: CFTimeInterval = 0
  private var activePhase: Phase?
  private var activeStartedAt: CFTimeInterval = 0
  // 固定槽位以内联属性存放，按 `Phase` 分派，不使用数组或字符串字典。
  private var stateUpdateMs: Double = 0
  private var candidateMergeMs: Double = 0
  private var candidateStripMs: Double = 0
  private var panelAnnotationsMs: Double = 0
  private var spellingStripMs: Double = 0
  private var glossesMs: Double = 0
  private var onlineCandidatesMs: Double = 0
  private var tailMs: Double = 0
  private var stripChromeMs: Double = 0
  private var stripChipsMs: Double = 0
  private var stripLayoutMs: Double = 0
  private var stripPillMs: Double = 0
  private var stripTransitionMs: Double = 0
  private var chromeSnapshotMs: Double = 0
  private var chromeTopbarMs: Double = 0
  private var chromeDecorMs: Double = 0
  private var chromeLayoutMs: Double = 0

  init(isRecording: Bool, clock: (() -> CFTimeInterval)? = nil) {
    self.isRecording = isRecording
    self.clock = isRecording ? clock : nil
    if isRecording { startedAt = Self.now(clock) }
  }

  /// 开始计时某个阶段；上一阶段若尚未结束先结算上一阶段。
  mutating func begin(_ phase: Phase) {
    guard isRecording else { return }
    if activePhase != nil { end() }
    activePhase = phase
    activeStartedAt = Self.now(clock)
  }

  /// 结束当前阶段并把耗时累加到对应槽位；未录制或没有进行中的阶段时什么都不做。
  mutating func end() {
    guard isRecording, let phase = activePhase else { return }
    let elapsed = max(0, (Self.now(clock) - activeStartedAt) * 1_000)
    activePhase = nil
    add(elapsed, to: phase)
  }

  /// 结束当前阶段并生成结果；未开启录制时返回 `nil`。调用后停止计时，再次调用返回 `nil`。
  mutating func finish() -> RenderPhaseRecord? {
    guard isRecording else { return nil }
    if activePhase != nil { end() }
    let totalMs = max(0, (Self.now(clock) - startedAt) * 1_000)
    isRecording = false
    let chromeTotalMs = stripChromeMs + chromeSnapshotMs + chromeTopbarMs
      + chromeDecorMs + chromeLayoutMs
    let candidateStripTotalMs = candidateStripMs + chromeTotalMs + stripChipsMs
      + stripLayoutMs + stripPillMs + stripTransitionMs
    let measured = stateUpdateMs + candidateMergeMs + candidateStripTotalMs
      + panelAnnotationsMs + spellingStripMs + glossesMs
      + onlineCandidatesMs + tailMs
    return RenderPhaseRecord(
      stateUpdateMs: stateUpdateMs,
      candidateMergeMs: candidateMergeMs,
      candidateStripMs: candidateStripTotalMs,
      panelAnnotationsMs: panelAnnotationsMs,
      spellingStripMs: spellingStripMs,
      glossesMs: glossesMs,
      onlineCandidatesMs: onlineCandidatesMs,
      tailMs: tailMs,
      otherMs: max(0, totalMs - measured),
      stripChromeMs: chromeTotalMs,
      stripChipsMs: stripChipsMs,
      stripLayoutMs: stripLayoutMs,
      stripPillMs: stripPillMs,
      stripTransitionMs: stripTransitionMs,
      chromeSnapshotMs: chromeSnapshotMs,
      chromeTopbarMs: chromeTopbarMs,
      chromeDecorMs: chromeDecorMs,
      chromeLayoutMs: chromeLayoutMs
    )
  }

  private mutating func add(_ elapsedMs: Double, to phase: Phase) {
    switch phase {
    case .stateUpdate: stateUpdateMs += elapsedMs
    case .candidateMerge: candidateMergeMs += elapsedMs
    case .candidateStrip: candidateStripMs += elapsedMs
    case .panelAnnotations: panelAnnotationsMs += elapsedMs
    case .spellingStrip: spellingStripMs += elapsedMs
    case .glosses: glossesMs += elapsedMs
    case .onlineCandidates: onlineCandidatesMs += elapsedMs
    case .tail: tailMs += elapsedMs
    case .stripChrome: stripChromeMs += elapsedMs
    case .stripChips: stripChipsMs += elapsedMs
    case .stripLayout: stripLayoutMs += elapsedMs
    case .stripPill: stripPillMs += elapsedMs
    case .stripTransition: stripTransitionMs += elapsedMs
    case .chromeSnapshot: chromeSnapshotMs += elapsedMs
    case .chromeTopbar: chromeTopbarMs += elapsedMs
    case .chromeDecor: chromeDecorMs += elapsedMs
    case .chromeLayout: chromeLayoutMs += elapsedMs
    }
  }

  private static func now(_ clock: (() -> CFTimeInterval)?) -> CFTimeInterval {
    if let clock { return clock() }
    return CACurrentMediaTime()
  }
}
