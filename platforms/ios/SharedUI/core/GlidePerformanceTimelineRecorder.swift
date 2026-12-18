import CoreFoundation
import Darwin
import Foundation

/// 26 键与九键滑行共用的匿名全链路耗时记录器（默认关闭，仅保存在本机 App Group）。
///
/// 使用 `CACurrentMediaTime()` 同一单调时钟串联抬手、入队、引擎起止、主线程收到、渲染返回与首帧提交代理；
/// 只记录匿名 `stroke_id`、键区规模、投递路径、是否处理与各段毫秒数，绝不写入任何用户输入、读音或候选文字。
/// 隐私模式、密码/凭据框或编辑器归属不明时强制跳过。
final class GlidePerformanceTimelineRecorder: @unchecked Sendable {
  struct Entry: Equatable {
    let strokeId: UInt64
    let grid: Int
    let deliveryPath: String
    let handled: Bool
    let liftToEnqueueMs: Double
    let queueWaitMs: Double
    let engineMs: Double
    let mainHopMs: Double
    let renderMs: Double
    let firstFrameProxyMs: Double?
    let totalToRenderMs: Double
    let physFootprintMb: Double?
    let availableMemoryMb: Double?

    init(
      strokeId: UInt64,
      grid: Int,
      deliveryPath: String,
      handled: Bool,
      liftToEnqueueMs: Double,
      queueWaitMs: Double,
      engineMs: Double,
      mainHopMs: Double,
      renderMs: Double,
      firstFrameProxyMs: Double?,
      totalToRenderMs: Double,
      physFootprintMb: Double? = nil,
      availableMemoryMb: Double? = nil
    ) {
      self.strokeId = strokeId
      self.grid = grid
      self.deliveryPath = deliveryPath
      self.handled = handled
      self.liftToEnqueueMs = liftToEnqueueMs
      self.queueWaitMs = queueWaitMs
      self.engineMs = engineMs
      self.mainHopMs = mainHopMs
      self.renderMs = renderMs
      self.firstFrameProxyMs = firstFrameProxyMs
      self.totalToRenderMs = totalToRenderMs
      self.physFootprintMb = physFootprintMb
      self.availableMemoryMb = availableMemoryMb
    }
  }

  static let shared = GlidePerformanceTimelineRecorder()
  static let appGroupKey = "keyboard.debug.glidePerformanceTimeline"
  static let fileName = "glide-performance-timeline.jsonl"
  static let maxBytes = 2 * 1024 * 1024

  private let lock = NSLock()
  private var file: URL?
  private var nextStrokeId: UInt64 = 1

  static var isPreferenceEnabled: Bool {
    get { InputSchemePreference.appGroupDefaults.bool(forKey: appGroupKey) }
    set { InputSchemePreference.appGroupDefaults.set(newValue, forKey: appGroupKey) }
  }

  static func url(in directory: String) -> URL? {
    guard directory.hasPrefix("/") else { return nil }
    return URL(fileURLWithPath: directory, isDirectory: true).appendingPathComponent(fileName)
  }

  /// 共享状态目录中的时间线文件地址（供设置页与分析工具读取）。
  static func sharedFileURL() -> URL? {
    url(in: MetasequoiaInputSessionBridge.sharedStateDirectory)
  }

  /// 按约定清理临时性能计时文件及其 `.1` 轮转备份（若路径包含符号链接祖先则拒绝触碰）。
  static func removeFiles(in directory: String) {
    guard let main = url(in: directory), !SafePath.hasRefusedSymbolicLink(main) else { return }
    let manager = FileManager.default
    for target in [main, main.appendingPathExtension("1")] {
      var st = stat()
      if lstat(target.path, &st) == 0 && (st.st_mode & S_IFMT) == S_IFREG {
        try? manager.removeItem(at: target)
      }
    }
  }

  func configure(directory: String?, enabled: Bool) {
    lock.lock()
    defer { lock.unlock() }
    file = enabled ? directory.flatMap(Self.url(in:)) : nil
  }

  var isEnabled: Bool {
    lock.lock()
    defer { lock.unlock() }
    return file != nil
  }

  func allocateStrokeId() -> UInt64 {
    lock.lock()
    defer { lock.unlock() }
    let current = nextStrokeId
    nextStrokeId &+= 1
    return current
  }

  func record(_ entry: Entry, isSensitiveContext: Bool) {
    guard isEnabled, !isSensitiveContext else { return }
    var object: [String: Any] = [
      "ts": Self.timestampString(),
      "kind": "glide_timeline",
      "stroke_id": entry.strokeId,
      "grid": entry.grid,
      "delivery_path": entry.deliveryPath,
      "handled": entry.handled,
      "lift_to_enqueue_ms": Self.rounded2(max(0, entry.liftToEnqueueMs)),
      "queue_wait_ms": Self.rounded2(max(0, entry.queueWaitMs)),
      "engine_ms": Self.rounded2(max(0, entry.engineMs)),
      "main_hop_ms": Self.rounded2(max(0, entry.mainHopMs)),
      "render_ms": Self.rounded2(max(0, entry.renderMs)),
      "total_to_render_ms": Self.rounded2(max(0, entry.totalToRenderMs)),
    ]
    if let proxy = entry.firstFrameProxyMs {
      object["first_frame_proxy_ms"] = Self.rounded2(max(0, proxy))
    }
    if let footprintMb = entry.physFootprintMb {
      object["phys_footprint_mb"] = Self.rounded2(max(0, footprintMb))
    }
    if let availableMb = entry.availableMemoryMb {
      object["available_memory_mb"] = Self.rounded2(max(0, availableMb))
    }
    appendJSONLine(object)
  }

  private static func rounded2(_ value: Double) -> Double {
    guard value.isFinite else { return 0 }
    return (value * 100).rounded() / 100
  }

  private func appendJSONLine(_ object: [String: Any]) {
    guard JSONSerialization.isValidJSONObject(object),
          var line = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) else {
      return
    }
    line.append(UInt8(ascii: "\n"))
    lock.lock()
    defer { lock.unlock() }
    guard let file, !SafePath.hasRefusedSymbolicLink(file) else { return }
    let manager = FileManager.default
    var existing = stat()
    if lstat(file.path, &existing) == 0
        && ((existing.st_mode & S_IFMT) != S_IFREG || existing.st_nlink != 1) {
      return
    }
    if let size = (try? manager.attributesOfItem(atPath: file.path))?[.size] as? NSNumber,
       size.intValue > Self.maxBytes {
      let rotated = file.appendingPathExtension("1")
      try? manager.removeItem(at: rotated)
      try? manager.moveItem(at: file, to: rotated)
    }
    if !manager.fileExists(atPath: file.path) {
      manager.createFile(atPath: file.path, contents: nil, attributes: [.posixPermissions: 0o600])
    }
    guard let handle = try? FileHandle(forWritingTo: file) else { return }
    defer { try? handle.close() }
    var opened = stat()
    guard fstat(handle.fileDescriptor, &opened) == 0,
          (opened.st_mode & S_IFMT) == S_IFREG,
          opened.st_nlink == 1 else { return }
    _ = try? handle.seekToEnd()
    try? handle.write(contentsOf: line)
  }

  private static let timestampFormatter: ISO8601DateFormatter = {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return formatter
  }()

  private static func timestampString() -> String {
    timestampFormatter.string(from: Date())
  }
}
