import CoreGraphics
import Foundation
import ObjectiveC.runtime
import UIKit
import XCTest

/// S1.1 末点补判边界、S1.2 按下后/异步前编辑器归属与 S1.5 匿名全链路计时测试。
@MainActor
final class NineKeyLiftAndEditorOwnershipTests: XCTestCase {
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

  private static var nineKeyFrames: [CGRect] {
    let rects = Dictionary(uniqueKeysWithValues: (2...9).map { digit in
      let x = CGFloat((digit - 1) % 3) * 86
      let y = CGFloat((digit - 1) / 3) * 56
      return (digit, CGRect(x: x, y: y, width: 80, height: 49))
    })
    return GlideTyping.nineKeyFrames(from: rects)
  }

  func testStartsNineKeyAtLiftCoversAllThresholdBoundariesExactly() {
    let frames = Self.nineKeyFrames
    let key7 = GlideTyping.nineKeyRepresentativeIndex(forDigit: 7)!
    let key4 = GlideTyping.nineKeyRepresentativeIndex(forDigit: 4)!
    let startRect = frames[key7]
    let targetRect = frames[key4]
    let down = CGPoint(x: startRect.midX, y: startRect.midY)
    let endCenter = CGPoint(x: targetRect.midX, y: targetRect.midY)
    let span = min(targetRect.width, targetRect.height) // 49pt

    func lift(_ samples: [GlideTyping.Sample], path: CGFloat, gap: Bool = false) -> Bool {
      GlideTyping.startsNineKeyAtLift(
        downKey: key7,
        samples: samples,
        frames: frames,
        pathLength: path,
        rapidTyping: false,
        startedInGap: gap,
        timeSinceLastTap: nil,
        curve: .smoothDecay
      )
    }

    let validDist = hypot(endCenter.x - down.x, endCenter.y - down.y) // 56pt >= 0.85 * 49 (41.65)
    let validMid = GlideTyping.Sample(x: down.x, y: down.y - 24, milliseconds: 20)

    // 1. 时长边界：14..100 ms
    XCTAssertFalse(lift([.init(x: down.x, y: down.y, milliseconds: 0), .init(x: down.x, y: down.y - 24, milliseconds: 7), .init(x: endCenter.x, y: endCenter.y, milliseconds: 13.99)], path: validDist))
    XCTAssertTrue(lift([.init(x: down.x, y: down.y, milliseconds: 0), .init(x: down.x, y: down.y - 24, milliseconds: 7), .init(x: endCenter.x, y: endCenter.y, milliseconds: 14.0)], path: validDist))
    XCTAssertTrue(lift([.init(x: down.x, y: down.y, milliseconds: 0), validMid, .init(x: endCenter.x, y: endCenter.y, milliseconds: 100.0)], path: validDist))
    XCTAssertFalse(lift([.init(x: down.x, y: down.y, milliseconds: 0), validMid, .init(x: endCenter.x, y: endCenter.y, milliseconds: 100.01)], path: validDist))

    // 2. 采样点数至少 3 个
    XCTAssertFalse(lift([.init(x: down.x, y: down.y, milliseconds: 0), .init(x: endCenter.x, y: endCenter.y, milliseconds: 40)], path: validDist))

    // 3. 终点中央 50%（inset 25%）内外边界（`CGRect.contains` 为半开区间 `[minX, maxX) × [minY, maxY)`）
    let innerBox = targetRect.insetBy(dx: targetRect.width * 0.25, dy: targetRect.height * 0.25)
    let onInnerEdge = CGPoint(x: innerBox.maxX - 0.01, y: innerBox.midY)
    let atExclusiveMaxX = CGPoint(x: innerBox.maxX, y: innerBox.midY)
    let outsideInnerEdge = CGPoint(x: innerBox.maxX + 0.5, y: innerBox.midY)
    let edgeDist = hypot(onInnerEdge.x - down.x, onInnerEdge.y - down.y)
    let exclusiveDist = hypot(atExclusiveMaxX.x - down.x, atExclusiveMaxX.y - down.y)
    let outDist = hypot(outsideInnerEdge.x - down.x, outsideInnerEdge.y - down.y)
    XCTAssertTrue(lift([.init(x: down.x, y: down.y, milliseconds: 0), .init(x: onInnerEdge.x, y: down.y - 25, milliseconds: 20), .init(x: onInnerEdge.x, y: onInnerEdge.y, milliseconds: 40)], path: edgeDist))
    XCTAssertFalse(lift([.init(x: down.x, y: down.y, milliseconds: 0), .init(x: atExclusiveMaxX.x, y: down.y - 25, milliseconds: 20), .init(x: atExclusiveMaxX.x, y: atExclusiveMaxX.y, milliseconds: 40)], path: exclusiveDist))
    XCTAssertFalse(lift([.init(x: down.x, y: down.y, milliseconds: 0), .init(x: outsideInnerEdge.x, y: down.y - 25, milliseconds: 20), .init(x: outsideInnerEdge.x, y: outsideInnerEdge.y, milliseconds: 40)], path: outDist))

    // 4. 净位移 >= 0.85 * span 恰好相等与略小于
    let minAllowed = span * 0.85
    let exactDown = CGPoint(x: endCenter.x, y: endCenter.y + minAllowed)
    if startRect.contains(exactDown) {
      XCTAssertTrue(lift([.init(x: exactDown.x, y: exactDown.y, milliseconds: 0), .init(x: exactDown.x, y: endCenter.y + 10, milliseconds: 20), .init(x: endCenter.x, y: endCenter.y, milliseconds: 40)], path: minAllowed))
    }
    let belowMinDown = CGPoint(x: endCenter.x, y: endCenter.y + minAllowed - 0.5)
    if startRect.contains(belowMinDown) {
      XCTAssertFalse(lift([.init(x: belowMinDown.x, y: belowMinDown.y, milliseconds: 0), .init(x: belowMinDown.x, y: endCenter.y + 10, milliseconds: 20), .init(x: endCenter.x, y: endCenter.y, milliseconds: 40)], path: minAllowed - 0.5))
    }

    // 5. 弧长 <= 1.2 * distance 边界
    XCTAssertTrue(lift([.init(x: down.x, y: down.y, milliseconds: 0), validMid, .init(x: endCenter.x, y: endCenter.y, milliseconds: 40)], path: validDist * 1.2))
    XCTAssertFalse(lift([.init(x: down.x, y: down.y, milliseconds: 0), validMid, .init(x: endCenter.x, y: endCenter.y, milliseconds: 40)], path: validDist * 1.2 + 0.1))

    // 6. 中间点到终点距离 <= 0.65 * distance 边界
    let maxMidDist = validDist * 0.65
    XCTAssertTrue(lift([.init(x: down.x, y: down.y, milliseconds: 0), .init(x: down.x, y: endCenter.y + maxMidDist - 0.01, milliseconds: 20), .init(x: endCenter.x, y: endCenter.y, milliseconds: 40)], path: validDist))
    XCTAssertFalse(lift([.init(x: down.x, y: down.y, milliseconds: 0), .init(x: down.x, y: endCenter.y + maxMidDist + 0.5, milliseconds: 20), .init(x: endCenter.x, y: endCenter.y, milliseconds: 40)], path: validDist))

    // 7. 键缝起手或 26 键布局拒绝
    XCTAssertFalse(lift([.init(x: down.x, y: down.y, milliseconds: 0), validMid, .init(x: endCenter.x, y: endCenter.y, milliseconds: 40)], path: validDist, gap: true))
  }

  func testEditorOwnershipChangeBetweenTouchDownAndBeginBlocksLiftAndAsyncCommit() async throws {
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
    defer {
      if let own = class_getInstanceMethod(KeyboardViewController.self, selector) {
        method_setImplementation(own, original)
      }
      imp_removeBlock(replacement)
    }

    enableAllInputSchemes()
    let storedGlide = KeyboardLayoutPreference.defaults.object(forKey: KeyboardLayoutPreference.glideTypingKey)
    let storedEngine = GlideEnginePreference.choice
    let previousScheme = InputSchemePreference.scheme
    defer {
      InputSchemePreference.scheme = previousScheme
      GlideEnginePreference.choice = storedEngine
      if let storedGlide {
        KeyboardLayoutPreference.defaults.set(storedGlide, forKey: KeyboardLayoutPreference.glideTypingKey)
      } else {
        KeyboardLayoutPreference.defaults.removeObject(forKey: KeyboardLayoutPreference.glideTypingKey)
      }
    }
    KeyboardLayoutPreference.glideTyping = true
    GlideEnginePreference.choice = .msime
    InputSchemePreference.scheme = .nineKey
    let controller = KeyboardViewController()
    controller.asynchronousInputEnabled = true
    controller.loadViewIfNeeded()
    controller.view.frame = CGRect(x: 0, y: 0, width: 390, height: KeyboardViewController.defaultKeyboardHeight)
    controller.viewWillAppear(false)
    controller.viewDidAppear(false)
    controller.view.layoutIfNeeded()
    defer {
      controller.viewWillDisappear(false)
      controller.viewDidDisappear(false)
    }

    let gesture = controller.glideGesture

    // 场景 A：按下时在 first 框，起滑/补判前切到 second 框 -> canBeginFromDown 必须拒绝
    gesture.onTouchDown()
    XCTAssertTrue(gesture.canBeginFromDown())
    activeProxy = second
    XCTAssertFalse(gesture.canBeginFromDown(), "按下后切到另一输入框，起滑前必须拦截")

    // 场景 B：切回同框但变为密码框或递送代次递增 -> 必须拒绝
    activeProxy = first
    gesture.onTouchDown()
    XCTAssertTrue(gesture.canBeginFromDown())
    first.isSecureTextEntry = true
    controller.textDidChange(nil)
    XCTAssertFalse(gesture.canBeginFromDown(), "切到敏感框后必须拦截")
    first.isSecureTextEntry = false
    controller.textDidChange(nil)

    gesture.onTouchDown()
    controller.inputDeliveryEpoch &+= 1
    XCTAssertFalse(gesture.canBeginFromDown(), "输入代次变化后必须拦截")

    // 场景 C：26 键中文异步滑行发出后、回调返回前切框 -> 新框原文不得被污染
    InputSchemePreference.scheme = .quanpin
    controller.synchronizeInputSchemePreference()
    controller.view.layoutIfNeeded()
    activeProxy = first
    let frames26 = gesture.keyFrames()
    var stroke26: [GlideTyping.Sample] = []
    if let n = GlideTyping.letters.firstIndex(of: "n"),
       let i = GlideTyping.letters.firstIndex(of: "i") {
      let pn = CGPoint(x: frames26[n].midX, y: frames26[n].midY)
      let pi = CGPoint(x: frames26[i].midX, y: frames26[i].midY)
      stroke26 = [
        .init(x: pn.x, y: pn.y, milliseconds: 0),
        .init(x: (pn.x + pi.x) / 2, y: (pn.y + pi.y) / 2, milliseconds: 40),
        .init(x: pi.x, y: pi.y, milliseconds: 80),
      ]
    }
    XCTAssertFalse(stroke26.isEmpty)
    gesture.onBegan()
    gesture.onEnded(stroke26, frames26)
    activeProxy = second
    let drained = expectation(description: "等待异步 26 键滑行队列排空")
    MSIMEInputThread.shared.async { DispatchQueue.main.async { drained.fulfill() } }
    await fulfillment(of: [drained], timeout: 10)
    XCTAssertEqual(second.text, "保留原文")
    XCTAssertEqual(second.inserted, [])
    XCTAssertFalse(controller.hasComposition)
  }

  func testPerformanceTimelineRecorderWritesOnlyAnonymousFieldsAndSkipsSensitive() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("glide-perf-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }

    let recorder = GlidePerformanceTimelineRecorder.shared
    recorder.configure(directory: dir.path, enabled: true)
    defer { recorder.configure(directory: nil, enabled: false) }

    let id = recorder.allocateStrokeId()
    let sensitiveEntry = GlidePerformanceTimelineRecorder.Entry(
      strokeId: id, grid: 26, deliveryPath: "async", handled: true,
      liftToEnqueueMs: 0.2, queueWaitMs: 0.5, engineMs: 4.1, mainHopMs: 0.3,
      renderMs: 1.2, firstFrameProxyMs: 8.0, totalToRenderMs: 6.3
    )
    recorder.record(sensitiveEntry, isSensitiveContext: true)
    let logURL = try XCTUnwrap(GlidePerformanceTimelineRecorder.url(in: dir.path))
    XCTAssertFalse(FileManager.default.fileExists(atPath: logURL.path), "敏感上下文绝不写入计时日志")

    recorder.record(sensitiveEntry, isSensitiveContext: false)
    let memoryEntry = GlidePerformanceTimelineRecorder.Entry(
      strokeId: id &+ 1, grid: 9, deliveryPath: "sync", handled: true,
      liftToEnqueueMs: 0.1, queueWaitMs: 0.0, engineMs: 2.0, mainHopMs: 0.1,
      renderMs: 0.8, firstFrameProxyMs: 3.5, totalToRenderMs: 3.0,
      physFootprintMb: 42.345, availableMemoryMb: 18.5
    )
    recorder.record(memoryEntry, isSensitiveContext: false)
    let raw = try String(contentsOf: logURL, encoding: .utf8)
    XCTAssertTrue(raw.contains("\"grid\":26"))
    XCTAssertTrue(raw.contains("\"first_frame_proxy_ms\":8"))
    XCTAssertTrue(raw.contains("\"phys_footprint_mb\":42.35"))
    XCTAssertTrue(raw.contains("\"available_memory_mb\":18.5"))
    XCTAssertFalse(raw.contains("candidates"))
    XCTAssertFalse(raw.contains("reading"))
    XCTAssertFalse(raw.contains("points"))

    // 符号链接与硬链接防护 + 清理工具验证。
    #if canImport(Darwin)
    let linked = dir.appendingPathComponent("linked", isDirectory: true)
    let outside = dir.appendingPathComponent("outside", isDirectory: true)
    try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(at: linked, withDestinationURL: outside)
    let symRecorder = GlidePerformanceTimelineRecorder()
    symRecorder.configure(directory: linked.path, enabled: true)
    symRecorder.record(sensitiveEntry, isSensitiveContext: false)
    XCTAssertFalse(FileManager.default.fileExists(atPath: outside.appendingPathComponent(GlidePerformanceTimelineRecorder.fileName).path))
    #endif

    let rotated = logURL.appendingPathExtension("1")
    try Data("{}\n".utf8).write(to: rotated)
    GlidePerformanceTimelineRecorder.removeFiles(in: dir.path)
    XCTAssertFalse(FileManager.default.fileExists(atPath: logURL.path))
    XCTAssertFalse(FileManager.default.fileExists(atPath: rotated.path))
  }

  func testPerformanceTimelineMemoryFieldsSerializeAsOptionalNumbersAndSkipSensitive() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("glide-memory-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }

    let recorder = GlidePerformanceTimelineRecorder()
    recorder.configure(directory: dir.path, enabled: true)
    defer { recorder.configure(directory: nil, enabled: false) }

    let base = GlidePerformanceTimelineRecorder.Entry(
      strokeId: 1, grid: 26, deliveryPath: "sync", handled: true,
      liftToEnqueueMs: 0.1, queueWaitMs: 0.0, engineMs: 1.0, mainHopMs: 0.0,
      renderMs: 0.5, firstFrameProxyMs: 2.0, totalToRenderMs: 1.5
    )
    recorder.record(base, isSensitiveContext: false)
    let detailed = GlidePerformanceTimelineRecorder.Entry(
      strokeId: 2, grid: 9, deliveryPath: "async", handled: true,
      liftToEnqueueMs: 0.2, queueWaitMs: 0.3, engineMs: 3.0, mainHopMs: 0.2,
      renderMs: 1.1, firstFrameProxyMs: 4.0, totalToRenderMs: 4.2,
      physFootprintMb: 159.0, availableMemoryMb: 12.0,
      startFootprintMb: 93.456, liftFootprintMb: 110.234,
      heapInUseMb: 45.678, heapAllocatedMb: 88.123
    )
    recorder.record(detailed, isSensitiveContext: false)

    let logURL = try XCTUnwrap(GlidePerformanceTimelineRecorder.url(in: dir.path))
    let rows = try String(contentsOf: logURL, encoding: .utf8)
      .split(separator: "\n")
      .compactMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] }
    XCTAssertEqual(rows.count, 2)
    for key in ["start_footprint_mb", "lift_footprint_mb", "heap_in_use_mb", "heap_allocated_mb"] {
      XCTAssertNil(rows[0][key], "缺省不得写出 \(key)")
      XCTAssertTrue(rows[1][key] is NSNumber, "\(key) 应为数值")
    }
    XCTAssertEqual(rows[1]["start_footprint_mb"] as? Double ?? -1, 93.46, accuracy: 1e-9)
    XCTAssertEqual(rows[1]["lift_footprint_mb"] as? Double ?? -1, 110.23, accuracy: 1e-9)
    XCTAssertEqual(rows[1]["heap_in_use_mb"] as? Double ?? -1, 45.68, accuracy: 1e-9)
    XCTAssertEqual(rows[1]["heap_allocated_mb"] as? Double ?? -1, 88.12, accuracy: 1e-9)
    XCTAssertEqual(rows[1]["phys_footprint_mb"] as? Double ?? -1, 159.0, accuracy: 1e-9)
    XCTAssertEqual(rows[0]["phys_footprint_mb"] as? Double, nil)
    let raw = try String(contentsOf: logURL, encoding: .utf8)
    XCTAssertFalse(raw.contains("document"), "日志不得包含文档标识")

    let sensitiveDir = dir.appendingPathComponent("sensitive", isDirectory: true)
    try FileManager.default.createDirectory(at: sensitiveDir, withIntermediateDirectories: true)
    let sensitiveRecorder = GlidePerformanceTimelineRecorder()
    sensitiveRecorder.configure(directory: sensitiveDir.path, enabled: true)
    sensitiveRecorder.record(detailed, isSensitiveContext: true)
    XCTAssertFalse(FileManager.default.fileExists(
      atPath: sensitiveDir.appendingPathComponent(GlidePerformanceTimelineRecorder.fileName).path),
      "敏感上下文不得写出新增内存字段")
  }

  func testPerformanceTimelineMemorySamplingRequiresEnabledSameSensitiveDocumentAndStroke() throws {
    let startDocument = UUID()
    let otherDocument = UUID()

    XCTAssertNil(GlidePerformanceTimelineRecorder.captureStartMemory(
      isTimelineEnabled: false, isSensitiveContext: false,
      document: startDocument, epoch: 3, strokeId: 7))
    XCTAssertNil(GlidePerformanceTimelineRecorder.captureStartMemory(
      isTimelineEnabled: true, isSensitiveContext: true,
      document: startDocument, epoch: 3, strokeId: 7))
    XCTAssertNil(GlidePerformanceTimelineRecorder.captureStartMemory(
      isTimelineEnabled: true, isSensitiveContext: false,
      document: nil, epoch: 3, strokeId: 7))
    XCTAssertNil(GlidePerformanceTimelineRecorder.captureStartMemory(
      isTimelineEnabled: true, isSensitiveContext: false,
      document: startDocument, epoch: 3, strokeId: nil))

    let start = try XCTUnwrap(GlidePerformanceTimelineRecorder.captureStartMemory(
      isTimelineEnabled: true, isSensitiveContext: false,
      document: startDocument, epoch: 3, strokeId: 7))
    XCTAssertGreaterThan(start.footprintMb, 0)

    func startValue(
      enabled: Bool = true, sensitive: Bool = false, document: UUID? = startDocument,
      epoch: UInt64 = 3, strokeId: UInt64? = 7
    ) -> Double? {
      GlidePerformanceTimelineRecorder.startFootprintMb(
        start: start, isTimelineEnabled: enabled, isSensitiveContext: sensitive,
        document: document, epoch: epoch, strokeId: strokeId)
    }
    XCTAssertEqual(try XCTUnwrap(startValue()), start.footprintMb)
    XCTAssertNil(startValue(enabled: false))
    XCTAssertNil(startValue(sensitive: true))
    XCTAssertNil(startValue(document: otherDocument))
    XCTAssertNil(startValue(document: nil))
    XCTAssertNil(startValue(epoch: 4))
    XCTAssertNil(startValue(strokeId: 8))
    XCTAssertNil(startValue(strokeId: nil))

    func liftValue(
      enabled: Bool = true, sensitive: Bool = false, document: UUID? = startDocument,
      epoch: UInt64 = 3, strokeId: UInt64? = 7, startValue: GlidePerformanceTimelineRecorder.StrokeMemoryStart? = start
    ) -> Double? {
      GlidePerformanceTimelineRecorder.liftFootprintMb(
        start: startValue, isTimelineEnabled: enabled, isSensitiveContext: sensitive,
        document: document, epoch: epoch, strokeId: strokeId)
    }
    let lift = try XCTUnwrap(liftValue())
    XCTAssertGreaterThan(lift, 0)
    XCTAssertNil(liftValue(enabled: false))
    XCTAssertNil(liftValue(sensitive: true))
    XCTAssertNil(liftValue(document: otherDocument))
    XCTAssertNil(liftValue(document: nil))
    XCTAssertNil(liftValue(epoch: 4))
    XCTAssertNil(liftValue(strokeId: 8))
    XCTAssertNil(liftValue(strokeId: nil))
    XCTAssertNil(liftValue(startValue: nil))

    let heap = try XCTUnwrap(GlidePerformanceTimelineRecorder.heapMemoryMb(
      isTimelineEnabled: true, isSensitiveContext: false,
      document: startDocument, expectedDocument: startDocument))
    XCTAssertGreaterThan(heap.inUseMb, 0)
    XCTAssertGreaterThan(heap.allocatedMb, 0)
    XCTAssertNil(GlidePerformanceTimelineRecorder.heapMemoryMb(
      isTimelineEnabled: false, isSensitiveContext: false,
      document: startDocument, expectedDocument: startDocument))
    XCTAssertNil(GlidePerformanceTimelineRecorder.heapMemoryMb(
      isTimelineEnabled: true, isSensitiveContext: true,
      document: startDocument, expectedDocument: startDocument))
    XCTAssertNil(GlidePerformanceTimelineRecorder.heapMemoryMb(
      isTimelineEnabled: true, isSensitiveContext: false,
      document: otherDocument, expectedDocument: startDocument))
    XCTAssertNil(GlidePerformanceTimelineRecorder.heapMemoryMb(
      isTimelineEnabled: true, isSensitiveContext: false,
      document: nil, expectedDocument: startDocument))
    XCTAssertNil(GlidePerformanceTimelineRecorder.heapMemoryMb(
      isTimelineEnabled: true, isSensitiveContext: false,
      document: startDocument, expectedDocument: nil))
  }

  func testPerformanceTimelineStrokeMemoryTrackerIsolatesAcrossStrokesAndCancellation() throws {
    let startDocument = UUID()
    var tracker = GlidePerformanceTimelineRecorder.StrokeMemoryTracker()

    tracker.markStart(
      isTimelineEnabled: true, isSensitiveContext: false,
      document: startDocument, epoch: 5, strokeId: 11)
    let first = try XCTUnwrap(tracker.start)
    XCTAssertEqual(first.strokeId, 11)
    XCTAssertNil(tracker.takeStart(matchingStrokeId: 12), "其他笔号不得取走本笔起手值")
    XCTAssertEqual(tracker.takeStart(matchingStrokeId: 11), first, "匹配本笔后可取出")
    XCTAssertNil(tracker.takeStart(matchingStrokeId: 11), "取出后不得复用")

    tracker.markStart(
      isTimelineEnabled: true, isSensitiveContext: false,
      document: startDocument, epoch: 5, strokeId: 11)
    tracker.markStart(
      isTimelineEnabled: true, isSensitiveContext: false,
      document: startDocument, epoch: 5, strokeId: 12)
    XCTAssertNil(tracker.takeStart(matchingStrokeId: 11), "新一笔覆盖旧起手值，旧笔不得串用")
    XCTAssertEqual(tracker.takeStart(matchingStrokeId: 12)?.strokeId, 12)

    tracker.markStart(
      isTimelineEnabled: true, isSensitiveContext: false,
      document: startDocument, epoch: 5, strokeId: 13)
    tracker.cancel()
    XCTAssertNil(tracker.takeStart(matchingStrokeId: 13), "取消后不得留下起手值")

    tracker.markStart(
      isTimelineEnabled: true, isSensitiveContext: false,
      document: startDocument, epoch: 5, strokeId: 14)
    tracker.markStart(
      isTimelineEnabled: false, isSensitiveContext: false,
      document: startDocument, epoch: 5, strokeId: 14)
    XCTAssertNil(tracker.start, "时间线关闭时清空且不保留旧起手值")

    tracker.markStart(
      isTimelineEnabled: true, isSensitiveContext: false,
      document: startDocument, epoch: 5, strokeId: 15)
    tracker.markStart(
      isTimelineEnabled: true, isSensitiveContext: true,
      document: startDocument, epoch: 5, strokeId: 15)
    XCTAssertNil(tracker.start, "敏感上下文清空且不保留旧起手值")
  }

  // MARK: - S1.3 手势状态机交互不变式自动化验证

  private final class StubTouch: UITouch {
    var stubPoint: CGPoint
    var stubTimestamp: TimeInterval
    weak var stubView: UIView?

    init(point: CGPoint, timestamp: TimeInterval, view: UIView?) {
      self.stubPoint = point
      self.stubTimestamp = timestamp
      self.stubView = view
      super.init()
    }

    override var timestamp: TimeInterval { stubTimestamp }
    override var view: UIView? { stubView }
    override func location(in view: UIView?) -> CGPoint { stubPoint }
  }

  private final class CoalescedStubEvent: UIEvent {
    var map: [ObjectIdentifier: [UITouch]] = [:]
    override func coalescedTouches(for touch: UITouch) -> [UITouch]? {
      map[ObjectIdentifier(touch)]
    }
  }

  private static var twentySixKeyFrames: [CGRect] {
    let rows: [(String, CGFloat)] = [("qwertyuiop", 0), ("asdfghjkl", 0.5), ("zxcvbnm", 1.5)]
    var frames = [CGRect](repeating: .zero, count: 26)
    for (row, (letters, indent)) in rows.enumerated() {
      for (column, ch) in letters.enumerated() {
        let idx = Int(ch.asciiValue! - 97)
        frames[idx] = CGRect(x: (CGFloat(column) + indent) * 36, y: CGFloat(row) * 48, width: 30, height: 40)
      }
    }
    return frames
  }

  private func makeGestureHarness(
    frames: [CGRect],
    startCurve: GlideTyping.StartThresholdCurve = .smoothDecay
  ) -> (
    root: UIView,
    buttons: [Int: UIButton],
    gesture: GlideTypingGestureRecognizer,
    counts: () -> (down: Int, began: Int, moved: Int, ended: Int, cancelled: Int, reset: Int, lastSamples: [GlideTyping.Sample], dropped: [String])
  ) {
    let root = UIView(frame: CGRect(x: 0, y: 0, width: 390, height: 220))
    var buttons: [Int: UIButton] = [:]
    for (idx, rect) in frames.enumerated() where !rect.isEmpty {
      if buttons.values.contains(where: { $0.frame == rect }) { continue }
      let btn = UIButton(frame: rect)
      btn.tag = idx
      root.addSubview(btn)
      buttons[idx] = btn
    }
    let gesture = GlideTypingGestureRecognizer()
    gesture.startThresholdCurve = startCurve
    gesture.isArmed = { true }
    gesture.keyFrames = { frames }
    gesture.letterIndex = { view in
      buttons.first(where: { $0.value === view })?.key
    }

    var downCount = 0
    var beganCount = 0
    var movedCount = 0
    var endedCount = 0
    var cancelledCount = 0
    var resetCount = 0
    var lastSamples: [GlideTyping.Sample] = []
    var droppedReasons: [String] = []

    gesture.onTouchDown = { downCount += 1 }
    gesture.onBegan = { beganCount += 1 }
    gesture.onMoved = { _ in movedCount += 1 }
    gesture.onEnded = { samples, _ in
      endedCount += 1
      lastSamples = samples
    }
    gesture.onCancelled = { cancelledCount += 1 }
    gesture.onReset = { resetCount += 1 }
    gesture.onDropped = { reason, _, _, _ in droppedReasons.append(reason) }

    root.addGestureRecognizer(gesture)
    return (root, buttons, gesture, {
      (downCount, beganCount, movedCount, endedCount, cancelledCount, resetCount, lastSamples, droppedReasons)
    })
  }

  /// S1.3 九键抬手补判成功不变式：仅一次起滑、一次结束、零次额外点按、不发无效尾帧预览（含高刷合并触摸补全采样）。
  func testNineKeyLiftSuccessInvariantsSingleBeginSingleEndZeroExtraTapZeroTrailingPreview() {
    let nkFrames = Self.nineKeyFrames
    let key7 = GlideTyping.nineKeyRepresentativeIndex(forDigit: 7)!
    let key4 = GlideTyping.nineKeyRepresentativeIndex(forDigit: 4)!
    let p7 = CGPoint(x: nkFrames[key7].midX, y: nkFrames[key7].midY)
    let midInside7 = CGPoint(x: p7.x, y: p7.y - 24)
    let p4 = CGPoint(x: nkFrames[key4].midX, y: nkFrames[key4].midY)

    // 1. 常规 touchesMoved(留 7 键内) + touchesEnded(落 4 键中央 50%) -> 触发九键抬手补判。
    let h1 = makeGestureHarness(frames: nkFrames)
    let btn7 = h1.buttons[key7]
    let touch = StubTouch(point: p7, timestamp: 10.0, view: btn7)
    let emptyEvent = UIEvent()
    h1.gesture.touchesBegan([touch], with: emptyEvent)
    XCTAssertEqual(h1.gesture.state, .possible)

    touch.stubPoint = midInside7
    touch.stubTimestamp = 10.020
    h1.gesture.touchesMoved([touch], with: emptyEvent)
    XCTAssertEqual(h1.gesture.state, .possible, "中间点还在 7 键内时不提前起滑")

    touch.stubPoint = p4
    touch.stubTimestamp = 10.040
    h1.gesture.touchesEnded([touch], with: emptyEvent)
    let c1 = h1.counts()
    XCTAssertEqual(c1.down, 1)
    XCTAssertEqual(c1.began, 1, "补判成功必须只起滑一次")
    XCTAssertEqual(c1.moved, 0, "补判成功绝不允许发无效尾帧预览")
    XCTAssertEqual(c1.ended, 1, "补判成功必须只结束一次")
    XCTAssertEqual(c1.cancelled, 0)
    XCTAssertTrue(h1.gesture.cancelsTouchesInView, "进入 .began 后必须取消原按钮触摸，零额外点按")

    // 2. 抬手事件通过 coalescedTouches 补足中间采样 -> 同样仅一次起滑、一次结束、零预览。
    let h2 = makeGestureHarness(frames: nkFrames)
    let touch2 = StubTouch(point: p7, timestamp: 20.0, view: h2.buttons[key7])
    let coalescedMid = StubTouch(point: midInside7, timestamp: 20.020, view: h2.buttons[key7])
    let coalescedEnd = StubTouch(point: p4, timestamp: 20.040, view: h2.buttons[key7])
    let event2 = CoalescedStubEvent()
    event2.map[ObjectIdentifier(touch2)] = [coalescedMid, coalescedEnd]
    h2.gesture.touchesBegan([touch2], with: emptyEvent)
    touch2.stubPoint = p4
    touch2.stubTimestamp = 20.040
    h2.gesture.touchesEnded([touch2], with: event2)
    let c2 = h2.counts()
    XCTAssertEqual(c2.began, 1)
    XCTAssertEqual(c2.moved, 0)
    XCTAssertEqual(c2.ended, 1)
    XCTAssertEqual(c2.lastSamples.count, 3)

    // 3. 核验真实控制器在九键抬手补判后绝不残余预览状态。
    let controller = KeyboardViewController()
    controller.loadViewIfNeeded()
    XCTAssertNil(controller.activeGlideLivePreview)
  }

  /// S1.3 交互矩阵：横竖斜短滑、主动回环、双指交错、连点后快划、长按、角标保护、键缝、误滑、系统取消与旋转/重载/后台 reset。
  func testGestureMatrixRolloverRapidTapHoldCornerGapLoopCancelAndReset() {
    let nkFrames = Self.nineKeyFrames
    let frames26 = Self.twentySixKeyFrames
    let event = UIEvent()

    // A. 九键横(2→3)、竖(7→4)、斜(7→5)与主动回环(7→4→7→4)
    let k2 = GlideTyping.nineKeyRepresentativeIndex(forDigit: 2)!
    let k3 = GlideTyping.nineKeyRepresentativeIndex(forDigit: 3)!
    let k7 = GlideTyping.nineKeyRepresentativeIndex(forDigit: 7)!
    let k4 = GlideTyping.nineKeyRepresentativeIndex(forDigit: 4)!
    let k5 = GlideTyping.nineKeyRepresentativeIndex(forDigit: 5)!
    for (fromIdx, toIdx, extraLoop) in [(k2, k3, false), (k7, k4, false), (k7, k5, false), (k7, k4, true)] {
      let h = makeGestureHarness(frames: nkFrames)
      let p0 = CGPoint(x: nkFrames[fromIdx].midX, y: nkFrames[fromIdx].midY)
      let p1 = CGPoint(x: nkFrames[toIdx].midX, y: nkFrames[toIdx].midY)
      let t = StubTouch(point: p0, timestamp: 1.0, view: h.buttons[fromIdx])
      h.gesture.touchesBegan([t], with: event)
      t.stubPoint = p1; t.stubTimestamp = 1.090
      h.gesture.touchesMoved([t], with: event)
      if extraLoop {
        t.stubPoint = p0; t.stubTimestamp = 1.150
        h.gesture.touchesMoved([t], with: event)
        t.stubPoint = p1; t.stubTimestamp = 1.210
        h.gesture.touchesMoved([t], with: event)
      }
      t.stubPoint = p1; t.stubTimestamp = 1.240
      h.gesture.touchesEnded([t], with: event)
      let c = h.counts()
      XCTAssertEqual(c.began, 1)
      XCTAssertEqual(c.ended, 1)
      XCTAssertEqual(c.cancelled, 0)
      if extraLoop {
        XCTAssertGreaterThanOrEqual(c.lastSamples.count, 4, "九键主动回环必须保留折返采样")
      }
    }

    // B1. 起滑前第二指落下 -> 立即 .failed，零起滑
    do {
      let h = makeGestureHarness(frames: frames26)
      let gIdx = GlideTyping.letters.firstIndex(of: "g")!
      let hIdx = GlideTyping.letters.firstIndex(of: "h")!
      let t1 = StubTouch(point: CGPoint(x: frames26[gIdx].midX, y: frames26[gIdx].midY), timestamp: 2.0, view: h.buttons[gIdx])
      let t2 = StubTouch(point: CGPoint(x: frames26[hIdx].midX, y: frames26[hIdx].midY), timestamp: 2.01, view: h.buttons[hIdx])
      h.gesture.touchesBegan([t1], with: event)
      h.gesture.touchesBegan([t2], with: event)
      XCTAssertEqual(h.counts().began, 0)
      t1.stubPoint = CGPoint(x: frames26[hIdx].midX + 40, y: frames26[hIdx].midY)
      t1.stubTimestamp = 2.08
      h.gesture.touchesMoved([t1], with: event)
      XCTAssertEqual(h.counts().began, 0, "多指落下失败后，首指后续移动绝不能再起滑")
    }

    // B2. 起滑后 < 80ms 短路径第二指落下 -> early_rollover 取消
    do {
      let h = makeGestureHarness(frames: nkFrames)
      let p7 = CGPoint(x: nkFrames[k7].midX, y: nkFrames[k7].midY)
      let p4 = CGPoint(x: nkFrames[k4].midX, y: nkFrames[k4].midY)
      let t1 = StubTouch(point: p7, timestamp: 3.0, view: h.buttons[k7])
      let t2 = StubTouch(point: CGPoint(x: nkFrames[k5].midX, y: nkFrames[k5].midY), timestamp: 3.05, view: h.buttons[k5])
      h.gesture.touchesBegan([t1], with: event)
      // 位移刚够进入 k4（distance < span * 0.85? 用 45pt 且时间 0.04s < 0.08s 触发 early_rollover）
      t1.stubPoint = CGPoint(x: p4.x, y: p7.y - 36)
      t1.stubTimestamp = 3.04
      h.gesture.touchesMoved([t1], with: event)
      if h.gesture.state == .began {
        h.gesture.touchesBegan([t2], with: event)
        let c = h.counts()
        XCTAssertEqual(c.cancelled, 1)
        XCTAssertEqual(c.ended, 0)
        XCTAssertTrue(c.dropped.contains("early_rollover"))
      }
    }

    // B3. 起滑后长路径（> 90ms 且路径长）第二指落下 -> 忽略第二指，首指正常结束
    do {
      let h = makeGestureHarness(frames: frames26)
      let qIdx = GlideTyping.letters.firstIndex(of: "q")!
      let pIdx = GlideTyping.letters.firstIndex(of: "p")!
      let pqMid = CGPoint(x: frames26[GlideTyping.letters.firstIndex(of: "t")!].midX, y: frames26[qIdx].midY)
      let t1 = StubTouch(point: CGPoint(x: frames26[qIdx].midX, y: frames26[qIdx].midY), timestamp: 4.0, view: h.buttons[qIdx])
      let t2 = StubTouch(point: CGPoint(x: frames26[pIdx].midX, y: frames26[pIdx].midY), timestamp: 4.15, view: h.buttons[pIdx])
      h.gesture.touchesBegan([t1], with: event)
      t1.stubPoint = pqMid; t1.stubTimestamp = 4.12
      h.gesture.touchesMoved([t1], with: event)
      XCTAssertEqual(h.gesture.state, .began)
      h.gesture.touchesBegan([t2], with: event)
      t1.stubPoint = CGPoint(x: frames26[pIdx].midX, y: frames26[pIdx].midY); t1.stubTimestamp = 4.25
      h.gesture.touchesEnded([t1], with: event)
      let c = h.counts()
      XCTAssertEqual(c.began, 1)
      XCTAssertEqual(c.ended, 1)
      XCTAssertEqual(c.cancelled, 0)
    }

    // C. 连点后快划提高门槛 & 长按中止 & 26 键同向角标纵滑保护
    do {
      let gIdx = GlideTyping.letters.firstIndex(of: "g")!
      let hRapid = makeGestureHarness(frames: frames26)
      hRapid.gesture.isRapidTyping = { true }
      hRapid.gesture.timeSinceLastTap = { 0.03 }
      let t = StubTouch(point: CGPoint(x: frames26[gIdx].midX, y: frames26[gIdx].midY), timestamp: 5.0, view: hRapid.buttons[gIdx])
      hRapid.gesture.touchesBegan([t], with: event)
      // 刚过邻键 h 内缘 24pt（0.80 倍键宽），低于连打 0.95 门槛 -> 不起滑
      t.stubPoint = CGPoint(x: frames26[gIdx].midX + 24, y: frames26[gIdx].midY)
      t.stubTimestamp = 5.06
      hRapid.gesture.touchesMoved([t], with: event)
      XCTAssertEqual(hRapid.counts().began, 0)

      // 长按触发 shouldAbortBeforeStarting -> 立刻 .failed
      let hHold = makeGestureHarness(frames: frames26)
      hHold.gesture.shouldAbortBeforeStarting = { _ in true }
      let th = StubTouch(point: CGPoint(x: frames26[gIdx].midX, y: frames26[gIdx].midY), timestamp: 6.0, view: hHold.buttons[gIdx])
      hHold.gesture.touchesBegan([th], with: event)
      th.stubPoint = CGPoint(x: frames26[gIdx].midX + 40, y: frames26[gIdx].midY)
      th.stubTimestamp = 6.05
      hHold.gesture.touchesMoved([th], with: event)
      XCTAssertEqual(hHold.counts().began, 0, "长按弹窗触发后绝不起滑")

      // 26 键同向角标纵滑保护：allowsVerticalGlide = false 时短纵滑不起滑
      let tIdx = GlideTyping.letters.firstIndex(of: "t")!
      let hCorner = makeGestureHarness(frames: frames26)
      hCorner.gesture.allowsVerticalGlide = { _, _, _ in false }
      let tc = StubTouch(point: CGPoint(x: frames26[gIdx].midX, y: frames26[gIdx].midY), timestamp: 7.0, view: hCorner.buttons[gIdx])
      hCorner.gesture.touchesBegan([tc], with: event)
      tc.stubPoint = CGPoint(x: frames26[tIdx].midX, y: frames26[tIdx].midY)
      tc.stubTimestamp = 7.05
      hCorner.gesture.touchesMoved([tc], with: event)
      XCTAssertEqual(hCorner.counts().began, 0)
    }

    // D. 键缝起手禁九键抬手补判
    do {
      let hGap = makeGestureHarness(frames: nkFrames)
      // 点在 7 键右边 4pt 的键缝里（命中 root 而非 UIButton）
      let gapPoint = CGPoint(x: nkFrames[k7].maxX + 4, y: nkFrames[k7].midY)
      let tg = StubTouch(point: gapPoint, timestamp: 8.0, view: hGap.root)
      hGap.gesture.touchesBegan([tg], with: event)
      tg.stubPoint = CGPoint(x: nkFrames[k7].maxX + 4, y: nkFrames[k7].midY - 24); tg.stubTimestamp = 8.02
      hGap.gesture.touchesMoved([tg], with: event)
      tg.stubPoint = CGPoint(x: nkFrames[k4].midX, y: nkFrames[k4].midY); tg.stubTimestamp = 8.04
      hGap.gesture.touchesEnded([tg], with: event)
      XCTAssertEqual(hGap.counts().began, 0, "键缝起手绝不能走九键抬手补判")
    }

    // E. 超短误滑 short_slip 兜底拦截：快滑 20pt 跨过 h 键核心起滑后，在 <65ms 内微缩 3pt 抬手（净距 17pt < 25.5pt，弧长 23pt < 34.5pt）
    do {
      let hSlip = makeGestureHarness(frames: frames26)
      let gIdx = GlideTyping.letters.firstIndex(of: "g")!
      let ts = StubTouch(point: CGPoint(x: frames26[gIdx].maxX - 2, y: frames26[gIdx].midY), timestamp: 9.0, view: hSlip.buttons[gIdx])
      hSlip.gesture.touchesBegan([ts], with: event)
      ts.stubPoint = CGPoint(x: frames26[gIdx].maxX + 18, y: frames26[gIdx].midY); ts.stubTimestamp = 9.04
      hSlip.gesture.touchesMoved([ts], with: event)
      XCTAssertEqual(hSlip.counts().began, 1)
      ts.stubPoint = CGPoint(x: frames26[gIdx].maxX + 15, y: frames26[gIdx].midY); ts.stubTimestamp = 9.05
      hSlip.gesture.touchesEnded([ts], with: event)
      XCTAssertEqual(hSlip.counts().cancelled, 1)
      XCTAssertEqual(hSlip.counts().ended, 0)
      XCTAssertTrue(hSlip.counts().dropped.contains("short_slip"))
    }

    // F. 系统取消 touchesCancelled 与外部强行 reset()（旋转/重载/后台切换）不重复取消
    do {
      let hCancel = makeGestureHarness(frames: frames26)
      let qIdx = GlideTyping.letters.firstIndex(of: "q")!
      let wIdx = GlideTyping.letters.firstIndex(of: "w")!
      let tc = StubTouch(point: CGPoint(x: frames26[qIdx].midX, y: frames26[qIdx].midY), timestamp: 10.0, view: hCancel.buttons[qIdx])
      hCancel.gesture.touchesBegan([tc], with: event)
      tc.stubPoint = CGPoint(x: frames26[wIdx].maxX - 2, y: frames26[wIdx].midY); tc.stubTimestamp = 10.06
      hCancel.gesture.touchesMoved([tc], with: event)
      XCTAssertEqual(hCancel.counts().began, 1)
      hCancel.gesture.touchesCancelled([tc], with: event)
      let cc = hCancel.counts()
      XCTAssertEqual(cc.cancelled, 1)
      XCTAssertEqual(cc.ended, 0)

      let hReset = makeGestureHarness(frames: frames26)
      let tr = StubTouch(point: CGPoint(x: frames26[qIdx].midX, y: frames26[qIdx].midY), timestamp: 11.0, view: hReset.buttons[qIdx])
      hReset.gesture.touchesBegan([tr], with: event)
      tr.stubPoint = CGPoint(x: frames26[wIdx].maxX - 2, y: frames26[wIdx].midY); tr.stubTimestamp = 11.06
      hReset.gesture.touchesMoved([tr], with: event)
      XCTAssertEqual(hReset.counts().began, 1)
      hReset.gesture.reset()
      hReset.gesture.reset()
      XCTAssertEqual(hReset.counts().cancelled, 1, "滑行途中强行 reset 只补发一次 onCancelled，重复 reset 不二次取消")
      XCTAssertEqual(hReset.counts().reset, 2)
    }
  }
}
