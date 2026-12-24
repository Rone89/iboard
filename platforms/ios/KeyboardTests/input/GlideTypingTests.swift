import ObjectiveC
import UIKit
import XCTest

/// 滑行输入（#5347）：什么时候算滑行、抬手时交给 Engine 的请求，以及键盘上的开关、键区和会话怎么接起来。
@MainActor
final class GlideTypingTests: XCTestCase {
  private var storedGlide: Any?
  private var storedBilingual: Any?

  override func setUp() {
    super.setUp()
    enableAllInputSchemes()
    storedGlide = KeyboardLayoutPreference.defaults.object(forKey: KeyboardLayoutPreference.glideTypingKey)
    storedBilingual = KeyboardLayoutPreference.defaults.object(forKey: KeyboardLayoutPreference.bilingualGlideKey)
    KeyboardLayoutPreference.bilingualGlide = false
  }

  override func tearDown() {
    if let storedGlide { KeyboardLayoutPreference.defaults.set(storedGlide, forKey: KeyboardLayoutPreference.glideTypingKey) }
    else { KeyboardLayoutPreference.defaults.removeObject(forKey: KeyboardLayoutPreference.glideTypingKey) }
    if let storedBilingual { KeyboardLayoutPreference.defaults.set(storedBilingual, forKey: KeyboardLayoutPreference.bilingualGlideKey) }
    else { KeyboardLayoutPreference.defaults.removeObject(forKey: KeyboardLayoutPreference.bilingualGlideKey) }
    super.tearDown()
  }

  // MARK: - 合成的键盘

  /// 手机 26 键的排法：30×40 的键、6pt 键距，第二行缩进半个键距，第三行缩进一个半；按 a..z 排列。
  private nonisolated static let frames: [CGRect] = {
    let rows: [(String, CGFloat)] = [("qwertyuiop", 0), ("asdfghjkl", 0.5), ("zxcvbnm", 1.5)]
    var frames = [CGRect](repeating: .null, count: 26)
    for (row, (letters, indent)) in rows.enumerated() {
      for (column, letter) in letters.unicodeScalars.enumerated() {
        let index = Int(letter.value - UnicodeScalar("a").value)
        frames[index] = CGRect(x: (CGFloat(column) + indent) * 36, y: CGFloat(row) * 48, width: 30, height: 40)
      }
    }
    return frames
  }()

  private static func center(_ letter: Character, in frames: [CGRect] = frames) -> CGPoint {
    let frame = frames[GlideTyping.letters.firstIndex(of: letter)!]
    return CGPoint(x: frame.midX, y: frame.midY)
  }

  /// 依次经过 `word` 各字母键中心的一笔：大约每 6pt 一个采样、每个采样 8ms。
  private static func stroke(_ word: String, in frames: [CGRect] = frames) -> [GlideTyping.Sample] {
    let centers = word.map { center($0, in: frames) }
    var samples: [GlideTyping.Sample] = []
    func add(_ point: CGPoint) {
      samples.append(GlideTyping.Sample(x: point.x, y: point.y, milliseconds: Double(samples.count) * 8))
    }
    for (from, to) in zip(centers, centers.dropFirst()) {
      let steps = max(1, Int((hypot(to.x - from.x, to.y - from.y) / 6).rounded(.up)))
      for step in 0..<steps {
        let t = CGFloat(step) / CGFloat(steps)
        add(CGPoint(x: from.x + (to.x - from.x) * t, y: from.y + (to.y - from.y) * t))
      }
    }
    add(centers[centers.count - 1])
    return samples
  }

  private func decode(_ data: Data) throws -> [String: Any] {
    try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
  }

  // MARK: - 判定

  func testNineKeyLiftRescuesMissedFastMovesWithoutTurningTapsIntoGlides() {
    let rects = Dictionary(uniqueKeysWithValues: (2...9).map { digit in
      let x = CGFloat((digit - 1) % 3) * 86
      let y = CGFloat((digit - 1) / 3) * 56
      return (digit, CGRect(x: x, y: y, width: 80, height: 49))
    })
    let frames = GlideTyping.nineKeyFrames(from: rects)
    let key = GlideTyping.nineKeyRepresentativeIndex(forDigit: 7)!
    let down = CGPoint(x: frames[key].midX, y: frames[key].midY)
    func sample(_ distance: CGFloat, _ ms: Double) -> GlideTyping.Sample {
      .init(x: down.x, y: down.y - distance, milliseconds: ms)
    }
    func lift(_ samples: [GlideTyping.Sample], gap: Bool = false, path: CGFloat = 56,
              since: TimeInterval = 0.05) -> Bool {
      GlideTyping.startsNineKeyAtLift(
        downKey: key, samples: samples, frames: frames, pathLength: path,
        rapidTyping: since < GlideTyping.rapidTypingWindow, startedInGap: gap,
        timeSinceLastTap: since, curve: .smoothDecay)
    }
    for since in [0.05, 1.0] {
      for hz in [60.0, 120.0] {
        for phase in 1...100 {
          let step = 1000 / hz
          let times = stride(from: Double(phase) * step / 100, to: 39.99999, by: step)
          let points = [sample(0, 0)] + times.map { sample(56 * $0 / 40, $0) }
          let started = points.dropFirst().contains { point in
            GlideTyping.startsGlide(
              downKey: key, down: down, current: CGPoint(x: point.x, y: point.y), frames: frames,
              rapidTyping: since < GlideTyping.rapidTypingWindow,
              velocity: point.milliseconds >= 14 ? 1400 : 0, timeSinceLastTap: since,
              elapsedSinceDown: point.milliseconds / 1000, thresholdCurve: .smoothDecay)
          }
          XCTAssertTrue(started || lift(points + [sample(56, 40)], since: since))
        }
      }
    }
    let partial = [sample(0, 0), sample(24, 20)]
    for distance: CGFloat in [0, 20, 33, 42] {
      XCTAssertFalse(lift(partial + [sample(distance, 40)], path: distance))
    }
    XCTAssertFalse(lift([sample(0, 0), sample(56, 40)]))
    XCTAssertFalse(lift([sample(0, 0), sample(1, 25), sample(56, 40)]))
    XCTAssertFalse(lift(partial + [sample(56, 40)], gap: true))
    XCTAssertFalse(lift(partial + [sample(56, 40)], path: 95))
    XCTAssertFalse(lift(partial + [sample(56, 420)]))
  }

  func testNineKeyFastGapEscapeAndCurvedLiftStartWithoutFalseTap() {
    let rects = Dictionary(uniqueKeysWithValues: (2...9).map { digit in
      let x = CGFloat((digit - 1) % 3) * 86
      let y = CGFloat((digit - 1) / 3) * 56
      return (digit, CGRect(x: x, y: y, width: 80, height: 49))
    })
    let frames = GlideTyping.nineKeyFrames(from: rects)
    let key9 = GlideTyping.nineKeyRepresentativeIndex(forDigit: 9)!
    let down9 = CGPoint(x: frames[key9].midX, y: frames[key9].midY)
    // 从 9 键斜向左上方 4 键快滑，恰好经过第 2/3 排行缝（y = 108.5，键缝中央）且位移超过 32pt：应直接逃逸起滑，不再被行缝拒启。
    let rowGapPoint = CGPoint(x: frames[GlideTyping.nineKeyRepresentativeIndex(forDigit: 8)!].midX, y: 108.5)
    XCTAssertNil(GlideTyping.keyIndex(at: rowGapPoint, in: frames))
    XCTAssertTrue(GlideTyping.startsGlide(
      downKey: key9, down: down9, current: rowGapPoint, frames: frames,
      velocity: 680, elapsedSinceDown: 0.08, thresholdCurve: .smoothDecay))
    // 仅在 9 键上边缘行缝微滑 20pt（未达九键键缝逃逸门槛）：不能误起滑。
    let tinyGapSlip = CGPoint(x: down9.x - 10, y: 108.5)
    XCTAssertFalse(GlideTyping.startsGlide(
      downKey: key9, down: CGPoint(x: down9.x, y: frames[key9].minY + 12), current: tinyGapSlip,
      frames: frames, velocity: 220, elapsedSinceDown: 0.05, thresholdCurve: .smoothDecay))
    // 140ms 的 3 键折角快滑（4→2→6，如「好」）：尽管弯曲比 > 1.2 且时长 > 100ms，抬手补判仍应救回。
    let key4 = GlideTyping.nineKeyRepresentativeIndex(forDigit: 4)!
    let key2 = GlideTyping.nineKeyRepresentativeIndex(forDigit: 2)!
    let key6 = GlideTyping.nineKeyRepresentativeIndex(forDigit: 6)!
    let p4 = CGPoint(x: frames[key4].midX, y: frames[key4].midY)
    let p2 = CGPoint(x: frames[key2].midX, y: frames[key2].midY)
    let p6 = CGPoint(x: frames[key6].midX, y: frames[key6].midY)
    let curveSamples: [GlideTyping.Sample] = [
      .init(x: p4.x, y: p4.y, milliseconds: 0),
      .init(x: p2.x, y: p2.y, milliseconds: 70),
      .init(x: p6.x, y: p6.y, milliseconds: 140),
    ]
    let curvePath = hypot(p2.x - p4.x, p2.y - p4.y) + hypot(p6.x - p2.x, p6.y - p2.y)
    XCTAssertTrue(GlideTyping.startsNineKeyAtLift(
      downKey: key4, samples: curveSamples, frames: frames, pathLength: curvePath,
      rapidTyping: false, startedInGap: false, timeSinceLastTap: 1.0, curve: .smoothDecay))
  }

  func testAGlideStartsOverAnotherLetterFarEnoughSideways() {
    let frames = Self.frames
    let g = GlideTyping.letters.firstIndex(of: "g")!
    let h = GlideTyping.letters.firstIndex(of: "h")!
    let down = Self.center("g")
    // 还在按下的键上，走多远都不算。
    XCTAssertFalse(GlideTyping.startsGlide(downKey: g, down: down, current: CGPoint(x: down.x + 14, y: down.y), frames: frames))
    // 进了隔壁的 h 中心（位移 36pt = 1.2 倍键宽），正常起滑。
    XCTAssertTrue(GlideTyping.startsGlide(downKey: g, down: down, current: Self.center("h"), frames: frames))
    // 仅贴边蹭进 h 外缘 2pt（从 g 右缘偏右起手只移 14pt），属于点按滚滑，不能误起滑行。
    let edgeDown = CGPoint(x: frames[g].maxX - 3, y: down.y)
    let edgeGraze = CGPoint(x: frames[h].minX + 2, y: down.y)
    XCTAssertFalse(GlideTyping.startsGlide(downKey: g, down: edgeDown, current: edgeGraze, frames: frames))
    // 键距里的点不在任何键上。
    XCTAssertFalse(GlideTyping.startsGlide(downKey: g, down: down, current: CGPoint(x: frames[g].maxX + 3, y: down.y), frames: frames))
    // 竖直往上滑到 t 上：关闭纵向保护时支持二维直滑起滑；开启角标纵滑保护时，小幅斜滑（dx < dy * 0.85）仍留给角标，不被滑行抢走。
    let t = Self.frames[GlideTyping.letters.firstIndex(of: "t")!]
    XCTAssertTrue(t.contains(CGPoint(x: down.x - 6, y: t.midY)))
    XCTAssertTrue(GlideTyping.startsGlide(downKey: g, down: down, current: CGPoint(x: down.x - 6, y: t.midY), frames: frames))
    XCTAssertFalse(GlideTyping.startsGlide(downKey: g, down: down, current: CGPoint(x: down.x - 6, y: t.midY), frames: frames, allowsVerticalGlide: false))
    XCTAssertFalse(GlideTyping.startsGlide(downKey: g, down: down, current: CGPoint(x: down.x - 12, y: t.midY), frames: frames, allowsVerticalGlide: false))
    // 横向明确滑入邻键（如 g → h 中心）即使同键开启角标保护也能正常起滑。
    XCTAssertTrue(GlideTyping.startsGlide(downKey: g, down: down, current: Self.center("h"), frames: frames, allowsVerticalGlide: false))
    XCTAssertFalse(GlideTyping.startsGlide(downKey: 26, down: down, current: Self.center("h"), frames: frames), "按下的键不存在")
  }

  func testTwentySixKeyAntiMisfireGuardsRapidTypingGapStartsAndShortSlips() {
    let frames = Self.frames
    let g = GlideTyping.letters.firstIndex(of: "g")!
    let h = GlideTyping.letters.firstIndex(of: "h")!
    let downRight = CGPoint(x: frames[g].maxX - 4, y: frames[g].midY)
    // 从 g 右偏处滑入 h 内部（位移 24pt = 0.8 倍键宽）：常态已过 0.72 门槛可起滑，但在连打节律或键缝起手下仍拦截防误触。
    let targetInsideH = CGPoint(x: downRight.x + 24, y: frames[h].midY)
    XCTAssertTrue(frames[h].contains(targetInsideH))
    XCTAssertTrue(GlideTyping.startsGlide(downKey: g, down: downRight, current: targetInsideH, frames: frames))
    XCTAssertFalse(GlideTyping.startsGlide(downKey: g, down: downRight, current: targetInsideH, frames: frames, rapidTyping: true))
    XCTAssertFalse(GlideTyping.startsGlide(downKey: g, down: downRight, current: targetInsideH, frames: frames, startedInGap: true))
    // 连打中主动跨过整键距（如 g 中心 → h 中心 = 36pt = 1.2 倍键宽）依然可以顺滑切入滑行。
    XCTAssertTrue(GlideTyping.startsGlide(downKey: g, down: Self.center("g"), current: Self.center("h"), frames: frames, rapidTyping: true))

    // 26 键沿行缝/纵缝滑行逃逸：离开按下键进入行缝且偏向他键、走够 0.85 倍键宽即可直接起滑，避免斜滑卡在 11pt 行缝里。
    let w = GlideTyping.letters.firstIndex(of: "w")!
    let e = GlideTyping.letters.firstIndex(of: "e")!
    let wDown = CGPoint(x: frames[w].midX, y: frames[w].maxY - 2)
    let rowGapUnderE = CGPoint(x: frames[e].midX, y: frames[w].maxY + 4) // 位于第一、二排行缝内（40..48），距 wDown 约 36.5pt = 1.22w
    XCTAssertNil(GlideTyping.keyIndex(at: rowGapUnderE, in: frames))
    XCTAssertTrue(GlideTyping.startsGlide(
      downKey: w, down: wDown, current: rowGapUnderE, frames: frames, thresholdCurve: .smoothDecay
    ))
    // 行缝中距按下点不足 0.85 倍键宽时仍拦下，防止点按微滑入缝误起滑。
    let shortRowGap = CGPoint(x: frames[w].maxX + 3, y: frames[w].maxY + 4) // 距 wDown 约 18.9pt = 0.63w
    XCTAssertNil(GlideTyping.keyIndex(at: shortRowGap, in: frames))
    XCTAssertFalse(GlideTyping.startsGlide(
      downKey: w, down: wDown, current: shortRowGap, frames: frames, thresholdCurve: .smoothDecay
    ))
    // 划出 26 键字母区包围盒之外（顶部候选区或底部空格区），即使距离超过 0.85 倍键宽也不能借键缝逃逸起滑。
    let aboveTopRow = CGPoint(x: frames[e].midX, y: frames[w].minY - 6)
    XCTAssertFalse(GlideTyping.startsGlide(
      downKey: w, down: wDown, current: aboveTopRow, frames: frames, thresholdCurve: .smoothDecay
    ))
    let z = GlideTyping.letters.firstIndex(of: "z")!
    let x = GlideTyping.letters.firstIndex(of: "x")!
    let belowBottomRow = CGPoint(x: frames[x].midX, y: frames[z].maxY + 6)
    XCTAssertFalse(GlideTyping.startsGlide(
      downKey: z, down: Self.center("z"), current: belowBottomRow, frames: frames, thresholdCurve: .smoothDecay
    ))
    // 竖直上滑进上方 u/i 纵缝时（复现真机 L091），开启角标纵滑保护仍不抢走角标手势；横向沿行缝滑出则允许起滑。
    let j = GlideTyping.letters.firstIndex(of: "j")!
    let u = GlideTyping.letters.firstIndex(of: "u")!
    let jDown = CGPoint(x: frames[j].midX, y: frames[j].maxY - 6)
    let verticalColGapAboveJ = CGPoint(x: frames[j].midX, y: frames[u].maxY - 4) // 位于 u/i 之间的 6pt 纵缝内，距 jDown 46pt = 1.53w
    XCTAssertNil(GlideTyping.keyIndex(at: verticalColGapAboveJ, in: frames))
    XCTAssertTrue(GlideTyping.startsGlide(
      downKey: j, down: jDown, current: verticalColGapAboveJ, frames: frames, allowsVerticalGlide: true, thresholdCurve: .smoothDecay
    ))
    XCTAssertFalse(GlideTyping.startsGlide(
      downKey: j, down: jDown, current: verticalColGapAboveJ, frames: frames, allowsVerticalGlide: false, thresholdCurve: .smoothDecay
    ))
    XCTAssertTrue(GlideTyping.startsGlide(
      downKey: w, down: wDown, current: rowGapUnderE, frames: frames, allowsVerticalGlide: false, thresholdCurve: .smoothDecay
    ))
    // 连打保护下键缝逃逸同样服从更高的连打距离与最短防抖时长。
    let rapidRowGap = CGPoint(x: frames[w].maxX + 10, y: frames[w].maxY + 4) // 距 wDown 约 25.7pt = 0.86w（过 0.85w 但不及连打 0.95w）
    XCTAssertNil(GlideTyping.keyIndex(at: rapidRowGap, in: frames))
    XCTAssertFalse(GlideTyping.startsGlide(
      downKey: w, down: wDown, current: rapidRowGap, frames: frames,
      timeSinceLastTap: 0.02, elapsedSinceDown: 0.03, thresholdCurve: .smoothDecay
    ))

    // 26 键 4pt 键缝容差：覆盖相邻键 6pt 键缝，但不会吸附距离底排 8pt 的空格边缘触摸。
    XCTAssertEqual(GlideTyping.nearestKeyIndex(at: CGPoint(x: 31.5, y: 20), in: frames, maxGapPadding: GlideTyping.twentySixKeyGapPadding),
                   GlideTyping.letters.firstIndex(of: "q"))
    XCTAssertNil(GlideTyping.nearestKeyIndex(at: CGPoint(x: frames[g].midX, y: frames[GlideTyping.letters.firstIndex(of: "b")!].maxY + 7),
                                             in: frames, maxGapPadding: GlideTyping.twentySixKeyGapPadding))

    // 超短瞬时蹭键（40ms、净位移 22pt < 0.85 * 30 = 25.5pt）被判定为误滑；真实快速相邻滑行（g → h 中心 = 36pt）放行。
    let slip = [
      GlideTyping.Sample(x: downRight.x, y: downRight.y, milliseconds: 0),
      GlideTyping.Sample(x: downRight.x + 22, y: downRight.y, milliseconds: 40),
    ]
    XCTAssertTrue(GlideTyping.isAccidentalShortSlip(samples: slip, frames: frames, pathLength: 22))
    let realShortGlide = [
      GlideTyping.Sample(x: Self.center("g").x, y: Self.center("g").y, milliseconds: 0),
      GlideTyping.Sample(x: Self.center("h").x, y: Self.center("h").y, milliseconds: 45),
    ]
    XCTAssertFalse(GlideTyping.isAccidentalShortSlip(samples: realShortGlide, frames: frames, pathLength: 36))

    // 速度自适应起滑：常态主动快滑（velocity >= 360 pt/s）在跨入邻键且位移达 0.60 倍键宽（18pt）即刻起滑；慢速滚滑（velocity = 120）与连打节律下仍拦截防误触。
    let fastTarget = CGPoint(x: frames[h].minX + 4, y: frames[h].midY)
    let fastDown = CGPoint(x: fastTarget.x - 18, y: frames[g].midY)
    XCTAssertTrue(frames[g].contains(fastDown))
    XCTAssertTrue(frames[h].contains(fastTarget))
    XCTAssertFalse(GlideTyping.startsGlide(downKey: g, down: fastDown, current: fastTarget, frames: frames, velocity: 120))
    XCTAssertTrue(GlideTyping.startsGlide(downKey: g, down: fastDown, current: fastTarget, frames: frames, velocity: 480))
    XCTAssertFalse(GlideTyping.startsGlide(downKey: g, down: fastDown, current: fastTarget, frames: frames, rapidTyping: true, velocity: 480))
    XCTAssertFalse(GlideTyping.startsGlide(downKey: g, down: fastDown, current: fastTarget, frames: frames, startedInGap: true, velocity: 480))
  }

  func testSmoothDecayStartThresholdCurveDecaysMonotonicallyWithoutChangingDiscreteDefault() {
    let frames = Self.frames
    let g = GlideTyping.letters.firstIndex(of: "g")!
    let h = GlideTyping.letters.firstIndex(of: "h")!

    // 默认 `.discrete` 策略保持既有阶跃语义与 0 最小按住时长。
    let discreteNormal = GlideTyping.startThresholdSpec(isNineKey: false, curve: .discrete, rapidTyping: false)
    let discreteRapid = GlideTyping.startThresholdSpec(isNineKey: false, curve: .discrete, rapidTyping: true)
    XCTAssertEqual(discreteNormal.distanceRatio, GlideTyping.twentySixKeyStartThreshold, accuracy: 0.0001)
    XCTAssertEqual(discreteRapid.distanceRatio, GlideTyping.twentySixKeyRapidTypingThreshold, accuracy: 0.0001)
    XCTAssertEqual(discreteNormal.minimumElapsed, 0)
    XCTAssertEqual(discreteRapid.minimumElapsed, 0)

    // `.smoothDecay` 在 350ms 窗口内单调平滑衰减，两端精准贴合连打峰值与常态阈值；
    // 九键保持 22ms → 0ms 不变，26 键保留 55ms → 41ms 防蹭键时长底线且不因 1.15W 短扫豁免。
    for isNineKey in [false, true] {
      let samples: [TimeInterval] = [0.0, 0.08, 0.175, 0.26, 0.35, 0.50]
      let specs = samples.map {
        GlideTyping.startThresholdSpec(isNineKey: isNineKey, curve: .smoothDecay, timeSinceLastTap: $0)
      }
      let peak = isNineKey ? GlideTyping.nineKeyRapidTypingThreshold : GlideTyping.twentySixKeyRapidTypingThreshold
      let base = isNineKey ? GlideTyping.horizontalThreshold : GlideTyping.twentySixKeyStartThreshold
      let expectedPeakElapsed = isNineKey
        ? GlideTyping.smoothDecayPeakMinElapsed
        : GlideTyping.twentySixKeySmoothDecayPeakMinElapsed
      let expectedFloorElapsed = isNineKey ? 0.0 : GlideTyping.twentySixKeySmoothDecayFloorMinElapsed
      XCTAssertEqual(specs[0].distanceRatio, peak, accuracy: 0.0001)
      XCTAssertEqual(specs[4].distanceRatio, base, accuracy: 0.0001)
      XCTAssertEqual(specs[5].distanceRatio, base, accuracy: 0.0001)
      XCTAssertEqual(specs[0].minimumElapsed, expectedPeakElapsed, accuracy: 0.0001)
      XCTAssertEqual(specs[4].minimumElapsed, expectedFloorElapsed, accuracy: 0.0001)
      XCTAssertEqual(specs[0].exemptsFarMovesFromMinimumElapsed, isNineKey)
      for pair in zip(specs, specs.dropFirst()) {
        XCTAssertGreaterThanOrEqual(pair.0.distanceRatio, pair.1.distanceRatio)
        XCTAssertGreaterThanOrEqual(pair.0.minimumElapsed, pair.1.minimumElapsed)
      }
    }

    // 紧接点按（20ms 后）26 键跨键：`.smoothDecay` 在 35ms 蹭键/短扫窗内（含 1.2W）一律拦截防误触；
    // 持续到 56ms（跨过连打防抖峰值）且位移足够后稳定放行；空闲态 42ms 即放行。
    let downRight = CGPoint(x: frames[g].maxX - 3, y: frames[g].midY)
    let midTarget = CGPoint(x: downRight.x + 29, y: frames[h].midY) // 0.967 倍键宽
    XCTAssertTrue(frames[h].contains(midTarget))
    XCTAssertFalse(GlideTyping.startsGlide(
      downKey: g, down: downRight, current: midTarget, frames: frames,
      timeSinceLastTap: 0.02, elapsedSinceDown: 0.035, thresholdCurve: .smoothDecay
    ))
    XCTAssertTrue(GlideTyping.startsGlide(
      downKey: g, down: downRight, current: midTarget, frames: frames,
      timeSinceLastTap: 0.02, elapsedSinceDown: 0.056, thresholdCurve: .smoothDecay
    ))
    XCTAssertFalse(GlideTyping.startsGlide(
      downKey: g, down: Self.center("g"), current: Self.center("h"), frames: frames,
      timeSinceLastTap: 0.02, elapsedSinceDown: 0.035, thresholdCurve: .smoothDecay
    ))
    XCTAssertTrue(GlideTyping.startsGlide(
      downKey: g, down: Self.center("g"), current: Self.center("h"), frames: frames,
      timeSinceLastTap: 0.50, elapsedSinceDown: 0.042, thresholdCurve: .smoothDecay
    ))
  }

  func testGatedDecaySpecFallsBackLinearlyFromPeakAndKeepsFloorWhenNotAfterTap() {
    let peak = GlideTyping.startThresholdSpec(isNineKey: false, curve: .gatedDecay, timeSinceLastTap: 0.02, elapsedSinceMove: 0)
    XCTAssertEqual(peak.distanceRatio, GlideTyping.gatedDecayPeakStartThreshold, accuracy: 0.0001)
    XCTAssertEqual(peak.minimumElapsed, GlideTyping.gatedDecayPeakMinElapsed, accuracy: 0.000001)
    XCTAssertFalse(peak.exemptsFarMovesFromMinimumElapsed)
    XCTAssertFalse(peak.fastDeliberateSwipe)

    // 线性回落：窗口中点落在两端的中点上。
    let middle = GlideTyping.startThresholdSpec(
      isNineKey: false, curve: .gatedDecay, timeSinceLastTap: 0.37, elapsedSinceMove: GlideTyping.gatedDecayWindow / 2
    )
    XCTAssertEqual(middle.distanceRatio, (GlideTyping.gatedDecayPeakStartThreshold + GlideTyping.gatedDecaySteadyStartThreshold) / 2, accuracy: 0.0001)
    XCTAssertEqual(middle.minimumElapsed, (GlideTyping.gatedDecayPeakMinElapsed + GlideTyping.gatedDecayFloorMinElapsed) / 2, accuracy: 0.000001)

    let settled = GlideTyping.startThresholdSpec(isNineKey: false, curve: .gatedDecay, timeSinceLastTap: 0.02, elapsedSinceMove: 0.5)
    XCTAssertEqual(settled.distanceRatio, GlideTyping.gatedDecaySteadyStartThreshold, accuracy: 0.0001)
    XCTAssertEqual(settled.minimumElapsed, GlideTyping.gatedDecayFloorMinElapsed, accuracy: 0.000001)

    // 距上一次点按超过 2 秒（或从没点过）：刚起手也只保留底线时长与稳态距离。
    for sinceTap in [TimeInterval(2.0), 30, nil] as [TimeInterval?] {
      let steady = GlideTyping.startThresholdSpec(isNineKey: false, curve: .gatedDecay, timeSinceLastTap: sinceTap, elapsedSinceMove: 0)
      XCTAssertEqual(steady, settled)
    }
    // 没给移动时间时退回按下时间；连打窗口内即使没给点按时间也按紧跟点按算。
    XCTAssertEqual(
      GlideTyping.startThresholdSpec(
        isNineKey: false, curve: .gatedDecay, timeSinceLastTap: 0.02, elapsedSinceDown: 0.35, elapsedSinceMove: nil
      ),
      settled
    )
    XCTAssertEqual(
      GlideTyping.startThresholdSpec(isNineKey: false, curve: .gatedDecay, rapidTyping: true, elapsedSinceMove: 0).distanceRatio,
      GlideTyping.gatedDecayPeakStartThreshold, accuracy: 0.0001
    )
    // 键缝起手仍不低于键缝阈值。
    XCTAssertEqual(
      GlideTyping.startThresholdSpec(
        isNineKey: false, curve: .gatedDecay, timeSinceLastTap: 5, startedInGap: true, elapsedSinceMove: 0.5
      ).distanceRatio,
      GlideTyping.twentySixKeyGapStartThreshold, accuracy: 0.0001
    )

    // 稳态距离低于现行常态；26 键 `.smoothDecay` 引入 41–55ms 防蹭键时长底线后不再豁免短扫，九键与 `.discrete` 保持原样。
    XCTAssertLessThan(GlideTyping.gatedDecaySteadyStartThreshold, GlideTyping.twentySixKeyStartThreshold)
    XCTAssertFalse(GlideTyping.startThresholdSpec(isNineKey: false, curve: .smoothDecay, timeSinceLastTap: 0).exemptsFarMovesFromMinimumElapsed)
    XCTAssertTrue(GlideTyping.startThresholdSpec(isNineKey: true, curve: .smoothDecay, timeSinceLastTap: 0).exemptsFarMovesFromMinimumElapsed)
    XCTAssertTrue(GlideTyping.startThresholdSpec(isNineKey: false, curve: .discrete).exemptsFarMovesFromMinimumElapsed)

    // 九键不套时长闸，沿用 `.smoothDecay`。
    XCTAssertEqual(
      GlideTyping.startThresholdSpec(isNineKey: true, curve: .gatedDecay, timeSinceLastTap: 0.02, elapsedSinceMove: 0),
      GlideTyping.startThresholdSpec(isNineKey: true, curve: .smoothDecay, timeSinceLastTap: 0.02)
    )
  }

  func testGatedDecayHoldsBrushAfterTapUntilBothTimeAndDistanceAreMet() {
    let frames = Self.frames
    let g = GlideTyping.letters.firstIndex(of: "g")!
    let down = Self.center("g")
    func starts(_ target: CGPoint, sinceMove: TimeInterval, curve: GlideTyping.StartThresholdCurve,
                timeSinceLastTap: TimeInterval = 0.02) -> Bool {
      GlideTyping.startsGlide(downKey: g, down: down, current: target, frames: frames,
                              timeSinceLastTap: timeSinceLastTap, elapsedSinceDown: sinceMove,
                              thresholdCurve: curve, elapsedSinceMove: sinceMove)
    }

    // 点按后 40ms 内蹭过 1.2 倍键宽：P4-C 后 26 键 `.smoothDecay`（55ms 连打防抖峰值）与 `.gatedDecay` 均拦下蹭键，`.discrete` 放行。
    let brush = CGPoint(x: down.x + 36, y: down.y)
    XCTAssertTrue(frames[GlideTyping.letters.firstIndex(of: "h")!].contains(brush))
    XCTAssertTrue(starts(brush, sinceMove: 0.04, curve: .discrete))
    XCTAssertFalse(starts(brush, sinceMove: 0.04, curve: .smoothDecay))
    XCTAssertFalse(starts(brush, sinceMove: 0.04, curve: .gatedDecay))

    // 时间够了、距离不够：自移动起 200ms 只走了 1.5 倍键宽，这时要 1.97 倍。
    XCTAssertFalse(starts(CGPoint(x: down.x + 45, y: down.y), sinceMove: 0.20, curve: .gatedDecay))
    // 距离够了、时间不够：140ms 走了 3.2 倍键宽，走得再快也要先按满 158ms。
    XCTAssertFalse(starts(CGPoint(x: down.x + 96, y: down.y), sinceMove: 0.14, curve: .gatedDecay))
    // 两者都满足：160ms、3.2 倍键宽。
    XCTAssertTrue(starts(CGPoint(x: down.x + 96, y: down.y), sinceMove: 0.16, curve: .gatedDecay))

    // 点按后停了 400ms 再起手：只要还在 0.5 秒窗口内，每一笔都从峰值起算；现行曲线此时已回到常态。
    XCTAssertFalse(starts(brush, sinceMove: 0.05, curve: .gatedDecay, timeSinceLastTap: 0.4))
    XCTAssertTrue(starts(brush, sinceMove: 0.05, curve: .smoothDecay, timeSinceLastTap: 0.4))

    // 不紧跟点按：按满底线 20ms 后 0.47 倍键宽就能起滑，现行曲线要 0.72 倍。
    let nearDown = CGPoint(x: 190, y: down.y)
    let near = CGPoint(x: 204, y: down.y)
    XCTAssertTrue(frames[g].contains(nearDown))
    XCTAssertTrue(frames[GlideTyping.letters.firstIndex(of: "h")!].contains(near))
    XCTAssertFalse(GlideTyping.startsGlide(
      downKey: g, down: nearDown, current: near, frames: frames,
      timeSinceLastTap: 5, thresholdCurve: .gatedDecay, elapsedSinceMove: 0.01
    ))
    XCTAssertTrue(GlideTyping.startsGlide(
      downKey: g, down: nearDown, current: near, frames: frames,
      timeSinceLastTap: 5, thresholdCurve: .gatedDecay, elapsedSinceMove: 0.03
    ))
    XCTAssertFalse(GlideTyping.startsGlide(
      downKey: g, down: nearDown, current: near, frames: frames,
      timeSinceLastTap: 5, thresholdCurve: .smoothDecay, elapsedSinceMove: 0.03
    ))
    // 0.43 倍键宽还没到稳态距离。
    XCTAssertFalse(GlideTyping.startsGlide(
      downKey: g, down: nearDown, current: CGPoint(x: 203, y: down.y), frames: frames,
      timeSinceLastTap: 5, thresholdCurve: .gatedDecay, elapsedSinceMove: 0.03
    ))
  }

  func testGatedDecayMeasuresElapsedTimeAndDistanceFromFirstMovement() {
    let frames = Self.frames
    let g = GlideTyping.letters.firstIndex(of: "g")!
    let down = Self.center("g")
    let k = GlideTyping.letters.firstIndex(of: "k")!
    let far = CGPoint(x: 275, y: down.y) // 距按下点 98pt = 3.27 倍键宽，在 k 键内部
    XCTAssertTrue(frames[k].contains(far))

    // 按下后先停了 0.30s 才动：按下去算已经 0.40s，按移动算才 0.10s，仍在峰值区间。
    XCTAssertFalse(GlideTyping.startsGlide(
      downKey: g, down: down, current: far, frames: frames, timeSinceLastTap: 0.02,
      elapsedSinceDown: 0.40, thresholdCurve: .gatedDecay, moveOrigin: down, elapsedSinceMove: 0.10
    ))
    XCTAssertTrue(GlideTyping.startsGlide(
      downKey: g, down: down, current: far, frames: frames, timeSinceLastTap: 0.02,
      elapsedSinceDown: 0.40, thresholdCurve: .gatedDecay, moveOrigin: down, elapsedSinceMove: 0.20
    ))

    // 距离从移动原点量起：原点在按下点右侧 84pt，当前点离原点只有 14pt，离按下点却有 98pt。
    let origin = CGPoint(x: down.x + 84, y: down.y)
    XCTAssertFalse(GlideTyping.startsGlide(
      downKey: g, down: down, current: far, frames: frames, timeSinceLastTap: 0.02,
      elapsedSinceDown: 0.50, thresholdCurve: .gatedDecay, moveOrigin: origin, elapsedSinceMove: 0.32
    ))
    XCTAssertTrue(GlideTyping.startsGlide(
      downKey: g, down: down, current: CGPoint(x: 286, y: down.y), frames: frames, timeSinceLastTap: 0.02,
      elapsedSinceDown: 0.50, thresholdCurve: .gatedDecay, moveOrigin: origin, elapsedSinceMove: 0.32
    ))
    // 其余曲线不认移动原点，同样的输入仍从按下点量。
    for curve in [GlideTyping.StartThresholdCurve.discrete, .smoothDecay] {
      XCTAssertTrue(GlideTyping.startsGlide(
        downKey: g, down: down, current: far, frames: frames, timeSinceLastTap: 5,
        elapsedSinceDown: 0.30, thresholdCurve: curve, moveOrigin: origin, elapsedSinceMove: 0.30
      ))
    }
  }

  func testGatedDecayLatchesFirstMovementOnSpeedBetweenMoveEvents() {
    let rest = CGPoint(x: 100, y: 100)
    // 60Hz 两帧间走了 3pt：187pt/s，远超 1.5 倍键宽每秒（45pt/s）。
    XCTAssertTrue(GlideTyping.beginsMoving(from: rest, to: CGPoint(x: 103, y: 100), deltaTime: 1.0 / 60, keySpan: 30))
    // 同样的两帧只挪了 0.3pt：19pt/s，不算移动。
    XCTAssertFalse(GlideTyping.beginsMoving(from: rest, to: CGPoint(x: 100.3, y: 100), deltaTime: 1.0 / 60, keySpan: 30))
    // 240Hz 的采样间隔短，门槛随之变低。
    XCTAssertTrue(GlideTyping.beginsMoving(from: rest, to: CGPoint(x: 101, y: 100), deltaTime: 1.0 / 240, keySpan: 30))
    // 同一时刻的重复回调、倒退的时间差和无效键宽都不判定。
    XCTAssertFalse(GlideTyping.beginsMoving(from: rest, to: CGPoint(x: 140, y: 100), deltaTime: 0, keySpan: 30))
    XCTAssertFalse(GlideTyping.beginsMoving(from: rest, to: CGPoint(x: 140, y: 100), deltaTime: -0.01, keySpan: 30))
    XCTAssertFalse(GlideTyping.beginsMoving(from: rest, to: CGPoint(x: 140, y: 100), deltaTime: 0.016, keySpan: 0))
  }

  func testGatedDecayLeavesNineKeyOnTheSmoothDecayCurve() throws {
    var digitRects: [Int: CGRect] = [:]
    for digit in 2...9 {
      let row = (digit - 1) / 3
      let col = (digit - 1) % 3
      digitRects[digit] = CGRect(x: CGFloat(col) * 86, y: CGFloat(row) * 56, width: 80, height: 49)
    }
    let frames = GlideTyping.nineKeyFrames(from: digitRects)
    let down7 = try XCTUnwrap(GlideTyping.nineKeyRepresentativeIndex(forDigit: 7))
    let r7 = try XCTUnwrap(digitRects[7])
    let r4 = try XCTUnwrap(digitRects[4])
    let center7 = CGPoint(x: r7.midX, y: r7.midY)
    let center4 = CGPoint(x: r4.midX, y: r4.midY)

    // 点按后停够了防抖时长再跨排 56pt：`.smoothDecay` 起滑。换成 `.gatedDecay` 并声称手刚在目标键中心开始移动
    // （若认这个原点，距离为 0、时间也才起手）——九键不读这份状态，判定不变。
    XCTAssertTrue(GlideTyping.startsGlide(
      downKey: down7, down: center7, current: center4, frames: frames,
      timeSinceLastTap: 0.02, elapsedSinceDown: 0.30, thresholdCurve: .smoothDecay
    ))
    XCTAssertTrue(GlideTyping.startsGlide(
      downKey: down7, down: center7, current: center4, frames: frames,
      timeSinceLastTap: 0.02, elapsedSinceDown: 0.30, thresholdCurve: .gatedDecay,
      moveOrigin: center4, elapsedSinceMove: 0
    ))

    // 点按后 5ms 蹭过 22pt：`.smoothDecay` 拦下。换成 `.gatedDecay` 并给出一个远在 200pt 外的原点和 0.5s 的移动时间
    // ——九键同样不读，照样拦下。
    let shortFrom7 = CGPoint(x: r7.midX, y: r7.minY + 6)
    let shortTo4 = CGPoint(x: r4.midX, y: r4.maxY - 9)
    XCTAssertFalse(GlideTyping.startsGlide(
      downKey: down7, down: shortFrom7, current: shortTo4, frames: frames,
      timeSinceLastTap: 0.02, elapsedSinceDown: 0.005, thresholdCurve: .smoothDecay
    ))
    XCTAssertFalse(GlideTyping.startsGlide(
      downKey: down7, down: shortFrom7, current: shortTo4, frames: frames,
      timeSinceLastTap: 0.02, elapsedSinceDown: 0.005, thresholdCurve: .gatedDecay,
      moveOrigin: CGPoint(x: shortTo4.x - 200, y: shortTo4.y), elapsedSinceMove: 0.5
    ))
  }

  func testKeyIndexSkipsHiddenKeysAndGaps() {
    var frames = Self.frames
    XCTAssertEqual(GlideTyping.keyIndex(at: Self.center("q"), in: frames), GlideTyping.letters.firstIndex(of: "q"))
    XCTAssertNil(GlideTyping.keyIndex(at: CGPoint(x: 33, y: 20), in: frames), "q 与 w 之间的键距")
    frames[GlideTyping.letters.firstIndex(of: "q")!] = .null
    XCTAssertNil(GlideTyping.keyIndex(at: Self.center("q", in: Self.frames), in: frames))
  }

  func testNearestKeyIndexSnapsGapTouchesWithinPadding() {
    let frames = Self.frames
    let q = GlideTyping.letters.firstIndex(of: "q")!
    let w = GlideTyping.letters.firstIndex(of: "w")!
    // 落在 q 与 w 之间 6pt 键缝内偏左/偏右，应分别吸附到最近的字母键。
    XCTAssertEqual(GlideTyping.nearestKeyIndex(at: CGPoint(x: 31.5, y: 20), in: frames), q)
    XCTAssertEqual(GlideTyping.nearestKeyIndex(at: CGPoint(x: 34.5, y: 20), in: frames), w)
    // 超出键缝容差（如落到最下方功能行），不吸附。
    XCTAssertNil(GlideTyping.nearestKeyIndex(at: CGPoint(x: 20, y: 170), in: frames))
  }

  func testTrimmedLiftoffHookRemovesShortReverseTailOnly() {
    let clean = Self.stroke("nihao")
    XCTAssertEqual(GlideTyping.trimmedLiftoffHook(clean, frames: Self.frames), clean)

    var hooked = clean
    let last = clean.last!
    let prev = clean[clean.count - 2]
    let dx = last.x - prev.x
    let dy = last.y - prev.y
    let len = max(hypot(dx, dy), 1)
    hooked.append(GlideTyping.Sample(
      x: last.x - (dx / len) * 9,
      y: last.y - (dy / len) * 9,
      milliseconds: last.milliseconds + 10
    ))
    let trimmed = GlideTyping.trimmedLiftoffHook(hooked, frames: Self.frames)
    XCTAssertEqual(trimmed.count, clean.count, "应裁掉末段 10ms 反向短回勾")
    XCTAssertEqual(trimmed.last, clean.last)
  }

  func testRequestWithExternalReadingsEncodesValidReadingsOnly() throws {
    let samples = Self.stroke("nihao")
    let data = try XCTUnwrap(GlideTyping.request(
      frames: Self.frames,
      samples: samples,
      bilingual: true,
      readings: ["nihao", "BAD!", "", "ni"],
      readingScores: [-1.25, -2.0, -3.0, -4.5],
      preview: true,
      englishOnly: true,
      semicolon: CGRect(x: 342, y: 48, width: 30, height: 40),
      landscape: true
    ))
    let json = try decode(data)
    XCTAssertEqual(json["bilingual"] as? Bool, true)
    XCTAssertEqual(json["preview"] as? Bool, true)
    XCTAssertEqual(json["english_only"] as? Bool, true)
    XCTAssertEqual(json["landscape"] as? Bool, true)
    XCTAssertEqual(json["semicolon"] as? [Double], [357.0, 68.0])
    XCTAssertEqual(json["readings"] as? [String], ["nihao", "ni"])
    let scores = try XCTUnwrap(json["reading_scores"] as? [Double])
    XCTAssertEqual(scores.count, 2)
    XCTAssertEqual(scores[0], -1.25, accuracy: 0.001)
    XCTAssertEqual(scores[1], -4.5, accuracy: 0.001)
  }

  func testStartsGlideRecognizesMicrosoftSemicolonFinalKey() {
    let frames = Self.frames
    let lIndex = GlideTyping.letters.firstIndex(of: "l")!
    let lFrame = frames[lIndex]
    let semiFrame = CGRect(x: lFrame.maxX + 6, y: lFrame.minY, width: lFrame.width, height: lFrame.height)
    let down = CGPoint(x: lFrame.midX, y: lFrame.midY)
    let toSemi = CGPoint(x: semiFrame.midX, y: semiFrame.midY)
    XCTAssertFalse(GlideTyping.startsGlide(downKey: lIndex, down: down, current: toSemi, frames: frames))
    XCTAssertTrue(GlideTyping.startsGlide(downKey: lIndex, down: down, current: toSemi, frames: frames, semicolon: semiFrame))
  }

  // MARK: - 请求

  func testBilingualRequestIsExplicitAndDoesNotChangeTheDefaultRequest() throws {
    let samples = Self.stroke("hello")
    let original = try decode(XCTUnwrap(GlideTyping.request(frames: Self.frames, samples: samples)))
    XCTAssertNil(original["bilingual"])
    let mixed = try decode(XCTUnwrap(GlideTyping.request(frames: Self.frames, samples: samples, bilingual: true)))
    XCTAssertEqual(mixed["bilingual"] as? Bool, true)
    XCTAssertEqual(mixed["points"] as? [[Double]], original["points"] as? [[Double]])
  }

  func testDownsamplingKeepsBothEndsWithinTheLimit() {
    let short = Array(0..<10)
    XCTAssertEqual(GlideTyping.downsampled(short, limit: 10), short)
    let long = Array(0..<5_000)
    let kept = GlideTyping.downsampled(long)
    XCTAssertEqual(kept.count, GlideTyping.pointLimit)
    XCTAssertEqual(kept.first, 0)
    XCTAssertEqual(kept.last, 4_999)
    XCTAssertEqual(kept, kept.sorted())
    XCTAssertEqual(Set(kept).count, kept.count, "均匀抽取不会重复取同一个采样")
    XCTAssertEqual(GlideTyping.downsampled(Array(0..<1_025)).count, 1_024)
  }

  func testLiveStrokeBufferIsBoundedBeforeTheRequestIsBuilt() {
    var samples: [GlideTyping.Sample] = []
    for index in 0..<(GlideTyping.sampleBufferLimit * 3) {
      GlideTyping.appendBounded(
        GlideTyping.Sample(x: CGFloat(index), y: 0, milliseconds: Double(index)),
        to: &samples)
    }
    XCTAssertLessThanOrEqual(samples.count, GlideTyping.sampleBufferLimit)
    XCTAssertEqual(samples.first?.x, 0)
    XCTAssertEqual(samples.last?.x, CGFloat(GlideTyping.sampleBufferLimit * 3 - 1))
  }

  func testRequestCarriesTheKeyCentresTheKeySizeAndTheStroke() throws {
    var frames = Self.frames
    // 第二行的键稍宽一些，一个字母键的大小取最小的那个。
    for letter in "asdfghjkl" {
      let index = GlideTyping.letters.firstIndex(of: letter)!
      frames[index].size.width = 33
    }
    let samples = [
      GlideTyping.Sample(x: 10.04, y: 20.06, milliseconds: 0),
      GlideTyping.Sample(x: 50.5, y: 21, milliseconds: 16.4),
      GlideTyping.Sample(x: 88.26, y: 19.74, milliseconds: 40.6),
    ]
    let data = try XCTUnwrap(GlideTyping.request(frames: frames, samples: samples))
    let request = try decode(data)
    XCTAssertEqual(Set(request.keys), ["keys", "key_width", "key_height", "points"], "Engine 拒绝未知字段")
    let keys = try XCTUnwrap(request["keys"] as? [[Double]])
    XCTAssertEqual(keys.count, 26)
    XCTAssertEqual(keys[0], [Double(frames[0].midX), Double(frames[0].midY)], "a 在最前")
    XCTAssertEqual(keys[25], [Double(Self.center("z").x), Double(Self.center("z").y)], "z 在最后")
    XCTAssertEqual(request["key_width"] as? Double, 30)
    XCTAssertEqual(request["key_height"] as? Double, 40)
    let points = try XCTUnwrap(request["points"] as? [[Double]])
    XCTAssertEqual(points, [[10.0, 20.1, 0], [50.5, 21.0, 16], [88.3, 19.7, 41]])
  }

  func testRequestNeedsTheWholeKeyboardAndAStroke() {
    let samples = Self.stroke("nihao")
    XCTAssertNotNil(GlideTyping.request(frames: Self.frames, samples: samples))
    XCTAssertNil(GlideTyping.request(frames: Array(Self.frames.dropLast()), samples: samples))
    var hidden = Self.frames
    hidden[3] = .null
    XCTAssertNil(GlideTyping.request(frames: hidden, samples: samples))
    XCTAssertNil(GlideTyping.request(frames: Self.frames, samples: Array(samples.prefix(1))))
    var broken = samples
    broken[1].x = .nan
    XCTAssertNil(GlideTyping.request(frames: Self.frames, samples: broken))
  }

  func testALongStrokeStaysWithinTheEngineLimits() throws {
    let samples = (0..<6_000).map { index in
      GlideTyping.Sample(x: 9_999.99 - CGFloat(index), y: -9_999.99, milliseconds: Double(index) * 4.17)
    }
    let data = try XCTUnwrap(GlideTyping.request(frames: Self.frames, samples: samples))
    XCTAssertLessThanOrEqual(data.count, GlideTyping.requestByteLimit)
    let points = try XCTUnwrap(try decode(data)["points"] as? [[Double]])
    XCTAssertEqual(points.count, GlideTyping.pointLimit)
    XCTAssertEqual(points.first, [10_000.0, -10_000.0, 0])
    XCTAssertEqual(points.last?[2], (5_999 * 4.17).rounded())
  }

  func testGeometryPreservingDownsamplingKeepsEndpointsCornersLoopsAndDwells() {
    // 1) 不超过上限的笔画原样返回。
    let short = Self.stroke("nihao")
    XCTAssertLessThanOrEqual(short.count, GlideTyping.wirePointLimit)
    XCTAssertEqual(GlideTyping.downsampledPreservingGeometry(short, frames: Self.frames), short)

    // 2) 构造 480 点 240Hz 高密九键轨迹：起手小回环 + 尖角拐点 + 中段 100ms 静止停留 + 末键回环。
    var highRate: [GlideTyping.Sample] = []
    var t: Double = 0
    func push(_ x: CGFloat, _ y: CGFloat, dt: Double = 4.0) {
      highRate.append(GlideTyping.Sample(x: x, y: y, milliseconds: t))
      t += dt
    }
    // 起手在 (100, 50) 附近画一个小回环
    for step in 0..<40 {
      let angle = CGFloat(step) / 40.0 * .pi * 2
      push(100 + cos(angle) * 14, 50 + sin(angle) * 14)
    }
    // 直线滑到尖角 (300, 50)
    for step in 1...120 {
      let frac = CGFloat(step) / 120.0
      push(100 + 200 * frac, 50)
    }
    // 在 (300, 50) 静止停留 100ms（25 帧 × 4ms）
    for step in 0..<25 {
      push(300 + CGFloat(step % 2) * 0.8, 50 + CGFloat((step + 1) % 2) * 0.6)
    }
    // 90° 拐向 (300, 170) 再折向 (120, 170)
    for step in 1...120 {
      push(300, 50 + 120 * CGFloat(step) / 120.0)
    }
    for step in 1...120 {
      push(300 - 180 * CGFloat(step) / 120.0, 170)
    }
    // 末键 (120, 170) 画收尾小回环
    for step in 0..<55 {
      let angle = CGFloat(step) / 55.0 * .pi * 2
      push(120 + cos(angle) * 16, 170 + sin(angle) * 16)
    }
    XCTAssertGreaterThan(highRate.count, 400)

    let reduced = GlideTyping.downsampledPreservingGeometry(highRate, keyWidth: 96, keyHeight: 54)
    XCTAssertLessThanOrEqual(reduced.count, GlideTyping.wirePointLimit)
    XCTAssertGreaterThanOrEqual(reduced.count, 40)
    XCTAssertEqual(reduced.first, highRate.first, "首采样必须严格保留")
    XCTAssertEqual(reduced.last, highRate.last, "末采样必须严格保留")
    for pair in zip(reduced, reduced.dropFirst()) {
      XCTAssertGreaterThanOrEqual(pair.1.milliseconds, pair.0.milliseconds, "时间戳必须单调不倒退")
    }
    // 两个 90° 尖角顶点 (300, 50) 与 (300, 170) 必须近距离保留。
    let nearCorner1 = reduced.contains { hypot($0.x - 300, $0.y - 50) <= 3.0 }
    let nearCorner2 = reduced.contains { hypot($0.x - 300, $0.y - 170) <= 3.0 }
    XCTAssertTrue(nearCorner1, "第一个 90° 拐点应被保形保留")
    XCTAssertTrue(nearCorner2, "第二个 90° 拐点应被保形保留")
    // 中段停留段在 (300, 50) 附近仍保持 >= 80ms 时间跨度。
    let dwellCluster = reduced.filter { hypot($0.x - 300, $0.y - 50) <= 8.0 }
    let dwellSpan = (dwellCluster.last?.milliseconds ?? 0) - (dwellCluster.first?.milliseconds ?? 0)
    XCTAssertGreaterThanOrEqual(dwellSpan, 80, "静止停留段时长跨度不应被降采样抹平")
    // 起手与末键回环邻域仍保有足够点表达往复弧长。
    let startLoopPts = reduced.prefix { hypot($0.x - highRate[0].x, $0.y - highRate[0].y) <= 32 }
    XCTAssertGreaterThanOrEqual(startLoopPts.count, 4, "起手回环点应保留")
    let endLoopPts = reduced.reversed().prefix { hypot($0.x - highRate.last!.x, $0.y - highRate.last!.y) <= 34 }
    XCTAssertGreaterThanOrEqual(endLoopPts.count, 4, "收尾回环点应保留")

    // 3) 极端高频锯齿（顶点数超上限）也必须严格收敛至 `limit` 并保留首尾。
    let zigzag = (0..<600).map { i in
      GlideTyping.Sample(x: CGFloat(i) * 4, y: (i % 2 == 0) ? 0 : 80, milliseconds: Double(i) * 4)
    }
    let capped = GlideTyping.downsampledPreservingGeometry(zigzag, keyWidth: 30, keyHeight: 40, limit: 64)
    XCTAssertEqual(capped.count, 64)
    XCTAssertEqual(capped.first, zigzag.first)
    XCTAssertEqual(capped.last, zigzag.last)
  }

  func testFastRequestFormattingPreservesSignAndFractionalZeroPadding() throws {
    let samples = [
      GlideTyping.Sample(x: -12.34, y: -0.04, milliseconds: 0),
      GlideTyping.Sample(x: 0.06, y: 100.95, milliseconds: 15.6),
    ]
    let data = try XCTUnwrap(GlideTyping.request(
      frames: Self.frames,
      samples: samples,
      readings: ["ni", "hao", "ma"],
      readingScores: [-0.0042, 0.0500, 1.23456]
    ))
    let decoded = try decode(data)
    let points = try XCTUnwrap(decoded["points"] as? [[Double]])
    XCTAssertEqual(points, [[-12.3, 0.0, 0], [0.1, 101.0, 16]])
    let scores = try XCTUnwrap(decoded["reading_scores"] as? [Double])
    XCTAssertEqual(scores.count, 3)
    XCTAssertEqual(scores[0], -0.0042, accuracy: 1e-6)
    XCTAssertEqual(scores[1], 0.05, accuracy: 1e-6)
    XCTAssertEqual(scores[2], 1.2346, accuracy: 1e-6)
  }

  /// 轨迹视图的色带由 `SwipeTrailGeometry` 承担（几何断言在
  /// SwipeTrailGeometryTests）；这里只看视图的生命周期：有采样即算有轨迹，
  /// clear 后归零。
  func testTrailViewTracksGeometryPresence() {
    let trail = GlideTrailView(frame: CGRect(x: 0, y: 0, width: 400, height: 300))
    XCTAssertFalse(trail.hasTrail)
    trail.draw([GlideTyping.Sample(x: 10, y: 10, milliseconds: 0),
                GlideTyping.Sample(x: 60, y: 30, milliseconds: 30),
                GlideTyping.Sample(x: 110, y: 10, milliseconds: 60),
                GlideTyping.Sample(x: 160, y: 40, milliseconds: 90)], color: .red)
    XCTAssertTrue(trail.hasTrail)
    trail.clear()
    XCTAssertFalse(trail.hasTrail)
  }

  /// 回归（轨迹「偶尔丢失」+ 120Hz 沿曲线收尾淡出）：
  /// 抬手淡出在 0.16s 内沿原路径收束并把透明度平滑降至 0；
  /// 无论淡出途中还是淡出完成后开始新一笔，`draw` 必须立刻打断淡出并恢复满不透明度与非空路径。
  func testNewStrokeRevivesTheTrailAfterAFade() throws {
    let trail = GlideTrailView(frame: CGRect(x: 0, y: 0, width: 400, height: 300))
    let shape = try XCTUnwrap(trail.layer.sublayers?.first as? CAShapeLayer)
    let samples = [GlideTyping.Sample(x: 0, y: 0, milliseconds: 0),
                   GlideTyping.Sample(x: 100, y: 0, milliseconds: 100)]
    trail.draw(samples, color: .red)
    XCTAssertTrue(trail.hasTrail)
    XCTAssertNotNil(shape.path)

    let fadeStart = CACurrentMediaTime()
    trail.fadeOut(lowPowerMode: false)
    XCTAssertTrue(trail.isFading, "抬手后进入沿曲线淡出阶段")

    // 推进到淡出中段：尾端应向右（笔尖）收缩，透明度介于 (0, 1)。
    let initialMinX = shape.path?.boundingBoxOfPath.minX ?? -1
    trail.stepDisplayFrame(at: fadeStart + 0.08)
    XCTAssertTrue(trail.isFading)
    XCTAssertGreaterThan(shape.path?.boundingBoxOfPath.minX ?? -1, initialMinX + 20, "淡出中段尾端应沿曲线向笔尖收拢")
    XCTAssertGreaterThan(shape.opacity, 0.1)
    XCTAssertLessThan(shape.opacity, 0.95)

    // 推进至淡出完成：彻底清空路径、透明度归 0、停止显示链路。
    trail.stepDisplayFrame(at: fadeStart + 0.25)
    XCTAssertFalse(trail.isFading)
    XCTAssertFalse(trail.hasTrail)
    XCTAssertNil(shape.path)
    XCTAssertEqual(shape.opacity, 0, accuracy: 0.001)

    // 新一笔必须立即恢复不透明度 1 与可见丝带。
    trail.draw(samples, color: .red)
    XCTAssertFalse(trail.isFading)
    XCTAssertTrue(trail.hasTrail)
    XCTAssertEqual(shape.opacity, 1, accuracy: 0.001, "新的一笔恢复不透明度")
    XCTAssertNotNil(shape.path)
  }

  func testTrailViewAppliesAdaptiveColorClampsPredictionAndCapsLowPowerFadeRate() throws {
    let lightTraits = UITraitCollection(userInterfaceStyle: .light)
    let darkTraits = UITraitCollection(userInterfaceStyle: .dark)

    var lightWhite: CGFloat = 0, lightAlpha: CGFloat = 0
    KeyboardTheme.system.glideTrailColor.resolvedColor(with: lightTraits)
      .getWhite(&lightWhite, alpha: &lightAlpha)
    XCTAssertEqual(lightWhite, 0.68, accuracy: 0.01)
    XCTAssertEqual(lightAlpha, 0.32, accuracy: 0.01)

    var darkWhite: CGFloat = 0, darkAlpha: CGFloat = 0
    KeyboardTheme.system.glideTrailColor.resolvedColor(with: darkTraits)
      .getWhite(&darkWhite, alpha: &darkAlpha)
    XCTAssertEqual(darkWhite, 0.74, accuracy: 0.01)
    XCTAssertEqual(darkAlpha, 0.42, accuracy: 0.01)

    let alwaysDarkTheme = KeyboardTheme(id: "night", palette: nil, appearance: nil, design: nil)
    var nightWhite: CGFloat = 0, nightAlpha: CGFloat = 0
    alwaysDarkTheme.glideTrailColor.resolvedColor(with: lightTraits)
      .getWhite(&nightWhite, alpha: &nightAlpha)
    XCTAssertEqual(nightWhite, 0.74, accuracy: 0.01, "固定深色皮肤在浅色系统外观下仍使用深色轨迹色")
    XCTAssertEqual(nightAlpha, 0.42, accuracy: 0.01)

    let trail = GlideTrailView(frame: CGRect(x: 0, y: 0, width: 400, height: 300))
    trail.overrideUserInterfaceStyle = .light
    let shape = try XCTUnwrap(trail.layer.sublayers?.first as? CAShapeLayer)
    let samples = [
      GlideTyping.Sample(x: 20, y: 80, milliseconds: 0),
      GlideTyping.Sample(x: 60, y: 80, milliseconds: 16),
      GlideTyping.Sample(x: 100, y: 80, milliseconds: 32)
    ]
    // 预测点故意大幅过冲到 x=180（+80pt），应被裁剪到 100 + maxPredictedLead（118pt）。
    trail.draw(samples, predicted: [CGPoint(x: 180, y: 80)], color: KeyboardTheme.system.glideTrailColor)
    XCTAssertEqual(trail.geometry.points.last?.x ?? 0, 100 + SwipeTrailGeometry.maxPredictedLead, accuracy: 0.5)
    let fillColor = try XCTUnwrap(shape.fillColor.map(UIColor.init(cgColor:)))
    var appliedWhite: CGFloat = 0, appliedAlpha: CGFloat = 0
    fillColor.getWhite(&appliedWhite, alpha: &appliedAlpha)
    XCTAssertEqual(appliedWhite, 0.68, accuracy: 0.01)
    XCTAssertEqual(appliedAlpha, 0.32, accuracy: 0.01)

    // 手指停驻推进 195ms（超过 210ms 寿命减去末点 32ms）：尾端应随时间平滑向笔尖移动，而非原地僵死。
    let startMinX = shape.path?.boundingBoxOfPath.minX ?? -1
    trail.stepDisplayFrame(at: CACurrentMediaTime() + 0.195)
    XCTAssertGreaterThan(shape.path?.boundingBoxOfPath.minX ?? -1, startMinX + 5, "停驻期间尾端应按时间连续前移")

    // 低电量模式限制 15–30Hz；常态锁定 ProMotion 80–120Hz。
    trail.draw(samples, color: KeyboardTheme.system.glideTrailColor)
    trail.fadeOut(lowPowerMode: true)
    XCTAssertEqual(trail.activePreferredFrameRateRange.minimum, 15)
    XCTAssertEqual(trail.activePreferredFrameRateRange.maximum, 30)
    XCTAssertEqual(trail.activePreferredFrameRateRange.preferred, 30)

    trail.draw(samples, color: KeyboardTheme.system.glideTrailColor)
    trail.fadeOut(lowPowerMode: false)
    XCTAssertEqual(trail.activePreferredFrameRateRange.minimum, 80)
    XCTAssertEqual(trail.activePreferredFrameRateRange.maximum, 120)
    XCTAssertEqual(trail.activePreferredFrameRateRange.preferred, 120)

    // clear 立即停止淡出并归零。
    trail.clear()
    XCTAssertFalse(trail.isFading)
    XCTAssertFalse(trail.hasTrail)
    XCTAssertFalse(trail.isDisplayLinkRunning)
  }

  // MARK: - 会话

  func testQuanpinGlideAndWubiRefusalUseTheActualEngineScheme() throws {
    let state = FileManager.default.temporaryDirectory
      .appendingPathComponent("msime-glide-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: state) }
    // 每次用新的状态目录，不会从共享容器捡到以前下载的五笔码表。
    let resources = try XCTUnwrap(Bundle.main.resourceURL).appendingPathComponent("EngineResources", isDirectory: true)
    let hasBundledWubi = FileManager.default.fileExists(
      atPath: resources.appendingPathComponent("msime-wubi.db").path)
    let bridge = MetasequoiaInputSessionBridge(resources: resources, stateRoot: state)
    _ = bridge.switch(toShuangpin: false)
    let quanpin: UInt64 = 0
    let wubi: UInt64 = 2
    XCTAssertEqual(try bridge.activeEngineSchemeCode(), quanpin)
    let request = try XCTUnwrap(GlideTyping.request(frames: Self.frames, samples: Self.stroke("nihao")))
    let typed = bridge.glide(request)
    XCTAssertTrue(typed.isHandled, String(describing: typed.diagnosticText))
    XCTAssertEqual(typed.editingText, "nihao")
    XCTAssertFalse(typed.candidates.isEmpty)
    _ = bridge.cancel()

    XCTAssertFalse(bridge.glide(Data("{}".utf8)).isHandled, "Engine 拒绝不完整的请求")
    XCTAssertFalse(bridge.glide(Data()).isHandled)

    let switchResult = bridge.switchToWubi()
    let active = try bridge.activeEngineSchemeCode()
    if hasBundledWubi {
      XCTAssertNil(switchResult.diagnosticText)
      XCTAssertEqual(active, wubi, "必须真的切进五笔，才能检验五笔拒收滑行")
      let refused = bridge.glide(request)
      XCTAssertFalse(refused.isHandled)
      XCTAssertTrue(refused.editingText.isEmpty)
      XCTAssertNil(refused.commitText)
      XCTAssertEqual(try bridge.activeEngineSchemeCode(), wubi)
    } else {
      // iOS 评测/瘦包可以不带五笔。此时要验证真实的全拼回退，而不是把它误当成五笔。
      XCTAssertEqual(active, quanpin)
      let fallback = bridge.glide(request)
      XCTAssertTrue(fallback.isHandled)
      XCTAssertEqual(fallback.editingText, typed.editingText)
      XCTAssertEqual(fallback.candidates, typed.candidates)
    }
  }

  // MARK: - 键盘

  private func nodes(_ view: UIView) -> [UIView] { [view] + view.subviews.flatMap(nodes) }

  private func keyboard(_ scheme: ChineseInputScheme, glide: Bool) -> KeyboardViewController {
    InputSchemePreference.scheme = scheme
    KeyboardLayoutPreference.glideTyping = glide
    let controller = KeyboardViewController()
    controller.loadViewIfNeeded()
    controller.view.frame = CGRect(x: 0, y: 0, width: 390, height: KeyboardViewController.defaultKeyboardHeight)
    controller.viewWillAppear(false)
    // 本精简版只提供全拼 26 键与 9 键，`InputSchemePreference.scheme` 会把未提供的方案回退到第一个启用项。
    // 这些断言仍要验证控制器在各方案下的滑行武装判断，所以未进入目标方案时直接切换控制器并应用该方案。
    if controller.inputScheme != scheme {
      controller.inputScheme = scheme
      _ = controller.applyInputScheme()
      controller.updateSchemeButton()
      controller.updateLanguageModeButton()
    }
    controller.view.layoutIfNeeded()
    XCTAssertEqual(controller.inputScheme, scheme, "测试键盘必须实际进入 \(scheme.rawValue) 方案")
    return controller
  }

  private func keyArea(_ controller: KeyboardViewController) throws -> KeyAreaStackView {
    try XCTUnwrap(nodes(controller.view).first { $0 is KeyAreaStackView } as? KeyAreaStackView)
  }

  private func gesture(_ controller: KeyboardViewController) throws -> GlideTypingGestureRecognizer {
    try XCTUnwrap(try keyArea(controller).gestureRecognizers?.first { $0 is GlideTypingGestureRecognizer }
      as? GlideTypingGestureRecognizer)
  }

  func testTheSettingIsOffByDefault() {
    KeyboardLayoutPreference.defaults.removeObject(forKey: KeyboardLayoutPreference.glideTypingKey)
    XCTAssertEqual(KeyboardLayoutPreference.glideTypingKey, "keyboard.gesture.glide")
    XCTAssertFalse(KeyboardLayoutPreference.glideTyping)
    KeyboardLayoutPreference.glideTyping = true
    XCTAssertEqual(KeyboardLayoutPreference.defaults.object(forKey: KeyboardLayoutPreference.glideTypingKey) as? Bool, true)
  }

  func testGlideIsArmedOnlyOnTheQuanpinLettersWithTheSettingOn() throws {
    let previous = InputSchemePreference.scheme
    defer { InputSchemePreference.scheme = previous }
    XCTAssertTrue(try gesture(keyboard(.quanpin, glide: true)).isArmed())
    XCTAssertFalse(try gesture(keyboard(.quanpin, glide: false)).isArmed(), "默认关")
    XCTAssertTrue(try gesture(keyboard(.nineKey, glide: true)).isArmed(), "拼音九键开滑行后同样武装")
    XCTAssertFalse(try gesture(keyboard(.nineKey, glide: false)).isArmed())
    XCTAssertTrue(try gesture(keyboard(.shuangpin, glide: true)).isArmed(), "26 键双拼开滑行后武装")
    XCTAssertFalse(try gesture(keyboard(.shuangpin, glide: false)).isArmed())
    XCTAssertTrue(try gesture(keyboard(.microsoft, glide: true)).isArmed(), "微软双拼（含 `;`）开滑行后武装")
    XCTAssertFalse(try gesture(keyboard(.korean, glide: true)).isArmed(), "韩文键帽")
    XCTAssertFalse(try gesture(keyboard(.wubi, glide: true)).isArmed(), "五笔不武装")

    // 切到 123 符号层后不滑行。
    let symbols = keyboard(.quanpin, glide: true)
    try XCTUnwrap(nodes(symbols.view).first { $0.accessibilityIdentifier == "layoutToggleButton" } as? UIButton)
      .sendActions(for: .primaryActionTriggered)
    XCTAssertFalse(try gesture(symbols).isArmed())
    // 纯英文 26 键模式开滑行后同样武装，关滑行时不武装；切回中文照常武装。
    let english = keyboard(.quanpin, glide: true)
    let language = try XCTUnwrap(nodes(english.view).first { $0.accessibilityIdentifier == "bottomLanguageKey" } as? UIButton)
    language.sendActions(for: .primaryActionTriggered)
    XCTAssertTrue(try gesture(english).isArmed(), "纯英文 26 键模式应武装滑行")
    language.sendActions(for: .primaryActionTriggered)
    XCTAssertTrue(try gesture(english).isArmed())

    let englishOff = keyboard(.quanpin, glide: false)
    try XCTUnwrap(nodes(englishOff.view).first { $0.accessibilityIdentifier == "bottomLanguageKey" } as? UIButton)
      .sendActions(for: .primaryActionTriggered)
    XCTAssertFalse(try gesture(englishOff).isArmed())
  }

  func testShuangpinAndPureEnglishGlideTypeThroughTheKeyboard() throws {
    let document = Document()
    let selector = #selector(getter: UIInputViewController.textDocumentProxy)
    let inherited = try XCTUnwrap(class_getInstanceMethod(UIInputViewController.self, selector))
    let original = method_getImplementation(inherited)
    let block: @convention(block) (AnyObject) -> AnyObject = { _ in document }
    let replacement = imp_implementationWithBlock(block)
    if !class_addMethod(KeyboardViewController.self, selector, replacement, method_getTypeEncoding(inherited)) {
      method_setImplementation(try XCTUnwrap(class_getInstanceMethod(KeyboardViewController.self, selector)), replacement)
    }
    defer {
      if let own = class_getInstanceMethod(KeyboardViewController.self, selector) { method_setImplementation(own, original) }
      imp_removeBlock(replacement)
    }
    let previous = InputSchemePreference.scheme
    defer { InputSchemePreference.scheme = previous }

    // 1. 小鹤双拼 26 键滑行 `nihc` → 组出双拼并出现「你好」。
    let spController = keyboard(.shuangpin, glide: true)
    let spGlide = try gesture(spController)
    let spFrames = spGlide.keyFrames()
    XCTAssertTrue(spGlide.isArmed())
    spGlide.onEnded(Self.stroke("nihc", in: spFrames), spFrames)
    let spPreedit = try XCTUnwrap(nodes(spController.view).first { $0.accessibilityIdentifier == "preeditButton" } as? UIButton)
    XCTAssertFalse((spPreedit.accessibilityValue ?? "").isEmpty, "双拼滑行应形成组字")
    spController.viewDidDisappear(false)
    document.editor.unmarkText()
    document.editor.text = ""
    document.inserted = []

    // 2. 纯英文 26 键模式连续滑行 `hello`、`world`：自动补词间空格，且立即轻点退格一次撤回刚滑出的整词。
    let enController = keyboard(.quanpin, glide: true)
    defer { enController.viewDidDisappear(false) }
    let langButton = try XCTUnwrap(nodes(enController.view).first { $0.accessibilityIdentifier == "bottomLanguageKey" } as? UIButton)
    langButton.sendActions(for: .primaryActionTriggered)
    let enGlide = try gesture(enController)
    let enFrames = enGlide.keyFrames()
    XCTAssertTrue(enGlide.isArmed())
    enGlide.onEnded(Self.stroke("hello", in: enFrames), enFrames)
    XCTAssertEqual(document.editor.text?.lowercased(), "hello")
    enGlide.onEnded(Self.stroke("world", in: enFrames), enFrames)
    XCTAssertEqual(document.editor.text?.lowercased(), "hello world")
    let backspace = try XCTUnwrap(nodes(enController.view).first { $0.accessibilityLabel == "删除" } as? UIButton)
    backspace.sendActions(for: .touchUpInside)
    XCTAssertEqual(document.editor.text?.lowercased(), "hello", "英文滑后立即退格应一次撤掉整词与自动前置空格")

    // 3. 验证 Rust `msime_client_glide_calibration_offsets` C ABI 在 iOS 桥接层可安全读写。
    let freshOffsets = enController.currentGlideCalibrationOffsets(landscape: true)
    XCTAssertNil(freshOffsets, "未累积横屏滑行校准样本时应返回 nil")
  }

  func testChineseGlideDeliveryPreservesNextStrokePreview() async throws {
    let previous = InputSchemePreference.scheme
    defer { InputSchemePreference.scheme = previous }
    let controller = keyboard(.quanpin, glide: true)
    defer { controller.viewWillDisappear(false); controller.viewDidDisappear(false) }
    if !controller.isChineseMode { controller.toggleInputMode(rememberChoice: false) }
    controller.asynchronousInputEnabled = true
    let frames = try gesture(controller).keyFrames()
    XCTAssertEqual(frames.count, 26)
    // 与第二笔起滑共用主线程轮次，让第一笔的异步结果在第二笔预览出现后交付。
    controller.fallbackGlideToSession(Self.stroke("nihao", in: frames), frames: frames)
    XCTAssertTrue(controller.hasPendingAsynchronousInput)
    controller.glideActive = true
    controller.beginGlideLivePreview()
    let generation = controller.glideLivePreviewCoalescer.generation
    controller.scheduleGlideLivePreview(samples: Self.stroke("shijie", in: frames), frames: frames)
    let preview = try XCTUnwrap(controller.activeGlideLivePreview)
    let drained = expectation(description: "首笔结果已交付")
    MSIMEInputThread.shared.async { DispatchQueue.main.async { drained.fulfill() } }
    await fulfillment(of: [drained], timeout: 10)
    XCTAssertFalse(controller.hasPendingAsynchronousInput)
    XCTAssertTrue(controller.hasComposition)
    XCTAssertEqual(controller.activeGlideLivePreview, preview)
    XCTAssertEqual(controller.glideLivePreviewCoalescer.generation, generation)
    XCTAssertTrue(controller.glideLivePreviewCanQuerySession)
    controller.endGlide()
    XCTAssertNil(controller.activeGlideLivePreview)
  }

  func testAsyncEnglishGlideDropsOldFieldDeliveryAndKeepsSameFieldStrokes() async throws {
    let first = Document()
    let second = Document()
    second.editor.text = "保留🙂"
    var focusedDocument = first
    let selector = #selector(getter: UIInputViewController.textDocumentProxy)
    let inherited = try XCTUnwrap(class_getInstanceMethod(UIInputViewController.self, selector))
    let original = method_getImplementation(inherited)
    let block: @convention(block) (AnyObject) -> AnyObject = { _ in focusedDocument }
    let replacement = imp_implementationWithBlock(block)
    if !class_addMethod(KeyboardViewController.self, selector, replacement, method_getTypeEncoding(inherited)) {
      method_setImplementation(try XCTUnwrap(class_getInstanceMethod(KeyboardViewController.self, selector)), replacement)
    }
    defer {
      if let own = class_getInstanceMethod(KeyboardViewController.self, selector) { method_setImplementation(own, original) }
      imp_removeBlock(replacement)
    }
    let previous = InputSchemePreference.scheme
    defer { InputSchemePreference.scheme = previous }
    let controller = keyboard(.quanpin, glide: true)
    defer { controller.viewWillDisappear(false); controller.viewDidDisappear(false) }
    if controller.isChineseMode { controller.toggleInputMode(rememberChoice: false) }
    controller.asynchronousInputEnabled = true
    let glide = try gesture(controller)
    let frames = glide.keyFrames()
    XCTAssertTrue(glide.isArmed())

    func drainDecodeQueue() async {
      let drained = expectation(description: "输入线程和主队列已交付之前的滑行结果")
      MSIMEInputThread.shared.async { DispatchQueue.main.async { drained.fulfill() } }
      await fulfillment(of: [drained], timeout: 10)
    }

    glide.onEnded(Self.stroke("hello", in: frames), frames)
    // 保持在同一主队列轮次，模拟宿主已换框而 UIKit 通知尚未到达。
    focusedDocument = second
    await drainDecodeQueue()
    XCTAssertEqual(first.inserted, [])
    XCTAssertEqual(second.inserted, [])
    XCTAssertEqual(second.editor.text, "保留🙂")

    second.editor.text = ""
    second.inserted = []
    glide.onEnded(Self.stroke("hello", in: frames), frames)
    glide.onEnded(Self.stroke("world", in: frames), frames)
    await drainDecodeQueue()
    XCTAssertEqual(second.inserted.count, 2)
    XCTAssertEqual(second.editor.text?.lowercased(), "hello world")
  }

  func testTheKeyboardMapsItsLetterKeysAndTypesTheStrokeOnLift() throws {
    let previous = InputSchemePreference.scheme
    defer { InputSchemePreference.scheme = previous }
    let controller = keyboard(.quanpin, glide: true)
    let area = try keyArea(controller)
    let glide = try gesture(controller)
    let frames = glide.keyFrames()
    XCTAssertEqual(frames.count, 26)
    XCTAssertFalse(frames.contains { $0.isEmpty })
    // 每个字母键都认得出来，`;` 和其他键不算字母键。
    for (index, letter) in GlideTyping.letters.enumerated() {
      let key = try XCTUnwrap(nodes(controller.view).first { $0.accessibilityLabel == "字母 \(letter.uppercased())" })
      XCTAssertEqual(glide.letterIndex(key), index, "\(letter)")
      XCTAssertEqual(KeyAreaStackView.layoutFrame(of: key, in: area), frames[index])
    }
    let space = try XCTUnwrap(nodes(controller.view).first { $0.accessibilityIdentifier == "spaceKey" })
    XCTAssertNil(glide.letterIndex(space))
    XCTAssertTrue(nodes(controller.view).contains { $0 is GlideTrailView })

    // 抬手：这一笔经会话变成全拼组字。
    glide.onEnded(Self.stroke("nihao", in: frames), frames)
    let preedit = try XCTUnwrap(nodes(controller.view).first { $0.accessibilityIdentifier == "preeditButton" } as? UIButton)
    XCTAssertEqual(preedit.accessibilityValue?.filter(\.isLetter), "nihao")
  }

  func testTheBilingualSettingRoutesAnEnglishStrokeThroughTheChineseKeyboard() throws {
    let previous = InputSchemePreference.scheme
    defer { InputSchemePreference.scheme = previous }
    KeyboardLayoutPreference.bilingualGlide = true
    let controller = keyboard(.quanpin, glide: true)
    let glide = try gesture(controller)
    let frames = glide.keyFrames()
    XCTAssertTrue(glide.isArmed())
    glide.onEnded(Self.stroke("hello", in: frames), frames)
    let preedit = try XCTUnwrap(nodes(controller.view).first { $0.accessibilityIdentifier == "preeditButton" } as? UIButton)
    XCTAssertEqual(preedit.accessibilityValue?.filter(\.isLetter).lowercased(), "hello")
  }

  func testConsecutiveBilingualChineseStrokesKeepTheWholeComposition() throws {
    let previous = InputSchemePreference.scheme
    defer { InputSchemePreference.scheme = previous }
    KeyboardLayoutPreference.bilingualGlide = true
    let controller = keyboard(.quanpin, glide: true)
    let glide = try gesture(controller)
    let frames = glide.keyFrames()
    glide.onEnded(Self.stroke("nihao", in: frames), frames)
    glide.onEnded(Self.stroke("shijie", in: frames), frames)
    let preedit = try XCTUnwrap(nodes(controller.view).first { $0.accessibilityIdentifier == "preeditButton" } as? UIButton)
    XCTAssertEqual(preedit.accessibilityValue?.filter(\.isLetter).lowercased(), "nihaoshijie")
  }

  /// 记录正式渲染器对文档的写入；组字标记不算已提交文本，取消标记时留下的文字（「改标记再取消标记」的上屏）才算。
  private final class Document: NSObject, UITextDocumentProxy {
    let editor = UITextView()
    var inserted: [String] = []
    private var marked = ""
    var documentIdentifier = UUID()
    var documentInputMode: UITextInputMode? { editor.textInputMode }
    var hasText: Bool { editor.hasText }
    var documentContextBeforeInput: String? { editor.text }
    var documentContextAfterInput: String? { "" }
    var selectedText: String? { nil }
    func insertText(_ text: String) { marked = ""; inserted.append(text); editor.insertText(text) }
    func deleteBackward() { editor.deleteBackward() }
    func setMarkedText(_ text: String, selectedRange: NSRange) {
      marked = text
      editor.setMarkedText(text, selectedRange: selectedRange)
    }
    func unmarkText() {
      if !marked.isEmpty { inserted.append(marked) }
      marked = ""
      editor.unmarkText()
    }
    func adjustTextPosition(byCharacterOffset offset: Int) {}
  }

  func testOnlyExplicitSelectionWritesBilingualGlidesIntoTheDocument() throws {
    let document = Document()
    let selector = #selector(getter: UIInputViewController.textDocumentProxy)
    let inherited = try XCTUnwrap(class_getInstanceMethod(UIInputViewController.self, selector))
    let original = method_getImplementation(inherited)
    let block: @convention(block) (AnyObject) -> AnyObject = { _ in document }
    let replacement = imp_implementationWithBlock(block)
    if !class_addMethod(KeyboardViewController.self, selector, replacement, method_getTypeEncoding(inherited)) {
      method_setImplementation(try XCTUnwrap(class_getInstanceMethod(KeyboardViewController.self, selector)), replacement)
    }
    defer {
      if let own = class_getInstanceMethod(KeyboardViewController.self, selector) { method_setImplementation(own, original) }
      imp_removeBlock(replacement)
    }
    let previous = InputSchemePreference.scheme
    defer { InputSchemePreference.scheme = previous }
    KeyboardLayoutPreference.bilingualGlide = true
    let controller = keyboard(.quanpin, glide: true)
    defer { controller.viewDidDisappear(false) }
    let glide = try gesture(controller)
    let frames = glide.keyFrames()
    for selection in ["candidate-1", "spaceKey", "returnKey"] {
      for words in [["nihao", "shijie"], ["nihao", "hello"], ["hello", "nihao"], ["hello", "world"]] {
        document.inserted = []
        for spelling in words {
          glide.onEnded(Self.stroke(spelling, in: frames), frames)
          XCTAssertTrue(document.inserted.isEmpty, "下一笔不能写入上一笔的首选")
        }
        let preedit = try XCTUnwrap(nodes(controller.view).first { $0.accessibilityIdentifier == "preeditButton" } as? UIButton)
        try XCTUnwrap(nodes(controller.view).first { $0.accessibilityIdentifier == selection } as? UIButton)
          .sendActions(for: .primaryActionTriggered)
        XCTAssertEqual(document.inserted.count, 1)
        let committed = try XCTUnwrap(document.inserted.first)
        XCTAssertFalse(committed.isEmpty)
        XCTAssertFalse(committed.contains("\n"), "确认候选不能顺带换行")
        XCTAssertTrue(preedit.accessibilityValue?.isEmpty ?? true, "明确确认后清除组字")
      }
    }
  }

  func testBilingualEnglishCandidatesHideRedundantEnglishCaptions() throws {
    setCandidateGloss(true)
    let previous = InputSchemePreference.scheme
    let primary = CandidateTranslationPreference.primaryIndex
    defer { InputSchemePreference.scheme = previous; CandidateTranslationPreference.primaryIndex = primary }
    CandidateTranslationPreference.primaryIndex = 0
    KeyboardLayoutPreference.bilingualGlide = true
    let controller = keyboard(.quanpin, glide: true)
    defer { controller.viewDidDisappear(false) }
    controller.render(MetasequoiaInputSnapshot(
      isHandled: true, preedit: "hello", candidates: ["hello", "你好"],
      candidateGlosses: ["greeting; hello", "hello"], candidateAnnotations: ["hello", ""],
      candidateSources: [0, 0], candidatePageCount: 1, editingText: "hello", caretPosition: 5))
    controller.view.layoutIfNeeded()
    let english = try XCTUnwrap(nodes(controller.view).first { $0.accessibilityIdentifier == "candidate-1" } as? UIButton)
    let chinese = try XCTUnwrap(nodes(controller.view).first { $0.accessibilityIdentifier == "candidate-2" } as? UIButton)
    XCTAssertFalse(english.accessibilityLabel?.contains("还需输入 hello") == true)
    XCTAssertFalse(english.accessibilityLabel?.contains("释义 greeting") == true)
    XCTAssertTrue(chinese.accessibilityLabel?.contains("释义 hello") == true)
  }

  func testBilingualEnglishCandidatesKeepUsefulChineseMeaningsWithoutSpellingHints() throws {
    setCandidateGloss(true)
    let previous = InputSchemePreference.scheme
    let primary = CandidateTranslationPreference.primaryIndex
    defer { InputSchemePreference.scheme = previous; CandidateTranslationPreference.primaryIndex = primary }
    CandidateTranslationPreference.primaryIndex = 0
    KeyboardLayoutPreference.bilingualGlide = true
    let controller = keyboard(.quanpin, glide: true)
    defer { controller.viewDidDisappear(false) }
    controller.render(MetasequoiaInputSnapshot(
      isHandled: true, preedit: "helo", candidates: ["hello"],
      candidateGlosses: ["嘿；喂"], candidateAnnotations: ["helo"], candidateSources: [0],
      candidatePageCount: 1, editingText: "helo", caretPosition: 4))
    let english = try XCTUnwrap(nodes(controller.view).first { $0.accessibilityIdentifier == "candidate-1" } as? UIButton)
    XCTAssertTrue(english.accessibilityLabel?.contains("释义 嘿；喂") == true)
    XCTAssertFalse(english.accessibilityLabel?.contains("还需输入 helo") == true)
  }

  func testBilingualCaptionFilteringPreservesOtherTargetsAndOrdinaryTyping() {
    XCTAssertNil(BilingualCandidateCaptionPolicy.gloss("greeting", candidate: "hello", target: "EN", enabled: true))
    XCTAssertEqual(BilingualCandidateCaptionPolicy.gloss("bonjour", candidate: "hello", target: "FR", enabled: true), "bonjour")
    XCTAssertEqual(BilingualCandidateCaptionPolicy.gloss("greeting", candidate: "hello", target: "EN", enabled: false), "greeting")
    XCTAssertEqual(BilingualCandidateCaptionPolicy.annotation("hello'world", candidate: "hello world", enabled: true), "")
    XCTAssertEqual(BilingualCandidateCaptionPolicy.annotation("helo", candidate: "hello", enabled: true), "")
    XCTAssertEqual(BilingualCandidateCaptionPolicy.annotation("helo", candidate: "hello", enabled: false), "helo")
  }

  func testEveryBilingualEnglishAlternativeHidesTheDecodedSpelling() throws {
    setCandidateGloss(true)
    let previous = InputSchemePreference.scheme
    defer { InputSchemePreference.scheme = previous }
    KeyboardLayoutPreference.bilingualGlide = true
    let controller = keyboard(.quanpin, glide: true)
    defer { controller.viewDidDisappear(false) }
    for (spelling, words) in [
      ("test", ["test", "rest", "teat"]),
      ("transmission", ["translations", "transmissions", "transmission"])
    ] {
      controller.render(MetasequoiaInputSnapshot(
        isHandled: true, preedit: spelling, candidates: words + ["你好"],
        candidateGlosses: ["检验", "样例释义", "另一释义", "hello"],
        candidateAnnotations: Array(repeating: spelling, count: words.count) + ["nihao"],
        candidateSources: [0, 0, 0, 0], candidatePageCount: 1,
        editingText: spelling, caretPosition: spelling.count))
      controller.view.layoutIfNeeded()
      for index in words.indices {
        let chip = try XCTUnwrap(nodes(controller.view).first { $0.accessibilityIdentifier == "candidate-\(index + 1)" } as? UIButton)
        XCTAssertFalse(chip.accessibilityLabel?.contains("还需输入") == true, "第 \(index + 1) 个英文候选仍带了解码拼写")
        XCTAssertTrue(chip.accessibilityLabel?.contains("释义") == true)
        if spelling == "test", let title = chip.configuration?.attributedTitle {
          let attributed = NSAttributedString(title)
          let font = try XCTUnwrap(attributed.attribute(.font, at: 0, effectiveRange: nil) as? UIFont)
          let insets = chip.configuration?.contentInsets ?? .zero
          let minimum = (words[index] as NSString).size(withAttributes: [.font: font]).width + insets.leading + insets.trailing
          XCTAssertGreaterThanOrEqual(chip.bounds.width, minimum - 0.5, "短英文标题不能压成逐字母换行")
        }
      }
      let chinese = try XCTUnwrap(nodes(controller.view).first { $0.accessibilityIdentifier == "candidate-4" } as? UIButton)
      XCTAssertTrue(chinese.accessibilityLabel?.contains("还需输入 nihao") == true)
      XCTAssertTrue(chinese.accessibilityLabel?.contains("释义 hello") == true)
    }
  }

  func testNewFingersHitTheKeyAreaItselfWhileAGlideRuns() throws {
    let previous = InputSchemePreference.scheme
    defer { InputSchemePreference.scheme = previous }
    let controller = keyboard(.quanpin, glide: true)
    let area = try keyArea(controller)
    let glide = try gesture(controller)
    let q = try XCTUnwrap(nodes(controller.view).first { $0.accessibilityLabel == "字母 Q" })
    let point = q.convert(CGPoint(x: q.bounds.midX, y: q.bounds.midY), to: controller.view)
    XCTAssertTrue(controller.view.hitTest(point, with: nil) === q)
    glide.onBegan()
    XCTAssertTrue(area.suppressesKeyHits)
    XCTAssertTrue(controller.view.hitTest(point, with: nil) === area, "滑行中落下的手指不按任何键")
    glide.onCancelled()
    XCTAssertFalse(area.suppressesKeyHits)
    XCTAssertTrue(controller.view.hitTest(point, with: nil) === q)
  }

  func testNineKeyGlideFramesAndArming() throws {
    let previousScheme = InputSchemePreference.scheme
    let previousStyle = TouchKeyLayoutStyle.mirrored
    defer {
      InputSchemePreference.scheme = previousScheme
      TouchKeyLayoutStyle.mirrored = previousStyle
    }

    // 校验 2–9 矩形到 26 槽坐标的映射及跨键起滑判定。
    var digitRects: [Int: CGRect] = [:]
    for digit in 2...9 {
      let row = (digit - 1) / 3
      let col = (digit - 1) % 3
      digitRects[digit] = CGRect(x: CGFloat(col) * 86, y: CGFloat(row) * 56, width: 80, height: 49)
    }
    let frames = GlideTyping.nineKeyFrames(from: digitRects)
    XCTAssertEqual(frames.count, 26)
    XCTAssertEqual(frames[0], digitRects[2])
    XCTAssertEqual(frames[12], digitRects[6])
    XCTAssertEqual(frames[25], digitRects[9])
    let downKey = try XCTUnwrap(GlideTyping.nineKeyRepresentativeIndex(forDigit: 7))
    let from7 = CGPoint(x: digitRects[7]!.midX, y: digitRects[7]!.midY)
    let to4 = CGPoint(x: digitRects[4]!.midX, y: digitRects[4]!.midY)
    XCTAssertTrue(GlideTyping.startsGlide(downKey: downKey, down: from7, current: to4, frames: frames))

    // 九键短距竖滑（从 7 上半部向上滑入 4 下半部，总位移 ~22pt < 键宽*0.4=32pt 但 >= 键高*0.4=19.6pt）也应顺滑起滑。
    let shortFrom7 = CGPoint(x: digitRects[7]!.midX, y: digitRects[7]!.minY + 6)
    let shortTo4 = CGPoint(x: digitRects[4]!.midX, y: digitRects[4]!.maxY - 9)
    XCTAssertTrue(GlideTyping.startsGlide(downKey: downKey, down: shortFrom7, current: shortTo4, frames: frames))

    // 九键键序兜底预览应显示数字路径（`742`）而非首字母乱码（`pga`）。
    XCTAssertTrue(GlideTyping.isNineKeyFrames(frames))
    let nineKeySamples = [
      GlideTyping.Sample(x: digitRects[7]!.midX, y: digitRects[7]!.midY, milliseconds: 0),
      GlideTyping.Sample(x: digitRects[4]!.midX, y: digitRects[4]!.midY, milliseconds: 40),
      GlideTyping.Sample(x: digitRects[2]!.midX, y: digitRects[2]!.midY, milliseconds: 80),
    ]
    XCTAssertEqual(GlideLivePreviewPolicy.keyPathPreview(samples: nineKeySamples, frames: frames), "742")

    // 真键盘在标准九键下武装滑行，26 槽坐标有效，且九键上滑输数字自动让位。
    TouchKeyLayoutStyle.mirrored = TouchKeyLayoutStyle(nineKey: .standard)
    let controller = keyboard(.nineKey, glide: true)
    let glide = try gesture(controller)
    XCTAssertTrue(glide.isArmed())
    XCTAssertEqual(glide.keyFrames().count, 26)
    XCTAssertEqual(controller.activeNineKeySwipeDigits, .off)
  }

  func testNineKeyGlideAntiMisfireAndShortVerticalHookTrimming() throws {
    var digitRects: [Int: CGRect] = [:]
    for digit in 2...9 {
      let row = (digit - 1) / 3
      let col = (digit - 1) % 3
      digitRects[digit] = CGRect(x: CGFloat(col) * 86, y: CGFloat(row) * 56, width: 80, height: 49)
    }
    let frames = GlideTyping.nineKeyFrames(from: digitRects)
    let down7 = try XCTUnwrap(GlideTyping.nineKeyRepresentativeIndex(forDigit: 7))
    let r7 = try XCTUnwrap(digitRects[7])
    let r4 = try XCTUnwrap(digitRects[4])

    // 1. 浅边缘 2pt 蹭入邻键应被内缩拦下，避免快打误起滑行。
    let downNearTop7 = CGPoint(x: r7.midX, y: r7.minY + 14)
    let grazeBottom4 = CGPoint(x: r4.midX, y: r4.maxY - 2)
    XCTAssertFalse(GlideTyping.startsGlide(downKey: down7, down: downNearTop7, current: grazeBottom4, frames: frames))

    // 2. 连打节律（rapidTyping）与键缝起手（startedInGap）提高门槛，22pt 微滑不误触；蓄意跨入中心（56pt）照常起滑。
    let shortFrom7 = CGPoint(x: r7.midX, y: r7.minY + 6)
    let shortTo4 = CGPoint(x: r4.midX, y: r4.maxY - 9) // ~22pt
    XCTAssertFalse(GlideTyping.startsGlide(downKey: down7, down: shortFrom7, current: shortTo4, frames: frames, rapidTyping: true))
    XCTAssertFalse(GlideTyping.startsGlide(downKey: down7, down: shortFrom7, current: shortTo4, frames: frames, startedInGap: true))
    let center7 = CGPoint(x: r7.midX, y: r7.midY)
    let center4 = CGPoint(x: r4.midX, y: r4.midY)
    XCTAssertTrue(GlideTyping.startsGlide(downKey: down7, down: center7, current: center4, frames: frames, rapidTyping: true))

    // 3. 主动快滑（velocity >= 320pt/s）放宽到 0.36×49 ≈ 17.6pt，保证干脆起滑。
    let fastFrom7 = CGPoint(x: r7.midX, y: r7.minY + 4)
    let fastTo4 = CGPoint(x: r4.midX, y: r4.maxY - 8) // 19pt
    XCTAssertFalse(GlideTyping.startsGlide(downKey: down7, down: fastFrom7, current: fastTo4, frames: frames, velocity: 120))
    XCTAssertTrue(GlideTyping.startsGlide(downKey: down7, down: fastFrom7, current: fastTo4, frames: frames, velocity: 400))

    // 4. 九键超短误滑兜底：35ms、22pt 边缘蹭键应取消；40ms、56pt 真实快速 7→4 竖滑绝不取消。
    let accidentalSlip = [
      GlideTyping.Sample(x: shortFrom7.x, y: shortFrom7.y, milliseconds: 0),
      GlideTyping.Sample(x: shortTo4.x, y: shortTo4.y, milliseconds: 35),
    ]
    XCTAssertTrue(GlideTyping.isAccidentalShortSlip(samples: accidentalSlip, frames: frames, pathLength: 22))
    let fastRealVertical = [
      GlideTyping.Sample(x: center7.x, y: center7.y, milliseconds: 0),
      GlideTyping.Sample(x: center4.x, y: center4.y, milliseconds: 40),
    ]
    XCTAssertFalse(GlideTyping.isAccidentalShortSlip(samples: fastRealVertical, frames: frames, pathLength: 56))

    // 5. 九键抬手回勾裁剪改用短边 49pt（maxTailHookLength ≈ 23.5pt）：
    //    真实 14pt 离屏回勾应裁掉；而 30pt 主动折返（若误用 80pt 键宽会被 38.4pt 误裁）必须完整保留。
    let baseStroke: [GlideTyping.Sample] = [
      .init(x: center7.x, y: center7.y, milliseconds: 0),
      .init(x: center7.x, y: center7.y - 14, milliseconds: 22),
      .init(x: center7.x, y: center7.y - 28, milliseconds: 44),
      .init(x: center7.x, y: center7.y - 42, milliseconds: 66),
      .init(x: center4.x, y: center4.y, milliseconds: 88),
    ]
    let withHook = baseStroke + [.init(x: center4.x, y: center4.y + 14, milliseconds: 100)]
    XCTAssertEqual(GlideTyping.trimmedLiftoffHook(withHook, frames: frames).count, baseStroke.count)
    let withDeliberateReturn = baseStroke + [.init(x: center4.x, y: center4.y + 30, milliseconds: 100)]
    XCTAssertEqual(GlideTyping.trimmedLiftoffHook(withDeliberateReturn, frames: frames).count, withDeliberateReturn.count)
  }

  func testGlideInflectionTrackerAnchorsCornersAndDwellsButIgnoresStraightPassThrough() throws {
    var tracker = GlideInflectionTracker()
    func keyFrame(_ letter: Character) throws -> CGRect {
      let idx = try XCTUnwrap(GlideTyping.letters.firstIndex(of: letter))
      return Self.frames[idx]
    }
    let a = try keyFrame("a")
    let s = try keyFrame("s")
    let d = try keyFrame("d")
    let f = try keyFrame("f")
    let r = try keyFrame("r")

    tracker.reset(initialKey: GlideTyping.letters.firstIndex(of: "a"))
    // 1. 沿第 2 排从 A 直线匀速划过 S、D 到 F：中间过路键不应触发拐点锚定。
    let straightSamples = [
      GlideTyping.Sample(x: a.midX, y: a.midY, milliseconds: 0),
      GlideTyping.Sample(x: s.midX, y: s.midY, milliseconds: 30),
      GlideTyping.Sample(x: d.midX, y: d.midY, milliseconds: 60),
      GlideTyping.Sample(x: f.midX, y: f.midY, milliseconds: 90),
    ]
    XCTAssertNil(tracker.detectAnchor(samples: straightSamples, frames: Self.frames))

    // 2. 在 F 键拐弯向上滑往第 1 排的 R（折角 ~90° >= 68°）：应锚定拐点顶点 F。
    let cornerSamples = straightSamples + [
      GlideTyping.Sample(x: r.midX, y: r.midY, milliseconds: 130),
    ]
    let fIndex = try XCTUnwrap(GlideTyping.letters.firstIndex(of: "f"))
    XCTAssertEqual(tracker.detectAnchor(samples: cornerSamples, frames: Self.frames), fIndex)

    // 3. 在 R 键上驻留满 85ms（且距上次锚定已过 65ms 冷却）：应锚定驻留键 R。
    let rIndex = try XCTUnwrap(GlideTyping.letters.firstIndex(of: "r"))
    let dwellSamples = cornerSamples + [
      GlideTyping.Sample(x: r.midX + 1, y: r.midY, milliseconds: 165),
      GlideTyping.Sample(x: r.midX + 2, y: r.midY + 1, milliseconds: 220),
    ]
    XCTAssertEqual(tracker.detectAnchor(samples: dwellSamples, frames: Self.frames), rIndex)
  }

  func testGlideInflectionTrackerScalesChordAndDwellForNineKeyFrames() throws {
    var digitRects: [Int: CGRect] = [:]
    for digit in 2...9 {
      let row = (digit - 1) / 3
      let col = (digit - 1) % 3
      digitRects[digit] = CGRect(x: CGFloat(col) * 86, y: CGFloat(row) * 56, width: 80, height: 49)
    }
    let frames = GlideTyping.nineKeyFrames(from: digitRects)
    let r7 = try XCTUnwrap(digitRects[7])
    let r8 = try XCTUnwrap(digitRects[8])
    let r5 = try XCTUnwrap(digitRects[5])
    let key7 = try XCTUnwrap(GlideTyping.nineKeyRepresentativeIndex(forDigit: 7))
    let key8 = try XCTUnwrap(GlideTyping.nineKeyRepresentativeIndex(forDigit: 8))
    let key5 = try XCTUnwrap(GlideTyping.nineKeyRepresentativeIndex(forDigit: 5))

    var tracker = GlideInflectionTracker()
    tracker.reset(initialKey: key7)

    // 1. 宽九键（80×49pt）内 14pt 的小幅折抖（< effectiveChordLength ≈ 20.6pt）不应误触发拐点反馈。
    let microJitter = [
      GlideTyping.Sample(x: r7.midX, y: r7.midY, milliseconds: 0),
      GlideTyping.Sample(x: r8.midX - 14, y: r8.midY, milliseconds: 30),
      GlideTyping.Sample(x: r8.midX, y: r8.midY, milliseconds: 50),
      GlideTyping.Sample(x: r8.midX, y: r8.midY - 14, milliseconds: 70),
    ]
    XCTAssertNil(tracker.detectAnchor(samples: microJitter, frames: frames))

    // 2. 明确跨键 90° 拐弯（7 → 8 → 5）应准确锚定拐点键 8。
    let realCorner = [
      GlideTyping.Sample(x: r7.midX, y: r7.midY, milliseconds: 0),
      GlideTyping.Sample(x: r8.midX, y: r8.midY, milliseconds: 40),
      GlideTyping.Sample(x: r8.midX, y: r8.midY - 10, milliseconds: 60),
      GlideTyping.Sample(x: r5.midX, y: r5.midY, milliseconds: 90),
    ]
    XCTAssertEqual(tracker.detectAnchor(samples: realCorner, frames: frames), key8)

    // 3. 在 5 键内以 ~13.4pt 轻微晃动驻留 95ms（26 键 11pt 会漏判，九键缩放半径 ~14.7pt 应正常锚定 5 键）。
    let nineKeyDwell = realCorner + [
      GlideTyping.Sample(x: r5.midX + 6, y: r5.midY + 4, milliseconds: 140),
      GlideTyping.Sample(x: r5.midX + 12, y: r5.midY + 6, milliseconds: 185),
    ]
    XCTAssertEqual(tracker.detectAnchor(samples: nineKeyDwell, frames: frames), key5)
  }

  func testSmoothDecayFastSwipeBlendAndTwentySixKeyMultiStrokePopUndo() throws {
    let frames = Self.frames
    let g = GlideTyping.letters.firstIndex(of: "g")!
    let h = GlideTyping.letters.firstIndex(of: "h")!
    let fastTarget = CGPoint(x: frames[h].minX + 5, y: frames[h].midY)
    let fastDown = CGPoint(x: fastTarget.x - 19, y: frames[g].midY) // 0.633 倍键宽，介于快滑 0.56 与常态 0.72 之间

    // 点按后 280ms（decay ≈ 0.095 < 0.25）且跨过 41ms 防蹭键底线后：慢速滚滑仍拦截，主动快滑平滑切入起滑。
    XCTAssertFalse(GlideTyping.startsGlide(
      downKey: g, down: fastDown, current: fastTarget, frames: frames,
      velocity: 140, timeSinceLastTap: 0.28, elapsedSinceDown: 0.045, thresholdCurve: .smoothDecay
    ))
    XCTAssertTrue(GlideTyping.startsGlide(
      downKey: g, down: fastDown, current: fastTarget, frames: frames,
      velocity: 460, timeSinceLastTap: 0.28, elapsedSinceDown: 0.045, thresholdCurve: .smoothDecay
    ))

    // 通过真实 FFI 桥接验证 26 键两笔连续滑行与按笔撤回（pop_last_glide_stroke）。
    let state = FileManager.default.temporaryDirectory
      .appendingPathComponent("msime-glide-26-multi-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: state) }
    let bridge = MetasequoiaInputSessionBridge(stateRoot: state)
    _ = bridge.switch(toShuangpin: false)

    let req1 = try XCTUnwrap(GlideTyping.request(frames: frames, samples: Self.stroke("ni")))
    let s1 = bridge.glide(req1)
    XCTAssertTrue(s1.isHandled)
    let firstEdit = s1.editingText
    XCTAssertFalse(firstEdit.isEmpty)

    let req2 = try XCTUnwrap(GlideTyping.request(frames: frames, samples: Self.stroke("hao")))
    let s2 = bridge.glide(req2)
    XCTAssertTrue(s2.isHandled)
    XCTAssertTrue(s2.editingText.count > firstEdit.count)

    let popped = bridge.segmentBackspace()
    XCTAssertTrue(popped.isHandled)
    XCTAssertEqual(popped.editingText, firstEdit)
    _ = bridge.cancel()
  }

  func testPostGlideEndKeyBounceGuardAbsorbsLiftoffMicroTapWithoutBlockingOtherKeys() throws {
    var digitRects: [Int: CGRect] = [:]
    for digit in 2...9 {
      let row = (digit - 1) / 3
      let col = (digit - 1) % 3
      digitRects[digit] = CGRect(x: CGFloat(col) * 86, y: CGFloat(row) * 56, width: 80, height: 49)
    }
    let frames = GlideTyping.nineKeyFrames(from: digitRects)
    let r9 = try XCTUnwrap(digitRects[9])
    let r4 = try XCTUnwrap(digitRects[4])
    let r5 = try XCTUnwrap(digitRects[5])
    let r3 = try XCTUnwrap(digitRects[3])
    let yijieSamples: [GlideTyping.Sample] = [
      .init(x: r9.midX, y: r9.midY, milliseconds: 0),
      .init(x: r4.midX, y: r4.midY, milliseconds: 45),
      .init(x: r5.midX, y: r5.midY, milliseconds: 90),
      .init(x: r4.midX, y: r4.midY, milliseconds: 135),
      .init(x: r3.midX, y: r3.midY, milliseconds: 180),
    ]

    let endedAt: TimeInterval = 1_000.0
    let bounceGuard = try XCTUnwrap(
      GlideTyping.PostGlideEndKeyBounceGuard.make(
        samples: yijieSamples,
        frames: frames,
        endedAtUptime: endedAt
      )
    )
    XCTAssertEqual(bounceGuard.endNineKeyDigit, 3)

    // 1. 抬手后 28ms 按下、62ms 抬起落在同一末键 `3(DEF)` 的真实微触必须被吸收，防止 `yijie` 变成 `yijied`。
    XCTAssertTrue(bounceGuard.shouldSuppressNineKeyDigitTap(
      digit: 3,
      isRealTouch: true,
      touchDownUptime: endedAt + 0.028,
      releaseUptime: endedAt + 0.062
    ))

    // 2. 紧接抬手（18ms）点击其他数字键（如 `5 JKL`）绝不拦截，双指快打零延迟。
    XCTAssertFalse(bounceGuard.shouldSuppressNineKeyDigitTap(
      digit: 5,
      isRealTouch: true,
      touchDownUptime: endedAt + 0.018,
      releaseUptime: endedAt + 0.050
    ))

    // 3. 超过微弹窗口（如 195ms 后）用户刻意再点同一末键 `3` 正常放行。
    XCTAssertFalse(bounceGuard.shouldSuppressNineKeyDigitTap(
      digit: 3,
      isRealTouch: true,
      touchDownUptime: endedAt + 0.195,
      releaseUptime: endedAt + 0.240
    ))

    // 4. 程序化 `sendActions`（`isRealTouch == false`）不拦截。
    XCTAssertFalse(bounceGuard.shouldSuppressNineKeyDigitTap(
      digit: 3,
      isRealTouch: false,
      touchDownUptime: endedAt + 0.015,
      releaseUptime: endedAt + 0.030
    ))

    // 5. 控制器集成校验：iOS 原生九键下记录收尾守卫后，同末键微弹抑制且其他键立即清守卫放行。
    let previousScheme = InputSchemePreference.scheme
    let previousStyle = TouchKeyLayoutStyle.mirrored
    defer {
      InputSchemePreference.scheme = previousScheme
      TouchKeyLayoutStyle.mirrored = previousStyle
    }
    TouchKeyLayoutStyle.mirrored = TouchKeyLayoutStyle(nineKey: .iosNative)
    let controller = keyboard(.nineKey, glide: true)
    defer { controller.viewDidDisappear(false) }
    controller.recordPostGlideBounceGuard(samples: yijieSamples, frames: frames, endedAtUptime: endedAt)
    XCTAssertTrue(controller.shouldSuppressPostGlideNineKeyTap(
      digit: 3,
      detail: (point: CGPoint(x: r3.midX, y: r3.midY), isRealTouch: true, uptime: endedAt + 0.030),
      releaseUptime: endedAt + 0.065
    ))
    XCTAssertFalse(controller.shouldSuppressPostGlideNineKeyTap(
      digit: 5,
      detail: (point: CGPoint(x: r5.midX, y: r5.midY), isRealTouch: true, uptime: endedAt + 0.040),
      releaseUptime: endedAt + 0.075
    ))
    XCTAssertNil(controller.postGlideBounceGuard)
  }

  /// 实际全拼控制器 + 真实 session 连续异步滑行 4 轮 × 12 笔：每笔起预览、画轨迹、结束并异步交付，
  /// 取消后恢复空组字。预热后的末轮相对第二轮堆增长有界，全程视图树数量不增长。
  func testContinuousQuanpinGlideMemory() async throws {
    let previousScheme = InputSchemePreference.scheme
    let controller = keyboard(.quanpin, glide: true)
    let previousAsync = controller.asynchronousInputEnabled
    defer {
      controller.session.setGlideProfileSampleEnabled(false)
      controller.endGlide()
      controller.render(controller.session.cancel())
      controller.asynchronousInputEnabled = previousAsync
      controller.viewWillDisappear(false)
      controller.viewDidDisappear(false)
      InputSchemePreference.scheme = previousScheme
    }
    if !controller.isChineseMode { controller.toggleInputMode(rememberChoice: false) }
    controller.asynchronousInputEnabled = true
    controller.session.setGlideProfileSampleEnabled(true)
    let glide = try gesture(controller)
    let frames = glide.keyFrames()
    XCTAssertEqual(frames.count, 26)
    let spellings = [
      "nihao", "shijie", "zhongguo", "women", "pengyou", "shijian",
      "shenghuo", "gongzuo", "xuexiao", "diannao", "yinwei", "suoyi",
    ]
    let traces = spellings.map { Self.stroke($0, in: frames) }
    let preedit = try XCTUnwrap(
      nodes(controller.view).first { $0.accessibilityIdentifier == "preeditButton" } as? UIButton)

    func heapInUse() -> Double {
      var stats = malloc_statistics_t()
      malloc_zone_statistics(nil, &stats)
      return Double(stats.size_in_use)
    }
    func footprint() -> Double {
      Double(DiagnosticLog.MemorySample.current().footprint)
    }
    func drain() async {
      let drained = expectation(description: "异步滑行与主线程已交付")
      MSIMEInputThread.shared.async { DispatchQueue.main.async { drained.fulfill() } }
      await fulfillment(of: [drained], timeout: 10)
    }

    var roundHeap: [Double] = []
    var roundViews: [Int] = []
    var strokeNumber = 0
    for round in 1...4 {
      for (index, spelling) in spellings.enumerated() {
        let samples = traces[index]
        strokeNumber += 1
        controller.glideActive = true
        controller.beginGlideLivePreview()
        controller.glideTrail.draw(samples, color: KeyboardTheme.current.glideTrailColor)
        controller.scheduleGlideLivePreview(samples: samples, frames: frames)
        await drain()
        XCTAssertNotNil(controller.activeGlideLivePreview, "第 \(round) 轮 \(spelling) 预览未交付")
        controller.endGlide(fading: true, keepPreviewUntilCommit: true)
        controller.fallbackGlideToSession(samples, frames: frames)
        XCTAssertTrue(controller.hasPendingAsynchronousInput, "\(spelling) 未进入异步交付")
        await drain()
        XCTAssertTrue(controller.hasComposition, "第 \(round) 轮 \(spelling) 未形成组字")
        XCTAssertFalse(controller.visibleCandidates.isEmpty, "第 \(round) 轮 \(spelling) 未产生候选")
        controller.render(controller.session.cancel())
        XCTAssertFalse(controller.hasComposition, "第 \(round) 轮 \(spelling) 取消后仍有组字")
        XCTAssertTrue(preedit.accessibilityValue?.isEmpty ?? true, "第 \(round) 轮 \(spelling) 取消后仍有预编辑")
        try await Task.sleep(nanoseconds: 30_000_000)
        if strokeNumber % 6 == 0 {
          let heap = heapInUse()
          let views = nodes(controller.view).count
          print(String(
            format: "I4MEM stroke=%d footprint=%.2fMiB heap=%.2fMiB views=%d",
            strokeNumber, footprint() / 1_048_576, heap / 1_048_576, views))
          if index == spellings.count - 1 {
            roundHeap.append(heap)
            roundViews.append(views)
          }
        }
      }
    }

    XCTAssertEqual(roundHeap.count, 4)
    XCTAssertEqual(roundViews.count, 4)
    let heapGrowth = Int64(roundHeap[3]) - Int64(roundHeap[1])
    XCTAssertLessThan(
      heapGrowth, 8 << 20,
      "预热后末轮相对第二轮堆增长 \(heapGrowth >> 20) MiB：\(roundHeap.map { $0 / 1_048_576 })")
    for round in 2..<roundViews.count {
      XCTAssertLessThanOrEqual(
        roundViews[round], roundViews[1] + 32,
        "第 \(round + 1) 轮视图数 \(roundViews[round]) 超出基线 \(roundViews[1]) + 32")
    }
  }
}

extension GlideTypingTests {
  func testGlidePreviewLayoutCachePreservesRequestBytesAcrossLayoutAndModeChanges() throws {
    var previews = GlideLivePreviewCoalescer()
    let digitFrames = Dictionary(uniqueKeysWithValues: (2...9).map { digit in
      (digit, CGRect(x: (digit - 1) % 3 * 86, y: (digit - 1) / 3 * 56, width: 80, height: 49))
    })
    let nine = GlideTyping.nineKeyFrames(from: digitFrames)
    let shifted = nine.map { $0.offsetBy(dx: -12.5, dy: 0.75) }
    let resized = shifted.map { $0.insetBy(dx: 3, dy: 1) }
    var movedKey = Self.frames
    movedKey[25].origin.x += 4
    // 同一布局复用时轨迹、分号、握姿和候选会变，换布局时中心与键宽高也必须同步改变。
    for frames in [nine, shifted, resized, Self.frames, movedKey] {
      let short = Self.stroke("ni", in: frames)
      let long = Self.stroke("nihao", in: frames)
      let first = try XCTUnwrap(GlideTyping.request(frames: frames, samples: short, preview: true))
      XCTAssertEqual(GlideTyping.request(
        frames: frames, samples: short, preview: true, layoutCache: previews.layoutCache
      ), first)
      let second = try XCTUnwrap(GlideTyping.request(
        frames: frames, samples: long, bilingual: true, readings: ["nihao"], readingScores: [-1.25],
        preview: true, semicolon: frames[2], landscape: true, posture: .landscape
      ))
      XCTAssertEqual(GlideTyping.request(
        frames: frames, samples: long, bilingual: true, readings: ["nihao"], readingScores: [-1.25],
        preview: true, semicolon: frames[2], landscape: true, posture: .landscape,
        layoutCache: previews.layoutCache
      ), second)
    }
    previews.reset()
    let samples = Self.stroke("hello")
    let english = try XCTUnwrap(GlideTyping.request(
      frames: Self.frames, samples: samples, preview: true, englishOnly: true))
    XCTAssertEqual(GlideTyping.request(
      frames: Self.frames, samples: samples, preview: true, englishOnly: true, layoutCache: previews.layoutCache
    ), english)
  }

  func testGlidePreviewLayoutCacheStillRejectsInvalidGeometryAndSamples() throws {
    let cache = GlideTyping.RequestLayoutCache()
    let samples = Self.stroke("nihao")
    let expected = try XCTUnwrap(GlideTyping.request(
      frames: Self.frames, samples: samples, preview: true, layoutCache: cache))
    var invalid = Self.frames
    invalid[4] = .null
    XCTAssertNil(GlideTyping.request(frames: invalid, samples: samples, preview: true, layoutCache: cache))
    var broken = samples
    broken[0].milliseconds = .nan
    XCTAssertNil(GlideTyping.request(frames: Self.frames, samples: broken, preview: true, layoutCache: cache))
    XCTAssertEqual(GlideTyping.request(
      frames: Self.frames, samples: samples, preview: true, layoutCache: cache
    ), expected)
  }
}

extension GlideTypingTests {
  func testTurnArcTrialRequestFieldIsOptInAndOmittedByDefault() throws {
    let samples = Self.stroke("nihao")
    let original = try decode(XCTUnwrap(GlideTyping.request(frames: Self.frames, samples: samples)))
    XCTAssertNil(original["turn_arc_trial"], "默认请求不得写入 turn_arc_trial")
    let trial = try decode(XCTUnwrap(GlideTyping.request(
      frames: Self.frames, samples: samples, turnArcTrial: true)))
    XCTAssertEqual(trial["turn_arc_trial"] as? Bool, true)
    XCTAssertEqual(trial["points"] as? [[Double]], original["points"] as? [[Double]])

    var frames = Self.frames
    frames[0] = .null
    XCTAssertNil(GlideTyping.request(
      frames: frames, samples: samples, preview: true, turnArcTrial: true),
      "带实验开关也不能绕过原有请求校验")
  }

  func testTurnArcTrialPreferenceDefaultsOffAndStoresInAppGroup() {
    let defaults = InputSchemePreference.appGroupDefaults
    let previous = defaults.object(forKey: GlideStartTouchRecorder.turnArcTrialKey)
    defer {
      if let previous {
        defaults.set(previous, forKey: GlideStartTouchRecorder.turnArcTrialKey)
      } else {
        defaults.removeObject(forKey: GlideStartTouchRecorder.turnArcTrialKey)
      }
    }
    defaults.removeObject(forKey: GlideStartTouchRecorder.turnArcTrialKey)
    XCTAssertFalse(GlideStartTouchRecorder.isTurnArcTrialEnabled, "切角折减实验默认关闭")
    GlideStartTouchRecorder.isTurnArcTrialEnabled = true
    XCTAssertTrue(GlideStartTouchRecorder.isTurnArcTrialEnabled)
    XCTAssertTrue(defaults.bool(forKey: GlideStartTouchRecorder.turnArcTrialKey))
    GlideStartTouchRecorder.isTurnArcTrialEnabled = false
    XCTAssertFalse(GlideStartTouchRecorder.isTurnArcTrialEnabled)
  }

  func testTurnArcTrialTimelineFieldMarksActualRequestAndStaysPrivate() throws {
    let dir = FileManager.default.temporaryDirectory
      .appendingPathComponent("glide-turn-arc-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }

    let recorder = GlidePerformanceTimelineRecorder()
    recorder.configure(directory: dir.path, enabled: true)
    let base = GlidePerformanceTimelineRecorder.Entry(
      strokeId: 1, grid: 26, deliveryPath: "sync", handled: true,
      liftToEnqueueMs: 0.1, queueWaitMs: 0.2, engineMs: 2.0, mainHopMs: 0.3,
      renderMs: 1.0, firstFrameProxyMs: nil, totalToRenderMs: 3.0,
      enginePath: "builtin")
    recorder.record(base, isSensitiveContext: false)
    recorder.record(
      GlidePerformanceTimelineRecorder.Entry(
        strokeId: 2, grid: 26, deliveryPath: "async", handled: true,
        liftToEnqueueMs: 0.1, queueWaitMs: 0.2, engineMs: 2.0, mainHopMs: 0.3,
        renderMs: 1.0, firstFrameProxyMs: nil, totalToRenderMs: 3.0,
        enginePath: "builtin", turnArcTrial: true),
      isSensitiveContext: false)

    let url = try XCTUnwrap(GlidePerformanceTimelineRecorder.url(in: dir.path))
    let rows = try String(contentsOf: url, encoding: .utf8)
      .split(separator: "\n")
      .compactMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] }
    XCTAssertEqual(rows.count, 2)
    XCTAssertEqual(rows[0]["turn_arc_trial"] as? Bool, false)
    XCTAssertEqual(rows[1]["turn_arc_trial"] as? Bool, true)
    XCTAssertEqual(rows[0]["engine_path"] as? String, "builtin")
    XCTAssertEqual(rows[1]["engine_path"] as? String, "builtin")

    let secretDir = dir.appendingPathComponent("secret", isDirectory: true)
    try FileManager.default.createDirectory(at: secretDir, withIntermediateDirectories: true)
    let privateRecorder = GlidePerformanceTimelineRecorder()
    privateRecorder.configure(directory: secretDir.path, enabled: true)
    privateRecorder.record(
      GlidePerformanceTimelineRecorder.Entry(
        strokeId: 3, grid: 26, deliveryPath: "async", handled: true,
        liftToEnqueueMs: 0.1, queueWaitMs: 0.2, engineMs: 2.0, mainHopMs: 0.3,
        renderMs: 1.0, firstFrameProxyMs: nil, totalToRenderMs: 3.0,
        enginePath: "builtin", turnArcTrial: true),
      isSensitiveContext: true)
    XCTAssertFalse(FileManager.default.fileExists(
      atPath: secretDir.appendingPathComponent(GlidePerformanceTimelineRecorder.fileName).path),
      "隐私门关闭时不得写出 turn_arc_trial 时间线")
  }
}

extension GlideTypingTests {
  func testTailRecoveryRequestFieldIsOptInAndOmittedByDefault() throws {
    let samples = Self.stroke("nihao")
    let original = try decode(XCTUnwrap(GlideTyping.request(frames: Self.frames, samples: samples)))
    XCTAssertNil(original["tail_recovery"], "默认请求不得写入 tail_recovery")
    let recovery = try decode(XCTUnwrap(GlideTyping.request(
      frames: Self.frames, samples: samples, tailRecovery: true)))
    XCTAssertEqual(recovery["tail_recovery"] as? Bool, true)
    XCTAssertEqual(recovery["points"] as? [[Double]], original["points"] as? [[Double]])
    XCTAssertNil(recovery["turn_arc_trial"], "空候选恢复实验不依赖切角折减实验")

    let previewDefault = try XCTUnwrap(GlideTyping.request(
      frames: Self.frames, samples: samples, preview: true))
    XCTAssertEqual(
      GlideTyping.request(frames: Self.frames, samples: samples, preview: true, tailRecovery: true),
      previewDefault, "预览请求不得写入 tail_recovery")
    let bilingualDefault = try XCTUnwrap(GlideTyping.request(
      frames: Self.frames, samples: samples, bilingual: true))
    XCTAssertEqual(
      GlideTyping.request(frames: Self.frames, samples: samples, bilingual: true, tailRecovery: true),
      bilingualDefault, "双语请求不得写入 tail_recovery")
    let readingsDefault = try XCTUnwrap(GlideTyping.request(
      frames: Self.frames, samples: samples, readings: ["nihao"], readingScores: [0.5]))
    XCTAssertEqual(
      GlideTyping.request(
        frames: Self.frames, samples: samples, readings: ["nihao"], readingScores: [0.5],
        tailRecovery: true),
      readingsDefault, "带外部读音的请求不得写入 tail_recovery")

    let both = try decode(XCTUnwrap(GlideTyping.request(
      frames: Self.frames, samples: samples, turnArcTrial: true, tailRecovery: true)))
    XCTAssertEqual(both["turn_arc_trial"] as? Bool, true)
    XCTAssertEqual(both["tail_recovery"] as? Bool, true)

    var frames = Self.frames
    frames[0] = .null
    XCTAssertNil(GlideTyping.request(
      frames: frames, samples: samples, tailRecovery: true),
      "带空候选恢复开关也不能绕过原有请求校验")
  }

  func testTailRecoveryPreferenceDefaultsOffAndStoresInAppGroup() {
    let defaults = InputSchemePreference.appGroupDefaults
    let previous = defaults.object(forKey: GlideStartTouchRecorder.tailRecoveryKey)
    defer {
      if let previous {
        defaults.set(previous, forKey: GlideStartTouchRecorder.tailRecoveryKey)
      } else {
        defaults.removeObject(forKey: GlideStartTouchRecorder.tailRecoveryKey)
      }
    }
    defaults.removeObject(forKey: GlideStartTouchRecorder.tailRecoveryKey)
    XCTAssertFalse(GlideStartTouchRecorder.isTailRecoveryEnabled, "空候选恢复实验默认关闭")
    GlideStartTouchRecorder.isTailRecoveryEnabled = true
    XCTAssertTrue(GlideStartTouchRecorder.isTailRecoveryEnabled)
    XCTAssertTrue(defaults.bool(forKey: GlideStartTouchRecorder.tailRecoveryKey))
    GlideStartTouchRecorder.isTailRecoveryEnabled = false
    XCTAssertFalse(GlideStartTouchRecorder.isTailRecoveryEnabled)
  }

  func testTailRecoveryRequestBoundary() throws {
    let previousScheme = InputSchemePreference.scheme
    let previousTail = GlideStartTouchRecorder.isTailRecoveryEnabled
    defer {
      InputSchemePreference.scheme = previousScheme
      GlideStartTouchRecorder.isTailRecoveryEnabled = previousTail
    }
    GlideStartTouchRecorder.isTailRecoveryEnabled = true

    // 测试宿主默认没有有效文档，不得请求空候选恢复。
    let noDocument = keyboard(.quanpin, glide: true)
    defer { noDocument.viewWillDisappear(false); noDocument.viewDidDisappear(false) }
    XCTAssertTrue(noDocument.glideTailRecoveryEnabled, "键盘出现时读取本地开关")
    XCTAssertFalse(noDocument.shouldRequestTailRecovery(readings: []), "无有效文档不得请求 tail_recovery")

    let document = Document()
    let selector = #selector(getter: UIInputViewController.textDocumentProxy)
    let inherited = try XCTUnwrap(class_getInstanceMethod(UIInputViewController.self, selector))
    let original = method_getImplementation(inherited)
    let block: @convention(block) (AnyObject) -> AnyObject = { _ in document }
    let replacement = imp_implementationWithBlock(block)
    if !class_addMethod(KeyboardViewController.self, selector, replacement, method_getTypeEncoding(inherited)) {
      method_setImplementation(try XCTUnwrap(class_getInstanceMethod(KeyboardViewController.self, selector)), replacement)
    }
    defer {
      if let own = class_getInstanceMethod(KeyboardViewController.self, selector) { method_setImplementation(own, original) }
      imp_removeBlock(replacement)
    }

    let controller = keyboard(.quanpin, glide: true)
    defer { controller.viewWillDisappear(false); controller.viewDidDisappear(false) }
    if !controller.isChineseMode { controller.toggleInputMode(rememberChoice: false) }
    XCTAssertTrue(controller.typesQuanpinLetters)
    XCTAssertTrue(controller.shouldRequestTailRecovery(readings: []))
    XCTAssertFalse(controller.shouldRequestTailRecovery(readings: [], preview: true), "预览不得请求")
    XCTAssertFalse(controller.shouldRequestTailRecovery(readings: ["nihao"]), "外部读音不得请求")
    XCTAssertFalse(
      controller.shouldRequestTailRecovery(readings: [], enginePath: "glidebeam_async"),
      "非内置引擎路径不得请求")
    XCTAssertFalse(
      controller.shouldRequestTailRecovery(readings: [], enginePath: "glidebeam_sync"),
      "非内置引擎路径不得请求")

    let previousBilingual = controller.bilingualGlideEnabled
    controller.bilingualGlideEnabled = true
    XCTAssertFalse(controller.shouldRequestTailRecovery(readings: []), "双语不得请求")
    controller.bilingualGlideEnabled = previousBilingual

    let previousComposition = controller.hasComposition
    controller.hasComposition = true
    XCTAssertFalse(controller.shouldRequestTailRecovery(readings: []), "已有组字不得请求")
    controller.hasComposition = previousComposition

    let previousIncognito = controller.incognito
    controller.incognito = true
    XCTAssertFalse(controller.shouldRequestTailRecovery(readings: []), "隐私上下文不得请求")
    controller.incognito = previousIncognito

    let previousInputScheme = controller.inputScheme
    controller.inputScheme = .nineKey
    XCTAssertFalse(controller.shouldRequestTailRecovery(readings: []), "非 26 键全拼不得请求")
    controller.inputScheme = previousInputScheme

    // 与切角折减实验互不依赖。
    let previousTurnArc = controller.glideTurnArcTrialEnabled
    controller.glideTurnArcTrialEnabled = false
    controller.glideTailRecoveryEnabled = true
    XCTAssertTrue(controller.shouldRequestTailRecovery(readings: []))
    controller.glideTurnArcTrialEnabled = true
    controller.glideTailRecoveryEnabled = false
    XCTAssertFalse(controller.shouldRequestTailRecovery(readings: []), "开关关闭时即使切角实验开启也不得请求")
    controller.glideTurnArcTrialEnabled = previousTurnArc
    controller.glideTailRecoveryEnabled = true
  }

  func testTailRecoveryTimelineFieldMarksActualRequestAndStaysPrivate() throws {
    let dir = FileManager.default.temporaryDirectory
      .appendingPathComponent("glide-tail-recovery-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }

    let recorder = GlidePerformanceTimelineRecorder()
    recorder.configure(directory: dir.path, enabled: true)
    let base = GlidePerformanceTimelineRecorder.Entry(
      strokeId: 1, grid: 26, deliveryPath: "sync", handled: true,
      liftToEnqueueMs: 0.1, queueWaitMs: 0.2, engineMs: 2.0, mainHopMs: 0.3,
      renderMs: 1.0, firstFrameProxyMs: nil, totalToRenderMs: 3.0,
      enginePath: "builtin")
    recorder.record(base, isSensitiveContext: false)
    recorder.record(
      GlidePerformanceTimelineRecorder.Entry(
        strokeId: 2, grid: 26, deliveryPath: "async", handled: true,
        liftToEnqueueMs: 0.1, queueWaitMs: 0.2, engineMs: 2.0, mainHopMs: 0.3,
        renderMs: 1.0, firstFrameProxyMs: nil, totalToRenderMs: 3.0,
        enginePath: "builtin", turnArcTrial: false, tailRecoveryRequested: true),
      isSensitiveContext: false)

    let url = try XCTUnwrap(GlidePerformanceTimelineRecorder.url(in: dir.path))
    let rows = try String(contentsOf: url, encoding: .utf8)
      .split(separator: "\n")
      .compactMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] }
    XCTAssertEqual(rows.count, 2)
    XCTAssertEqual(rows[0]["tail_recovery_requested"] as? Bool, false)
    XCTAssertEqual(rows[1]["tail_recovery_requested"] as? Bool, true)
    XCTAssertEqual(rows[0]["turn_arc_trial"] as? Bool, false)
    XCTAssertEqual(rows[1]["turn_arc_trial"] as? Bool, false)
    XCTAssertEqual(rows[1]["engine_path"] as? String, "builtin")

    let secretDir = dir.appendingPathComponent("secret", isDirectory: true)
    try FileManager.default.createDirectory(at: secretDir, withIntermediateDirectories: true)
    let privateRecorder = GlidePerformanceTimelineRecorder()
    privateRecorder.configure(directory: secretDir.path, enabled: true)
    privateRecorder.record(
      GlidePerformanceTimelineRecorder.Entry(
        strokeId: 3, grid: 26, deliveryPath: "async", handled: true,
        liftToEnqueueMs: 0.1, queueWaitMs: 0.2, engineMs: 2.0, mainHopMs: 0.3,
        renderMs: 1.0, firstFrameProxyMs: nil, totalToRenderMs: 3.0,
        enginePath: "builtin", tailRecoveryRequested: true),
      isSensitiveContext: true)
    XCTAssertFalse(FileManager.default.fileExists(
      atPath: secretDir.appendingPathComponent(GlidePerformanceTimelineRecorder.fileName).path),
      "隐私门关闭时不得写出 tail_recovery_requested 时间线")
  }
}
