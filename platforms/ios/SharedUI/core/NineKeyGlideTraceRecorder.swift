import CoreGraphics
import Darwin
import Foundation

/// 九键真实滑行轨迹调试录制器（仅保存在本机 App Group，默认关闭）。
///
/// 在 `开发者选项` 显式打开后，记录九键每次滑行的键位几何、原始 `[x, y, ms]` 采样、引擎解码候选以及随后选词/撤回/丢弃原因，
/// 导出为每行一条 JSON 的 `.jsonl` 文件，格式可直接喂入离线基准回放脚本用于真机手指校准与算法调参。
/// 隐私模式及密码/凭据输入框下由调用方强制暂停；超过 2 MiB 自动轮转保留一份 `.1` 备份，写入失败绝不影响正常输入。
final class NineKeyGlideTraceRecorder: @unchecked Sendable {
  struct TraceSample: Equatable {
    let x: CGFloat
    let y: CGFloat
    let milliseconds: Double
  }

  struct TailRead {
    let size: Int
    let data: Data
    let lineCount: Int
  }

  static let shared = NineKeyGlideTraceRecorder()
  static let appGroupKey = "keyboard.debug.nineKeyGlideTrace"
  static let fileName = "nine-key-glide-traces.jsonl"
  static let maxBytes = 2 * 1024 * 1024
  private static let letterSlotCount = 26
  private static let pointLimit = 1_024

  private let lock = NSLock()
  private var file: URL?
  private var nextStrokeId: UInt64 = 1

  private static func downsampled(_ samples: [TraceSample], limit: Int = pointLimit) -> [TraceSample] {
    guard limit >= 2, samples.count > limit else { return samples }
    let last = samples.count - 1
    return (0..<limit).map { samples[$0 * last / (limit - 1)] }
  }

  /// 本机 App Group 开关（默认 false；开启后下次键盘出现/切换会话时生效）。
  static var isPreferenceEnabled: Bool {
    get { InputSchemePreference.appGroupDefaults.bool(forKey: appGroupKey) }
    set { InputSchemePreference.appGroupDefaults.set(newValue, forKey: appGroupKey) }
  }

  static func url(in directory: String) -> URL? {
    guard directory.hasPrefix("/") else { return nil }
    return URL(fileURLWithPath: directory, isDirectory: true).appendingPathComponent(fileName)
  }

  static func sharedFileURL() -> URL? {
    url(in: MetasequoiaInputSessionBridge.sharedStateDirectory)
  }

  /// 按约定清理九键轨迹录制文件及其 `.1` 轮转备份（若路径包含符号链接祖先则拒绝触碰）。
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

  private static func rejectsSymlinkAncestors(_ path: URL) -> Bool {
    SafePath.hasRefusedSymbolicLink(path)
  }

  /// 读取轨迹文件末尾文本、总字节数及粗略总行数（按换行符计数）。
  static func readTail(from url: URL, maximumBytes: Int = 64 * 1024) throws -> TailRead {
    guard maximumBytes > 0, !rejectsSymlinkAncestors(url) else {
      throw DiagnosticLog.TailReadFailure.invalidLimit
    }
    let descriptor = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
    guard descriptor >= 0 else {
      throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
    let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    defer { try? handle.close() }
    var fileStatus = stat()
    guard fstat(descriptor, &fileStatus) == 0,
          (fileStatus.st_mode & S_IFMT) == S_IFREG,
          fileStatus.st_nlink == 1,
          fileStatus.st_size >= 0,
          fileStatus.st_size <= Int64(Int.max) else {
      throw DiagnosticLog.TailReadFailure.tooLarge
    }
    let fileSize = Int(fileStatus.st_size)
    // 文件不大于 4 MiB（正常上限 2 MiB），一次流式计数换行并截出末尾展示文本。
    let allData = try handle.readToEnd() ?? Data()
    let lines = allData.reduce(into: 0) { count, byte in
      if byte == UInt8(ascii: "\n") { count += 1 }
    }
    let tailData = allData.count > maximumBytes ? Data(allData.suffix(maximumBytes)) : allData
    return TailRead(size: fileSize, data: tailData, lineCount: lines)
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

  /// 分配一个单调递增的轨迹序号，用于把滑行与随后的选词/删空事件关联起来。
  func allocateStrokeId() -> UInt64 {
    lock.lock()
    defer { lock.unlock() }
    let current = nextStrokeId
    nextStrokeId &+= 1
    return current
  }

  /// 单笔九键滑行抬手后的四段耗时拆解（毫秒）：输入线程排队、纯 FFI 引擎解码、主线程切回、UI 渲染。
  struct StageTiming: Equatable {
    let queueWaitMs: Double
    let engineMs: Double
    let mainHopMs: Double
    let renderMs: Double
  }

  /// 记录一次已送入解码的九键滑行轨迹与解码结果。
  func recordStroke(
    strokeId: UInt64,
    frames: [CGRect],
    samples: [TraceSample],
    landscape: Bool,
    hadPrefix: Bool,
    digitsBefore: String,
    handled: Bool,
    digits: String,
    reading: String,
    spellings: [String],
    candidates: [String],
    decodeMs: Double,
    stageTiming: StageTiming? = nil
  ) {
    guard isEnabled, frames.count == Self.letterSlotCount, !samples.isEmpty else { return }
    let width = frames.map(\.width).min() ?? 0
    let height = frames.map(\.height).min() ?? 0
    let keys = frames.map { [rounded1($0.midX), rounded1($0.midY)] }
    let cappedSamples = Self.downsampled(samples)
    let points: [[Double]] = cappedSamples.map { [rounded1($0.x), rounded1($0.y), $0.milliseconds.rounded()] }
    var object: [String: Any] = [
      "ts": Self.timestampString(),
      "kind": "stroke",
      "stroke_id": strokeId,
      "grid": 9,
      "landscape": landscape,
      "width": rounded1(width),
      "height": rounded1(height),
      "keys": keys,
      "points": points,
      "raw_point_count": samples.count,
      "had_prefix": hadPrefix,
      "digits_before": digitsBefore,
      "handled": handled,
      "digits": digits,
      "reading": reading,
      "spellings": Array(spellings.prefix(10)),
      "candidates": Array(candidates.prefix(10)),
      "decode_ms": (decodeMs * 10).rounded() / 10,
    ]
    if let stageTiming {
      object["queue_wait_ms"] = (max(0, stageTiming.queueWaitMs) * 10).rounded() / 10
      object["engine_ms"] = (max(0, stageTiming.engineMs) * 10).rounded() / 10
      object["main_hop_ms"] = (max(0, stageTiming.mainHopMs) * 10).rounded() / 10
      object["render_ms"] = (max(0, stageTiming.renderMs) * 10).rounded() / 10
    }
    appendJSONLine(object)
  }

  /// 记录手指在九键起滑后被短路/误滑丢弃的轨迹（例如过短误滑、双指 rollover 或系统取消）。
  func recordDrop(
    reason: String,
    frames: [CGRect],
    samples: [TraceSample],
    pathLength: CGFloat,
    landscape: Bool
  ) {
    guard isEnabled, !samples.isEmpty else { return }
    let width = frames.map(\.width).min() ?? 0
    let height = frames.map(\.height).min() ?? 0
    let keys = frames.count == Self.letterSlotCount ? frames.map { [rounded1($0.midX), rounded1($0.midY)] } : []
    let capped = Self.downsampled(samples)
    let points: [[Double]] = capped.map { [rounded1($0.x), rounded1($0.y), $0.milliseconds.rounded()] }
    let elapsed = max(0, (samples.last?.milliseconds ?? 0) - (samples.first?.milliseconds ?? 0))
    let object: [String: Any] = [
      "ts": Self.timestampString(),
      "kind": "drop",
      "reason": reason,
      "grid": 9,
      "landscape": landscape,
      "width": rounded1(width),
      "height": rounded1(height),
      "keys": keys,
      "points": points,
      "elapsed_ms": elapsed.rounded(),
      "path_len": rounded1(pathLength),
    ]
    appendJSONLine(object)
  }

  /// 记录刚解码出的滑行在候选栏上的真实结局：选中某候选、切换左侧拼音、空格上屏或退格/取消拒绝。
  func recordOutcome(
    strokeId: UInt64,
    action: String,
    index: Int? = nil,
    word: String? = nil,
    spelling: String? = nil,
    preedit: String? = nil
  ) {
    guard isEnabled else { return }
    var object: [String: Any] = [
      "ts": Self.timestampString(),
      "kind": "outcome",
      "stroke_id": strokeId,
      "action": action,
    ]
    if let index { object["index"] = index }
    if let word, !word.isEmpty { object["word"] = word }
    if let spelling, !spelling.isEmpty { object["spelling"] = spelling }
    if let preedit, !preedit.isEmpty { object["preedit"] = preedit }
    appendJSONLine(object)
  }

  private func rounded1(_ value: CGFloat) -> Double {
    guard value.isFinite else { return 0 }
    return (Double(value) * 10).rounded() / 10
  }

  private func appendJSONLine(_ object: [String: Any]) {
    guard JSONSerialization.isValidJSONObject(object),
          var line = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) else {
      return
    }
    line.append(UInt8(ascii: "\n"))
    lock.lock()
    defer { lock.unlock() }
    guard let file else { return }
    guard !Self.rejectsSymlinkAncestors(file) else { return }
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
