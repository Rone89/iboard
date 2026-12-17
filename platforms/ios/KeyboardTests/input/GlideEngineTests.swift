import XCTest
import CoreGraphics
import Darwin
import ObjectiveC.runtime
import UIKit

/// GlideBeam 滑行引擎（GlideKeyboard MIT 移植）的桥与偏好。nihao 轨迹自检
/// 与 GlideKeyboard 的 EngineSelfTest 同源：期望值来自词典本身，不是拍脑袋。
@MainActor
final class GlideEngineTests: XCTestCase {
  override func setUp() {
    super.setUp()
    enableAllInputSchemes()
    GlideEnginePreference.choice = .msime
  }

  override func tearDown() {
    GlideEnginePreference.choice = .msime
    super.tearDown()
  }

  /// 测试宿主随扩展一起暂存了精简后的 `glide.wmdict`（不再打包未使用的 `pinyin.wmcd` / `ngrams.wmcn`）。
  func testGlidebeamAssetsAreAvailableInTestHost() {
    XCTAssertTrue(GlideEngineChoice.glidebeamAvailable)
    XCTAssertNotNil(Bundle.main.url(forResource: "glide", withExtension: "wmdict", subdirectory: "glide-engine"))
    XCTAssertNil(Bundle.main.url(forResource: "pinyin", withExtension: "wmcd", subdirectory: "glide-engine"))
    XCTAssertNil(Bundle.main.url(forResource: "ngrams", withExtension: "wmcn", subdirectory: "glide-engine"))
  }

  func testPreferenceRoundTripAndDefault() {
    XCTAssertEqual(GlideEnginePreference.choice, .msime, "缺键时按水杉引擎")
    GlideEnginePreference.choice = .glidebeam
    XCTAssertEqual(GlideEnginePreference.choice, .glidebeam)
    XCTAssertEqual(GlideEnginePreference.defaults.string(forKey: GlideEnginePreference.key), "glidebeam")
    GlideEnginePreference.choice = .msime
    XCTAssertEqual(GlideEnginePreference.choice, .msime)
  }

  /// GlideBeam 仅应在中文 26 键全拼时预热与使用；九键、双拼、网格、本地模式和英文均必须返回 false。
  func testShouldUseGlideBeamOnlyInChinese26KeyQuanpin() {
    XCTAssertTrue(
      GlideEnginePreference.shouldUseGlideBeam(
        choice: .glidebeam,
        isChineseMode: true,
        inputScheme: .quanpin,
        usesLetterGrid: false,
        isInLocalMode: false
      )
    )
    XCTAssertFalse(
      GlideEnginePreference.shouldUseGlideBeam(
        choice: .msime,
        isChineseMode: true,
        inputScheme: .quanpin,
        usesLetterGrid: false,
        isInLocalMode: false
      )
    )
    XCTAssertFalse(
      GlideEnginePreference.shouldUseGlideBeam(
        choice: .glidebeam,
        isChineseMode: true,
        inputScheme: .nineKey,
        usesLetterGrid: false,
        isInLocalMode: false
      ),
      "九键模式不应预热或调用 GlideBeam"
    )
    XCTAssertFalse(
      GlideEnginePreference.shouldUseGlideBeam(
        choice: .glidebeam,
        isChineseMode: true,
        inputScheme: .shuangpin,
        usesLetterGrid: false,
        isInLocalMode: false
      ),
      "双拼模式不应预热或调用 GlideBeam"
    )
    XCTAssertFalse(
      GlideEnginePreference.shouldUseGlideBeam(
        choice: .glidebeam,
        isChineseMode: false,
        inputScheme: .quanpin,
        usesLetterGrid: false,
        isInLocalMode: false
      ),
      "纯英文模式不应预热或调用 GlideBeam"
    )
    XCTAssertFalse(
      GlideEnginePreference.shouldUseGlideBeam(
        choice: .glidebeam,
        isChineseMode: true,
        inputScheme: .quanpin,
        usesLetterGrid: true,
        isInLocalMode: false
      ),
      "14/18 键字母网格不应预热或调用 GlideBeam"
    )
    XCTAssertFalse(
      GlideEnginePreference.shouldUseGlideBeam(
        choice: .glidebeam,
        isChineseMode: true,
        inputScheme: .quanpin,
        usesLetterGrid: false,
        isInLocalMode: true
      ),
      "本地模式不应预热或调用 GlideBeam"
    )
  }

  /// 26 键的固定测试布局：三排 QWERTY，键 37×45、列距 6（与 iOS 27 官方度量同量级）。
  private static func letterFrames() -> [(Character, CGRect)] {
    let rows: [String] = ["qwertyuiop", "asdfghjkl", "zxcvbnm"]
    var frames: [(Character, CGRect)] = []
    for (row, letters) in rows.enumerated() {
      let inset = CGFloat(row) * (37 + 6) / 2
      for (column, letter) in letters.enumerated() {
        let x = 8 + inset + CGFloat(column) * (37 + 6)
        let y = CGFloat(row) * (45 + 11)
        frames.append((letter, CGRect(x: x, y: y, width: 37, height: 45)))
      }
    }
    return frames
  }

  /// 沿相邻字母中心连线插值出合成轨迹（GlideKeyboard EngineSelfTest 的
  /// trajectory(for:) 同一思路）：每段 8 个采样，时间随距离走。
  private static func trajectory(for word: String, centers: [Character: CGPoint]) -> [GlideTyping.Sample] {
    let letters = Array(word.lowercased())
    guard letters.count >= 2, let first = centers[letters[0]] else { return [] }
    var samples = [GlideTyping.Sample(x: first.x, y: first.y, milliseconds: 0)]
    var elapsed: Double = 0
    for index in 0..<(letters.count - 1) {
      guard let from = centers[letters[index]], let to = centers[letters[index + 1]] else { return [] }
      let distance = hypot(to.x - from.x, to.y - from.y)
      let steps = max(3, Int(distance / 4))
      for step in 1...steps {
        let t = CGFloat(step) / CGFloat(steps)
        elapsed += max(4, distance / CGFloat(steps) * 0.6)
        samples.append(GlideTyping.Sample(x: from.x + (to.x - from.x) * t,
                                          y: from.y + (to.y - from.y) * t,
                                          milliseconds: elapsed))
      }
    }
    return samples
  }

  func testEngineDecodesNihaoTrajectoryIntoTheReading() throws {
    let frames = Self.letterFrames()
    let centers = Dictionary(uniqueKeysWithValues: frames.map { ($0.0, CGPoint(x: $0.1.midX, y: $0.1.midY)) })
    let engine = GlideBeamEngine.shared
    engine.prepareAndWait()
    XCTAssertTrue(engine.isReady, "测试宿主的 glide-engine 词典应能加载")
    let samples = Self.trajectory(for: "nihao", centers: centers)
    XCTAssertGreaterThanOrEqual(samples.count, 10)
    let reading = engine.decodeReading(samples: samples,
                                       letters: frames.map { UInt32($0.0.asciiValue!) },
                                       frames: frames.map { $0.1 })
    XCTAssertEqual(reading, "nihao", "轨迹应解出拼音读音")
  }

  /// 几何没变时第二次解码不重发键位（签名短路）；变化的几何换一组注册。
  func testDecodeIsRepeatableAcrossGeometryChanges() throws {
    let engine = GlideBeamEngine.shared
    engine.prepareAndWait()
    let frames = Self.letterFrames()
    let centers = Dictionary(uniqueKeysWithValues: frames.map { ($0.0, CGPoint(x: $0.1.midX, y: $0.1.midY)) })
    let letters = frames.map { UInt32($0.0.asciiValue!) }
    let rects = frames.map { $0.1 }
    for _ in 0..<2 {
      let samples = Self.trajectory(for: "nihao", centers: centers)
      XCTAssertEqual(engine.decodeReading(samples: samples, letters: letters, frames: rects), "nihao")
    }
    // 整体平移（模拟键盘位置变化）：解码仍应成立。
    let shifted = rects.map { $0.offsetBy(dx: 30, dy: 12) }
    let shiftedCenters = Dictionary(uniqueKeysWithValues: zip(frames.map { $0.0 }, shifted)
      .map { ($0.0, CGPoint(x: $0.1.midX, y: $0.1.midY)) })
    let samples = Self.trajectory(for: "nihao", centers: shiftedCenters)
    XCTAssertEqual(engine.decodeReading(samples: samples, letters: letters, frames: shifted), "nihao")
  }

  /// 少于 20 个键位（半面键盘）时拒绝解码，调用点回退水杉引擎。
  func testDecodeRefusesIncompleteLayouts() {
    let engine = GlideBeamEngine.shared
    engine.prepareAndWait()
    let frames = Array(Self.letterFrames().prefix(10))
    let samples = [GlideTyping.Sample(x: 10, y: 10, milliseconds: 0),
                   GlideTyping.Sample(x: 50, y: 10, milliseconds: 40)]
    XCTAssertNil(engine.decodeReading(samples: samples,
                                      letters: frames.map { UInt32($0.0.asciiValue!) },
                                      frames: frames.map { $0.1 }))
  }

  func testDecodeReadingsReturnsMultipleCandidatesAndAsyncDoesNotBlock() {
    let engine = GlideBeamEngine.shared
    engine.prepareAndWait()
    XCTAssertTrue(engine.isReady)

    let frames = Self.letterFrames()
    let centers = Dictionary(uniqueKeysWithValues: frames.map { ($0.0, CGPoint(x: $0.1.midX, y: $0.1.midY)) })
    let letters = frames.map { UInt32($0.0.asciiValue!) }
    let rects = frames.map { $0.1 }
    let samples = Self.trajectory(for: "xian", centers: centers)

    let readings = engine.decodeReadings(samples: samples, letters: letters, frames: rects, limit: 5)
    XCTAssertFalse(readings.isEmpty)
    XCTAssertEqual(readings.first, "xian")
    XCTAssertEqual(Set(readings).count, readings.count)

    let scored = engine.decodeScoredReadings(samples: samples, letters: letters, frames: rects, limit: 5)
    XCTAssertEqual(scored.map(\.reading), readings)
    XCTAssertTrue(scored.allSatisfy { $0.score.isFinite })
    if scored.count >= 2 {
      XCTAssertNotEqual(scored.first?.score, scored.last?.score, "GlideBeam 应透传真实的区分度分数")
    }

    let expectation = expectation(description: "async glide decode")
    engine.decodeReadingsAsync(samples: samples, letters: letters, frames: rects, limit: 5) { asyncReadings in
      XCTAssertTrue(Thread.isMainThread)
      XCTAssertEqual(asyncReadings, readings)
      expectation.fulfill()
    }
    wait(for: [expectation], timeout: 5)
  }

  private final class MockProxy: NSObject, UITextDocumentProxy {
    var text = ""
    var inserted: [String] = []
    var documentIdentifier = UUID()
    var keyboardType: UIKeyboardType = .default
    var isSecureTextEntry = false

    var documentContextBeforeInput: String? { text }
    var documentContextAfterInput: String? { nil }
    var selectedText: String? { nil }
    var documentInputMode: UITextInputMode? { nil }
    var hasText: Bool { !text.isEmpty }

    func adjustTextPosition(byCharacterOffset offset: Int) {}
    func setMarkedText(_ markedText: String, selectedRange: NSRange) {}
    func unmarkText() {}
    func insertText(_ text: String) {
      inserted.append(text)
      self.text.append(text)
    }
    func deleteBackward() {
      if !text.isEmpty { text.removeLast() }
    }
  }

  private func makeTwentySixKeyController(async: Bool) -> KeyboardViewController {
    InputSchemePreference.scheme = .quanpin
    KeyboardLayoutPreference.glideTyping = true
    let controller = KeyboardViewController()
    controller.asynchronousInputEnabled = async
    controller.loadViewIfNeeded()
    controller.view.frame = CGRect(x: 0, y: 0, width: 390, height: KeyboardViewController.defaultKeyboardHeight)
    controller.viewWillAppear(false)
    controller.view.layoutIfNeeded()
    return controller
  }

  /// S5.3 单次接管：当选中 GlideBeam 但句柄未就绪/已被内存释放时，同一笔只由内置路径接管一次且不重复提交。
  func testGlideBeamUnreadyOrReleasedFallsBackToBuiltinOnce() async {
    let previousScheme = InputSchemePreference.scheme
    let storedGlide = KeyboardLayoutPreference.defaults.object(forKey: KeyboardLayoutPreference.glideTypingKey)
    defer {
      InputSchemePreference.scheme = previousScheme
      if let storedGlide {
        KeyboardLayoutPreference.defaults.set(storedGlide, forKey: KeyboardLayoutPreference.glideTypingKey)
      } else {
        KeyboardLayoutPreference.defaults.removeObject(forKey: KeyboardLayoutPreference.glideTypingKey)
      }
      GlideBeamEngine.shared.releaseForMemoryPressureSync()
    }

    GlideEnginePreference.choice = .glidebeam
    GlideBeamEngine.shared.releaseForMemoryPressureSync()
    XCTAssertFalse(GlideBeamEngine.shared.isReady)

    let controller = makeTwentySixKeyController(async: false)
    defer { controller.viewWillDisappear(false) }

    let frames = controller.glideGesture.keyFrames()
    let centers = Dictionary(uniqueKeysWithValues: zip(GlideTyping.letters, frames).map { ($0.0, CGPoint(x: $0.1.midX, y: $0.1.midY)) })
    let nihao = Self.trajectory(for: "nihao", centers: centers)

    // 同步路径：未就绪时由内置路径单次接管出字。
    controller.typeGlide(nihao, frames: frames)
    XCTAssertTrue(controller.hasComposition)
    let syncCandidates = controller.visibleCandidates
    XCTAssertFalse(syncCandidates.isEmpty)

    // 异步路径：清空上一笔、释放句柄后再滑一笔，队列排空后组字恰好落下一笔、不二次改写。
    _ = controller.session.cancel()
    controller.render(MetasequoiaInputSnapshot())
    controller.asynchronousInputEnabled = true
    GlideBeamEngine.shared.releaseForMemoryPressureSync()
    controller.typeGlide(nihao, frames: frames)
    let drained = expectation(description: "等待异步内置回退队列排空")
    MSIMEInputThread.shared.async { DispatchQueue.main.async { drained.fulfill() } }
    await fulfillment(of: [drained], timeout: 10)
    XCTAssertTrue(controller.hasComposition)
    XCTAssertEqual(controller.visibleCandidates.prefix(5), syncCandidates.prefix(5))
  }

  /// S5.3 单次接管：外部读音为空或全部无效时，回退内置路径并保留既有组字上下文。
  func testGlideBeamEmptyOrUnusableReadingsFallBackToBuiltinOnce() async {
    let previousScheme = InputSchemePreference.scheme
    let storedGlide = KeyboardLayoutPreference.defaults.object(forKey: KeyboardLayoutPreference.glideTypingKey)
    defer {
      InputSchemePreference.scheme = previousScheme
      if let storedGlide {
        KeyboardLayoutPreference.defaults.set(storedGlide, forKey: KeyboardLayoutPreference.glideTypingKey)
      } else {
        KeyboardLayoutPreference.defaults.removeObject(forKey: KeyboardLayoutPreference.glideTypingKey)
      }
    }

    let controller = makeTwentySixKeyController(async: false)
    defer { controller.viewWillDisappear(false) }

    let frames = controller.glideGesture.keyFrames()
    let centers = Dictionary(uniqueKeysWithValues: zip(GlideTyping.letters, frames).map { ($0.0, CGPoint(x: $0.1.midX, y: $0.1.midY)) })
    let anSamples = Self.trajectory(for: "an", centers: centers)

    let xiTyped = expectation(description: "输入前置音节 xi")
    _ = controller.session.enqueueCharacters("xi") { snap in
      controller.render(snap)
      xiTyped.fulfill()
    }
    await fulfillment(of: [xiTyped], timeout: 5)
    controller.fallbackGlideToSession(anSamples, frames: frames, readings: ["vvv"], readingScores: [1.0])
    XCTAssertTrue(controller.hasComposition)
    let fallbackCandidates = controller.visibleCandidates
    XCTAssertFalse(fallbackCandidates.isEmpty)

    _ = controller.session.cancel()
    controller.render(MetasequoiaInputSnapshot())
    let emptyXiTyped = expectation(description: "空读音对照输入前置音节 xi")
    _ = controller.session.enqueueCharacters("xi") { snap in
      controller.render(snap)
      emptyXiTyped.fulfill()
    }
    await fulfillment(of: [emptyXiTyped], timeout: 5)
    controller.fallbackGlideToSession(anSamples, frames: frames, readings: [], readingScores: [])
    XCTAssertTrue(controller.hasComposition)
    XCTAssertEqual(controller.visibleCandidates, fallbackCandidates)
  }

  /// S5.3 编辑器归属守卫：GlideBeam 异步解码完成前切换输入框或切到敏感框时，严禁落入新框。
  func testGlideBeamAsyncDecodeBlocksCommitAfterEditorSwitch() async throws {
    let first = MockProxy()
    let second = MockProxy()
    second.text = "保留原文"
    var activeProxy = first

    let selector = #selector(getter: UIInputViewController.textDocumentProxy)
    let inherited = try XCTUnwrap(class_getInstanceMethod(UIInputViewController.self, selector))
    let original = method_getImplementation(inherited)
    let block: @convention(block) (AnyObject) -> AnyObject = { _ in activeProxy }
    let replacement = imp_implementationWithBlock(block)
    if !class_addMethod(KeyboardViewController.self, selector, replacement, method_getTypeEncoding(inherited)) {
      method_setImplementation(try XCTUnwrap(class_getInstanceMethod(KeyboardViewController.self, selector)), replacement)
    }
    addTeardownBlock {
      if let own = class_getInstanceMethod(KeyboardViewController.self, selector) {
        method_setImplementation(own, original)
      }
      imp_removeBlock(replacement)
    }

    let previousScheme = InputSchemePreference.scheme
    let storedGlide = KeyboardLayoutPreference.defaults.object(forKey: KeyboardLayoutPreference.glideTypingKey)
    defer {
      InputSchemePreference.scheme = previousScheme
      if let storedGlide {
        KeyboardLayoutPreference.defaults.set(storedGlide, forKey: KeyboardLayoutPreference.glideTypingKey)
      } else {
        KeyboardLayoutPreference.defaults.removeObject(forKey: KeyboardLayoutPreference.glideTypingKey)
      }
      GlideBeamEngine.shared.releaseForMemoryPressureSync()
    }

    GlideBeamEngine.shared.prepareAndWait()
    XCTAssertTrue(GlideBeamEngine.shared.isReady)
    GlideEnginePreference.choice = .glidebeam
    let controller = makeTwentySixKeyController(async: true)
    addTeardownBlock { controller.viewWillDisappear(false) }

    let frames = controller.glideGesture.keyFrames()
    let centers = Dictionary(uniqueKeysWithValues: zip(GlideTyping.letters, frames).map { ($0.0, CGPoint(x: $0.1.midX, y: $0.1.midY)) })
    let nihao = Self.trajectory(for: "nihao", centers: centers)
    controller.decodeGlideWithGlideBeamAsync(nihao, frames: frames, calibratedFrames: frames)
    activeProxy = second

    let gbDrained = expectation(description: "等待 GlideBeam 队列排空")
    GlideBeamEngine.shared.decodeScoredReadingsAsync(
      samples: nihao, letters: GlideTyping.letterCodes, frames: frames, limit: 1
    ) { _ in gbDrained.fulfill() }
    await fulfillment(of: [gbDrained], timeout: 10)

    let sessionDrained = expectation(description: "等待输入线程队列排空")
    MSIMEInputThread.shared.async { DispatchQueue.main.async { sessionDrained.fulfill() } }
    await fulfillment(of: [sessionDrained], timeout: 10)

    XCTAssertEqual(second.text, "保留原文")
    XCTAssertEqual(second.inserted, [])
    XCTAssertFalse(controller.hasComposition)
  }

  // MARK: - S5.2 模拟器真实 GlideBeam 基准导出（仅在显式设置 MSIME_S5_BENCH_OUT 时运行）

  private static func currentFootprintMB() -> Double? {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.stride / MemoryLayout<natural_t>.stride)
    let kr = withUnsafeMutablePointer(to: &info) { ptr in
      ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
        task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
      }
    }
    guard kr == KERN_SUCCESS else { return nil }
    return Double(info.phys_footprint) / 1_048_576.0
  }

  private struct S5DatasetProfile: Decodable {
    let kind: String
    let dx: Float?
    let dy: Float?
    let cut_ratio: Float?
    let jitter: Float?
    let seed: UInt64?
  }

  private struct S5DatasetEntry: Decodable {
    let id: String
    let split: String
    let category: String
    let strokes: [String]
    let expected: String
    let profile: S5DatasetProfile
  }

  private static func s4QwertyFrames() -> [(Character, CGRect)] {
    let rows: [(String, Float)] = [("qwertyuiop", 0.0), ("asdfghjkl", 0.5), ("zxcvbnm", 1.5)]
    let keyWidth: Float = 33.0
    let keyHeight: Float = 42.0
    let pitchX: Float = 39.0
    let pitchY: Float = 50.0
    var centers = [CGPoint](repeating: .zero, count: 26)
    for (rowIdx, (letters, indent)) in rows.enumerated() {
      for (colIdx, ch) in letters.enumerated() {
        let idx = Int(ch.asciiValue! - 97)
        let cx = (Float(colIdx) + indent) * pitchX + keyWidth * 0.5
        let cy = Float(rowIdx) * pitchY + keyHeight * 0.5
        centers[idx] = CGPoint(x: CGFloat(cx), y: CGFloat(cy))
      }
    }
    return GlideTyping.letters.enumerated().map { idx, ch in
      let c = centers[idx]
      return (ch, CGRect(x: c.x - CGFloat(keyWidth) * 0.5, y: c.y - CGFloat(keyHeight) * 0.5,
                         width: CGFloat(keyWidth), height: CGFloat(keyHeight)))
    }
  }

  private static func lcgSigned(_ state: inout UInt64) -> Float {
    state = state &* 6364136223846793005 &+ 1442695040888963407
    let unit = Float(UInt32(truncatingIfNeeded: state >> 32)) / Float(UInt32.max)
    return unit * 2.0 - 1.0
  }

  private static func synthS4Stroke(
    centers: [CGPoint],
    reading: String,
    profile: S5DatasetProfile
  ) -> [GlideTyping.Sample] {
    let keyWidth: Float = 33.0
    let keyHeight: Float = 42.0
    var raw: [(Float, Float)] = []
    for byte in reading.utf8 {
      if byte == 39 || byte < 97 || byte > 122 { continue }
      let p = centers[Int(byte - 97)]
      let pair = (Float(p.x), Float(p.y))
      if let last = raw.last, last.0 == pair.0, last.1 == pair.1 { continue }
      raw.append(pair)
    }
    guard raw.count >= 2 else { return [] }
    let rawCut = profile.cut_ratio ?? 0
    let cutRatio: Float = profile.kind == "corner_cut" ? min(max(rawCut, 0.10), 0.42) : 0.0
    var waypoints: [(Float, Float)] = []
    if cutRatio > 0 && raw.count >= 3 {
      waypoints.append(raw[0])
      for i in 1..<(raw.count - 1) {
        let prev = raw[i - 1]
        let cur = raw[i]
        let next = raw[i + 1]
        let a = (cur.0 + (prev.0 - cur.0) * cutRatio, cur.1 + (prev.1 - cur.1) * cutRatio)
        let b = (cur.0 + (next.0 - cur.0) * cutRatio, cur.1 + (next.1 - cur.1) * cutRatio)
        waypoints.append(a)
        waypoints.append(((a.0 + b.0) * 0.5, (a.1 + b.1) * 0.5))
        waypoints.append(b)
      }
      waypoints.append(raw[raw.count - 1])
    } else {
      waypoints = raw
    }
    var rng = (profile.seed ?? 0) ^ 0x9e3779b97f4a7c15
    let dxPx = (profile.dx ?? 0) * keyWidth
    let dyPx = (profile.dy ?? 0) * keyHeight
    let jxPx = (profile.jitter ?? 0) * keyWidth
    let jyPx = (profile.jitter ?? 0) * keyHeight
    var samples: [GlideTyping.Sample] = []
    var timeMs: UInt32 = 0
    let steps = 6
    for segIdx in 0..<(waypoints.count - 1) {
      let p0 = waypoints[segIdx]
      let p1 = waypoints[segIdx + 1]
      for step in 0...steps {
        if segIdx > 0 && step == 0 { continue }
        let t = Float(step) / Float(steps)
        var x = p0.0 + (p1.0 - p0.0) * t + dxPx
        var y = p0.1 + (p1.1 - p0.1) * t + dyPx
        if (profile.jitter ?? 0) > 0 {
          x += lcgSigned(&rng) * jxPx
          y += lcgSigned(&rng) * jyPx
        }
        samples.append(GlideTyping.Sample(x: CGFloat(x), y: CGFloat(y), milliseconds: Double(timeMs)))
        timeMs += 10
      }
    }
    return samples
  }

  func testS5GlideBeamSimulatorBenchmarkIfRequested() throws {
    let env = ProcessInfo.processInfo.environment
    guard let outPath = env["MSIME_S5_BENCH_OUT"], !outPath.isEmpty else {
      throw XCTSkip("仅在显式设置 MSIME_S5_BENCH_OUT 时运行 S5 基准采集")
    }
    let datasetDir = env["MSIME_S5_DATASET_DIR"]
      ?? "/Users/rayc/Desktop/iboard/docs/measurements/2026-12-17-ios-glide/s4-dataset-v1"
    let engine = GlideBeamEngine.shared

    // 1. 初始化成功率与物理内存测量（3 轮加载→解码→释放）
    engine.releaseForMemoryPressureSync()
    let baselineMemMB = Self.currentFootprintMB() ?? 0
    var initAttempts = 0
    var initSuccesses = 0
    var loadTimesMs: [Double] = []
    var loadedMemSamples: [Double] = []
    var releasedMemSamples: [Double] = []

    let framesPairs = Self.s4QwertyFrames()
    let letters = framesPairs.map { UInt32($0.0.asciiValue!) }
    let rects = framesPairs.map(\.1)
    let centers = rects.map { CGPoint(x: $0.midX, y: $0.midY) }
    let warmStroke = Self.trajectory(for: "nihao", centers: Dictionary(uniqueKeysWithValues: framesPairs.map { ($0.0, CGPoint(x: $0.1.midX, y: $0.1.midY)) }))

    for _ in 0..<3 {
      initAttempts += 1
      let t0 = CACurrentMediaTime()
      engine.prepareAndWait()
      let loadMs = (CACurrentMediaTime() - t0) * 1000.0
      loadTimesMs.append(loadMs)
      if engine.isReady, engine.decodeReading(samples: warmStroke, letters: letters, frames: rects) != nil {
        initSuccesses += 1
      }
      if let m = Self.currentFootprintMB() { loadedMemSamples.append(m) }
      engine.releaseForMemoryPressureSync()
      if let m = Self.currentFootprintMB() { releasedMemSamples.append(m) }
    }

    // 正式评测前重新加载词典
    engine.prepareAndWait()
    XCTAssertTrue(engine.isReady)

    // 2. 运行 dev_26key + holdout_26key，导出每笔 GlideBeam Top5 读音、真实分数与耗时
    var strokeExports: [[String: Any]] = []
    var firstStrokeMs: Double?
    var peakMemMB = Self.currentFootprintMB() ?? baselineMemMB
    let decoder = JSONDecoder()

    for fileName in ["dev_26key.jsonl", "holdout_26key.jsonl"] {
      let fileURL = URL(fileURLWithPath: datasetDir).appendingPathComponent(fileName)
      let raw = try String(contentsOf: fileURL, encoding: .utf8)
      for line in raw.split(separator: "\n") where !line.isEmpty {
        let entry = try decoder.decode(S5DatasetEntry.self, from: Data(line.utf8))
        for (strokeIdx, reading) in entry.strokes.enumerated() {
          let samples = Self.synthS4Stroke(centers: centers, reading: reading, profile: entry.profile)
          let t0 = CACurrentMediaTime()
          let scored = engine.decodeScoredReadings(samples: samples, letters: letters, frames: rects, limit: 5)
          let dtMs = (CACurrentMediaTime() - t0) * 1000.0
          if firstStrokeMs == nil { firstStrokeMs = dtMs }
          strokeExports.append([
            "id": entry.id,
            "split": entry.split,
            "stroke_idx": strokeIdx,
            "readings": scored.map(\.reading),
            "scores": scored.map(\.score),
            "gb_decode_ms": dtMs,
          ])
        }
      }
      if let m = Self.currentFootprintMB() { peakMemMB = max(peakMemMB, m) }
    }

    // 3. 同模拟器进程 FFI 端到端对比（dev_26key 前 100 条单笔）
    var simBuiltinLatencies: [Double] = []
    var simGlideBeamLatencies: [Double] = []
    var simBuiltinFirstMs: Double = 0
    var simGlideBeamFirstMs: Double = 0
    let tempStateDir = FileManager.default.temporaryDirectory.appendingPathComponent("s5-sim-state-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: tempStateDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempStateDir) }
    let session = MetasequoiaInputSessionBridge(stateRoot: tempStateDir)
    if true {
      let devURL = URL(fileURLWithPath: datasetDir).appendingPathComponent("dev_26key.jsonl")
      let devLines = try String(contentsOf: devURL, encoding: .utf8).split(separator: "\n").prefix(100)
      for (idx, line) in devLines.enumerated() {
        let entry = try decoder.decode(S5DatasetEntry.self, from: Data(line.utf8))
        guard let firstReading = entry.strokes.first else { continue }
        let samples = Self.synthS4Stroke(centers: centers, reading: firstReading, profile: entry.profile)
        _ = session.cancel()
        if let reqA = GlideTyping.request(frames: rects, samples: samples, bilingual: false) {
          let t0 = CACurrentMediaTime()
          _ = session.glide(reqA)
          let ms = (CACurrentMediaTime() - t0) * 1000.0
          if idx == 0 { simBuiltinFirstMs = ms }
          simBuiltinLatencies.append(ms)
        }
        _ = session.cancel()
        let tB0 = CACurrentMediaTime()
        let scored = engine.decodeScoredReadings(samples: samples, letters: letters, frames: rects, limit: 5)
        if let reqB = GlideTyping.request(
          frames: rects, samples: samples, bilingual: false,
          readings: scored.map(\.reading), readingScores: scored.map(\.score)
        ) {
          _ = session.glide(reqB)
        }
        let msB = (CACurrentMediaTime() - tB0) * 1000.0
        if idx == 0 { simGlideBeamFirstMs = msB }
        simGlideBeamLatencies.append(msB)
      }
    }

    func pct(_ values: [Double], _ p: Double) -> Double {
      let s = values.sorted()
      guard !s.isEmpty else { return 0 }
      let idx = min(s.count - 1, max(0, Int((Double(s.count - 1) * p).rounded())))
      return s[idx]
    }

    let payload: [String: Any] = [
      "environment": "iOS Simulator",
      "init_attempts": initAttempts,
      "init_successes": initSuccesses,
      "load_times_ms": loadTimesMs,
      "memory_mb": [
        "baseline": baselineMemMB,
        "after_load_avg": loadedMemSamples.reduce(0, +) / Double(max(1, loadedMemSamples.count)),
        "after_release_avg": releasedMemSamples.reduce(0, +) / Double(max(1, releasedMemSamples.count)),
        "peak_after_834": peakMemMB,
      ],
      "first_stroke_gb_decode_ms": firstStrokeMs ?? 0,
      "sim_ffi_e2e_100": [
        "builtin_first_ms": simBuiltinFirstMs,
        "builtin_p50_ms": pct(simBuiltinLatencies, 0.50),
        "builtin_p95_ms": pct(simBuiltinLatencies, 0.95),
        "glidebeam_first_ms": simGlideBeamFirstMs,
        "glidebeam_p50_ms": pct(simGlideBeamLatencies, 0.50),
        "glidebeam_p95_ms": pct(simGlideBeamLatencies, 0.95),
      ],
      "strokes": strokeExports,
    ]
    let outData = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
    try outData.write(to: URL(fileURLWithPath: outPath))
    engine.releaseForMemoryPressureSync()
  }
}
