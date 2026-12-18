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
