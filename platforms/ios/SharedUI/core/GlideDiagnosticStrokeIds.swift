import Foundation

/// 触摸记录（`glide-start-touches.jsonl`）与性能时间线（`glide-performance-timeline.jsonl`）
/// 共用的会话内匿名笔号：进程内单调递增，每次手势按下时分配一次，同一笔手势必为同一编号。
/// 取消、异步乱序丢弃、切输入框只会让某一侧缺一行，不会错配到别的笔；编号不含任何输入内容。
final class GlideDiagnosticStrokeIds: @unchecked Sendable {
  static let shared = GlideDiagnosticStrokeIds()

  private let lock = NSLock()
  private var next: UInt64 = 1

  func allocate() -> UInt64 {
    lock.lock()
    defer { lock.unlock() }
    let id = next
    next &+= 1
    return id
  }

  /// 仅供单测隔离使用。
  func reset() {
    lock.lock()
    defer { lock.unlock() }
    next = 1
  }
}

/// 两份诊断日志共用的匿名环境字段：只读 App 包自身版本，不触任何输入或上下文。
enum GlideDiagnosticMeta {
  /// 键盘扩展的短版本号（构建号），读不到时记 `unknown`，供跨轮次区分录制来源。
  static let build: String = {
    let info = Bundle.main.infoDictionary
    let short = info?["CFBundleShortVersionString"] as? String
    let buildNumber = info?["CFBundleVersion"] as? String
    switch (short, buildNumber) {
    case let (shortVersion?, buildVersion?): return "\(shortVersion)(\(buildVersion))"
    case let (shortVersion?, nil): return shortVersion
    case let (nil, buildVersion?): return buildVersion
    default: return "unknown"
    }
  }()
}
