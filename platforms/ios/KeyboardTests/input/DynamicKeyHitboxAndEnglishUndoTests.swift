import CoreGraphics
import Foundation
import XCTest

final class DynamicKeyHitboxAndEnglishUndoTests: XCTestCase {
  // MARK: - 动态热区预测器

  func testQuanpinDynamicWeightsFavorValidVowelsAfterZh() {
    let weights = DynamicKeyHitboxPredictor.quanpinWeights(for: "zh")
    XCTAssertNotNil(weights)
    guard let weights else { return }
    let idx: (Character) -> Int = { Int($0.asciiValue! - 97) }
    // `zh` 后只能接 a/e/i/u，q/w/r/t/s/d/f 均不可合法续接
    XCTAssertEqual(weights[idx("a")], 1.0, accuracy: 0.01)
    XCTAssertEqual(weights[idx("e")], 1.0, accuracy: 0.01)
    XCTAssertEqual(weights[idx("i")], 1.0, accuracy: 0.01)
    XCTAssertEqual(weights[idx("u")], 1.0, accuracy: 0.01)
    XCTAssertEqual(weights[idx("w")], 0.0, accuracy: 0.01)
    XCTAssertEqual(weights[idx("r")], 0.0, accuracy: 0.01)
  }

  func testQuanpinCompleteSyllableKeepsNextInitialReachable() {
    let weights = DynamicKeyHitboxPredictor.quanpinWeights(for: "ni")
    XCTAssertNotNil(weights)
    guard let weights else { return }
    let idx: (Character) -> Int = { Int($0.asciiValue! - 97) }
    // `ni` 可续接 a/e/n/u（如 nian/nie/nin/niu），也允许自然起下一字声母 h/d/s
    XCTAssertGreaterThan(weights[idx("a")], 0.8)
    XCTAssertGreaterThan(weights[idx("h")], 0.2)
  }

  func testEnglishDynamicWeightsBoostCommonTrigramContinuations() {
    let weights = DynamicKeyHitboxPredictor.englishWeights(for: "th")
    XCTAssertNotNil(weights)
    guard let weights else { return }
    let idx: (Character) -> Int = { Int($0.asciiValue! - 97) }
    // `th` 后 e/i/a/o/r 权重显著高于 w/g/f/x
    XCTAssertGreaterThan(weights[idx("e")], 0.9)
    XCTAssertLessThan(weights[idx("w")], 0.1)
    XCTAssertLessThan(weights[idx("x")], 0.1)
  }

  // MARK: - 边缘改判与核心区保护

  func testDirectHitInsideProtectedCoreNeverRemaps() {
    let wFrame = CGRect(x: 40, y: 0, width: 36, height: 42)
    let eFrame = CGRect(x: 82, y: 0, width: 36, height: 42)
    // 落点位于 w 键中心核心区，即便 e 权重为 1.0、w 为 0.0 也绝不改判
    let centerOfW = CGPoint(x: wFrame.midX + 4, y: wFrame.midY)
    let resolved = DynamicKeyHitboxResolver.resolveDirectHit(
      point: centerOfW,
      directIndex: 0,
      frames: [wFrame, eFrame],
      weights: [0.0, 1.0]
    )
    XCTAssertEqual(resolved.index, 0)
    XCTAssertFalse(resolved.remapped)
  }

  func testOuterEdgeGrazeTowardHighProbabilityNeighborRemaps() {
    let wFrame = CGRect(x: 40, y: 0, width: 36, height: 42)
    let eFrame = CGRect(x: 82, y: 0, width: 36, height: 42)
    // 落点贴着 w 右边缘（仅距边界 1pt），而语言模型强烈预期 e（1.0 vs 0.0）
    let rightEdgeOfW = CGPoint(x: wFrame.maxX - 1, y: wFrame.midY)
    let resolved = DynamicKeyHitboxResolver.resolveDirectHit(
      point: rightEdgeOfW,
      directIndex: 0,
      frames: [wFrame, eFrame],
      weights: [0.0, 1.0]
    )
    XCTAssertEqual(resolved.index, 1)
    XCTAssertTrue(resolved.remapped)
  }

  func testRevertTrackerDampensFalseRemapAfterBackspaceAndRetype() {
    var tracker = DynamicHitboxRevertTracker()
    let w = 22
    let e = 4
    XCTAssertEqual(tracker.penalty(original: w, remapped: e), 0)

    // 两次发生「改判 w→e 后立即退格并重按 w」后，该键对彻底静音（penalty = 1.0）
    tracker.recordRemap(original: w, remapped: e, now: 10.0)
    tracker.noteBackspace(now: 10.3)
    tracker.noteTypedKey(w, now: 10.6)
    XCTAssertEqual(tracker.penalty(original: w, remapped: e), 0.5, accuracy: 0.001)

    tracker.recordRemap(original: w, remapped: e, now: 20.0)
    tracker.noteBackspace(now: 20.2)
    tracker.noteTypedKey(w, now: 20.5)
    XCTAssertEqual(tracker.penalty(original: w, remapped: e), 1.0, accuracy: 0.001)

    // 衰减为 1.0 后，即便落在 w 右缘也不会再改判成 e
    let wFrame = CGRect(x: 40, y: 0, width: 36, height: 42)
    let eFrame = CGRect(x: 82, y: 0, width: 36, height: 42)
    let resolved = DynamicKeyHitboxResolver.resolveDirectHit(
      point: CGPoint(x: wFrame.maxX - 1, y: wFrame.midY),
      directIndex: 0,
      frames: [wFrame, eFrame],
      weights: [0.0, 1.0],
      pairPenalties: { _, _ in tracker.penalty(original: w, remapped: e) }
    )
    XCTAssertEqual(resolved.index, 0)
    XCTAssertFalse(resolved.remapped)
  }

  // MARK: - 英文自动纠错一键退格还原与抑制记忆

  func testEnglishAutocorrectUndoRestoresTypedRawAndSuppressesRepeat() {
    var tracker = EnglishTypingAssistTracker()
    let doc = UUID()
    XCTAssertFalse(tracker.isAutocorrectSuppressed("iboard"))

    tracker.recordAutocorrectApplied(
      typedRaw: "iboard",
      committedWord: "board",
      suffix: " ",
      document: doc
    )
    let undone = tracker.consumeAutocorrectUndo(beforeCursor: "Hello board ", document: doc)
    XCTAssertNotNil(undone)
    XCTAssertEqual(undone?.deleteCount, 6)
    XCTAssertEqual(undone?.restoreText, "iboard")
    XCTAssertEqual(undone?.alternativeCandidate, "board")
    // 撤回一次后即记入本会话抑制集，后续不再重复自动改写
    XCTAssertTrue(tracker.isAutocorrectSuppressed("iboard"))
    XCTAssertTrue(tracker.isAutocorrectSuppressed("IBoard"))
    // 不可重复消费同一次撤回
    XCTAssertNil(tracker.consumeAutocorrectUndo(beforeCursor: "Hello board ", document: doc))
  }

  func testEnglishAutocorrectUndoRejectsDocumentMismatchOrEditedCursor() {
    var tracker = EnglishTypingAssistTracker()
    let docA = UUID()
    let docB = UUID()
    tracker.recordAutocorrectApplied(
      typedRaw: "teh",
      committedWord: "the",
      suffix: " ",
      document: docA
    )
    XCTAssertNil(tracker.consumeAutocorrectUndo(beforeCursor: "the ", document: docB))
    XCTAssertFalse(tracker.isAutocorrectSuppressed("teh"))
  }

  // MARK: - 引擎真实下一键概率融合、撤回持久化与四握姿偏心分桶

  func testBlendFusesEngineAndFallbackWeightsAndSupportsPredictionOnly() {
    var engine = [Float](repeating: 0, count: 26)
    engine[7] = 1.0  // 'h'
    var fallback = [Float](repeating: 0, count: 26)
    fallback[0] = 1.0  // 'a'

    let blended = DynamicKeyHitboxPredictor.blend(engineWeights: engine, fallbackWeights: fallback)
    XCTAssertNotNil(blended)
    XCTAssertEqual(blended?[7] ?? 0, 0.72, accuracy: 0.001)
    XCTAssertEqual(blended?[0] ?? 0, 0.28, accuracy: 0.001)

    // 仅引擎有值（中文上屏联想态）：温和缩放到 0.65，保持自然起音
    let predOnly = DynamicKeyHitboxPredictor.blend(engineWeights: engine, fallbackWeights: nil)
    XCTAssertEqual(predOnly?[7] ?? 0, 0.65, accuracy: 0.001)

    // 非 26 维输入安全退回静态先验
    let fallbackOnly = DynamicKeyHitboxPredictor.blend(engineWeights: [1.0, 2.0], fallbackWeights: fallback)
    XCTAssertEqual(fallbackOnly?[0] ?? 0, 1.0, accuracy: 0.001)
  }

  func testEnglishWeightsIncorporateRealDictionaryCompletions() {
    let idx: (Character) -> Int = { Int($0.asciiValue! - 97) }
    let weights = DynamicKeyHitboxPredictor.englishWeights(
      for: "app",
      completions: ["apple", "application", "apply", "approach"]
    )
    XCTAssertNotNil(weights)
    guard let weights else { return }
    // `apple`/`application`/`apply` 的下一键 `l` 权重显著高于无关字母 `z`
    XCTAssertGreaterThan(weights[idx("l")], 0.75)
    XCTAssertLessThan(weights[idx("z")], 0.05)
  }

  func testRevertTrackerPersistsAcrossSessionsWithGentleDecay() {
    let suiteName = "DynamicHitboxRevertTrackerTests.\(UUID().uuidString)"
    guard let defaults = UserDefaults(suiteName: suiteName) else {
      XCTFail("无法创建隔离的 UserDefaults 套件")
      return
    }
    defer { defaults.removePersistentDomain(forName: suiteName) }

    var first = DynamicHitboxRevertTracker(defaults: defaults, storageKey: "test.revert")
    first.recordRemap(original: 22, remapped: 4, now: 1.0)
    first.noteBackspace(now: 1.2)
    first.noteTypedKey(22, now: 1.4)
    XCTAssertEqual(first.penalty(original: 22, remapped: 4), 0.5, accuracy: 0.001)

    // 重新构造实例模拟键盘扩展重启，读出上次惩罚并按 0.85 温和衰减
    let reloaded = DynamicHitboxRevertTracker(defaults: defaults, storageKey: "test.revert")
    XCTAssertEqual(reloaded.penalty(original: 22, remapped: 4), 0.5 * 0.85, accuracy: 0.001)
  }

  func testTouchOffsetTrainerIsolatesFourPosturesAndSupportsNineKeyDigits() {
    let suiteName = "TouchOffsetPostureTests.\(UUID().uuidString)"
    guard let defaults = UserDefaults(suiteName: suiteName) else {
      XCTFail("无法创建隔离的 UserDefaults 套件")
      return
    }
    defer { defaults.removePersistentDomain(forName: suiteName) }

    let trainer = TouchOffsetTrainer(defaults: defaults, storageKey: "test.offset")
    let keyFrame = CGRect(x: 100, y: 100, width: 100, height: 60)

    // 右单手下九键数字 `6` 长期偏左（dx = -15pt）
    for _ in 0..<15 {
      trainer.record(
        key: "6",
        touchPoint: CGPoint(x: keyFrame.midX - 15, y: keyFrame.midY),
        keyFrame: keyFrame,
        posture: .oneHandedRight
      )
    }
    // 左单手下九键数字 `6` 长期偏右（dx = +15pt）
    for _ in 0..<15 {
      trainer.record(
        key: "6",
        touchPoint: CGPoint(x: keyFrame.midX + 15, y: keyFrame.midY),
        keyFrame: keyFrame,
        posture: .oneHandedLeft
      )
    }

    let rightOffset = trainer.offset(forKey: "6", keyFrame: keyFrame, posture: .oneHandedRight)
    let leftOffset = trainer.offset(forKey: "6", keyFrame: keyFrame, posture: .oneHandedLeft)
    let portraitOffset = trainer.offset(forKey: "6", keyFrame: keyFrame, posture: .portrait)

    XCTAssertLessThan(rightOffset.dx, -10)
    XCTAssertGreaterThan(leftOffset.dx, 10)
    XCTAssertEqual(portraitOffset, .zero)

    // 落盘后重载仍保持独立握姿桶
    trainer.flush()
    let reloaded = TouchOffsetTrainer(defaults: defaults, storageKey: "test.offset")
    XCTAssertLessThan(reloaded.offset(forKey: "6", keyFrame: keyFrame, posture: .oneHandedRight).dx, -10)
    XCTAssertGreaterThan(reloaded.offset(forKey: "6", keyFrame: keyFrame, posture: .oneHandedLeft).dx, 10)
  }

  func testGlideTypingRequestEncodesOneHandedPosture() {
    let frames = (0..<26).map { i in CGRect(x: CGFloat(i) * 14, y: 0, width: 12, height: 30) }
    let samples = [
      GlideTyping.Sample(x: 6, y: 15, milliseconds: 0),
      GlideTyping.Sample(x: 48, y: 15, milliseconds: 100),
    ]
    let payload = GlideTyping.request(
      frames: frames,
      samples: samples,
      landscape: false,
      posture: .oneHandedRight
    )
    XCTAssertNotNil(payload)
    let json = payload.flatMap { String(data: $0, encoding: .utf8) }
    XCTAssertTrue(json?.contains("\"posture\":\"one_handed_right\"") == true)
  }

  // MARK: - 九键语言模型驱动动态热区

  func testNineKeyDynamicWeightsFavorValidContinuationsAndResetOnSeparator() {
    // 空输入或仅含非 2–9 字符时不施加静态偏向
    XCTAssertNil(DynamicKeyHitboxPredictor.nineKeyWeights(for: ""))
    XCTAssertNil(DynamicKeyHitboxPredictor.nineKeyWeights(for: "1"))

    // 7482（shua/chua... 等前四码）：合法续接仅有 4(i)/6(n)，键内全部字母共享相同权重
    let weights = DynamicKeyHitboxPredictor.nineKeyWeights(for: "7482")
    XCTAssertNotNil(weights)
    guard let weights else { return }
    let d4 = GlideTyping.nineKeyRepresentativeIndex(forDigit: 4)!
    let d6 = GlideTyping.nineKeyRepresentativeIndex(forDigit: 6)!
    let d9 = GlideTyping.nineKeyRepresentativeIndex(forDigit: 9)!
    XCTAssertGreaterThan(weights[d4], 0.9)
    XCTAssertGreaterThan(weights[d6], 0.9)
    // 同键字母（例如 4 对应的 g/h/i）权重完全一致
    XCTAssertEqual(weights[6], weights[7], accuracy: 0.0001)
    XCTAssertEqual(weights[7], weights[8], accuracy: 0.0001)
    // 7482 已构成完整音节 shua，9(wxyz) 作为下字起音保持温和低权重，远低于强续接键 4/6
    XCTAssertGreaterThan(weights[d9], 0.1)
    XCTAssertLessThan(weights[d9], 0.4)

    // 分词符 `'` 之后开启新音节，回落至温和声母起音先验（不存在 1.0 强锁死）
    let afterSplit = DynamicKeyHitboxPredictor.nineKeyWeights(for: "64'")
    XCTAssertNotNil(afterSplit)
    XCTAssertLessThanOrEqual(afterSplit?.max() ?? 1.0, 0.55)
  }

  func testNineKeyAspectNormalizedResolverProtectsCoreAndCapsVerticalShift() {
    // 模拟真实竖屏 iOS 九键 80×49pt 宽扁网格（键缝水平/垂直各 6pt）
    let key2 = CGRect(x: 90, y: 4, width: 80, height: 49)   // 上中
    let key3 = CGRect(x: 176, y: 4, width: 80, height: 49)  // 上右
    let key5 = CGRect(x: 90, y: 59, width: 80, height: 49)  // 中中
    let frames = [key2, key3, key5]
    let weights: [Float] = [0.0, 1.0, 1.0]

    // 1. 中心 56% 核心区内绝不改判
    let insideCore = DynamicKeyHitboxResolver.resolveDirectHit(
      point: CGPoint(x: key2.midX + 18, y: key2.midY + 10),
      directIndex: 0,
      frames: frames,
      weights: weights,
      normalizeAspect: true
    )
    XCTAssertEqual(insideCore.index, 0)
    XCTAssertFalse(insideCore.remapped)

    // 2. 紧贴 2 键右缘 2pt、强预期右邻 3 键时可温和改判到 3 键
    let rightRim = DynamicKeyHitboxResolver.resolveDirectHit(
      point: CGPoint(x: key2.maxX - 2, y: key2.midY),
      directIndex: 0,
      frames: frames,
      weights: weights,
      normalizeAspect: true
    )
    XCTAssertEqual(rightRim.index, 1)
    XCTAssertTrue(rightRim.remapped)

    // 3. 紧贴 2 键底缘 1.5pt、强预期下邻 5 键时可温和改判到 5 键
    let bottomRim = DynamicKeyHitboxResolver.resolveDirectHit(
      point: CGPoint(x: key2.midX, y: key2.maxY - 1.5),
      directIndex: 0,
      frames: frames,
      weights: weights,
      normalizeAspect: true
    )
    XCTAssertEqual(bottomRim.index, 2)
    XCTAssertTrue(bottomRim.remapped)

    // 4. 宽扁键纵深防过抢：距底缘仍有 7pt（relY≈0.36，刚出核心区）时不得因 80pt 宽度被下方 5 键抢走
    let upperInnerRim = DynamicKeyHitboxResolver.resolveDirectHit(
      point: CGPoint(x: key2.midX, y: key2.maxY - 7.0),
      directIndex: 0,
      frames: frames,
      weights: weights,
      normalizeAspect: true
    )
    XCTAssertEqual(upperInnerRim.index, 0)
    XCTAssertFalse(upperInnerRim.remapped)
  }

  func testNineKeyRevertTrackerIsolatesNamespaceFromTwentySixKey() {
    var tracker = DynamicHitboxRevertTracker()
    let k2 = DynamicHitboxRevertTracker.nineKeyRevertKey(forDigit: 2)
    let k3 = DynamicHitboxRevertTracker.nineKeyRevertKey(forDigit: 3)
    XCTAssertEqual(k2, 102)
    XCTAssertEqual(k3, 103)

    tracker.recordRemap(original: k2, remapped: k3, now: 10.0)
    tracker.noteBackspace(now: 10.3)
    tracker.noteTypedKey(k2, now: 10.6)
    XCTAssertEqual(tracker.penalty(original: k2, remapped: k3), 0.5, accuracy: 0.001)
    // 与 26 键下标（例如 a=0 → d=3 或 c=2 → d=3）彻底隔离，互不污染
    XCTAssertEqual(tracker.penalty(original: 0, remapped: 3), 0.0, accuracy: 0.001)
    XCTAssertEqual(tracker.penalty(original: 2, remapped: 3), 0.0, accuracy: 0.001)
  }

  func testKeyGapRoutingScalesWideNineKeyBonusByShortSide() {
    // 80×49pt 上下两键之间 6pt 行缝：中点在 y=56
    let topKey = CGRect(x: 90, y: 4, width: 80, height: 49)     // maxY = 53
    let bottomKey = CGRect(x: 90, y: 59, width: 80, height: 49) // minY = 59
    // 行缝正中点 y=56，下键权重 1.0、上键 0.0 -> 偏向高概率下键
    let midGap = KeyGapRouting.nearest(
      to: CGPoint(x: 130, y: 56),
      in: [topKey, bottomKey],
      reach: 5,
      dynamicWeights: [0.0, 1.0]
    )
    XCTAssertEqual(midGap, 1)
    // 上下键权重差温和（0.4），且落点紧贴上键底沿 y=53.5（距上键 0.5pt、距下键 5.5pt），下键减免受短边 49pt 限制（约 2.7pt），不误抢
    let nearTopEdge = KeyGapRouting.nearest(
      to: CGPoint(x: 130, y: 53.5),
      in: [topKey, bottomKey],
      reach: 6,
      dynamicWeights: [0.0, 0.4]
    )
    XCTAssertEqual(nearTopEdge, 0)
  }
}
