import CoreGraphics
import Foundation
import XCTest

/// 九键真实滑行轨迹调试录制器测试：验证开关默认关闭、NDJSON 格式可离线回放、0600 权限以及符号链接/硬链接防护。
final class NineKeyGlideTraceRecorderTests: XCTestCase {
  private var state: URL!
  private let recorder = NineKeyGlideTraceRecorder()

  override func setUp() {
    super.setUp()
    state = FileManager.default.temporaryDirectory
      .appendingPathComponent("msime-glide-trace-\(UUID().uuidString)", isDirectory: true)
    try? FileManager.default.createDirectory(at: state, withIntermediateDirectories: true)
  }

  override func tearDown() {
    try? FileManager.default.removeItem(at: state)
    super.tearDown()
  }

  private var traceFile: URL { state.appendingPathComponent(NineKeyGlideTraceRecorder.fileName) }

  private var syntheticNineKeyFrames: [CGRect] {
    let digitFrames: [Int: CGRect] = [
      2: CGRect(x: 176, y: 4, width: 80, height: 49),
      3: CGRect(x: 262, y: 4, width: 80, height: 49),
      4: CGRect(x: 90, y: 60, width: 80, height: 49),
      5: CGRect(x: 176, y: 60, width: 80, height: 49),
      6: CGRect(x: 262, y: 60, width: 80, height: 49),
      7: CGRect(x: 90, y: 116, width: 80, height: 49),
      8: CGRect(x: 176, y: 116, width: 80, height: 49),
      9: CGRect(x: 262, y: 116, width: 80, height: 49),
    ]
    return GlideTyping.nineKeyFrames(from: digitFrames)
  }

  func testWritesOnlyWhenEnabledAndStoresOwnerOnlyJsonl() throws {
    let samples = [
      NineKeyGlideTraceRecorder.TraceSample(x: 216, y: 28, milliseconds: 0),
      NineKeyGlideTraceRecorder.TraceSample(x: 302, y: 84, milliseconds: 120),
    ]
    recorder.configure(directory: state.path, enabled: false)
    let ignoredId = recorder.allocateStrokeId()
    recorder.recordStroke(
      strokeId: ignoredId,
      frames: syntheticNineKeyFrames,
      samples: samples,
      landscape: false,
      hadPrefix: false,
      digitsBefore: "",
      handled: true,
      digits: "226",
      reading: "cao",
      spellings: ["cao", "bao"],
      candidates: ["草", "操"],
      decodeMs: 4.2
    )
    XCTAssertFalse(FileManager.default.fileExists(atPath: traceFile.path))

    recorder.configure(directory: state.path, enabled: true)
    let id = recorder.allocateStrokeId()
    recorder.recordStroke(
      strokeId: id,
      frames: syntheticNineKeyFrames,
      samples: samples,
      landscape: false,
      hadPrefix: false,
      digitsBefore: "",
      handled: true,
      digits: "226634",
      reading: "cao'mei",
      spellings: ["cao", "bao", "ban"],
      candidates: ["草莓", "报废"],
      decodeMs: 6.4
    )
    recorder.recordDrop(
      reason: "short_slip",
      frames: syntheticNineKeyFrames,
      samples: samples,
      pathLength: 21.5,
      landscape: false
    )
    recorder.recordOutcome(strokeId: id, action: "selected", index: 0, word: "草莓")

    recorder.configure(directory: state.path, enabled: false)
    recorder.recordOutcome(strokeId: id, action: "rejected")

    let tail = try NineKeyGlideTraceRecorder.readTail(from: traceFile)
    XCTAssertEqual(tail.lineCount, 3)
    let permissions = try FileManager.default.attributesOfItem(atPath: traceFile.path)[.posixPermissions] as? NSNumber
    XCTAssertEqual(permissions?.intValue, 0o600)

    let lines = String(decoding: tail.data, as: UTF8.self).split(separator: "\n")
    XCTAssertEqual(lines.count, 3)
    let strokeJson = try XCTUnwrap(
      JSONSerialization.jsonObject(with: Data(lines[0].utf8)) as? [String: Any]
    )
    XCTAssertEqual(strokeJson["kind"] as? String, "stroke")
    XCTAssertEqual(strokeJson["grid"] as? Int, 9)
    XCTAssertEqual(strokeJson["reading"] as? String, "cao'mei")
    XCTAssertEqual((strokeJson["keys"] as? [[Double]])?.count, 26)
    XCTAssertEqual((strokeJson["points"] as? [[Double]])?.count, 2)
    XCTAssertEqual(strokeJson["candidates"] as? [String], ["草莓", "报废"])

    let dropJson = try XCTUnwrap(
      JSONSerialization.jsonObject(with: Data(lines[1].utf8)) as? [String: Any]
    )
    XCTAssertEqual(dropJson["kind"] as? String, "drop")
    XCTAssertEqual(dropJson["reason"] as? String, "short_slip")

    let outcomeJson = try XCTUnwrap(
      JSONSerialization.jsonObject(with: Data(lines[2].utf8)) as? [String: Any]
    )
    XCTAssertEqual(outcomeJson["kind"] as? String, "outcome")
    XCTAssertEqual(outcomeJson["action"] as? String, "selected")
    XCTAssertEqual(outcomeJson["word"] as? String, "草莓")
  }

  func testRejectsSymlinkedDirectoryAndHardLinkedFile() throws {
    #if canImport(Darwin)
    let linked = state.appendingPathComponent("linked", isDirectory: true)
    let outside = state.appendingPathComponent("outside", isDirectory: true)
    try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(at: linked, withDestinationURL: outside)

    recorder.configure(directory: linked.path, enabled: true)
    recorder.recordOutcome(strokeId: 1, action: "rejected")
    XCTAssertFalse(FileManager.default.fileExists(atPath: outside.appendingPathComponent(NineKeyGlideTraceRecorder.fileName).path))

    let external = outside.appendingPathComponent("hard.jsonl")
    try Data("{\"kind\":\"stroke\"}\n".utf8).write(to: external)
    try FileManager.default.linkItem(at: external, to: traceFile)
    XCTAssertThrowsError(try NineKeyGlideTraceRecorder.readTail(from: traceFile))
    #endif
  }

  func testRecordsStageTimingBreakdownAlongsideDecodeMs() throws {
    let samples = [
      NineKeyGlideTraceRecorder.TraceSample(x: 216, y: 28, milliseconds: 0),
      NineKeyGlideTraceRecorder.TraceSample(x: 302, y: 84, milliseconds: 120),
    ]
    recorder.configure(directory: state.path, enabled: true)
    let sid = recorder.allocateStrokeId()
    recorder.recordStroke(
      strokeId: sid,
      frames: syntheticNineKeyFrames,
      samples: samples,
      landscape: false,
      hadPrefix: false,
      digitsBefore: "",
      handled: true,
      digits: "226",
      reading: "cao",
      spellings: ["cao", "bao"],
      candidates: ["草", "操"],
      decodeMs: 18.44,
      stageTiming: NineKeyGlideTraceRecorder.StageTiming(
        queueWaitMs: 3.16,
        engineMs: 6.24,
        mainHopMs: 4.52,
        renderMs: 4.52
      )
    )

    let text = try String(contentsOf: traceFile, encoding: .utf8)
    let firstLine = try XCTUnwrap(text.split(separator: "\n").first)
    let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(firstLine.utf8)) as? [String: Any])
    XCTAssertEqual(json["decode_ms"] as? Double, 18.4)
    XCTAssertEqual(json["queue_wait_ms"] as? Double, 3.2)
    XCTAssertEqual(json["engine_ms"] as? Double, 6.2)
    XCTAssertEqual(json["main_hop_ms"] as? Double, 4.5)
    XCTAssertEqual(json["render_ms"] as? Double, 4.5)
  }

  func testDefaultPreferenceDisabledAndCleanupRemovesPrimaryAndRotatedLogs() throws {
    let previous = NineKeyGlideTraceRecorder.isPreferenceEnabled
    NineKeyGlideTraceRecorder.isPreferenceEnabled = false
    defer { NineKeyGlideTraceRecorder.isPreferenceEnabled = previous }
    XCTAssertFalse(NineKeyGlideTraceRecorder.isPreferenceEnabled)
    XCTAssertFalse(GlideStartTouchRecorder().isEnabled)
    XCTAssertFalse(GlidePerformanceTimelineRecorder().isEnabled)

    let rotated = traceFile.appendingPathExtension("1")
    try Data("{\"kind\":\"drop\"}\n".utf8).write(to: traceFile)
    try Data("{\"kind\":\"drop\"}\n".utf8).write(to: rotated)
    NineKeyGlideTraceRecorder.removeFiles(in: state.path)
    XCTAssertFalse(FileManager.default.fileExists(atPath: traceFile.path))
    XCTAssertFalse(FileManager.default.fileExists(atPath: rotated.path))
  }
}
