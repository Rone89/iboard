import CoreGraphics
import Foundation

/// 把 `GlideStartTouchRecorder` 记下的一笔触摸按某条起滑曲线重放。
///
/// 逐事件照 `GlideTypingGestureRecognizer.touchesMoved` 在起滑之前的判定走，调用的是同一个 `GlideTyping.startsGlide`；
/// 这里只复现识别器在起滑之前自己维护的那两样状态（首次移动的锁存和速度）。识别器改了那一段时，`isFaithful` 的保真自检会报出不一致。
/// 不属于任何 App target：命令行 `glide-start-replay` 和 `MSIMEKeyboardTests` 各自把它编进去。
enum GlideStartReplay {
  /// 起滑方式：移动中直接起滑，或九键抬手补判起滑（独立定义，避免离线 CLI 依赖宿主录制器）。
  enum StartKind: String {
    case move
    case lift
  }

  struct Event: Equatable {
    var point: CGPoint
    /// 自按下起的毫秒数。
    var milliseconds: Double
    var allowVertical: Bool
  }

  enum Outcome: String {
    case tap, glide, shortSlip = "short_slip", earlyRollover = "early_rollover"
    case cancelled, aborted, multiTouch = "multi_touch", reset

    /// 抬手之前手势就被重置的几种，记录里没有终点。
    var hasEnd: Bool { self != .earlyRollover && self != .aborted && self != .multiTouch && self != .reset }
  }

  /// 录下的一笔触摸：`GlideStartTouchRecorder.Touch` 写出的那一行（`v` 为 1）。
  struct Touch {
    var curve: GlideTyping.StartThresholdCurve
    var downKey: Int
    var down: CGPoint
    var sinceTap: Double?
    var rapidTyping: Bool
    var startedInGap: Bool
    var frames: [CGRect]
    var semicolon: CGRect?
    var events: [Event]
    var began: Int?
    var beganKind: StartKind?
    var liftAllowVertical: Bool?
    var liftHostReady: Bool?
    var outcome: Outcome
    var end: Event?
    var path: CGFloat?
    /// 移动事件记到上限，后面的事件没进文件，这一笔不能回放。
    var truncated: Bool

    /// 按下之后落在紧跟点按的窗口内（默认 0.5 秒）；连续打字时几乎每笔都是。
    var followsTap: Bool { (sinceTap ?? .infinity) < GlideTyping.gatedDecayAfterTapWindow * 1000 }
  }

  enum DecodeError: Error, CustomStringConvertible {
    case invalid(String)

    var description: String {
      switch self {
      case .invalid(let reason): return "记录读不了：\(reason)"
      }
    }
  }

  static func decode(_ object: [String: Any]) throws -> Touch {
    func fail(_ reason: String) -> DecodeError { .invalid(reason) }
    func number(_ value: Any?) throws -> Double {
      guard let value, let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
            number.doubleValue.isFinite else { throw fail("缺一个数或它不是数") }
      return number.doubleValue
    }
    func integer(_ value: Any?) throws -> Int {
      let parsed = try number(value)
      guard parsed.rounded() == parsed, abs(parsed) < 1_000_000_000 else { throw fail("缺一个整数") }
      return Int(parsed)
    }
    func flag(_ value: Any?, default fallback: Bool = false) -> Bool { (value as? Bool) ?? fallback }
    func point(_ value: Any?) throws -> CGPoint {
      guard let values = value as? [Any], values.count == 2 else { throw fail("坐标要有两个数") }
      return CGPoint(x: try number(values[0]), y: try number(values[1]))
    }
    func rect(_ value: Any?) throws -> CGRect {
      guard let values = value as? [Any], values.count == 4 else { throw fail("矩形要有四个数") }
      return CGRect(x: try number(values[0]), y: try number(values[1]), width: try number(values[2]), height: try number(values[3]))
    }

    guard object["kind"] as? String == "touch", try integer(object["v"]) == 1 else { throw fail("不是触摸记录或版本不对") }
    guard let curveName = object["curve"] as? String,
          let curve = GlideTyping.StartThresholdCurve(rawValue: curveName) else { throw fail("曲线名不对") }
    guard let rawKeys = object["keys"] as? [Any], rawKeys.count == GlideTyping.letters.count else {
      throw fail("字母键矩形不是 \(GlideTyping.letters.count) 个")
    }
    let frames = try rawKeys.map(rect)
    guard let rawEvents = object["ev"] as? [Any], let first = rawEvents.first else { throw fail("没有事件") }
    let events = try rawEvents.map { raw -> Event in
      guard let values = raw as? [Any], values.count == 4 else { throw fail("事件要有四个数") }
      return Event(point: CGPoint(x: try number(values[0]), y: try number(values[1])),
                   milliseconds: try number(values[2]), allowVertical: try number(values[3]) != 0)
    }
    guard try number((first as? [Any])?[2]) == 0 else { throw fail("第一个事件不是按下") }
    guard let outcome = Outcome(rawValue: object["out"] as? String ?? "") else { throw fail("结局不对") }
    var end: Event?
    if let raw = object["end"], !(raw is NSNull) {
      guard let values = raw as? [Any], values.count == 3 else { throw fail("终点要有三个数") }
      end = Event(point: CGPoint(x: try number(values[0]), y: try number(values[1])),
                  milliseconds: try number(values[2]), allowVertical: true)
    }
    let began = try object["began"].map { try integer($0) }
    if let began, !events.indices.contains(began) || began == 0 { throw fail("起滑下标超出事件范围") }
    let beganKindRaw = object["began_kind"] as? String
    let beganKind = beganKindRaw.flatMap(StartKind.init(rawValue:))
    if beganKindRaw != nil && beganKind == nil { throw fail("起滑方式不对") }
    let liftAllowVertical = object["lift_allow_vertical"] as? Bool
    let liftHostReady = object["lift_host_ready"] as? Bool
    return Touch(
      curve: curve,
      downKey: try integer(object["down_key"]),
      down: try point(object["down"]),
      sinceTap: try object["since_tap"].map { try number($0) },
      rapidTyping: flag(object["rapid"]),
      startedInGap: flag(object["gap"]),
      frames: frames,
      semicolon: try (object["semi"] as? [Any]).map(rect),
      events: events,
      began: began,
      beganKind: beganKind,
      liftAllowVertical: liftAllowVertical,
      liftHostReady: liftHostReady,
      outcome: outcome,
      end: end,
      path: try object["path"].map { CGFloat(try number($0)) },
      truncated: flag(object["truncated"])
    )
  }

  /// 某条曲线上这一笔在第几次事件起滑，以及那时的时刻和离按下点的距离。
  struct Start: Equatable {
    var index: Int
    /// 自按下起的毫秒数。
    var milliseconds: Double
    /// 离按下点的直线距离，键宽倍数。
    var distance: Double
  }

  /// 某条曲线上这一笔的起滑方式与位置：区分移动中起滑与九键抬手补判起滑。
  enum Decision: Equatable {
    case move(Start)
    case lift(Start)
    case neverStarted
    case undecidable(String)
  }

  /// 逐事件重放区分移动起滑、九键抬手补判、未起滑与不可判定。
  static func decision(of touch: Touch, curve: GlideTyping.StartThresholdCurve) -> Decision {
    if let moveStart = moveStart(of: touch, curve: curve) {
      return .move(moveStart)
    }
    guard GlideTyping.isNineKeyFrames(touch.frames) else {
      return .neverStarted
    }
    if !touch.outcome.hasEnd || touch.outcome == .cancelled {
      return .neverStarted
    }
    guard !touch.truncated else {
      return .undecidable("移动事件被截断")
    }
    guard let end = touch.end, let path = touch.path else {
      return .undecidable("缺少抬手终点或路径")
    }
    if touch.outcome == .tap && touch.events.count == 1 && path <= 1 {
      return .neverStarted
    }
    guard touch.events.count >= 2 else {
      return .undecidable("缺少中间移动采样")
    }
    guard let hostReady = touch.liftHostReady, let allowVertical = touch.liftAllowVertical else {
      return .undecidable("缺少抬手宿主状态")
    }
    guard hostReady else {
      return .neverStarted
    }
    var samples = touch.events.map {
      GlideTyping.Sample(x: $0.point.x, y: $0.point.y, milliseconds: $0.milliseconds)
    }
    if samples.last.map({ $0.x != end.point.x || $0.y != end.point.y || $0.milliseconds != end.milliseconds }) ?? true {
      samples.append(GlideTyping.Sample(x: end.point.x, y: end.point.y, milliseconds: end.milliseconds))
    }
    guard allowVertical,
          GlideTyping.startsNineKeyAtLift(
            downKey: touch.downKey,
            samples: samples,
            frames: touch.frames,
            pathLength: path,
            rapidTyping: touch.rapidTyping,
            startedInGap: touch.startedInGap,
            timeSinceLastTap: touch.sinceTap.map { $0 / 1000 },
            curve: curve
          ) else {
      return .neverStarted
    }
    let downRect = touch.frames[touch.downKey]
    let distance = hypot(end.point.x - touch.down.x, end.point.y - touch.down.y)
    return .lift(Start(
      index: touch.events.count,
      milliseconds: end.milliseconds,
      distance: downRect.width > 0 ? Double(distance / downRect.width) : 0
    ))
  }

  /// 逐事件重放到移动起滑为止；这一笔始终没在移动中起滑时为 nil。
  static func start(of touch: Touch, curve: GlideTyping.StartThresholdCurve) -> Start? {
    switch decision(of: touch, curve: curve) {
    case .move(let s), .lift(let s): return s
    case .neverStarted, .undecidable: return nil
    }
  }

  private static func moveStart(of touch: Touch, curve: GlideTyping.StartThresholdCurve) -> Start? {
    guard touch.frames.indices.contains(touch.downKey), !touch.frames[touch.downKey].isEmpty,
          let first = touch.events.first else { return nil }
    let downRect = touch.frames[touch.downKey]
    var moveOrigin: CGPoint?
    var moveOriginTime: TimeInterval = 0
    var lastEventLocation = first.point
    var lastEventTime = first.milliseconds / 1000
    var lastEventMs = first.milliseconds
    var gboardSlideUpGuardCleared = false
    let isNineKey = GlideTyping.isNineKeyFrames(touch.frames)
    let commonWidth = GlideTyping.mostCommonKeyWidth(in: touch.frames)
    let gboardKeyWidth = commonWidth > 0 ? commonWidth : downRect.width
    for (index, event) in touch.events.enumerated() where index > 0 {
      let time = event.milliseconds / 1000
      let current = event.point
      // 时长闸策略：相邻两次移动事件间一旦开始移动，就把移动前的参照点锁存为原点；没动则把参照点前移。
      if curve == .gatedDecay, !isNineKey, moveOrigin == nil {
        if GlideTyping.beginsMoving(from: lastEventLocation, to: current, deltaTime: time - lastEventTime,
                                    keySpan: downRect.width) {
          moveOrigin = lastEventLocation
          moveOriginTime = lastEventTime
        } else {
          lastEventLocation = current
          lastEventTime = time
        }
      } else if curve == .gboardSpec, !isNineKey {
        // SPEC 第 4.4 节：首次检出快速移动时锁存当前点 `p_last` 与时刻，此后不再覆盖。
        if moveOrigin == nil {
          if GlideTyping.gboardDetectsFastMovement(
            from: lastEventLocation,
            prevMs: lastEventMs,
            to: current,
            currentMs: event.milliseconds,
            keyWidth: gboardKeyWidth
          ) {
            moveOrigin = current
            moveOriginTime = time
          } else {
            lastEventLocation = current
            lastEventTime = time
            lastEventMs = event.milliseconds
          }
        }
        if let origin = moveOrigin, !event.allowVertical,
           (current.y < touch.down.y && current.y > origin.y) || (current.y > touch.down.y && current.y < origin.y) {
          gboardSlideUpGuardCleared = true
        }
      }
      let elapsed = time
      let velocity: CGFloat = elapsed >= 0.014
        ? hypot(current.x - touch.down.x, current.y - touch.down.y) / CGFloat(elapsed)
        : 0
      if GlideTyping.startsGlide(downKey: touch.downKey, down: touch.down, current: current, frames: touch.frames,
                                 allowsVerticalGlide: event.allowVertical,
                                 rapidTyping: touch.rapidTyping,
                                 startedInGap: touch.startedInGap,
                                 velocity: velocity,
                                 semicolon: touch.semicolon,
                                 timeSinceLastTap: touch.sinceTap.map { $0 / 1000 },
                                 elapsedSinceDown: elapsed,
                                 thresholdCurve: curve,
                                 moveOrigin: moveOrigin,
                                 elapsedSinceMove: moveOrigin == nil ? nil : time - moveOriginTime,
                                 slideUpGuardCleared: gboardSlideUpGuardCleared) {
        let distance = hypot(current.x - touch.down.x, current.y - touch.down.y)
        let normWidth = curve == .gboardSpec && !isNineKey ? gboardKeyWidth : downRect.width
        return Start(index: index, milliseconds: event.milliseconds,
                     distance: normWidth > 0 ? Double(distance / normWidth) : 0)
      }
    }
    return nil
  }

  /// 录制时实际起滑的那次事件（以及移动/抬手补判方式），在当时的曲线上重放能不能复现。
  static func isFaithful(_ touch: Touch) -> Bool {
    switch decision(of: touch, curve: touch.curve) {
    case .move(let start):
      let expectedKind = touch.beganKind ?? .move
      return expectedKind == .move && touch.began == start.index
    case .lift:
      return touch.beganKind == .lift && touch.began == nil
    case .neverStarted:
      return touch.began == nil && touch.beganKind == nil
    case .undecidable:
      return false
    }
  }

  /// 按某条曲线重放后这一笔的结局。
  enum Fate: String {
    /// 抬手之前一直没起滑。
    case neverStarted = "never"
    /// 起滑，抬手时没有被兜底丢弃。
    case glide
    /// 起滑了，但抬手时被超短误滑的兜底丢弃。
    case shortSlip = "short_slip"
    /// 起滑了，记录里没有终点，兜底判不了。
    case startedWithoutEnd = "no_end"
    /// 缺中间采样、截断或缺少宿主状态，无法判定。
    case undecidable = "undecidable"
  }

  static func fate(of touch: Touch, curve: GlideTyping.StartThresholdCurve) -> Fate {
    switch decision(of: touch, curve: curve) {
    case .undecidable:
      return .undecidable
    case .neverStarted:
      return .neverStarted
    case .move(let start):
      guard touch.outcome.hasEnd, let end = touch.end else { return .startedWithoutEnd }
      var samples = touch.events.prefix(start.index + 1).map {
        GlideTyping.Sample(x: $0.point.x, y: $0.point.y, milliseconds: $0.milliseconds)
      }
      samples.append(GlideTyping.Sample(x: end.point.x, y: end.point.y, milliseconds: end.milliseconds))
      let accidental = GlideTyping.isAccidentalShortSlip(samples: samples, frames: touch.frames, pathLength: touch.path ?? 0)
      return accidental ? .shortSlip : .glide
    case .lift:
      guard touch.outcome.hasEnd, let end = touch.end else { return .startedWithoutEnd }
      var samples = touch.events.map {
        GlideTyping.Sample(x: $0.point.x, y: $0.point.y, milliseconds: $0.milliseconds)
      }
      if samples.last.map({ $0.x != end.point.x || $0.y != end.point.y || $0.milliseconds != end.milliseconds }) ?? true {
        samples.append(GlideTyping.Sample(x: end.point.x, y: end.point.y, milliseconds: end.milliseconds))
      }
      let accidental = GlideTyping.isAccidentalShortSlip(samples: samples, frames: touch.frames, pathLength: touch.path ?? 0)
      return accidental ? .shortSlip : .glide
    }
  }

  /// 记录里这一笔像什么。按录制时的实际结局和轨迹分，每条曲线共用同一份标签。
  enum Intent: String {
    /// 起滑并走到了抬手，当作是想滑行。
    case glide
    /// 起滑后被兜底丢弃：多半是想点按，也可能是太短的滑行，单列。
    case droppedSlip = "short_slip"
    /// 没起滑，轨迹也没离开按下的键，当作是想点按。
    case tap
    /// 没起滑，但轨迹进过别的字母键：想滑却没滑起来，或者点按时蹭过了邻键，两者分不开，单列。
    case crossedTap = "crossed_tap"
    /// 其余：角标或长按打断、双指、系统取消、没等到抬手。
    case other
  }

  static func intent(of touch: Touch) -> Intent {
    switch touch.outcome {
    case .glide: return .glide
    case .shortSlip: return .droppedSlip
    case .tap:
      func enteredOtherKey(_ event: Event) -> Bool {
        guard let key = GlideTyping.keyIndex(at: event.point, in: touch.frames) else { return false }
        return key != touch.downKey
      }
      let crossed = touch.events.dropFirst().contains(where: enteredOtherKey) || (touch.end.map(enteredOtherKey) ?? false)
      return crossed ? .crossedTap : .tap
    case .earlyRollover, .cancelled, .aborted, .multiTouch, .reset: return .other
    }
  }
}
