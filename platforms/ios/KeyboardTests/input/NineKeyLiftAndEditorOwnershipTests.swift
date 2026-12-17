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
    let raw = try String(contentsOf: logURL, encoding: .utf8)
    XCTAssertTrue(raw.contains("\"grid\":26"))
    XCTAssertTrue(raw.contains("\"first_frame_proxy_ms\":8"))
    XCTAssertFalse(raw.contains("candidates"))
    XCTAssertFalse(raw.contains("reading"))
  }
}
