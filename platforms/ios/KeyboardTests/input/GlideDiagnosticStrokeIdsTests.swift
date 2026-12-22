import Foundation
import XCTest

/// P0 可追溯性：触摸日志与性能时间线共用会话内匿名笔号与环境字段。
/// 取消 / 异步乱序 / 切输入框只会让某一侧缺行，两份日志按 `stroke_id` 直接配对，不再依赖时间就近匹配。
final class GlideDiagnosticStrokeIdsTests: XCTestCase {
  private var state: URL!
  private let touchRecorder = GlideStartTouchRecorder()
  private let perfRecorder = GlidePerformanceTimelineRecorder()

  override func setUp() {
    super.setUp()
    state = FileManager.default.temporaryDirectory
      .appendingPathComponent("msime-glide-diag-\(UUID().uuidString)", isDirectory: true)
    try? FileManager.default.createDirectory(at: state, withIntermediateDirectories: true)
  }

  override func tearDown() {
    try? FileManager.default.removeItem(at: state)
    super.tearDown()
  }

  private var touchFile: URL { state.appendingPathComponent(GlideStartTouchRecorder.fileName) }
  private var perfFile: URL { state.appendingPathComponent(GlidePerformanceTimelineRecorder.fileName) }

  private func readLines(_ url: URL) throws -> [[String: Any]] {
    let data = try Data(contentsOf: url)
    return data.split(separator: UInt8(0x0A)).compactMap {
      try? JSONSerialization.jsonObject(with: Data($0)) as? [String: Any]
    }
  }

  private func touchFrames() -> [CGRect] {
    let rows: [(String, CGFloat)] = [("qwertyuiop", 0), ("asdfghjkl", 0.5), ("zxcvbnm", 1.5)]
    var frames = [CGRect](repeating: .null, count: 26)
    for (row, (letters, indent)) in rows.enumerated() {
      for (column, letter) in letters.unicodeScalars.enumerated() {
        frames[Int(letter.value - UnicodeScalar("a").value)] =
          CGRect(x: (CGFloat(column) + indent) * 36, y: CGFloat(row) * 48, width: 30, height: 40)
      }
    }
    return frames
  }

  func testAllocatesMonotonicUniqueIdsAcrossThreads() {
    let allocator = GlideDiagnosticStrokeIds()
    let sequential = (0..<64).map { _ in allocator.allocate() }
    XCTAssertEqual(sequential.count, Set(sequential).count, "串行分配不得重复")
    XCTAssertEqual(sequential, sequential.sorted(), "串行分配必须单调递增")

    let concurrentLock = NSLock()
    var concurrent: [UInt64] = []
    DispatchQueue.concurrentPerform(iterations: 200) { _ in
      let id = allocator.allocate()
      concurrentLock.lock()
      concurrent.append(id)
      concurrentLock.unlock()
    }
    XCTAssertEqual(concurrent.count, Set(concurrent).count, "并发分配不得重复")
    XCTAssertTrue(concurrent.allSatisfy { $0 > sequential.last! }, "并发分配必须延续既有序号")
  }

  func testPerformanceRecorderStrokeIdsShareTheSameAllocator() {
    let first = GlidePerformanceTimelineRecorder.shared.allocateStrokeId()
    let second = GlidePerformanceTimelineRecorder.shared.allocateStrokeId()
    let direct = GlideDiagnosticStrokeIds.shared.allocate()
    XCTAssertEqual(second, first + 1, "性能记录器必须走共享分配器")
    XCTAssertEqual(direct, second + 1, "触摸侧与性能侧取到的是同一个序列")
  }

  /// 两份日志的每一行都带同一进程内随机会话号：笔号跨启动从 1 重新计，配对靠 (session_id, stroke_id)。
  func testTouchAndPerformanceRowsShareTheProcessSessionId() throws {
    touchRecorder.configure(directory: state.path, enabled: true)
    perfRecorder.configure(directory: state.path, enabled: true)
    var touch = GlideStartTouchRecorder.Touch(
      curve: "smoothDecay", strokeId: 1, grid: 26, downKey: 6,
      down: CGPoint(x: 177, y: 68), sinceTap: nil, rapidTyping: false,
      startedInGap: false, frames: touchFrames(), semicolon: nil)
    touch.outcome = "glide"
    touchRecorder.record(touch)
    perfRecorder.record(
      GlidePerformanceTimelineRecorder.Entry(
        strokeId: 1, grid: 26, deliveryPath: "async", handled: true,
        liftToEnqueueMs: 0.1, queueWaitMs: 0.2, engineMs: 5.0, mainHopMs: 0.1,
        renderMs: 2.0, firstFrameProxyMs: nil, totalToRenderMs: 7.3),
      isSensitiveContext: false)

    let touchRows = try readLines(touchFile)
    let perfRows = try readLines(perfFile)
    let touchSession = touchRows[0]["session_id"] as? String
    let perfSession = perfRows[0]["session_id"] as? String
    XCTAssertEqual(touchSession, perfSession, "两侧必须写同一个进程会话号")
    XCTAssertEqual(touchSession?.count, 16, "会话号是 16 位十六进制")
    XCTAssertEqual(touchSession, GlideDiagnosticSessionId.value, "会话号在进程生命周期内稳定")
  }

  /// 同一笔：触摸行与性能行写同一个 `stroke_id`，性能行带环境字段与拒绝原因。
  func testTouchAndPerformanceRowsJoinOnStrokeId() throws {
    touchRecorder.configure(directory: state.path, enabled: true)
    perfRecorder.configure(directory: state.path, enabled: true)

    let strokeId = GlideDiagnosticStrokeIds.shared.allocate()
    var touch = GlideStartTouchRecorder.Touch(
      curve: "smoothDecay", strokeId: strokeId, grid: 26, downKey: 6,
      down: CGPoint(x: 177, y: 68), sinceTap: 20, rapidTyping: true,
      startedInGap: false, frames: touchFrames(), semicolon: nil)
    touch.addEvent(x: 214, y: 68, milliseconds: 33.3333, allowVertical: false)
    touch.markBegan()
    touch.outcome = "glide"
    touch.end = [240, 68, 120]
    touch.path = 63.5
    touchRecorder.record(touch)

    // 未处理笔：handled=false 时拒绝原因必须落盘，且不得带渲染子阶段。
    perfRecorder.record(
      GlidePerformanceTimelineRecorder.Entry(
        strokeId: strokeId, grid: 26, deliveryPath: "sync", handled: false,
        liftToEnqueueMs: 0, queueWaitMs: 0, engineMs: 1.5, mainHopMs: 0,
        renderMs: 0, firstFrameProxyMs: nil, totalToRenderMs: 1.5,
        enginePath: "builtin", rejectReason: "engine_unhandled",
        build: GlideDiagnosticMeta.build, scheme: "quanpin", curve: "smoothDecay"),
      isSensitiveContext: false)

    let touchRows = try readLines(touchFile)
    XCTAssertEqual(touchRows.count, 1)
    XCTAssertEqual(touchRows[0]["stroke_id"] as? UInt64, strokeId, "触摸行必须携带共享笔号")
    XCTAssertNotNil(touchRows[0]["build"], "触摸行必须带构建号")
    XCTAssertEqual(touchRows[0]["out"] as? String, "glide")

    let perfRows = try readLines(perfFile)
    XCTAssertEqual(perfRows.count, 1)
    XCTAssertEqual(perfRows[0]["stroke_id"] as? UInt64, strokeId, "性能行与触摸行同号才能配对")
    XCTAssertEqual(perfRows[0]["reject_reason"] as? String, "engine_unhandled")
    XCTAssertEqual(perfRows[0]["engine_path"] as? String, "builtin")
    XCTAssertEqual(perfRows[0]["scheme"] as? String, "quanpin")
    XCTAssertEqual(perfRows[0]["curve"] as? String, "smoothDecay")
    XCTAssertEqual(perfRows[0]["build"] as? String, GlideDiagnosticMeta.build)
    XCTAssertNil(perfRows[0]["render_phase_candidate_strip_ms"], "未处理笔不得携带渲染子阶段")

    // 另一笔正常交付：同号写入两侧，配对后各得一行。
    let nextId = GlideDiagnosticStrokeIds.shared.allocate()
    var secondTouch = GlideStartTouchRecorder.Touch(
      curve: "gboardSpec", strokeId: nextId, grid: 26, downKey: 9,
      down: CGPoint(x: 250, y: 68), sinceTap: nil, rapidTyping: false,
      startedInGap: false, frames: touchFrames(), semicolon: nil)
    secondTouch.outcome = "glide"
    touchRecorder.record(secondTouch)
    perfRecorder.record(
      GlidePerformanceTimelineRecorder.Entry(
        strokeId: nextId, grid: 26, deliveryPath: "async", handled: true,
        liftToEnqueueMs: 0.1, queueWaitMs: 0.2, engineMs: 26, mainHopMs: 0.03,
        renderMs: 6.8, firstFrameProxyMs: 38, totalToRenderMs: 34,
        enginePath: "builtin", rejectReason: nil,
        build: GlideDiagnosticMeta.build, scheme: "quanpin", curve: "smoothDecay"),
      isSensitiveContext: false)

    let joinedPerf = try readLines(perfFile)
    XCTAssertEqual(joinedPerf.count, 2)
    XCTAssertNil(joinedPerf[1]["reject_reason"], "正常交付不带拒绝原因")
    XCTAssertEqual(Set(joinedPerf.compactMap { $0["stroke_id"] as? UInt64 }), [strokeId, nextId])
  }

  /// 单独开关任一侧日志：关闭的一侧不写文件，开着的一侧照常按共享笔号记录。
  func testEnablingOneLogOnlyDoesNotBreakTheOther() throws {
    touchRecorder.configure(directory: state.path, enabled: true)
    perfRecorder.configure(directory: state.path, enabled: false)
    let strokeId = GlideDiagnosticStrokeIds.shared.allocate()
    var touch = GlideStartTouchRecorder.Touch(
      curve: "smoothDecay", strokeId: strokeId, grid: 9, downKey: 3,
      down: CGPoint(x: 90, y: 40), sinceTap: nil, rapidTyping: false,
      startedInGap: false, frames: touchFrames(), semicolon: nil)
    touch.outcome = "cancelled"
    touchRecorder.record(touch)
    perfRecorder.record(
      GlidePerformanceTimelineRecorder.Entry(
        strokeId: strokeId, grid: 9, deliveryPath: "sync", handled: false,
        liftToEnqueueMs: 0, queueWaitMs: 0, engineMs: 0, mainHopMs: 0,
        renderMs: 0, firstFrameProxyMs: nil, totalToRenderMs: 0,
        rejectReason: "not_armed"),
      isSensitiveContext: false)
    XCTAssertTrue(FileManager.default.fileExists(atPath: touchFile.path), "开着的触摸日志照常落盘")
    XCTAssertFalse(FileManager.default.fileExists(atPath: perfFile.path), "关着的性能日志不落盘")
    let rows = try readLines(touchFile)
    XCTAssertEqual(rows[0]["out"] as? String, "cancelled", "取消笔也要留痕且带笔号")
    XCTAssertEqual(rows[0]["stroke_id"] as? UInt64, strokeId)
  }

  // MARK: - P0-3 逐笔阶段耗时

  private func stageProfileJSON() -> [String: Any] {
    [
      "ok": true,
      "value": [
        "profile_schema": 3,
        "matcher_ms": 2.5, "beam_ms": 0.75, "beam_hit_hurry": true, "beam_hit_hard": false,
        "beam_expansions": 120, "beam_states_peak": 48, "beam_pruned": 900,
        "beam_expand_attempts": 130, "beam_reach_filtered": 5, "beam_trie_filtered": 2,
        "beam_candidate_prefixes": 123, "beam_positions_lower_filtered": 700,
        "beam_positions_prior_filtered": 100, "beam_prefixes_dropped_geometry": 3,
        "beam_prefixes_dropped_prior": 4, "beam_prefixes_dropped_prune": 40,
        "beam_prefixes_dropped_ceiling": 2, "beam_prefixes_kept": 77,
        "lex_regular_ms": 3.25, "lex_buckets": 12, "lex_regular_evals": 40, "lex_regular_timed_out": true,
        "lex_long_ms": 1.5, "lex_long_evals": 8, "lex_long_overlap_evals": 4, "lex_long_timed_out": false,
        "compositional_ms": 0.5, "compositional_hits": 3,
        "sqlite_or_fallback_ms": 0.0, "dict_rank_ms": 1.2,
        "rerank_ms": 0.4, "post_decode_ms": 0.2,
        "post_path": "single_stroke",
        "post_collect_executed": true, "post_first_rerank_executed": true,
        "post_second_rerank_executed": true, "post_merge_executed": true,
        "post_collect_batches_ms": 0.09, "post_first_rerank_ms": 0.11,
        "post_second_rerank_ms": 0.05, "post_merge_ms": 0.02,
        "post_collect_readings": 2, "post_collect_rows": 5,
        "post_first_rerank_candidates": 5, "post_second_rerank_candidates": 4,
        "post_merge_candidates": 6, "post_second_rerank": true,
      ],
    ]
  }

  func testStageProfileParsesEngineJSONFields() throws {
    let profile = try XCTUnwrap(MetasequoiaInputSessionBridge.GlideStageProfile(json: stageProfileJSON()))
    XCTAssertEqual(profile.profileSchema, 3)
    XCTAssertEqual(profile.matcherMs, 2.5)
    XCTAssertEqual(profile.beamMs, 0.75)
    XCTAssertTrue(profile.beamHitHurry)
    XCTAssertFalse(profile.beamHitHard)
    XCTAssertEqual(profile.beamExpansions, 120)
    XCTAssertEqual(profile.beamStatesPeak, 48)
    XCTAssertEqual(profile.beamPruned, 900)
    // 任务 F2：Beam 精确计数。
    XCTAssertEqual(profile.beamExpandAttempts, 130)
    XCTAssertEqual(profile.beamReachFiltered, 5)
    XCTAssertEqual(profile.beamTrieFiltered, 2)
    XCTAssertEqual(profile.beamCandidatePrefixes, 123)
    XCTAssertEqual(profile.beamPositionsLowerFiltered, 700)
    XCTAssertEqual(profile.beamPositionsPriorFiltered, 100)
    XCTAssertEqual(profile.beamPrefixesDroppedGeometry, 3)
    XCTAssertEqual(profile.beamPrefixesDroppedPrior, 4)
    XCTAssertEqual(profile.beamPrefixesDroppedPrune, 40)
    XCTAssertEqual(profile.beamPrefixesDroppedCeiling, 2)
    XCTAssertEqual(profile.beamPrefixesKept, 77)
    XCTAssertEqual(profile.lexRegularMs, 3.25)
    XCTAssertEqual(profile.lexBuckets, 12)
    XCTAssertEqual(profile.lexRegularEvals, 40)
    XCTAssertTrue(profile.lexRegularTimedOut)
    XCTAssertEqual(profile.lexLongMs, 1.5)
    XCTAssertEqual(profile.lexLongEvals, 8)
    XCTAssertEqual(profile.lexLongOverlapEvals, 4)
    XCTAssertFalse(profile.lexLongTimedOut)
    XCTAssertEqual(profile.compositionalMs, 0.5)
    XCTAssertEqual(profile.compositionalHits, 3)
    XCTAssertEqual(profile.sqliteOrFallbackMs, 0.0)
    XCTAssertEqual(profile.dictRankMs, 1.2)
    XCTAssertEqual(profile.rerankMs, 0.4)
    XCTAssertEqual(profile.postDecodeMs, 0.2)
    // 任务 E1：候选处理互不重叠拆分字段。
    XCTAssertEqual(profile.postPath, "single_stroke")
    XCTAssertEqual(profile.postCollectExecuted, true)
    XCTAssertEqual(profile.postFirstRerankExecuted, true)
    XCTAssertEqual(profile.postSecondRerankExecuted, true)
    XCTAssertEqual(profile.postMergeExecuted, true)
    XCTAssertEqual(profile.postCollectBatchesMs, 0.09)
    XCTAssertEqual(profile.postFirstRerankMs, 0.11)
    XCTAssertEqual(profile.postSecondRerankMs, 0.05)
    XCTAssertEqual(profile.postMergeMs, 0.02)
    XCTAssertEqual(profile.postCollectReadings, 2)
    XCTAssertEqual(profile.postCollectRows, 5)
    XCTAssertEqual(profile.postFirstRerankCandidates, 5)
    XCTAssertEqual(profile.postSecondRerankCandidates, 4)
    XCTAssertEqual(profile.postMergeCandidates, 6)
    XCTAssertTrue(profile.postSecondRerank)
    XCTAssertTrue(profile.hasCandidateProcessingFields)
    XCTAssertTrue(profile.hasBeamPreciseCounts)
    XCTAssertNil(MetasequoiaInputSessionBridge.GlideStageProfile(json: ["ok": true]), "缺 value 对象必须返回 nil")
  }

  /// 任务 F1：旧引擎样本缺 E1/E2 字段时必须保持 nil（未采集），不得读成零；
  /// 未执行的段（续滑）带 false 标记，与“实测为零”区分。
  func testLegacyAndNonApplicableEnginesAreDistinguishedFromZero() throws {
    // 旧引擎：只有旧字段。
    let legacy: [String: Any] = [
      "matcher_ms": 1.0, "beam_ms": 2.0, "lex_regular_ms": 3.0,
      "rerank_ms": 4.0, "post_decode_ms": 5.0,
    ]
    let legacyProfile = try XCTUnwrap(MetasequoiaInputSessionBridge.GlideStageProfile(json: legacy))
    XCTAssertEqual(legacyProfile.profileSchema, 0)
    XCTAssertNil(legacyProfile.postCollectBatchesMs, "旧引擎缺 E1 字段须为 nil 而非 0")
    XCTAssertNil(legacyProfile.postFirstRerankMs)
    XCTAssertNil(legacyProfile.beamExpandAttempts, "旧引擎缺 E2 精确计数须为 nil")
    XCTAssertNil(legacyProfile.compositionalHits)
    XCTAssertNil(legacyProfile.postPath)
    XCTAssertFalse(legacyProfile.hasCandidateProcessingFields)
    XCTAssertFalse(legacyProfile.hasBeamPreciseCounts)

    // 新版续滑：E1 四段未执行，执行标记为 false，耗时字段存在且为 0（实测值），并有路径与多笔计时。
    let continuation: [String: Any] = [
      "profile_schema": 3,
      "matcher_ms": 1.0, "beam_ms": 2.0,
      "lex_regular_ms": 3.0, "rerank_ms": 4.0, "post_decode_ms": 5.0,
      "post_path": "continuation",
      "post_collect_executed": false, "post_first_rerank_executed": false,
      "post_second_rerank_executed": false, "post_merge_executed": false,
      "post_collect_batches_ms": 0.0, "post_first_rerank_ms": 0.0,
      "post_second_rerank_ms": 0.0, "post_merge_ms": 0.0,
      "post_multi_lattice_ms": 0.8, "post_multi_lattice_candidates": 12,
      "post_backtrack_ms": 0.4,
    ]
    let contProfile = try XCTUnwrap(MetasequoiaInputSessionBridge.GlideStageProfile(json: continuation))
    XCTAssertEqual(contProfile.postPath, "continuation")
    XCTAssertEqual(contProfile.postCollectExecuted, false)
    XCTAssertEqual(contProfile.postFirstRerankMs, 0.0, "实测为零仍应可读")
    XCTAssertEqual(contProfile.postMultiLatticeMs, 0.8)
    XCTAssertEqual(contProfile.postMultiLatticeCandidates, 12)
    XCTAssertEqual(contProfile.postBacktrackMs, 0.4)

    // 布尔值不能冒充数值：`post_first_rerank_ms: true` 读作 nil。
    let boolMasquerade: [String: Any] = ["post_first_rerank_ms": true, "beam_prefixes_kept": false]
    let boolProfile = try XCTUnwrap(MetasequoiaInputSessionBridge.GlideStageProfile(json: boolMasquerade))
    XCTAssertNil(boolProfile.postFirstRerankMs)
    XCTAssertNil(boolProfile.beamPrefixesKept)
  }

  /// 性能行按 `engine_stage_*` 落盘逐笔阶段耗时与按下→反馈→抬手→请求分段。
  func testPerfRowCarriesStageTimingsAndTouchSegments() throws {
    perfRecorder.configure(directory: state.path, enabled: true)
    let profile = try XCTUnwrap(MetasequoiaInputSessionBridge.GlideStageProfile(json: stageProfileJSON()))
    let strokeId = GlideDiagnosticStrokeIds.shared.allocate()
    perfRecorder.record(
      GlidePerformanceTimelineRecorder.Entry(
        strokeId: strokeId, grid: 26, deliveryPath: "async", handled: true,
        liftToEnqueueMs: 0.07, queueWaitMs: 0.05, engineMs: 26.47, mainHopMs: 0.03,
        renderMs: 6.84, firstFrameProxyMs: 38.91, totalToRenderMs: 34.93,
        downToFeedbackMs: 66.67, feedbackToLiftMs: 183.3, liftToRequestMs: 1.1,
        engineStages: profile),
      isSensitiveContext: false)
    let rows = try readLines(perfFile)
    XCTAssertEqual(rows.count, 1)
    XCTAssertEqual(rows[0]["down_to_feedback_ms"] as? Double, 66.67)
    XCTAssertEqual(rows[0]["feedback_to_lift_ms"] as? Double, 183.3)
    XCTAssertEqual(rows[0]["lift_to_request_ms"] as? Double, 1.1)
    XCTAssertEqual(rows[0]["engine_stage_matcher_ms"] as? Double, 2.5)
    XCTAssertEqual(rows[0]["engine_stage_beam_ms"] as? Double, 0.75)
    XCTAssertEqual((rows[0]["engine_stage_beam_hit_hurry"] as? Bool) ?? false, true)
    XCTAssertEqual(rows[0]["engine_stage_beam_expansions"] as? Int, 120)
    XCTAssertEqual(rows[0]["engine_stage_beam_states_peak"] as? Int, 48)
    XCTAssertEqual(rows[0]["engine_stage_beam_pruned"] as? Int, 900)
    XCTAssertEqual(rows[0]["engine_stage_lex_regular_ms"] as? Double, 3.25)
    XCTAssertEqual(rows[0]["engine_stage_lex_buckets"] as? Int, 12)
    XCTAssertEqual(rows[0]["engine_stage_lex_regular_evals"] as? Int, 40)
    XCTAssertEqual((rows[0]["engine_stage_lex_regular_timed_out"] as? Bool) ?? false, true)
    XCTAssertEqual(rows[0]["engine_stage_lex_long_ms"] as? Double, 1.5)
    XCTAssertEqual(rows[0]["engine_stage_compositional_ms"] as? Double, 0.5)
    XCTAssertEqual(rows[0]["engine_stage_dict_rank_ms"] as? Double, 1.2)
    XCTAssertEqual(rows[0]["engine_stage_rerank_ms"] as? Double, 0.4)
    XCTAssertEqual(rows[0]["engine_stage_post_decode_ms"] as? Double, 0.2)
    // 任务 E1：候选处理互不重叠拆分落盘。
    XCTAssertEqual(rows[0]["engine_stage_compositional_hits"] as? Int, 3)
    XCTAssertEqual(rows[0]["engine_stage_profile_schema"] as? Int, 3)
    XCTAssertEqual(rows[0]["engine_stage_post_path"] as? String, "single_stroke")
    XCTAssertEqual(rows[0]["engine_stage_post_collect_executed"] as? Bool, true)
    XCTAssertEqual(rows[0]["engine_stage_post_first_rerank_executed"] as? Bool, true)
    XCTAssertEqual(rows[0]["engine_stage_post_second_rerank_executed"] as? Bool, true)
    XCTAssertEqual(rows[0]["engine_stage_post_merge_executed"] as? Bool, true)
    XCTAssertEqual(rows[0]["engine_stage_post_collect_batches_ms"] as? Double, 0.09)
    XCTAssertEqual(rows[0]["engine_stage_post_first_rerank_ms"] as? Double, 0.11)
    XCTAssertEqual(rows[0]["engine_stage_post_second_rerank_ms"] as? Double, 0.05)
    XCTAssertEqual(rows[0]["engine_stage_post_merge_ms"] as? Double, 0.02)
    XCTAssertEqual(rows[0]["engine_stage_post_collect_readings"] as? Int, 2)
    XCTAssertEqual(rows[0]["engine_stage_post_collect_rows"] as? Int, 5)
    XCTAssertEqual(rows[0]["engine_stage_post_first_rerank_candidates"] as? Int, 5)
    XCTAssertEqual(rows[0]["engine_stage_post_second_rerank_candidates"] as? Int, 4)
    XCTAssertEqual(rows[0]["engine_stage_post_merge_candidates"] as? Int, 6)
    XCTAssertEqual(rows[0]["engine_stage_post_second_rerank"] as? Bool, true)
    // 任务 F2：Beam 精确计数落盘。
    XCTAssertEqual(rows[0]["engine_stage_beam_expand_attempts"] as? Int, 130)
    XCTAssertEqual(rows[0]["engine_stage_beam_reach_filtered"] as? Int, 5)
    XCTAssertEqual(rows[0]["engine_stage_beam_trie_filtered"] as? Int, 2)
    XCTAssertEqual(rows[0]["engine_stage_beam_candidate_prefixes"] as? Int, 123)
    XCTAssertEqual(rows[0]["engine_stage_beam_positions_lower_filtered"] as? Int, 700)
    XCTAssertEqual(rows[0]["engine_stage_beam_positions_prior_filtered"] as? Int, 100)
    XCTAssertEqual(rows[0]["engine_stage_beam_prefixes_dropped_geometry"] as? Int, 3)
    XCTAssertEqual(rows[0]["engine_stage_beam_prefixes_dropped_prior"] as? Int, 4)
    XCTAssertEqual(rows[0]["engine_stage_beam_prefixes_dropped_prune"] as? Int, 40)
    XCTAssertEqual(rows[0]["engine_stage_beam_prefixes_dropped_ceiling"] as? Int, 2)
    XCTAssertEqual(rows[0]["engine_stage_beam_prefixes_kept"] as? Int, 77)
    XCTAssertNil(rows[0]["engine_stage_beam_hit_hard"], "false 标志不落盘，保持行紧凑")
  }

  /// 任务 F1：旧引擎样本不写伪零；缺失字段不等于 0。
  func testLegacyEngineRowOmitsNewFieldsInsteadOfWritingZero() throws {
    perfRecorder.configure(directory: state.path, enabled: true)
    let legacyJSON: [String: Any] = [
      "matcher_ms": 1.0, "beam_ms": 2.0, "lex_regular_ms": 3.0,
      "rerank_ms": 4.0, "post_decode_ms": 5.0,
    ]
    let profile = try XCTUnwrap(MetasequoiaInputSessionBridge.GlideStageProfile(json: legacyJSON))
    perfRecorder.record(
      GlidePerformanceTimelineRecorder.Entry(
        strokeId: 1, grid: 26, deliveryPath: "async", handled: true,
        liftToEnqueueMs: 0.1, queueWaitMs: 0.2, engineMs: 5.0, mainHopMs: 0.1,
        renderMs: 2.0, firstFrameProxyMs: nil, totalToRenderMs: 7.3,
        engineStages: profile),
      isSensitiveContext: false)
    let rows = try readLines(perfFile)
    XCTAssertEqual(rows.count, 1)
    // 旧字段照常写
    XCTAssertEqual(rows[0]["engine_stage_matcher_ms"] as? Double, 1.0)
    // F1：E1/E2 新字段缺键不写（不是 0）
    for key in [
      "engine_stage_post_collect_batches_ms", "engine_stage_post_first_rerank_ms",
      "engine_stage_post_second_rerank_ms", "engine_stage_post_merge_ms",
      "engine_stage_beam_expand_attempts", "engine_stage_beam_prefixes_kept",
      "engine_stage_compositional_hits", "engine_stage_post_path",
    ] {
      XCTAssertNil(rows[0][key], "旧引擎缺字段时不应写入 \(key)")
    }
  }

  /// 任务 G1：真实 JSON 字节 → JSONSerialization → GlideStageProfile → 落盘 → 读回。
  /// 覆盖数值 0/1、0.0/1.0、true/false、缺键、null；数值 0/1 不得被 NSNumber 布尔桥接误判。
  func testRealJSONBytesRoundTripKeepsZeroOneAndBoolsDistinct() throws {
    let json = """
    {"profile_schema":3,"beam_trie_filtered":0,"beam_expand_attempts":1,
     "beam_prefixes_kept":0,"beam_prefixes_dropped_prior":1,
     "post_collect_executed":true,"post_second_rerank_executed":false,
     "post_collect_batches_ms":0.0,"post_first_rerank_ms":1.0,
     "post_second_rerank_ms":0,"post_merge_ms":1,
     "post_collect_readings":0,"post_first_rerank_candidates":1,
     "post_path":"single_stroke","post_second_rerank":true,
     "beam_hit_hurry":false,"beam_hit_hard":true}
    """
    let dict = try XCTUnwrap(
      JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
    let profile = try XCTUnwrap(MetasequoiaInputSessionBridge.GlideStageProfile(json: dict))

    // 数值 0/1 必须保留为数值（关键回归：0 曾被当成 Bool 丢成 nil）。
    XCTAssertEqual(profile.beamTrieFiltered, 0, "数值 0 不得被误判为布尔丢弃")
    XCTAssertEqual(profile.beamExpandAttempts, 1, "数值 1 不得被误判为布尔丢弃")
    XCTAssertEqual(profile.beamPrefixesKept, 0)
    XCTAssertEqual(profile.beamPrefixesDroppedPrior, 1)
    XCTAssertEqual(profile.postCollectBatchesMs, 0.0)
    XCTAssertEqual(profile.postFirstRerankMs, 1.0)
    XCTAssertEqual(profile.postSecondRerankMs, 0.0)
    XCTAssertEqual(profile.postMergeMs, 1.0)
    XCTAssertEqual(profile.postCollectReadings, 0)
    XCTAssertEqual(profile.postFirstRerankCandidates, 1)
    // 布尔字段真正按布尔解析。
    XCTAssertEqual(profile.postCollectExecuted, true)
    XCTAssertEqual(profile.postSecondRerankExecuted, false)
    XCTAssertEqual(profile.beamHitHurry, false)
    XCTAssertEqual(profile.beamHitHard, true)
    XCTAssertTrue(profile.postSecondRerank)

    // 落盘再读回，值保持一致（0/1 数值、true/false 布尔各归各位）。
    perfRecorder.configure(directory: state.path, enabled: true)
    defer { perfRecorder.configure(directory: nil, enabled: false) }
    perfRecorder.record(
      GlidePerformanceTimelineRecorder.Entry(
        strokeId: 1, grid: 26, deliveryPath: "async", handled: true,
        liftToEnqueueMs: 0.1, queueWaitMs: 0.2, engineMs: 2.0, mainHopMs: 0.1,
        renderMs: 1.0, firstFrameProxyMs: nil, totalToRenderMs: 4.0,
        engineStages: profile),
      isSensitiveContext: false)
    let row = try XCTUnwrap(readLines(perfFile).first)
    XCTAssertEqual(row["engine_stage_beam_trie_filtered"] as? Int, 0)
    XCTAssertEqual(row["engine_stage_beam_expand_attempts"] as? Int, 1)
    XCTAssertEqual(row["engine_stage_beam_prefixes_kept"] as? Int, 0)
    XCTAssertEqual(row["engine_stage_beam_prefixes_dropped_prior"] as? Int, 1)
    XCTAssertEqual(row["engine_stage_post_collect_batches_ms"] as? Double, 0.0)
    XCTAssertEqual(row["engine_stage_post_first_rerank_ms"] as? Double, 1.0)
    XCTAssertEqual(row["engine_stage_post_collect_executed"] as? Bool, true)
    XCTAssertEqual(row["engine_stage_post_second_rerank_executed"] as? Bool, false)
    // false 的 beam_hit_* 不落盘（保持行紧凑），与旧行为一致。
    XCTAssertNil(row["engine_stage_beam_hit_hurry"], "false 标志不落盘")
    XCTAssertEqual(row["engine_stage_beam_hit_hard"] as? Bool, true)

    // 负值/小数计数字段被拒绝（不读成 0 以外的错误值）。
    let bad = try XCTUnwrap(
      JSONSerialization.jsonObject(with: Data(
        "{\"beam_trie_filtered\":-1,\"beam_expand_attempts\":1.5,\"beam_prefixes_kept\":null}".utf8
      )) as? [String: Any])
    let badProfile = try XCTUnwrap(MetasequoiaInputSessionBridge.GlideStageProfile(json: bad))
    XCTAssertNil(badProfile.beamTrieFiltered, "负计数应拒绝")
    XCTAssertNil(badProfile.beamExpandAttempts, "小数计数应拒绝")
    XCTAssertNil(badProfile.beamPrefixesKept, "null 应拒绝")
  }

  /// 任务 H2：整数解析不得经 `Double(Int.max)` 舍入后强转（会越界陷阱）。
  /// 0、1、布尔、小数、2^53+1、Int.max、2^63 与越界值。
  func testIntegerParsingHandlesPrecisionAndBoundsExactly() throws {
    let json = """
    {"profile_schema":3,
     "beam_expand_attempts":0,"beam_trie_filtered":1,
     "beam_prefixes_kept":9007199254740993,"beam_prefixes_dropped_prior":9223372036854775807,
     "beam_prefixes_dropped_geometry":9223372036854775808,
     "beam_positions_lower_filtered":18446744073709551616,
     "beam_reach_filtered":1.5,"beam_positions_prior_filtered":1.0,
     "beam_hit_hurry":true,"beam_hit_hard":false}
    """
    let dict = try XCTUnwrap(
      JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
    let profile = try XCTUnwrap(MetasequoiaInputSessionBridge.GlideStageProfile(json: dict))

    XCTAssertEqual(profile.beamExpandAttempts, 0, "0 应原样保留")
    XCTAssertEqual(profile.beamTrieFiltered, 1, "1 应原样保留")
    XCTAssertEqual(profile.beamPrefixesKept, 9_007_199_254_740_993, "2^53+1 必须精确")
    XCTAssertEqual(profile.beamPrefixesDroppedPrior, Int.max, "Int.max 必须精确")
    // 2^63 与 2^64 超过 Int.max：拒绝为 nil，不得越界陷阱。
    XCTAssertNil(profile.beamPrefixesDroppedGeometry, "2^63 越界应拒绝")
    XCTAssertNil(profile.beamPositionsLowerFiltered, "2^64 越界应拒绝")
    XCTAssertNil(profile.beamReachFiltered, "小数应拒绝")
    XCTAssertEqual(profile.beamPositionsPriorFiltered, 1, "1.0 可精确转为整数 1")
    // 布尔字段仍按布尔解析，不当作数值。
    XCTAssertTrue(profile.beamHitHurry)
    XCTAssertFalse(profile.beamHitHard)
  }
}
