import Foundation
import XCTest

/// 引擎三段计时与进程缺页计数的单元测试，以及时间线新字段的落盘行为。
final class EnginePhaseDiagnosticsTests: XCTestCase {
  private func makeDirectory() throws -> URL {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("engine-phase-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
  }

  private func parsedLines(_ url: URL) throws -> [[String: Any]] {
    let raw = try String(contentsOf: url, encoding: .utf8)
    return try raw.split(separator: "\n").map {
      try XCTUnwrap(JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any])
    }
  }

  func testPageFaultCountIsMonotonicAndGrowsAfterTouchingMemory() {
    let first = GlideEnginePhaseDiagnostics.pageFaultCount()
    let second = GlideEnginePhaseDiagnostics.pageFaultCount()
    XCTAssertGreaterThanOrEqual(second, first, "连续两次缺页计数应单调不减")

    let byteCount = 32 * 1024 * 1024
    let pointer = UnsafeMutableRawPointer.allocate(byteCount: byteCount, alignment: 4096)
    pointer.initializeMemory(as: UInt8.self, repeating: 0x5A, count: byteCount)
    let touched = GlideEnginePhaseDiagnostics.pageFaultCount()
    pointer.deallocate()

    XCTAssertGreaterThan(touched, second, "新分配并触碰 32 MiB 后缺页计数应增加")
  }

  func testTimingIsNilForUnmarkedPhases() {
    let diagnostics = GlideEnginePhaseDiagnostics()
    let timing = diagnostics.timing(engineStartedAt: diagnostics.startedAt)
    XCTAssertNil(timing.ffiMs)
    XCTAssertNil(timing.decodeMs)
    XCTAssertNil(timing.snapshotMs)
    XCTAssertNil(timing.pageFaults)
  }

  func testTimingSplitsThreePhasesWithoutExceedingTotal() {
    var diagnostics = GlideEnginePhaseDiagnostics()
    let engineStartedAt = diagnostics.startedAt
    Thread.sleep(forTimeInterval: 0.002)
    diagnostics.markFFIFinished()
    Thread.sleep(forTimeInterval: 0.002)
    diagnostics.markDecodeFinished()
    Thread.sleep(forTimeInterval: 0.002)
    diagnostics.finish()
    let timing = diagnostics.timing(engineStartedAt: engineStartedAt)
    let ffi = try! XCTUnwrap(timing.ffiMs)
    let decode = try! XCTUnwrap(timing.decodeMs)
    let snapshot = try! XCTUnwrap(timing.snapshotMs)
    let faults = try! XCTUnwrap(timing.pageFaults)
    XCTAssertGreaterThan(ffi, 0)
    XCTAssertGreaterThan(decode, 0)
    XCTAssertGreaterThan(snapshot, 0)
    XCTAssertGreaterThanOrEqual(faults, 0)
    let total = (diagnostics.finishedAt! - engineStartedAt) * 1_000
    XCTAssertLessThanOrEqual(ffi + decode + snapshot, total + 1e-6)
  }

  func testRecorderWritesEnginePhaseFieldsWhenEnabled() throws {
    let dir = try makeDirectory()
    defer { try? FileManager.default.removeItem(at: dir) }
    let recorder = GlidePerformanceTimelineRecorder.shared
    recorder.configure(directory: dir.path, enabled: true)
    defer { recorder.configure(directory: nil, enabled: false) }

    let entry = GlidePerformanceTimelineRecorder.Entry(
      strokeId: 1, grid: 9, deliveryPath: "async", handled: true,
      liftToEnqueueMs: 0.1, queueWaitMs: 0.2, engineMs: 6.0, mainHopMs: 0.3,
      renderMs: 4.0, firstFrameProxyMs: 5.0, totalToRenderMs: 9.0,
      enginePhaseFFIMs: 3.456, enginePhaseDecodeMs: 1.234,
      enginePhaseSnapshotMs: 0.556, enginePageFaults: 42)
    recorder.record(entry, isSensitiveContext: false)

    let url = try XCTUnwrap(GlidePerformanceTimelineRecorder.url(in: dir.path))
    let row = try parsedLines(url)[0]
    XCTAssertEqual(row["engine_phase_ffi_ms"] as? Double, 3.46)
    XCTAssertEqual(row["engine_phase_decode_ms"] as? Double, 1.23)
    XCTAssertEqual(row["engine_phase_snapshot_ms"] as? Double, 0.56)
    XCTAssertEqual(row["engine_page_faults"] as? Int, 42)
  }

  func testStageProfileParsesTheSingleEnvelopeResponse() throws {
    // `response()` 已包一层 `{"ok":true,"value":…}`；解析器只展开这一层。
    // 若 Rust 侧再自包一层（历史缺陷：所有阶段读成 0），本测试会红。
    let response: [String: Any] = [
      "ok": true,
      "value": [
        "matcher_ms": 1.5, "beam_ms": 2.0, "beam_hit_hurry": true, "beam_hit_hard": false,
        "lex_regular_ms": 0.4, "lex_buckets": 20, "lex_regular_evals": 3,
        "lex_long_ms": 0.2, "lex_long_evals": 1, "lex_long_overlap_evals": 0,
        "compositional_ms": 0.1, "sqlite_or_fallback_ms": 0.0,
        "dict_rank_ms": 1.1, "rerank_ms": 0.2, "post_decode_ms": 0.3,
      ],
    ]
    let profile = try XCTUnwrap(MetasequoiaInputSessionBridge.GlideStageProfile(json: response))
    XCTAssertEqual(profile.matcherMs, 1.5)
    XCTAssertEqual(profile.beamMs, 2.0)
    XCTAssertTrue(profile.beamHitHurry)
    XCTAssertFalse(profile.beamHitHard)
    XCTAssertEqual(profile.lexBuckets, 20)
    XCTAssertEqual(profile.lexRegularEvals, 3)
    XCTAssertEqual(profile.lexLongEvals, 1)
    XCTAssertEqual(profile.dictRankMs, 1.1)
    XCTAssertEqual(profile.postDecodeMs, 0.3)

    // 双层信封（内层仍是 {"ok","value"}）读不出指标：解析直接失败而不是静默全零。
    let doubleWrapped: [String: Any] = [
      "ok": true,
      "value": ["ok": true, "value": ["matcher_ms": 1.5]],
    ]
    XCTAssertNil(MetasequoiaInputSessionBridge.GlideStageProfile(json: doubleWrapped))

    // `decodeResponse` 已解掉信封的真实 FFI 路径传入裸样本：必须直接解析出指标。
    let bare: [String: Any] = ["matcher_ms": 1.5, "lex_regular_evals": 5060, "dict_rank_ms": 2.0]
    let bareProfile = try XCTUnwrap(MetasequoiaInputSessionBridge.GlideStageProfile(json: bare))
    XCTAssertEqual(bareProfile.matcherMs, 1.5)
    XCTAssertEqual(bareProfile.lexRegularEvals, 5060)
    XCTAssertEqual(bareProfile.dictRankMs, 2.0)

    // 空字典（无任何样本字段）不可解析。
    XCTAssertNil(MetasequoiaInputSessionBridge.GlideStageProfile(json: [:]))
  }

  func testRecorderWritesNonOverlappingRequestSegments() throws {
    let dir = try makeDirectory()
    defer { try? FileManager.default.removeItem(at: dir) }
    let recorder = GlidePerformanceTimelineRecorder.shared
    recorder.configure(directory: dir.path, enabled: true)
    defer { recorder.configure(directory: nil, enabled: false) }

    let entry = GlidePerformanceTimelineRecorder.Entry(
      strokeId: 3, grid: 26, deliveryPath: "async", handled: true,
      liftToEnqueueMs: 2.0, queueWaitMs: 0.2, engineMs: 6.0, mainHopMs: 0.3,
      renderMs: 4.0, firstFrameProxyMs: 5.0, totalToRenderMs: 9.0,
      liftToRequestMs: 2.5,
      liftToSessionMs: 1.0, requestBuildMs: 1.5, buildToEnqueueMs: -0.5)
    recorder.record(entry, isSensitiveContext: false)

    let url = try XCTUnwrap(GlidePerformanceTimelineRecorder.url(in: dir.path))
    let row = try parsedLines(url)[0]
    XCTAssertEqual(row["lift_to_request_ms"] as? Double, 2.5, "旧字段保留回溯")
    XCTAssertEqual(row["lift_to_session_ms"] as? Double, 1.0)
    XCTAssertEqual(row["request_build_ms"] as? Double, 1.5)
    XCTAssertEqual(row["build_to_enqueue_ms"] as? Double, 0, "负值按 0 落盘")
  }

  func testRecorderOmitsEnginePhaseFieldsWhenEntryHasNone() throws {
    let dir = try makeDirectory()
    defer { try? FileManager.default.removeItem(at: dir) }
    let recorder = GlidePerformanceTimelineRecorder.shared
    recorder.configure(directory: dir.path, enabled: true)
    defer { recorder.configure(directory: nil, enabled: false) }

    let entry = GlidePerformanceTimelineRecorder.Entry(
      strokeId: 2, grid: 9, deliveryPath: "sync", handled: true,
      liftToEnqueueMs: 0.1, queueWaitMs: 0.2, engineMs: 3.0, mainHopMs: 0.3,
      renderMs: 4.0, firstFrameProxyMs: nil, totalToRenderMs: 7.0)
    recorder.record(entry, isSensitiveContext: false)

    let url = try XCTUnwrap(GlidePerformanceTimelineRecorder.url(in: dir.path))
    let row = try parsedLines(url)[0]
    for key in [
      "engine_phase_ffi_ms", "engine_phase_decode_ms",
      "engine_phase_snapshot_ms", "engine_page_faults",
    ] {
      XCTAssertNil(row[key], "Entry 没有这些字段时不应写出 \(key)")
    }
  }
}
