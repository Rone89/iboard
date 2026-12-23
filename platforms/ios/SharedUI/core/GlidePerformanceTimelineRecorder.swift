import CoreFoundation
import Darwin
import Foundation

/// 26 键与九键滑行共用的匿名全链路耗时记录器（默认关闭，仅保存在本机 App Group）。
///
/// 使用 `CACurrentMediaTime()` 同一单调时钟串联抬手、入队、引擎起止、主线程收到、渲染返回与首帧提交代理；
/// 只记录匿名 `stroke_id`、键区规模、投递路径、是否处理与各段毫秒数，绝不写入任何用户输入、读音或候选文字。
/// 隐私模式、密码/凭据框或编辑器归属不明时强制跳过。
final class GlidePerformanceTimelineRecorder: @unchecked Sendable {
  struct Entry: Equatable {
    let strokeId: UInt64
    let grid: Int
    let deliveryPath: String
    let handled: Bool
    let liftToEnqueueMs: Double
    let queueWaitMs: Double
    let engineMs: Double
    let mainHopMs: Double
    let renderMs: Double
    let firstFrameProxyMs: Double?
    let totalToRenderMs: Double
    let physFootprintMb: Double?
    let availableMemoryMb: Double?
    let renderPhases: RenderPhaseRecord?
    let sampleCountBucket: String?
    let strokeIndex: Int?
    let strokesSinceGridChange: Int?
    let enginePhaseFFIMs: Double?
    let enginePhaseDecodeMs: Double?
    let enginePhaseSnapshotMs: Double?
    let enginePageFaults: Int?
    /// 实际走的解码引擎路径（`builtin` / `glidebeam_sync` / `glidebeam_async`），与 Swift 侧投递路径分开。
    let enginePath: String?
    /// 实际请求是否携带切角折减实验开关（`turn_arc_trial: true`）。
    let turnArcTrial: Bool
    /// 实际请求是否携带空候选恢复实验开关（`tail_recovery: true`）；只表示本笔请求过，不代表已恢复。
    let tailRecoveryRequested: Bool
    /// 未处理或被丢弃的原因（`engine_unhandled` / `superseded_by_newer_gesture` / `stale_epoch` /
    /// `scheme_changed` / `mode_changed` / `credential_field` / `document_changed` / `not_armed` /
    /// `request_build_failed`）；正常交付为 nil。
    let rejectReason: String?
    /// 键盘扩展构建号（匿名环境字段，跨轮次区分录制来源）。
    let build: String?
    /// 输入方案（`ChineseInputScheme.rawValue`）。
    let scheme: String?
    /// 起滑曲线名。
    let curve: String?
    /// 按下处理（进入手势 `touchesBegan` 收尾）到首次起滑反馈（预览/触感启动）的毫秒；未起滑为 nil。
    let downToFeedbackMs: Double?
    /// 首次起滑反馈到抬手处理（手势 `onEnded` 回调内打点）的毫秒；未起滑为 nil。
    let feedbackToLiftMs: Double?
    /// 【旧字段，保留回溯】抬手处理到请求构建完成（含“抬手→进入请求构建入口”与降采样+序列化两段）。
    /// 与 `total_to_render_ms`（从请求构建入口起算）存在重叠，两者不可相加；无重叠拆分见下面三个新字段。
    let liftToRequestMs: Double?
    /// 抬手处理到进入请求构建入口（`fallbackGlideToSession` 开头打点，含降采样）的毫秒；与后续段无重叠。
    let liftToSessionMs: Double?
    /// 请求构建入口到请求 JSON 构建完成的毫秒（`GlideTyping.request` 序列化所在段）；与前后段无重叠。
    let requestBuildMs: Double?
    /// 请求构建完成到入队（`enqueueGlide` 打点）的毫秒；与前后段无重叠。
    let buildToEnqueueMs: Double?
    /// 引擎内逐笔阶段耗时（matcher/beam/词典/组词/重排/后处理）；仅异步路径且诊断开关开启时有值。
    let engineStages: MetasequoiaInputSessionBridge.GlideStageProfile?
    /// 起手（预览前）进程 `phys_footprint`（MiB）；仅时间线开启且同一非敏感文档时采集，缺失不写。
    let startFootprintMb: Double?
    /// 抬手进入会话入口时进程 `phys_footprint`（MiB）；缺失不写。
    let liftFootprintMb: Double?
    /// 首帧提交时代理堆 `size_in_use`（MiB）；仅首帧采集，缺失不写。
    let heapInUseMb: Double?
    /// 首帧提交时代理堆 `size_allocated`（MiB）；仅首帧采集，缺失不写。
    let heapAllocatedMb: Double?

    init(
      strokeId: UInt64,
      grid: Int,
      deliveryPath: String,
      handled: Bool,
      liftToEnqueueMs: Double,
      queueWaitMs: Double,
      engineMs: Double,
      mainHopMs: Double,
      renderMs: Double,
      firstFrameProxyMs: Double?,
      totalToRenderMs: Double,
      physFootprintMb: Double? = nil,
      availableMemoryMb: Double? = nil,
      renderPhases: RenderPhaseRecord? = nil,
      sampleCountBucket: String? = nil,
      strokeIndex: Int? = nil,
      strokesSinceGridChange: Int? = nil,
      enginePhaseFFIMs: Double? = nil,
      enginePhaseDecodeMs: Double? = nil,
      enginePhaseSnapshotMs: Double? = nil,
      enginePageFaults: Int? = nil,
      enginePath: String? = nil,
      rejectReason: String? = nil,
      build: String? = nil,
      scheme: String? = nil,
      curve: String? = nil,
      downToFeedbackMs: Double? = nil,
      feedbackToLiftMs: Double? = nil,
      liftToRequestMs: Double? = nil,
      liftToSessionMs: Double? = nil,
      requestBuildMs: Double? = nil,
      buildToEnqueueMs: Double? = nil,
      engineStages: MetasequoiaInputSessionBridge.GlideStageProfile? = nil,
      turnArcTrial: Bool = false,
      tailRecoveryRequested: Bool = false,
      startFootprintMb: Double? = nil,
      liftFootprintMb: Double? = nil,
      heapInUseMb: Double? = nil,
      heapAllocatedMb: Double? = nil
    ) {
      self.strokeId = strokeId
      self.grid = grid
      self.deliveryPath = deliveryPath
      self.handled = handled
      self.liftToEnqueueMs = liftToEnqueueMs
      self.queueWaitMs = queueWaitMs
      self.engineMs = engineMs
      self.mainHopMs = mainHopMs
      self.renderMs = renderMs
      self.firstFrameProxyMs = firstFrameProxyMs
      self.totalToRenderMs = totalToRenderMs
      self.physFootprintMb = physFootprintMb
      self.availableMemoryMb = availableMemoryMb
      self.renderPhases = renderPhases
      self.sampleCountBucket = sampleCountBucket
      self.strokeIndex = strokeIndex
      self.strokesSinceGridChange = strokesSinceGridChange
      self.enginePhaseFFIMs = enginePhaseFFIMs
      self.enginePhaseDecodeMs = enginePhaseDecodeMs
      self.enginePhaseSnapshotMs = enginePhaseSnapshotMs
      self.enginePageFaults = enginePageFaults
      self.enginePath = enginePath
      self.turnArcTrial = turnArcTrial
      self.tailRecoveryRequested = tailRecoveryRequested
      self.rejectReason = rejectReason
      self.build = build
      self.scheme = scheme
      self.curve = curve
      self.downToFeedbackMs = downToFeedbackMs
      self.feedbackToLiftMs = feedbackToLiftMs
      self.liftToRequestMs = liftToRequestMs
      self.liftToSessionMs = liftToSessionMs
      self.requestBuildMs = requestBuildMs
      self.buildToEnqueueMs = buildToEnqueueMs
      self.engineStages = engineStages
      self.startFootprintMb = startFootprintMb
      self.liftFootprintMb = liftFootprintMb
      self.heapInUseMb = heapInUseMb
      self.heapAllocatedMb = heapAllocatedMb
    }
  }

  /// 单笔起手内存基线：绑定起手文档、输入代次与笔号，只用于校验，不写入日志。
  struct StrokeMemoryStart: Equatable {
    let strokeId: UInt64
    let document: UUID
    let epoch: UInt64
    let footprintMb: Double

    func matches(
      isTimelineEnabled: Bool,
      isSensitiveContext: Bool,
      document: UUID?,
      epoch: UInt64,
      strokeId: UInt64?
    ) -> Bool {
      guard isTimelineEnabled, !isSensitiveContext,
            let document, let strokeId else { return false }
      return self.document == document && self.epoch == epoch && self.strokeId == strokeId
    }
  }

  /// 每笔起手内存基线的生命周期：起手覆盖、取消清空、按笔号取出后清空，避免串笔或旧异步回调复用。
  struct StrokeMemoryTracker: Equatable {
    private(set) var start: StrokeMemoryStart? = nil

    init() {}

    mutating func markStart(
      isTimelineEnabled: Bool,
      isSensitiveContext: Bool,
      document: UUID?,
      epoch: UInt64,
      strokeId: UInt64?
    ) {
      start = GlidePerformanceTimelineRecorder.captureStartMemory(
        isTimelineEnabled: isTimelineEnabled,
        isSensitiveContext: isSensitiveContext,
        document: document,
        epoch: epoch,
        strokeId: strokeId
      )
    }

    mutating func cancel() {
      start = nil
    }

    mutating func takeStart(matchingStrokeId strokeId: UInt64?) -> StrokeMemoryStart? {
      guard let start, let strokeId, start.strokeId == strokeId else { return nil }
      self.start = nil
      return start
    }
  }

  /// 异步 GlideBeam 在抬手时捕获本笔起手值与笔号，回调落到会话入口时原样交回，不再读当前笔状态。
  struct StrokeMemoryHandoff: Equatable {
    let strokeId: UInt64?
    let start: StrokeMemoryStart?
  }

  /// 首帧堆统计（MiB）：`inUseMb` 为 `size_in_use`，`allocatedMb` 为 `size_allocated`。
  struct HeapMemoryMb: Equatable {
    let inUseMb: Double
    let allocatedMb: Double
  }

  /// 起手（预览前）采样：仅时间线开启且文档非敏感有效时读取进程 footprint；关闭或敏感时不采样。
  static func captureStartMemory(
    isTimelineEnabled: Bool,
    isSensitiveContext: Bool,
    document: UUID?,
    epoch: UInt64,
    strokeId: UInt64?
  ) -> StrokeMemoryStart? {
    guard isTimelineEnabled, !isSensitiveContext, let document, let strokeId else { return nil }
    let footprint = DiagnosticLog.MemorySample.current().footprint
    guard footprint > 0 else { return nil }
    return StrokeMemoryStart(
      strokeId: strokeId,
      document: document,
      epoch: epoch,
      footprintMb: Double(footprint) / 1_048_576.0
    )
  }

  /// 校验起手基线仍属于本笔同一非敏感文档后返回起手 footprint；不匹配或缺失返回 nil。
  static func startFootprintMb(
    start: StrokeMemoryStart?,
    isTimelineEnabled: Bool,
    isSensitiveContext: Bool,
    document: UUID?,
    epoch: UInt64,
    strokeId: UInt64?
  ) -> Double? {
    guard let start, start.matches(
      isTimelineEnabled: isTimelineEnabled,
      isSensitiveContext: isSensitiveContext,
      document: document,
      epoch: epoch,
      strokeId: strokeId
    ) else { return nil }
    return start.footprintMb
  }

  /// 抬手会话入口采样：仅本笔同一非敏感文档有效时读取进程 footprint；关闭、敏感或串笔时不采样。
  static func liftFootprintMb(
    start: StrokeMemoryStart?,
    isTimelineEnabled: Bool,
    isSensitiveContext: Bool,
    document: UUID?,
    epoch: UInt64,
    strokeId: UInt64?
  ) -> Double? {
    guard let start, start.matches(
      isTimelineEnabled: isTimelineEnabled,
      isSensitiveContext: isSensitiveContext,
      document: document,
      epoch: epoch,
      strokeId: strokeId
    ) else { return nil }
    let footprint = DiagnosticLog.MemorySample.current().footprint
    guard footprint > 0 else { return nil }
    return Double(footprint) / 1_048_576.0
  }

  /// 首帧堆统计：仅时间线开启且仍为同一非敏感文档时调用 `malloc_zone_statistics`；关闭或敏感不采样。
  static func heapMemoryMb(
    isTimelineEnabled: Bool,
    isSensitiveContext: Bool,
    document: UUID?,
    expectedDocument: UUID?
  ) -> HeapMemoryMb? {
    guard isTimelineEnabled, !isSensitiveContext,
          let document, let expectedDocument, document == expectedDocument else { return nil }
    var statistics = malloc_statistics_t()
    malloc_zone_statistics(nil, &statistics)
    let inUseMb = Double(statistics.size_in_use) / 1_048_576.0
    let allocatedMb = Double(statistics.size_allocated) / 1_048_576.0
    guard inUseMb > 0 || allocatedMb > 0 else { return nil }
    return HeapMemoryMb(inUseMb: inUseMb, allocatedMb: allocatedMb)
  }

  /// 进程内笔序与距上次 9/26 网格切换的笔数；切换后的第一笔与进程内第一笔都记 0。
  struct StrokeSequence: Equatable {
    private(set) var strokeIndex = 0
    private(set) var strokesSinceGridChange = 0
    private(set) var lastGrid: Int?

    /// 记入一笔并返回这一笔的两个序号：切换网格后从 0 重新计数。
    mutating func advance(grid: Int) -> (strokeIndex: Int, strokesSinceGridChange: Int) {
      let index = strokeIndex
      if lastGrid != grid {
        strokesSinceGridChange = 0
        lastGrid = grid
      } else {
        strokesSinceGridChange += 1
      }
      strokeIndex += 1
      return (index, strokesSinceGridChange)
    }
  }

  /// 按降采样后真正送进引擎的采样点数分档，只落档位不落点数。
  static func sampleCountBucket(_ count: Int) -> String {
    switch count {
    case 1...8: return "1-8"
    case 9...16: return "9-16"
    case 17...24: return "17-24"
    case 25...32: return "25-32"
    case 33...48: return "33-48"
    case 49...64: return "49-64"
    default: return count > 64 ? "65+" : "0"
    }
  }

  static let shared = GlidePerformanceTimelineRecorder()
  static let appGroupKey = "keyboard.debug.glidePerformanceTimeline"
  static let fileName = "glide-performance-timeline.jsonl"
  static let maxBytes = 2 * 1024 * 1024

  private let lock = NSLock()
  private var file: URL?
  private var strokeSequence = StrokeSequence()

  static var isPreferenceEnabled: Bool {
    get { InputSchemePreference.appGroupDefaults.bool(forKey: appGroupKey) }
    set { InputSchemePreference.appGroupDefaults.set(newValue, forKey: appGroupKey) }
  }

  static func url(in directory: String) -> URL? {
    guard directory.hasPrefix("/") else { return nil }
    return URL(fileURLWithPath: directory, isDirectory: true).appendingPathComponent(fileName)
  }

  /// 共享状态目录中的时间线文件地址（供设置页与分析工具读取）。
  static func sharedFileURL() -> URL? {
    url(in: MetasequoiaInputSessionBridge.sharedStateDirectory)
  }

  /// 按约定清理临时性能计时文件及其 `.1` 轮转备份（若路径包含符号链接祖先则拒绝触碰）。
  static func removeFiles(in directory: String) {
    guard let main = url(in: directory), !SafePath.hasRefusedSymbolicLink(main) else { return }
    let manager = FileManager.default
    for target in [main, main.appendingPathExtension("1")] {
      var st = stat()
      if lstat(target.path, &st) == 0 && (st.st_mode & S_IFMT) == S_IFREG {
        try? manager.removeItem(at: target)
      }
    }
  }

  func configure(directory: String?, enabled: Bool) {
    lock.lock()
    defer { lock.unlock() }
    file = enabled ? directory.flatMap(Self.url(in:)) : nil
  }

  var isEnabled: Bool {
    lock.lock()
    defer { lock.unlock() }
    return file != nil
  }

  func allocateStrokeId() -> UInt64 {
    // 与触摸记录共用同一会话内匿名笔号，保证两份日志能按笔配对（此前两表各自计数、只能靠时间就近匹配）。
    GlideDiagnosticStrokeIds.shared.allocate()
  }

  /// 推进进程内笔序与距切换网格的笔数；只在采样开启且非敏感上下文时调用。
  func advanceStrokeSequence(grid: Int) -> (strokeIndex: Int, strokesSinceGridChange: Int) {
    lock.lock()
    defer { lock.unlock() }
    return strokeSequence.advance(grid: grid)
  }

  /// 清空进程内笔序，仅供单测隔离使用。
  func resetStrokeSequence() {
    lock.lock()
    defer { lock.unlock() }
    strokeSequence = StrokeSequence()
  }

  func record(_ entry: Entry, isSensitiveContext: Bool) {
    guard isEnabled, !isSensitiveContext else { return }
    var object: [String: Any] = [
      "ts": Self.timestampString(),
      "kind": "glide_timeline",
      "stroke_id": entry.strokeId,
      "session_id": GlideDiagnosticSessionId.value,
      "grid": entry.grid,
      "delivery_path": entry.deliveryPath,
      "handled": entry.handled,
      "lift_to_enqueue_ms": Self.rounded2(max(0, entry.liftToEnqueueMs)),
      "queue_wait_ms": Self.rounded2(max(0, entry.queueWaitMs)),
      "engine_ms": Self.rounded2(max(0, entry.engineMs)),
      "main_hop_ms": Self.rounded2(max(0, entry.mainHopMs)),
      "render_ms": Self.rounded2(max(0, entry.renderMs)),
      "total_to_render_ms": Self.rounded2(max(0, entry.totalToRenderMs)),
    ]
    if let proxy = entry.firstFrameProxyMs {
      object["first_frame_proxy_ms"] = Self.rounded2(max(0, proxy))
    }
    if let footprintMb = entry.physFootprintMb {
      object["phys_footprint_mb"] = Self.rounded2(max(0, footprintMb))
    }
    if let availableMb = entry.availableMemoryMb {
      object["available_memory_mb"] = Self.rounded2(max(0, availableMb))
    }
    if let phases = entry.renderPhases {
      object["render_phase_state_update_ms"] = Self.rounded2(max(0, phases.stateUpdateMs))
      object["render_phase_candidate_merge_ms"] = Self.rounded2(max(0, phases.candidateMergeMs))
      object["render_phase_candidate_strip_ms"] = Self.rounded2(max(0, phases.candidateStripMs))
      object["render_phase_panel_annotations_ms"] = Self.rounded2(max(0, phases.panelAnnotationsMs))
      object["render_phase_spelling_strip_ms"] = Self.rounded2(max(0, phases.spellingStripMs))
      object["render_phase_glosses_ms"] = Self.rounded2(max(0, phases.glossesMs))
      object["render_phase_online_candidates_ms"] = Self.rounded2(max(0, phases.onlineCandidatesMs))
      object["render_phase_tail_ms"] = Self.rounded2(max(0, phases.tailMs))
      object["render_phase_other_ms"] = Self.rounded2(max(0, phases.otherMs))
      object["render_phase_strip_chrome_ms"] = Self.rounded2(max(0, phases.stripChromeMs))
      object["render_phase_strip_chips_ms"] = Self.rounded2(max(0, phases.stripChipsMs))
      object["render_phase_strip_layout_ms"] = Self.rounded2(max(0, phases.stripLayoutMs))
      object["render_phase_strip_pill_ms"] = Self.rounded2(max(0, phases.stripPillMs))
      object["render_phase_strip_transition_ms"] = Self.rounded2(max(0, phases.stripTransitionMs))
      object["render_phase_strip_chrome_snapshot_ms"] = Self.rounded2(max(0, phases.chromeSnapshotMs))
      object["render_phase_strip_chrome_topbar_ms"] = Self.rounded2(max(0, phases.chromeTopbarMs))
      object["render_phase_strip_chrome_layout_ms"] = Self.rounded2(max(0, phases.chromeLayoutMs))
      object["render_phase_strip_chrome_decor_ms"] = Self.rounded2(max(0, phases.chromeDecorMs))
    }
    if let bucket = entry.sampleCountBucket {
      object["sample_count_bucket"] = bucket
    }
    if let index = entry.strokeIndex {
      object["stroke_index"] = index
    }
    if let since = entry.strokesSinceGridChange {
      object["strokes_since_grid_change"] = since
    }
    if let ffiMs = entry.enginePhaseFFIMs {
      object["engine_phase_ffi_ms"] = Self.rounded2(max(0, ffiMs))
    }
    if let decodeMs = entry.enginePhaseDecodeMs {
      object["engine_phase_decode_ms"] = Self.rounded2(max(0, decodeMs))
    }
    if let snapshotMs = entry.enginePhaseSnapshotMs {
      object["engine_phase_snapshot_ms"] = Self.rounded2(max(0, snapshotMs))
    }
    if let pageFaults = entry.enginePageFaults {
      object["engine_page_faults"] = pageFaults
    }
    if let enginePath = entry.enginePath {
      object["engine_path"] = enginePath
    }
    object["turn_arc_trial"] = entry.turnArcTrial
    object["tail_recovery_requested"] = entry.tailRecoveryRequested
    if let reason = entry.rejectReason {
      object["reject_reason"] = reason
    }
    if let build = entry.build {
      object["build"] = build
    }
    if let scheme = entry.scheme {
      object["scheme"] = scheme
    }
    if let curve = entry.curve {
      object["curve"] = curve
    }
    if let downToFeedback = entry.downToFeedbackMs {
      object["down_to_feedback_ms"] = Self.rounded2(max(0, downToFeedback))
    }
    if let feedbackToLift = entry.feedbackToLiftMs {
      object["feedback_to_lift_ms"] = Self.rounded2(max(0, feedbackToLift))
    }
    if let liftToRequest = entry.liftToRequestMs {
      object["lift_to_request_ms"] = Self.rounded2(max(0, liftToRequest))
    }
    if let liftToSession = entry.liftToSessionMs {
      object["lift_to_session_ms"] = Self.rounded2(max(0, liftToSession))
    }
    if let requestBuild = entry.requestBuildMs {
      object["request_build_ms"] = Self.rounded2(max(0, requestBuild))
    }
    if let buildToEnqueue = entry.buildToEnqueueMs {
      object["build_to_enqueue_ms"] = Self.rounded2(max(0, buildToEnqueue))
    }
    if let startFootprintMb = entry.startFootprintMb {
      object["start_footprint_mb"] = Self.rounded2(max(0, startFootprintMb))
    }
    if let liftFootprintMb = entry.liftFootprintMb {
      object["lift_footprint_mb"] = Self.rounded2(max(0, liftFootprintMb))
    }
    if let heapInUseMb = entry.heapInUseMb {
      object["heap_in_use_mb"] = Self.rounded2(max(0, heapInUseMb))
    }
    if let heapAllocatedMb = entry.heapAllocatedMb {
      object["heap_allocated_mb"] = Self.rounded2(max(0, heapAllocatedMb))
    }
    if let stages = entry.engineStages {
      object["engine_stage_profile_schema"] = stages.profileSchema
      object["engine_stage_matcher_ms"] = Self.rounded2(max(0, stages.matcherMs))
      object["engine_stage_beam_ms"] = Self.rounded2(max(0, stages.beamMs))
      if stages.beamHitHurry { object["engine_stage_beam_hit_hurry"] = true }
      if stages.beamHitHard { object["engine_stage_beam_hit_hard"] = true }
      // 任务 E2：Beam 搜索规模。
      object["engine_stage_beam_expansions"] = stages.beamExpansions
      object["engine_stage_beam_states_peak"] = stages.beamStatesPeak
      object["engine_stage_beam_pruned"] = stages.beamPruned
      // 任务 F2：Beam 精确计数——缺键（旧引擎）不写，避免把“未采集”写成 0。
      // 每条键必须是完整字面量（包检查工具按 `engine_stage_*` 全名字面量核对，动态拼接会漏检）。
      if let v = stages.beamExpandAttempts { object["engine_stage_beam_expand_attempts"] = v }
      if let v = stages.beamReachFiltered { object["engine_stage_beam_reach_filtered"] = v }
      if let v = stages.beamTrieFiltered { object["engine_stage_beam_trie_filtered"] = v }
      if let v = stages.beamCandidatePrefixes { object["engine_stage_beam_candidate_prefixes"] = v }
      if let v = stages.beamPositionsLowerFiltered { object["engine_stage_beam_positions_lower_filtered"] = v }
      if let v = stages.beamPositionsPriorFiltered { object["engine_stage_beam_positions_prior_filtered"] = v }
      if let v = stages.beamPrefixesDroppedGeometry { object["engine_stage_beam_prefixes_dropped_geometry"] = v }
      if let v = stages.beamPrefixesDroppedPrior { object["engine_stage_beam_prefixes_dropped_prior"] = v }
      if let v = stages.beamPrefixesDroppedPrune { object["engine_stage_beam_prefixes_dropped_prune"] = v }
      if let v = stages.beamPrefixesDroppedCeiling { object["engine_stage_beam_prefixes_dropped_ceiling"] = v }
      if let v = stages.beamPrefixesKept { object["engine_stage_beam_prefixes_kept"] = v }
      object["engine_stage_lex_regular_ms"] = Self.rounded2(max(0, stages.lexRegularMs))
      object["engine_stage_lex_buckets"] = stages.lexBuckets
      object["engine_stage_lex_regular_evals"] = stages.lexRegularEvals
      if stages.lexRegularTimedOut { object["engine_stage_lex_regular_timed_out"] = true }
      object["engine_stage_lex_long_ms"] = Self.rounded2(max(0, stages.lexLongMs))
      object["engine_stage_lex_long_evals"] = stages.lexLongEvals
      object["engine_stage_lex_long_overlap_evals"] = stages.lexLongOverlapEvals
      if stages.lexLongTimedOut { object["engine_stage_lex_long_timed_out"] = true }
      object["engine_stage_compositional_ms"] = Self.rounded2(max(0, stages.compositionalMs))
      if let v = stages.compositionalHits { object["engine_stage_compositional_hits"] = v }
      object["engine_stage_sqlite_or_fallback_ms"] = Self.rounded2(max(0, stages.sqliteOrFallbackMs))
      object["engine_stage_dict_rank_ms"] = Self.rounded2(max(0, stages.dictRankMs))
      object["engine_stage_rerank_ms"] = Self.rounded2(max(0, stages.rerankMs))
      object["engine_stage_post_decode_ms"] = Self.rounded2(max(0, stages.postDecodeMs))
      // 任务 E1 / F1：候选处理互不重叠拆分——缺键不写；执行标记只在有值时写。
      if let path = stages.postPath { object["engine_stage_post_path"] = path }
      if let v = stages.postCollectExecuted { object["engine_stage_post_collect_executed"] = v }
      if let v = stages.postFirstRerankExecuted { object["engine_stage_post_first_rerank_executed"] = v }
      if let v = stages.postSecondRerankExecuted { object["engine_stage_post_second_rerank_executed"] = v }
      if let v = stages.postMergeExecuted { object["engine_stage_post_merge_executed"] = v }
      if let v = stages.postCollectBatchesMs { object["engine_stage_post_collect_batches_ms"] = Self.rounded2(max(0, v)) }
      if let v = stages.postFirstRerankMs { object["engine_stage_post_first_rerank_ms"] = Self.rounded2(max(0, v)) }
      if let v = stages.postSecondRerankMs { object["engine_stage_post_second_rerank_ms"] = Self.rounded2(max(0, v)) }
      if let v = stages.postMergeMs { object["engine_stage_post_merge_ms"] = Self.rounded2(max(0, v)) }
      if let v = stages.postCollectReadings { object["engine_stage_post_collect_readings"] = v }
      if let v = stages.postCollectRows { object["engine_stage_post_collect_rows"] = v }
      if let v = stages.postFirstRerankCandidates { object["engine_stage_post_first_rerank_candidates"] = v }
      if let v = stages.postSecondRerankCandidates { object["engine_stage_post_second_rerank_candidates"] = v }
      if let v = stages.postMergeCandidates { object["engine_stage_post_merge_candidates"] = v }
      if stages.postSecondRerank { object["engine_stage_post_second_rerank"] = true }
      if let v = stages.postMultiLatticeMs { object["engine_stage_post_multi_lattice_ms"] = Self.rounded2(max(0, v)) }
      if let v = stages.postMultiLatticeCandidates { object["engine_stage_post_multi_lattice_candidates"] = v }
      if let v = stages.postMultiLatticeExecuted { object["engine_stage_post_multi_lattice_executed"] = v }
      if let v = stages.postBacktrackMs { object["engine_stage_post_backtrack_ms"] = Self.rounded2(max(0, v)) }
      if let v = stages.postBacktrackExecuted { object["engine_stage_post_backtrack_executed"] = v }
    }
    appendJSONLine(object)
  }

  private static func rounded2(_ value: Double) -> Double {
    guard value.isFinite else { return 0 }
    return (value * 100).rounded() / 100
  }

  private func appendJSONLine(_ object: [String: Any]) {
    guard JSONSerialization.isValidJSONObject(object),
          var line = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) else {
      return
    }
    line.append(UInt8(ascii: "\n"))
    lock.lock()
    defer { lock.unlock() }
    guard let file, !SafePath.hasRefusedSymbolicLink(file) else { return }
    let manager = FileManager.default
    var existing = stat()
    if lstat(file.path, &existing) == 0
        && ((existing.st_mode & S_IFMT) != S_IFREG || existing.st_nlink != 1) {
      return
    }
    if let size = (try? manager.attributesOfItem(atPath: file.path))?[.size] as? NSNumber,
       size.intValue > Self.maxBytes {
      let rotated = file.appendingPathExtension("1")
      try? manager.removeItem(at: rotated)
      try? manager.moveItem(at: file, to: rotated)
    }
    if !manager.fileExists(atPath: file.path) {
      manager.createFile(atPath: file.path, contents: nil, attributes: [.posixPermissions: 0o600])
    }
    guard let handle = try? FileHandle(forWritingTo: file) else { return }
    defer { try? handle.close() }
    var opened = stat()
    guard fstat(handle.fileDescriptor, &opened) == 0,
          (opened.st_mode & S_IFMT) == S_IFREG,
          opened.st_nlink == 1 else { return }
    _ = try? handle.seekToEnd()
    try? handle.write(contentsOf: line)
  }

  private static let timestampFormatter: ISO8601DateFormatter = {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return formatter
  }()

  private static func timestampString() -> String {
    timestampFormatter.string(from: Date())
  }
}
