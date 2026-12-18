import ObjectiveC
import UIKit
import XCTest

/// 走真实 `typeGlide` 的端到端测试：采样开关开启/关闭、阶段字段落盘、轨迹档位与笔序、敏感上下文跳过。
@MainActor
final class RenderPhaseTimelineIntegrationTests: XCTestCase {
  private final class MockProxy: NSObject, UITextDocumentProxy {
    var text = ""
    var inserted: [String] = []
    var documentIdentifier = UUID()
    var hidesDocumentIdentifier = false
    var isSecureTextEntry = false
    var keyboardType: UIKeyboardType = .default

    override func responds(to selector: Selector!) -> Bool {
      if hidesDocumentIdentifier && selector == #selector(getter: UITextDocumentProxy.documentIdentifier) {
        return false
      }
      return super.responds(to: selector)
    }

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

  private var storedGlide: Any?
  private var storedBilingual: Any?
  private var storedScheme = InputSchemePreference.scheme
  private var storedEngine = GlideEnginePreference.choice
  private var storedLayoutStyle = TouchKeyLayoutStyle.mirrored

  override func setUp() {
    super.setUp()
    enableAllInputSchemes()
    storedGlide = KeyboardLayoutPreference.defaults.object(forKey: KeyboardLayoutPreference.glideTypingKey)
    storedBilingual = KeyboardLayoutPreference.defaults.object(forKey: KeyboardLayoutPreference.bilingualGlideKey)
    storedScheme = InputSchemePreference.scheme
    storedEngine = GlideEnginePreference.choice
    storedLayoutStyle = TouchKeyLayoutStyle.mirrored
    GlideEnginePreference.choice = .msime
    KeyboardLayoutPreference.glideTyping = true
    KeyboardLayoutPreference.bilingualGlide = false
    RenderPhaseTimeline.pendingRecord = nil
    GlidePerformanceTimelineRecorder.shared.resetStrokeSequence()
  }

  override func tearDown() {
    InputSchemePreference.scheme = storedScheme
    GlideEnginePreference.choice = storedEngine
    TouchKeyLayoutStyle.mirrored = storedLayoutStyle
    if let storedGlide {
      KeyboardLayoutPreference.defaults.set(storedGlide, forKey: KeyboardLayoutPreference.glideTypingKey)
    } else {
      KeyboardLayoutPreference.defaults.removeObject(forKey: KeyboardLayoutPreference.glideTypingKey)
    }
    GlidePerformanceTimelineRecorder.shared.configure(directory: nil, enabled: false)
    if let storedBilingual {
      KeyboardLayoutPreference.defaults.set(storedBilingual, forKey: KeyboardLayoutPreference.bilingualGlideKey)
    } else {
      KeyboardLayoutPreference.defaults.removeObject(forKey: KeyboardLayoutPreference.bilingualGlideKey)
    }
    RenderPhaseTimeline.pendingRecord = nil
    super.tearDown()
  }

  private static func stroke(digits: [Int], frames: [CGRect]) -> [GlideTyping.Sample] {
    let points = digits.compactMap { digit -> CGPoint? in
      guard let index = GlideTyping.nineKeyRepresentativeIndex(forDigit: digit) else { return nil }
      let frame = frames[index]
      return CGPoint(x: frame.midX, y: frame.midY)
    }
    var samples: [GlideTyping.Sample] = []
    for (from, to) in zip(points, points.dropFirst()) {
      for step in 0..<8 {
        let t = CGFloat(step) / 8.0
        samples.append(.init(
          x: from.x + (to.x - from.x) * t,
          y: from.y + (to.y - from.y) * t,
          milliseconds: Double(samples.count) * 10))
      }
    }
    if let last = points.last {
      samples.append(.init(x: last.x, y: last.y, milliseconds: Double(samples.count) * 10))
    }
    return samples
  }

  private func makeDirectory() throws -> URL {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("render-phase-int-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
  }

  private func installProxy(_ proxy: MockProxy) throws -> () -> Void {
    let selector = #selector(getter: UIInputViewController.textDocumentProxy)
    let inherited = try XCTUnwrap(class_getInstanceMethod(UIInputViewController.self, selector))
    let original = method_getImplementation(inherited)
    let block: @convention(block) (AnyObject) -> AnyObject = { _ in proxy }
    let replacement = imp_implementationWithBlock(block)
    if !class_addMethod(KeyboardViewController.self, selector, replacement, method_getTypeEncoding(inherited)) {
      method_setImplementation(try XCTUnwrap(class_getInstanceMethod(KeyboardViewController.self, selector)), replacement)
    }
    return {
      if let own = class_getInstanceMethod(KeyboardViewController.self, selector) {
        method_setImplementation(own, original)
      }
      imp_removeBlock(replacement)
    }
  }

  private func makeController(scheme: ChineseInputScheme, async: Bool = false) -> KeyboardViewController {
    InputSchemePreference.scheme = scheme
    TouchKeyLayoutStyle.mirrored = TouchKeyLayoutStyle(nineKey: .iosNative)
    let controller = KeyboardViewController()
    controller.asynchronousInputEnabled = async
    controller.loadViewIfNeeded()
    controller.view.frame = CGRect(x: 0, y: 0, width: 390, height: KeyboardViewController.defaultKeyboardHeight)
    controller.viewWillAppear(false)
    controller.viewDidAppear(false)
    controller.view.layoutIfNeeded()
    if !controller.isChineseMode { controller.toggleInputMode(rememberChoice: false) }
    controller.glideTypingEnabled = true
    controller.bilingualGlideEnabled = false
    controller.view.layoutIfNeeded()
    return controller
  }

  private func parsedRows(_ url: URL) throws -> [[String: Any]] {
    let raw = try String(contentsOf: url, encoding: .utf8)
    return try raw.split(separator: "\n").map {
      try XCTUnwrap(JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any])
    }
  }

  /// 等 `viewWillAppear` 之后异步重读共享偏好的回调跑完，避免它把测试临时目录的录制配置改回去。
  private func waitForAsyncPreferencesReload() async {
    try? await Task.sleep(nanoseconds: 800_000_000)
  }

  private func waitForLineCount(_ url: URL, expected: Int = 1, timeout: TimeInterval = 3) async -> [[String: Any]] {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
      if let rows = try? parsedRows(url), rows.count >= expected { return rows }
      try? await Task.sleep(nanoseconds: 30_000_000)
    }
    return (try? parsedRows(url)) ?? []
  }

  func testEnabledRecordingWritesNinePhaseKeysAndDiagnostics() async throws {
    let proxy = MockProxy()
    let restoreProxy = try installProxy(proxy)
    defer { restoreProxy() }
    let dir = try makeDirectory()
    defer { try? FileManager.default.removeItem(at: dir) }

    let controller = makeController(scheme: .nineKey)
    defer { controller.viewWillDisappear(false); controller.viewDidDisappear(false) }
    await waitForAsyncPreferencesReload()
    let recorder = GlidePerformanceTimelineRecorder.shared
    recorder.configure(directory: dir.path, enabled: true)
    defer { recorder.configure(directory: nil, enabled: false) }

    let frames = controller.currentNineKeyGlideFrames()
    XCTAssertEqual(frames.count, 26, "九键滑行键框应可用")
    guard frames.count == 26 else { return }
    controller.typeGlide(Self.stroke(digits: [9, 4, 3], frames: frames), frames: frames)
    XCTAssertTrue(controller.hasComposition, "九键滑行应产生组字")

    let url = try XCTUnwrap(GlidePerformanceTimelineRecorder.url(in: dir.path))
    let rows = await waitForLineCount(url)
    XCTAssertEqual(rows.count, 1)
    guard let row = rows.first else { return }

    let phaseKeys = [
      "render_phase_state_update_ms", "render_phase_candidate_merge_ms",
      "render_phase_candidate_strip_ms", "render_phase_panel_annotations_ms",
      "render_phase_spelling_strip_ms", "render_phase_glosses_ms",
      "render_phase_online_candidates_ms", "render_phase_tail_ms",
      "render_phase_other_ms",
    ]
    var sum = 0.0
    for key in phaseKeys {
      let value = try XCTUnwrap(row[key] as? Double, "缺少 \(key)")
      XCTAssertGreaterThanOrEqual(value, 0, "\(key) 不能为负")
      sum += value
    }
    let renderMs = try XCTUnwrap(row["render_ms"] as? Double)
    XCTAssertLessThanOrEqual(sum, renderMs + 0.1, "九段之和不能超过同一行的 render_ms（含舍入容差）")
    XCTAssertNotNil(row["sample_count_bucket"] as? String)
    XCTAssertEqual(row["stroke_index"] as? Int, 0)
    XCTAssertEqual(row["strokes_since_grid_change"] as? Int, 0)
  }

  func testDisabledRecordingOmitsKeysAndLeavesNoPendingRecord() async throws {
    let proxy = MockProxy()
    let restoreProxy = try installProxy(proxy)
    defer { restoreProxy() }
    let dir = try makeDirectory()
    defer { try? FileManager.default.removeItem(at: dir) }

    let controller = makeController(scheme: .nineKey)
    defer { controller.viewWillDisappear(false); controller.viewDidDisappear(false) }
    await waitForAsyncPreferencesReload()
    let recorder = GlidePerformanceTimelineRecorder.shared
    recorder.configure(directory: dir.path, enabled: false)
    defer { recorder.configure(directory: nil, enabled: false) }
    var stub = RenderPhaseTimeline(isRecording: true, clock: { 0 })
    RenderPhaseTimeline.pendingRecord = stub.finish()
    XCTAssertNotNil(RenderPhaseTimeline.pendingRecord)

    let frames = controller.currentNineKeyGlideFrames()
    guard frames.count == 26 else { return }
    controller.typeGlide(Self.stroke(digits: [9, 4, 3], frames: frames), frames: frames)

    let url = try XCTUnwrap(GlidePerformanceTimelineRecorder.url(in: dir.path))
    XCTAssertFalse(FileManager.default.fileExists(atPath: url.path), "关闭录制时不应写出时间线")
    XCTAssertNil(RenderPhaseTimeline.takePendingRecord(), "关闭采样时 render() 不得残留旧结果")
  }

  func testSensitiveContextSkipsPhaseRecord() async throws {
    let proxy = MockProxy()
    let restoreProxy = try installProxy(proxy)
    defer { restoreProxy() }
    let dir = try makeDirectory()
    defer { try? FileManager.default.removeItem(at: dir) }

    // 场景 1：隐私闸关闭（隐私模式打开）
    KeyboardPrivacyPreference.incognito = true
    defer { KeyboardPrivacyPreference.incognito = false }
    let controller = makeController(scheme: .nineKey)
    defer { controller.viewWillDisappear(false); controller.viewDidDisappear(false) }
    controller.incognito = true
    let recorder = GlidePerformanceTimelineRecorder.shared
    recorder.configure(directory: dir.path, enabled: true)
    defer { recorder.configure(directory: nil, enabled: false) }

    let frames = controller.currentNineKeyGlideFrames()
    guard frames.count == 26 else { return }
    controller.typeGlide(Self.stroke(digits: [9, 4, 3], frames: frames), frames: frames)
    let url = try XCTUnwrap(GlidePerformanceTimelineRecorder.url(in: dir.path))
    XCTAssertFalse(FileManager.default.fileExists(atPath: url.path), "隐私模式下不写时间线")

    // 场景 2：文档身份缺失
    proxy.hidesDocumentIdentifier = true
    controller.incognito = false
    KeyboardPrivacyPreference.incognito = false
    controller.typeGlide(Self.stroke(digits: [9, 4, 3], frames: frames), frames: frames)
    XCTAssertFalse(FileManager.default.fileExists(atPath: url.path), "无文档身份时不写时间线")
  }

  func testAsyncEnabledRecordingWritesEnginePhaseKeys() async throws {
    let proxy = MockProxy()
    let restoreProxy = try installProxy(proxy)
    defer { restoreProxy() }
    let dir = try makeDirectory()
    defer { try? FileManager.default.removeItem(at: dir) }

    KeyboardPrivacyPreference.incognito = false
    let controller = makeController(scheme: .nineKey, async: true)
    defer { controller.viewWillDisappear(false); controller.viewDidDisappear(false) }
    await waitForAsyncPreferencesReload()
    let recorder = GlidePerformanceTimelineRecorder.shared
    recorder.configure(directory: dir.path, enabled: true)
    defer { recorder.configure(directory: nil, enabled: false) }

    let frames = controller.currentNineKeyGlideFrames()
    XCTAssertEqual(frames.count, 26, "九键滑行键框应可用")
    guard frames.count == 26 else { return }
    controller.typeGlide(Self.stroke(digits: [9, 4, 3], frames: frames), frames: frames)

    let url = try XCTUnwrap(GlidePerformanceTimelineRecorder.url(in: dir.path))
    let rows = await waitForLineCount(url)
    XCTAssertEqual(rows.count, 1)
    guard let row = rows.first else { return }
    XCTAssertEqual(row["delivery_path"] as? String, "async")
    XCTAssertNotNil(row["engine_phase_ffi_ms"] as? Double, "异步路径应写出 engine_phase_ffi_ms")
    XCTAssertNotNil(row["engine_page_faults"] as? Int, "异步路径应写出 engine_page_faults")
    let engineMs = try XCTUnwrap(row["engine_ms"] as? Double)
    let ffiMs = try XCTUnwrap(row["engine_phase_ffi_ms"] as? Double)
    let decodeMs = row["engine_phase_decode_ms"] as? Double
    let snapshotMs = row["engine_phase_snapshot_ms"] as? Double
    let phaseSum = ffiMs + (decodeMs ?? 0) + (snapshotMs ?? 0)
    XCTAssertLessThanOrEqual(phaseSum, engineMs + 0.5, "三段之和不能显著超过同一行的 engine_ms")
  }

  func testAsyncDisabledRecordingWritesNoPhaseKeys() async throws {
    let proxy = MockProxy()
    let restoreProxy = try installProxy(proxy)
    defer { restoreProxy() }
    let dir = try makeDirectory()
    defer { try? FileManager.default.removeItem(at: dir) }

    KeyboardPrivacyPreference.incognito = false
    let controller = makeController(scheme: .nineKey, async: true)
    defer { controller.viewWillDisappear(false); controller.viewDidDisappear(false) }
    await waitForAsyncPreferencesReload()
    let recorder = GlidePerformanceTimelineRecorder.shared
    recorder.configure(directory: dir.path, enabled: false)
    defer { recorder.configure(directory: nil, enabled: false) }

    let frames = controller.currentNineKeyGlideFrames()
    guard frames.count == 26 else { return }
    controller.typeGlide(Self.stroke(digits: [9, 4, 3], frames: frames), frames: frames)

    let url = try XCTUnwrap(GlidePerformanceTimelineRecorder.url(in: dir.path))
    XCTAssertFalse(FileManager.default.fileExists(atPath: url.path), "关闭采样时不应写出时间线")
  }

  func testSyncEnabledRecordingOmitsEnginePhaseKeys() async throws {
    let proxy = MockProxy()
    let restoreProxy = try installProxy(proxy)
    defer { restoreProxy() }
    let dir = try makeDirectory()
    defer { try? FileManager.default.removeItem(at: dir) }

    KeyboardPrivacyPreference.incognito = false
    let controller = makeController(scheme: .nineKey, async: false)
    defer { controller.viewWillDisappear(false); controller.viewDidDisappear(false) }
    await waitForAsyncPreferencesReload()
    let recorder = GlidePerformanceTimelineRecorder.shared
    recorder.configure(directory: dir.path, enabled: true)
    defer { recorder.configure(directory: nil, enabled: false) }

    let frames = controller.currentNineKeyGlideFrames()
    guard frames.count == 26 else { return }
    controller.typeGlide(Self.stroke(digits: [9, 4, 3], frames: frames), frames: frames)

    let url = try XCTUnwrap(GlidePerformanceTimelineRecorder.url(in: dir.path))
    let rows = await waitForLineCount(url)
    guard let row = rows.first else { return }
    for key in [
      "engine_phase_ffi_ms", "engine_phase_decode_ms",
      "engine_phase_snapshot_ms", "engine_page_faults",
    ] {
      XCTAssertNil(row[key], "同步路径不应写出 \(key)")
    }
  }

  func testStrokeSequenceAdvancesAcrossTwoTypeGlides() async throws {
    let proxy = MockProxy()
    let restoreProxy = try installProxy(proxy)
    defer { restoreProxy() }
    let dir = try makeDirectory()
    defer { try? FileManager.default.removeItem(at: dir) }

    KeyboardPrivacyPreference.incognito = false
    let controller = makeController(scheme: .nineKey)
    defer { controller.viewWillDisappear(false); controller.viewDidDisappear(false) }
    await waitForAsyncPreferencesReload()
    let recorder = GlidePerformanceTimelineRecorder.shared
    recorder.configure(directory: dir.path, enabled: true)
    defer { recorder.configure(directory: nil, enabled: false) }

    let frames = controller.currentNineKeyGlideFrames()
    guard frames.count == 26 else { return }
    controller.typeGlide(Self.stroke(digits: [9, 4, 3], frames: frames), frames: frames)
    controller.typeGlide(Self.stroke(digits: [9, 4, 3], frames: frames), frames: frames)

    let url = try XCTUnwrap(GlidePerformanceTimelineRecorder.url(in: dir.path))
    let rows = await waitForLineCount(url, expected: 2)
    XCTAssertEqual(rows.count, 2)
    guard rows.count == 2 else { return }
    XCTAssertEqual(rows[0]["stroke_index"] as? Int, 0)
    XCTAssertEqual(rows[1]["stroke_index"] as? Int, 1)
    XCTAssertEqual(rows[0]["strokes_since_grid_change"] as? Int, 0)
    XCTAssertEqual(rows[1]["strokes_since_grid_change"] as? Int, 1)
  }
}
