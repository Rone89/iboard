import CoreGraphics
import Darwin
import Foundation

/// 滑行起滑的触摸记录器（仅保存在本机 App Group，默认关闭）。
///
/// 手势识别器跟踪的每一根手指记一行：按下时的上下文、整笔触摸的移动事件序列（含起滑后直至抬手），以及这一笔的实际结局。
/// 起滑判定只取决于这些输入，所以同一份记录可以在 Mac 上按别的曲线重放（`scripts/glide-start-replay.sh`），
/// 逐笔比较（包括起滑更晚的曲线），不必在手机上装两个包各打一遍。只记几何、时间和结局，不记候选和上屏的文字；
/// 隐私模式和密码/凭据输入框下由调用方关掉；超过 8 MiB 轮转保留一份 `.1`，写入失败不影响输入。
final class GlideStartTouchRecorder: @unchecked Sendable {
  /// 起滑方式：移动中直接起滑，或九键抬手补判起滑。
  enum StartKind: String {
    case move
    case lift
  }

  /// 被跟踪的一根手指：识别器按下时建立，移动时追加事件，结束时写出。
  struct Touch {
    let curve: String
    /// 会话内匿名笔号，与性能时间线共用的 `GlideDiagnosticStrokeIds`；同一笔两份日志同号。
    var strokeId: UInt64?
    /// 26 或 9。
    let grid: Int
    let downKey: Int
    let down: CGPoint
    /// 按下时距上一次字母点按的毫秒数；没有近期点按时为 nil。
    let sinceTap: Double?
    let rapidTyping: Bool
    let startedInGap: Bool
    let frames: [CGRect]
    let semicolon: CGRect?
    /// 整笔触摸每次移动事件的 `[x, y, 自按下起的毫秒数, 是否允许纵向起滑]`，第一个是按下；起滑后继续追加至抬手或达上限，供离线回放起滑更晚的曲线。
    private(set) var events: [[Double]]
    /// 起滑那次事件的下标（仅移动起滑）；抬手补判或没起滑为 nil。
    private(set) var began: Int?
    /// 起滑方式（`"move"` 或 `"lift"`）；没起滑为 nil。
    private(set) var beganKind: StartKind?
    /// 抬手时刻是否允许纵向起滑与宿主状态是否仍就绪（供九键抬手补判离线回放校验）。
    var liftAllowVertical: Bool?
    var liftHostReady: Bool?
    var outcome = ""
    /// 抬手或被系统取消时的 `[x, y, 自按下起的毫秒数]`；手势没等到抬手就被重置时为 nil。
    var end: [Double]?
    /// 到抬手为止的累计路径长度（pt）。
    var path: Double?

    init(curve: String, strokeId: UInt64? = nil, grid: Int, downKey: Int, down: CGPoint, sinceTap: Double?, rapidTyping: Bool,
         startedInGap: Bool, frames: [CGRect], semicolon: CGRect?) {
      self.curve = curve
      self.strokeId = strokeId
      self.grid = grid
      self.downKey = downKey
      self.down = down
      self.sinceTap = sinceTap
      self.rapidTyping = rapidTyping
      self.startedInGap = startedInGap
      self.frames = frames
      self.semicolon = semicolon
      events = [[Self.number(down.x), Self.number(down.y), 0, 1]]
    }

    /// 追加一次移动事件。事件数到上限后不再追加，这一笔回放时会被标成不完整。
    mutating func addEvent(x: CGFloat, y: CGFloat, milliseconds: Double, allowVertical: Bool) {
      guard events.count < GlideStartTouchRecorder.eventLimit else { return }
      events.append([Self.number(x), Self.number(y), Self.number(milliseconds, digits: 2), allowVertical ? 1 : 0])
    }

    /// 刚刚起滑：记下起滑方式（移动起滑记录触发事件下标，抬手补判不伪造移动事件）。
    mutating func markBegan(kind: StartKind = .move) {
      beganKind = kind
      began = kind == .move ? events.count - 1 : nil
    }

    /// 事件数是否被截断。
    var isTruncated: Bool { events.count >= GlideStartTouchRecorder.eventLimit }

    /// 写进文件的一行。
    var object: [String: Any] {
      var result: [String: Any] = [
        "ts": GlideStartTouchRecorder.timestampString(),
        "kind": "touch",
        "v": 1,
        "curve": curve,
        "grid": grid,
        "down_key": downKey,
        "down": [Self.number(down.x), Self.number(down.y)],
        "rapid": rapidTyping,
        "gap": startedInGap,
        "keys": frames.map { [Self.number($0.minX), Self.number($0.minY), Self.number($0.width), Self.number($0.height)] },
        "ev": events,
        "out": outcome,
        "build": GlideDiagnosticMeta.build,
      ]
      if let strokeId { result["stroke_id"] = strokeId }
      result["session_id"] = GlideDiagnosticSessionId.value
      if let sinceTap { result["since_tap"] = Self.number(sinceTap, digits: 2) }
      if let semicolon {
        result["semi"] = [Self.number(semicolon.minX), Self.number(semicolon.minY), Self.number(semicolon.width), Self.number(semicolon.height)]
      }
      if let began { result["began"] = began }
      if let beganKind { result["began_kind"] = beganKind.rawValue }
      if let liftAllowVertical { result["lift_allow_vertical"] = liftAllowVertical }
      if let liftHostReady { result["lift_host_ready"] = liftHostReady }
      if let end { result["end"] = end.map { Self.number($0, digits: 2) } }
      if let path { result["path"] = Self.number(path, digits: 2) }
      if isTruncated { result["truncated"] = true }
      return result
    }

    /// JSON 里只放有限的数：不是有限数的坐标或时间记 0。
    private static func number(_ value: Double, digits: Int? = nil) -> Double {
      guard value.isFinite else { return 0 }
      guard let digits else { return value }
      let scale = pow(10, Double(digits))
      return (value * scale).rounded() / scale
    }

    private static func number(_ value: CGFloat, digits: Int? = nil) -> Double {
      number(Double(value), digits: digits)
    }
  }

  static let shared = GlideStartTouchRecorder()
  /// 本机 App Group 开关（默认关；开启后下次键盘出现时生效）。
  static let appGroupKey = "keyboard.debug.glideStartTouchTrace"
  /// 开发者选的起滑曲线名（本机 App Group，不随设置同步）；没有这个键就是出厂曲线。
  static let curveKey = "keyboard.debug.glideStartCurve"
  /// 切角折减实验开关（本机 App Group，默认关闭）；下次弹出键盘时生效，只用于中文 26 键全拼内置引擎。
  static let turnArcTrialKey = "keyboard.debug.glideTurnArcTrial"
  /// 空候选恢复实验开关（本机 App Group，默认关闭）；下次弹出键盘时生效，只用于中文 26 键全拼内置引擎。
  static let tailRecoveryKey = "keyboard.debug.glideTailRecovery"
  static let fileName = "glide-start-touches.jsonl"
  static let maxBytes = 8 * 1024 * 1024
  /// 一笔触摸最多记多少次移动事件。
  static let eventLimit = 512

  private let lock = NSLock()
  private var file: URL?

  static var isPreferenceEnabled: Bool {
    get { InputSchemePreference.appGroupDefaults.bool(forKey: appGroupKey) }
    set { InputSchemePreference.appGroupDefaults.set(newValue, forKey: appGroupKey) }
  }

  /// 开发者选的起滑曲线名；nil 表示出厂。
  static var curveOverride: String? {
    get { InputSchemePreference.appGroupDefaults.string(forKey: curveKey) }
    set {
      if let newValue {
        InputSchemePreference.appGroupDefaults.set(newValue, forKey: curveKey)
      } else {
        InputSchemePreference.appGroupDefaults.removeObject(forKey: curveKey)
      }
    }
  }

  /// 是否启用切角折减实验（multi + 折减 0.35 + cap 0.50）；默认关闭。
  static var isTurnArcTrialEnabled: Bool {
    get { InputSchemePreference.appGroupDefaults.bool(forKey: turnArcTrialKey) }
    set { InputSchemePreference.appGroupDefaults.set(newValue, forKey: turnArcTrialKey) }
  }

  /// 是否启用空候选恢复实验；默认关闭，与切角折减实验互不依赖。
  static var isTailRecoveryEnabled: Bool {
    get { InputSchemePreference.appGroupDefaults.bool(forKey: tailRecoveryKey) }
    set { InputSchemePreference.appGroupDefaults.set(newValue, forKey: tailRecoveryKey) }
  }

  static func url(in directory: String) -> URL? {
    guard directory.hasPrefix("/") else { return nil }
    return URL(fileURLWithPath: directory, isDirectory: true).appendingPathComponent(fileName)
  }

  static func sharedFileURL() -> URL? {
    url(in: MetasequoiaInputSessionBridge.sharedStateDirectory)
  }

  /// 按约定清理起滑触摸录制文件及其 `.1` 轮转备份（若路径包含符号链接祖先则拒绝触碰）。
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

  /// 写出一根手指的完整记录。
  func record(_ touch: Touch) {
    appendJSONLine(touch.object)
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
