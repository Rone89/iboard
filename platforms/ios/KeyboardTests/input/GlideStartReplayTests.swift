import CoreGraphics
import Foundation
import XCTest

/// 起滑触摸离线回放的测试：同一笔记录换一条曲线重放，结果要和把每次事件直接交给起滑判定一致。
final class GlideStartReplayTests: XCTestCase {
  private typealias Event = GlideStartReplay.Event
  private typealias Outcome = GlideStartReplay.Outcome

  /// 手机 26 键的排法：30×40 的键、6pt 键距，第二行缩进半个键距，第三行缩进一个半。
  private let frames: [CGRect] = {
    let rows: [(String, CGFloat)] = [("qwertyuiop", 0), ("asdfghjkl", 0.5), ("zxcvbnm", 1.5)]
    var frames = [CGRect](repeating: .null, count: 26)
    for (row, (letters, indent)) in rows.enumerated() {
      for (column, letter) in letters.unicodeScalars.enumerated() {
        frames[Int(letter.value - UnicodeScalar("a").value)] = CGRect(x: (CGFloat(column) + indent) * 36, y: CGFloat(row) * 48, width: 30, height: 40)
      }
    }
    return frames
  }()

  private func index(_ letter: Character) -> Int { GlideTyping.letters.firstIndex(of: letter)! }

  private func center(_ letter: Character) -> CGPoint {
    let frame = frames[index(letter)]
    return CGPoint(x: frame.midX, y: frame.midY)
  }

  /// 从 `from` 匀速到 `to`、历时 `duration` 的一笔，第一个事件是按下。
  private func stroke(from: CGPoint, to: CGPoint, duration: TimeInterval, rate: Double) -> [Event] {
    let count = max(2, Int(duration * rate))
    return (0...count).map { index in
      let progress = CGFloat(index) / CGFloat(count)
      return Event(point: CGPoint(x: from.x + (to.x - from.x) * progress, y: from.y + (to.y - from.y) * progress),
                   milliseconds: Double(index) / rate * 1000, allowVertical: true)
    }
  }

  /// 按录制时的曲线补上起滑下标，得到一笔完整的记录。
  private func recorded(_ events: [Event], downKey: Int, curve: GlideTyping.StartThresholdCurve, sinceTap: TimeInterval?,
                        outcome: Outcome = .glide, end: Event? = nil, path: CGFloat? = nil) -> GlideStartReplay.Touch {
    var touch = GlideStartReplay.Touch(curve: curve, downKey: downKey, down: events[0].point, sinceTap: sinceTap.map { $0 * 1000 },
                                       rapidTyping: false, startedInGap: false, frames: frames, semicolon: nil,
                                       events: events, began: nil, outcome: outcome, end: end, path: path, truncated: false)
    touch.began = GlideStartReplay.start(of: touch, curve: curve)?.index
    return touch
  }

  /// 独立的参照：从 `first` 次事件起，把每次事件连同指定的移动原点直接交给起滑判定，记下第一次起滑。
  private func directDecision(_ touch: GlideStartReplay.Touch, curve: GlideTyping.StartThresholdCurve,
                              from first: Int, origin: Event?) -> GlideStartReplay.Start? {
    let downRect = touch.frames[touch.downKey]
    for (index, event) in touch.events.enumerated() where index >= first {
      let time = event.milliseconds / 1000
      let offset = hypot(event.point.x - touch.down.x, event.point.y - touch.down.y)
      let began = GlideTyping.startsGlide(
        downKey: touch.downKey, down: touch.down, current: event.point, frames: touch.frames,
        allowsVerticalGlide: event.allowVertical, rapidTyping: touch.rapidTyping, startedInGap: touch.startedInGap,
        velocity: time >= 0.014 ? offset / CGFloat(time) : 0, semicolon: touch.semicolon,
        timeSinceLastTap: touch.sinceTap.map { $0 / 1000 }, elapsedSinceDown: time, thresholdCurve: curve,
        moveOrigin: origin?.point, elapsedSinceMove: origin.map { time - $0.milliseconds / 1000 })
      if began {
        return GlideStartReplay.Start(index: index, milliseconds: event.milliseconds, distance: Double(offset / downRect.width))
      }
    }
    return nil
  }

  func testReplayMatchesFeedingEachEventToTheDecisionDirectly() {
    let downKey = index("g")
    let events = stroke(from: center("g"), to: center("k"), duration: 0.12, rate: 120)
    for curve in GlideTyping.StartThresholdCurve.allCases {
      for sinceTap in [TimeInterval(0.02), 5] {
        let touch = recorded(events, downKey: downKey, curve: curve, sinceTap: sinceTap)
        // `smoothDecay`/`discrete`/`gatedDecay` 在第一帧即起动时以按下帧为原点；
        // `gboardSpec` 按 SPEC 第 4.4 节在首次检出快速移动时锁存当前点 `p_last`，自下一帧起判定。
        let (first, origin): (Int, Event?) = {
          guard curve == .gboardSpec else { return (1, events[0]) }
          let commonWidth = GlideTyping.mostCommonKeyWidth(in: touch.frames)
          let keyWidth = commonWidth > 0 ? commonWidth : touch.frames[touch.downKey].width
          for index in 1..<events.count {
            if GlideTyping.gboardDetectsFastMovement(
              from: events[index - 1].point,
              prevMs: events[index - 1].milliseconds,
              to: events[index].point,
              currentMs: events[index].milliseconds,
              keyWidth: keyWidth
            ) {
              return (index + 1, events[index])
            }
          }
          return (events.count, nil)
        }()
        let expected = directDecision(touch, curve: curve, from: first, origin: origin)
        XCTAssertEqual(GlideStartReplay.start(of: touch, curve: curve), expected, "\(curve.rawValue)，距上次点按 \(sinceTap)s")
        XCTAssertEqual(touch.began, expected?.index)
        XCTAssertTrue(GlideStartReplay.isFaithful(touch))
        // 换一条曲线重放时，同样和直接判定一致。
        let other: GlideTyping.StartThresholdCurve = curve == .discrete ? .gatedDecay : .discrete
        XCTAssertEqual(GlideStartReplay.start(of: touch, curve: other), directDecision(touch, curve: other, from: 1, origin: events[0]))
      }
    }
  }

  func testGatedReplayLatchesTheMovementOriginOnceTheFingerActuallyMoves() {
    let downKey = index("g")
    let down = center("g")
    // 先在按下点附近慢慢漂 30 帧（每帧 0.6pt，36pt/s，不到「开始移动」的门槛），再每帧向右 3pt。
    var events: [Event] = [.init(point: down, milliseconds: 0, allowVertical: true)]
    for frame in 1...30 {
      events.append(.init(point: CGPoint(x: down.x + CGFloat(frame) * 0.6, y: down.y), milliseconds: Double(frame) / 60 * 1000, allowVertical: true))
    }
    for frame in 1...10 {
      events.append(.init(point: CGPoint(x: down.x + 18 + CGFloat(frame) * 3, y: down.y), milliseconds: Double(30 + frame) / 60 * 1000, allowVertical: true))
    }
    let touch = recorded(events, downKey: downKey, curve: .gatedDecay, sinceTap: 5)
    let origin = events[30]
    // 漂移的 30 帧不算移动，原点锁存为跨过门槛前的第 30 次事件（保留第 30→31 帧这 3pt 首步）；之后第 35 次事件离原点满 15pt 且进入 h 键内部即起滑。
    let expected = directDecision(touch, curve: .gatedDecay, from: 31, origin: origin)
    XCTAssertEqual(GlideStartReplay.start(of: touch, curve: .gatedDecay), expected)
    XCTAssertEqual(expected?.index, 35)
    // 把第 0 次事件错当原点，第 33 次事件就起滑了；回放仍完整排除了前 30 帧慢漂。
    XCTAssertEqual(directDecision(touch, curve: .gatedDecay, from: 31, origin: events[0])?.index, 33)
    XCTAssertTrue(GlideStartReplay.isFaithful(touch))
  }

  func testGatedReplayPreservesFirstMovingStepAndReadsPostStartEventsForLaterCurves() {
    let downKey = index("m")
    let downRect = frames[downKey]
    // 复现真机 120Hz 首帧大步移动（L52）：按下在 m 键左半侧，第 1 帧在 25ms 已向左走出 0.37w，第 2 帧在 41.7ms 已进 n 键核心（0.73w）。
    let down = CGPoint(x: downRect.minX + 6, y: downRect.midY)
    let fastIdleEvents: [Event] = [
      .init(point: down, milliseconds: 0, allowVertical: true),
      .init(point: CGPoint(x: down.x - downRect.width * 0.37, y: down.y), milliseconds: 25, allowVertical: true),
      .init(point: CGPoint(x: down.x - downRect.width * 0.73, y: down.y), milliseconds: 41.67, allowVertical: true),
    ]
    let fastIdle = recorded(fastIdleEvents, downKey: downKey, curve: .smoothDecay, sinceTap: nil,
                            end: .init(point: center("b"), milliseconds: 400, allowVertical: true), path: 200)
    // 不紧跟点按的干脆快滑：保留首帧 25ms 与 0.37w 位移后，gatedDecay 在第 2 帧与 smoothDecay 同步起滑。
    XCTAssertEqual(GlideStartReplay.start(of: fastIdle, curve: .smoothDecay)?.index, 2)
    XCTAssertEqual(GlideStartReplay.start(of: fastIdle, curve: .gatedDecay)?.index, 2)
    XCTAssertEqual(GlideStartReplay.fate(of: fastIdle, curve: .gatedDecay), .glide)

    // 紧跟点按后滑行：录制曲线（smoothDecay）早起滑后仍继续录满移动帧，回放时保真自检仍通过且 gatedDecay 能在后续帧起滑。
    let longEvents = stroke(from: center("g"), to: center("l"), duration: 0.30, rate: 120)
    let afterTap = recorded(longEvents, downKey: index("g"), curve: .smoothDecay, sinceTap: 0.02,
                            end: longEvents.last, path: hypot(center("l").x - center("g").x, 0))
    let smoothStart = GlideStartReplay.start(of: afterTap, curve: .smoothDecay)
    let gatedStart = GlideStartReplay.start(of: afterTap, curve: .gatedDecay)
    XCTAssertTrue(GlideStartReplay.isFaithful(afterTap))
    XCTAssertNotNil(smoothStart)
    XCTAssertNotNil(gatedStart)
    if let smoothStart, let gatedStart {
      XCTAssertGreaterThan(gatedStart.index, smoothStart.index)
      XCTAssertGreaterThan(gatedStart.milliseconds, smoothStart.milliseconds)
    }
    XCTAssertEqual(GlideStartReplay.fate(of: afterTap, curve: .gatedDecay), .glide)
  }

  func testGatedDecayMissesQuickShortSyllablesRightAfterATapButNotWhenTypingIsIdle() {
    for word in ["de", "ta", "le", "ni", "ge"] {
      let from = center(word.first!), to = center(word.last!)
      let events = stroke(from: from, to: to, duration: 0.1, rate: 120)
      let end = Event(point: to, milliseconds: 108.33, allowVertical: true)
      let path = hypot(to.x - from.x, to.y - from.y)

      let afterTap = recorded(events, downKey: index(word.first!), curve: .smoothDecay, sinceTap: 0.02, end: end, path: path)
      XCTAssertNotNil(GlideStartReplay.start(of: afterTap, curve: .smoothDecay), word)
      // 时长闸要等自首次移动起约 150ms，这时手指已经抬了。
      XCTAssertNil(GlideStartReplay.start(of: afterTap, curve: .gatedDecay), word)
      XCTAssertEqual(GlideStartReplay.fate(of: afterTap, curve: .gatedDecay), .neverStarted, word)

      let idle = recorded(events, downKey: index(word.first!), curve: .smoothDecay, sinceTap: 5, end: end, path: path)
      XCTAssertNotNil(GlideStartReplay.start(of: idle, curve: .gatedDecay), word)
      XCTAssertEqual(GlideStartReplay.fate(of: idle, curve: .gatedDecay), .glide, word)
    }
  }

  func testFateTellsWhetherTheOtherCurveWouldStartATapAndDropIt() {
    let g = frames[index("g")]
    // 按在 g 键右缘内侧，58ms 内以 288pt/s 向右挪 16.8pt（0.56 倍键宽）停在 h 键内部：
    // 够不上现行曲线的 0.72 倍键宽，也没到它 360pt/s 的快滑门槛，所以没起滑。
    let down = CGPoint(x: g.maxX - 4, y: g.midY)
    let events = (0...7).map { frame in
      Event(point: CGPoint(x: down.x + CGFloat(frame) * 2.4, y: down.y), milliseconds: Double(frame) * 1000 / 120, allowVertical: true)
    }
    let end = Event(point: events.last!.point, milliseconds: 62.5, allowVertical: true)
    let tap = recorded(events, downKey: index("g"), curve: .smoothDecay, sinceTap: 5, outcome: .tap, end: end, path: 16.8)
    XCTAssertNil(tap.began)
    XCTAssertEqual(GlideStartReplay.fate(of: tap, curve: .smoothDecay), .neverStarted)
    // 时长闸曲线的稳态距离只要 0.45 倍键宽：这一下会起滑，但 62.5ms、0.56 倍键宽又被超短误滑的兜底丢弃，这个点按就丢了。
    XCTAssertEqual(GlideStartReplay.start(of: tap, curve: .gatedDecay)?.index, 7)
    XCTAssertEqual(GlideStartReplay.fate(of: tap, curve: .gatedDecay), .shortSlip)
    XCTAssertEqual(GlideStartReplay.intent(of: tap), .crossedTap)

    // 同一笔按到 90ms 才抬手，兜底不再拦，它会变成一次滑行。
    let slowEnd = Event(point: end.point, milliseconds: 90, allowVertical: true)
    var slow = tap
    slow.end = slowEnd
    XCTAssertEqual(GlideStartReplay.fate(of: slow, curve: .gatedDecay), .glide)

    // 没等到抬手的记录判不了兜底。
    var aborted = tap
    aborted.outcome = .aborted
    aborted.end = nil
    XCTAssertEqual(GlideStartReplay.fate(of: aborted, curve: .gatedDecay), .startedWithoutEnd)
    XCTAssertEqual(GlideStartReplay.intent(of: aborted), .other)
  }

  func testIntentSortsTouchesByWhatTheyLookLike() {
    let g = center("g")
    let stay = [Event(point: g, milliseconds: 0, allowVertical: true),
                Event(point: CGPoint(x: g.x + 3, y: g.y), milliseconds: 16.67, allowVertical: true)]
    XCTAssertEqual(GlideStartReplay.intent(of: recorded(stay, downKey: index("g"), curve: .smoothDecay, sinceTap: 5, outcome: .tap)), .tap)
    XCTAssertEqual(GlideStartReplay.intent(of: recorded(stay, downKey: index("g"), curve: .smoothDecay, sinceTap: 5, outcome: .glide)), .glide)
    XCTAssertEqual(GlideStartReplay.intent(of: recorded(stay, downKey: index("g"), curve: .smoothDecay, sinceTap: 5, outcome: .shortSlip)), .droppedSlip)
    for outcome in [Outcome.earlyRollover, .cancelled, .multiTouch, .reset] {
      XCTAssertEqual(GlideStartReplay.intent(of: recorded(stay, downKey: index("g"), curve: .smoothDecay, sinceTap: 5, outcome: outcome)), .other)
    }
  }

  func testRecorderLinesDecodeBackIntoTheSameTouch() throws {
    var record = GlideStartTouchRecorder.Touch(curve: "gatedDecay", grid: 26, downKey: index("g"), down: g, sinceTap: 20,
                                               rapidTyping: true, startedInGap: false, frames: frames, semicolon: nil)
    record.addEvent(x: g.x + 6, y: g.y, milliseconds: 8.3333, allowVertical: false)
    record.markBegan()
    record.outcome = "glide"
    record.end = [g.x + 36, g.y, 120]
    record.path = 63.5
    let object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONSerialization.data(withJSONObject: record.object)) as? [String: Any])
    let touch = try GlideStartReplay.decode(object)
    XCTAssertEqual(touch.curve, .gatedDecay)
    XCTAssertEqual(touch.downKey, index("g"))
    XCTAssertEqual(touch.down, g)
    XCTAssertEqual(touch.sinceTap, 20)
    XCTAssertTrue(touch.rapidTyping)
    XCTAssertFalse(touch.startedInGap)
    XCTAssertEqual(touch.frames, frames)
    XCTAssertEqual(touch.events.count, 2)
    XCTAssertEqual(touch.events[1].milliseconds, 8.33, accuracy: 0.0001)
    XCTAssertFalse(touch.events[1].allowVertical)
    XCTAssertEqual(touch.began, 1)
    XCTAssertEqual(touch.beganKind, .move)
    XCTAssertEqual(touch.outcome, .glide)
    XCTAssertEqual(touch.end?.milliseconds, 120)
    XCTAssertEqual(touch.path, 63.5)
    XCTAssertFalse(touch.truncated)
    XCTAssertTrue(touch.followsTap)
  }

  func testDecodeRefusesRecordsItCannotReplay() throws {
    var record = GlideStartTouchRecorder.Touch(curve: "smoothDecay", grid: 26, downKey: index("g"), down: g, sinceTap: nil,
                                               rapidTyping: false, startedInGap: false, frames: frames, semicolon: nil)
    record.outcome = "tap"
    let data = try JSONSerialization.data(withJSONObject: record.object)
    let valid = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    XCTAssertNoThrow(try GlideStartReplay.decode(valid))

    var begunTooEarly = valid
    begunTooEarly["began"] = 0
    XCTAssertThrowsError(try GlideStartReplay.decode(begunTooEarly))
    var begunTooLate = valid
    begunTooLate["began"] = 9
    XCTAssertThrowsError(try GlideStartReplay.decode(begunTooLate))
    var unknownCurve = valid
    unknownCurve["curve"] = "gboard"
    XCTAssertThrowsError(try GlideStartReplay.decode(unknownCurve))
    var truncatedEnd = valid
    truncatedEnd["end"] = [1, 2]
    XCTAssertThrowsError(try GlideStartReplay.decode(truncatedEnd))
    var booleanWhereANumberBelongs = valid
    booleanWhereANumberBelongs["path"] = true
    XCTAssertThrowsError(try GlideStartReplay.decode(booleanWhereANumberBelongs))
  }

  func testNineKeyLiftDecisionDistinguishesLiftFromMoveAndMarksIncompleteAsUndecidable() throws {
    let rects = Dictionary(uniqueKeysWithValues: (2...9).map { digit in
      let x = CGFloat((digit - 1) % 3) * 86
      let y = CGFloat((digit - 1) / 3) * 56
      return (digit, CGRect(x: x, y: y, width: 80, height: 49))
    })
    let nkFrames = GlideTyping.nineKeyFrames(from: rects)
    let key7 = GlideTyping.nineKeyRepresentativeIndex(forDigit: 7)!
    let key4 = GlideTyping.nineKeyRepresentativeIndex(forDigit: 4)!
    let p7 = CGPoint(x: nkFrames[key7].midX, y: nkFrames[key7].midY)
    let p4 = CGPoint(x: nkFrames[key4].midX, y: nkFrames[key4].midY)
    // 中间点留在 7 键内（不触发移动起滑，距终点 32pt <= 0.65*56），抬手直接落在 4 键中心：走九键抬手补判。
    let midInside7 = CGPoint(x: p7.x, y: p7.y - 24)
    let events = [
      Event(point: p7, milliseconds: 0, allowVertical: true),
      Event(point: midInside7, milliseconds: 20, allowVertical: true),
    ]
    let end = Event(point: p4, milliseconds: 40, allowVertical: true)
    let touch = GlideStartReplay.Touch(
      curve: .smoothDecay,
      downKey: key7,
      down: p7,
      sinceTap: nil,
      rapidTyping: false,
      startedInGap: false,
      frames: nkFrames,
      semicolon: nil,
      events: events,
      began: nil,
      beganKind: .lift,
      liftAllowVertical: true,
      liftHostReady: true,
      outcome: .glide,
      end: end,
      path: hypot(p4.x - p7.x, p4.y - p7.y),
      truncated: false
    )
    if case .lift(let start) = GlideStartReplay.decision(of: touch, curve: .smoothDecay) {
      XCTAssertEqual(start.milliseconds, 40, accuracy: 0.01)
    } else {
      XCTFail("应判定为九键抬手补判起滑")
    }
    XCTAssertTrue(GlideStartReplay.isFaithful(touch))
    XCTAssertEqual(GlideStartReplay.fate(of: touch, curve: .smoothDecay), .glide)

    // 缺少宿主状态时标为不可判定。
    var missingHost = touch
    missingHost.liftHostReady = nil
    if case .undecidable = GlideStartReplay.decision(of: missingHost, curve: .smoothDecay) {} else {
      XCTFail("缺宿主状态时应不可判定")
    }
    XCTAssertEqual(GlideStartReplay.fate(of: missingHost, curve: .smoothDecay), .undecidable)

    // 缺少中间移动采样时标为不可判定。
    var noIntermediate = touch
    noIntermediate.events = [events[0]]
    if case .undecidable = GlideStartReplay.decision(of: noIntermediate, curve: .smoothDecay) {} else {
      XCTFail("缺中间采样时应不可判定")
    }

    // 移动事件被截断时标为不可判定。
    var truncated = touch
    truncated.truncated = true
    if case .undecidable = GlideStartReplay.decision(of: truncated, curve: .smoothDecay) {} else {
      XCTFail("被截断记录应不可判定")
    }

    // 宿主不允许纵滑或未就绪时不起滑。
    var disallowed = touch
    disallowed.liftAllowVertical = false
    XCTAssertEqual(GlideStartReplay.decision(of: disallowed, curve: .smoothDecay), .neverStarted)
  }

  func testNineKeyZeroMoveTapAndMultiTouchAreNeverStartedNotUndecidable() throws {
    let rects = Dictionary(uniqueKeysWithValues: (2...9).map { digit in
      let x = CGFloat((digit - 1) % 3) * 86
      let y = CGFloat((digit - 1) / 3) * 56
      return (digit, CGRect(x: x, y: y, width: 80, height: 49))
    })
    let nkFrames = GlideTyping.nineKeyFrames(from: rects)
    let key7 = GlideTyping.nineKeyRepresentativeIndex(forDigit: 7)!
    let p7 = CGPoint(x: nkFrames[key7].midX, y: nkFrames[key7].midY)

    let zeroMoveTap = GlideStartReplay.Touch(
      curve: .smoothDecay,
      downKey: key7,
      down: p7,
      sinceTap: 120,
      rapidTyping: false,
      startedInGap: false,
      frames: nkFrames,
      semicolon: nil,
      events: [Event(point: p7, milliseconds: 0, allowVertical: true)],
      began: nil,
      beganKind: nil,
      liftAllowVertical: nil,
      liftHostReady: true,
      outcome: .tap,
      end: Event(point: p7, milliseconds: 35, allowVertical: true),
      path: 0,
      truncated: false
    )
    XCTAssertEqual(GlideStartReplay.decision(of: zeroMoveTap, curve: .smoothDecay), .neverStarted)
    XCTAssertTrue(GlideStartReplay.isFaithful(zeroMoveTap))

    let multiTouch = GlideStartReplay.Touch(
      curve: .smoothDecay,
      downKey: key7,
      down: p7,
      sinceTap: 120,
      rapidTyping: false,
      startedInGap: false,
      frames: nkFrames,
      semicolon: nil,
      events: [Event(point: p7, milliseconds: 0, allowVertical: true)],
      began: nil,
      beganKind: nil,
      liftAllowVertical: nil,
      liftHostReady: nil,
      outcome: .multiTouch,
      end: nil,
      path: nil,
      truncated: false
    )
    XCTAssertEqual(GlideStartReplay.decision(of: multiTouch, curve: .smoothDecay), .neverStarted)
    XCTAssertTrue(GlideStartReplay.isFaithful(multiTouch))
  }

  private var g: CGPoint { center("g") }
}
