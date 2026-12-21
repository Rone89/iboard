import CoreGraphics
import Foundation
import XCTest

/// Gboard 研究规格曲线（`.gboardSpec`，SPEC 第 4 节）的边界与回归测试。
final class GlideStartSpecTests: XCTestCase {
  private typealias Event = GlideStartReplay.Event

  /// 手机 26 键布局（键宽 30、键高 40、键距 6）。
  private let phoneFrames: [CGRect] = {
    let rows: [(String, CGFloat)] = [("qwertyuiop", 0), ("asdfghjkl", 0.5), ("zxcvbnm", 1.5)]
    var frames = [CGRect](repeating: .null, count: 26)
    for (row, (letters, indent)) in rows.enumerated() {
      for (col, ch) in letters.unicodeScalars.enumerated() {
        frames[Int(ch.value - UnicodeScalar("a").value)] = CGRect(
          x: (CGFloat(col) + indent) * 36, y: CGFloat(row) * 48, width: 30, height: 40)
      }
    }
    return frames
  }()

  /// 含加宽键 `l`（43.2）的非等宽布局，最常见键宽 `W` 应为 32.0 而非 43.2。
  private var nonUniformFrames: [CGRect] {
    var frames = phoneFrames.enumerated().map { idx, _ in
      CGRect(x: CGFloat(idx % 10) * 32, y: CGFloat(idx / 10) * 52, width: 32, height: 52)
    }
    let lIndex = GlideTyping.letters.firstIndex(of: "l")!
    frames[lIndex] = CGRect(x: frames[lIndex].minX, y: frames[lIndex].minY, width: 43.2, height: 52)
    return frames
  }

  private func keyIndex(_ letter: Character) -> Int {
    GlideTyping.letters.firstIndex(of: letter)!
  }

  private func center(_ letter: Character, in frames: [CGRect]? = nil) -> CGPoint {
    let rect = (frames ?? phoneFrames)[keyIndex(letter)]
    return CGPoint(x: rect.midX, y: rect.midY)
  }

  func testMostCommonKeyWidthIgnoresWiderKeys() {
    XCTAssertEqual(GlideTyping.mostCommonKeyWidth(in: phoneFrames), 30.0, accuracy: 0.0001)
    XCTAssertEqual(GlideTyping.mostCommonKeyWidth(in: nonUniformFrames), 32.0, accuracy: 0.0001)
  }

  func testAfterTapWindowBoundaryAt249And250And251Ms() {
    XCTAssertTrue(GlideTyping.gboardIsAfterTapping(timeSinceLastTap: 0.249, rapidTyping: false))
    XCTAssertFalse(GlideTyping.gboardIsAfterTapping(timeSinceLastTap: 0.250, rapidTyping: false))
    XCTAssertFalse(GlideTyping.gboardIsAfterTapping(timeSinceLastTap: 0.251, rapidTyping: false))
    // 浮点减法噪声（例如 0.48 - 0.23）仍按 250ms 处理。
    XCTAssertFalse(GlideTyping.gboardIsAfterTapping(timeSinceLastTap: 0.35 - 0.10, rapidTyping: false))
    XCTAssertFalse(GlideTyping.gboardIsAfterTapping(timeSinceLastTap: nil, rapidTyping: false))
    XCTAssertTrue(GlideTyping.gboardIsAfterTapping(timeSinceLastTap: nil, rapidTyping: true))

    let s249 = GlideTyping.startThresholdSpec(isNineKey: false, curve: .gboardSpec, timeSinceLastTap: 0.249, elapsedSinceMove: 0)
    let s250 = GlideTyping.startThresholdSpec(isNineKey: false, curve: .gboardSpec, timeSinceLastTap: 0.250, elapsedSinceMove: 0)
    let s251 = GlideTyping.startThresholdSpec(isNineKey: false, curve: .gboardSpec, timeSinceLastTap: 0.251, elapsedSinceMove: 0)
    XCTAssertEqual(s249.distanceRatio, 5.0, accuracy: 0.0001)
    XCTAssertEqual(s249.minimumElapsed, 0.250, accuracy: 0.00001)
    XCTAssertEqual(s250.distanceRatio, 0.35, accuracy: 0.0001)
    XCTAssertEqual(s250.minimumElapsed, 0.020, accuracy: 0.00001)
    XCTAssertEqual(s251, s250)
  }

  func testDecayWindowBoundaryAt0And349And350Ms() {
    XCTAssertEqual(GlideTyping.gboardDynamicDistanceRatio(elapsedMs: 0, afterTap: true), 5.0, accuracy: 0.0001)
    XCTAssertEqual(GlideTyping.gboardDynamicTimeThresholdMs(elapsedMs: 0, afterTap: true), 250)

    let r349 = GlideTyping.gboardDynamicDistanceRatio(elapsedMs: 349, afterTap: true)
    let expected349: CGFloat = 5.0 + (349.0 / -350.0) * (5.0 - 0.35)
    XCTAssertEqual(r349, expected349, accuracy: 0.0001)
    XCTAssertGreaterThan(r349, 0.35)
    XCTAssertEqual(GlideTyping.gboardDynamicTimeThresholdMs(elapsedMs: 349, afterTap: true), 20)

    // 超过 349ms（>= 350ms）立即落到稳态值 0.35 / 20ms。
    XCTAssertEqual(GlideTyping.gboardDynamicDistanceRatio(elapsedMs: 350, afterTap: true), 0.35, accuracy: 0.0001)
    XCTAssertEqual(GlideTyping.gboardDynamicTimeThresholdMs(elapsedMs: 350, afterTap: true), 20)

    // 浮点减法误差：480ms - 130ms 在秒制下为 0.34999999999999998，仍应归为 350ms。
    let floatSpec = GlideTyping.startThresholdSpec(
      isNineKey: false, curve: .gboardSpec, timeSinceLastTap: 0.02, elapsedSinceMove: 0.48 - 0.13)
    XCTAssertEqual(floatSpec.distanceRatio, 0.35, accuracy: 0.0001)
    XCTAssertEqual(floatSpec.minimumElapsed, 0.020, accuracy: 0.00001)

    // 中间点截断验证：elapsedMs = 100 → trunc((-100/350)*230 + 250) = trunc(184.2857) = 184。
    XCTAssertEqual(GlideTyping.gboardDynamicTimeThresholdMs(elapsedMs: 100, afterTap: true), 184)
  }

  func testFastMoveDetectionUsesStrictSpeedAndIntegerMillisecondDt() {
    let p0 = CGPoint(x: 100, y: 100)
    // W = 32, dt = 250ms → 阈值 = 1.5 * 32 / 1000 * 250 = 12.0px（二进制精确值，避开 100.48-100.0 的末位舍入）。
    XCTAssertFalse(GlideTyping.gboardDetectsFastMovement(from: p0, prevMs: 0, to: CGPoint(x: 112.0, y: 100), currentMs: 250, keyWidth: 32))
    XCTAssertTrue(GlideTyping.gboardDetectsFastMovement(from: p0, prevMs: 0, to: CGPoint(x: 112.01, y: 100), currentMs: 250, keyWidth: 32))
    // 同一整数毫秒（dt == 0）不得触发。
    XCTAssertFalse(GlideTyping.gboardDetectsFastMovement(from: p0, prevMs: 10.1, to: CGPoint(x: 150, y: 100), currentMs: 10.9, keyWidth: 32))
  }

  func testStrictEqualityAtTimeAndDistanceThresholdsDoesNotStart() {
    let g = keyIndex("g")
    let h = keyIndex("h")
    let down = center("g")
    let origin = CGPoint(x: phoneFrames[h].minX, y: down.y) // x = 180
    // 空闲态：W = 30，distTh = 0.35 * 30 = 10.5pt，timeTh = 20ms（严格大于）。
    let atExactDist = CGPoint(x: origin.x + 10.5, y: down.y)
    let pastDist = CGPoint(x: origin.x + 10.51, y: down.y)
    XCTAssertTrue(phoneFrames[h].contains(atExactDist))
    // 时间刚好等于 20ms 不起滑，21ms 才起滑。
    XCTAssertFalse(GlideTyping.startsGlide(
      downKey: g, down: down, current: pastDist, frames: phoneFrames,
      timeSinceLastTap: 1.0, thresholdCurve: .gboardSpec, moveOrigin: origin, elapsedSinceMove: 0.020))
    XCTAssertTrue(GlideTyping.startsGlide(
      downKey: g, down: down, current: pastDist, frames: phoneFrames,
      timeSinceLastTap: 1.0, thresholdCurve: .gboardSpec, moveOrigin: origin, elapsedSinceMove: 0.021))
    // 距离刚好等于 10.5pt 不起滑，10.51pt 才起滑。
    XCTAssertFalse(GlideTyping.startsGlide(
      downKey: g, down: down, current: atExactDist, frames: phoneFrames,
      timeSinceLastTap: 1.0, thresholdCurve: .gboardSpec, moveOrigin: origin, elapsedSinceMove: 0.021))

    // 点按后（sinceTap = 20ms）：elapsedMs = 175 时 distRatio = 2.675、distTh = 80.25pt，timeTh = trunc((-175/350)*230+250) = 135。
    let ratio175 = GlideTyping.gboardDynamicDistanceRatio(elapsedMs: 175, afterTap: true)
    let dist175 = ratio175 * 30.0
    let exact175 = CGPoint(x: origin.x + dist175, y: down.y)
    let over175 = CGPoint(x: origin.x + dist175 + 0.02, y: down.y)
    XCTAssertEqual(exact175.x - origin.x, dist175, accuracy: 0)
    XCTAssertFalse(GlideTyping.startsGlide(
      downKey: g, down: down, current: exact175, frames: phoneFrames,
      timeSinceLastTap: 0.02, thresholdCurve: .gboardSpec, moveOrigin: origin, elapsedSinceMove: 0.175))
    XCTAssertTrue(GlideTyping.startsGlide(
      downKey: g, down: down, current: over175, frames: phoneFrames,
      timeSinceLastTap: 0.02, thresholdCurve: .gboardSpec, moveOrigin: origin, elapsedSinceMove: 0.175))
    // 点按后动态时间阈值不动点：t = 150ms 时 timeTh = trunc((-150/350)*230+250) = 151（不起滑），
    // t = 151ms 时 timeTh = trunc((-151/350)*230+250) = 150（距离 120pt > distTh ≈ 89.8pt，起滑）。
    let farAfterTap = CGPoint(x: origin.x + 120.0, y: down.y)
    XCTAssertEqual(GlideTyping.gboardDynamicTimeThresholdMs(elapsedMs: 150, afterTap: true), 151)
    XCTAssertEqual(GlideTyping.gboardDynamicTimeThresholdMs(elapsedMs: 151, afterTap: true), 150)
    XCTAssertFalse(GlideTyping.startsGlide(
      downKey: g, down: down, current: farAfterTap, frames: phoneFrames,
      timeSinceLastTap: 0.02, thresholdCurve: .gboardSpec, moveOrigin: origin, elapsedSinceMove: 0.150))
    XCTAssertTrue(GlideTyping.startsGlide(
      downKey: g, down: down, current: farAfterTap, frames: phoneFrames,
      timeSinceLastTap: 0.02, thresholdCurve: .gboardSpec, moveOrigin: origin, elapsedSinceMove: 0.151))

    // 未检出快速移动（moveOrigin == nil）时即使跨键也不起滑。
    XCTAssertFalse(GlideTyping.startsGlide(
      downKey: g, down: down, current: pastDist, frames: phoneFrames,
      timeSinceLastTap: 1.0, thresholdCurve: .gboardSpec, moveOrigin: nil, elapsedSinceMove: nil))
    // 负耗时不起滑。
    XCTAssertFalse(GlideTyping.startsGlide(
      downKey: g, down: down, current: pastDist, frames: phoneFrames,
      timeSinceLastTap: 1.0, thresholdCurve: .gboardSpec, moveOrigin: origin, elapsedSinceMove: -0.001))
  }

  func testReplayLatchesLastPointAndStartsTimerAtFastMovePointAfterPause() {
    let g = keyIndex("g")
    let h = keyIndex("h")
    let down = center("g")
    // 前 300ms 静止/极慢漂移（不触发快速移动），310ms 突然跳至 h 左缘锁存 `p_last`（t=310ms）。
    let events: [Event] = [
      .init(point: down, milliseconds: 0, allowVertical: true),
      .init(point: CGPoint(x: down.x + 1, y: down.y), milliseconds: 150, allowVertical: true),
      .init(point: CGPoint(x: down.x + 2, y: down.y), milliseconds: 300, allowVertical: true),
      .init(point: CGPoint(x: phoneFrames[h].minX + 1, y: down.y), milliseconds: 310, allowVertical: true),
      // 330ms（距 p_last 刚好 20ms，且距 p_last 12pt > 10.5pt）：时间阈值严格 `>`，不得起滑。
      .init(point: CGPoint(x: phoneFrames[h].minX + 13, y: down.y), milliseconds: 330, allowVertical: true),
      // 331ms（距 p_last 21ms，距 p_last 12pt > 10.5pt）：应起滑。
      .init(point: CGPoint(x: phoneFrames[h].minX + 13, y: down.y), milliseconds: 331, allowVertical: true),
    ]
    let touch = GlideStartReplay.Touch(
      curve: .gboardSpec, downKey: g, down: down, sinceTap: 500, rapidTyping: false,
      startedInGap: false, frames: phoneFrames, semicolon: nil, events: events,
      began: nil, outcome: .glide, end: events.last, path: 50, truncated: false)
    let start = GlideStartReplay.start(of: touch, curve: .gboardSpec)
    XCTAssertEqual(start?.index, 5)
    XCTAssertEqual(start?.milliseconds ?? -1, 331, accuracy: 0.01)

    // 若从 p_last（index 3）量起不足 0.35W（仅 10.5pt），即使从 down 起已远超 0.35W 也不起滑。
    var shortAfterLatch = events
    shortAfterLatch[5] = .init(point: CGPoint(x: phoneFrames[h].minX + 11.5, y: down.y), milliseconds: 331, allowVertical: true)
    var shortTouch = touch
    shortTouch.events = shortAfterLatch
    XCTAssertNil(GlideStartReplay.start(of: shortTouch, curve: .gboardSpec))
  }

  func testSlideUpGuardAndNineKeyFallback() {
    let g = keyIndex("g")
    let t = keyIndex("t")
    let down = center("g")
    let origin = CGPoint(x: down.x, y: down.y - 10)
    let upTarget = CGPoint(x: down.x - 6, y: phoneFrames[t].midY)
    // |dx|=6 < |dy|=48 且 |dx|<=2W：上滑保护开启时拦截。
    XCTAssertFalse(GlideTyping.startsGlide(
      downKey: g, down: down, current: upTarget, frames: phoneFrames,
      allowsVerticalGlide: false, timeSinceLastTap: 1.0, thresholdCurve: .gboardSpec,
      moveOrigin: origin, elapsedSinceMove: 0.05))
    // 解除上滑保护后可正常起滑。
    XCTAssertTrue(GlideTyping.startsGlide(
      downKey: g, down: down, current: upTarget, frames: phoneFrames,
      allowsVerticalGlide: false, timeSinceLastTap: 1.0, thresholdCurve: .gboardSpec,
      moveOrigin: origin, elapsedSinceMove: 0.05, slideUpGuardCleared: true))

    // 九键不启用 `.gboardSpec`，完全回退 `.smoothDecay`（同键点按 `de → 33` 不起滑）。
    var rects: [Int: CGRect] = [:]
    for d in 2...9 {
      rects[d] = CGRect(x: CGFloat((d - 1) % 3) * 86, y: CGFloat((d - 1) / 3) * 56, width: 80, height: 49)
    }
    let nkFrames = GlideTyping.nineKeyFrames(from: rects)
    let k3 = GlideTyping.nineKeyRepresentativeIndex(forDigit: 3)!
    XCTAssertEqual(
      GlideTyping.startThresholdSpec(isNineKey: true, curve: .gboardSpec, timeSinceLastTap: 0.02, elapsedSinceMove: 0),
      GlideTyping.startThresholdSpec(isNineKey: true, curve: .smoothDecay, timeSinceLastTap: 0.02)
    )
    let p3 = CGPoint(x: nkFrames[k3].midX, y: nkFrames[k3].midY)
    XCTAssertFalse(GlideTyping.startsGlide(
      downKey: k3, down: p3, current: CGPoint(x: p3.x + 15, y: p3.y), frames: nkFrames,
      timeSinceLastTap: 1.0, elapsedSinceDown: 0.1, thresholdCurve: .gboardSpec))
  }
}
