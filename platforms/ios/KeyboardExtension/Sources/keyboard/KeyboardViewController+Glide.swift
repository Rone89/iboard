import SwiftUI
import CoreFoundation
import QuartzCore
import UIKit

/// 滑行输入、实时预览、GlideBeam 异步解码与纯英文 26 键滑行模块。
extension KeyboardViewController {
  /// 键盘实际使用的起滑曲线。出厂是 `.smoothDecay`：消除 240ms 连打窗口边界阶跃，兼顾点按后防滚指与常态快滑跟手；
  /// 开发者选项「滑行起滑 A/B」里选了别的曲线时用它，那个选择只存在本机 App Group，没有这个键就是出厂曲线。
  static func resolvedStartThresholdCurve() -> GlideTyping.StartThresholdCurve {
    GlideStartTouchRecorder.curveOverride.flatMap(GlideTyping.StartThresholdCurve.init(rawValue:)) ?? .smoothDecay
  }

  /// 切角折减实验只在中文 26 键全拼内置引擎、关闭双语、无凭据/隐私上下文时启用。
  var glideTurnArcTrialActive: Bool {
    guard glideTurnArcTrialEnabled, typesQuanpinLetters, !bilingualGlideEnabled,
          !isCredentialField, privacyGate.allows(.diagnosticLog),
          KeyboardHostContext.documentIdentifier(for: textDocumentProxy) != nil else { return false }
    return true
  }

  /// 本次请求是否可携带 `turn_arc_trial`：外部读音或非内置引擎路径一律不套用。
  func shouldRequestTurnArcTrial(readings: [String], enginePath: String = "builtin") -> Bool {
    enginePath == "builtin" && readings.isEmpty && glideTurnArcTrialActive
  }

  /// 空候选恢复实验只在中文 26 键全拼内置引擎、关闭双语、无已有组字、无凭据/隐私上下文且文档有效时启用；独立于切角折减实验。
  var glideTailRecoveryActive: Bool {
    guard glideTailRecoveryEnabled, typesQuanpinLetters, !bilingualGlideEnabled,
          !hasComposition, !isCredentialField, privacyGate.allows(.diagnosticLog),
          KeyboardHostContext.documentIdentifier(for: textDocumentProxy) != nil else { return false }
    return true
  }

  /// 本次最终提交是否可携带 `tail_recovery`：预览、外部读音或非内置引擎路径一律不套用。
  func shouldRequestTailRecovery(
    readings: [String],
    enginePath: String = "builtin",
    preview: Bool = false
  ) -> Bool {
    !preview && enginePath == "builtin" && readings.isEmpty && glideTailRecoveryActive
  }

  func installGlideTyping(on root: KeyAreaStackView) {
    glideLetterKeys = GlideTyping.letters.compactMap { letter in
      letterButtons.first { $0.lowercase == String(letter) }?.button
    }
    glideTrail.frame = root.bounds
    glideTrail.autoresizingMask = [.flexibleWidth, .flexibleHeight]
    root.addSubview(glideTrail)
    glideGesture.isArmed = { [weak self] in self?.glideTypingArmed ?? false }
    glideGesture.letterIndex = { [weak self, weak root] view in
      guard let self, let root else { return nil }
      var node: UIView? = view
      while let current = node, current !== root {
        if self.nineKeyGlideArmed {
          if let digit = self.nineKeyGlideDigit(for: current) {
            return GlideTyping.nineKeyRepresentativeIndex(forDigit: digit)
          }
        } else if let index = glideLetterKeys.firstIndex(where: { $0 === current }) {
          return index
        }
        node = current.superview
      }
      return nil
    }
    glideGesture.keyFrames = { [weak self] in
      guard let self else { return [] }
      if self.nineKeyGlideArmed {
        return self.currentNineKeyGlideFrames()
      }
      return self.currentKeyLayout?.letters ?? []
    }
    glideGesture.semicolonFrame = { [weak self] in
      guard let self, self.typesShuangpinLetters else { return nil }
      return self.currentKeyLayout?.semicolon
    }
    glideGesture.allowsVerticalGlide = { [weak self] downKey, down, current in
      guard let self else { return true }
      // 九键滑行需要自由向上/向下跨排（如 7→4 打「是」、9→6 打「我」），始终允许纵滑起滑。
      if self.nineKeyGlideArmed { return true }
      guard swipeSymbolsEnabled,
            glideLetterKeys.indices.contains(downKey),
            let key = glideLetterKeys[downKey] as? KeyboardKeyButton,
            key.cornerHint != nil else { return true }
      let dy = current.y - down.y
      // 仅当滑动方向与角标纵滑设定一致时，优先保护短距角标手势；反向或未设角标均允许直接纵滑起滑。
      switch swipeSymbolsDirection {
      case .up: return dy >= 0
      case .down: return dy <= 0
      }
    }
    glideGesture.isRapidTyping = { [weak self] in
      guard let self else { return false }
      return ProcessInfo.processInfo.systemUptime - self.lastLetterTapTime < GlideTyping.rapidTypingWindow
    }
    glideGesture.timeSinceLastTap = { [weak self] in
      guard let self, self.lastLetterTapTime > 0 else { return nil }
      return max(0, ProcessInfo.processInfo.systemUptime - self.lastLetterTapTime)
    }
    glideGesture.startThresholdCurve = Self.resolvedStartThresholdCurve()
    glideGesture.shouldAbortBeforeStarting = { [weak self] downKey in
      guard let self else { return false }
      if self.nineKeyHoldCallout != nil { return true }
      guard !self.nineKeyGlideArmed,
            self.glideLetterKeys.indices.contains(downKey),
            let key = self.glideLetterKeys[downKey] as? KeyboardKeyButton else { return false }
      return key.cornerHintTriggered
    }
    glideGesture.onTouchDown = { [weak self] in
      guard let self else { return }
      let document = KeyboardHostContext.documentIdentifier(for: self.textDocumentProxy)
      self.glideTouchDownEditor = (
        document: document,
        epoch: self.inputDeliveryEpoch,
        credential: self.isCredentialField,
        nineKey: self.nineKeyGlideArmed,
        scheme: self.inputScheme,
        isChinese: self.isChineseMode
      )
    }
    glideGesture.canBeginFromDown = { [weak self] in
      guard let self, let down = self.glideTouchDownEditor else { return true }
      let current = KeyboardHostContext.documentIdentifier(for: self.textDocumentProxy)
      guard self.inputDeliveryEpoch == down.epoch,
            self.isCredentialField == down.credential,
            self.inputScheme == down.scheme,
            self.isChineseMode == down.isChinese,
            self.nineKeyGlideArmed == down.nineKey else {
        return false
      }
      if Bundle.main.bundleURL.pathExtension == "appex", down.document == nil {
        return false
      }
      return current == down.document
    }
    glideGesture.onReset = { [weak self] in
      self?.glideTouchDownEditor = nil
      self?.glideTimelineMemory.cancel()
    }
    glideGesture.onBegan = { [weak self, weak root] in
      guard let self, let root else { return }
      if GlidePerformanceTimelineRecorder.shared.isEnabled,
         !self.isCredentialField, self.privacyGate.allows(.diagnosticLog) {
        self.glideTimelineMemory.markStart(
          isTimelineEnabled: true,
          isSensitiveContext: false,
          document: KeyboardHostContext.documentIdentifier(for: self.textDocumentProxy),
          epoch: self.inputDeliveryEpoch,
          strokeId: self.glideGesture.strokeId)
      } else {
        self.glideTimelineMemory.cancel()
      }
      clearPostGlideBounceGuard()
      nineKeyGlideStartEditor = nil
      let didDiscardOldEditor: Bool
      if nineKeyGlideArmed {
        didDiscardOldEditor = discardStaleNineKeyCompositionAtControlBoundary()
        let document = KeyboardHostContext.documentIdentifier(for: textDocumentProxy)
        asynchronousInputDocument = document
        nineKeyGlideStartEditor = (document, inputDeliveryEpoch, isCredentialField)
      } else {
        didDiscardOldEditor = false
      }
      glideActive = true
      updateKeyHitSuppression()
      // 空组字起滑即同步光标前文档上文：一方面保证实时预览与抬手提交共享一致语境、消除抬手候选跳变，
      // 另一方面利用拖动期 150–400ms 窗口提前触发后台 ONNX 上文 KV-Cache 预热。
      if !hasComposition && !didDiscardOldEditor { syncSurroundingContext() }
      beginGlideLivePreview()
      if hapticsEnabled {
        let profile = hapticProfile
        if !hapticsEngine.play(profile: profile, event: .glideStart) {
          triggerFallbackImpact(profile: profile, overrideIntensity: profile.usesCoreHaptics ? CGFloat(max(0.2, profile.effectiveIntensity * 0.65)) : nil)
        }
      }
      // 仅中文 26 键全拼且选中 GlideBeam 时趁起手到抬手预热词典；九键/双拼/英文绝不触发加载。
      #if GLIDE_ENGINE_LINKED
      if GlideEnginePreference.shouldUseGlideBeam(
        isChineseMode: isChineseMode,
        inputScheme: inputScheme,
        usesLetterGrid: usesLetterGrid,
        isInLocalMode: isInLocalMode
      ) {
        GlideBeamEngine.shared.prepare()
      }
      #endif
      root.bringSubviewToFront(glideTrail)
    }
    glideGesture.onMoved = { [weak self, weak glideGesture] samples in
      guard let self else { return }
      glideTrail.draw(samples, predicted: glideGesture?.predictedPoints ?? [], color: KeyboardTheme.current.glideTrailColor)
      if let frames = glideGesture?.currentFrames {
        if let first = samples.first, glideInflectionTracker.lastAnchoredKey == nil {
          glideInflectionTracker.reset(initialKey: GlideTyping.keyIndex(at: CGPoint(x: first.x, y: first.y), in: frames))
        }
        if let anchorIndex = glideInflectionTracker.detectAnchor(samples: samples, frames: frames) {
          triggerGlideInflectionFeedback(at: anchorIndex)
        }
        scheduleGlideLivePreview(
          samples: samples,
          frames: frames,
          pathLength: glideGesture?.cumulativePathLength
        )
      }
    }
    glideGesture.onEnded = { [weak self] samples, frames in
      guard let self else { return }
      let began = nineKeyGlideStartEditor
      nineKeyGlideStartEditor = nil
      if let began {
        let current = KeyboardHostContext.documentIdentifier(for: textDocumentProxy)
        if began.document != current || began.epoch != inputDeliveryEpoch || began.credential != isCredentialField {
          clearPostGlideBounceGuard()
          endGlide()
          if began.epoch == inputDeliveryEpoch {
            _ = discardStaleNineKeyCompositionAtControlBoundary()
          }
          return
        }
      }
      // 九键由 Rust 解码器先在原始轨迹上识别首/尾键回环重键（如 2→4 尾环打 chi=244、7→4 尾环打 shi=744），再做离屏回勾裁剪；
      // 仅对 26 键在 Swift 侧做统一预裁剪，避免把九键主动回环的收口点提前误删。
      let cleanedSamples = GlideTyping.isNineKeyFrames(frames)
        ? samples
        : GlideTyping.trimmedLiftoffHook(samples, frames: frames)
      // 无论同步还是异步解码，抬手瞬间先冻结当前预览词块，交由 `typeGlide` 在候选落地或无果时统一收口，消除闪回与重复播切换动画。
      let endedUptime = self.glideGesture.lastEndedTouchTimestamp > 0
        ? self.glideGesture.lastEndedTouchTimestamp
        : ProcessInfo.processInfo.systemUptime
      recordPostGlideBounceGuard(samples: cleanedSamples, frames: frames, endedAtUptime: endedUptime)
      endGlide(fading: true, keepPreviewUntilCommit: true)
      typeGlide(cleanedSamples, frames: frames)
      // 抬手路径若未进入时间线（英文、未武装等）或已由入口取走，清掉本笔基线避免残留到下一笔。
      self.glideTimelineMemory.cancel()
    }
    glideGesture.onCancelled = { [weak self] in
      self?.glideTimelineMemory.cancel()
      self?.nineKeyGlideStartEditor = nil
      self?.clearPostGlideBounceGuard()
      self?.endGlide()
    }
    glideGesture.onDropped = { [weak self] reason, samples, frames, pathLength in
      guard let self, self.nineKeyGlideArmed else { return }
      NineKeyGlideTraceBridge.recordDrop(
        reason: reason, frames: frames, samples: samples, pathLength: pathLength, landscape: self.isLandscape)
    }
    root.addGestureRecognizer(glideGesture)
  }

  /// 此刻是否处于拼音九键字母层且开启了滑行输入（同时覆盖标准九键与「iOS 原生」十键视图）。
  var nineKeyGlideArmed: Bool {
    guard glideTypingEnabled, isChineseMode, inputScheme == .nineKey, !isInLocalMode, !showsSymbols,
          !replyKeyboardShown else { return false }
    if let native = iosNativeNineKeyView, !native.isHidden { return true }
    return !nineKeyContainer.isHidden && !(nineGrid?.isHidden ?? true) && nineKeyGridKeys.count >= 9
  }

  /// 当前可见九键 2–9 按键中对应 `view` 的数字；非 2–9 键返回 nil。
  func nineKeyGlideDigit(for view: UIView) -> Int? {
    if let native = iosNativeNineKeyView, !native.isHidden {
      for digit in 2...9 where native.digitButtons[digit] === view {
        return digit
      }
      return nil
    }
    for entry in nineKeyGridKeys where (2...9).contains(entry.digit) && entry.button === view {
      return entry.digit
    }
    return nil
  }

  /// 按当前可见九键视图（标准九键或「iOS 原生」十键）采集 2–9 键矩形并映射为 26 槽滑行坐标。
  func currentNineKeyGlideFrames() -> [CGRect] {
    guard let root = keyboardRoot as? KeyAreaStackView else { return [] }
    var digitFrames: [Int: CGRect] = [:]
    if let native = iosNativeNineKeyView, !native.isHidden {
      for digit in 2...9 {
        if let button = native.digitButtons[digit] {
          digitFrames[digit] = KeyAreaStackView.layoutFrame(of: button, in: root)
        }
      }
    } else {
      for entry in nineKeyGridKeys where (2...9).contains(entry.digit) {
        digitFrames[entry.digit] = KeyAreaStackView.layoutFrame(of: entry.button, in: root)
      }
    }
    return GlideTyping.nineKeyFrames(from: digitFrames)
  }

  /// 26 键纯英文滑行武装：开关打开、非中文模式、26 键字母层、非本地模式/符号/回复键盘。
  var englishGlideArmed: Bool {
    glideTypingEnabled && !isChineseMode && !isInLocalMode && !showsSymbols
      && !replyKeyboardShown && !usesLetterGrid
      && glideLetterKeys.count == GlideTyping.letters.count
      && !letterRowViews.isEmpty && letterRowViews.allSatisfy { !$0.isHidden }
  }

  /// 此刻按下的字母键或九键 2–9 键能否开始滑行：覆盖 26 键全拼、26 键双拼（含微软 `;`）、26 键纯英文与拼音九键。
  var glideTypingArmed: Bool {
    if nineKeyGlideArmed { return true }
    if englishGlideArmed { return true }
    return glideTypingEnabled && isChineseMode && (inputScheme == .quanpin || typesShuangpinLetters)
      && !isInLocalMode && !showsSymbols
      && !replyKeyboardShown && letterCaseState == .lowercase && glideLetterKeys.count == GlideTyping.letters.count
      && !letterRowViews.isEmpty && letterRowViews.allSatisfy { !$0.isHidden }
  }

  /// 滑行结束：键区重新接受新的手指，轨迹抬手时淡出，被打断时直接清空；若滑行期间收到内存告警则在此补放 GlideBeam 词典句柄。
  func endGlide(fading: Bool = false, keepPreviewUntilCommit: Bool = false) {
    glideActive = false
    if keepPreviewUntilCommit {
      freezeGlideLivePreview()
    } else {
      glideDecodeGeneration &+= 1
      stopGlideLivePreview()
    }
    updateKeyHitSuppression()
    if fading { glideTrail.fadeOut() } else { glideTrail.clear() }
    #if GLIDE_ENGINE_LINKED
    if glideEngineReleasePending {
      glideEngineReleasePending = false
      GlideBeamEngine.shared.releaseForMemoryPressure()
    }
    #endif
  }

  func beginGlideLivePreview() {
    glideLivePreviewCoalescer.reset()
    session.cancelPendingGlidePreviews()
    glideInflectionTracker.reset()
    // 只读 `"preview": true` / `"english_only": true` 路径不改动会话组字态，因此连续滑行与英文滑行期间同样可实时查询候选。
    // 上一笔可能仍在排队。每次发预览时检查积压，交付后本笔即可恢复只读查询。
    glideLivePreviewCanQuerySession = !isInLocalMode
      && (englishGlideArmed
          || (isChineseMode && (inputScheme == .quanpin || inputScheme == .nineKey || typesShuangpinLetters)))
    candidateTransitionAnimator.beginGlideStroke()
    setGlideLivePreview(nil)
  }

  /// 滑行途中在拐点或驻留键上形成音节锚定时的微脉冲与极轻触感反馈。
  func triggerGlideInflectionFeedback(at keyIndex: Int) {
    if nineKeyGlideArmed {
      if let digit = GlideTyping.nineKeyDigit(forIndex: keyIndex) {
        if let native = iosNativeNineKeyView, !native.isHidden {
          (native.digitButtons[digit] as? KeyboardKeyButton)?.pulseGlideAnchor()
        } else if let button = nineKeyGridKeys.first(where: { $0.digit == digit })?.button as? KeyboardKeyButton {
          button.pulseGlideAnchor()
        }
      }
    } else if glideLetterKeys.indices.contains(keyIndex),
              let button = glideLetterKeys[keyIndex] as? KeyboardKeyButton {
      button.pulseGlideAnchor()
    }
    if hapticsEnabled {
      let profile = hapticProfile
      if !hapticsEngine.play(profile: profile, event: .glideInflection) {
        triggerFallbackImpact(profile: profile, overrideIntensity: profile.usesCoreHaptics ? CGFloat(max(0.15, profile.effectiveIntensity * 0.44)) : nil)
      }
    }
  }

  /// 停止继续发起新的实时预览解码，并立即作废队列中尚未执行的旧只读预览让位于抬手提交；
  /// 保留当前已显示的预览候选词，等待异步抬手解码结果在同一帧平滑接管候选栏。
  func freezeGlideLivePreview() {
    glideLivePreviewCoalescer.reset()
    session.cancelPendingGlidePreviews()
    glideLivePreviewCanQuerySession = false
  }

  /// 仅清空实时预览态而不立即触发空候选重绘，供抬手解码成功紧接着调用 `render(snapshot)` 同帧无缝接管，避免闪回或重复播动画。
  func clearGlideLivePreviewState() {
    glideLivePreviewCoalescer.reset()
    session.cancelPendingGlidePreviews()
    glideLivePreviewCanQuerySession = false
    activeGlideLivePreview = nil
  }

  func stopGlideLivePreview() {
    let hadPreview = activeGlideLivePreview != nil
    clearGlideLivePreviewState()
    if hadPreview {
      renderCandidateStrip()
    }
  }

  /// 滑行实时预览在正式候选栏中展示的词块列表：优先展示候选词（至多一页 `candidatePageSize` 个），尚无候选时回退显示当前读音。
  var activeGlidePreviewWords: [String] {
    guard let preview = activeGlideLivePreview, !preview.isEmpty else { return [] }
    if !preview.candidates.isEmpty {
      return Array(preview.candidates.prefix(candidatePageSize))
    }
    return preview.reading.isEmpty ? [] : [preview.reading]
  }

  /// 更新滑行实时预览并直接渲染到正式候选栏词块，同步隐藏工具栏避免透明底板叠画。
  func setGlideLivePreview(_ preview: MetasequoiaGlidePreview?) {
    let normalized = preview.flatMap { $0.isEmpty ? nil : $0 }
    guard activeGlideLivePreview != normalized else { return }
    activeGlideLivePreview = normalized
    renderCandidateStrip()
  }

  /// 统一裁决顶栏（工具栏与候选/读音区）的互斥可见性，并在模式切换时施加与 Y 键盘对齐的双向过渡动效。
  func syncTopStripVisibility(previousStripSnapshot: CandidateStripSnapshot? = nil) {
    // 工具栏内容可以隐藏，但 iOS 键盘扩展不能在组字开始和结束时改变顶栏高度；否则 UIKit 会重排键盘，表现为键盘抖动，严重时还会重新选择输入法。
    topStripModeTransitionController.syncMode(
      showsCandidates: stripShowsCandidates,
      toolbarRowHidden: toolbarRowHidden,
      container: compositionContainer,
      shortcutBar: shortcutBar,
      readingRow: readingRow,
      candidateContent: candidateContent,
      candidateScrollView: candidateScrollView,
      previousStripSnapshot: previousStripSnapshot,
      style: candidateTransitionStyle
    )
  }

  private func nineKeyLivePreviewStillBelongsTo(
    _ origin: (document: UUID?, epoch: UInt64, credential: Bool), document: UUID?
  ) -> Bool {
    isChineseMode && inputScheme == .nineKey && inputDeliveryEpoch == origin.epoch
      && document != nil && document == origin.document && !origin.credential && !isCredentialField
  }

  func discardNineKeyLivePreviewAfterEditorChange(document: UUID?) {
    guard let origin = nineKeyGlideStartEditor,
          !nineKeyLivePreviewStillBelongsTo(origin, document: document) else { return }
    stopGlideLivePreview()
  }

  /// 节流并自适应合并的滑行实时预览：
  /// - 由 GlideLivePreviewPolicy 按布局和上轮耗时计算间隔，在途期间仅保留最新一帧轨迹；
  /// - 一轮预览完成后自动消费期间合并的最新轨迹，抬手时立即作废所有排队旧预览让位于提交。
  func scheduleGlideLivePreview(samples: [GlideTyping.Sample], frames: [CGRect], pathLength: CGFloat? = nil) {
    guard glideActive, glideTypingArmed, frames.count == GlideTyping.letters.count,
          !samples.isEmpty else { return }
    let now = CACurrentMediaTime()
    guard glideLivePreviewCoalescer.submitOrCoalesce(
      samples: samples,
      frames: frames,
      pathLength: pathLength,
      now: now
    ) else { return }

    // Check accepted previews, not every touch sample; non-nine-key gestures have no owner here.
    let startEditor = nineKeyGlideStartEditor
    if let startEditor, !nineKeyLivePreviewStillBelongsTo(
         startEditor, document: KeyboardHostContext.documentIdentifier(for: textDocumentProxy)
       ) {
      stopGlideLivePreview()
      return
    }
    let generation = glideLivePreviewCoalescer.generation
    let canQuerySession = glideLivePreviewCanQuerySession && !hasPendingAsynchronousInput
    let landscape = isLandscape
    let semicolonFrame = typesShuangpinLetters ? currentKeyLayout?.semicolon : nil

    let completePreview: (MetasequoiaGlidePreview?) -> Void = { [weak self] preview in
      guard let self else { return }
      guard self.glideActive, self.glideLivePreviewCoalescer.generation == generation else {
        self.glideLivePreviewCoalescer.noteStaleDrop()
        return
      }
      if let startEditor, !self.nineKeyLivePreviewStillBelongsTo(
           startEditor, document: KeyboardHostContext.documentIdentifier(for: self.textDocumentProxy)
         ) {
        self.glideLivePreviewCoalescer.noteStaleDrop()
        self.stopGlideLivePreview()
        return
      }
      let now = CACurrentMediaTime()
      let trailing = self.glideLivePreviewCoalescer.finishInFlight(
        generation: generation,
        now: now
      )
      if let preview, !preview.isEmpty {
        self.setGlideLivePreview(preview)
        self.glideLivePreviewCoalescer.notePreviewRendered(
          primary: preview.candidates.first,
          now: now
        )
      }
      if let trailing {
        self.scheduleGlideLivePreview(
          samples: trailing.samples,
          frames: trailing.frames,
          pathLength: trailing.pathLength
        )
      }
    }

    #if GLIDE_ENGINE_LINKED
    // GlideBeam 仅面向中文 26 键全拼；双拼、纯英文与九键拖动走下方只读 `session.previewGlideAsync` 快速预览档。
    if GlideEnginePreference.shouldUseGlideBeam(
      isChineseMode: isChineseMode,
      inputScheme: inputScheme,
      usesLetterGrid: usesLetterGrid,
      isInLocalMode: isInLocalMode
    ), GlideBeamEngine.shared.isReady {
      let expectedDocument = KeyboardHostContext.documentIdentifier(for: textDocumentProxy)
      let expectedEpoch = inputDeliveryEpoch
      let expectedScheme = inputScheme
      let expectedChinese = isChineseMode
      let expectedCredential = isCredentialField
      let calibratedFrames = glideBeamCalibratedFrames(from: frames)
      GlideBeamEngine.shared.decodeScoredReadingsAsync(
        samples: samples, letters: GlideTyping.letterCodes, frames: calibratedFrames, limit: 3
      ) { [weak self] scored in
        guard let self, self.glideActive, self.glideLivePreviewCoalescer.generation == generation else { return }
        let current = KeyboardHostContext.documentIdentifier(for: self.textDocumentProxy)
        guard self.inputDeliveryEpoch == expectedEpoch,
              self.inputScheme == expectedScheme,
              self.isChineseMode == expectedChinese,
              self.isCredentialField == expectedCredential,
              current == expectedDocument else {
          self.glideLivePreviewCoalescer.noteStaleDrop()
          self.stopGlideLivePreview()
          return
        }
        let readings = scored.map(\.reading)
        let scores = scored.map(\.score)
        guard let topReading = readings.first, !topReading.isEmpty else {
          completePreview(nil)
          return
        }
        if canQuerySession, let request = GlideTyping.request(
          frames: frames,
          samples: GlideTyping.downsampledPreservingGeometry(samples, frames: frames),
          bilingual: false,
          readings: readings,
          readingScores: scores,
          preview: true,
          landscape: landscape,
          posture: currentTouchPosture,
          layoutCache: self.glideLivePreviewCoalescer.layoutCache
        ) {
          self.session.previewGlideAsync(request, maxCandidates: self.candidatePageSize) { preview in
            let currentAfterSession = KeyboardHostContext.documentIdentifier(for: self.textDocumentProxy)
            guard self.inputDeliveryEpoch == expectedEpoch,
                  self.inputScheme == expectedScheme,
                  self.isChineseMode == expectedChinese,
                  self.isCredentialField == expectedCredential,
                  currentAfterSession == expectedDocument else {
              self.glideLivePreviewCoalescer.noteStaleDrop()
              self.stopGlideLivePreview()
              return
            }
            if let preview, !preview.isEmpty {
              completePreview(preview)
            } else {
              completePreview(MetasequoiaGlidePreview(reading: topReading, candidates: Array(readings.prefix(3))))
            }
          }
        } else {
          completePreview(MetasequoiaGlidePreview(reading: topReading, candidates: Array(readings.prefix(3))))
        }
      }
      return
    }
    #endif

    // 拖动中的实时预览走只读 `"preview": true` 快速档（26 键预览不跑全词库双语扫描，九键紧凑 8×8 英文缓存 <0.5ms 可同步开启双语预览）。
    if canQuerySession, let request = GlideTyping.request(
      frames: frames,
      samples: GlideTyping.downsampledPreservingGeometry(samples, frames: frames),
      bilingual: inputScheme == .nineKey && bilingualGlideEnabled,
      preview: true,
      englishOnly: !isChineseMode,
      semicolon: semicolonFrame,
      landscape: landscape,
      posture: currentTouchPosture,
      turnArcTrial: shouldRequestTurnArcTrial(readings: []),
      layoutCache: glideLivePreviewCoalescer.layoutCache
    ) {
      session.previewGlideAsync(request, maxCandidates: candidatePageSize) { preview in
        completePreview(preview)
      }
      return
    }

    _ = glideLivePreviewCoalescer.finishInFlight(generation: generation, now: now)
    let keyPath = GlideLivePreviewPolicy.keyPathPreview(samples: samples, frames: frames)
    if !keyPath.isEmpty {
      setGlideLivePreview(MetasequoiaGlidePreview(reading: keyPath, candidates: []))
    }
  }

  /// 两种根手势各自结束，不清掉另一种手势仍持有的按键抑制。
  func updateKeyHitSuppression() {
    (keyboardRoot as? KeyAreaStackView)?.suppressesKeyHits = glideActive || cursorSwipeActive
  }

  func clearPostGlideBounceGuard() {
    postGlideBounceGuard = nil
    postGlideEndButton = nil
  }

  /// 记录滑行抬手收尾键防抖守卫，用于吸收拇指离屏瞬间的同末键微弹重触。
  func recordPostGlideBounceGuard(
    samples: [GlideTyping.Sample],
    frames: [CGRect],
    endedAtUptime: TimeInterval
  ) {
    guard let bounceGuard = GlideTyping.PostGlideEndKeyBounceGuard.make(
      samples: samples,
      frames: frames,
      endedAtUptime: endedAtUptime
    ) else {
      clearPostGlideBounceGuard()
      return
    }
    postGlideBounceGuard = bounceGuard
    if let digit = bounceGuard.endNineKeyDigit {
      if let native = iosNativeNineKeyView, !native.isHidden {
        postGlideEndButton = native.digitButtons[digit]
      } else {
        postGlideEndButton = nineKeyGridKeys.first(where: { $0.digit == digit })?.button
      }
    } else if let letter = bounceGuard.endLetter,
              let ch = letter.first,
              let idx = GlideTyping.letters.firstIndex(of: ch),
              glideLetterKeys.indices.contains(idx) {
      postGlideEndButton = glideLetterKeys[idx] as? UIButton
    } else {
      postGlideEndButton = nil
    }
  }

  func shouldSuppressPostGlideNineKeyTap(
    digit: Int,
    detail: (point: CGPoint, isRealTouch: Bool, uptime: TimeInterval)?,
    releaseUptime: TimeInterval = ProcessInfo.processInfo.systemUptime
  ) -> Bool {
    guard let bounceGuard = postGlideBounceGuard else { return false }
    if bounceGuard.shouldSuppressNineKeyDigitTap(
      digit: digit,
      isRealTouch: detail?.isRealTouch ?? false,
      touchDownUptime: detail?.uptime,
      releaseUptime: releaseUptime
    ) {
      return true
    }
    clearPostGlideBounceGuard()
    return false
  }

  func shouldSuppressPostGlideLetterTap(
    text: String,
    detail: (point: CGPoint, isRealTouch: Bool, uptime: TimeInterval)?,
    releaseUptime: TimeInterval = ProcessInfo.processInfo.systemUptime
  ) -> Bool {
    guard let bounceGuard = postGlideBounceGuard else { return false }
    if bounceGuard.shouldSuppressLetterTap(
      letter: text,
      isRealTouch: detail?.isRealTouch ?? false,
      touchDownPoint: detail?.point,
      touchDownUptime: detail?.uptime,
      releaseUptime: releaseUptime
    ) {
      return true
    }
    clearPostGlideBounceGuard()
    return false
  }

  func shouldSuppressPostGlideTouchDownFeedback(
    for sender: UIButton,
    uptime: TimeInterval = ProcessInfo.processInfo.systemUptime
  ) -> Bool {
    guard let bounceGuard = postGlideBounceGuard,
          let endButton = postGlideEndButton,
          sender === endButton else {
      return false
    }
    return bounceGuard.shouldSuppressTouchDownFeedback(at: uptime)
  }

  var cursorSwipeAllowed: Bool {
    cursorSwipeEnabled && !cursorSwipeHadMultipleTouches && !hasComposition && !isInLocalMode && !replyKeyboardShown
      && !glideTypingArmed && !glideActive
      // 假名网格的横滑是选假名，所以假名九键的字母层不挂横滑光标；它的数字九宫格和 #+= 页与别的键面一样可以。
      && !(isChineseMode && inputScheme == .japaneseNineKey && !showsSymbols)
  }

  func cancelCursorSwipeIfDocumentChanged() {
    if cursorSwipeActive && KeyboardHostContext.documentIdentifier(for: textDocumentProxy) != cursorSwipeDocument {
      endKeyboardCursorSwipe()
    }
  }

  /// 步进器失去文档或自行取消时，同时终止识别序列，旧的 changed 不能重新启动光标移动。
  func endKeyboardCursorSwipe(cancelGesture: Bool = true) {
    if cursorSwipeActive {
      cursorMovement.cancel()
      updateSpaceKeyTitle()
    }
    cursorSwipeActive = false
    cursorSwipeDocument = nil
    updateKeyHitSuppression()
    if cancelGesture && (keyboardCursorPan.state == .began || keyboardCursorPan.state == .changed) {
      let enabled = keyboardCursorPan.isEnabled
      keyboardCursorPan.isEnabled = false
      keyboardCursorPan.isEnabled = enabled
    }
  }

  @objc func handleKeyboardCursorPan(_ pan: UIPanGestureRecognizer) {
    switch pan.state {
    case .began:
      guard cursorSwipeAllowed, !cursorMovement.isActive,
            let document = KeyboardHostContext.documentIdentifier(for: textDocumentProxy) else {
        endKeyboardCursorSwipe()
        return
      }
      cursorSwipeActive = true
      cursorSwipeDocument = document
    case .changed:
      guard cursorSwipeActive else { return }
    case .ended, .cancelled, .failed:
      endKeyboardCursorSwipe(cancelGesture: false)
      return
    default: return
    }
    let translation = pan.translation(in: view)
    handleSpaceCursorMovement(pan.state, at: translation.x, verticalPosition: translation.y,
                              velocity: pan.velocity(in: view).x, space: nil)
    if cursorMovement.isActive { updateKeyHitSuppression() }
    else { endKeyboardCursorSwipe() }
  }


  /// 为 GlideBeam 外部引擎叠加当前姿态（竖屏/横屏）学到的个人键心偏移：
  /// 优先采用 Rust `GlideKeyCalibrator` 学到的滑行专用偏移（与内置滑行引擎完全同源），尚未起效时退回点按 `touchOffsetTrainer` 补偿，并限幅在 ±0.35 键宽/键高内避免过偏。
  func glideBeamCalibratedFrames(from frames: [CGRect]) -> [CGRect] {
    guard adaptiveTouchOffsetEnabled, !isCredentialField, !isVoiceOverRunning(),
          frames.count == GlideTyping.letters.count,
          !GlideTyping.isNineKeyFrames(frames) else {
      return frames
    }
    let landscape = isLandscape
    let posture = currentTouchPosture
    let rustGlideOffsets = session.cachedGlideCalibrationOffsets(landscape: landscape)
    return frames.enumerated().map { index, frame in
      let maxDX = frame.width * 0.35
      let maxDY = frame.height * 0.35
      let dx: CGFloat
      let dy: CGFloat
      if let rustGlideOffsets, index < rustGlideOffsets.count {
        let g = rustGlideOffsets[index]
        let gDX = CGFloat(g.dx) * frame.width
        let gDY = CGFloat(g.dy) * frame.height
        if abs(gDX) > 0.01 || abs(gDY) > 0.01 {
          dx = min(max(gDX, -maxDX), maxDX)
          dy = min(max(gDY, -maxDY), maxDY)
        } else {
          let key = String(GlideTyping.letters[index])
          let tapBias = touchOffsetTrainer.offset(forKey: key, keyFrame: frame, posture: posture)
          dx = min(max(tapBias.dx, -maxDX), maxDX)
          dy = min(max(tapBias.dy, -maxDY), maxDY)
        }
      } else {
        let key = String(GlideTyping.letters[index])
        let tapBias = touchOffsetTrainer.offset(forKey: key, keyFrame: frame, posture: posture)
        dx = min(max(tapBias.dx, -maxDX), maxDX)
        dy = min(max(tapBias.dy, -maxDY), maxDY)
      }
      guard abs(dx) > 0.01 || abs(dy) > 0.01 else { return frame }
      return frame.offsetBy(dx: dx, dy: dy)
    }
  }

  /// 供测试读取当前会话在指定姿态下由 Rust 导出的 26 键滑行校准偏移。
  func currentGlideCalibrationOffsets(landscape: Bool) -> [MetasequoiaInputSessionBridge.GlideCalibrationOffset]? {
    session.glideCalibrationOffsets(landscape: landscape)
  }

  /// 首帧提交回调专用：统一上下文校验通过后，仅本笔未变成新笔时补采堆统计，不重复查文档。
  func glideFirstFrameHeapMemory(
    expectedStrokeId: UInt64,
    document: UUID
  ) -> GlidePerformanceTimelineRecorder.HeapMemoryMb? {
    guard glideGesture.strokeId == expectedStrokeId else { return nil }
    return GlidePerformanceTimelineRecorder.heapMemoryMb(
      isTimelineEnabled: true,
      isSensitiveContext: false,
      document: document,
      expectedDocument: document
    )
  }

  /// 抬手：把这一笔交给 Engine，回应像轻点字母键那样渲染。Engine 不处理（方案或模式不对、解不出音节）时丢掉这一笔，一个键也不输入。
  func typeGlide(_ samples: [GlideTyping.Sample], frames: [CGRect]) {
    synchronizeInputSchemePreference()
    var discardedOldEditor = false
    if nineKeyGlideArmed {
      let document = KeyboardHostContext.documentIdentifier(for: textDocumentProxy)
      if let previous = asynchronousInputDocument ?? inputContext.documentIdentifier, previous != document {
        discardNineKeyCompositionFromAnotherEditor(document: document)
        discardedOldEditor = true
      }
      asynchronousInputDocument = document
    }
    if !hasComposition && !discardedOldEditor { syncSurroundingContext() }
    if !isChineseMode {
      typeEnglishGlide(samples, frames: frames)
      return
    }
    #if GLIDE_ENGINE_LINKED
    // GlideBeam 仅面向中文 26 键全拼；双拼与九键滑行直接交给 Rust 内置解码器。
    if GlideEnginePreference.shouldUseGlideBeam(
      isChineseMode: isChineseMode,
      inputScheme: inputScheme,
      usesLetterGrid: usesLetterGrid,
      isInLocalMode: isInLocalMode
    ) {
      if GlideBeamEngine.shared.isReady {
        let calibratedFrames = glideBeamCalibratedFrames(from: frames)
        if asynchronousInputEnabled {
          decodeGlideWithGlideBeamAsync(samples, frames: frames, calibratedFrames: calibratedFrames)
          return
        }
        let scored = GlideBeamEngine.shared.decodeScoredReadings(
          samples: samples, letters: GlideTyping.letterCodes, frames: calibratedFrames, limit: 5)
        fallbackGlideToSession(
          samples,
          frames: frames,
          readings: scored.map(\.reading),
          readingScores: scored.map(\.score),
          enginePath: "glidebeam_sync")
        return
      }
      GlideBeamEngine.shared.prepare()
    }
    #endif
    fallbackGlideToSession(samples, frames: frames)
  }

  func fallbackGlideToSession(
    _ samples: [GlideTyping.Sample],
    frames: [CGRect],
    readings: [String] = [],
    readingScores: [Double] = [],
    enginePath: String = "builtin",
    timelineHandoff: GlidePerformanceTimelineRecorder.StrokeMemoryHandoff? = nil
  ) {
    // 抬手进入会话入口的第一件事：取出本笔起手内存基线并记录入口 footprint；
    // 异步 GlideBeam 用抬手时捕获的 handoff，避免旧回调串到新一笔的基线。
    let timelineStrokeId: UInt64?
    let pendingMemoryStart: GlidePerformanceTimelineRecorder.StrokeMemoryStart?
    if let timelineHandoff {
      timelineStrokeId = timelineHandoff.strokeId
      pendingMemoryStart = timelineHandoff.start
    } else {
      timelineStrokeId = glideGesture.strokeId
      pendingMemoryStart = glideTimelineMemory.takeStart(matchingStrokeId: timelineStrokeId)
    }
    let perfTimelineEnabled = GlidePerformanceTimelineRecorder.shared.isEnabled
    let perfDocument = KeyboardHostContext.documentIdentifier(for: textDocumentProxy)
    let perfSensitive = isCredentialField || !privacyGate.allows(.diagnosticLog) || perfDocument == nil
    let perfStartFootprintMb = GlidePerformanceTimelineRecorder.startFootprintMb(
      start: pendingMemoryStart,
      isTimelineEnabled: perfTimelineEnabled,
      isSensitiveContext: perfSensitive,
      document: perfDocument,
      epoch: inputDeliveryEpoch,
      strokeId: timelineStrokeId
    )
    let perfLiftFootprintMb = GlidePerformanceTimelineRecorder.liftFootprintMb(
      start: pendingMemoryStart,
      isTimelineEnabled: perfTimelineEnabled,
      isSensitiveContext: perfSensitive,
      document: perfDocument,
      epoch: inputDeliveryEpoch,
      strokeId: timelineStrokeId
    )
    // 120Hz/240Hz 高密轨迹先经保形保时序降采样再序列化过 FFI，原始采样仍完整交给下方轨迹录制。
    let wireSamples = GlideTyping.downsampledPreservingGeometry(samples, frames: frames)
    let semicolonFrame = typesShuangpinLetters ? currentKeyLayout?.semicolon : nil
    let digitsBefore = inputScheme == .nineKey ? currentNineKeyEditingText : ""
    let traceLandscape = isLandscape
    let traceStrokeId: UInt64? = (inputScheme == .nineKey && NineKeyGlideTraceRecorder.shared.isEnabled && !perfSensitive)
      ? NineKeyGlideTraceRecorder.shared.allocateStrokeId()
      : nil
    let traceStartedAt = CACurrentMediaTime()
    // 与触摸日志共用的会话内匿名笔号：识别器按下时分配，这里直接沿用，保证两份日志按笔配对。
    let diagStrokeId = timelineStrokeId ?? glideGesture.strokeId ?? GlideDiagnosticStrokeIds.shared.allocate()
    let diagCurve = glideGesture.startThresholdCurve.rawValue
    let diagScheme = inputScheme.rawValue
    let perfStrokeId: UInt64? = (perfTimelineEnabled && !perfSensitive)
      ? diagStrokeId
      : nil
    let perfGrid = inputScheme == .nineKey ? 9 : 26
    let perfSampleBucket = perfStrokeId != nil ? GlidePerformanceTimelineRecorder.sampleCountBucket(wireSamples.count) : nil
    let perfSequence = perfStrokeId != nil
      ? GlidePerformanceTimelineRecorder.shared.advanceStrokeSequence(grid: perfGrid)
      : nil
    let perfLiftAt = traceStartedAt
    // 本笔开始前的渲染调用令牌：交付期间发生的 render() 令牌必然更大，
    // 跳过渲染的笔（handled=false）因此不消费上一笔或普通打字残留的子阶段。
    let glideRenderTokenMark = RenderPhaseTimeline.callToken
    // 同一单调时钟（CACurrentMediaTime）的分段：按下 → 首次起滑反馈 → 抬手处理 → 请求就绪。
    let downToFeedbackMs = glideGesture.firstFeedbackAt.map { max(0, ($0 - glideGesture.downProcessedAt) * 1_000) }
    let feedbackToLiftMs = glideGesture.firstFeedbackAt.map { max(0, (glideGesture.liftProcessedAt - $0) * 1_000) }
    let liftProcessedAt = glideGesture.liftProcessedAt
    var requestReadyAt: CFTimeInterval = 0
    var requestTurnArcTrial = false
    var requestTailRecovery = false
    var asyncTiming: MetasequoiaInputSessionBridge.GlideExecutionTiming?
    let recordPerformanceTimeline: (String, Bool, CFTimeInterval, CFTimeInterval, CFTimeInterval, CFTimeInterval, CFTimeInterval, String?) -> Void = { [weak self] path, handled, enqueuedAt, engineStartedAt, engineFinishedAt, deliveredAt, renderFinishedAt, rejectReason in
      guard let self, let perfStrokeId, GlidePerformanceTimelineRecorder.shared.isEnabled else { return }
      let renderPhases = handled
        ? RenderPhaseTimeline.takePendingRecord(onOrAfter: glideRenderTokenMark)
        : nil
      // 无重叠分段：抬手处理 → 会话入口 → 请求就绪 → 入队，与 queue_wait/engine/main_hop/render
      // 首尾相接铺满“抬手到渲染返回”；旧 `lift_to_request_ms` 恰为前两段之和，仅保留回溯，
      // 与 `total_to_render_ms`（从会话入口起算）有重叠，不可相加。
      let liftToSessionMs: Double? = liftProcessedAt > 0
        ? max(0, (traceStartedAt - liftProcessedAt) * 1_000) : nil
      let requestBuildMs: Double? = requestReadyAt > 0
        ? max(0, (requestReadyAt - traceStartedAt) * 1_000) : nil
      let buildToEnqueueMs: Double? = requestReadyAt > 0
        ? max(0, (enqueuedAt - requestReadyAt) * 1_000) : nil
      let entry = GlidePerformanceTimelineRecorder.Entry(
        strokeId: perfStrokeId,
        grid: perfGrid,
        deliveryPath: path,
        handled: handled,
        liftToEnqueueMs: max(0, (enqueuedAt - perfLiftAt) * 1_000),
        queueWaitMs: max(0, (engineStartedAt - enqueuedAt) * 1_000),
        engineMs: max(0, (engineFinishedAt - engineStartedAt) * 1_000),
        mainHopMs: max(0, (deliveredAt - engineFinishedAt) * 1_000),
        renderMs: max(0, (renderFinishedAt - deliveredAt) * 1_000),
        firstFrameProxyMs: nil,
        totalToRenderMs: max(0, (renderFinishedAt - perfLiftAt) * 1_000),
        renderPhases: renderPhases,
        sampleCountBucket: perfSampleBucket,
        strokeIndex: perfSequence?.strokeIndex,
        strokesSinceGridChange: perfSequence?.strokesSinceGridChange,
        enginePhaseFFIMs: asyncTiming?.phases?.ffiMs,
        enginePhaseDecodeMs: asyncTiming?.phases?.decodeMs,
        enginePhaseSnapshotMs: asyncTiming?.phases?.snapshotMs,
        enginePageFaults: asyncTiming?.phases?.pageFaults,
        enginePath: enginePath,
        rejectReason: rejectReason,
        build: GlideDiagnosticMeta.build,
        scheme: diagScheme,
        curve: diagCurve,
        downToFeedbackMs: downToFeedbackMs,
        feedbackToLiftMs: feedbackToLiftMs,
        liftToRequestMs: requestReadyAt > 0 && liftProcessedAt > 0
          ? max(0, (requestReadyAt - liftProcessedAt) * 1_000) : nil,
        liftToSessionMs: liftToSessionMs,
        requestBuildMs: requestBuildMs,
        buildToEnqueueMs: buildToEnqueueMs,
        engineStages: asyncTiming?.stageProfile,
        turnArcTrial: requestTurnArcTrial,
        tailRecoveryRequested: requestTailRecovery,
        startFootprintMb: perfStartFootprintMb,
        liftFootprintMb: perfLiftFootprintMb
      )
      CATransaction.begin()
      CATransaction.setCompletionBlock { [weak self] in
        guard let self,
              GlidePerformanceTimelineRecorder.shared.isEnabled,
              let perfDocument,
              KeyboardHostContext.documentIdentifier(for: self.textDocumentProxy) == perfDocument,
              !self.isCredentialField,
              self.privacyGate.allows(.diagnosticLog) else { return }
        let proxyMs = max(0, (CACurrentMediaTime() - perfLiftAt) * 1_000)
        let memory = DiagnosticLog.MemorySample.current()
        let heapMemory = self.glideFirstFrameHeapMemory(
          expectedStrokeId: perfStrokeId,
          document: perfDocument
        )
        GlidePerformanceTimelineRecorder.shared.record(
          GlidePerformanceTimelineRecorder.Entry(
            strokeId: entry.strokeId,
            grid: entry.grid,
            deliveryPath: entry.deliveryPath,
            handled: entry.handled,
            liftToEnqueueMs: entry.liftToEnqueueMs,
            queueWaitMs: entry.queueWaitMs,
            engineMs: entry.engineMs,
            mainHopMs: entry.mainHopMs,
            renderMs: entry.renderMs,
            firstFrameProxyMs: proxyMs,
            totalToRenderMs: entry.totalToRenderMs,
            physFootprintMb: Double(memory.footprint) / 1_048_576.0,
            availableMemoryMb: memory.available > 0 ? Double(memory.available) / 1_048_576.0 : nil,
            renderPhases: entry.renderPhases,
            sampleCountBucket: entry.sampleCountBucket,
            strokeIndex: entry.strokeIndex,
            strokesSinceGridChange: entry.strokesSinceGridChange,
            enginePhaseFFIMs: entry.enginePhaseFFIMs,
            enginePhaseDecodeMs: entry.enginePhaseDecodeMs,
            enginePhaseSnapshotMs: entry.enginePhaseSnapshotMs,
            enginePageFaults: entry.enginePageFaults,
            enginePath: entry.enginePath,
            rejectReason: entry.rejectReason,
            build: entry.build,
            scheme: entry.scheme,
            curve: entry.curve,
            downToFeedbackMs: entry.downToFeedbackMs,
            feedbackToLiftMs: entry.feedbackToLiftMs,
            liftToRequestMs: entry.liftToRequestMs,
            liftToSessionMs: entry.liftToSessionMs,
            requestBuildMs: entry.requestBuildMs,
            buildToEnqueueMs: entry.buildToEnqueueMs,
            engineStages: entry.engineStages,
            turnArcTrial: entry.turnArcTrial,
            tailRecoveryRequested: entry.tailRecoveryRequested,
            startFootprintMb: entry.startFootprintMb,
            liftFootprintMb: entry.liftFootprintMb,
            heapInUseMb: heapMemory?.inUseMb,
            heapAllocatedMb: heapMemory?.allocatedMb
          ),
          isSensitiveContext: perfSensitive
        )
      }
      CATransaction.commit()
    }
    // 交付前的本地拒绝（未就绪 / 请求构建失败）：没有引擎计时，四个时刻取当前时刻，段耗时全为 0。
    let recordRejectedTimeline: (String) -> Void = { reason in
      let now = CACurrentMediaTime()
      recordPerformanceTimeline("sync", false, now, now, now, now, now, reason)
    }
    guard glideTypingArmed else {
      recordRejectedTimeline("not_armed")
      stopGlideLivePreview()
      return
    }
    let trialEligible = shouldRequestTurnArcTrial(readings: readings, enginePath: enginePath)
    let tailRecoveryEligible = shouldRequestTailRecovery(readings: readings, enginePath: enginePath)
    guard let request = GlideTyping.request(
      frames: frames,
      samples: wireSamples,
      bilingual: (inputScheme == .quanpin || inputScheme == .nineKey || typesShuangpinLetters) && bilingualGlideEnabled,
      readings: readings,
      readingScores: readingScores,
      semicolon: semicolonFrame,
      landscape: isLandscape,
      posture: currentTouchPosture,
      turnArcTrial: trialEligible,
      tailRecovery: tailRecoveryEligible) else {
      recordRejectedTimeline("request_build_failed")
      stopGlideLivePreview()
      return
    }
    requestTurnArcTrial = trialEligible
    requestTailRecovery = tailRecoveryEligible
    requestReadyAt = CACurrentMediaTime()
    let recordNineKeyGlideUndo: (MetasequoiaInputSnapshot, NineKeyGlideTraceRecorder.StageTiming?) -> Void = { [weak self] snapshot, stageTiming in
      guard let self else { return }
      if self.inputScheme == .nineKey {
        self.nineKeyLastGlideUndo = NineKeyGlideUndoRecord.make(
          digitsBefore: digitsBefore,
          editingTextAfter: snapshot.editingText
        )
      } else {
        self.nineKeyLastGlideUndo = nil
      }
      if self.inputScheme == .nineKey {
        self.activeNineKeyTraceStrokeId = NineKeyGlideTraceBridge.recordStroke(
          strokeId: traceStrokeId,
          frames: frames,
          samples: samples,
          landscape: traceLandscape,
          digitsBefore: digitsBefore,
          snapshot: snapshot,
          startedAt: traceStartedAt,
          stageTiming: stageTiming
        )
      }
    }
    if asynchronousInputEnabled {
      glideDecodeGeneration &+= 1
      let generation = glideDecodeGeneration
      let previewGeneration = glideLivePreviewCoalescer.generation
      let scopeNineKey = inputScheme == .nineKey
      let expectedDocument = KeyboardHostContext.documentIdentifier(for: textDocumentProxy)
      let expectedEpoch = inputDeliveryEpoch
      let expectedScheme = inputScheme
      let expectedChinese = isChineseMode
      let expectedCredential = isCredentialField
      let accepted = session.enqueueGlide(request, onTiming: { timing in
        asyncTiming = timing
      }) { [weak self] snapshot in
        guard let self else { return }
        let deliveredAt = CACurrentMediaTime()
        let makeStageTiming: (CFTimeInterval) -> NineKeyGlideTraceRecorder.StageTiming? = { finishedAt in
          guard let t = asyncTiming else { return nil }
          return NineKeyGlideTraceRecorder.StageTiming(
            queueWaitMs: max(0, (t.engineStartedAt - t.enqueuedAt) * 1_000),
            engineMs: max(0, (t.engineFinishedAt - t.engineStartedAt) * 1_000),
            mainHopMs: max(0, (deliveredAt - t.engineFinishedAt) * 1_000),
            renderMs: max(0, (finishedAt - deliveredAt) * 1_000)
          )
        }
        guard self.glideDecodeGeneration == generation else {
          // 新手势已取代本笔：补一行带原因的时间线，让异步乱序在日志里可配对。
          if let t = asyncTiming {
            recordPerformanceTimeline("async", false, t.enqueuedAt, t.engineStartedAt, t.engineFinishedAt, deliveredAt, deliveredAt, "superseded_by_newer_gesture")
          }
          return
        }
        let current = KeyboardHostContext.documentIdentifier(for: self.textDocumentProxy)
        guard self.inputDeliveryEpoch == expectedEpoch,
              self.inputScheme == expectedScheme,
              self.isChineseMode == expectedChinese,
              self.isCredentialField == expectedCredential,
              current == expectedDocument else {
          let reason = self.inputDeliveryEpoch != expectedEpoch ? "stale_epoch"
            : self.inputScheme != expectedScheme ? "scheme_changed"
            : self.isChineseMode != expectedChinese ? "mode_changed"
            : self.isCredentialField != expectedCredential ? "credential_field"
            : "document_changed"
          if let t = asyncTiming {
            recordPerformanceTimeline("async", false, t.enqueuedAt, t.engineStartedAt, t.engineFinishedAt, deliveredAt, deliveredAt, reason)
          }
          if scopeNineKey {
            self.discardNineKeyCompositionFromAnotherEditor(document: current)
          } else {
            self.stopGlideLivePreview()
          }
          return
        }
        // 上一笔的组字结果仍需交付，但第二笔已起滑时，只有第二笔可以清除自己的预览。
        let ownsPreview = self.glideLivePreviewCoalescer.generation == previewGeneration
        guard snapshot.isHandled else {
          _ = NineKeyGlideTraceBridge.recordStroke(
            strokeId: traceStrokeId, frames: frames, samples: samples, landscape: traceLandscape,
            digitsBefore: digitsBefore, snapshot: snapshot, startedAt: traceStartedAt,
            stageTiming: makeStageTiming(deliveredAt))
          if let t = asyncTiming {
            recordPerformanceTimeline("async", false, t.enqueuedAt, t.engineStartedAt, t.engineFinishedAt, deliveredAt, deliveredAt, "engine_unhandled")
          }
          if ownsPreview { self.stopGlideLivePreview() }
          return
        }
        if ownsPreview { self.clearGlideLivePreviewState() }
        if !snapshot.preedit.isEmpty { self.glideUndoTracker.markGlideDecoded() }
        self.render(snapshot, compositionOrigin: .glide)
        let renderFinishedAt = CACurrentMediaTime()
        recordNineKeyGlideUndo(snapshot, makeStageTiming(renderFinishedAt))
        if let t = asyncTiming {
          recordPerformanceTimeline("async", true, t.enqueuedAt, t.engineStartedAt, t.engineFinishedAt, deliveredAt, renderFinishedAt, nil)
        }
      }
      if accepted { return }
    }
    let syncEngineStartedAt = CACurrentMediaTime()
    let snapshot = session.glide(request)
    let syncEngineFinishedAt = CACurrentMediaTime()
    guard snapshot.isHandled else {
      let stageTiming = NineKeyGlideTraceRecorder.StageTiming(
        queueWaitMs: 0,
        engineMs: max(0, (syncEngineFinishedAt - syncEngineStartedAt) * 1_000),
        mainHopMs: 0,
        renderMs: 0
      )
      _ = NineKeyGlideTraceBridge.recordStroke(
        strokeId: traceStrokeId, frames: frames, samples: samples, landscape: traceLandscape,
        digitsBefore: digitsBefore, snapshot: snapshot, startedAt: traceStartedAt,
        stageTiming: stageTiming)
      recordPerformanceTimeline("sync", false, syncEngineStartedAt, syncEngineStartedAt, syncEngineFinishedAt, syncEngineFinishedAt, syncEngineFinishedAt, "engine_unhandled")
      stopGlideLivePreview()
      return
    }
    clearGlideLivePreviewState()
    if !snapshot.preedit.isEmpty { glideUndoTracker.markGlideDecoded() }
    render(snapshot, compositionOrigin: .glide)
    let syncRenderFinishedAt = CACurrentMediaTime()
    let syncStageTiming = NineKeyGlideTraceRecorder.StageTiming(
      queueWaitMs: 0,
      engineMs: max(0, (syncEngineFinishedAt - syncEngineStartedAt) * 1_000),
      mainHopMs: 0,
      renderMs: max(0, (syncRenderFinishedAt - syncEngineFinishedAt) * 1_000)
    )
    recordNineKeyGlideUndo(snapshot, syncStageTiming)
    recordPerformanceTimeline("sync", true, syncEngineStartedAt, syncEngineStartedAt, syncEngineFinishedAt, syncEngineFinishedAt, syncRenderFinishedAt, nil)
  }

  /// 纯英文 26 键滑行抬手解码：只读请求 Rust 676 桶双通道英文引擎，支持上文二元/三元语境重排、智能前置空格、句首/Shift 大小写、滑后一键退格整词撤销与候选栏备选词替换。
  func typeEnglishGlide(_ samples: [GlideTyping.Sample], frames: [CGRect]) {
    guard englishGlideArmed,
          let request = GlideTyping.request(
            frames: frames,
            samples: GlideTyping.downsampledPreservingGeometry(samples, frames: frames),
            preview: false,
            englishOnly: true,
            landscape: isLandscape,
            posture: currentTouchPosture) else {
      stopGlideLivePreview()
      return
    }
    syncSurroundingContext()
    if asynchronousInputEnabled {
      guard let document = KeyboardHostContext.documentIdentifier(for: textDocumentProxy) else {
        stopGlideLivePreview()
        return
      }
      // 同一输入框的抬手结果按输入线程顺序提交，只有过期的预览可以丢弃。
      let generation = glideDecodeGeneration
      let epoch = inputDeliveryEpoch
      let scheme = inputScheme
      let beganInCredentialField = isCredentialField
      let previewGeneration = glideLivePreviewCoalescer.generation
      session.previewGlideAsync(request, maxCandidates: candidatePageSize) { [weak self] preview in
        guard let self else { return }
        let ownsPreview = self.glideLivePreviewCoalescer.generation == previewGeneration
        guard self.glideDecodeGeneration == generation, self.inputDeliveryEpoch == epoch,
              !self.isChineseMode, self.inputScheme == scheme,
              self.isCredentialField == beganInCredentialField,
              KeyboardHostContext.documentIdentifier(for: self.textDocumentProxy) == document else {
          if ownsPreview { self.stopGlideLivePreview() }
          return
        }
        self.commitEnglishGlidePreview(preview, ownsPreview: ownsPreview)
      }
      return
    }
    commitEnglishGlidePreview(session.englishGlide(request, maxCandidates: candidatePageSize))
  }

  func applyEnglishGlideCasing(_ word: String, caseState: LetterCaseState) -> String {
    switch caseState {
    case .lowercase:
      return word
    case .shifted:
      guard let first = word.first else { return word }
      if first.isUppercase { return word }
      return first.uppercased() + word.dropFirst()
    case .capsLock:
      return word.uppercased()
    }
  }

  func commitEnglishGlidePreview(_ preview: MetasequoiaGlidePreview?, ownsPreview: Bool = true) {
    guard let preview, !preview.reading.isEmpty else {
      if ownsPreview { stopGlideLivePreview() }
      return
    }
    if ownsPreview { clearGlideLivePreviewState() }
    let caseState = letterCaseState
    let committedWord = applyEnglishGlideCasing(preview.reading, caseState: caseState)
    let alternatives: [String] = {
      var list: [String] = [committedWord]
      for candidate in preview.candidates {
        let cased = applyEnglishGlideCasing(candidate, caseState: caseState)
        if !cased.isEmpty && !list.contains(cased) {
          list.append(cased)
        }
      }
      return list
    }()
    let before = isCredentialField ? "" : (textDocumentProxy.documentContextBeforeInput ?? "")
    let needsLeadingSpace: Bool = {
      guard let lastScalar = before.unicodeScalars.last else { return false }
      return CharacterSet.alphanumerics.contains(lastScalar)
        || ".,!?;:)]}\"'".unicodeScalars.contains(lastScalar)
    }()
    let writtenText = (needsLeadingSpace ? " " : "") + committedWord
    insertDirectText(writtenText)
    if caseState == .shifted {
      consumeOneShotShiftAfterCharacter()
    }
    let document = KeyboardHostContext.documentIdentifier(for: textDocumentProxy)
    glideUndoTracker.markGlideDecoded()
    glideUndoTracker.recordCommittedIfFromGlide(
      text: writtenText,
      stillComposing: false,
      document: document,
      beforeCommitContext: isCredentialField ? nil : before)
    lastEnglishGlideWord = (committedWord, needsLeadingSpace, document)
    englishSuggestionPrefix = committedWord
    englishSuggestionDocument = document
    englishSuggestionCorrected = false
    if ownsPreview { updateCandidateStrip(preedit: "", candidates: alternatives) }
  }

  /// 点击纯英文滑行候选栏中的备选词，就地替换刚滑入的英文词，并保留单键 ⌫ 整词撤回能力。
  func useEnglishGlideCandidate(at index: Int) -> Bool {
    guard let tracked = lastEnglishGlideWord else { return false }
    lastEnglishGlideWord = nil
    guard !isCredentialField, let document = tracked.document,
          document == KeyboardHostContext.documentIdentifier(for: textDocumentProxy) else {
      glideUndoTracker.clearAll()
      updateCandidateStrip(preedit: "", candidates: [])
      return true
    }
    guard visibleCandidates.indices.contains(index),
          let before = textDocumentProxy.documentContextBeforeInput,
          before.hasSuffix(tracked.word) else {
      return false
    }
    let chosen = visibleCandidates[index]
    if chosen != tracked.word {
      for _ in 0..<tracked.word.count { deleteOwnBackward() }
      insertDirectText(chosen)
      // 备选词替换后继续保留滑后单键 ⌫ 整词撤回（含原本自动补入的前置空格）。
      let replacedText = (tracked.leadingSpace ? " " : "") + chosen
      glideUndoTracker.markGlideDecoded()
      glideUndoTracker.recordCommittedIfFromGlide(
        text: replacedText,
        stillComposing: false,
        document: tracked.document,
        beforeCommitContext: String(before.dropLast(tracked.word.count)))
    }
    updateCandidateStrip(preedit: "", candidates: [])
    return true
  }

  /// GlideBeam 异步多读音解码：在后台队列取 Top 5 读音候选及真实分数，一次性随轨迹提交到共享 `msime_client_glide` 会话入口。
  /// 由 Rust 引擎统一完成 `'` 续滑分隔、个人词频/上文重排、次优读音候选合并、中英混合竞争与无果无缝回退，绝不误清已有组字。
  #if GLIDE_ENGINE_LINKED
  func decodeGlideWithGlideBeamAsync(
    _ samples: [GlideTyping.Sample],
    frames: [CGRect],
    calibratedFrames: [CGRect]
  ) {
    guard glideTypingArmed else {
      stopGlideLivePreview()
      return
    }
    glideDecodeGeneration &+= 1
    let generation = glideDecodeGeneration
    let previewGeneration = glideLivePreviewCoalescer.generation
    let timelineStrokeId = glideGesture.strokeId
    let timelineHandoff = GlidePerformanceTimelineRecorder.StrokeMemoryHandoff(
      strokeId: timelineStrokeId,
      start: glideTimelineMemory.takeStart(matchingStrokeId: timelineStrokeId)
    )
    let expectedDocument = KeyboardHostContext.documentIdentifier(for: textDocumentProxy)
    let expectedEpoch = inputDeliveryEpoch
    let expectedScheme = inputScheme
    let expectedChinese = isChineseMode
    let expectedCredential = isCredentialField
    GlideBeamEngine.shared.decodeScoredReadingsAsync(
      samples: samples, letters: GlideTyping.letterCodes, frames: calibratedFrames, limit: 5
    ) { [weak self] scored in
      guard let self else { return }
      guard self.glideDecodeGeneration == generation, self.glideTypingArmed else {
        if self.glideLivePreviewCoalescer.generation == previewGeneration {
          self.stopGlideLivePreview()
        }
        return
      }
      let current = KeyboardHostContext.documentIdentifier(for: self.textDocumentProxy)
      guard self.inputDeliveryEpoch == expectedEpoch,
            self.inputScheme == expectedScheme,
            self.isChineseMode == expectedChinese,
            self.isCredentialField == expectedCredential,
            current == expectedDocument else {
        if self.glideLivePreviewCoalescer.generation == previewGeneration {
          self.stopGlideLivePreview()
        }
        return
      }
      self.fallbackGlideToSession(
        samples,
        frames: frames,
        readings: scored.map(\.reading),
        readingScores: scored.map(\.score),
        enginePath: "glidebeam_async",
        timelineHandoff: timelineHandoff)
    }
  }
  #endif

  /// 字母键此刻是不是 26 键双拼：中文模式、双拼方案、不画 14/18 键网格、不在本地模式。
  var typesShuangpinLetters: Bool { isChineseMode && usesShuangpin && !usesLetterGrid && !isInLocalMode }

  /// 字母键此刻是不是 26 键全拼：中文模式、全拼方案、不画 14/18 键网格、不在本地模式。
  var typesQuanpinLetters: Bool { isChineseMode && inputScheme == .quanpin && !usesLetterGrid && !isInLocalMode }
}
