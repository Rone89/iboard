import ObjectiveC
import UIKit
import XCTest

/// 滑行实时候选预览（节流门控、只读原子会话预览、预览条渲染）与滑后退格一键撤整词测试。
@MainActor
final class GlideLivePreviewAndUndoTests: XCTestCase {
  private var storedGlide: Any?
  private var storedBilingual: Any?
  private var storedScheme = InputSchemePreference.scheme

  override func setUp() {
    super.setUp()
    enableAllInputSchemes()
    storedScheme = InputSchemePreference.scheme
    storedGlide = KeyboardLayoutPreference.defaults.object(forKey: KeyboardLayoutPreference.glideTypingKey)
    storedBilingual = KeyboardLayoutPreference.defaults.object(forKey: KeyboardLayoutPreference.bilingualGlideKey)
    KeyboardLayoutPreference.bilingualGlide = false
    InputSchemePreference.scheme = .quanpin
  }

  override func tearDown() {
    InputSchemePreference.scheme = storedScheme
    if let storedGlide { KeyboardLayoutPreference.defaults.set(storedGlide, forKey: KeyboardLayoutPreference.glideTypingKey) }
    else { KeyboardLayoutPreference.defaults.removeObject(forKey: KeyboardLayoutPreference.glideTypingKey) }
    if let storedBilingual { KeyboardLayoutPreference.defaults.set(storedBilingual, forKey: KeyboardLayoutPreference.bilingualGlideKey) }
    else { KeyboardLayoutPreference.defaults.removeObject(forKey: KeyboardLayoutPreference.bilingualGlideKey) }
    super.tearDown()
  }

  func testLivePreviewPolicyThrottlesAndSupportsDwellRefresh() {
    // 采样不足或路径太短不解码。
    XCTAssertFalse(GlideLivePreviewPolicy.shouldDecode(
      sampleCount: 3, pathLength: 40, deltaFromLast: 40, now: 1.0, lastDecodeTime: -.infinity, inFlight: false))
    XCTAssertFalse(GlideLivePreviewPolicy.shouldDecode(
      sampleCount: 5, pathLength: 12, deltaFromLast: 12, now: 1.0, lastDecodeTime: -.infinity, inFlight: false))
    // 已有在途异步解码时不叠加请求。
    XCTAssertFalse(GlideLivePreviewPolicy.shouldDecode(
      sampleCount: 6, pathLength: 60, deltaFromLast: 30, now: 1.0, lastDecodeTime: -.infinity, inFlight: true))
    // 首次满足门槛立刻放行。
    XCTAssertTrue(GlideLivePreviewPolicy.shouldDecode(
      sampleCount: 4, pathLength: 24, deltaFromLast: 24, now: 1.0, lastDecodeTime: -.infinity, inFlight: false))
    // 间隔不足 55ms 拒绝。
    XCTAssertFalse(GlideLivePreviewPolicy.shouldDecode(
      sampleCount: 8, pathLength: 60, deltaFromLast: 25, now: 1.04, lastDecodeTime: 1.0, inFlight: false))
    // 超过 55ms 且位移达标（>= 10pt）放行。
    XCTAssertTrue(GlideLivePreviewPolicy.shouldDecode(
      sampleCount: 8, pathLength: 60, deltaFromLast: 12, now: 1.07, lastDecodeTime: 1.0, inFlight: false))
    // 位移不足但尾键停顿超过 140ms 仍允许补刷新一次。
    XCTAssertFalse(GlideLivePreviewPolicy.shouldDecode(
      sampleCount: 8, pathLength: 60, deltaFromLast: 4, now: 1.08, lastDecodeTime: 1.0, inFlight: false))
    XCTAssertTrue(GlideLivePreviewPolicy.shouldDecode(
      sampleCount: 8, pathLength: 60, deltaFromLast: 4, now: 1.16, lastDecodeTime: 1.0, inFlight: false))
  }

  func testLivePreviewPolicyAdaptsIntervalForNineKeyAndBusyDecodes() {
    // 26 键常态 55ms，忙时（>= 35ms）温和退让到 85ms。
    XCTAssertEqual(
      GlideLivePreviewPolicy.effectiveMinimumInterval(isNineKey: false, lastDecodeDuration: 0.010),
      0.055, accuracy: 0.0001)
    XCTAssertEqual(
      GlideLivePreviewPolicy.effectiveMinimumInterval(isNineKey: false, lastDecodeDuration: 0.040),
      0.085, accuracy: 0.0001)
    // 九键在 MSGL v3 提速后常态 55ms，忙时（>= 25ms）温和退让到 85ms。
    XCTAssertEqual(
      GlideLivePreviewPolicy.effectiveMinimumInterval(isNineKey: true, lastDecodeDuration: 0.010),
      0.055, accuracy: 0.0001)
    XCTAssertEqual(
      GlideLivePreviewPolicy.effectiveMinimumInterval(isNineKey: true, lastDecodeDuration: 0.030),
      0.085, accuracy: 0.0001)
  }

  func testNineKeyGlideUndoRecordHandlesCrossStrokeBacktracking() {
    // 1) 常规续滑追加：正常记录追加位数。
    let normal = NineKeyGlideUndoRecord.make(digitsBefore: "96", editingTextAfter: "96'94264")
    XCTAssertEqual(normal?.expectedEditingText, "96'94264")
    XCTAssertEqual(normal?.addedDigits, 6)
    XCTAssertEqual(normal?.hadPrefix, true)

    // 2) 多笔词网格跨笔回溯改写前序数字（`24` -> `244`）：不再因不满足 `hasPrefix` 而丢失退格记录。
    let backtracked = NineKeyGlideUndoRecord.make(
      digitsBefore: "96'94264'24",
      editingTextAfter: "96'94264'244'226634"
    )
    XCTAssertEqual(backtracked?.expectedEditingText, "96'94264'244'226634")
    XCTAssertEqual(backtracked?.addedDigits, 6)
    XCTAssertEqual(backtracked?.hadPrefix, true)

    // 3) 两笔跨笔合为单个无分隔整词（`按 26` + `莓` -> `草莓 226634`）：保留完整整词长度供一键撤回。
    let merged = NineKeyGlideUndoRecord.make(digitsBefore: "26", editingTextAfter: "226634")
    XCTAssertEqual(merged?.expectedEditingText, "226634")
    XCTAssertEqual(merged?.addedDigits, 6)
    XCTAssertEqual(merged?.hadPrefix, true)
  }

  func testLivePreviewCoalescerKeepsLatestTrajectoryAndDropsStaleGeneration() {
    let frames = Self.syntheticFrames
    let firstStroke = Self.stroke("ni", in: frames)
    let midStroke = Self.stroke("nih", in: frames)
    let latestStroke = Self.stroke("nihao", in: frames)

    var coalescer = GlideLivePreviewCoalescer()
    coalescer.reset()
    let gen = coalescer.generation

    // 首帧立刻发射。
    XCTAssertTrue(coalescer.submitOrCoalesce(samples: firstStroke, frames: frames, pathLength: nil, now: 1.000))
    XCTAssertTrue(coalescer.inFlight)

    // 在途期间连到两帧，均被合并且只保留最新一帧 `latestStroke`。
    XCTAssertFalse(coalescer.submitOrCoalesce(samples: midStroke, frames: frames, pathLength: nil, now: 1.020))
    XCTAssertFalse(coalescer.submitOrCoalesce(samples: latestStroke, frames: frames, pathLength: nil, now: 1.045))
    XCTAssertEqual(coalescer.pending?.samples.count, latestStroke.count)

    // 完成本轮（耗时 40ms），应取出 `latestStroke` 并记录 `lastDecodeDuration`。
    let trailing = coalescer.finishInFlight(generation: gen, now: 1.040)
    XCTAssertFalse(coalescer.inFlight)
    XCTAssertEqual(trailing?.samples.count, latestStroke.count)
    XCTAssertEqual(coalescer.lastDecodeDuration, 0.040, accuracy: 0.0001)
    XCTAssertEqual(coalescer.metrics.requestsReceived, 3)
    XCTAssertEqual(coalescer.metrics.decodesStarted, 1)
    XCTAssertEqual(coalescer.metrics.coalescedOverwrites, 1)

    coalescer.notePreviewRendered(primary: "你", now: 1.045)
    coalescer.notePreviewRendered(primary: "你好", now: 1.080)
    XCTAssertEqual(try XCTUnwrap(coalescer.metrics.firstPreviewLatencyMs), 45, accuracy: 0.1)
    XCTAssertEqual(coalescer.metrics.primaryCandidateFlips, 1)

    // 抬手 `reset()` 必须清除待发轨迹与计数，并拒绝跨代次过期回调。
    XCTAssertTrue(coalescer.submitOrCoalesce(samples: latestStroke, frames: frames, pathLength: nil, now: 1.120))
    XCTAssertFalse(coalescer.submitOrCoalesce(samples: midStroke, frames: frames, pathLength: nil, now: 1.130))
    let staleGen = coalescer.generation
    coalescer.reset()
    XCTAssertNil(coalescer.pending)
    XCTAssertNil(coalescer.finishInFlight(generation: staleGen, now: 1.150))
    coalescer.noteStaleDrop()
    XCTAssertEqual(coalescer.metrics.staleDrops, 1)

    // 抬手或新手势调用 `reset()` 后，旧代次回调必须返回 nil 且不改状态。
    XCTAssertTrue(coalescer.submitOrCoalesce(samples: latestStroke, frames: frames, pathLength: nil, now: 1.130))
    let genBeforeLiftoff = coalescer.generation
    coalescer.reset()
    XCTAssertNotEqual(coalescer.generation, genBeforeLiftoff)
    XCTAssertFalse(coalescer.inFlight)
    XCTAssertNil(coalescer.pending)
    XCTAssertNil(coalescer.finishInFlight(generation: genBeforeLiftoff, now: 1.160))
  }

  func testBridgeCancelsQueuedStalePreviewsBeforeLiftoffCommit() throws {
    let state = FileManager.default.temporaryDirectory
      .appendingPathComponent("msime-glide-preview-cancel-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: state) }
    let bridge = MetasequoiaInputSessionBridge(stateRoot: state)
    _ = bridge.switch(toShuangpin: false)
    let frames = Self.syntheticFrames
    let previewSamples1 = Self.stroke("ni", in: frames)
    let previewSamples2 = Self.stroke("nih", in: frames)
    let commitSamples = Self.stroke("nihao", in: frames)
    let req1 = try XCTUnwrap(GlideTyping.request(frames: frames, samples: previewSamples1, bilingual: false, preview: true))
    let req2 = try XCTUnwrap(GlideTyping.request(frames: frames, samples: previewSamples2, bilingual: false, preview: true))
    let commitReq = try XCTUnwrap(GlideTyping.request(frames: frames, samples: commitSamples, bilingual: false, preview: false))

    let skippedBefore = bridge.skippedStaleGlidePreviewCount
    var preview1Delivered: MetasequoiaGlidePreview?
    var preview2Delivered: MetasequoiaGlidePreview?
    let commitDone = expectation(description: "liftoff glide commit finishes")
    var committedSnapshot: MetasequoiaInputSnapshot?

    // 连续排入两条只读预览后立刻抬手提交：旧预览应被队前作废并 O(1) 跳过，抬手提交正常落地。
    bridge.previewGlideAsync(req1) { preview1Delivered = $0 }
    bridge.previewGlideAsync(req2) { preview2Delivered = $0 }
    let accepted = bridge.enqueueGlide(commitReq) { snapshot in
      committedSnapshot = snapshot
      commitDone.fulfill()
    }
    XCTAssertTrue(accepted)
    wait(for: [commitDone], timeout: 5)

    XCTAssertTrue(committedSnapshot?.isHandled ?? false)
    XCTAssertEqual(committedSnapshot?.editingText, "nihao")
    XCTAssertGreaterThanOrEqual(bridge.skippedStaleGlidePreviewCount - skippedBefore, 1,
                                "被新预览或抬手取代的排队旧预览应在调用 C ABI 前被跳过")
    XCTAssertNil(preview1Delivered, "被取代的首条旧预览不得向主线程交付过期候选")
    XCTAssertNil(preview2Delivered, "被抬手取代的旧预览不得覆盖抬手提交结果")
  }

  func testKeyPathPreviewDeduplicatesVisitedLetters() {
    let frames = Self.syntheticFrames
    let samples = Self.stroke("nihao", in: frames)
    let path = GlideLivePreviewPolicy.keyPathPreview(samples: samples, frames: frames)
    XCTAssertTrue(path.hasPrefix("n"))
    XCTAssertTrue(path.hasSuffix("o"))
    XCTAssertFalse(path.contains("nn"))
  }

  func testGlideUndoTrackerHandlesPreCommitAndPostCommitBoundaries() {
    var tracker = GlideUndoTracker()
    let docA = UUID()
    let docB = UUID()

    // 刚滑行解出的组字，退格一次消费整段。
    tracker.markGlideDecoded()
    XCTAssertTrue(tracker.consumeActiveGlideComposition())
    XCTAssertFalse(tracker.consumeActiveGlideComposition())

    // 滑行组字整词上屏（长度 >= 2），紧接着退格返回整词。
    tracker.markGlideDecoded()
    tracker.recordCommittedIfFromGlide(text: "你好", stillComposing: false, document: docA)
    XCTAssertEqual(tracker.consumeCommittedUndo(beforeCursor: "前言你好", document: docA), "你好")
    XCTAssertNil(tracker.consumeCommittedUndo(beforeCursor: "前言你好", document: docA), "一次消费后即清空")

    // 文档切换、归属不明（nil）、递送代次不一致、外部插入前置或光标跳到同名词后缀时不误删。
    tracker.markGlideDecoded()
    tracker.recordCommittedIfFromGlide(text: "你好", stillComposing: false, document: docA, epoch: 3, beforeCommitContext: "前言")
    XCTAssertNil(tracker.consumeCommittedUndo(beforeCursor: "前言你好", document: docB, epoch: 3))

    tracker.markGlideDecoded()
    tracker.recordCommittedIfFromGlide(text: "你好", stillComposing: false, document: nil, epoch: 3, beforeCommitContext: "前言")
    XCTAssertNil(tracker.lastCommittedGlide, "编辑器归属不明（document == nil）不得记录整词撤回")
    XCTAssertNil(tracker.consumeCommittedUndo(beforeCursor: "前言你好", document: nil, epoch: 3))

    tracker.markGlideDecoded()
    tracker.recordCommittedIfFromGlide(text: "你好", stillComposing: false, document: docA, epoch: 3, beforeCommitContext: "前言")
    XCTAssertNil(tracker.consumeCommittedUndo(beforeCursor: "前言你好", document: docA, epoch: 4), "输入递送代次变化后不得误删")

    tracker.markGlideDecoded()
    tracker.recordCommittedIfFromGlide(text: "你好", stillComposing: false, document: docA, epoch: 3, beforeCommitContext: "前言")
    XCTAssertNil(tracker.consumeCommittedUndo(beforeCursor: "另一段正文你好", document: docA, epoch: 3), "同文档内跳到另一处同名词后缀不得误删")

    tracker.markGlideDecoded()
    tracker.recordCommittedIfFromGlide(text: "你好", stillComposing: false, document: docA, epoch: 3, beforeCommitContext: "")
    XCTAssertNil(tracker.consumeCommittedUndo(beforeCursor: "插入前缀你好", document: docA, epoch: 3), "空框前置被外部插入文字后不得整词误删")

    tracker.markGlideDecoded()
    tracker.recordCommittedIfFromGlide(text: "你好", stillComposing: false, document: docA, epoch: 3, beforeCommitContext: "前言")
    XCTAssertNil(tracker.consumeCommittedUndo(beforeCursor: "其他文字", document: docA, epoch: 3))

    // 单字不进入整词撤回，部分选词不进入整词撤回。
    tracker.markGlideDecoded()
    tracker.recordCommittedIfFromGlide(text: "你", stillComposing: false, document: docA)
    XCTAssertNil(tracker.lastCommittedGlide)

    tracker.markGlideDecoded()
    tracker.recordCommittedIfFromGlide(text: "你好", stillComposing: true, document: docA)
    XCTAssertNil(tracker.lastCommittedGlide)
  }

  func testGlideCompositionOriginTrackerTracksMixedAndPartialCommitBoundaries() {
    var origin = GlideCompositionOriginTracker()

    // 点按 + 滑行混打，部分选词切掉前缀后仍保留滑行来源。
    origin.reconcile(editingText: "ni", newOrigin: .typed)
    XCTAssertFalse(origin.isGlideBeforeCaret())
    origin.reconcile(editingText: "ni'hao", newOrigin: .glide)
    XCTAssertTrue(origin.isGlideBeforeCaret())
    XCTAssertEqual(origin.origins, [.typed, .typed, .glide, .glide, .glide])

    // 选掉前段「你」剩下 `hao`：仍保留 `.glide`。
    origin.reconcile(editingText: "hao", newOrigin: nil)
    XCTAssertEqual(origin.origins, [.glide, .glide, .glide])
    XCTAssertTrue(origin.isGlideBeforeCaret())

    // 滑行后再点按字母，尾部变 `.typed`，退完点按字母后自动回到 `.glide`。
    origin.reconcile(editingText: "haoa", newOrigin: .typed)
    XCTAssertFalse(origin.isGlideBeforeCaret())
    origin.reconcile(editingText: "hao", newOrigin: nil)
    XCTAssertTrue(origin.isGlideBeforeCaret())

    // 中间光标偏移校验。
    origin.reconcile(editingText: "ni'hao", newOrigin: nil)
    origin.clear()
    origin.reconcile(editingText: "ni", newOrigin: .typed)
    origin.reconcile(editingText: "ni'hao", newOrigin: .glide)
    XCTAssertEqual(GlideCompositionOriginTracker.caretLetterOffset(in: "ni|'hao"), 2)
    XCTAssertFalse(origin.isGlideBeforeCaret(caretLetterOffset: 2))
    XCTAssertTrue(origin.isGlideBeforeCaret(caretLetterOffset: 5))
  }

  func testAtomicSessionPreviewReturnsCandidatesAndLeavesSessionClean() throws {
    let state = FileManager.default.temporaryDirectory
      .appendingPathComponent("msime-glide-preview-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: state) }
    let bridge = MetasequoiaInputSessionBridge(stateRoot: state)
    _ = bridge.switch(toShuangpin: false)

    let request = try XCTUnwrap(GlideTyping.request(frames: Self.syntheticFrames, samples: Self.stroke("nihao", in: Self.syntheticFrames)))
    let expectation = expectation(description: "atomic glide preview")
    var result: MetasequoiaGlidePreview?
    bridge.previewGlideAsync(request) { preview in
      result = preview
      expectation.fulfill()
    }
    wait(for: [expectation], timeout: 5)

    let preview = try XCTUnwrap(result)
    XCTAssertFalse(preview.reading.isEmpty)
    XCTAssertFalse(preview.candidates.isEmpty)
    // 原子预览结束后会话必须已被干净取消，不能残留组字。
    let current = bridge.handleBackspace()
    XCTAssertFalse(current.isHandled)
    XCTAssertTrue(current.preedit.isEmpty)
    XCTAssertTrue(current.editingText.isEmpty)
  }

  /// 只读 `"preview": true` 通道在已有未提交组字时也能实时返回中文候选，且绝不改动或清空原组字（支撑连滑实时预览）。
  func testReadOnlyPreviewPreservesActiveComposition() throws {
    let state = FileManager.default.temporaryDirectory
      .appendingPathComponent("msime-glide-ro-preview-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: state) }
    let bridge = MetasequoiaInputSessionBridge(stateRoot: state)
    _ = bridge.switch(toShuangpin: false)

    // 先建立一段活跃组字 `ni`。
    let firstReq = try XCTUnwrap(GlideTyping.request(frames: Self.syntheticFrames, samples: Self.stroke("ni", in: Self.syntheticFrames)))
    let firstSnap = bridge.glide(firstReq)
    XCTAssertTrue(firstSnap.isHandled)
    XCTAssertEqual(firstSnap.editingText, "ni")

    // 在 `ni` 组字保持活跃期间，对下一笔 `hao` 发起只读实时预览。
    let previewReq = try XCTUnwrap(GlideTyping.request(
      frames: Self.syntheticFrames,
      samples: Self.stroke("hao", in: Self.syntheticFrames),
      preview: true
    ))
    let expectation = expectation(description: "read-only glide preview")
    var result: MetasequoiaGlidePreview?
    bridge.previewGlideAsync(previewReq) { preview in
      result = preview
      expectation.fulfill()
    }
    wait(for: [expectation], timeout: 5)

    let preview = try XCTUnwrap(result)
    XCTAssertEqual(preview.reading, "hao")
    XCTAssertGreaterThan(preview.candidates.count, 4, "滑行实时预览应返回一整页候选词，不再被截断在前 4 个")

    // 原组字 `ni` 必须完好保留，再滑一笔 `hao` 应正确拼接成 `ni'hao`。
    let secondReq = try XCTUnwrap(GlideTyping.request(frames: Self.syntheticFrames, samples: Self.stroke("hao", in: Self.syntheticFrames)))
    let combined = bridge.glide(secondReq)
    XCTAssertTrue(combined.isHandled)
    XCTAssertEqual(combined.editingText, "ni'hao")
  }

  func testGlidePreviewBarDisplaysAndClearsCleanly() {
    let bar = GlideLivePreviewBar(frame: CGRect(x: 0, y: 0, width: 390, height: 42))
    XCTAssertTrue(bar.isHidden)
    bar.update(MetasequoiaGlidePreview(reading: "ni'hao", candidates: ["你好", "你号", "尼豪"]))
    XCTAssertFalse(bar.isHidden)
    XCTAssertEqual(bar.currentPreview?.candidates.first, "你好")
    bar.clear()
    XCTAssertTrue(bar.isHidden)
    XCTAssertNil(bar.currentPreview)
  }

  /// 滑行实时预览直接渲染为正式候选栏词块，期间隐藏工具栏（含未粘贴胶囊）与展开按钮并拦截误触，结束或取消后恢复空闲工具栏或原有组字候选。
  func testGlideLivePreviewRendersAsCandidateChipsAndHidesShortcutBar() throws {
    let document = FakeDocument(text: "")
    let controller = try makeKeyboard(document)
    let glide = try XCTUnwrap(descendants(controller.view)
      .compactMap { ($0 as? KeyAreaStackView)?.gestureRecognizers?.first { $0 is GlideTypingGestureRecognizer } as? GlideTypingGestureRecognizer }
      .first)
    let moreShortcut = try XCTUnwrap(descendants(controller.view).first { $0.accessibilityIdentifier == "moreShortcut" })
    let shortcutBar = try XCTUnwrap(moreShortcut.superview)
    let quickPaste = try XCTUnwrap(descendants(controller.view).first { $0.accessibilityIdentifier == "quickPasteShortcut" })
    let expandButton = try XCTUnwrap(descendants(controller.view).first { $0.accessibilityIdentifier == "expandCandidates" })

    func visibleCandidateTitles() -> [String] {
      descendants(controller.view)
        .compactMap { view -> (Int, String)? in
          guard let button = view as? UIButton, !button.isHidden,
                let id = button.accessibilityIdentifier, id.hasPrefix("candidate-"),
                let index = Int(id.dropFirst("candidate-".count)),
                let title = button.configuration?.title, !title.isEmpty else { return nil }
          return (index, title)
        }
        .sorted { $0.0 < $1.0 }
        .map(\.1)
    }

    // 1. 空闲态（即使存在未粘贴胶囊）：滑行预览直接以正式候选词块形式展示（支持完整一页，不再限 4 个），工具栏与展开按钮隐藏，点击预览词块不会误上屏。
    quickPaste.isHidden = false
    XCTAssertFalse(shortcutBar.isHidden)
    XCTAssertEqual(visibleCandidateTitles(), [])

    let previewWords = ["每一句", "每一集", "没有吗", "没一句", "某一集"]
    controller.setGlideLivePreview(MetasequoiaGlidePreview(reading: "m'y'j", candidates: previewWords))
    controller.view.layoutIfNeeded()
    XCTAssertTrue(shortcutBar.isHidden, "滑行实时预览显示期间工具栏必须隐藏，避免与粘贴胶囊叠画")
    XCTAssertTrue(expandButton.isHidden, "滑行实时预览期间不显示候选展开箭头")
    XCTAssertEqual(visibleCandidateTitles(), previewWords, "滑行实时预览应直接渲染到正式候选词块上")

    let firstChip = try XCTUnwrap(descendants(controller.view).first { $0.accessibilityIdentifier == "candidate-1" } as? UIButton)
    firstChip.sendActions(for: .primaryActionTriggered)
    XCTAssertEqual(document.text, "", "滑行实时预览词块只读展示，点击不得误上屏")

    controller.setGlideLivePreview(nil)
    controller.view.layoutIfNeeded()
    XCTAssertFalse(shortcutBar.isHidden, "结束滑行预览后应恢复空闲工具栏")
    XCTAssertEqual(visibleCandidateTitles(), [])

    // 2. 已有组字态：滑行预览临时在正式候选栏展示当前滑行词块，不破坏原组字；取消预览后立即还原原候选。
    let frames = glide.keyFrames()
    glide.onEnded(Self.stroke("ni", in: frames), frames)
    controller.view.layoutIfNeeded()
    let originalCandidates = visibleCandidateTitles()
    XCTAssertFalse(originalCandidates.isEmpty)
    XCTAssertTrue(shortcutBar.isHidden)
    let originalMarked = document.markedText

    controller.setGlideLivePreview(MetasequoiaGlidePreview(reading: "hao", candidates: ["好", "号", "豪"]))
    controller.view.layoutIfNeeded()
    XCTAssertTrue(shortcutBar.isHidden)
    XCTAssertEqual(visibleCandidateTitles(), ["好", "号", "豪"])
    XCTAssertEqual(document.markedText, originalMarked, "只读滑行预览不得改动输入框里的原有组字")

    controller.setGlideLivePreview(nil)
    controller.view.layoutIfNeeded()
    XCTAssertEqual(visibleCandidateTitles(), originalCandidates, "取消滑行预览后应还原原有组字候选")
    XCTAssertTrue(shortcutBar.isHidden)
  }

  /// 抬手正式提交时，与预览相同的首选词块平滑接管不重复触发切换动画，且接管后可正常点击上屏。
  func testGlideLivePreviewHandsOffSmoothlyOnCommit() throws {
    let previousStyle = CandidateTransitionPreference.style
    CandidateTransitionPreference.style = .rise
    defer { CandidateTransitionPreference.style = previousStyle }

    let document = FakeDocument(text: "")
    let controller = try makeKeyboard(document)
    let glide = try XCTUnwrap(descendants(controller.view)
      .compactMap { ($0 as? KeyAreaStackView)?.gestureRecognizers?.first { $0 is GlideTypingGestureRecognizer } as? GlideTypingGestureRecognizer }
      .first)
    let frames = glide.keyFrames()

    // 先显示与抬手后首选一致的预览词，再清空已挂动画以观察抬手瞬间是否发生重复重播。
    controller.setGlideLivePreview(MetasequoiaGlidePreview(reading: "ni'hao", candidates: ["你好", "占位词"]))
    controller.view.layoutIfNeeded()
    let firstChip = try XCTUnwrap(descendants(controller.view).first { $0.accessibilityIdentifier == "candidate-1" } as? UIButton)
    XCTAssertEqual(firstChip.configuration?.title, "你好")
    firstChip.layer.removeAllAnimations()
    firstChip.titleLabel?.layer.removeAllAnimations()

    glide.onEnded(Self.stroke("nihao", in: frames), frames)
    controller.view.layoutIfNeeded()

    XCTAssertEqual(firstChip.configuration?.title, "你好")
    XCTAssertNil(
      firstChip.layer.animation(forKey: CandidateStripTransitionAnimator.animationKey),
      "首选候选词气泡外层不应重播切换动画"
    )
    XCTAssertNil(
      CandidateStripTransitionAnimator.animationTargetLayer(for: firstChip)
        .animation(forKey: CandidateStripTransitionAnimator.animationKey),
      "抬手后首选词与实时预览一致时应平滑保持静止，不重复播切换动画"
    )
    firstChip.sendActions(for: .primaryActionTriggered)
    XCTAssertEqual(document.text, "你好", "抬手交接完成后点击候选词应正常上屏")
  }

  func testSingleBackspaceAfterGlideDeletesCharacterByCharacter() throws {
    let document = FakeDocument(text: "前言")
    let controller = try makeKeyboard(document)
    let glide = try XCTUnwrap(descendants(controller.view)
      .compactMap { ($0 as? KeyAreaStackView)?.gestureRecognizers?.first { $0 is GlideTypingGestureRecognizer } as? GlideTypingGestureRecognizer }
      .first)
    let frames = glide.keyFrames()
    let delete = try XCTUnwrap(descendants(controller.view).first { $0.accessibilityLabel == "删除" } as? UIButton)

    // 1. 滑行出组字后轻点 ⌫：默认逐字母回删（ni hao -> ni ha -> ni h），且宿主输入框行内预编辑同步更新。
    glide.onEnded(Self.stroke("nihao", in: frames), frames)
    let preedit = try XCTUnwrap(descendants(controller.view).first { $0.accessibilityIdentifier == "preeditButton" })
    XCTAssertEqual(preedit.accessibilityValue?.filter(\.isLetter), "nihao")
    XCTAssertEqual(document.markedText, "ni hao")
    delete.sendActions(for: .touchUpInside)
    XCTAssertEqual(preedit.accessibilityValue?.filter(\.isLetter), "niha", "滑后轻点一次退格应逐字母删掉末尾 o")
    delete.sendActions(for: .touchUpInside)
    XCTAssertEqual(preedit.accessibilityValue?.filter(\.isLetter), "nih", "再次退格继续逐字母删掉 a")
    XCTAssertEqual(document.markedText, "ni h")
    XCTAssertEqual(document.text, "前言")

    // 只清掉剩余三个字母，不能删除已上屏的前文，同时清空宿主输入框预编辑。
    for _ in 0..<3 {
      delete.sendActions(for: .touchUpInside)
    }
    XCTAssertFalse(controller.hasComposition)
    XCTAssertEqual(document.markedText, "")
    XCTAssertEqual(document.text, "前言")

    // 2. 再次滑行并用空格上屏多字词后轻点 ⌫：逐字删除末尾一个汉字，不再整词一键撤回。
    glide.onEnded(Self.stroke("nihao", in: frames), frames)
    let space = try XCTUnwrap(descendants(controller.view).first { $0.accessibilityIdentifier == "spaceKey" } as? UIButton)
    space.sendActions(for: .primaryActionTriggered)
    let afterCommit = document.text
    XCTAssertTrue(afterCommit.hasPrefix("前言"))
    let committedWord = String(afterCommit.dropFirst("前言".count))
    XCTAssertGreaterThanOrEqual(committedWord.count, 2)

    delete.sendActions(for: .touchUpInside)
    XCTAssertEqual(document.text, String(afterCommit.dropLast()), "滑后上屏多字词按一次退格应只删除末尾 1 个字")
    delete.sendActions(for: .touchUpInside)
    XCTAssertEqual(document.text, String(afterCommit.dropLast(2)), "再按一次退格继续逐字删除前 1 个字")
  }

  func testNativeNineKeyTopBarDisplaysLiveGlidePreviewReadingAndRestoresSpellings() throws {
    let previousStyle = TouchKeyLayoutStyle.mirrored
    defer { TouchKeyLayoutStyle.mirrored = previousStyle }
    InputSchemePreference.scheme = .nineKey
    TouchKeyLayoutStyle.mirrored = TouchKeyLayoutStyle(nineKey: .iosNative)

    let document = FakeDocument(text: "")
    let controller = try makeKeyboard(document)
    let topBar = try XCTUnwrap(descendants(controller.view).first {
      $0.accessibilityIdentifier == "iosNativeNineKeyTopSpellingBar"
    })
    let previewLabel = try XCTUnwrap(descendants(controller.view).first {
      $0.accessibilityIdentifier == "iosNativeNineKeyTopSpellingBar_previewReading"
    } as? UILabel)

    XCTAssertTrue(previewLabel.isHidden)
    controller.setGlideLivePreview(MetasequoiaGlidePreview(reading: "wo'men", candidates: ["我们", "我门"]))
    controller.view.layoutIfNeeded()
    XCTAssertFalse(topBar.isHidden, "滑行拖动期间原生九键常驻顶栏应保持可见")
    XCTAssertFalse(previewLabel.isHidden, "滑行拖动期间顶栏应显示实时拼音串")
    XCTAssertEqual(previewLabel.text, "wo'men")

    controller.setGlideLivePreview(nil)
    controller.view.layoutIfNeeded()
    XCTAssertTrue(previewLabel.isHidden, "结束滑行预览后应隐藏实时拼音预览标签")
  }

  /// 滑行实时预览的首位拼音与滑行结束后顶栏首个候选拼音按钮在 X/Y 坐标与字号上精确对齐，不发生左偏回弹。
  func testNativeNineKeyTopBarPreviewAlignsWithFirstSpellingButton() throws {
    let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 414, height: 100))
    let bar = NineKeyStripSpellingBar(
      accessibilityIdentifier: "iosNativeNineKeyTopSpellingBar",
      itemIdentifierPrefix: "nativeNineKeySpelling_",
      showsSeparators: true
    )
    bar.frame = CGRect(x: 0, y: 20, width: 400, height: 26)
    window.addSubview(bar)
    defer { bar.removeFromSuperview() }

    let skin = KeyboardTheme.current
    let previewLabel = try XCTUnwrap(descendants(bar).first {
      $0.accessibilityIdentifier == "iosNativeNineKeyTopSpellingBar_previewReading"
    } as? UILabel)

    // 1. 常规音节 `"wo"`：滑行预览标签的左沿与正式首个拼音按钮标题左沿应完全一致（误差 <= 0.5pt），字号与颜色一致。
    bar.showPreviewReading("wo", skin: skin, palette: nil)
    bar.layoutIfNeeded()
    let previewWoFrame = previewLabel.convert(previewLabel.bounds, to: bar)
    let previewFont = previewLabel.font

    bar.update(
      items: [
        .init(title: "wo", raw: "wo", engineIndex: 0),
        .init(title: "yo", raw: "yo", engineIndex: 1),
      ],
      selectedIndex: nil,
      skin: skin,
      palette: nil,
      canvasLoaded: false
    )
    bar.layoutIfNeeded()
    let firstButton = try XCTUnwrap(descendants(bar).first {
      $0.accessibilityIdentifier == "nativeNineKeySpelling_wo"
    } as? UIButton)
    let firstTitleLabel = try XCTUnwrap(firstButton.titleLabel)
    let firstTitleFrame = firstTitleLabel.convert(firstTitleLabel.bounds, to: bar)

    XCTAssertEqual(previewWoFrame.minX, firstTitleFrame.minX, accuracy: 0.5, "滑行预览首位拼音左沿应与滑行后首个拼音按钮文字精确对齐")
    XCTAssertEqual(previewWoFrame.midY, firstTitleFrame.midY, accuracy: 1.0, "滑行预览与正式首位拼音垂直中线应保持一致")
    XCTAssertEqual(previewFont?.pointSize ?? 0, firstTitleLabel.font.pointSize, accuracy: 0.01)

    // 2. 单字母窄音节 `"a"`：命中按钮最小宽度 38pt 居中时，预览标签同样应居中对齐首位按钮标题中心。
    bar.showPreviewReading("a", skin: skin, palette: nil)
    bar.layoutIfNeeded()
    let previewAFrame = previewLabel.convert(previewLabel.bounds, to: bar)

    bar.update(
      items: [
        .init(title: "a", raw: "a", engineIndex: 0),
        .init(title: "b", raw: "b", engineIndex: 1),
      ],
      selectedIndex: nil,
      skin: skin,
      palette: nil,
      canvasLoaded: false
    )
    bar.layoutIfNeeded()
    let firstAButton = try XCTUnwrap(descendants(bar).first {
      $0.accessibilityIdentifier == "nativeNineKeySpelling_a"
    } as? UIButton)
    let firstATitleLabel = try XCTUnwrap(firstAButton.titleLabel)
    let firstATitleFrame = firstATitleLabel.convert(firstATitleLabel.bounds, to: bar)
    XCTAssertEqual(previewAFrame.midX, firstATitleFrame.midX, accuracy: 0.5, "单字母滑行预览中心应与正式首个拼音按钮居中文字对齐")
  }

  func testNineKeySingleBackspaceUndoesLastGlideStrokeCleanly() throws {
    let previousStyle = TouchKeyLayoutStyle.mirrored
    defer { TouchKeyLayoutStyle.mirrored = previousStyle }
    InputSchemePreference.scheme = .nineKey
    TouchKeyLayoutStyle.mirrored = TouchKeyLayoutStyle(nineKey: .iosNative)

    let document = FakeDocument(text: "前缀")
    let controller = try makeKeyboard(document)
    let glide = try XCTUnwrap(descendants(controller.view)
      .compactMap { ($0 as? KeyAreaStackView)?.gestureRecognizers?.first { $0 is GlideTypingGestureRecognizer } as? GlideTypingGestureRecognizer }
      .first)
    let frames = glide.keyFrames()
    XCTAssertTrue(GlideTyping.isNineKeyFrames(frames))
    let delete = try XCTUnwrap(descendants(controller.view).first { $0.accessibilityLabel == "删除" } as? UIButton)

    func nineKeyStroke(_ digits: [Int]) throws -> [GlideTyping.Sample] {
      let centers = try digits.map { digit -> CGPoint in
        let idx = try XCTUnwrap(GlideTyping.nineKeyRepresentativeIndex(forDigit: digit))
        return CGPoint(x: frames[idx].midX, y: frames[idx].midY)
      }
      var samples: [GlideTyping.Sample] = []
      func add(_ point: CGPoint) {
        samples.append(GlideTyping.Sample(x: point.x, y: point.y, milliseconds: Double(samples.count) * 10))
      }
      for (from, to) in zip(centers, centers.dropFirst()) {
        let steps = max(1, Int((hypot(to.x - from.x, to.y - from.y) / 8).rounded(.up)))
        for step in 0..<steps {
          let t = CGFloat(step) / CGFloat(steps)
          add(CGPoint(x: from.x + (to.x - from.x) * t, y: from.y + (to.y - from.y) * t))
        }
      }
      if let last = centers.last { add(last) }
      return samples
    }

    func visibleCandidateTitles() -> [String] {
      descendants(controller.view)
        .compactMap { view -> (Int, String)? in
          guard let button = view as? UIButton, !button.isHidden,
                let id = button.accessibilityIdentifier, id.hasPrefix("candidate-"),
                let index = Int(id.dropFirst("candidate-".count)),
                let title = button.configuration?.title, !title.isEmpty else { return nil }
          return (index, title)
        }
        .sorted { $0.0 < $1.0 }
        .map(\.1)
    }

    // 1. 空态单笔九键滑行后轻点一次 ⌫：整笔清空，不误删已有正文。
    glide.onEnded(try nineKeyStroke([6, 4, 2, 6]), frames)
    controller.view.layoutIfNeeded()
    XCTAssertFalse(visibleCandidateTitles().isEmpty, "单笔九键滑行应产生候选组字")
    delete.sendActions(for: .touchUpInside)
    controller.view.layoutIfNeeded()
    XCTAssertEqual(visibleCandidateTitles(), [], "单笔九键滑行后轻点一次退格应一键清空整笔")
    XCTAssertEqual(document.text, "前缀", "撤销滑行组字不得误删已有正文")

    // 2. 三笔连滑（先滑 9→6「我」，再滑 6→3→6「我们」，再续滑 2→4）后连续轻点 ⌫：
    // 每次仅原子弹出最新一笔并刷新退格记录，完整还原上一笔候选，第三次清空组字且不误删正文。
    glide.onEnded(try nineKeyStroke([9, 6]), frames)
    controller.view.layoutIfNeeded()
    let afterFirstStroke = visibleCandidateTitles()
    XCTAssertFalse(afterFirstStroke.isEmpty)
    glide.onEnded(try nineKeyStroke([6, 3, 6]), frames)
    controller.view.layoutIfNeeded()
    let afterSecondStroke = visibleCandidateTitles()
    XCTAssertEqual(afterSecondStroke.first, "我们", "两笔连滑 9→6 + 6→3→6 首选应合为「我们」")
    glide.onEnded(try nineKeyStroke([2, 4]), frames)
    controller.view.layoutIfNeeded()
    let afterThirdStroke = visibleCandidateTitles()
    XCTAssertNotEqual(afterThirdStroke.first, afterSecondStroke.first)
    delete.sendActions(for: .touchUpInside)
    controller.view.layoutIfNeeded()
    XCTAssertEqual(visibleCandidateTitles(), afterSecondStroke, "三笔连滑后轻点一次退格应原子退回前两笔状态")
    delete.sendActions(for: .touchUpInside)
    controller.view.layoutIfNeeded()
    XCTAssertEqual(
      Array(visibleCandidateTitles().prefix(5)),
      Array(afterFirstStroke.prefix(5)),
      "继续轻点一次退格应刷新记录并原子退回第一笔状态"
    )
    delete.sendActions(for: .touchUpInside)
    controller.view.layoutIfNeeded()
    XCTAssertEqual(visibleCandidateTitles(), [], "第三次轻点退格应彻底清空第一笔组字")
    XCTAssertEqual(document.text, "前缀", "连续逐笔撤回不得误删输入框已有正文")
  }

  /// 通过真实 iOS 原生桥接验证 `MSGL` v3 九键滑行上下文消歧、跨笔合词与单次 `segmentBackspace()` 原子按笔撤销。
  func testBridgeNineKeyMultiStrokeSegmentBackspaceAndContextDisambiguation() throws {
    let state = FileManager.default.temporaryDirectory
      .appendingPathComponent("msime-ios-ninekey-glide-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: state) }
    let bridge = MetasequoiaInputSessionBridge(stateRoot: state)
    _ = bridge.switchToNineKey()

    var digitRects: [Int: CGRect] = [:]
    for digit in 2...9 {
      let row = (digit - 1) / 3
      let col = (digit - 1) % 3
      digitRects[digit] = CGRect(x: CGFloat(col) * 86 + 100, y: CGFloat(row) * 56 + 10, width: 80, height: 49)
    }
    let frames = GlideTyping.nineKeyFrames(from: digitRects)
    func stroke(_ digits: [Int]) throws -> [GlideTyping.Sample] {
      let centers = try digits.map { d -> CGPoint in
        let r = try XCTUnwrap(digitRects[d])
        return CGPoint(x: r.midX, y: r.midY)
      }
      var samples: [GlideTyping.Sample] = []
      for (from, to) in zip(centers, centers.dropFirst()) {
        for step in 0..<8 {
          let t = CGFloat(step) / 8.0
          samples.append(.init(
            x: from.x + (to.x - from.x) * t,
            y: from.y + (to.y - from.y) * t,
            milliseconds: Double(samples.count) * 10
          ))
        }
      }
      if let last = centers.last {
        samples.append(.init(x: last.x, y: last.y, milliseconds: Double(samples.count) * 10))
      }
      return samples
    }

    // 1. 同路径高歧义对语境消歧：`"把你的收货"` + `3→4→9→4` -> `"地址"`；`"身体不舒服去"` + `9→4→9→8→2→6` -> `"医院"`。
    bridge.setSurroundingContext("把你的收货")
    let reqAddr = try XCTUnwrap(GlideTyping.request(frames: frames, samples: try stroke([3, 4, 9, 4])))
    let snapAddr = bridge.glide(reqAddr)
    XCTAssertTrue(snapAddr.isHandled)
    XCTAssertEqual(snapAddr.candidates.first, "地址", "九键滑行在「把你的收货」上文下应首选「地址」而非「第一」")
    _ = bridge.cancel()

    bridge.setSurroundingContext("身体不舒服去")
    let reqHosp = try XCTUnwrap(GlideTyping.request(frames: frames, samples: try stroke([9, 4, 9, 8, 2, 6])))
    let snapHosp = bridge.glide(reqHosp)
    XCTAssertTrue(snapHosp.isHandled)
    XCTAssertEqual(snapHosp.candidates.first, "医院", "九键滑行在「身体不舒服去」上文下应首选「医院」而非「资源」")
    _ = bridge.cancel()

    // 2. 两笔连滑跨笔合词（`2→6` + `6→3→4` -> `草莓`，即使发生前序数字回溯）：单次 `segmentBackspace()` 原子弹出第二笔并恢复第一笔。
    bridge.setSurroundingContext("")
    let req1 = try XCTUnwrap(GlideTyping.request(frames: frames, samples: try stroke([2, 6])))
    let snap1 = bridge.glide(req1)
    XCTAssertTrue(snap1.isHandled)
    let firstEditing = snap1.editingText
    XCTAssertFalse(firstEditing.isEmpty)

    let req2 = try XCTUnwrap(GlideTyping.request(frames: frames, samples: try stroke([6, 3, 4])))
    let snap2 = bridge.glide(req2)
    XCTAssertTrue(snap2.isHandled)
    XCTAssertTrue(snap2.candidates.prefix(3).contains("草莓"), "两笔连滑 2→6 + 6→3→4 应跨笔合出「草莓」，实际：\(snap2.candidates.prefix(5))")

    let popped = bridge.segmentBackspace()
    XCTAssertTrue(popped.isHandled, "segmentBackspace 应命中九键原子按笔退格")
    XCTAssertEqual(popped.editingText, firstEditing, "单次 segmentBackspace 应无损还原第一笔数字串")
  }

  /// S6 上屏后防误删端到端测试：英文整词滑行上屏后，同框紧接着退格一次撤回整词且不重复误删；
  /// 换框、外部光标移动/文本改动或切入密码框时绝不删除无关正文。
  func testPostCommitEnglishGlideUndoBlocksEditorSwitchExternalEditAndRepeat() throws {
    let document = FakeDocument(text: "prefix")
    let controller = try makeKeyboard(document)
    if controller.isChineseMode { controller.toggleInputMode(rememberChoice: false) }
    XCTAssertFalse(controller.isChineseMode)
    let delete = try XCTUnwrap(descendants(controller.view).first { $0.accessibilityLabel == "删除" } as? UIButton)

    // 1. 同文档紧接着退格：一次删掉 `" hello"`（含自动补入的前置空格），第二次退格只删前文 1 个字符。
    controller.commitEnglishGlidePreview(MetasequoiaGlidePreview(reading: "hello", candidates: ["hello"]))
    XCTAssertEqual(document.text, "prefix hello")
    delete.sendActions(for: .touchUpInside)
    XCTAssertEqual(document.text, "prefix", "同框紧接着退格应一次撤回整词及前置空格")
    delete.sendActions(for: .touchUpInside)
    XCTAssertEqual(document.text, "prefi", "不可重复触发整词误删，第二次退格只删 1 个字符")

    // 2. 换框且新框同样以 `"hello"` 结尾：切换文档后退格只删 1 个字符，绝不跨框整词误删。
    document.text = "keep"
    controller.commitEnglishGlidePreview(MetasequoiaGlidePreview(reading: "hello", candidates: ["hello"]))
    XCTAssertEqual(document.text, "keep hello")
    document.documentIdentifier = UUID()
    document.text = "other hello"
    delete.sendActions(for: .touchUpInside)
    XCTAssertEqual(document.text, "other hell", "切换输入框后即使后缀相同也绝不可整词误删")

    // 3. 外部光标/文本变化（避开系统自己的 insertText 回声窗口）：清空 `glideUndoTracker`，退格仅删 1 字符。
    document.text = "base"
    controller.commitEnglishGlidePreview(MetasequoiaGlidePreview(reading: "hello", candidates: ["hello"]))
    XCTAssertEqual(document.text, "base hello")
    RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.5))
    controller.selectionWillChange(nil)
    delete.sendActions(for: .touchUpInside)
    XCTAssertEqual(document.text, "base hell", "外部选区变更后不可整词误删")

    // 4. 密码/凭据框：不读取前置文本也不记录整词撤回，退格仅删 1 个字符。
    document.isSecureTextEntry = true
    document.text = "secret"
    controller.textDidChange(nil)
    controller.commitEnglishGlidePreview(MetasequoiaGlidePreview(reading: "hello", candidates: ["hello"]))
    XCTAssertEqual(document.text, "secrethello")
    delete.sendActions(for: .touchUpInside)
    XCTAssertEqual(document.text, "secrethell", "密码框退格只能删 1 个字符")
  }

  // MARK: - 合成键盘与夹具

  private nonisolated static let syntheticFrames: [CGRect] = {
    let rows: [(String, CGFloat)] = [("qwertyuiop", 0), ("asdfghjkl", 0.5), ("zxcvbnm", 1.5)]
    var frames = [CGRect](repeating: .null, count: 26)
    for (row, (letters, indent)) in rows.enumerated() {
      for (column, letter) in letters.unicodeScalars.enumerated() {
        let index = Int(letter.value - UnicodeScalar("a").value)
        frames[index] = CGRect(x: (CGFloat(column) + indent) * 36, y: CGFloat(row) * 48, width: 30, height: 40)
      }
    }
    return frames
  }()

  private static func stroke(_ word: String, in frames: [CGRect]) -> [GlideTyping.Sample] {
    let centers = word.map { letter -> CGPoint in
      let frame = frames[GlideTyping.letters.firstIndex(of: letter)!]
      return CGPoint(x: frame.midX, y: frame.midY)
    }
    var samples: [GlideTyping.Sample] = []
    func add(_ point: CGPoint) {
      samples.append(GlideTyping.Sample(x: point.x, y: point.y, milliseconds: Double(samples.count) * 8))
    }
    for (from, to) in zip(centers, centers.dropFirst()) {
      let steps = max(1, Int((hypot(to.x - from.x, to.y - from.y) / 6).rounded(.up)))
      for step in 0..<steps {
        let t = CGFloat(step) / CGFloat(steps)
        add(CGPoint(x: from.x + (to.x - from.x) * t, y: from.y + (to.y - from.y) * t))
      }
    }
    add(centers[centers.count - 1])
    return samples
  }

  private final class FakeDocument: NSObject, UITextDocumentProxy {
    var text: String
    private(set) var markedText = ""
    var documentIdentifier = UUID()
    var isSecureTextEntry: Bool = false

    init(text: String) { self.text = text }

    var documentContextBeforeInput: String? { text }
    var documentContextAfterInput: String? { nil }
    var selectedText: String? { nil }
    var documentInputMode: UITextInputMode? { nil }
    var hasText: Bool { !text.isEmpty }

    func insertText(_ inserted: String) {
      markedText = ""
      text += inserted
    }
    func deleteBackward() {
      if !text.isEmpty { text.removeLast() }
    }
    func adjustTextPosition(byCharacterOffset offset: Int) {}
    func setMarkedText(_ marked: String, selectedRange: NSRange) { markedText = marked }
    func unmarkText() {
      if !markedText.isEmpty { text += markedText }
      markedText = ""
    }
  }

  private static let proxySelector = #selector(getter: UIInputViewController.textDocumentProxy)

  private func makeKeyboard(_ document: FakeDocument) throws -> KeyboardViewController {
    KeyboardLayoutPreference.glideTyping = true
    GlideEnginePreference.choice = .msime
    let inherited = try XCTUnwrap(class_getInstanceMethod(UIInputViewController.self, Self.proxySelector))
    let original = method_getImplementation(inherited)
    let block: @convention(block) (AnyObject) -> AnyObject = { _ in document }
    let replacement = imp_implementationWithBlock(block)
    if !class_addMethod(KeyboardViewController.self, Self.proxySelector, replacement, method_getTypeEncoding(inherited)) {
      method_setImplementation(try XCTUnwrap(class_getInstanceMethod(KeyboardViewController.self, Self.proxySelector)), replacement)
    }
    addTeardownBlock {
      if let own = class_getInstanceMethod(KeyboardViewController.self, Self.proxySelector) {
        method_setImplementation(own, original)
      }
      imp_removeBlock(replacement)
    }
    let controller = KeyboardViewController()
    controller.loadViewIfNeeded()
    controller.view.frame = CGRect(x: 0, y: 0, width: 390, height: KeyboardViewController.defaultKeyboardHeight)
    controller.viewWillAppear(false)
    controller.view.layoutIfNeeded()
    return controller
  }

  private func descendants(_ root: UIView) -> [UIView] {
    root.subviews + root.subviews.flatMap(descendants)
  }
}
