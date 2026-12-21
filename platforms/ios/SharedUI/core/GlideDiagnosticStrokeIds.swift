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

/// 两份诊断日志共用的进程内临时随机会话号：进程生命周期内只生成一次，随行写入 `session_id`。
/// 文件跨进程保留，而笔号每次启动都从 1 重新计——分析端按 `(session_id, stroke_id)` 一对一
/// 配对后，两次启动的同号笔不再错配；旧格式行没有这个键，分析端如实报歧义而不是静默合并。
/// 值是随机 64 位十六进制，不含任何输入内容或设备标识。
enum GlideDiagnosticSessionId {
  static let value: String = {
    var generator = SystemRandomNumberGenerator()
    return String(format: "%016llx", UInt64.random(in: UInt64.min...UInt64.max, using: &generator))
  }()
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
