import CoreFoundation
import XCTest

/// `render()` 分阶段耗时计时器、轨迹长度分档、笔序计数器与记录器落盘字段测试。
@MainActor
final class RenderPhaseTimelineTests: XCTestCase {
  // MARK: - RenderPhaseTimeline

  func testDisabledTimelineProducesNilRecordAndNeverReadsClock() {
    var timeline = RenderPhaseTimeline(isRecording: false, clock: {
      XCTFail("关闭时不应读时钟")
      return 0
    })
    XCTAssertFalse(timeline.isRecording)
    for phase in RenderPhaseTimeline.Phase.allCases {
      timeline.begin(phase)
      timeline.end()
    }
    XCTAssertNil(timeline.finish())
    XCTAssertNil(timeline.finish())
  }

  func testEnabledTimelineAccumulatesEachSlotExactly() {
    var now: CFTimeInterval = 0
    var timeline = RenderPhaseTimeline(isRecording: true, clock: { now })
    timeline.begin(.stateUpdate)
    now += 0.002
    timeline.end()
    timeline.begin(.candidateMerge)
    now += 0.001
    timeline.end()
    timeline.begin(.candidateStrip)
    now += 0.003
    timeline.end()
    timeline.begin(.panelAnnotations)
    now += 0.0005
    timeline.end()
    timeline.begin(.spellingStrip)
    now += 0.0025
    timeline.end()
    timeline.begin(.glosses)
    now += 0.0005
    timeline.end()
    timeline.begin(.onlineCandidates)
    now += 0.001
    timeline.end()
    timeline.begin(.tail)
    now += 0.004
    // 这里不 end，由 finish() 结算
    let record = timeline.finish()
    guard let record else { XCTFail("应返回记录"); return }
    XCTAssertEqual(record.stateUpdateMs, 2.0, accuracy: 1e-6)
    XCTAssertEqual(record.candidateMergeMs, 1.0, accuracy: 1e-6)
    XCTAssertEqual(record.candidateStripMs, 3.0, accuracy: 1e-6)
    XCTAssertEqual(record.panelAnnotationsMs, 0.5, accuracy: 1e-6)
    XCTAssertEqual(record.spellingStripMs, 2.5, accuracy: 1e-6)
    XCTAssertEqual(record.glossesMs, 0.5, accuracy: 1e-6)
    XCTAssertEqual(record.onlineCandidatesMs, 1.0, accuracy: 1e-6)
    XCTAssertEqual(record.tailMs, 4.0, accuracy: 1e-6)
    let measured = record.stateUpdateMs + record.candidateMergeMs + record.candidateStripMs
      + record.panelAnnotationsMs + record.spellingStripMs + record.glossesMs
      + record.onlineCandidatesMs + record.tailMs
    let total = now * 1_000
    XCTAssertEqual(record.otherMs, max(0, total - measured), accuracy: 1e-6)
    XCTAssertEqual(measured + record.otherMs, total, accuracy: 1e-6)
  }

  func testBeginWhileActiveClosesPreviousPhaseAndFinishClosesActive() {
    var now: CFTimeInterval = 100
    var timeline = RenderPhaseTimeline(isRecording: true, clock: { now })
    timeline.begin(.candidateStrip)
    now += 0.003
    timeline.begin(.glosses)
    now += 0.002
    let record = timeline.finish()
    guard let record else { XCTFail("应返回记录"); return }
    XCTAssertEqual(record.candidateStripMs, 3.0, accuracy: 1e-6)
    XCTAssertEqual(record.glossesMs, 2.0, accuracy: 1e-6)
    XCTAssertEqual(record.otherMs, 0.0, accuracy: 1e-6)
  }

  func testRepeatedPhaseAccumulatesWithoutOverwriting() {
    var now: CFTimeInterval = 0
    var timeline = RenderPhaseTimeline(isRecording: true, clock: { now })
    timeline.begin(.spellingStrip)
    now += 0.001
    timeline.end()
    timeline.begin(.spellingStrip)
    now += 0.002
    timeline.end()
    let record = timeline.finish()
    XCTAssertEqual(record?.spellingStripMs ?? -1, 3.0, accuracy: 1e-6)
  }

  func testFinishStopsRecordingAndIsNotReusable() {
    var now: CFTimeInterval = 0
    var reads = 0
    var timeline = RenderPhaseTimeline(isRecording: true, clock: {
      reads += 1
      return now
    })
    timeline.begin(.tail)
    now += 0.001
    XCTAssertNotNil(timeline.finish())
    XCTAssertFalse(timeline.isRecording)
    let readsAfterFinish = reads
    timeline.begin(.stateUpdate)
    now += 0.5
    timeline.end()
    XCTAssertEqual(reads, readsAfterFinish, "finish 后 begin/end 不应再读时钟")
    XCTAssertNil(timeline.finish())
  }

  func testFinishWithoutAnyPhaseReportsAllTimeAsOther() {
    var now: CFTimeInterval = 5
    var timeline = RenderPhaseTimeline(isRecording: true, clock: { now })
    now += 0.004
    let record = timeline.finish()
    guard let record else { XCTFail("应返回记录"); return }
    XCTAssertEqual(record.stateUpdateMs, 0)
    XCTAssertEqual(record.candidateMergeMs, 0)
    XCTAssertEqual(record.candidateStripMs, 0)
    XCTAssertEqual(record.panelAnnotationsMs, 0)
    XCTAssertEqual(record.spellingStripMs, 0)
    XCTAssertEqual(record.glossesMs, 0)
    XCTAssertEqual(record.onlineCandidatesMs, 0)
    XCTAssertEqual(record.tailMs, 0)
    XCTAssertEqual(record.otherMs, 4.0, accuracy: 1e-6)
  }

  func testStripSubphasesAccumulateIntoParentAndKeepTopLevelSum() {
    var now: CFTimeInterval = 0
    var timeline = RenderPhaseTimeline(isRecording: true, clock: { now })
    timeline.begin(.stateUpdate)
    now += 0.002
    timeline.end()
    timeline.begin(.candidateStrip)
    now += 0.001
    timeline.end()
    timeline.begin(.stripChips)
    now += 0.003
    timeline.end()
    timeline.begin(.stripLayout)
    now += 0.002
    timeline.end()
    timeline.begin(.spellingStrip)
    now += 0.001
    let record = timeline.finish()
    guard let record else { XCTFail("应返回记录"); return }
    XCTAssertEqual(record.candidateStripMs, 6.0, accuracy: 1e-6)
    XCTAssertEqual(record.stripChromeMs, 0, accuracy: 1e-6)
    XCTAssertEqual(record.stripChipsMs, 3.0, accuracy: 1e-6)
    XCTAssertEqual(record.stripLayoutMs, 2.0, accuracy: 1e-6)
    XCTAssertEqual(record.stripPillMs, 0, accuracy: 1e-6)
    XCTAssertEqual(record.stripTransitionMs, 0, accuracy: 1e-6)
    XCTAssertEqual(RenderPhaseTimeline.Phase.stripChips.parent, .candidateStrip)
    XCTAssertEqual(RenderPhaseTimeline.Phase.stripLayout.parent, .candidateStrip)
    XCTAssertNil(RenderPhaseTimeline.Phase.candidateStrip.parent)
    XCTAssertNil(RenderPhaseTimeline.Phase.stateUpdate.parent)
    let measured = record.stateUpdateMs + record.candidateMergeMs + record.candidateStripMs
      + record.panelAnnotationsMs + record.spellingStripMs + record.glossesMs
      + record.onlineCandidatesMs + record.tailMs
    let total = now * 1_000
    XCTAssertEqual(measured + record.otherMs, total, accuracy: 1e-6)
    XCTAssertEqual(record.otherMs, max(0, total - measured), accuracy: 1e-6)
  }

  func testChromeSubphasesAccumulateIntoParentAndKeepTopLevelSum() {
    var now: CFTimeInterval = 0
    var timeline = RenderPhaseTimeline(isRecording: true, clock: { now })
    timeline.begin(.stateUpdate)
    now += 0.002
    timeline.end()
    timeline.begin(.stripChrome)
    now += 0.001
    timeline.end()
    timeline.begin(.chromeSnapshot)
    now += 0.002
    timeline.end()
    timeline.begin(.chromeTopbar)
    now += 0.003
    timeline.end()
    timeline.begin(.chromeLayout)
    now += 0.0015
    timeline.end()
    timeline.begin(.chromeDecor)
    now += 0.0005
    timeline.end()
    timeline.begin(.stripChips)
    now += 0.001
    timeline.end()
    timeline.begin(.tail)
    now += 0.001
    let record = timeline.finish()
    guard let record else { XCTFail("应返回记录"); return }
    XCTAssertEqual(record.chromeSnapshotMs, 2.0, accuracy: 1e-6)
    XCTAssertEqual(record.chromeTopbarMs, 3.0, accuracy: 1e-6)
    XCTAssertEqual(record.chromeLayoutMs, 1.5, accuracy: 1e-6)
    XCTAssertEqual(record.chromeDecorMs, 0.5, accuracy: 1e-6)
    XCTAssertEqual(record.stripChromeMs, 8.0, accuracy: 1e-6)
    XCTAssertEqual(record.stripChipsMs, 1.0, accuracy: 1e-6)
    XCTAssertEqual(record.candidateStripMs, 9.0, accuracy: 1e-6)
    XCTAssertEqual(RenderPhaseTimeline.Phase.chromeSnapshot.parent, .stripChrome)
    XCTAssertEqual(RenderPhaseTimeline.Phase.chromeTopbar.parent, .stripChrome)
    XCTAssertEqual(RenderPhaseTimeline.Phase.chromeLayout.parent, .stripChrome)
    XCTAssertEqual(RenderPhaseTimeline.Phase.chromeDecor.parent, .stripChrome)
    let measured = record.stateUpdateMs + record.candidateMergeMs + record.candidateStripMs
      + record.panelAnnotationsMs + record.spellingStripMs + record.glossesMs
      + record.onlineCandidatesMs + record.tailMs
    let total = now * 1_000
    XCTAssertEqual(measured + record.otherMs, total, accuracy: 1e-6)
    XCTAssertEqual(record.otherMs, max(0, total - measured), accuracy: 1e-6)
  }

  func testCurrentNestingRestoresOuterTimelineAndKeepsSubphaseTime() {
    var outerNow: CFTimeInterval = 0
    var innerNow: CFTimeInterval = 0
    RenderPhaseTimeline.current = RenderPhaseTimeline(isRecording: true, clock: { outerNow })
    defer { RenderPhaseTimeline.current = nil }
    outerNow += 0.001
    RenderPhaseTimeline.current?.begin(.stripChrome)
    outerNow += 0.002

    let previous = RenderPhaseTimeline.current
    RenderPhaseTimeline.current = RenderPhaseTimeline(isRecording: true, clock: { innerNow })
    RenderPhaseTimeline.current?.begin(.stripChips)
    innerNow += 0.003
    let innerRecord = RenderPhaseTimeline.current?.finish()
    RenderPhaseTimeline.current = previous
    XCTAssertNotNil(innerRecord)
    XCTAssertEqual(innerRecord?.stripChipsMs ?? -1, 3.0, accuracy: 1e-6)

    // 恢复后外层仍在计时：继续走外层时钟并结算，应带着先前累积的子阶段耗时。
    outerNow += 0.002
    let record = RenderPhaseTimeline.current?.finish()
    RenderPhaseTimeline.current = nil
    guard let record else { XCTFail("应返回记录"); return }
    XCTAssertEqual(record.stripChromeMs, 4.0, accuracy: 1e-6)
    XCTAssertEqual(record.candidateStripMs, 4.0, accuracy: 1e-6)
  }

  func testPendingRecordTakeClearsSlot() {
    var now: CFTimeInterval = 0
    var timeline = RenderPhaseTimeline(isRecording: true, clock: { now })
    now += 0.001
    let record = timeline.finish()
    RenderPhaseTimeline.pendingRecord = record
    XCTAssertEqual(RenderPhaseTimeline.takePendingRecord(), record)
    XCTAssertNil(RenderPhaseTimeline.pendingRecord)
    XCTAssertNil(RenderPhaseTimeline.takePendingRecord())
  }

  // MARK: - 渲染子阶段与手势笔次绑定

  private func makePhaseRecord(candidateStripMs: Double) -> RenderPhaseRecord {
    RenderPhaseRecord(
      stateUpdateMs: 0, candidateMergeMs: 0, candidateStripMs: candidateStripMs,
      panelAnnotationsMs: 0, spellingStripMs: 0, glossesMs: 0,
      onlineCandidatesMs: 0, tailMs: 0, otherMs: 0)
  }

  func testTakePendingRecordOnOrAfterKeepsStaleRecordInPlace() {
    // 上一笔（或普通打字）残留：令牌等于当前序号，对本笔而言是旧记录。
    let stale = makePhaseRecord(candidateStripMs: 4.59)
    let staleToken = RenderPhaseTimeline.callToken
    RenderPhaseTimeline.setPendingRecord(stale, token: staleToken)
    // 未渲染的笔取快照后按令牌筛选：不得取走、也不得清掉无关残留。
    XCTAssertNil(RenderPhaseTimeline.takePendingRecord(onOrAfter: staleToken))
    XCTAssertEqual(RenderPhaseTimeline.pendingRecord, stale)
    // 快照之后发生的渲染（令牌必然更大）才允许取走。
    let fresh = makePhaseRecord(candidateStripMs: 8.94)
    RenderPhaseTimeline.setPendingRecord(fresh, token: staleToken + 1)
    XCTAssertEqual(RenderPhaseTimeline.takePendingRecord(onOrAfter: staleToken), fresh)
    XCTAssertNil(RenderPhaseTimeline.pendingRecord)
  }

  /// 复现真机性能 ID 23 / 61 的串笔序列：正常渲染 → 预览（不渲染）→ 未处理 → 正常渲染。
  func testUnhandledStrokeBetweenRendersCarriesNoSubphases() {
    defer { RenderPhaseTimeline.setPendingRecord(nil, token: 0) }
    // 第 1 笔：抬手前取快照，随后正常渲染（令牌 > 快照），正常笔消费自己的子阶段。
    let mark1 = RenderPhaseTimeline.callToken
    let t1 = RenderPhaseTimeline.beginCall()
    RenderPhaseTimeline.setPendingRecord(makePhaseRecord(candidateStripMs: 5.73), token: t1)
    let first = RenderPhaseTimeline.takePendingRecord(onOrAfter: mark1)
    XCTAssertNotNil(first, "正常笔应取得本笔渲染子阶段")
    XCTAssertEqual(first?.candidateStripMs ?? -1, 5.73, accuracy: 1e-6)

    // 第 2 笔：预览路径不调用 render()，槽位保持为空。
    XCTAssertNil(RenderPhaseTimeline.pendingRecord)

    // 第 3 笔：未处理请求跳过渲染——不得消费任何记录，槽位保持为空。
    let markUnhandled = RenderPhaseTimeline.callToken
    XCTAssertNil(RenderPhaseTimeline.pendingRecord)
    XCTAssertNil(RenderPhaseTimeline.takePendingRecord(onOrAfter: markUnhandled))
    XCTAssertNil(RenderPhaseTimeline.pendingRecord, "未处理笔不得消费、也不得清掉无关残留")

    // 第 4 笔：正常渲染，令牌在未处理笔快照之后，正常笔拿到完整子阶段。
    let t4 = RenderPhaseTimeline.beginCall()
    XCTAssertGreaterThan(t4, markUnhandled)
    RenderPhaseTimeline.setPendingRecord(makePhaseRecord(candidateStripMs: 8.85), token: t4)
    let fourth = RenderPhaseTimeline.takePendingRecord(onOrAfter: markUnhandled)
    XCTAssertEqual(fourth?.candidateStripMs ?? -1, 8.85, accuracy: 1e-6)
    XCTAssertNil(RenderPhaseTimeline.pendingRecord)
  }

  func testSetPendingRecordNilClearsSlotAndToken() {
    RenderPhaseTimeline.setPendingRecord(makePhaseRecord(candidateStripMs: 1.0), token: 99)
    XCTAssertNotNil(RenderPhaseTimeline.pendingRecord)
    // 与旧写法一致：关闭采样（record=nil）时清掉残留，避免留给下一笔。
    RenderPhaseTimeline.setPendingRecord(nil, token: 100)
    XCTAssertNil(RenderPhaseTimeline.pendingRecord)
    XCTAssertNil(RenderPhaseTimeline.takePendingRecord(onOrAfter: 99))
  }

  // MARK: - 轨迹长度分档

  func testSampleCountBucketBoundaries() {
    typealias Recorder = GlidePerformanceTimelineRecorder
    XCTAssertEqual(Recorder.sampleCountBucket(8), "1-8")
    XCTAssertEqual(Recorder.sampleCountBucket(9), "9-16")
    XCTAssertEqual(Recorder.sampleCountBucket(16), "9-16")
    XCTAssertEqual(Recorder.sampleCountBucket(17), "17-24")
    XCTAssertEqual(Recorder.sampleCountBucket(24), "17-24")
    XCTAssertEqual(Recorder.sampleCountBucket(25), "25-32")
    XCTAssertEqual(Recorder.sampleCountBucket(32), "25-32")
    XCTAssertEqual(Recorder.sampleCountBucket(33), "33-48")
    XCTAssertEqual(Recorder.sampleCountBucket(48), "33-48")
    XCTAssertEqual(Recorder.sampleCountBucket(49), "49-64")
    XCTAssertEqual(Recorder.sampleCountBucket(64), "49-64")
    XCTAssertEqual(Recorder.sampleCountBucket(65), "65+")
    XCTAssertEqual(Recorder.sampleCountBucket(200), "65+")
  }

  // MARK: - 笔序计数器

  func testStrokeSequenceCountsAcrossGridChanges() {
    var sequence = GlidePerformanceTimelineRecorder.StrokeSequence()
    let grids = [9, 9, 26, 9, 26]
    let results = grids.map { sequence.advance(grid: $0) }
    XCTAssertEqual(results.map(\.strokeIndex), [0, 1, 2, 3, 4])
    XCTAssertEqual(results.map(\.strokesSinceGridChange), [0, 1, 0, 0, 0])
  }

  func testStrokeSequenceCountsSameGridAfterFirst() {
    var sequence = GlidePerformanceTimelineRecorder.StrokeSequence()
    let results = [26, 26, 26].map { sequence.advance(grid: $0) }
    XCTAssertEqual(results.map(\.strokeIndex), [0, 1, 2])
    XCTAssertEqual(results.map(\.strokesSinceGridChange), [0, 1, 2])
  }

  // MARK: - 落盘字段

  private func makeDirectory() throws -> URL {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("render-phase-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
  }

  private func parsedLines(_ url: URL) throws -> [[String: Any]] {
    let raw = try String(contentsOf: url, encoding: .utf8)
    return try raw.split(separator: "\n").map {
      try XCTUnwrap(JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any])
    }
  }

  func testRecorderWritesPhaseAndExtraFieldsWhenEnabled() throws {
    let dir = try makeDirectory()
    defer { try? FileManager.default.removeItem(at: dir) }
    let recorder = GlidePerformanceTimelineRecorder.shared
    recorder.configure(directory: dir.path, enabled: true)
    defer { recorder.configure(directory: nil, enabled: false) }

    let phases = RenderPhaseRecord(
      stateUpdateMs: 1.234, candidateMergeMs: 0.556, candidateStripMs: 3.4,
      panelAnnotationsMs: 0.005, spellingStripMs: 2.0, glossesMs: 0.001,
      onlineCandidatesMs: 0, tailMs: 0.5, otherMs: 0.111,
      stripChromeMs: 0.126, stripChipsMs: 1.4, stripLayoutMs: 0.444,
      stripPillMs: 0.007, stripTransitionMs: 0.235)
    let entry = GlidePerformanceTimelineRecorder.Entry(
      strokeId: 1, grid: 9, deliveryPath: "sync", handled: true,
      liftToEnqueueMs: 0.1, queueWaitMs: 0.2, engineMs: 3.0, mainHopMs: 0.3,
      renderMs: 4.0, firstFrameProxyMs: 5.0, totalToRenderMs: 7.0,
      renderPhases: phases,
      sampleCountBucket: GlidePerformanceTimelineRecorder.sampleCountBucket(12),
      strokeIndex: 4, strokesSinceGridChange: 2)
    recorder.record(entry, isSensitiveContext: false)

    let url = try XCTUnwrap(GlidePerformanceTimelineRecorder.url(in: dir.path))
    let lines = try parsedLines(url)
    XCTAssertEqual(lines.count, 1)
    let row = lines[0]
    XCTAssertEqual(row["render_phase_state_update_ms"] as? Double, 1.23)
    XCTAssertEqual(row["render_phase_candidate_merge_ms"] as? Double, 0.56)
    XCTAssertEqual(row["render_phase_candidate_strip_ms"] as? Double, 3.4)
    XCTAssertEqual(row["render_phase_panel_annotations_ms"] as? Double, 0.01)
    XCTAssertEqual(row["render_phase_spelling_strip_ms"] as? Double, 2.0)
    XCTAssertEqual(row["render_phase_glosses_ms"] as? Double, 0.0)
    XCTAssertEqual(row["render_phase_online_candidates_ms"] as? Double, 0.0)
    XCTAssertEqual(row["render_phase_tail_ms"] as? Double, 0.5)
    XCTAssertEqual(row["render_phase_other_ms"] as? Double, 0.11)
    XCTAssertEqual(row["render_phase_strip_chrome_ms"] as? Double, 0.13)
    XCTAssertEqual(row["render_phase_strip_chips_ms"] as? Double, 1.4)
    XCTAssertEqual(row["render_phase_strip_layout_ms"] as? Double, 0.44)
    XCTAssertEqual(row["render_phase_strip_pill_ms"] as? Double, 0.01)
    XCTAssertEqual(row["render_phase_strip_transition_ms"] as? Double, 0.24)
    XCTAssertEqual(row["sample_count_bucket"] as? String, "9-16")
    XCTAssertEqual(row["stroke_index"] as? Int, 4)
    XCTAssertEqual(row["strokes_since_grid_change"] as? Int, 2)
  }

  func testRecorderWritesChromeSubphaseFields() throws {
    let dir = try makeDirectory()
    defer { try? FileManager.default.removeItem(at: dir) }
    let recorder = GlidePerformanceTimelineRecorder.shared
    recorder.configure(directory: dir.path, enabled: true)
    defer { recorder.configure(directory: nil, enabled: false) }

    let phases = RenderPhaseRecord(
      stateUpdateMs: 0.1, candidateMergeMs: 0.1, candidateStripMs: 0.5,
      panelAnnotationsMs: 0, spellingStripMs: 0, glossesMs: 0,
      onlineCandidatesMs: 0, tailMs: 0, otherMs: 0,
      stripChromeMs: 0.4, stripChipsMs: 0.1,
      chromeSnapshotMs: 0.25, chromeTopbarMs: 0.07, chromeDecorMs: 0.011, chromeLayoutMs: 0.06)
    let entry = GlidePerformanceTimelineRecorder.Entry(
      strokeId: 5, grid: 9, deliveryPath: "sync", handled: true,
      liftToEnqueueMs: 0.1, queueWaitMs: 0.2, engineMs: 3.0, mainHopMs: 0.3,
      renderMs: 4.0, firstFrameProxyMs: nil, totalToRenderMs: 7.0,
      renderPhases: phases,
      sampleCountBucket: "1-8", strokeIndex: 0, strokesSinceGridChange: 0)
    recorder.record(entry, isSensitiveContext: false)

    let url = try XCTUnwrap(GlidePerformanceTimelineRecorder.url(in: dir.path))
    let row = try parsedLines(url)[0]
    XCTAssertEqual(row["render_phase_strip_chrome_snapshot_ms"] as? Double, 0.25)
    XCTAssertEqual(row["render_phase_strip_chrome_topbar_ms"] as? Double ?? -1, 0.07, accuracy: 1e-9)
    XCTAssertEqual(row["render_phase_strip_chrome_layout_ms"] as? Double ?? -1, 0.06, accuracy: 1e-9)
    XCTAssertEqual(row["render_phase_strip_chrome_decor_ms"] as? Double ?? -1, 0.01, accuracy: 1e-9)
  }

  func testRecorderOmitsNewFieldsWhenEntryHasNone() throws {
    let dir = try makeDirectory()
    defer { try? FileManager.default.removeItem(at: dir) }
    let recorder = GlidePerformanceTimelineRecorder.shared
    recorder.configure(directory: dir.path, enabled: true)
    defer { recorder.configure(directory: nil, enabled: false) }

    let entry = GlidePerformanceTimelineRecorder.Entry(
      strokeId: 2, grid: 26, deliveryPath: "async", handled: false,
      liftToEnqueueMs: 0.1, queueWaitMs: 0.2, engineMs: 3.0, mainHopMs: 0.3,
      renderMs: 4.0, firstFrameProxyMs: nil, totalToRenderMs: 7.0)
    recorder.record(entry, isSensitiveContext: false)

    let url = try XCTUnwrap(GlidePerformanceTimelineRecorder.url(in: dir.path))
    let row = try parsedLines(url)[0]
    for key in [
      "render_phase_state_update_ms", "render_phase_candidate_merge_ms",
      "render_phase_candidate_strip_ms", "render_phase_panel_annotations_ms",
      "render_phase_spelling_strip_ms", "render_phase_glosses_ms",
      "render_phase_online_candidates_ms", "render_phase_tail_ms", "render_phase_other_ms",
      "render_phase_strip_chrome_ms", "render_phase_strip_chips_ms", "render_phase_strip_layout_ms",
      "render_phase_strip_pill_ms", "render_phase_strip_transition_ms",
      "sample_count_bucket", "stroke_index", "strokes_since_grid_change",
    ] {
      XCTAssertNil(row[key], "关闭采样时不应写出 \(key)")
    }
    XCTAssertEqual(row["grid"] as? Int, 26)
    XCTAssertEqual(row["engine_ms"] as? Double, 3.0)
  }

  func testRecorderDisablesFieldsWhenDisabled() throws {
    let dir = try makeDirectory()
    defer { try? FileManager.default.removeItem(at: dir) }
    let recorder = GlidePerformanceTimelineRecorder.shared
    recorder.configure(directory: dir.path, enabled: false)
    defer { recorder.configure(directory: nil, enabled: false) }

    let entry = GlidePerformanceTimelineRecorder.Entry(
      strokeId: 3, grid: 9, deliveryPath: "sync", handled: true,
      liftToEnqueueMs: 0.1, queueWaitMs: 0.2, engineMs: 3.0, mainHopMs: 0.3,
      renderMs: 4.0, firstFrameProxyMs: nil, totalToRenderMs: 7.0,
      renderPhases: RenderPhaseRecord(
        stateUpdateMs: 1, candidateMergeMs: 1, candidateStripMs: 1,
        panelAnnotationsMs: 1, spellingStripMs: 1, glossesMs: 1,
        onlineCandidatesMs: 1, tailMs: 1, otherMs: 1),
      sampleCountBucket: "1-8", strokeIndex: 0, strokesSinceGridChange: 0)
    recorder.record(entry, isSensitiveContext: false)

    let url = try XCTUnwrap(GlidePerformanceTimelineRecorder.url(in: dir.path))
    XCTAssertFalse(FileManager.default.fileExists(atPath: url.path), "关闭录制时不应写文件")
  }

  func testSensitiveContextSkipsPhaseFields() throws {
    let dir = try makeDirectory()
    defer { try? FileManager.default.removeItem(at: dir) }
    let recorder = GlidePerformanceTimelineRecorder.shared
    recorder.configure(directory: dir.path, enabled: true)
    defer { recorder.configure(directory: nil, enabled: false) }

    let entry = GlidePerformanceTimelineRecorder.Entry(
      strokeId: 4, grid: 9, deliveryPath: "sync", handled: true,
      liftToEnqueueMs: 0.1, queueWaitMs: 0.2, engineMs: 3.0, mainHopMs: 0.3,
      renderMs: 4.0, firstFrameProxyMs: nil, totalToRenderMs: 7.0,
      renderPhases: RenderPhaseRecord(
        stateUpdateMs: 1, candidateMergeMs: 1, candidateStripMs: 1,
        panelAnnotationsMs: 1, spellingStripMs: 1, glossesMs: 1,
        onlineCandidatesMs: 1, tailMs: 1, otherMs: 1),
      sampleCountBucket: "1-8", strokeIndex: 0, strokesSinceGridChange: 0)
    recorder.record(entry, isSensitiveContext: true)

    let url = try XCTUnwrap(GlidePerformanceTimelineRecorder.url(in: dir.path))
    XCTAssertFalse(FileManager.default.fileExists(atPath: url.path), "敏感上下文即使带阶段字段也不落盘")
  }
}
