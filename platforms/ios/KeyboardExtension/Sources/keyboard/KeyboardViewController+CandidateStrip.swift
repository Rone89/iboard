import SwiftUI
import CoreFoundation
import UIKit
import UIKit.UIGestureRecognizerSubclass

/// 候选条的槽位会换词。实体长按记下按下的一代，读屏操作按需绑定到展示的一代，
/// 注释或配色刷新并不改这一绑定。手势自己记录按下，避免 UIControl 的取消回调先清掉它。
final class CandidateStripGlossHold: UILongPressGestureRecognizer {
  struct Binding: Equatable {
    let epoch: UInt64
    let generation: UInt64?
    let identity: MetasequoiaCandidateIdentity?
    let word: String
    let spelling: String
    let source: Int
  }

  var currentBinding: (() -> Binding?)?
  var open: (() -> Bool)?
  private var pressedBinding: Binding?
  private var didCaptureTouch = false
  private var issuedBinding: Binding?
  private var issuedAction: UIAccessibilityCustomAction?

  // Drawn candidates don't read their identity or allocate actions unless a user interacts.
  func accessibilityActions() -> [UIAccessibilityCustomAction]? {
    guard let binding = currentBinding?() else {
      issuedBinding = nil
      issuedAction = nil
      return nil
    }
    if issuedBinding == binding, let issuedAction { return [issuedAction] }
    let action = UIAccessibilityCustomAction(name: "查看释义") { [weak self] _ in
      guard let self, currentBinding?() == binding else { return false }
      return open?() ?? false
    }
    issuedBinding = binding
    issuedAction = action
    return [action]
  }

  override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
    captureCandidateOnTouchBegin()
    super.touchesBegan(touches, with: event)
  }

  func captureCandidateOnTouchBegin() {
    guard !didCaptureTouch else { return }
    didCaptureTouch = true
    pressedBinding = currentBinding?()
  }

  override func reset() {
    super.reset()
    didCaptureTouch = false
    pressedBinding = nil
  }

  func acceptHeldCandidate() -> Bool {
    let pressed = pressedBinding
    pressedBinding = nil
    guard let pressed else { return false }
    return currentBinding?() == pressed
  }
}

/// 顶部候选条渲染、内联预编辑、读音栏与候选注释构建模块。
extension KeyboardViewController {
  func deleteOwnBackward() {
    showInlineComposition("")
    textDocumentProxy.deleteBackward()
    noteOwnEdit()
  }

  /// Bring the host's marked text in line with `text`; an empty `text` takes it out.
  func showInlineComposition(_ text: String) {
    guard let edit = InlineCompositionPolicy.edit(showing: inlineMarkedText, next: text) else { return }
    inlineMarkedText = text
    switch edit {
    case .mark(let marked):
      textDocumentProxy.setMarkedText(marked, selectedRange: NSRange(location: (marked as NSString).length, length: 0))
    case .clear:
      textDocumentProxy.setMarkedText("", selectedRange: NSRange(location: 0, length: 0))
      textDocumentProxy.unmarkText()
    }
    noteOwnEdit()
  }

  func render(_ snapshot: MetasequoiaInputSnapshot, source originalSource: TypingSource? = nil,
              appendingLiteral: String? = nil,
              compositionOrigin: GlideCompositionOriginTracker.Origin? = nil,
              glossResponseEpoch: UInt64? = nil,
              whileEditorIsCurrent: (() -> Bool)? = nil) {
    let previousPhaseTimeline = RenderPhaseTimeline.current
    // 渲染子阶段绑定本次调用：手势记录方按令牌筛选，未渲染的笔不会读到这里的残留。
    let renderCallToken = RenderPhaseTimeline.beginCall()
    RenderPhaseTimeline.current = GlidePerformanceTimelineRecorder.shared.isEnabled
      ? RenderPhaseTimeline(isRecording: true) : nil
    RenderPhaseTimeline.current?.begin(.stateUpdate)
    defer {
      RenderPhaseTimeline.setPendingRecord(RenderPhaseTimeline.current?.finish(), token: renderCallToken)
      RenderPhaseTimeline.current = previousPhaseTimeline
    }
    guard whileEditorIsCurrent?() ?? true else { return }
    // 若先前抬手保留的实时预览态尚未清掉（例如用户在异步解码落地前抢先敲了键），在此同帧清掉并直接交由本次快照的正式候选接管。
    if !glideActive, activeGlideLivePreview != nil {
      clearGlideLivePreviewState()
    }
    // 控制命令已产生更新快照时，之前异步按键的候选帧不能再覆盖选词、删除或模式切换后的状态。
    deferredInputSnapshot = nil
    candidateRevision &+= 1
    // 下面的 `updateCandidateStrip` 用这次快照的候选盖掉 1 键放进来的常用标点。
    nineKeyQuickSymbols = []
    nineKeyQuickSymbolIndex = 0
    let source = originalSource ?? typingSource
    // 看这次快照是否还在本地模式，不能看 `isInLocalMode`：它此刻还是上一个快照的值，刚从菜单打开模式时是 none，会把刚设好的触发字母清掉，候选栏标题就只剩字母、打字统计也不再记作本地模式。
    if localModeTrigger != nil && !snapshot.isInLocalMode {
      localModeTrigger = nil
      showsSymbols = false
    }
    currentLocalMode = snapshot.localMode
    // 样式在偏好改动后空闲重建时才变；变了就重画受影响的键面。
    if currentCornerQuotes != snapshot.cornerQuotes || currentHollowBrackets != snapshot.hollowBrackets
      || currentEnumerationCommaBackslash != snapshot.enumerationCommaBackslash
      || currentEnumerationCommaSlash != snapshot.enumerationCommaSlash {
      currentCornerQuotes = snapshot.cornerQuotes
      currentHollowBrackets = snapshot.hollowBrackets
      currentEnumerationCommaBackslash = snapshot.enumerationCommaBackslash
      currentEnumerationCommaSlash = snapshot.enumerationCommaSlash
      updateSymbolKeyFaces()
      if !symbolLayerKeys.isEmpty { updateSymbolLayerFaces() }
    }
    currentNineKeySpellings = snapshot.nineKeySpellings
    currentNineKeyPreedit = snapshot.preedit
    currentNineKeyEditingText = snapshot.editingText
    currentNineKeyReading = snapshot.nineKeyReading
    if snapshot.editingText.isEmpty
      || lastChosenNineKeySpelling?.spellings != snapshot.nineKeySpellings
      || lastChosenNineKeySpelling?.preedit != snapshot.preedit {
      lastChosenNineKeySpelling = nil
    }
    currentNineKeySingleCharacter = snapshot.nineKeySingleCharacter
    currentNineKeyStrokes = snapshot.nineKeyStrokes
    currentQuanpinLockedSpelling = snapshot.quanpinLockedSpelling
    currentQuanpinGlideSpellingActive = snapshot.isQuanpinGlideSpellingActive
    updateLetterCaseControls()
    let committingFromGlide = glideUndoTracker.hasActiveGlideComposition && snapshot.commitText != nil
    if snapshot.commitText != nil || appendingLiteral != nil {
      let commit = snapshot.commitText.map { source == .japanese || !snapshot.scriptConversion ? $0 : chineseOutput($0) } ?? ""
      let suffix = snapshot.commitCursorSuffix.map {
        (source == .japanese || !snapshot.scriptConversion ? $0 : chineseOutput($0)) + (appendingLiteral ?? "")
      }
      let writtenText = commit + (appendingLiteral ?? "")
      // 原组字和数字作为同一次文档替换提交；先撤标记再插数字会读到尚未更新的选区，数字可能跑到拼音前面。
      insertOwnText(writtenText, source: source,
                    replacingComposition: snapshot.commitText != nil, cursorSuffix: suffix,
                    continuesComposition: !snapshot.preedit.isEmpty,
                    whileEditorIsCurrent: whileEditorIsCurrent)
      guard whileEditorIsCurrent?() ?? true else { return }
      if snapshot.commitText != nil, let strokeId = activeNineKeyTraceStrokeId {
        activeNineKeyTraceStrokeId = nil
        NineKeyGlideTraceRecorder.shared.recordOutcome(strokeId: strokeId, action: "committed", word: writtenText)
      }
      if snapshot.commitText != nil {
        session.invalidateSurroundingContextCache()
      }
      if committingFromGlide {
        glideUndoTracker.markGlideDecoded()
        glideUndoTracker.recordCommittedIfFromGlide(
          text: writtenText,
          stillComposing: !snapshot.preedit.isEmpty,
          document: KeyboardHostContext.documentIdentifier(for: textDocumentProxy))
      }
      // 确认候选词上屏后不再记录回退重组字快照，按删除键直接删除输入框正文。
      chineseCommitUndo = nil
      if let engineCommit = snapshot.commitText, !engineCommit.isEmpty,
         snapshot.preedit.isEmpty, isChineseMode, source != .japanese {
        commitLearningUndo.record(
          committedWordInDocument: commit,
          trailingLiteral: appendingLiteral ?? "",
          engineCommittedText: engineCommit,
          document: KeyboardHostContext.documentIdentifier(for: textDocumentProxy),
          now: ProcessInfo.processInfo.systemUptime)
      } else if !snapshot.preedit.isEmpty {
        commitLearningUndo.clear()
      }
    }
    let wasComposing = renderedComposition
    let wasKoreanHanjaListOpen = koreanHanjaListOpen
    hasComposition = !snapshot.preedit.isEmpty
    if hasComposition || snapshot.commitText != nil {
      reconversionTarget = nil
    }
    if !hasComposition {
      if !committingFromGlide { glideUndoTracker.clearActiveGlideComposition() }
      glideOriginTracker.clear()
      nineKeyLastGlideUndo = nil
      if compositionOrigin != .glide, let strokeId = activeNineKeyTraceStrokeId {
        activeNineKeyTraceStrokeId = nil
        NineKeyGlideTraceRecorder.shared.recordOutcome(strokeId: strokeId, action: "cleared")
      }
      activeChineseRawKeys = ""
    } else {
      chineseCommitUndo = nil
      commitLearningUndo.clear()
      if isChineseMode {
        if inputScheme == .nineKey {
          let raw = snapshot.editingText.isEmpty ? snapshot.preedit : snapshot.editingText
          activeChineseRawKeys = String(raw.filter { $0 >= "2" && $0 <= "9" })
        } else if inputScheme == .quanpin {
          let raw = snapshot.editingText.isEmpty ? snapshot.preedit : snapshot.editingText
          activeChineseRawKeys = String(raw.lowercased().filter { $0 >= "a" && $0 <= "z" })
        } else {
          activeChineseRawKeys = ""
        }
      } else {
        activeChineseRawKeys = ""
      }
      let originText = snapshot.editingText.isEmpty ? snapshot.preedit : snapshot.editingText
      glideOriginTracker.reconcile(editingText: originText, newOrigin: compositionOrigin)
    }
    if isChineseMode && (inputScheme == .quanpin || inputScheme == .nineKey || typesShuangpinLetters) {
      activeEngineNextKeyWeights = snapshot.nextKeyWeights
    } else {
      activeEngineNextKeyWeights = nil
    }
    requiresCandidateSelection = snapshot.requiresCandidateSelection
    enginePrediction = snapshot.isPrediction
    if hasComposition != wasComposing { updateFourteenKeySeparator() }
    // 菜单与工具栏共用顶栏，组字时顶栏会变成候选条；菜单打开时到来的组字（手写或回复结果）会把菜单关掉。
    if hasComposition && morePicker != nil { closeKeyboardPicker() }
    strokeKeys?.setComposing(hasComposition)
    if !hasComposition || snapshot.commitText != nil { japaneseConversionIndex = nil }
    if inputScheme.isJapanese {
      updateSpaceKeyTitle()
      updateReturnKey()
    } else if hasComposition != wasComposing {
      // With inline preedit off nothing reaches the field, so textDidChange never fires; return switches to 确认 and the accent here, when a composition starts or ends (dc.html L2217).
      updateReturnKey()
    }
    if !hasComposition { applyLearningPreferences() }
    showDiagnostic(snapshot.diagnosticText)
    // 已选的那一段领在读音前面，与来源把 word_for_creating_word 拼在读音前面是同一件事。拼写以「拼音分词」作为标记文本写进编辑框；候选条只在全拼 14 键的读音行、已选的那一段和本地模式名里画它（`updatePreeditButton`）。
    // 全拼九键的 `preedit` 是数字、14 键的是组码字母，读音行显示 Engine 给的拼音读音（`ning'bai`；首选是英文词时是这个词的字母）；没有读音时才退回 `preedit`。
    let shownPreedit = !snapshot.nineKeyReading.isEmpty ? snapshot.nineKeyReading
      : inputScheme.isJapanese && !snapshot.reading.isEmpty ? snapshot.reading : snapshot.preedit
    let composing = snapshot.phrasePrefix + shownPreedit
    visiblePhrasePrefix = snapshot.phrasePrefix
    // The `editing_text` of an in-place scheme is the keys of what it composes, not a spelling with a caret to move.
    // 五笔 14 键的 `editing_text` 是各组的代表字母（QW QW 是 `qq`），不是用户打的码，读音行和拼写菜单都不显示它；它只用来给其余候选比对编码提示（`wubiCodeHint`）。
    let wubiGrid = typesWubiGrid
    visibleWubiGridKeys = wubiGrid ? snapshot.editingText : ""
    let spellingCaret = inputScheme.hasSpellingCaret && !wubiGrid
    visibleCaretSpelling = spellingCaret ? snapshot.editingTextWithCaret : nil
    let japaneseReading = inputScheme.isJapanese && !snapshot.reading.isEmpty ? snapshot.reading : nil
    // 九键与 26 键中文输入对齐苹果原生：将已输入的全部拼音以空格分词写入宿主输入框（`markedText`，如 `ms mo s`、`ni hao`），
    // 同时九键顶部候选拼音栏保留「最左侧已确认拼音气泡 + 右侧当前未确认音节候选」；
    // 14/18 键（自带独立读音行）维持关闭，英文、本地模式、日语与就地组字（韩语/注音/越南语）按原规则写入 `markedText`。
    let useSpaceSeparatedPinyin = isChineseMode
      && !isInLocalMode
      && !inputScheme.composesInPlace
      && !inputScheme.isJapanese
      && !inputScheme.drawsKeysAsGlyphs
    showInlineComposition(hasComposition && !suppressesInlineComposition
      ? InlineCompositionPolicy.markedText(
        inPlace: isChineseMode && inputScheme.composesInPlace, style: .pinyin,
        drawsKeysAsGlyphs: isChineseMode && inputScheme.drawsKeysAsGlyphs,
        spaceSeparatedSyllables: useSpaceSeparatedPinyin,
        phrasePrefix: snapshot.phrasePrefix, preedit: shownPreedit,
        editingText: snapshot.editingText, japaneseReading: japaneseReading)
      : "")
    visibleInputGeneration = snapshot.generation
    RenderPhaseTimeline.current?.begin(.candidateMerge)
    var visibleIndices = CandidateMarker.visibleIndices(sources: snapshot.candidateSources)
    visibleCandidateIdentities = visibleIndices.map {
      snapshot.candidateIdentities.indices.contains($0) ? snapshot.candidateIdentities[$0] : nil
    }
    func visibleValues<T>(_ values: [T]) -> [T] {
      visibleIndices.compactMap { values.indices.contains($0) ? values[$0] : nil }
    }
    var mergedCandidates = visibleValues(snapshot.candidates)
    var mergedCodes = visibleValues(snapshot.candidateCodes)
    var mergedGlosses = visibleValues(snapshot.candidateGlosses)
    var mergedAnnotations = visibleValues(snapshot.candidateAnnotations)
    var mergedSources = visibleValues(snapshot.candidateSources)
    var mergedFixedPositions = visibleValues(snapshot.candidateFixedPositions)
    var mergedHighlighted = visibleValues(snapshot.candidateHighlighted)
    var mergedConfident = visibleValues(snapshot.candidateConfidentCorrections)
    var mergedCorrected = visibleValues(snapshot.candidateCorrected)
    var lexiconOverrides: [Int: String] = [:]
    if hasComposition && !snapshot.isPrediction {
      let lexiconMatches = systemLexicon.matches(forInput: snapshot.editingText, preedit: shownPreedit)
      if !lexiconMatches.isEmpty {
        let insertBase = mergedCandidates.isEmpty ? 0 : 1
        var offset = 0
        for item in lexiconMatches where !mergedCandidates.contains(item) {
          let idx = insertBase + offset
          mergedCandidates.insert(item, at: idx)
          if !mergedCodes.isEmpty || idx <= mergedCodes.count {
            mergedCodes.insert("", at: min(idx, mergedCodes.count))
          }
          if !mergedGlosses.isEmpty || idx <= mergedGlosses.count {
            mergedGlosses.insert("", at: min(idx, mergedGlosses.count))
          }
          if !mergedAnnotations.isEmpty || idx <= mergedAnnotations.count {
            mergedAnnotations.insert("", at: min(idx, mergedAnnotations.count))
          }
          mergedSources.insert(0, at: min(idx, mergedSources.count))
          mergedFixedPositions.insert(0, at: min(idx, mergedFixedPositions.count))
          mergedHighlighted.insert(false, at: min(idx, mergedHighlighted.count))
          mergedConfident.insert(false, at: min(idx, mergedConfident.count))
          mergedCorrected.insert(false, at: min(idx, mergedCorrected.count))
          visibleIndices.insert(-1, at: min(idx, visibleIndices.count))
          visibleCandidateIdentities.insert(nil, at: min(idx, visibleCandidateIdentities.count))
          offset += 1
        }
        // 记录最终插入位置上的系统短语文本，点选时直接上屏并取消组字。
        for i in insertBase..<(insertBase + offset) {
          lexiconOverrides[i] = mergedCandidates[i]
        }
      }
    }
    visibleLexiconOverrides = lexiconOverrides
    RenderPhaseTimeline.current?.begin(.candidateStrip)
    updateCandidateStrip(
                         preedit: composing,
                         candidates: mergedCandidates,
                         candidateCodes: mergedCodes,
                         candidateGlosses: mergedGlosses,
                         candidateAnnotations: mergedAnnotations,
                         candidateSources: mergedSources,
                         candidateFixedPositions: mergedFixedPositions,
                         candidateHighlighted: mergedHighlighted,
                         candidateConfidentCorrections: mergedConfident,
                         candidateCorrected: mergedCorrected,
                         candidatePageCount: snapshot.candidatePageCount,
                         candidateEngineIndices: visibleIndices,
                         answeredByPinyinFallback: snapshot.answeredByPinyinFallback,
                         prediction: snapshot.isPrediction)
    // The Hanja list opens and closes while the syllable keeps composing, and Return chooses a Hanja only while it is open.
    if !inputScheme.isJapanese && koreanHanjaListOpen != wasKoreanHanjaListOpen { updateReturnKey() }
    let panelWasOpen = candidatePanel != nil
    RenderPhaseTimeline.current?.begin(.panelAnnotations)
    refreshCandidatePanelAnnotations()
    // `updateCandidateStrip -> renderCandidateStrip` 刚刚完成顶栏拼音条同步；仅当面板开闭状态或布局发生变化时才重刷顶栏拼音条。
    RenderPhaseTimeline.current?.begin(.spellingStrip)
    updateSpellingStrip(skipTopSpellingBarIfLayoutUnchanged: (candidatePanel != nil) == panelWasOpen)
    // Same-generation English metadata must not invalidate its own glosses or a pending
    // offline response for the configured language. Input renders still invalidate as before.
    RenderPhaseTimeline.current?.begin(.glosses)
    let keepsGlossRequest = glossResponseEpoch.map {
      $0 == candidateGlossEpoch && candidateGlossRequestedGeneration == snapshot.generation
    } ?? false
    // `snapshot.candidateGlosses` 已与本帧候选对齐，仅作废旧世代请求与旧的附加语言词典缓存。
    if !keepsGlossRequest { scheduleCandidateGlosses(panelAlreadyRefreshed: true, clearVisibleGlosses: false) }
    RenderPhaseTimeline.current?.begin(.onlineCandidates)
    if onlineCandidatesEnabled {
      onlineCandidates.refresh(allowed: hasFullAccess && hasComposition && !isInLocalMode)
    }
    RenderPhaseTimeline.current?.begin(.tail)
    if !hasComposition {
      releaseDeferredEngineCache()
      if wasComposing { synchronizeShuangpinLayoutPreference() }
    }
  }

  // A diagnostic means the key was handled but something behind it failed, so input keeps working
  // and the message is transient. It replaces the candidate strip, which is empty in exactly the
  // cases that produce one, and clears itself on the next key or after a few seconds.
  func showDiagnostic(_ diagnostic: String?) {
    diagnosticDismissTimer?.invalidate()
    diagnosticDismissTimer = nil
    visibleDiagnostic = diagnostic
    guard diagnostic != nil else { return }

    let timer = Timer(timeInterval: 4, repeats: false) { [weak self] _ in
      MainActor.assumeIsolated {
        guard let self else { return }
        self.visibleDiagnostic = nil
        self.diagnosticDismissTimer = nil
        self.renderCandidateStrip()
      }
    }
    RunLoop.main.add(timer, forMode: .common)
    diagnosticDismissTimer = timer
  }

  func chooseVisibleNineKeySpelling(at index: UInt) {
    if discardStaleNineKeyCompositionAtControlBoundary() { return }
    guard let idx = Int(exactly: index), currentNineKeySpellings.indices.contains(idx) else { return }
    let generation = visibleInputGeneration
    let preedit = currentNineKeyPreedit
    let previousSpellings = currentNineKeySpellings
    let chosen = previousSpellings[idx]
    session.flushPendingCharacters()
    flushDeferredInputSnapshot()
    // 点的是旧画面里的拼音，不能用刷新后的代次执行旧下标。
    guard generation == visibleInputGeneration, preedit == currentNineKeyPreedit,
          previousSpellings == currentNineKeySpellings else { return }
    nineKeyLastGlideUndo = nil
    let wasSingleDigit = NineKeySpellingCyclePolicy.isSingleUnlockedDigit(
      preedit: currentNineKeyPreedit,
      editingText: currentNineKeyEditingText,
      isBrowsing: lastChosenNineKeySpelling?.isBrowsing == true,
      browsingSingleDigit: lastChosenNineKeySpelling?.isSingleDigit)
    let snapshot: MetasequoiaInputSnapshot
    if let generation {
      snapshot = session.chooseNineKeySpelling(generation: generation, at: index)
    } else {
      snapshot = session.chooseNineKeySpelling(at: index)
    }
    if snapshot.isHandled {
      if inputScheme == .quanpin {
        lastChosenNineKeySpelling = nil
      } else {
        if let strokeId = activeNineKeyTraceStrokeId {
          NineKeyGlideTraceRecorder.shared.recordOutcome(
            strokeId: strokeId, action: "spelling", index: idx, spelling: chosen, preedit: snapshot.preedit)
        }
        let hasUnlockedDigits = snapshot.preedit.utf8.contains { (48...57).contains($0) }
        let firstDigitPartStartsWithChosen: Bool = {
          let lowered = chosen.lowercased()
          if snapshot.editingText.count == 1 && snapshot.preedit == lowered { return true }
          let firstDigitPart = snapshot.preedit
            .split(separator: "'")
            .first { $0.utf8.contains { (48...57).contains($0) } }
          return firstDigitPart?.hasPrefix(lowered) == true
        }()
        if snapshot.nineKeySpellings == previousSpellings
             || (NineKeySpellingCyclePolicy.isLetter(chosen)
               && snapshot.nineKeySpellings.contains(chosen)
               && (!hasUnlockedDigits || firstDigitPartStartsWithChosen)) {
          lastChosenNineKeySpelling = (chosen, snapshot.nineKeySpellings, snapshot.preedit, false, wasSingleDigit)
        } else {
          lastChosenNineKeySpelling = nil
        }
      }
    }
    render(snapshot)
  }

  /// 九键展开栏「选拼音」循环切换：调用方先排空待输入，再从当前列表计算下标。
  func browseVisibleNineKeySpelling(at index: UInt) -> Bool {
    if discardStaleNineKeyCompositionAtControlBoundary() { return false }
    let idx = Int(index)
    let chosen = currentNineKeySpellings.indices.contains(idx) ? currentNineKeySpellings[idx] : nil
    let previousSpellings = currentNineKeySpellings
    let wasSingleDigit = NineKeySpellingCyclePolicy.isSingleUnlockedDigit(
      preedit: currentNineKeyPreedit,
      editingText: currentNineKeyEditingText,
      isBrowsing: lastChosenNineKeySpelling?.isBrowsing == true,
      browsingSingleDigit: lastChosenNineKeySpelling?.isSingleDigit)
    let snapshot: MetasequoiaInputSnapshot
    if let generation = visibleInputGeneration {
      snapshot = session.browseNineKeySpelling(generation: generation, at: index)
    } else {
      snapshot = session.browseNineKeySpelling(at: index)
    }
    if snapshot.isHandled {
      if let strokeId = activeNineKeyTraceStrokeId {
        NineKeyGlideTraceRecorder.shared.recordOutcome(
          strokeId: strokeId, action: "spelling", index: idx, spelling: chosen, preedit: snapshot.preedit)
      }
      if let chosen, snapshot.nineKeySpellings == previousSpellings {
        lastChosenNineKeySpelling = (chosen, previousSpellings, snapshot.preedit, true, wasSingleDigit)
      } else {
        lastChosenNineKeySpelling = nil
      }
    }
    render(snapshot)
    return snapshot.isHandled
  }

  func updateCandidateStrip(preedit: String, candidates: [String],
                                    candidateCodes: [String] = [], candidateGlosses: [String] = [],
                                    candidateAnnotations: [String] = [], candidateSources: [Int] = [],
                                    candidateFixedPositions: [Int] = [], candidateHighlighted: [Bool] = [],
                                    candidateConfidentCorrections: [Bool] = [],
                                    candidateCorrected: [Bool] = [],
                                    candidatePageCount: Int = 0,
                                    candidateEngineIndices: [Int]? = nil,
                                    answeredByPinyinFallback: Bool = false, prediction: Bool = false) {
    // 光标前打到 `xxx@` 时邮箱后缀占候选条，排在英文建议之前，与 Android 一样；它们不是 Engine 的候选，不带编码、释义和来源。
    // 还在输入线程上算的英文建议不能再盖掉这次的内容。
    englishSuggestionStripGeneration &+= 1
    englishSuggestionPrefix = ""
    englishSuggestionDocument = nil
    englishSuggestionIsNextWord = false
    let email = emailSuffixesForStrip(preedit: preedit)
    visibleEmailSuffixes = email.suffixes
    visibleEmailSuffixDocument = email.document
    let showsEmailSuffixes = !email.suffixes.isEmpty
    let candidates = showsEmailSuffixes ? email.suffixes : candidates
    if visibleCandidates != candidates {
      candidateGlossRequestedGeneration = nil
    }
    let hasOnlineSourceChange = candidateSources != visibleCandidateSources && (
      candidateSources.contains(CandidateMarker.cloudSource)
      || candidateSources.contains(CandidateMarker.aiSource)
      || visibleCandidateSources.contains(CandidateMarker.cloudPendingSource)
      || visibleCandidateSources.contains(CandidateMarker.aiPendingSource)
    )
    pendingLateCandidateRefresh = !showsEmailSuffixes
      && !preedit.isEmpty
      && preedit == visiblePreedit
      && !visibleCandidates.isEmpty
      && !candidates.isEmpty
      && hasOnlineSourceChange
    visiblePreedit = preedit
    visibleCandidates = candidates
    visibleCandidateCodes = showsEmailSuffixes ? [] : candidateCodes
    visibleCandidateGlosses = showsEmailSuffixes ? [] : candidateGlosses
    visibleCandidateAnnotations = showsEmailSuffixes ? [] : candidateAnnotations
    visibleCandidateSources = showsEmailSuffixes ? [] : candidateSources
    visibleCandidateFixedPositions = showsEmailSuffixes ? [] : candidateFixedPositions
    visibleCandidateHighlighted = showsEmailSuffixes ? [] : candidateHighlighted
    visibleCandidateConfidentCorrections = showsEmailSuffixes ? [] : candidateConfidentCorrections
    visibleCandidateCorrected = showsEmailSuffixes ? [] : candidateCorrected
    if showsEmailSuffixes || candidates.isEmpty {
      visibleCandidateEngineIndices = []
    } else if let candidateEngineIndices, candidateEngineIndices.count == candidates.count {
      visibleCandidateEngineIndices = candidateEngineIndices
    } else if candidateSources.isEmpty && visibleCandidateEngineIndices.count == candidates.count {
      // 光标变化只重算邮箱后缀，保留当前 Engine 候选的索引映射。
    } else {
      visibleCandidateEngineIndices = Array(candidates.indices)
    }
    visibleCandidatePageCount = showsEmailSuffixes ? 0 : candidatePageCount
    visibleCandidatesAnsweredByPinyinFallback = showsEmailSuffixes ? false : answeredByPinyinFallback
    visibleCandidatesArePrediction = prediction && !showsEmailSuffixes && !candidates.isEmpty
    spaceHighlightedCandidateIndex = nil
    if spaceCandidateSwipe.isActive && activeStripCandidateCount < 2 {
      cancelSpaceCandidateSwipe(clearSelection: true)
    }
    requestCandidateTranslations()
    // Any new candidate list is a different composition or a different set of matches, so the page
    // it was showing no longer describes anything.
    // A horizontal offset belongs to the previous matches, just like the page index.
    // Cancel deceleration as well so it cannot hide the new leading candidate.
    // 仅当候选条先前可见且当前样式需要过渡残影时才捕获旧词块快照；首笔从工具栏切换或 `.none`/减弱动态效果时直接跳过。
    if stripShowsCandidates,
       CandidateStripTransitionAnimator.spec(
         for: candidateTransitionStyle,
         reduceMotion: UIAccessibility.isReduceMotionEnabled
       ) != nil {
      pendingPreviousStripSnapshot = candidateTransitionAnimator.captureStripSnapshot(
        buttons: candidateStrip.buttons,
        pill: candidateSelectionPill,
        selectedIndex: activeCandidateSelectionIndex,
        in: candidateScrollView
      )
    } else {
      pendingPreviousStripSnapshot = nil
    }
    if candidateScrollView.contentOffset != .zero {
      candidateScrollView.setContentOffset(.zero, animated: false)
    }
    if candidatePanel != nil { expandedStripKeptOffsets = nil }
    renderCandidateStrip()
    if candidatePanel != nil, !candidates.isEmpty {
      let keptOffsets: Set<Int>
      if nineKeyPanelUsesTopBarSpellings {
        keptOffsets = []
      } else {
        view.layoutIfNeeded()
        keptOffsets = visibleStripOffsetsForExpandedPanel()
      }
      expandedStripKeptOffsets = keptOffsets
      applyExpandedStripVisibility(keptOffsets: keptOffsets)
    }
  }

  /// 展开网格仍使用普通当前页；独立来源标注不包含固定位置图钉或原文后缀。
  func refreshDecorationWords() {
    let hasOverlay = candidateCanvasSkin?.banner?.candidate != nil
    let hosts: [CandidateCanvasHostView?] = [compositionContainer, candidatePanel]
    guard hasOverlay, visibleDiagnostic == nil else {
      for host in hosts where host?.decorationWords.isEmpty == false {
        host?.decorationWords = []
      }
      return
    }
    let previewWords = activeGlidePreviewWords
    let showsGlidePreview = !previewWords.isEmpty
    let page = showsGlidePreview
      ? previewWords
      : (!visibleEmailSuffixes.isEmpty
          ? visibleEmailSuffixes
          : (!nineKeyQuickSymbols.isEmpty ? nineKeyQuickSymbols : Array(visibleCandidates.prefix(candidatePageSize))))
    let activeQuickSymbolIndex = (!showsGlidePreview && visibleEmailSuffixes.isEmpty && !nineKeyQuickSymbols.isEmpty)
      ? (nineKeyQuickSymbols.indices.contains(nineKeyQuickSymbolIndex) ? nineKeyQuickSymbolIndex : 0)
      : nil
    let activeSpaceHighlightedIndex = (!showsGlidePreview && activeQuickSymbolIndex == nil)
      ? spaceHighlightedCandidateIndex.flatMap { page.indices.contains($0) ? $0 : nil }
      : nil
    let words: [ExternalCandidateSkin.Canvas.Word] = page.enumerated().map { index, text in
      if showsGlidePreview {
        return ExternalCandidateSkin.Canvas.Word(text: chineseOutput(text, source: -1), badge: "", highlighted: index == 0)
      }
      let source = visibleCandidateSources.indices.contains(index) ? visibleCandidateSources[index] : -1
      let badge = source == CandidateMarker.cloudSource ? "☁️" : source == CandidateMarker.aiSource ? "🤖" : ""
      let highlighted = activeQuickSymbolIndex.map { $0 == index }
        ?? activeSpaceHighlightedIndex.map { $0 == index }
        ?? japaneseConversionIndex.map { $0 == index }
        ?? (visibleCandidateHighlighted.indices.contains(index) && visibleCandidateHighlighted[index])
      return ExternalCandidateSkin.Canvas.Word(text: chineseOutput(text, source: source), badge: badge, highlighted: highlighted)
    }
    for host in hosts {
      host?.decorationWords = words
      host?.decorationFontFamilies = candidateFontFamilies
    }
  }

  func renderCandidateStrip() {
    isRenderingCandidateStrip = true
    defer { isRenderingCandidateStrip = false }
    RenderPhaseTimeline.current?.begin(.stripChrome)
    RenderPhaseTimeline.current?.begin(.chromeSnapshot)
    let previousStripSnapshot = pendingPreviousStripSnapshot
      ?? candidateTransitionAnimator.captureStripSnapshot(
        buttons: candidateStrip.buttons,
        pill: candidateSelectionPill,
        selectedIndex: activeCandidateSelectionIndex,
        in: candidateScrollView
      )
    pendingPreviousStripSnapshot = nil
    let isLateRefresh = pendingLateCandidateRefresh
    pendingLateCandidateRefresh = false
    let previewWords = activeGlidePreviewWords
    let showsGlidePreview = !previewWords.isEmpty
    let wasShowingCandidates = stripShowsCandidates
    let showsCandidates = showsGlidePreview || isInLocalMode || !visiblePreedit.isEmpty || !visibleCandidates.isEmpty || visibleDiagnostic != nil
    let stripBecameVisible = !wasShowingCandidates && showsCandidates
    let skin = activeSkin
    stripShowsCandidates = showsCandidates
    compositionContainer?.backgroundColor = currentStripBackground(skin)
    compositionContainer?.canvasVisible = showsCandidates && candidateCanvasActive
    RenderPhaseTimeline.current?.begin(.chromeTopbar)
    syncTopStripVisibility(previousStripSnapshot: previousStripSnapshot)
    var topRowHeightChanged = false
    var expandVisibilityChanged = false
    var diagnosticVisibilityChanged = false
    var preChipChromeChanged = false
    UIView.performWithoutAnimation {
      let hideExitLocal = showsGlidePreview || !isInLocalMode
      if exitLocalModeButton.isHidden != hideExitLocal {
        exitLocalModeButton.isHidden = hideExitLocal
        preChipChromeChanged = true
      }
      let hanjaWasHidden = hanjaButton.isHidden
      updateHanjaButton()
      if hanjaButton.isHidden != hanjaWasHidden { preChipChromeChanged = true }
      let preeditWasHidden = preeditButton.isHidden
      let preeditTitleBefore = preeditButton.configuration?.title
      updatePreeditButton()
      if preeditButton.isHidden != preeditWasHidden || preeditButton.configuration?.title != preeditTitleBefore {
        preChipChromeChanged = true
      }
      let scrollWasHidden = candidateScrollView.isHidden
      // 先同步原生九键顶栏拼音行显隐/高度、右侧展开控件与提示标签显隐，再按需将顶栏与候选行容器排到真实宽度，确保后续释义列宽与词块排版直接拿到最终视口宽度。
      topRowHeightChanged = updateNineKeyStripSpellingBar()
      if candidateScrollView.isHidden != scrollWasHidden { preChipChromeChanged = true }
      expandVisibilityChanged = syncExpandControlVisibility()
      let targetDiagnostic = showsGlidePreview ? nil : visibleDiagnostic
      if diagnosticLabel.text != targetDiagnostic {
        diagnosticLabel.text = targetDiagnostic
        diagnosticLabel.accessibilityLabel = targetDiagnostic.map { "提示：\($0)" }
      }
      let hideDiagnostic = showsGlidePreview || visibleDiagnostic == nil
      if diagnosticLabel.isHidden != hideDiagnostic {
        diagnosticLabel.isHidden = hideDiagnostic
        diagnosticVisibilityChanged = true
      }
      let needsPreChipContainerLayout = stripBecameVisible
        || topRowHeightChanged
        || expandVisibilityChanged
        || diagnosticVisibilityChanged
        || preChipChromeChanged
        || (compositionContainer.map { $0.bounds.width <= 0 } ?? false)
        || (candidateContent.map { $0.bounds.width <= 0 } ?? false)
      RenderPhaseTimeline.current?.begin(.chromeLayout)
      if showsCandidates, needsPreChipContainerLayout {
        var laidOutContainer = false
        if let container = compositionContainer {
          if container.bounds.width <= 0, let superview = container.superview, superview.bounds.width > 0 {
            superview.layoutIfNeeded()
          }
          if container.bounds.width > 0 {
            container.layoutIfNeeded()
            laidOutContainer = true
          }
        }
        if let content = candidateContent, content.bounds.width > 0, !laidOutContainer {
          content.layoutIfNeeded()
        }
      }
    }
    let containerChromeChanged = stripBecameVisible
      || topRowHeightChanged
      || expandVisibilityChanged
      || diagnosticVisibilityChanged
      || preChipChromeChanged
    // 邮箱后缀不分页：二十个全排在候选条上横向滚动，与 Android 一样。
    RenderPhaseTimeline.current?.begin(.chromeDecor)
    refreshDecorationWords()
    RenderPhaseTimeline.current?.begin(.stripChips)
    let page = showsGlidePreview
      ? previewWords
      : (!visibleEmailSuffixes.isEmpty
          ? visibleEmailSuffixes
          : (!nineKeyQuickSymbols.isEmpty ? nineKeyQuickSymbols : Array(visibleCandidates.prefix(candidatePageSize))))
    let activeQuickSymbolIndex = (!showsGlidePreview && visibleEmailSuffixes.isEmpty && !nineKeyQuickSymbols.isEmpty)
      ? (nineKeyQuickSymbols.indices.contains(nineKeyQuickSymbolIndex) ? nineKeyQuickSymbolIndex : 0)
      : nil
    let activeSpaceHighlightedIndex = (!showsGlidePreview && activeQuickSymbolIndex == nil)
      ? spaceHighlightedCandidateIndex.flatMap { page.indices.contains($0) ? $0 : nil }
      : nil
    let selectedOffset: Int? = page.isEmpty ? nil : (activeQuickSymbolIndex ?? activeSpaceHighlightedIndex ?? 0)
    if showsGlidePreview, candidateScrollView.contentOffset != .zero {
      candidateScrollView.setContentOffset(.zero, animated: false)
    }
    var missingPronunciations: [String] = []
    defer { if !showsGlidePreview, !missingPronunciations.isEmpty { requestCandidatePronunciations(missingPronunciations) } }
    var updatedAnyChip = false
    var visibilityChanged = false
    let sizingEnabled = bilingualGlideEnabled && glideTypingArmed
    let hasAlternatives = page.count > 1
    let stackSpacing = candidateStack.spacing
    UIView.performWithoutAnimation {
      while candidateStrip.buttons.count < page.count {
        let index = candidateStrip.buttons.count
        candidateStrip.add(makeCandidateButton(index: index))
        candidateButtonInputs.append(nil)
      }
      while candidateButtonInputs.count < candidateStrip.buttons.count { candidateButtonInputs.append(nil) }
      // 原生九键与 26 键全拼展开期间词块只隐藏不收起，规则同 `applyExpandedStripVisibility`。
      let preserveStripLayout = !showsGlidePreview && (nativeNineKeyPanelExpanded || quanpinTopSpellingPanelExpanded)
      for (offset, chip) in candidateStrip.buttons.enumerated() {
        let hidden = offset >= page.count || (!showsGlidePreview && (expandedStripKeptOffsets.map { !$0.contains(offset) } ?? false))
        if candidateStrip.setHidden(hidden, at: offset, preservingSpace: preserveStripLayout && offset < page.count) {
          visibilityChanged = true
        }
        guard offset < page.count else {
          candidateButtonInputs[offset] = nil
          continue
        }
        defer {
          CandidateStripSizing.apply(to: chip, word: page[offset], viewport: candidateScrollView,
                                     enabled: sizingEnabled, hasAlternatives: hasAlternatives,
                                     spacing: stackSpacing)
        }
        if showsGlidePreview {
          // 滑行实时预览直接复用正式候选栏词块样式与胶囊高亮；`source: -2` 用于区分预览态与抬手后的正式候选，确保交接后无障碍标签和注释完整更新。
          let inputs = CandidateButtonInputs(
            candidate: page[offset], hint: "", hintSpoken: nil, reading: nil, glosses: [], pronunciation: nil, markers: [],
            number: offset + 1, selected: offset == 0, converting: false, aiPlaceholder: false, source: -2, confidentCorrection: false,
            styleRevision: candidateButtonStyleRevision)
          if candidateButtonInputs[offset] != inputs {
            updateCandidateButton(chip, candidate: page[offset], hint: "", glosses: [], number: offset + 1, selected: offset == 0, converting: false, source: -1, skin: skin)
            chip.accessibilityLabel = "滑行预览候选 \(offset + 1)：\(page[offset])"
            candidateButtonInputs[offset] = inputs
            updatedAnyChip = true
          }
          continue
        }
        if !visibleEmailSuffixes.isEmpty {
          // 样式与英文建议的词块相同，只是读作邮箱后缀。
          let isSelectedEmail = (selectedOffset ?? 0) == offset
          let inputs = CandidateButtonInputs(
            candidate: page[offset], hint: "", hintSpoken: nil, reading: nil, glosses: [], pronunciation: nil, markers: [],
            number: offset + 1, selected: isSelectedEmail, converting: false, aiPlaceholder: false, source: -1, confidentCorrection: false,
            styleRevision: candidateButtonStyleRevision)
          if candidateButtonInputs[offset] != inputs {
            updateCandidateButton(chip, candidate: page[offset], hint: "", glosses: [], number: offset + 1, selected: isSelectedEmail, converting: false, source: -1, skin: skin)
            chip.accessibilityLabel = "邮箱后缀 \(offset + 1)：\(page[offset])"
            candidateButtonInputs[offset] = inputs
            updatedAnyChip = true
          }
          continue
        }
        // A Korean Hanja's 훈음 goes on the first line under it rather than after it, so it is not read as part of the candidate.
        let annotation = candidateAnnotation(at: offset)
        let hint = typesKorean ? "" : annotation.text
        let hintSpoken = readsChaizi ? annotation.accessibilityDescription : nil
        let reading = typesKorean ? annotation.text : nil
        let glosses = candidateGlosses(at: offset)
        let pronunciation = candidatePronunciationLine(at: offset, missing: &missingPronunciations)
        let markers = candidateMarkers(at: offset)
        let aiPlaceholder = visibleCandidateSources.indices.contains(offset)
          && (visibleCandidateSources[offset] == CandidateMarker.aiPendingSource
            || visibleCandidateSources[offset] == CandidateMarker.cloudPendingSource)
        let candidateSource = visibleCandidateSources.indices.contains(offset) ? visibleCandidateSources[offset] : -1
        let confidentCorrection = visibleCandidateConfidentCorrections.indices.contains(offset)
          && visibleCandidateConfidentCorrections[offset]
        let isSelectedChip = (selectedOffset ?? 0) == offset
        let inputs = CandidateButtonInputs(
          candidate: page[offset], hint: hint, hintSpoken: hintSpoken, reading: reading, glosses: glosses,
          pronunciation: pronunciation,
          markers: markers, number: offset + 1, selected: isSelectedChip, converting: japaneseConversionIndex == offset,
          aiPlaceholder: aiPlaceholder, source: candidateSource, confidentCorrection: confidentCorrection,
          styleRevision: candidateButtonStyleRevision)
        guard candidateButtonInputs[offset] != inputs else { continue }
        updateCandidateButton(
          chip, candidate: page[offset], hint: hint, hintSpoken: hintSpoken, reading: reading,
          glosses: glosses, pronunciation: pronunciation, markers: markers, number: offset + 1,
          selected: isSelectedChip,
          converting: japaneseConversionIndex == offset,
          aiPlaceholder: aiPlaceholder, source: candidateSource, confidentCorrection: confidentCorrection,
          skin: skin)
        candidateButtonInputs[offset] = inputs
        updatedAnyChip = true
      }
    }
    RenderPhaseTimeline.current?.begin(.stripLayout)
    let selectionChanged = activeCandidateSelectionIndex != selectedOffset
    activeCandidateSelectionIndex = selectedOffset
    let selectionNeedsVisibleMarker = !(candidatePalette?.usesKeyboardStyle ?? true) || candidateSelectionConfig.style.showsMarker
    if (showsCandidates && !page.isEmpty)
      || updatedAnyChip || visibilityChanged || selectionChanged || containerChromeChanged
      || (selectedOffset != nil && selectionNeedsVisibleMarker && candidateSelectionPill.isHidden) {
      UIView.performWithoutAnimation {
        // 若外层容器未变动且视口已有有效宽度，仅对滚动视口与词块栈做增量收敛，免去整条顶栏的重复全树求解；
        // 首拍后若 `contentSize` 与 `candidateStack` 尚未对齐或按钮水平序未收敛，再自动补第二拍杜绝 `x = 0` 伪平移。
        if containerChromeChanged || candidateScrollView.bounds.width <= 0 {
          if let container = compositionContainer, container.bounds.width > 0 {
            container.layoutIfNeeded()
          } else if let content = candidateContent, content.bounds.width > 0 {
            content.layoutIfNeeded()
          }
        }
        if candidateScrollView.bounds.width > 0 {
          candidateScrollView.layoutIfNeeded()
        }
        candidateStack.layoutIfNeeded()
        let needsSecondPass = !page.isEmpty && (
          candidateStack.bounds.width <= 0
          || abs(candidateStack.bounds.width - candidateScrollView.contentSize.width) > 0.5
          || !Self.areCandidateStripButtonsOrdered(candidateStrip.buttons, count: page.count, in: candidateScrollView)
        )
        if needsSecondPass {
          if candidateScrollView.bounds.width > 0 {
            candidateScrollView.layoutIfNeeded()
          }
          candidateStack.layoutIfNeeded()
        }
      }
    }
    if candidateScrollView.bounds.width > 0 {
      appliedCandidateColumnWidth = candidateColumnWidth()
    }
    RenderPhaseTimeline.current?.begin(.stripPill)
    let selectedConverting = !showsGlidePreview && visibleEmailSuffixes.isEmpty
      && selectedOffset.map { japaneseConversionIndex == $0 } ?? false
    activeCandidateSelectionConverting = selectedConverting
    let pillStyle = currentSelectionPillStyle(converting: selectedConverting, skin: skin)
    UIView.performWithoutAnimation {
      candidateSelectionPill.apply(pillStyle, traits: traitCollection)
    }
    let stripVisibleForTransition = showsCandidates && !candidateScrollView.isHidden
    let transitionSuppressed = !showsGlidePreview && (expandedStripKeptOffsets != nil || candidatePanel != nil)
    let deferPillFrameForMorph = candidateTransitionAnimator.shouldDeferPillFrameForActiveMorph(
      pill: candidateSelectionPill,
      style: candidateTransitionStyle,
      stripVisible: stripVisibleForTransition,
      suppressed: transitionSuppressed
    )
    let targetPillFrame = resolvedSelectionPillTargetFrame()
    if let targetPillFrame {
      UIView.performWithoutAnimation {
        candidateSelectionPill.isHidden = false
        if !deferPillFrameForMorph && candidateSelectionPill.frame != targetPillFrame {
          candidateSelectionPill.frame = targetPillFrame
          candidateSelectionPill.layoutIfNeeded()
        }
      }
    } else {
      candidateSelectionPill.isHidden = true
    }
    syncCandidateDividers(pillFrame: targetPillFrame)
    RenderPhaseTimeline.current?.begin(.stripTransition)
    candidateTransitionAnimator.animateIfNeeded(
      words: page,
      buttons: candidateStrip.buttons,
      scrollView: candidateScrollView,
      style: candidateTransitionStyle,
      stripVisible: stripVisibleForTransition,
      suppressed: transitionSuppressed,
      isGlidePreview: showsGlidePreview,
      isLateRefresh: !showsGlidePreview && isLateRefresh,
      selectionPill: candidateSelectionPill,
      selectedIndex: selectedOffset,
      previousStripSnapshot: previousStripSnapshot,
      targetPillFrame: targetPillFrame
    )
    finalizeExpandControlAppearance()
    candidateScrollView.isScrollEnabled = !showsGlidePreview && expandedStripKeptOffsets == nil
    if candidateCanvasSkin != nil { updateCandidateCanvasMetrics() }
    if !showsGlidePreview { refreshGlossCard() }
  }

  /// 检查当前页可见候选按钮是否已在滚动视口中按从左到右非重叠收敛，用于按需跳过冗余的第二拍同步布局。
  private static func areCandidateStripButtonsOrdered(
    _ buttons: [KeyboardKeyButton],
    count: Int,
    in scrollView: UIScrollView
  ) -> Bool {
    var previousMaxX: CGFloat = -.greatestFiniteMagnitude
    var visibleCount = 0
    for index in 0..<min(count, buttons.count) {
      let button = buttons[index]
      guard !button.isHidden else { continue }
      let frame = button.convert(button.bounds, to: scrollView)
      guard frame.width > 1, frame.height > 1 else { return false }
      if visibleCount > 0 && frame.minX + 0.5 < previousMaxX {
        return false
      }
      previousMaxX = frame.maxX
      visibleCount += 1
    }
    return visibleCount > 0
  }

  /// 漢 shows while a Korean syllable composes, its list open or not, so a lone jamo is left to the Engine, which declines it, and the keyboard needs no jamo table. The tinted face says the list is open.
  func updateHanjaButton() {
    let offersHanja = activeGlideLivePreview == nil && typesKorean && hasComposition
    let listOpen = koreanHanjaListOpen
    hanjaButton.isHidden = !offersHanja
    guard offersHanja, var configuration = hanjaButton.configuration else { return }
    let accent = candidatePalette?.accent ?? activeSkin.accent
    configuration.baseForegroundColor = accent
    configuration.background.backgroundColor = listOpen ? accent.withAlphaComponent(0.22) : .clear
    hanjaButton.configuration = configuration
    hanjaButton.accessibilityLabel = listOpen ? "关闭汉字列表" : "转换为汉字"
    hanjaButton.accessibilityTraits = listOpen ? [.button, .selected] : .button
  }

  /// The 漢 button: MSIME_CONVERT_HANJA lists the Hanja of the composing syllable, or closes the open list and keeps the syllable composing. A lone jamo has no Hanja and the Engine leaves it alone, so the strip says why nothing opened.
  func convertKoreanSyllableToHanja() {
    guard typesKorean, hasComposition else { return }
    playInputClick()
    let snapshot = session.convertHanja()
    render(snapshot)
    if !snapshot.isHandled {
      showDiagnostic("单个字母没有对应的汉字")
      renderCandidateStrip()
    }
  }

  func candidateMarkers(at index: Int) -> [CandidateMarker] {
    CandidateMarker.markers(
      source: visibleCandidateSources.indices.contains(index) ? visibleCandidateSources[index] : 0,
      fixedPosition: visibleCandidateFixedPositions.indices.contains(index) ? visibleCandidateFixedPositions[index] : 0)
  }

  func candidateAnnotation(at index: Int) -> KeyboardCandidateAnnotation {
    let code = visibleCandidateCodes.indices.contains(index) ? visibleCandidateCodes[index] : ""
    let engine = visibleCandidateAnnotations.indices.contains(index) ? visibleCandidateAnnotations[index] : ""
    let corrected = visibleCandidateCorrected.indices.contains(index) && visibleCandidateCorrected[index]
    let (hint, description) = codeHint(code: code, engine: engine, typed: visiblePreedit,
                                     candidate: visibleCandidates[index], corrected: corrected)
    return hint.isEmpty ? .none : KeyboardCandidateAnnotation(text: hint, accessibilityDescription: description)
  }

  /// 候选词旁边的提示后缀：保留五笔剩余编码、五笔反查、韩语训音、拆字读音与显式辅助码（`(...)`）；
  /// 全拼/双拼的拼写纠错原始字母串（如 `adn`）在手机候选栏隐藏，避免与顶栏重复展示并挤占候选宽度。
  func codeHint(code: String, engine: String, typed: String, candidate: String, corrected: Bool = false) -> (String, String) {
    let engine = BilingualCandidateCaptionPolicy.annotation(engine, candidate: candidate,
      enabled: bilingualGlideEnabled && inputScheme == .quanpin)
    let wubi = wubiCodeHint(code: code, typed: typed)
    if !wubi.isEmpty { return (wubi, "还需输入 \(wubi)") }
    // A Hanja carries its 훈음 (meaning and reading) as the Engine's annotation; its code is only the key letters, which is not drawn (msime_client.h).
    if typesKorean { return engine.isEmpty ? ("", "") : (engine, "训音 \(engine)") }
    // 拆字模式里 Engine 的注释是这个字的带调读音（焱 → yàn），找到不会读的字后正要看它，所以不论方案都画，九键进入本地模式后也一样；读音不带括号，原样显示。
    if readsChaizi { return engine.isEmpty ? ("", "") : (engine, "读音 \(engine)") }
    // 全拼、双拼以及五笔候选都可能在这里携带展示注释：前两者是辅助码或纠错提示，五笔是词条反查编码。
    guard !engine.isEmpty, !isInLocalMode,
          inputScheme == .quanpin || usesShuangpin || inputScheme == .wubi else { return ("", "") }
    let isBracketed = engine.hasPrefix("(") && engine.hasSuffix(")") && engine.count > 2
    let bare = isBracketed ? String(engine.dropFirst().dropLast()) : engine
    // 隐藏全拼/双拼拼写纠错带来的原始按键后缀（如 `adn`），保留带括号的辅助码（如 `(mY)`）与五笔反查码。
    if inputScheme == .quanpin || usesShuangpin {
      let normalizedTyped = typed.filter { $0.isLetter }.lowercased()
      let matchesTypedPrefix = !normalizedTyped.isEmpty && normalizedTyped.hasPrefix(bare.lowercased())
      if (corrected && (!isBracketed || matchesTypedPrefix)) || (!isBracketed && matchesTypedPrefix) {
        return ("", "")
      }
    }
    return (bare, "编码提示 \(bare)")
  }

  /// 候选条第 `index` 个候选下面的音标行：不显示音标时为 nil；显示时音标还没到或这个词查不到就是空串，那一行照样留着，词块高度不变。
  func candidatePronunciationLine(at index: Int, missing: inout [String]) -> String? {
    guard pronunciationLineShown else { return nil }
    guard visibleCandidates.indices.contains(index) else { return "" }
    let word = visibleCandidates[index]
    // 英文建议这类不是会话视图的候选没有来源，也没有释义，只按词本身查。
    let hasSource = visibleCandidateSources.indices.contains(index)
    let source = hasSource ? visibleCandidateSources[index] : -1
    guard !CandidateTranslationStore.sourceGetsNoGloss(source) else { return "" }
    let reading = hasSource ? readingGloss(
      word: word, offline: visibleCandidateGlosses.indices.contains(index) ? visibleCandidateGlosses[index] : "",
      source: source, translated: drawsCandidateTranslation(at: index)) : nil
    return cachedPronunciation(pronunciationLookupText(word: word, readingGloss: reading), missing: &missing)
  }

  /// The gloss and translation lines under a strip candidate. A Korean Hanja's 훈음 is not one of them: it is drawn above them by the strip and never offered for insertion.
  func candidateGlosses(at index: Int) -> [String] {
    guard CandidateGlossPreference.enabled, visibleCandidates.indices.contains(index),
          CandidateTranslationStore.allowsGloss(sources: visibleCandidateSources, at: index) else { return [] }
    let word = visibleCandidates[index]
    var languages = [CandidateTranslationPreference.primary]
    if let secondary = CandidateTranslationPreference.secondary { languages.append(secondary) }
    let translated = drawsCandidateTranslation(at: index)
    // 「仅当前高亮」时其他候选没有候选词翻译，那一行照旧留着（占位或离线释义），候选条高度和词块排版不变。
    return languages
      .filter {
        Self.canFillGloss($0, fullAccess: hasFullAccess, onlineRoute: translationRoute != .none,
                          offline: offlineGlossLanguages)
      }
      .map {
        gloss(word: word, language: $0,
              offline: visibleCandidateGlosses.indices.contains(index) ? visibleCandidateGlosses[index] : "",
              translated: translated)
          ?? Self.pendingGlossPlaceholder
      }
  }

  /// 候选条第 `index` 个候选画不画宿主缓存里的候选词翻译：「仅当前高亮」生效时只有视图里高亮的那一个画。英文离线释义来自视图的 `translation`，范围已由会话按同一规则给好。
  func drawsCandidateTranslation(at index: Int) -> Bool {
    CandidateTranslationPreference.drawsTranslation(
      at: index, highlighted: visibleCandidateHighlighted, scoped: CandidateTranslationPreference.scopedToHighlight)
  }

  static let pendingGlossPlaceholder = " "

  /// 展开面板和它的长按菜单里一个候选的释义行。`highlighted` 是这个候选是不是会话当前高亮的那一个：「仅当前高亮」生效时只有它带候选词翻译。
  func glosses(word: String, offline: String, source: Int, highlighted: Bool) -> [String] {
    guard !CandidateTranslationStore.sourceGetsNoGloss(source) else { return [] }
    let translated = !CandidateTranslationPreference.scopedToHighlight || highlighted
    var lines: [String] = []
    if let value = gloss(word: word, language: CandidateTranslationPreference.primary, offline: offline,
                         translated: translated) { lines.append(value) }
    if let secondary = CandidateTranslationPreference.secondary,
       let value = gloss(word: word, language: secondary, offline: "", translated: translated) { lines.append(value) }
    return lines
  }

  func gloss(word: String, language: CandidateTranslationLanguage, at index: Int) -> String? {
    guard CandidateTranslationStore.allowsGloss(sources: visibleCandidateSources, at: index) else { return nil }
    return gloss(word: word, language: language,
                 offline: visibleCandidateGlosses.indices.contains(index) ? visibleCandidateGlosses[index] : "",
                 translated: drawsCandidateTranslation(at: index))
  }

  /// `translated` 为假时不取宿主缓存里的候选词翻译（在线、账号、AI 翻译），只画离线释义：「仅当前高亮」时不是高亮的候选就是这样。
  func gloss(word: String, language: CandidateTranslationLanguage, offline: String, translated: Bool) -> String? {
    glossEntry(word: word, language: language, offline: offline, translated: translated)?.text
  }

  /// 同 `gloss`，另外说明这条是不是离线释义：释义卡片据此写来源。
  func glossEntry(word: String, language: CandidateTranslationLanguage, offline: String,
                          translated: Bool) -> (text: String, offline: Bool)? {
    func visible(_ value: String?) -> String? {
      BilingualCandidateCaptionPolicy.gloss(value, candidate: word, target: language.code,
        enabled: bilingualGlideEnabled && inputScheme == .quanpin)
    }
    if !CandidateTranslationPreference.needsNetwork(language), glossesCandidates,
       !offline.isEmpty, offline != word, let offline = visible(offline) { return (offline, true) }
    let target = visible(!glossesCandidates ? nil : candidateTargetGlosses[language.code]?[word])
    let online = translated && CandidateTranslationPreference.onlineEnabled
      ? visible(translations.gloss(word: word, code: language.code)) : nil
    guard let chosen = Self.preferredGloss(offline: target, online: online, route: translationRoute) else { return nil }
    return (chosen, chosen == target)
  }

  /// A non-English gloss, as on macOS: a service of the user's own outranks the offline dictionary, which outranks the 水杉 account.
  static func preferredGloss(offline: String?, online: String?, route: TranslationRoute) -> String? {
    switch route {
    case .account, .none: return offline ?? online
    case .niutrans, .tencent, .custom, .ai: return online ?? offline
    }
  }

  func candidatePanelAnnotation(code: String, gloss: String, word: String, engine: String,
                                        source: Int, highlighted: Bool, typed: String,
                                        missingPronunciations: inout [String]) -> KeyboardCandidateAnnotation {
    let (hint, hintDescription) = codeHint(code: code, engine: engine, typed: typed, candidate: word)
    let lines = glosses(word: word, offline: gloss, source: source, highlighted: highlighted)
    // 展开网格的格子按内容定高，音标到了才多一行，不预留。
    var pronunciation = ""
    if pronunciationLineShown, !CandidateTranslationStore.sourceGetsNoGloss(source) {
      let translated = !CandidateTranslationPreference.scopedToHighlight || highlighted
      let reading = readingGloss(word: word, offline: gloss, source: source, translated: translated)
      pronunciation = cachedPronunciation(pronunciationLookupText(word: word, readingGloss: reading),
                                          missing: &missingPronunciations)
    }
    let text = ([hint] + lines + [pronunciation]).filter { !$0.isEmpty }.joined(separator: "\n")
    guard !text.isEmpty else { return .none }
    let description = ([hintDescription, lines.isEmpty ? "" : "英文释义：\(lines.joined(separator: "，"))",
                        pronunciation.isEmpty ? "" : CandidatePronunciationModel.accessibilityLabel(pronunciation)])
      .filter { !$0.isEmpty }.joined(separator: "，")
    return KeyboardCandidateAnnotation(text: text, accessibilityDescription: description)
  }

  func synchronizeTranslationRoute() -> Bool {
    var route = TranslationProviderPreference.route(in: session.sharedPreferences)
    if case let .ai(provider, endpoint, model, _) = route,
       let token = KeyboardAIService.translationToken(endpoint: endpoint) {
      route = .ai(provider: provider, endpoint: endpoint, model: model, token: token)
    }
    translationRouteGeneration &+= 1
    let generation = translationRouteGeneration
    if route == .account {
      // Forget the previous login before the asynchronous keychain read. The keyboard may
      // render between this call and its completion, so no old account gloss may survive here.
      translationAccountScope = nil
      let changed = applyTranslationRoute(route, scope: "account|pending=\(generation)")
      synchronizeAccountTranslationIdentity(generation: generation)
      return changed
    }

    translationAccountIdentityTask?.cancel()
    translationAccountIdentityTask = nil
    translationAccountScope = nil
    return applyTranslationRoute(route, scope: route.cacheScope)
  }

  func applyTranslationRoute(_ route: TranslationRoute, scope: String) -> Bool {
    guard route != translationRoute || scope != translations.scope else { return false }
    translationRoute = route
    translations.use(route == .account ? BackendCandidateTranslationService() : ProviderCandidateTranslationService(route: route),
                     scope: scope)
    DiagnosticLog.shared.write("translation_route provider=\(route.provider?.rawValue ?? "none")")
    // Rows reserved for network-only languages follow whether any service is chosen.
    applyCandidateGlossLayout()
    return true
  }

  func synchronizeAccountTranslationIdentity(generation: Int) {
    translationAccountIdentityTask?.cancel()
    translationAccountIdentityTask = Task { [weak self] in
      let identity = try? await BackendAccountSession.shared.login()
      guard !Task.isCancelled, let self,
            self.translationRouteGeneration == generation,
            self.translationRoute == .account else { return }
      let scope = identity.map { TranslationRoute.accountCacheScope(sessionID: $0.sessionID) }
        ?? "account|anonymous"
      self.translationAccountScope = scope
      guard self.applyTranslationRoute(.account, scope: scope) else { return }
      // A scope change clears the old cache. Refresh the visible strip immediately so an old
      // account gloss cannot remain painted while the new request is in flight.
      self.renderCandidateStrip()
      self.requestCandidateTranslations()
    }
  }

  func requestCandidateTranslations() {
    translations.cancel()
  }

  func wubiCodeHint(code: String, typed: String) -> String {
    guard inputScheme == .wubi, !isInLocalMode,
          WubiCodeHintPreference.isEnabled(in: session.sharedPreferences) else { return "" }
    // 五笔 14 键的读音只是首选编码的前几位；其余候选的编码前几位逐位落在已按的键上时，按它自己打过的那几位提示剩下的编码，与 26 键一样每个候选都有提示。
    let typed = typesWubiGrid ? FourteenKeyLayout.typedPrefix(of: code, keys: visibleWubiGridKeys) ?? typed : typed
    return WubiCodeHintPreference.hint(
      code: code, typed: typed,
      answeredByPinyinFallback: visibleCandidatesAnsweredByPinyinFallback)
  }

  func refreshCandidatePanelAnnotations() {
    guard let panel = candidatePanel, let currentFull = candidatePanelFullSnapshot ?? candidatePanelSnapshot else { return }
    guard let value = try? session.allCandidates(),
          let fullSnapshot = try? CandidatePanelSnapshot.decode(value) else {
      closeKeyboardPicker()
      return
    }
    let keptOffsets = nineKeyPanelUsesTopBarSpellings ? [] : (expandedStripKeptOffsets ?? visibleStripOffsetsForExpandedPanel())
    let snapshot = filteredPanelSnapshot(from: fullSnapshot, keptOffsets: keptOffsets)
    guard fullSnapshot.generation == currentFull.generation else {
      // AI 回答到达时也会换一代，但最多只有 AI 行变了（第一条插在第一页最后一格，多出来的接在末尾；回答的词都已在列表里时一行都没变）：面板留着、原地换上新的一代，不跳回开头。原来这里一换代就收起普通的候选网格，用户刚展开完整列表，AI 的结果一到它就没了（#6888）。
      if hasComposition, fullSnapshot.onlyTheAISeatChanged(since: currentFull) {
        candidatePanelFullSnapshot = fullSnapshot
        candidatePanelSnapshot = snapshot
        panel.reload(candidates: candidatePanelTexts(snapshot), annotations: candidatePanelAnnotations(snapshot),
                     markers: candidatePanelMarkers(snapshot), aiPlaceholders: candidatePanelAIPlaceholders(snapshot),
                     confidentCorrections: candidatePanelConfidentCorrections(snapshot),
                     selectedIndex: selectedPanelIndex(in: snapshot), keepingScrollPosition: true)
        updateNineKeyPanelColumns()
        refreshGlossCard(panelSnapshot: snapshot)
        return
      }
      // 九键面板里选拼音、退格和筛选都会换一代候选，面板留着、按新的一代重建，组字结束才收起。面板里刚选了候选时普通网格也一样（`selectPanelCandidate`）；其他换代照旧收起普通网格。
      guard nineKeyPanelColumns != nil || candidatePanelFollowsSelection, hasComposition else {
        closeKeyboardPicker()
        return
      }
      candidatePanelFullSnapshot = fullSnapshot
      candidatePanelSnapshot = snapshot
      panel.reload(candidates: candidatePanelTexts(snapshot), annotations: candidatePanelAnnotations(snapshot),
                   markers: candidatePanelMarkers(snapshot), aiPlaceholders: candidatePanelAIPlaceholders(snapshot),
                   confidentCorrections: candidatePanelConfidentCorrections(snapshot),
                   selectedIndex: selectedPanelIndex(in: snapshot))
      updateNineKeyPanelColumns()
      return
    }
    candidatePanelFullSnapshot = fullSnapshot
    candidatePanelSnapshot = snapshot
    panel.updateAnnotations(candidatePanelAnnotations(snapshot))
    updateNineKeyPanelColumns()
    refreshGlossCard(panelSnapshot: snapshot)
  }

  /// Candidate gloss lookup is session-free disk work. Copy the complete candidate generation on
  /// the keyboard thread, then resolve it off-thread and apply only if the same composition is
  /// still visible. A failed or missing dictionary is intentionally silent.
  func scheduleCandidateGlosses(panelAlreadyRefreshed: Bool = false, clearVisibleGlosses: Bool = true) {
    let hadTargetGlosses = !candidateTargetGlosses.isEmpty
    let hadVisibleGlosses = (clearVisibleGlosses && visibleCandidateGlosses.contains(where: { !$0.isEmpty })) || hadTargetGlosses
    if candidateGlossRequestedGeneration != nil || hadVisibleGlosses {
      candidateGlossEpoch &+= 1
      candidateGlossRequestedGeneration = nil
      if clearVisibleGlosses { visibleCandidateGlosses = [] }
      candidateTargetGlosses = [:]
      if hadVisibleGlosses { renderCandidateStrip() }
    }
    // render 已同步这一代候选；只在清掉可见释义或附加语言缓存时才补刷面板。
    if !panelAlreadyRefreshed || hadVisibleGlosses { refreshCandidatePanelAnnotations() }
    candidateGlossTimer?.invalidate()
    candidateGlossTimer = nil
  }

  /// A queued lookup may outlive the input that asked for it. Check before
  /// touching the local dictionary as well as before publishing the result.
  func enqueueCandidateGlossLookup(forEpoch epoch: UInt64, _ lookup: @escaping @Sendable () -> Void) {
    let currentEpoch = candidateGlossEpochState
    candidateGlossQueue.async { [weak self] in
      guard self != nil, currentEpoch.withLock({ $0 == epoch }) else { return }
      lookup()
    }
  }

  /// `allCandidates` is the whole list the candidate grid just read, so opening the grid does not read it a second time.
  func requestCandidateGlosses(allCandidates prefetched: [String: Any]? = nil) {
    guard CandidateGlossPreference.enabled, glossesCandidates,
          !isInLocalMode, !visibleCandidates.isEmpty,
          let resources = session.candidateGlossResources(), !resources.isEmpty else { return }
    do {
      let generation: UInt64
      let candidates: [[String: Any]]
      let fullList: Bool
      // While the grid is closed only the strip's page is on screen, so only that page is asked for, straight from the rendered view. Reading the whole list costs in proportion to it: `yi` answers with hundreds, and that one call measured 3.5ms on the main thread - more than the whole rest of a keystroke - before the lookup, two more encodes of every row and the full view `applyTranslations` returns. The grid asks for the whole list when it opens (`showCandidatePanel`) and on every pause while it is open. A strip that is not the session's view (no sources, e.g. English suggestions or nine-key symbols) still reads the whole list as before.
      if prefetched == nil, candidatePanel == nil, let visible = visibleInputGeneration,
         visibleCandidateSources.count == visibleCandidates.count, visibleCandidateSources.allSatisfy({ $0 >= 0 }) {
        if candidateGlossRequestedGeneration == visible { return }
        generation = visible
        candidates = zip(visibleCandidates, visibleCandidateSources).map { text, source -> [String: Any] in
          ["text": text, "source": NSNumber(value: source)]
        }
        fullList = false
      } else {
        let allCandidates = try prefetched ?? session.allCandidates()
        guard let value = allCandidates["generation"] as? NSNumber else { return }
        guard let listGeneration = CandidateGlossModel.integerValue(value, maximum: UInt64.max) else { return }
        if candidateGlossRequestedGeneration == listGeneration && candidateGlossRequestedFullList { return }
        guard let rows = allCandidates["candidates"] as? [[String: Any]] else { return }
        generation = listGeneration
        candidates = rows
        fullList = true
      }
      let request = try CandidateGlossModel.request(generation: generation, candidates: candidates)
      candidateGlossRequestedGeneration = generation
      candidateGlossRequestedFullList = fullList
      let targetEpoch = candidateGlossEpoch
      let targetResources = resources
      let applyOnMain: @Sendable (UInt64, Data) -> Void = { [weak self] responseGeneration, translations in
        guard translations != Data("[]".utf8) else { return }
        DispatchQueue.main.async { [weak self] in
          guard let self, self.candidateGlossEpoch == targetEpoch,
                CandidateGlossPreference.enabled,
                self.candidateGlossRequestedGeneration == responseGeneration else { return }
          do {
            let applied = try self.session.applyTranslations(
              generation: responseGeneration, translations: translations)
            guard applied["applied"] as? Bool == true else { return }
            let snapshot = try self.session.snapshot(from: applied)
            self.render(snapshot, glossResponseEpoch: targetEpoch)
          } catch {
            // Optional display metadata must never interrupt input.
          }
        }
      }
      enqueueCandidateGlossLookup(forEpoch: targetEpoch) {
        do {
          let response = try MetasequoiaInputSessionBridge.candidateGlosses(
            request: request, resources: targetResources)
          let decoded = try CandidateGlossModel.decode(response)
          guard decoded.generation == generation else { return }
          applyOnMain(decoded.generation, decoded.translations)
        } catch {
          // Optional display metadata must never interrupt input.
        }
      }
      requestCandidateTargetGlosses(generation: generation, candidates: candidates, resources: resources)
    } catch {
      // Optional display metadata must never interrupt input.
    }
  }

  /// The non-English targets with an installed offline dictionary, each asked on the same queue as English. These do not go through `applyTranslations`: the session keeps one gloss per candidate, and that one is English.
  func requestCandidateTargetGlosses(generation: UInt64, candidates: [[String: Any]], resources: String) {
    var languages = [CandidateTranslationPreference.primary]
    if let secondary = CandidateTranslationPreference.secondary { languages.append(secondary) }
    let installed = offlineGlossLanguages
    let targetEpoch = candidateGlossEpoch
    for code in languages.map(\.code) where installed.contains(code) {
      guard let request = try? CandidateGlossModel.request(generation: generation, candidates: candidates,
                                                          targetLanguage: code) else { continue }
      enqueueCandidateGlossLookup(forEpoch: targetEpoch) { [weak self] in
        guard let response = try? MetasequoiaInputSessionBridge.candidateGlosses(request: request, resources: resources),
              let decoded = try? CandidateGlossModel.decodeTarget(response),
              decoded.generation == generation else { return }
        let glosses = decoded.glosses
        DispatchQueue.main.async { [weak self] in
          guard let self, self.candidateGlossEpoch == targetEpoch, CandidateGlossPreference.enabled,
                self.candidateGlossRequestedGeneration == generation else { return }
          self.candidateTargetGlosses[code] = glosses
          self.renderCandidateStrip()
          self.refreshCandidatePanelAnnotations()
        }
      }
    }
  }

  /// 展开候选面板头部的品牌图标：与工具栏左上角一致使用 SF Symbol `command`。
  static func brandMark(side: CGFloat) -> UIImage {
    let config = UIImage.SymbolConfiguration(pointSize: side * 0.9, weight: .medium)
    if let symbol = UIImage(systemName: KeyboardBrandMarkButton.symbolName, withConfiguration: config)?
      .withTintColor(KeyboardTheme.current.secondary, renderingMode: .alwaysOriginal) {
      return symbol
    }
    return UIGraphicsImageRenderer(size: CGSize(width: side, height: side)).image { _ in
      MSIMELogo.draw(in: CGRect(x: 0, y: 0, width: side, height: side))
    }.withRenderingMode(.alwaysOriginal)
  }

  // A touch keyboard has no number row to answer with, so the ordinal is spoken rather than drawn;
  // the index is the engine position the chip selects. The expand panel already showed bare text.
  /// 候选词块的内边距：两侧各 11，与设计稿的词块一致。
  static let candidateChipInsets = NSDirectionalEdgeInsets(top: 4, leading: 11, bottom: 4, trailing: 11)
  /// iOS 26/27 紧凑单行顶栏下的候选词块内边距：保持整格从 `y = 0` 可点，同时文字光学上移 2pt，与工具栏图标对齐。
  static let compactCandidateChipInsets = NSDirectionalEdgeInsets(top: 2, leading: 11, bottom: 6, trailing: 11)
  /// 词块的最小尺寸，让单字候选也足够好点。
  static let candidateChipMinimumSize = CGSize(width: 30, height: 34)
  static let candidateChipRadius: CGFloat = 9
  /// 默认候选字号下的候选文字，由 `candidate_font_size` 缩放。
  static let candidateChipFontSize: CGFloat = 18
  /// 候选下面的释义行和翻译行。
  static let candidateGlossFontSize: CGFloat = 10

  /// 候选字体：iOS 统一使用系统字体，仅按同步字号比例缩放，不跟随动态字体。
  static func candidateChipFont(scale: CGFloat, families: [String], weight: UIFont.Weight = .regular) -> UIFont {
    _ = families
    let size = (candidateChipFontSize * scale).rounded()
    return .systemFont(ofSize: size, weight: weight)
  }

  func makeCandidateButton(index: Int) -> KeyboardKeyButton {
    var configuration = UIButton.Configuration.plain()
    configuration.titleLineBreakMode = .byTruncatingTail
    configuration.baseForegroundColor = activeSkin.keyForeground
    configuration.contentInsets = Self.candidateChipInsets
    // 只有首个词块（空格会上屏的那个）带底色（`updateCandidateButton`）；其余直接放在键盘背景上。
    configuration.background.backgroundColor = .clear
    configuration.background.strokeWidth = 0
    configuration.background.cornerRadius = Self.candidateChipRadius

    // 词块按位置复用，按住期间异步换页或切换输入框时，不能把旧手势交给同一位置的新候选。
    struct PressedCandidate: Equatable {
      let document: UUID?
      let epoch: UInt64
      let generation: UInt64?
      let identity: MetasequoiaCandidateIdentity?
      let word: String?
    }
    func current(_ controller: KeyboardViewController) -> PressedCandidate {
      let identities = controller.visibleCandidateIdentities
      let words = controller.visibleCandidates
      return PressedCandidate(
        document: KeyboardHostContext.documentIdentifier(for: controller.textDocumentProxy),
        epoch: controller.inputDeliveryEpoch, generation: controller.visibleInputGeneration,
        identity: identities.indices.contains(index) ? identities[index] : nil,
        word: words.indices.contains(index) ? words[index] : nil)
    }
    var pressed: PressedCandidate?
    let button = KeyboardKeyButton(
      configuration: configuration,
      primaryAction: UIAction { [weak self] _ in
        guard let self else { return }
        let began = pressed
        pressed = nil
        // 读屏和直接激活没有按下事件，仍按当前候选处理。
        if let began, began != current(self) { return }
        self.playInputClick()
        self.selectCandidate(at: index)
      })
    button.addAction(UIAction { [weak self] _ in
      guard let self else { return }
      pressed = current(self)
    }, for: .touchDown)
    button.addAction(UIAction { _ in pressed = nil }, for: [.touchCancel, .touchUpOutside])
    // 词块按住时立即变淡，松手立即恢复。
    button.animatesPressFeedback = false
    button.pressFeedback = .opacity(0.6)
    button.setContentCompressionResistancePriority(.required, for: .horizontal)
    let minimumWidth = button.widthAnchor.constraint(greaterThanOrEqualToConstant: Self.candidateChipMinimumSize.width)
    // 保留可让步的触控下限；隐藏时由 CandidateStripRow 断开右边界，栈只把容器设为零宽。
    minimumWidth.priority = .init(999)
    // 高度下限随「候选栏大小」缩放（#10137）：它和候选内容贴住面板底边的约束同为 999，下限不缩放时，矮于 34pt 的候选栏里两者冲突，Auto Layout 可能撑高候选内容、压到按键上。宽度是触控下限，不缩放。
    let minimumHeight = button.heightAnchor.constraint(
      greaterThanOrEqualToConstant: effectiveCandidateChipMinimumHeight)
    minimumHeight.priority = .init(999)
    candidateChipHeightConstraints.append(minimumHeight)
    NSLayoutConstraint.activate([minimumWidth, minimumHeight])
    button.accessibilityIdentifier = "candidate-\(index + 1)"
    // 长按打开释义卡片（#10915）；原来长按菜单里的操作收进卡片的「更多操作」。
    let hold = CandidateStripGlossHold(target: self, action: #selector(handleCandidateHold(_:)))
    hold.minimumPressDuration = 0.5
    hold.currentBinding = { [weak self, weak button] in
      guard let self, let button, !button.isHidden, isChineseMode, inputScheme.writesChinese, !isInLocalMode,
            activeGlideLivePreview == nil, visibleEmailSuffixes.isEmpty, nineKeyQuickSymbols.isEmpty,
            index < candidatePageSize, visibleCandidates.indices.contains(index) else { return nil }
      return .init(
        epoch: inputDeliveryEpoch, generation: visibleInputGeneration,
        identity: visibleCandidateIdentities.indices.contains(index) ? visibleCandidateIdentities[index] : nil,
        word: visibleCandidates[index], spelling: visiblePreedit,
        source: visibleCandidateSources.indices.contains(index) ? visibleCandidateSources[index] : -1)
    }
    hold.open = { [weak self] in self?.showGlossCard(at: index) ?? false }
    button.candidateGlossHold = hold
    button.addGestureRecognizer(hold)
    // Key feedback without a key surface: a candidate is text, not a key.
    button.addTarget(self, action: #selector(prepareKeyFeedback), for: .touchDown)
    return button
  }

  @objc func handleCandidateHold(_ hold: UILongPressGestureRecognizer) {
    guard activeGlideLivePreview == nil, hold.state == .began,
          let hold = hold as? CandidateStripGlossHold, hold.acceptHeldCandidate() else { return }
    _ = hold.open?()
  }

  func discardNineKeyCompositionFromAnotherEditor(document: UUID?) {
    discardPinyinCompositionFromAnotherEditor(document: document)
  }

  func discardStaleLetterCompositionFromAnotherEditor(document: @autoclosure () -> UUID?) {
    guard let owner = asynchronousInputDocument,
          typesQuanpinLetters || typesShuangpinLetters, formFactor == .phone else { return }
    let current = document()
    guard current != owner else { return }
    discardPinyinCompositionFromAnotherEditor(document: current)
  }

  func discardPinyinCompositionFromAnotherEditor(document: UUID?) {
    // Drop queued frames before the next editor can inherit the old spelling.
    inputDeliveryEpoch &+= 1
    session.flushPendingCharacters()
    deferredInputSnapshot = nil
    deferredInputRenderScheduled = false
    inlineMarkedText = ""
    commitLearningUndo.clear()
    render(discardComposition())
    asynchronousInputDocument = document
    syncSurroundingContext()
  }

  @discardableResult
  func discardStaleNineKeyCompositionAtControlBoundary() -> Bool {
    guard inputScheme == .nineKey, isChineseMode, !isInLocalMode, hasComposition || enginePrediction,
          let owner = asynchronousInputDocument ?? inputContext.documentIdentifier else { return false }
    let current = KeyboardHostContext.documentIdentifier(for: textDocumentProxy)
    guard current != owner || isCredentialField else { return false }
    discardNineKeyCompositionFromAnotherEditor(document: current)
    return true
  }

  /// 普通九键的候选从当前编辑框产生；除了选词前，也要把同一身份传给最终写入。
  /// 收起或换键盘时引擎也可能交出尚未画到屏幕的首键；那时同样使用原输入框。
  func nineKeyCandidateEditorGuard(includeUnpaintedComposition: Bool = false) -> (() -> Bool)? {
    guard inputScheme == .nineKey, isChineseMode, !isInLocalMode,
          includeUnpaintedComposition || hasComposition || enginePrediction else { return nil }
    let origin = asynchronousInputDocument ?? inputContext.documentIdentifier
    return { [weak self] in
      guard let self, let origin else { return false }
      return KeyboardHostContext.documentIdentifier(for: textDocumentProxy) == origin && !isCredentialField
    }
  }

  func letterCandidateEditorGuard(onLoss: @escaping () -> Void) -> (() -> Bool)? {
    guard let owner = asynchronousInputDocument, hasComposition,
          typesQuanpinLetters || typesShuangpinLetters, formFactor == .phone else { return nil }
    return { [weak self] in
      guard let self else { return false }
      guard KeyboardHostContext.documentIdentifier(for: textDocumentProxy) == owner, !isCredentialField else {
        onLoss()
        return false
      }
      return true
    }
  }

  func selectCandidate(at index: Int) {
    guard activeGlideLivePreview == nil else { return }
    guard visibleCandidates.indices.contains(index) else { return }
    spaceHighlightedCandidateIndex = nil
    if visibleEmailSuffixes.indices.contains(index) {
      useEmailSuffix(at: index)
      return
    }
    if nineKeyQuickSymbols.indices.contains(index) {
      commitNineKeyQuickSymbol(at: index, playClick: false)
      return
    }
    if inputScheme == .handwriting, !handwritingResults.isEmpty {
      if handwritingView?.use(at: index) == true { handwritingResults = [] }
      return
    }
    if let target = reconversionTarget {
      let replacement = visibleCandidates[index]
      reconversionTarget = nil
      reconversionGeneration &+= 1
      if reconversionSelectionIsCurrent(target.original, document: target.document) {
        insertDirectText(replacement)
      }
      updateCandidateStrip(preedit: "", candidates: [])
      return
    }
    if !isChineseMode {
      if useEnglishGlideCandidate(at: index) { return }
      useEnglishSuggestion(at: index)
      return
    }
    var lostLetterEditor = false
    let editorIsCurrent = nineKeyCandidateEditorGuard() ?? letterCandidateEditorGuard { lostLetterEditor = true }
    if editorIsCurrent?() == false {
      discardPinyinCompositionFromAnotherEditor(
        document: KeyboardHostContext.documentIdentifier(for: textDocumentProxy))
      return
    }
    defer {
      // The host can change while spacing reads the preceding text, after selection began.
      if lostLetterEditor {
        discardPinyinCompositionFromAnotherEditor(
          document: KeyboardHostContext.documentIdentifier(for: textDocumentProxy))
      }
    }
    if let lexiconText = visibleLexiconOverrides[index] {
      render(session.cancel(), whileEditorIsCurrent: editorIsCurrent)
      insertDirectText(lexiconText, whileEditorIsCurrent: editorIsCurrent)
      return
    }
    guard visibleCandidateEngineIndices.indices.contains(index) else { return }
    if let strokeId = activeNineKeyTraceStrokeId {
      activeNineKeyTraceStrokeId = nil
      NineKeyGlideTraceRecorder.shared.recordOutcome(
        strokeId: strokeId, action: "selected", index: index, word: visibleCandidates[index])
    }
    applyPanelAwareSelection(whileEditorIsCurrent: editorIsCurrent) {
      if visibleCandidateIdentities.indices.contains(index), let identity = visibleCandidateIdentities[index] {
        return session.selectCandidate(generation: identity.generation, globalIndex: identity.index)
      }
      return session.selectCandidate(at: UInt(visibleCandidateEngineIndices[index]))
    }
    session.refreshGlideCalibrationOffsetsAsync(landscape: isLandscape)
  }

  func candidateColumnWidth() -> CGFloat {
    KeyboardKeyButton.glossColumnWidth(
      visible: candidateScrollView.bounds.width, spacing: candidateStack.spacing,
      insets: Self.candidateChipInsets)
  }

  /// 复用构造释义行时已经算好的内容宽度，避免再次转换富文本并测量首行。
  ///
  /// 皮肤的 `item_min_width` 不用在这里：它是桌面候选窗的格宽（`base = "microsoft"` 出厂 3.5em），套到手机和 iPad 的候选条上，候选字号 24 时每个词块至少 84pt，「的」「㎥」这样一个字宽的候选也撑成一大格，一屏只剩三个多候选。词块只按内容取宽，下限是 `candidateChipMinimumSize` 的触控宽度，与 Android、鸿蒙的触屏候选条一致。
  func pinCandidateWidth(of button: KeyboardKeyButton, contentWidth: CGFloat?) {
    let existing = button.constraints.first { $0.identifier == "candidateChipWidth" }
    guard let contentWidth else {
      if existing?.isActive == true { existing?.isActive = false }
      return
    }
    let insets = button.configuration?.contentInsets ?? .zero
    let width = ceil(contentWidth + insets.leading + insets.trailing)
    if let existing {
      guard !existing.isActive || abs(existing.constant - width) > 0.5 else { return }
      existing.constant = width
      existing.isActive = true
    } else {
      let constraint = button.widthAnchor.constraint(equalToConstant: width)
      constraint.identifier = "candidateChipWidth"
      constraint.priority = .init(999)
      constraint.isActive = true
    }
  }

  /// 计算独立选中框（`candidateSelectionPill`）的填充、圆角、描边与桌面主题竖条配置。
  func currentSelectionPillStyle(converting: Bool, skin: KeyboardTheme) -> CandidateSelectionPillView.Style {
    if let palette = candidatePalette, !palette.usesKeyboardStyle {
      return CandidateSelectionPillView.Style(
        backgroundColor: converting ? palette.selected.withAlphaComponent(0.35)
          : (candidateCanvasSkin?.panelLoaded != true ? palette.hover : palette.selected),
        cornerRadius: candidatePalette?.layout?.itemRadius ?? candidateCanvasSkin?.itemCornerRadius ?? 9,
        borderWidth: palette.layout?.borderWidth ?? 1,
        borderColor: palette.border,
        barColor: palette.showSelectedBar ? (palette.selectedBar ?? palette.accent) : nil,
        barLayout: palette.layout,
        barFontSize: Self.candidateChipFontSize * candidateFontScale
      )
    }
    return CandidateSelectionRenderer.pillStyle(
      config: candidateSelectionConfig,
      converting: converting,
      skin: skin,
      fontSize: Self.candidateChipFontSize * candidateFontScale
    )
  }

  /// 计算选中词块对应的标识矩形；键盘配色模式下委托 `CandidateSelectionRenderer` 按首位候选标识参数计算，桌面主题模式沿用按钮外框。
  func selectionPillFrame(for button: KeyboardKeyButton, rawFrame: CGRect, converting: Bool) -> CGRect? {
    guard (candidatePalette?.usesKeyboardStyle ?? true) else {
      return rawFrame
    }
    let visibleBarHeight = candidateScrollView.bounds.height > 1 ? candidateScrollView.bounds.height : rawFrame.height
    // 无释义单行候选条下（无论上方是否展开拼音行），统一还原宿主顶部留白并对齐到 26 键基准栏高，
    // 保证九键与 26 键在默认尺寸下的选中胶囊高度与比例完全一致（默认约 29pt）。
    let barHeight: CGFloat
    if glossLineCount == 0 {
      let restored = measuredHostTopPadding > 0
        ? visibleBarHeight + measuredHostTopPadding
        : visibleBarHeight
      let unifiedBaseline = LokeyGridMetrics.forProfile(.maxPortrait).baseTopBarHeight * candidateBarScale
      let singleLineCeiling = max(
        Self.candidateRowHeight(candidateScale: candidateFontScale, barScale: candidateBarScale),
        unifiedBaseline
      )
      barHeight = min(max(restored, unifiedBaseline), singleLineCeiling)
    } else {
      barHeight = visibleBarHeight
    }
    let fallbackFont = Self.candidateChipFont(scale: candidateFontScale, families: candidateFontFamilies, weight: .semibold)
    return CandidateSelectionRenderer.pillFrame(
      config: candidateSelectionConfig,
      converting: converting,
      button: button,
      rawFrame: rawFrame,
      barHeight: barHeight,
      glossLineCount: glossLineCount,
      compactTopBar: usesCompactSingleLineTopBar,
      fallbackFont: fallbackFont
    )
  }

  /// 计算当前选中词块在 `candidateScrollView` 内对应的独立选中框目标矩形。
  func resolvedSelectionPillTargetFrame() -> CGRect? {
    guard let selectedIndex = activeCandidateSelectionIndex,
          stripShowsCandidates,
          !candidateScrollView.isHidden,
          candidateStrip.buttons.indices.contains(selectedIndex) else {
      return nil
    }
    let selectedButton = candidateStrip.buttons[selectedIndex]
    guard !selectedButton.isHidden else { return nil }
    let rawFrame = selectedButton.convert(selectedButton.bounds, to: candidateScrollView)
    guard rawFrame.width > 0.5, rawFrame.height > 0.5 else { return nil }
    return selectionPillFrame(for: selectedButton, rawFrame: rawFrame, converting: activeCandidateSelectionConverting)
  }

  /// 将独立选中框几何同步到当前选中词块在 `candidateScrollView` 内的精确位置与尺寸。
  func syncCandidateSelectionPillGeometry(allowWhileMorphing: Bool) {
    guard let targetFrame = resolvedSelectionPillTargetFrame() else {
      candidateSelectionPill.isHidden = true
      syncCandidateDividers(pillFrame: nil)
      return
    }
    if !allowWhileMorphing && candidateTransitionAnimator.isMorphingSelectionPill(candidateSelectionPill, toward: targetFrame) {
      return
    }
    UIView.performWithoutAnimation {
      candidateSelectionPill.isHidden = false
      if candidateSelectionPill.frame != targetFrame {
        candidateSelectionPill.frame = targetFrame
        candidateSelectionPill.layoutIfNeeded()
      }
    }
    syncCandidateDividers(pillFrame: targetFrame)
  }

  /// 将相邻候选词之间的隔断（无 / 竖线 / 圆点）同步到当前可见词块位置。
  func syncCandidateDividers(pillFrame: CGRect?) {
    let usesKeyboardStyle = candidatePalette?.usesKeyboardStyle ?? true
    let dividerStyle: CandidateDividerStyle = (usesKeyboardStyle && stripShowsCandidates && !candidateScrollView.isHidden)
      ? candidateSelectionConfig.dividerStyle
      : .none
    let hidesAdjacent = candidateSelectionConfig.style == .capsule || candidateSelectionConfig.style == .outline
    let dividerColor = candidatePalette?.text ?? activeSkin.keyForeground
    let opticalOffset: CGFloat = (usesCompactSingleLineTopBar && glossLineCount == 0)
      ? LokeyLayoutMetrics.compactTopBarOpticalOffset
      : 0
    candidateStrip.syncDividers(
      in: candidateScrollView,
      style: dividerStyle,
      selectedIndex: activeCandidateSelectionIndex,
      pillFrame: pillFrame,
      hidesAdjacentToSelection: hidesAdjacent,
      color: dividerColor,
      opticalOffset: opticalOffset
    )
  }

  func updateCandidateButton(
    _ button: KeyboardKeyButton, candidate: String, hint: String, hintSpoken: String? = nil, reading: String? = nil, glosses: [String],
    pronunciation: String? = nil,
    markers: [CandidateMarker] = [], number: Int, selected isPrimarySelected: Bool? = nil, converting: Bool, aiPlaceholder: Bool = false, source: Int = -1,
    confidentCorrection: Bool = false, skin: KeyboardTheme? = nil
  ) {
    let skin = skin ?? activeSkin
    let display = chineseOutput(candidate, source: source)
    guard var configuration = button.configuration else { return }
    let primarySelected = isPrimarySelected ?? (number == 1)
    let annotationColor = (primarySelected || converting ? candidatePalette?.selectedTranslation : nil) ?? candidatePalette?.secondary ?? skin.secondary
    if let palette = candidatePalette, !palette.usesKeyboardStyle {
      // 首选词块的选中底色、描边与左侧竖条交由下层独立浮层 `candidateSelectionPill` 承接，按钮本身保持透明，避免与形变/淡入动画耦合。
      configuration.background.customView = nil
      configuration.background.backgroundColor = primarySelected ? .clear
        : converting ? palette.selected.withAlphaComponent(0.35)
        : candidateCanvasSkin?.panelLoaded != true ? palette.surface : .clear
      configuration.background.cornerRadius = candidatePalette?.layout?.itemRadius ?? candidateCanvasSkin?.itemCornerRadius ?? 9
      configuration.background.strokeWidth = primarySelected ? 0 : (palette.layout?.borderWidth ?? 1)
      configuration.background.strokeColor = primarySelected ? nil : palette.border
      configuration.baseForegroundColor = palette.text
      button.layer.shadowOpacity = 0
    } else {
      // 首选选中底块/胶囊由下层独立 `candidateSelectionPill` 绘制；非首选词块仅在日语转换中带辅助高亮，其余直接落在键盘上。
      configuration.background.customView = nil
      configuration.background.backgroundColor = (!primarySelected && converting) ? skin.accent.withAlphaComponent(0.22) : .clear
      configuration.background.cornerRadius = CandidateSelectionConfiguration.defaultCornerRadius
      configuration.background.strokeWidth = 0
      configuration.background.strokeColor = nil
      button.layer.shadowOpacity = 0
    }
    let annotation = hint
    // A Korean Hanja's 훈음 leads the lines under it, ahead of any gloss; one with none keeps the line so the glosses stay aligned across chips.
    // 英文音标在释义下面单独一行（与 macOS、Android 相同）；还没到或查不到时留一个占位，行数不变。
    let lines = (reading.map { [$0.isEmpty ? Self.pendingGlossPlaceholder : $0] } ?? []) + glosses
      + (pronunciation.map { [$0.isEmpty ? Self.pendingGlossPlaceholder : $0] } ?? [])
    // 键盘自己的配色下，当前首选（空格会上屏的那个）就是选中项：用皮肤的 `candidateAccent`、600 字重，其余候选用按键文字色、400 字重（dc.html `mobCands`）。浅色跟随系统时 `candidateAccent` 是加深到 WCAG AA 的强调色，其余皮肤就是强调色。桌面调色板改用选中底色标出首选。
    let selected = (candidatePalette?.usesKeyboardStyle ?? true) && primarySelected
    let weight: UIFont.Weight = selected ? .semibold : .regular
    // A pinned word takes the accent colour, as it does in the Windows candidate window; chips are reused, so every other word is set back.
    let pinned = markers.contains(where: \.pinned)
    // 坐了首选的双拼纠错（`confident_correction`）同样用强调色画字；键盘自己的配色里首选本来就用 `candidateAccent` 画字，所以它的纠错注释（纠错前的拼写）和释义行也改用这个颜色，不画次要色，和没坐首选的纠错区分开。桌面调色板下首个词块画在选中底色上，调色板给了那里的颜色就照用（字用选中文字色，注释用选中翻译色、其次选中文字色），都没给才用强调色：微信外观的选中底色就是强调色，强调色的字会看不见。展开网格是同一条规则（`KeyboardCandidatePanelView.makeChip`）。
    // 当前首选词块用皮肤的 `candidateAccent`（浅色季节配色加深到 AA），其余位置的固定词仍用强调色。
    let accent = candidatePalette?.accent ?? (primarySelected ? skin.candidateAccent : skin.accent)
    let onSelectedFill = candidatePalette != nil && primarySelected
    let captionColor = confidentCorrection
      ? (onSelectedFill ? candidatePalette?.selectedTranslation ?? candidatePalette?.selectedText : nil) ?? accent : annotationColor
    configuration.baseForegroundColor = CandidateSelectionRenderer.foregroundColor(
      config: candidateSelectionConfig,
      skin: skin,
      palette: candidatePalette,
      primarySelected: primarySelected,
      pinned: pinned,
      confidentCorrection: confidentCorrection
    )
    // 在线占位行画成次要色，和真候选区分开（#6888）。
    if aiPlaceholder { configuration.baseForegroundColor = annotationColor }
    // The 훈음 is drawn whole, like an inline hint was, so the chip widens to it rather than cutting it to the gloss column; the glosses under it fit that width.
    var contentWidth: CGFloat?
    let candidateFont = Self.candidateChipFont(scale: candidateFontScale, families: candidateFontFamilies, weight: weight)
    if annotation.isEmpty && lines.isEmpty && markers.isEmpty {
      configuration.titleLineBreakMode = .byTruncatingTail
      configuration.attributedTitle = nil
      configuration.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { attributes in
        var attributes = attributes
        attributes.font = candidateFont
        return attributes
      }
      configuration.title = display
      // 槽位复用时 UIKit 可能仍按上一个短标题分配宽度，把新首选截成一个省略号。
      // 留 1 pt 给布局像素取整，避免恰好贴边时末字再被 UIKit 截掉。
      contentWidth = (display as NSString).size(withAttributes: [.font: candidateFont]).width + 1
    } else {
      configuration.titleLineBreakMode = .byWordWrapping
      // The runs below carry their own fonts; a transformer would flatten the gloss lines to the candidate size.
      configuration.titleTextAttributesTransformer = nil
      let paragraph = NSMutableParagraphStyle()
      paragraph.alignment = .natural
      paragraph.lineBreakMode = .byTruncatingTail
      var title = AttributedString(display, attributes: AttributeContainer([
        .font: candidateFont,
        .paragraphStyle: paragraph,
      ]))
      title += Self.markerRun(markers, color: annotationColor, scale: candidateFontScale)
      if !annotation.isEmpty {
        title += AttributedString(" " + annotation, attributes: AttributeContainer([
          .font: CandidateFontPreference.font(.caption1, scale: candidateFontScale), .paragraphStyle: paragraph,
          .foregroundColor: captionColor,
        ]))
      }
      if !lines.isEmpty {
        let caption = UIFont.systemFont(ofSize: Self.candidateGlossFontSize)
        let readingWidth = reading.map { ceil(($0 as NSString).size(withAttributes: [.font: caption]).width) } ?? 0
        let glossWidth = lines.map { ceil(($0 as NSString).size(withAttributes: [.font: caption]).width) }.max() ?? 0
        let content = KeyboardKeyButton.chipContentWidth(
          titleLine: max(NSAttributedString(title).size().width, readingWidth), glossLine: glossWidth,
          glossLines: lines.count, column: candidateColumnWidth())
        contentWidth = content
        for gloss in lines {
          let fitted = KeyboardKeyButton.fittedGloss(gloss, font: caption, width: content)
          title += AttributedString("\n" + fitted.text, attributes: AttributeContainer([
            .font: fitted.font, .paragraphStyle: paragraph,
            .foregroundColor: captionColor,
          ]))
        }
      } else {
        contentWidth = NSAttributedString(title).size().width + 1
      }
      configuration.attributedTitle = title
    }
    let defaultInsets = (usesCompactSingleLineTopBar && lines.isEmpty)
      ? Self.compactCandidateChipInsets
      : Self.candidateChipInsets
    configuration.contentInsets = candidatePalette?.layout?.chipInsets(fontSize: candidateFont.pointSize, fallback: defaultInsets) ?? defaultInsets
    // 被手指按过的词块，UIKit 之后再套用 configuration 会给标题挂 0.25s 的淡入淡出（`CATransition` fade），同一个位置上新旧两个词叠着渐变。候选按 #10330 立即呈现，换字放在不带动画的块里做完，外层 `renderCandidateStrip` 统一触发一次 `candidateStack.layoutIfNeeded()` 消除逐钮同步布局。
    UIView.performWithoutAnimation {
      button.configuration = configuration
      button.titleLineCount = 1 + lines.count
      pinCandidateWidth(of: button, contentWidth: contentWidth)
    }
    button.accessibilityTraits = (primarySelected && (!nineKeyQuickSymbols.isEmpty || spaceHighlightedCandidateIndex != nil))
      ? [.button, .selected]
      : [.button]
    // `hintSpoken` 是注释另有读法时的朗读文字，比如拆字的读音不是还要输入的键。
    button.accessibilityLabel = annotation.isEmpty
      ? "候选词 \(number)：\(display)"
      : "候选词 \(number)：\(display)，\(hintSpoken ?? "还需输入 \(annotation)")"
    // A Korean Hanja's 훈음 is its meaning and reading, not keys still to type.
    if let reading, !reading.isEmpty { button.accessibilityLabel? += "，训音 \(reading)" }
    for marker in markers { button.accessibilityLabel? += "，\(marker.spoken)" }
    let spoken = glosses.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
    if !spoken.isEmpty {
      button.accessibilityLabel? += "，释义 " + spoken.joined(separator: "，")
    }
    if let pronunciation, !pronunciation.isEmpty { button.accessibilityLabel? += "，\(CandidatePronunciationModel.accessibilityLabel(pronunciation))" }
    if confidentCorrection { button.accessibilityLabel? += KeyboardCandidateAnnotation.confidentCorrectionSpoken }
    // A Hanja's long press offers nothing (candidateMenuElements(at:)), so its glosses are read but not offered for insertion.
    button.accessibilityHint = spoken.isEmpty || reading != nil ? nil : "轻点输入，长按查看释义"
    if aiPlaceholder {
      button.accessibilityLabel = CandidateMarker.pendingSpoken(candidate, markers: markers)
      button.accessibilityHint = nil
    }
  }

  /// The markers as symbol attachments after the word, at the annotation's size and colour so they read as a suffix rather than as part of the candidate.
  static func markerRun(_ markers: [CandidateMarker], color: UIColor, scale: CGFloat) -> AttributedString {
    let font = CandidateFontPreference.font(.caption1, scale: scale)
    var run = AttributedString()
    for marker in markers where !marker.symbol.isEmpty {
      guard let image = UIImage(systemName: marker.symbol, withConfiguration: UIImage.SymbolConfiguration(font: font))?
        .withTintColor(color, renderingMode: .alwaysOriginal) else { continue }
      run += AttributedString(" ")
      run += AttributedString(NSAttributedString(attachment: NSTextAttachment(image: image)))
    }
    return run
  }

}
