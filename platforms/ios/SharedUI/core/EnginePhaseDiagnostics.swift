import CoreFoundation
import Darwin
import Foundation
import QuartzCore

/// 一次异步滑行引擎调用内部三段的耗时与期间进程缺页增量（纯数值，不携带任何输入、读音、候选文字或路径）。
struct GlideEnginePhaseTiming: Equatable {
  /// `msimeClientGlideRaw` 从调用到返回的耗时；未返回时为 `nil`。
  let ffiMs: Double?
  /// Swift 侧解析响应 JSON 的耗时；解码失败或未完成时为 `nil`。
  let decodeMs: Double?
  /// 把字典映射成 `MetasequoiaInputSnapshot` 的耗时；未完成时为 `nil`。
  let snapshotMs: Double?
  /// 引擎调用期间进程缺页增量（次）；未调用 `finish()` 时为 `nil`。
  let pageFaults: Int?
}

/// 把 `enqueueGlide` 的 `engine_ms` 拆成 FFI、解码、快照三段，并记录期间的进程缺页数。
///
/// 只在采样开关开启时由输入线程创建；关闭时不构造本类型，也不读时钟、不调用 `getrusage`。
struct GlideEnginePhaseDiagnostics: Equatable {
  /// 构造时的时间点，作为缺页起始计数的参照。
  let startedAt: CFTimeInterval
  let startPageFaults: Int
  private(set) var ffiFinishedAt: CFTimeInterval?
  private(set) var decodeFinishedAt: CFTimeInterval?
  private(set) var finishedAt: CFTimeInterval?
  private(set) var endPageFaults: Int?

  init() {
    startedAt = CACurrentMediaTime()
    startPageFaults = Self.pageFaultCount()
  }

  /// 当前进程累计缺页数（`ru_minflt + ru_majflt`）。
  ///
  /// 本机实测 `ru_minflt` 恒为 0、`ru_majflt` 随缺页增长，两者相加即是进程缺页总数；
  /// `proc_pid_rusage` 的同类字段恒为 0，不使用。
  static func pageFaultCount() -> Int {
    var usage = rusage()
    guard getrusage(RUSAGE_SELF, &usage) == 0 else { return 0 }
    return Int(usage.ru_minflt) + Int(usage.ru_majflt)
  }

  mutating func markFFIFinished() {
    ffiFinishedAt = CACurrentMediaTime()
  }

  mutating func markDecodeFinished() {
    decodeFinishedAt = CACurrentMediaTime()
  }

  /// 结束计时并取一次结束缺页数；调用后不再记录后续时间点。
  mutating func finish() {
    finishedAt = CACurrentMediaTime()
    endPageFaults = Self.pageFaultCount()
  }

  /// 以引擎起止计时里的 `engineStartedAt` 为基准，把各时间点换算成毫秒并算出缺页增量。
  /// 缺某一段（例如解码失败没有标记解码结束）时对应字段为 `nil`，三段之和不会超过 `engine_ms`。
  func timing(engineStartedAt: CFTimeInterval) -> GlideEnginePhaseTiming {
    let ffiMs = ffiFinishedAt.map { max(0, ($0 - engineStartedAt) * 1_000) }
    let decodeMs: Double? = {
      guard let ffiFinishedAt, let decodeFinishedAt else { return nil }
      return max(0, (decodeFinishedAt - ffiFinishedAt) * 1_000)
    }()
    let snapshotMs: Double? = {
      guard let decodeFinishedAt, let finishedAt else { return nil }
      return max(0, (finishedAt - decodeFinishedAt) * 1_000)
    }()
    let pageFaults = endPageFaults.map { max(0, $0 - startPageFaults) }
    return GlideEnginePhaseTiming(
      ffiMs: ffiMs,
      decodeMs: decodeMs,
      snapshotMs: snapshotMs,
      pageFaults: pageFaults
    )
  }
}
