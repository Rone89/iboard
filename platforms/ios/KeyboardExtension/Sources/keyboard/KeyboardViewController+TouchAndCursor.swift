import SwiftUI
import CoreFoundation
import UIKit

/// 退格/左滑删词、空格二维光标移动、英文触点偏移与文本上屏提交模块。
extension KeyboardViewController {
  var editsCompositionBySyllable: Bool {
    hasComposition && isChineseMode && inputScheme.editsBySyllable && !typesLetterGrid
  }

  /// 屏幕已经是待保留的前缀；首位、连积多键、选音、滑行和按音节回删都先显示完整组字。
  private var canCoalescePlainNineKeyBackspace: Bool {
    guard let stage = deferredInputSnapshot, renderedComposition, canCoalescePlainNineKeyFrame,
          !glideActive, !TouchBackspaceSyllablePreference.isEnabled, !requiresCandidateSelection,
          !currentNineKeySingleCharacter, currentNineKeyStrokes.isEmpty, visibleCaretSpelling == nil,
          visibleDiagnostic == nil, stage.commitText == nil, !currentNineKeyEditingText.isEmpty,
          currentNineKeyPreedit == currentNineKeyEditingText else { return false }
    return stage.editingText.dropLast() == currentNineKeyEditingText
  }

  func handleBackspace() {
    clearUndoDeleteShortcut()
    let hadBrowsedNineKeySpelling = lastChosenNineKeySpelling != nil
    lastChosenNineKeySpelling = nil
    if !hasComposition { spaceHighlightedCandidateIndex = nil }
    session.flushPendingCharacters()
    // 只省去普通九键末位数字那一帧。引擎照常收齐按键、真实回删并生成新候选身份。
    let skipsPendingDigit = !hadBrowsedNineKeySpelling && canCoalescePlainNineKeyBackspace
    if !skipsPendingDigit { flushDeferredInputSnapshot() }
    if hasHandwritingInk { handwritingView?.canvas.undo(); return }
    let glideAtCaret = glideOriginTracker.isGlideBeforeCaret(
      caretLetterOffset: GlideCompositionOriginTracker.caretLetterOffset(in: visibleCaretSpelling)
    )
    let usesSyllableBackspace = GlideCompositionOriginTracker.shouldUseSyllableBackspace(
      enabled: TouchBackspaceSyllablePreference.isEnabled,
      glideOnly: TouchBackspaceSyllablePreference.glideOnly,
      editsBySyllable: editsCompositionBySyllable,
      glideAtCaret: glideAtCaret
    )
    // 26 键中文滑行组字走逐字/按音节回删；纯英文滑行刚上屏整词紧接着轻点 ⌫ 时一次删掉整个滑行英文词（含智能前置空格）。
    let pendingEnglishGlideUndo: String? = !isChineseMode
      ? glideUndoTracker.consumeCommittedUndo(
        beforeCursor: textDocumentProxy.documentContextBeforeInput,
        document: KeyboardHostContext.documentIdentifier(for: textDocumentProxy))
      : nil
    glideUndoTracker.clearAll()
    lastEnglishGlideWord = nil
    playInputClick(.backspace)
    if !nineKeyQuickSymbols.isEmpty && !hasComposition {
      clearNineKeyQuickSymbols(refreshStrip: true)
      return
    }
    // Deleting document text may take the opening half of a pair with it; a backspace inside a spelling only edits the spelling.
    if !hasComposition { pairedPunctuation.clear() }
    dynamicHitboxRevertTracker.noteBackspace(now: ProcessInfo.processInfo.systemUptime)
    if !isChineseMode {
      nineKeyLastGlideUndo = nil
      if let undone = pendingEnglishGlideUndo {
        for _ in 0..<undone.count { deleteOwnBackward() }
        updateAutomaticCapitalization()
        refreshEnglishSuggestions()
        return
      }
      let document = KeyboardHostContext.documentIdentifier(for: textDocumentProxy)
      if let autocorrectUndo = englishTypingAssist.consumeAutocorrectUndo(
        beforeCursor: textDocumentProxy.documentContextBeforeInput,
        document: document
      ) {
        for _ in 0..<autocorrectUndo.deleteCount { deleteOwnBackward() }
        insertOwnText(autocorrectUndo.restoreText)
        englishCorrectionRejectedPrefix = autocorrectUndo.restoreText
        englishCorrectionRejectedDocument = document
        englishSuggestionPrefix = autocorrectUndo.restoreText
        englishSuggestionDocument = document
        englishSuggestionCorrected = false
        updateAutomaticCapitalization()
        updateCandidateStrip(preedit: "", candidates: [autocorrectUndo.restoreText, autocorrectUndo.alternativeCandidate])
        return
      }
      if englishTypingAssist.consumeDoubleSpacePeriodUndo(
        beforeCursor: textDocumentProxy.documentContextBeforeInput,
        document: document
      ) {
        deleteOwnBackward()
        deleteOwnBackward()
        insertOwnText(" ")
        updateAutomaticCapitalization()
        refreshEnglishSuggestions()
        return
      }
      englishTouchBuffer.popLast()
      deleteOwnBackward()
      refreshEnglishSuggestions()
      return
    }
    if hasComposition,
       inputScheme == .nineKey,
       !hadBrowsedNineKeySpelling,
       let glideUndo = nineKeyLastGlideUndo {
      nineKeyLastGlideUndo = nil
      if let strokeId = activeNineKeyTraceStrokeId {
        activeNineKeyTraceStrokeId = nil
        NineKeyGlideTraceRecorder.shared.recordOutcome(strokeId: strokeId, action: "rejected")
      }
      if glideUndo.expectedEditingText == currentNineKeyEditingText {
        // 优先走引擎原子按笔退格（单次 FFI 弹出最后一笔、记入避重并保留前序多笔词网格笔段）；
        // 退完仍有剩余笔段时刷新 `nineKeyLastGlideUndo`，支持连续单按 ⌫ 逐笔撤完。
        let popped = session.segmentBackspace()
        if popped.isHandled {
          render(popped)
          if !popped.editingText.isEmpty {
            nineKeyLastGlideUndo = NineKeyGlideUndoRecord.make(
              digitsBefore: "",
              editingTextAfter: popped.editingText
            )
          }
          return
        }
        if glideUndo.addedDigits >= 2 {
          if !glideUndo.hadPrefix {
            render(session.cancel())
            return
          }
          var restored = session.handleBackspace()
          for _ in 1..<glideUndo.addedDigits {
            restored = session.handleBackspace()
          }
          if restored.preedit.hasSuffix("'") {
            restored = session.handleBackspace()
          }
          render(restored)
          return
        }
      }
    } else if !hadBrowsedNineKeySpelling {
      nineKeyLastGlideUndo = nil
    }
    chineseCommitUndo = nil
    // 九键组字回删严格遵循「按音节回删」与「仅滑行输入生效」开关：
    // - 开启按音节回删且命中规则（非仅滑行，或当前光标前来自滑行）：走 `segmentBackspace()`（已确认候选拼音优先取消，未确认段按音节整段删除）；
    // - 关闭或「仅滑行输入生效」下逐键点按：走 `handleBackspace()`（已确认候选拼音仍优先取消供重选，未确认按键逐键删除）。
    let usesNineKeySyllableBackspace = hasComposition
      && isChineseMode
      && !isInLocalMode
      && inputScheme == .nineKey
      && GlideCompositionOriginTracker.shouldUseSyllableBackspace(
        enabled: TouchBackspaceSyllablePreference.isEnabled,
        glideOnly: TouchBackspaceSyllablePreference.glideOnly,
        editsBySyllable: true,
        glideAtCaret: glideAtCaret
      )
    let snapshot = (usesSyllableBackspace || usesNineKeySyllableBackspace)
      ? session.segmentBackspace()
      : session.handleBackspace()
    if skipsPendingDigit,
       !snapshot.isHandled || snapshot.commitText != nil || snapshot.diagnosticText != nil
         || snapshot.preedit != currentNineKeyPreedit || snapshot.editingText != currentNineKeyEditingText
         || snapshot.requiresCandidateSelection || !snapshot.phrasePrefix.isEmpty {
      flushDeferredInputSnapshot()
    }
    if !snapshot.isHandled {
      undoCommittedLearningIfDeleting()
      deleteOwnBackward()
      syncSurroundingContext()
    }
    render(snapshot)
  }

  /// 误上屏后紧接着回删正文时，通知引擎撤销该次上屏的新造词、调频与个人计数（不留墓碑）。
  func undoCommittedLearningIfDeleting(deletesWholeChunk: Bool = false) {
    guard isChineseMode else {
      commitLearningUndo.clear()
      return
    }
    if let undone = commitLearningUndo.consumeBeforeBackspace(
      beforeCursor: textDocumentProxy.documentContextBeforeInput,
      document: KeyboardHostContext.documentIdentifier(for: textDocumentProxy),
      now: ProcessInfo.processInfo.systemUptime,
      deletesWholeChunk: deletesWholeChunk
    ) {
      _ = session.undoLastLearning(expectedText: undone)
    }
  }

  /// Touch down counts the press once; the repeat a held key starts is the same press.
  @objc func beginBackspacePress() {
    countKeyPress(TypingKeyID.backspace)
    cancelBackspacePress()
    didRepeatBackspace = false
    backspaceRepeatSteps = 0
    scheduleBackspaceRepeat(after: BackspaceRepeatPolicy.initialDelay)
  }

  func scheduleBackspaceRepeat(after delay: TimeInterval) {
    let timer = Timer(
      timeInterval: delay,
      target: self,
      selector: #selector(repeatBackspace),
      userInfo: nil,
      repeats: false)
    RunLoop.main.add(timer, forMode: .common)
    backspaceRepeatTimer = timer
  }

  @objc func finishBackspacePress() {
    let repeated = didRepeatBackspace
    cancelBackspacePress()
    if !repeated {
      handleBackspace()
    }
  }

  @objc func cancelBackspacePress() {
    backspaceRepeatTimer?.invalidate()
    backspaceRepeatTimer = nil
    didRepeatBackspace = false
    backspaceRepeatSteps = 0
  }

  @objc func repeatBackspace() {
    let repeatStartedAt = CACurrentMediaTime()
    glideUndoTracker.clearAll()
    chineseCommitUndo = nil
    nineKeyLastGlideUndo = nil
    activeChineseRawKeys = ""
    activeEngineNextKeyWeights = nil
    englishTypingAssist.clearAll()
    lastChosenNineKeySpelling = nil
    clearNineKeyQuickSymbols(refreshStrip: true)
    backspaceRepeatSteps += 1
    // 手写板上按住 ⌫ 一笔一笔撤回笔迹，笔迹撤完这次按住就结束，不会接着删文档里已经上屏的文字；要删文字得再按一次。
    if hasHandwritingInk {
      didRepeatBackspace = true
      handleBackspace()
      if !hasHandwritingInk {
        backspaceRepeatTimer?.invalidate()
        backspaceRepeatTimer = nil
      } else {
        let target = BackspaceRepeatPolicy.interval(forStep: backspaceRepeatSteps)
        scheduleBackspaceRepeat(after: BackspaceRepeatPolicy.compensatedDelay(
          targetInterval: target, hostElapsed: CACurrentMediaTime() - repeatStartedAt))
      }
      return
    }
    // Holding backspace in a spelling takes it apart a syllable at a time, as Ctrl+Backspace does in the Windows composition, so a long spelling can be cut back to the syllable that went wrong instead of being thrown away whole. The hold ends with the composition: the repeat never carries on into text that is already in the document. Nine-key, wubi and the other schemes without lettered syllables keep the hold that clears the whole composition below.
    // A Korean syllable, a Zhuyin conversion and a Vietnamese word are text already, so a held backspace takes them apart a key at a time and carries on into the document, as the system keyboards for those languages do.
    if composesInPlace {
      didRepeatBackspace = true
      handleBackspace()
      let target = BackspaceRepeatPolicy.interval(forStep: backspaceRepeatSteps)
      scheduleBackspaceRepeat(after: BackspaceRepeatPolicy.compensatedDelay(
        targetInterval: target, hostElapsed: CACurrentMediaTime() - repeatStartedAt))
      return
    }
    if editsCompositionBySyllable {
      didRepeatBackspace = true
      playInputClick(.backspace)
      render(session.segmentBackspace())
      if !hasComposition {
        backspaceRepeatTimer?.invalidate()
        backspaceRepeatTimer = nil
      } else {
        let target = BackspaceRepeatPolicy.interval(forStep: backspaceRepeatSteps)
        scheduleBackspaceRepeat(after: BackspaceRepeatPolicy.compensatedDelay(
          targetInterval: target, hostElapsed: CACurrentMediaTime() - repeatStartedAt))
      }
      return
    }
    if !didRepeatBackspace && hasComposition {
      backspaceRepeatTimer?.invalidate()
      backspaceRepeatTimer = nil
      didRepeatBackspace = true
      playInputClick(.backspace)
      render(session.cancel())
      return
    }
    didRepeatBackspace = true
    let deletesWord = BackspaceRepeatPolicy.deletesWord(
      step: backspaceRepeatSteps,
      hasComposition: hasComposition,
      composesInPlace: composesInPlace,
      isChineseMode: isChineseMode,
      hasInk: hasHandwritingInk
    )
    if deletesWord {
      deleteWordBackward()
    } else {
      handleBackspace()
    }
    let target = BackspaceRepeatPolicy.interval(forStep: backspaceRepeatSteps, deletesWord: deletesWord)
    scheduleBackspaceRepeat(after: BackspaceRepeatPolicy.compensatedDelay(
      targetInterval: target, hostElapsed: CACurrentMediaTime() - repeatStartedAt))
  }

  func deleteWordBackward() {
    clearUndoDeleteShortcut()
    playInputClick(.backspace)
    pairedPunctuation.clear()
    undoCommittedLearningIfDeleting(deletesWholeChunk: true)
    let count = BackspaceRepeatPolicy.wordDeleteCount(beforeCursor: textDocumentProxy.documentContextBeforeInput)
    for _ in 0..<count {
      textDocumentProxy.deleteBackward()
    }
    noteOwnEdit()
    refreshEnglishSuggestions()
  }

  /// 退格键左滑删除手势：组字中一次清掉整段组字，非组字时按距离渐进升级删除粒度（词/短句 → 整句 → 整行），
  /// 支持右拉刹车停删并在工具栏露出「撤销删除」胶囊。
  @objc func handleBackspaceSwipePan(_ pan: UIPanGestureRecognizer) {
    let translationX = pan.translation(in: view).x
    switch pan.state {
    case .began:
      cancelBackspacePress()
      clearUndoDeleteShortcut()
      let document = KeyboardHostContext.documentIdentifier(for: textDocumentProxy)
      backspaceSwipeSession.begin(at: translationX, document: document)
    case .changed:
      let blocks = backspaceSwipeSession.advanceBlocks(to: translationX)
      for block in blocks {
        performBackspaceSwipeDeleteStep(granularity: block)
      }
    case .ended:
      if backspaceSwipeSession.shouldTriggerFlickOnEnd(at: translationX, velocityX: pan.velocity(in: view).x) {
        performBackspaceSwipeDeleteStep(granularity: .word)
      }
      let record = backspaceSwipeSession.finish(allowsUndoRecord: !isCredentialField)
      if let record {
        showUndoDeleteShortcut(record)
      }
    case .cancelled, .failed:
      let record = backspaceSwipeSession.finish(allowsUndoRecord: !isCredentialField)
      if let record {
        showUndoDeleteShortcut(record)
      }
    default:
      break
    }
  }

  func performBackspaceSwipeDeleteStep(granularity: BackspaceSwipeDeleteBlock = .word) {
    glideUndoTracker.clearAll()
    lastEnglishGlideWord = nil
    nineKeyLastGlideUndo = nil
    englishTypingAssist.clearAll()
    lastChosenNineKeySpelling = nil
    clearNineKeyQuickSymbols(refreshStrip: true)
    session.flushPendingCharacters()
    flushDeferredInputSnapshot()
    if hasComposition {
      backspaceSwipeSession.markClearedComposition()
      emitSpecialKeyFeedback(soundClass: .backspace, hapticEvent: .swipeDelete)
      render(discardComposition())
      return
    }
    guard let chunk = BackspaceSwipeDeletePolicy.chunkToDelete(
      beforeCursor: textDocumentProxy.documentContextBeforeInput,
      granularity: granularity
    ), !chunk.isEmpty else { return }
    pairedPunctuation.clear()
    undoCommittedLearningIfDeleting(deletesWholeChunk: true)
    showInlineComposition("")
    for _ in 0..<chunk.count {
      textDocumentProxy.deleteBackward()
    }
    noteOwnEdit()
    backspaceSwipeSession.recordDeletedChunk(chunk)
    emitSpecialKeyFeedback(soundClass: .backspace, hapticEvent: .swipeDelete)
    if !isChineseMode {
      refreshEnglishSuggestions()
    }
  }

  func showUndoDeleteShortcut(_ record: BackspaceUndoRecord) {
    undoDeleteRecord = record
    undoDeleteShortcut.configure(record: record)
    undoDeleteShortcut.isHidden = false
    quickPasteShortcut.isHidden = true
  }

  func clearUndoDeleteShortcut() {
    guard undoDeleteRecord != nil else { return }
    undoDeleteRecord = nil
    undoDeleteShortcut.isHidden = true
    undoDeleteShortcut.configure(record: nil)
    refreshQuickPasteShortcut()
  }

  func performUndoDelete() {
    guard let record = undoDeleteRecord else { return }
    clearUndoDeleteShortcut()
    emitSpecialKeyFeedback(soundClass: .standard, hapticEvent: .undo)
    insertOwnText(record.deletedText)
    if !isChineseMode {
      refreshEnglishSuggestions()
    }
  }

  /// 退格左滑删除与撤销按钮的组合声振反馈：声音按 `KeySoundPackPolicy`，震动走专属 CoreHaptics 脉冲（不支持时回退原生反馈）。
  func emitSpecialKeyFeedback(soundClass: KeySoundClass, hapticEvent: KeyboardHapticsEngine.EventKind) {
    if let wantedKeySoundPack, keySounds.loaded == nil {
      keySounds.want(wantedKeySoundPack)
    }
    let secure = (soundClass != .standard || keySounds.loaded?.isMelody == true) && isCredentialField
    let playback = KeySoundPackPolicy.playback(
      soundEnabled: soundEnabled, wanted: wantedKeySoundPack, loaded: keySounds.loaded,
      keyClass: soundClass, secure: secure)
    switch playback {
    case .silent: break
    case .system: UIDevice.current.playInputClick()
    case .sample:
      if !keySounds.play(keyClass: soundClass, secure: secure, tuning: keySoundTuning) {
        UIDevice.current.playInputClick()
      }
    }
    if hapticsEnabled {
      let profile = hapticProfile
      if !hapticsEngine.play(profile: profile, event: hapticEvent) {
        triggerFallbackImpact(profile: profile)
      }
    }
  }

  // Space means "commit the leading candidate". The strip no longer pages, so the leading chip is
  // always the engine's first and commitCandidate is that candidate. It also reports itself
  // unhandled when there is nothing to commit, which is what tells the caller to insert its space.
  // Return and the language switch end the whole composition through CompositionBoundaryPolicy instead.
  func commitVisibleCandidate() -> MetasequoiaInputSnapshot {
    return session.commitCandidate()
  }

  func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
    let anySwipeSelectionActive = spaceCandidateSwipe.isActive || nineKeySpellingSwipe.isActive
    if gestureRecognizer.name == "backspaceSwipeDelete", let pan = gestureRecognizer as? UIPanGestureRecognizer {
      guard !cursorMovement.isActive, !anySwipeSelectionActive, !didRepeatBackspace,
            !hasHandwritingInk else { return false }
      return BackspaceSwipeDeletePolicy.shouldBegin(velocity: pan.velocity(in: view))
    }
    if gestureRecognizer.name == "keyboardCursorPan", let pan = gestureRecognizer as? UIPanGestureRecognizer {
      let velocity = pan.velocity(in: view)
      return cursorSwipeAllowed && !cursorMovement.isActive && !anySwipeSelectionActive
        && velocity.x.isFinite && velocity.y.isFinite && abs(velocity.x) > abs(velocity.y)
    }
    if gestureRecognizer.name == "boardSwipeDismissPan", let pan = gestureRecognizer as? UIPanGestureRecognizer {
      guard nineKeyHoldPopup == nil, !shiftChordSession.isHeld, !symbolSlideSession.isTracking,
            !anySwipeSelectionActive else { return false }
      return BoardSwipeDismissPolicy.shouldBegin(
        velocity: pan.velocity(in: view),
        enabled: boardSwipeDismissEnabled,
        hasComposition: hasComposition,
        isGliding: glideActive,
        isMovingCursor: cursorMovement.isActive,
        isInLocalMode: isInLocalMode,
        hasHandwritingInk: hasHandwritingInk
      )
    }
    if gestureRecognizer.name == "spaceVoiceHold" {
      return (spaceVoiceArmed || (!spaceVoiceEnabled && !hasHandwritingInk))
        && !cursorMovement.isActive && !anySwipeSelectionActive
    }
    if gestureRecognizer.name == "layoutToggleSymbolsHold" {
      return !showsSymbols || (numberPadShown && (inputContext.keyboardType == .decimalPad || inputContext.keyboardType == .phonePad))
    }
    if gestureRecognizer is EighteenKeySwipeGestureRecognizer { return typesEighteenKeyShuangpin && !showsSymbols }
    if gestureRecognizer.name == "nineKeyDigitHold" { return !showsSymbols && !glideActive && !anySwipeSelectionActive }
    if gestureRecognizer.name == "nineKeySpellingPan", let pan = gestureRecognizer as? UIPanGestureRecognizer {
      guard !cursorMovement.isActive, !anySwipeSelectionActive,
            !glideActive, canSwipeNineKeySpelling else { return false }
      let velocity = pan.velocity(in: view)
      return velocity.x.isFinite && velocity.y.isFinite && abs(velocity.x) > abs(velocity.y)
    }
    guard gestureRecognizer.name == "spaceCursorPan", let pan = gestureRecognizer as? UIPanGestureRecognizer else { return true }
    let velocity = pan.velocity(in: view)
    return !cursorMovement.isActive && !anySwipeSelectionActive
      && velocity.x.isFinite && velocity.y.isFinite && abs(velocity.x) > abs(velocity.y)
  }

  func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive event: UIEvent) -> Bool {
    guard gestureRecognizer.name == "keyboardCursorPan", let touches = event.allTouches else { return true }
    let active = touches.filter { $0.phase != .ended && $0.phase != .cancelled }
    // 事件回调先于起点过滤，空格等功能键的第二指也必须参与单指裁决。
    if active.count > 1 {
      cursorSwipeHadMultipleTouches = true
      endKeyboardCursorSwipe(cancelGesture: false)
      gestureRecognizer.isEnabled = false
      gestureRecognizer.isEnabled = cursorSwipeEnabled
      return false
    }
    // 只有新的单指序列才能解锁；第二指抬起后，旧首指继续移动仍不能开始横滑。
    if active.count == 1, active.first?.phase == .began { cursorSwipeHadMultipleTouches = false }
    return true
  }

  func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
    if gestureRecognizer === candidateStripExpandSwipe {
      guard !expandCandidatesButton.isHidden, let touched = touch.view else { return false }
      return !touched.isDescendant(of: closePredictionButton)
        && !touched.isDescendant(of: exitLocalModeButton)
        && !touched.isDescendant(of: hanjaButton)
    }
    if gestureRecognizer.name == "boardSwipeDismissPan" {
      guard boardSwipeDismissEnabled, !hasComposition, !glideActive, !cursorMovement.isActive,
            !hasHandwritingInk, !replyKeyboardShown,
            nineKeyHoldPopup == nil, !shiftChordSession.isHeld, !symbolSlideSession.isTracking,
            let root = keyboardRoot as? KeyAreaStackView,
            let touched = touch.view, touched.isDescendant(of: root),
            !root.gapRoutingExclusions.contains(where: { touched.isDescendant(of: $0) }),
            !(japaneseKeys.map { touched.isDescendant(of: $0) } ?? false) else { return false }
      var node: UIView? = touched
      while let current = node, current !== root {
        if current is UIScrollView { return false }
        if let key = current as? KeyboardKeyButton {
          // 开启下滑角标或滑行输入武装时，避让可触发对应手势的字母/九键，防止抢走垂直滑行或下滑符号。
          if glideTypingArmed && !key.isFunctionKey && !spaceKeys.contains(where: { $0 === key }) {
            return false
          }
          if swipeSymbolsEnabled && swipeSymbolsDirection == .down && key.cornerHint != nil {
            return false
          }
          if key.nineKeySwipeDigit != nil && NineKeySwipeDigits.mirrored != .off {
            return false
          }
          break
        }
        node = current.superview
      }
      return true
    }
    guard gestureRecognizer.name == "keyboardCursorPan" else { return true }
    guard cursorSwipeEnabled, let root = keyboardRoot as? KeyAreaStackView,
          let touched = touch.view, touched.isDescendant(of: root),
          !(japaneseKeys.map { touched.isDescendant(of: $0) } ?? false),
          // iPad 单手的侧边数字键盘不挂横滑光标，那里的横滑照常是按键。
          !touched.isDescendant(of: oneHandSidePad),
          !root.gapRoutingExclusions.contains(where: { touched.isDescendant(of: $0) }) else { return false }
    var node: UIView? = touched
    while let current = node, current !== root {
      if let key = current as? KeyboardKeyButton {
        guard !key.isFunctionKey, !spaceKeys.contains(where: { $0 === key }) else { return false }
        // 18 键双拼两个字母的键自己接横滑选字母，不再移动光标。
        if typesEighteenKeyShuangpin && key.gestureRecognizers?.contains(where: { $0 is EighteenKeySwipeGestureRecognizer }) == true {
          return false
        }
        // 九键全拼字母层的 1 打开标点，数字层和双拼的 1 才输入字符。
        return showsSymbols || inputScheme == .nineKeyShuangpin
          || !nineKeyGridKeys.contains(where: { $0.button === key && $0.digit == 1 })
      }
      node = current.superview
    }
    return false
  }

  func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                         shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
    guard gestureRecognizer === candidateStripExpandSwipe else { return false }
    return otherGestureRecognizer === candidateScrollView.panGestureRecognizer
      || otherGestureRecognizer === readingSpellingScrollView.panGestureRecognizer
      || otherGestureRecognizer === nineKeyStripSpellingBar.scrollView.panGestureRecognizer
      || otherGestureRecognizer === nativeNineKeyTopSpellingBar.scrollView.panGestureRecognizer
  }

  func moveCompositionCaret(by offset: Int, bySegment: Bool = false) {
    guard offset != 0 else { return }
    glideUndoTracker.clearActiveGlideComposition()
    nineKeyLastGlideUndo = nil
    var snapshot: MetasequoiaInputSnapshot?
    for _ in 0..<min(abs(offset), 64) {
      if bySegment {
        snapshot = offset < 0 ? session.moveCaretLeftBySegment() : session.moveCaretRightBySegment()
      } else {
        snapshot = offset < 0 ? session.moveCaretLeft() : session.moveCaretRight()
      }
    }
    if let snapshot { render(snapshot) }
  }

  func moveCursor(by offset: Int) {
    guard offset != 0 else { return }
    clearUndoDeleteShortcut()
    glideUndoTracker.clearAll()
    lastEnglishGlideWord = nil
    nineKeyLastGlideUndo = nil
    englishTypingAssist.clearAll()
    lastChosenNineKeySpelling = nil
    clearNineKeyQuickSymbols(refreshStrip: true)
    guard let document = KeyboardHostContext.documentIdentifier(for: textDocumentProxy) else { return }
    if hasComposition { render(session.finishComposition()) }
    guard KeyboardHostContext.documentIdentifier(for: textDocumentProxy) == document else { return }
    pairedPunctuation.clear()
    textDocumentProxy.adjustTextPosition(byCharacterOffset: offset)
    noteOwnEdit()
  }

  /// 当前候选栏实际可见词数，与 `renderCandidateStrip` 展示切片保持一致。
  var activeStripCandidateCount: Int {
    guard activeGlideLivePreview == nil else { return 0 }
    if !visibleEmailSuffixes.isEmpty { return visibleEmailSuffixes.count }
    if !nineKeyQuickSymbols.isEmpty { return nineKeyQuickSymbols.count }
    return min(visibleCandidates.count, candidatePageSize)
  }

  /// 当前布局是否支持「左右滑动空格切换候选词」（覆盖 26 键中/英与九键，不含手写/日/韩/注音/14/18 键）。
  var supportsSpaceCandidateSwipeLayout: Bool {
    guard !hasHandwritingInk, !replyKeyboardShown, !usesLetterGrid,
          !typesZhuyin, !typesKorean, !inputScheme.isJapanese else { return false }
    if !isChineseMode { return !showsSymbols }
    if inputScheme.isMandarinNineKey {
      if let native = iosNativeNineKeyView, !native.isHidden {
        return !native.isNumericMode || !nineKeyQuickSymbols.isEmpty
      }
      return !showsSymbols || !nineKeyQuickSymbols.isEmpty
    }
    return !showsSymbols && inputScheme != .handwriting && inputScheme != .stroke
  }

  var canStartSpaceCandidateSwipe: Bool {
    SpaceCandidateSwipePolicy.canSwipeSpaceCandidates(
      enabled: spaceSwipeCandidateEnabled,
      supportsLayout: supportsSpaceCandidateSwipeLayout,
      panelOpen: candidatePanel != nil,
      candidateCount: activeStripCandidateCount
    )
  }

  var canSwipeNineKeySpelling: Bool {
    if !nineKeyQuickSymbols.isEmpty { return nineKeyQuickSymbols.count >= 2 }
    guard hasComposition, inputScheme.isMandarinNineKey, !nineKeyPanelStrokeMode else { return false }
    if let native = iosNativeNineKeyView, !native.isHidden, native.isNumericMode { return false }
    return !visibleTopBarNineKeySpellings.isEmpty
  }

  func installNineKeySpellingPan(on button: UIButton) {
    let pan = UIPanGestureRecognizer(target: self, action: #selector(handleNineKeySpellingPan(_:)))
    pan.name = "nineKeySpellingPan"
    pan.maximumNumberOfTouches = 1
    pan.cancelsTouchesInView = true
    pan.delegate = self
    button.addGestureRecognizer(pan)
  }

  func scrollHighlightedCandidateIntoView(at index: Int) {
    guard candidateStrip.buttons.indices.contains(index) else { return }
    let targetButton = candidateStrip.buttons[index]
    guard !targetButton.isHidden,
          candidateScrollView.bounds.width > 0,
          candidateScrollView.contentSize.width > candidateScrollView.bounds.width else { return }
    let targetRect = targetButton.convert(targetButton.bounds, to: candidateScrollView)
      .insetBy(dx: -16, dy: 0)
    candidateScrollView.scrollRectToVisible(targetRect, animated: true)
  }

  func setSpaceCandidateSwipeVisuals(active: Bool, space: UIButton?) {
    if let native = iosNativeNineKeyView, space === native.spaceButton {
      native.setSpaceCursorTitle(active ? "选候选词" : nil)
    } else if active, let space, var configuration = space.configuration {
      configuration.title = "选候选词"
      configuration.image = nil
      space.configuration = configuration
    }
    (space as? KeyboardKeyButton)?.isCursorTrackpadActive = active
    if !active {
      updateSpaceKeyTitle()
    }
  }

  func cancelSpaceCandidateSwipe(clearSelection: Bool) {
    if spaceCandidateSwipe.isActive {
      let button = spaceCandidateSwipeButton
      spaceCandidateSwipe.cancel()
      spaceCandidateSwipeButton = nil
      setSpaceCandidateSwipeVisuals(active: false, space: button)
    }
    if clearSelection {
      spaceHighlightedCandidateIndex = nil
    }
  }

  func cancelNineKeySpellingSwipe() {
    guard nineKeySpellingSwipe.isActive else { return }
    let button = activeSpellingSwipeButton
    nineKeySpellingSwipe.cancel()
    activeSpellingSwipeButton = nil
    (button as? KeyboardKeyButton)?.isCursorTrackpadActive = false
    if let native = iosNativeNineKeyView, button === native.spellingToggleButton {
      native.setSpellingSwipeTitle(nil)
    } else if let button, var configuration = button.configuration {
      configuration.title = "选拼音"
      button.configuration = configuration
    }
  }

  func triggerSwipeStepHaptic(isStart: Bool) {
    guard hapticsEnabled else { return }
    if isStart {
      cursorSelectionFeedback.prepare()
      let profile = hapticProfile
      if !hapticsEngine.play(profile: profile, event: .glideStart) {
        triggerFallbackImpact(profile: profile)
      }
    } else if !hapticsEngine.play(profile: hapticProfile, event: .cursorTick) {
      cursorSelectionFeedback.selectionChanged()
    }
  }

  @objc func handleSpacePan(_ pan: UIPanGestureRecognizer) {
    let translation = pan.translation(in: view)
    let position = translation.x
    let space = pan.view as? UIButton
    if spaceCandidateSwipe.isActive || (pan.state == .began && canStartSpaceCandidateSwipe) {
      handleSpaceCandidateSwipe(pan.state, at: position, space: space)
      return
    }
    handleSpaceCursorMovement(
      pan.state,
      at: position,
      verticalPosition: translation.y,
      velocity: pan.velocity(in: view).x,
      space: space
    )
  }

  func handleSpaceCandidateSwipe(_ state: UIGestureRecognizer.State, at position: CGFloat, space: UIButton?) {
    switch state {
    case .began:
      spaceCandidateSwipe.begin(at: position, sensitivity: spaceCursorSensitivity)
      spaceCandidateSwipeButton = space
      setSpaceCandidateSwipeVisuals(active: true, space: space)
      triggerSwipeStepHaptic(isStart: true)
    case .changed:
      let steps = spaceCandidateSwipe.advance(to: position)
      guard steps != 0 else { return }
      if !nineKeyQuickSymbols.isEmpty {
        let current = nineKeyQuickSymbols.indices.contains(nineKeyQuickSymbolIndex) ? nineKeyQuickSymbolIndex : 0
        guard let next = SpaceCandidateSwipePolicy.steppedCandidateIndex(
          current: current, delta: steps, count: nineKeyQuickSymbols.count),
          next != current else { return }
        nineKeyQuickSymbolIndex = next
        renderCandidateStrip()
        scrollHighlightedCandidateIntoView(at: next)
        triggerSwipeStepHaptic(isStart: false)
        return
      }
      let count = activeStripCandidateCount
      guard count > 0 else {
        cancelSpaceCandidateSwipe(clearSelection: true)
        return
      }
      let previous = spaceHighlightedCandidateIndex ?? 0
      guard let next = SpaceCandidateSwipePolicy.steppedCandidateIndex(
        current: spaceHighlightedCandidateIndex, delta: steps, count: count),
        next != previous else { return }
      spaceHighlightedCandidateIndex = next
      renderCandidateStrip()
      scrollHighlightedCandidateIntoView(at: next)
      triggerSwipeStepHaptic(isStart: false)
    case .ended, .cancelled, .failed:
      // 松手保持当前高亮候选，等待用户轻点空格确认上屏。
      cancelSpaceCandidateSwipe(clearSelection: false)
    default: break
    }
  }

  @objc func handleNineKeySpellingPan(_ pan: UIPanGestureRecognizer) {
    let position = pan.translation(in: view).x
    let button = pan.view as? UIButton
    switch pan.state {
    case .began:
      nineKeySpellingSwipe.begin(at: position, sensitivity: spaceCursorSensitivity)
      activeSpellingSwipeButton = button
      (button as? KeyboardKeyButton)?.isCursorTrackpadActive = true
      triggerSwipeStepHaptic(isStart: true)
    case .changed:
      let steps = nineKeySpellingSwipe.advance(to: position)
      guard steps != 0 else { return }
      if !nineKeyQuickSymbols.isEmpty {
        let current = nineKeyQuickSymbols.indices.contains(nineKeyQuickSymbolIndex) ? nineKeyQuickSymbolIndex : 0
        guard let next = SpaceCandidateSwipePolicy.steppedCandidateIndex(
          current: current, delta: steps, count: nineKeyQuickSymbols.count),
          next != current else { return }
        nineKeyQuickSymbolIndex = next
        renderCandidateStrip()
        scrollHighlightedCandidateIntoView(at: next)
        triggerSwipeStepHaptic(isStart: false)
        return
      }
      if let selectedTitle = stepNineKeySpelling(by: steps) {
        if let native = iosNativeNineKeyView, button === native.spellingToggleButton {
          native.setSpellingSwipeTitle(selectedTitle)
        } else if let button, var configuration = button.configuration {
          configuration.title = selectedTitle
          button.configuration = configuration
        }
        triggerSwipeStepHaptic(isStart: false)
      }
    case .ended, .cancelled, .failed:
      cancelNineKeySpellingSwipe()
    default: break
    }
  }

  /// 按横向步进在当前九键候选拼音列表里左右切换（原地浏览，不提前锁定跳段）；返回切换后的显示拼音文本。
  @discardableResult
  func stepNineKeySpelling(by delta: Int) -> String? {
    guard hasComposition, !currentNineKeySpellings.isEmpty, delta != 0 else { return nil }
    let displayedItems = visibleTopBarNineKeySpellings
    guard !displayedItems.isEmpty else { return nil }
    let lastChosen = lastChosenNineKeySpelling.map { ($0.spelling, $0.spellings, $0.isBrowsing) }
    let rawSelected = NineKeySpellingCyclePolicy.selectedIndex(
      in: currentNineKeySpellings,
      preedit: currentNineKeyPreedit,
      reading: currentNineKeyReading,
      lastChosen: lastChosen)
    let currentDisplayed = NineKeySpellingCyclePolicy.displayedSelectedIndex(
      in: displayedItems,
      rawSelectedIndex: rawSelected,
      rawSpellings: currentNineKeySpellings)
    guard let nextDisplayed = SpaceCandidateSwipePolicy.steppedSpellingIndex(
      current: currentDisplayed, delta: delta, count: displayedItems.count),
      nextDisplayed != currentDisplayed,
      displayedItems.indices.contains(nextDisplayed) else { return nil }
    browseVisibleNineKeySpelling(at: UInt(displayedItems[nextDisplayed].engineIndex))
    return displayedItems[nextDisplayed].title
  }

  /// 拖动和长按共用步进、文档身份检查与结束清理，慢速编辑始终按字母移动拼音光标；文档光标态支持温和的 2D 纵向换行移动。
  func handleSpaceCursorMovement(_ state: UIGestureRecognizer.State, at position: CGFloat,
                                         verticalPosition: CGFloat? = nil,
                                         velocity: CGFloat, space: UIButton?) {
    guard let document = KeyboardHostContext.documentIdentifier(for: textDocumentProxy) else {
      cursorMovement.cancel()
      cursorVerticalStepper.cancel()
      setSpaceCursorDimmed(false)
      updateSpaceKeyTitle()
      return
    }
    switch state {
    case .began:
      cursorMovement.begin(at: position, document: document, sensitivity: spaceCursorSensitivity)
      // While spelling, the drag edits the spelling: the caret walks through the pinyin as ← / → do in the Windows composition, and typing or backspace then acts there. A Japanese reading keeps ending the composition, because its conversion owns the space key.
      // A Korean syllable, a Zhuyin conversion and a Vietnamese word have no caret inside them either, so the drag finishes them and moves the document caret.
      // 14 键、18 键（全拼、双拼、五笔）的拼写是各组的组码字母（`editing_text`），读音行显示的是引擎给的读音，光标走进组码会把读音换成 `bug|ao` 这样的组码，所以与 Android 一样先结束组字（上屏首选），再移动文档光标。
      spaceDragEditsComposition = hasComposition && inputScheme.hasSpellingCaret && !typesLetterGrid
      if hasComposition && !spaceDragEditsComposition { render(session.finishComposition()) }
      if !spaceDragEditsComposition, let verticalPosition {
        cursorVerticalStepper.begin(at: verticalPosition, document: document, sensitivity: spaceCursorSensitivity)
      } else {
        cursorVerticalStepper.cancel()
      }
      // 分离式键盘有两个空格，只给正在拖的那个换标题；结束时 updateSpaceKeyTitle 把两个及原生九键空格都还原。
      // 拖动时的标签单独显示、不带麦克风，与 Android 的临时空格标签一致。
      let cursorTitle = spaceDragEditsComposition ? "移动拼音光标" : "移动光标"
      if let native = iosNativeNineKeyView, space === native.spaceButton {
        native.setSpaceCursorTitle(cursorTitle)
      } else if let space, var configuration = space.configuration {
        configuration.title = cursorTitle
        configuration.image = nil
        space.configuration = configuration
      }
      setSpaceCursorDimmed(true, activeSpace: space as? KeyboardKeyButton)
      if hapticsEnabled {
        cursorSelectionFeedback.prepare()
        let profile = hapticProfile
        if !hapticsEngine.play(profile: profile, event: .glideStart) {
          triggerFallbackImpact(profile: profile)
        }
      }
    case .changed:
      let steps = cursorMovement.advance(to: position, document: document)
      var movedAny = steps != 0
      if spaceDragEditsComposition && hasComposition {
        moveCompositionCaret(
          by: steps,
          bySegment: inputScheme.editsBySyllable && SpaceCursorMovement.movesBySegment(velocity: velocity))
      } else {
        moveCursor(by: steps)
        if let verticalPosition {
          let vSteps = cursorVerticalStepper.advance(to: verticalPosition, document: document)
          if vSteps != 0 {
            moveCursorVertically(byLines: vSteps)
            movedAny = true
          }
        }
      }
      if movedAny && hapticsEnabled {
        if !hapticsEngine.play(profile: hapticProfile, event: .cursorTick) {
          cursorSelectionFeedback.selectionChanged()
        }
      }
      if !cursorMovement.isActive {
        cursorVerticalStepper.cancel()
        setSpaceCursorDimmed(false)
        updateSpaceKeyTitle()
      }
    case .ended, .cancelled, .failed:
      cursorMovement.cancel()
      cursorVerticalStepper.cancel()
      setSpaceCursorDimmed(false)
      updateSpaceKeyTitle()
    default: break
    }
  }

  /// 按 `TextCursorEditingPolicy` 逐行上下移动文档光标（正数向下、负数向上）。
  func moveCursorVertically(byLines lines: Int) {
    guard lines != 0 else { return }
    let stepCount = min(abs(lines), 6)
    let downward = lines > 0
    for _ in 0..<stepCount {
      let before = textDocumentProxy.documentContextBeforeInput ?? ""
      let after = textDocumentProxy.documentContextAfterInput ?? ""
      let offset = downward
        ? TextCursorEditingPolicy.moveDownOffset(beforeCursor: before, afterCursor: after)
        : TextCursorEditingPolicy.moveUpOffset(beforeCursor: before)
      guard offset != 0 else { break }
      moveCursor(by: offset)
    }
  }

  /// 空格轨道板拖动期间适度淡出周围按键并施加轻柔压陷缩放，仅保留正在拖动的空格视觉聚焦与轨道板锁定态（覆盖 26 键、传统九键与原生九键等全部键面）。
  func setSpaceCursorDimmed(_ dimmed: Bool, activeSpace: KeyboardKeyButton? = nil) {
    let nativeSpace = iosNativeNineKeyView?.spaceButton as? KeyboardKeyButton
    let fallbackSpace: KeyboardKeyButton? = (iosNativeNineKeyView?.isHidden == false)
      ? (nativeSpace ?? (spaceButton as? KeyboardKeyButton))
      : (spaceButton as? KeyboardKeyButton)
    let targetSpace = dimmed ? (activeSpace ?? fallbackSpace) : nil
    let allSpaces = spaceKeys.compactMap({ $0 as? KeyboardKeyButton }) + [nativeSpace].compactMap { $0 }
    for key in allSpaces {
      key.isCursorTrackpadActive = dimmed && (key === targetSpace)
    }
    guard spaceCursorDimmed != dimmed else { return }
    spaceCursorDimmed = dimmed
    let targetAlpha: CGFloat = dimmed ? 0.28 : 1
    let targetTransform: CGAffineTransform = (dimmed && !UIAccessibility.isReduceMotionEnabled)
      ? CGAffineTransform(scaleX: 0.985, y: 0.985)
      : .identity
    let rows: [UIView] = ([numberRowView, symbolExtraRowView, nineKeyContainer] as [UIView?]).compactMap { $0 }
      + letterRowViews + symbolRowViews + symbolLayerRowViews
      + fourteenKeyRowViews + eighteenKeyRowViews + zhuyinRowViews
    let actionSiblings = (actionRow?.arrangedSubviews ?? []).filter { $0 !== spaceButton && $0 !== splitSpaceButton }
    let nativeNineKeySiblings = iosNativeNineKeyView?.spaceCursorDimmedViews ?? []
    UIView.animate(withDuration: 0.12, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction]) {
      for view in rows + actionSiblings + nativeNineKeySiblings {
        view.alpha = targetAlpha
        view.transform = targetTransform
      }
    }
  }

  /// 当前是否处于拼音九键 `2..9` 字母层且应启用语言模型驱动动态热区（同时覆盖标准九键与「iOS 原生」十键视图，数字层自动关闭）。
  var isNineKeyDynamicHitboxActive: Bool {
    guard isChineseMode, inputScheme == .nineKey, !showsSymbols, !isInLocalMode, !replyKeyboardShown else {
      return false
    }
    if let native = iosNativeNineKeyView, !native.isHidden {
      return !native.isNumericMode
    }
    return !nineKeyContainer.isHidden && !(nineGrid?.isHidden ?? true) && nineKeyGridKeys.count >= 9
  }

  /// 查找当前可见九键视图中对应 `control` 的数字（`2...9`），非九键字母层或非 2–9 键返回 `nil`。
  func nineKeyDynamicDigit(for control: UIControl) -> Int? {
    guard isNineKeyDynamicHitboxActive else { return nil }
    if let native = iosNativeNineKeyView, !native.isHidden {
      for digit in 2...9 where native.digitButtons[digit] === control {
        return digit
      }
      return nil
    }
    return nineKeyGridKeys.first(where: { (2...9).contains($0.digit) && $0.button === control })?.digit
  }

  /// 当前可见九键 `2..9` 按钮列表，供动态热区邻键裁决复用。
  func visibleNineKeyDynamicButtons() -> [UIControl] {
    guard isNineKeyDynamicHitboxActive else { return [] }
    if let native = iosNativeNineKeyView, !native.isHidden {
      return (2...9).compactMap { native.digitButtons[$0] }
    }
    return nineKeyGridKeys.compactMap { (2...9).contains($0.digit) ? $0.button : nil }
  }

  /// 挂接个人触点偏移在线学习器、命中容差档位与 26 键/九键语言模型驱动动态热区到键区根视图。
  func configureTouchHitTuning(on root: KeyAreaStackView) {
    root.touchTargetTolerance = touchTargetTolerance
    root.virtualKeyOffset = { [weak self] control, frame in
      guard let self, self.adaptiveTouchOffsetEnabled,
            !self.isCredentialField, !self.isVoiceOverRunning(),
            let key = self.learnedTouchOffsetKey(for: control) else { return .zero }
      return self.touchOffsetTrainer.offset(forKey: key, keyFrame: frame, posture: self.currentTouchPosture)
    }
    root.dynamicHitboxWeights = { [weak self] in
      guard let self, !self.isCredentialField, !self.isVoiceOverRunning(),
            !self.showsSymbols, !self.isInLocalMode, !self.replyKeyboardShown,
            !self.usesLetterGrid else { return nil }
      if self.isChineseMode {
        if self.inputScheme == .quanpin {
          return DynamicKeyHitboxPredictor.blend(
            engineWeights: self.activeEngineNextKeyWeights,
            fallbackWeights: DynamicKeyHitboxPredictor.quanpinWeights(for: self.activeChineseRawKeys)
          )
        }
        if self.isNineKeyDynamicHitboxActive {
          let rawDigits = self.visiblePreedit.hasSuffix("'")
            ? (self.activeChineseRawKeys + "'")
            : self.activeChineseRawKeys
          return DynamicKeyHitboxPredictor.blend(
            engineWeights: self.activeEngineNextKeyWeights,
            fallbackWeights: DynamicKeyHitboxPredictor.nineKeyWeights(for: rawDigits)
          )
        }
        if self.typesShuangpinLetters {
          return DynamicKeyHitboxPredictor.blend(
            engineWeights: self.activeEngineNextKeyWeights,
            fallbackWeights: DynamicKeyHitboxPredictor.shuangpinWeights(for: self.activeChineseRawKeys)
          )
        }
        return nil
      }
      let completions = self.visibleCandidatesArePrediction ? [] : self.visibleCandidates
      return DynamicKeyHitboxPredictor.englishWeights(for: self.englishWordBeforeCursor, completions: completions)
    }
    root.dynamicHitboxLetterIndex = { [weak self] control in
      guard let self else { return nil }
      if self.isNineKeyDynamicHitboxActive {
        guard let digit = self.nineKeyDynamicDigit(for: control) else { return nil }
        return GlideTyping.nineKeyRepresentativeIndex(forDigit: digit)
      }
      guard let entry = self.letterButtons.first(where: { $0.button === control }),
            let scalar = entry.lowercase.unicodeScalars.first,
            scalar.value >= 97, scalar.value <= 122 else { return nil }
      return Int(scalar.value - 97)
    }
    root.dynamicHitboxRevertKey = { [weak self] control in
      guard let self else { return nil }
      if self.isNineKeyDynamicHitboxActive {
        guard let digit = self.nineKeyDynamicDigit(for: control) else { return nil }
        return DynamicHitboxRevertTracker.nineKeyRevertKey(forDigit: digit)
      }
      guard let entry = self.letterButtons.first(where: { $0.button === control }),
            let scalar = entry.lowercase.unicodeScalars.first,
            scalar.value >= 97, scalar.value <= 122 else { return nil }
      return Int(scalar.value - 97)
    }
    root.dynamicHitboxNormalizeAspect = { [weak self] in
      self?.isNineKeyDynamicHitboxActive ?? false
    }
    root.dynamicHitboxLetterButtons = { [weak self] in
      guard let self else { return [] }
      if self.isNineKeyDynamicHitboxActive {
        return self.visibleNineKeyDynamicButtons()
      }
      return self.letterButtons.map(\.button)
    }
    root.dynamicHitboxPairPenalty = { [weak self] orig, remapped in
      self?.dynamicHitboxRevertTracker.penalty(original: orig, remapped: remapped) ?? 0
    }
    root.onDynamicHitboxRemap = { [weak self] orig, remapped in
      self?.dynamicHitboxRevertTracker.recordRemap(
        original: orig,
        remapped: remapped,
        now: ProcessInfo.processInfo.systemUptime
      )
    }
  }

  func learnedTouchOffsetKey(for control: UIControl) -> String? {
    if control === microsoftFinalKey { return ";" }
    if let entry = letterButtons.first(where: { $0.button === control }) {
      return entry.lowercase
    }
    if isChineseMode, inputScheme == .nineKey, !showsSymbols, !isInLocalMode {
      if let native = iosNativeNineKeyView, !native.isHidden {
        guard !native.isNumericMode else { return nil }
        for digit in 2...9 where native.digitButtons[digit] === control {
          return String(digit)
        }
        return nil
      }
      if !nineKeyContainer.isHidden, !(nineGrid?.isHidden ?? true),
         let entry = nineKeyGridKeys.first(where: { (2...9).contains($0.digit) && $0.button === control }) {
        return String(entry.digit)
      }
    }
    return nil
  }

  /// 按当前可见九键视图查找 `2..9` 对应的数字按钮，供九键点按偏心校准复用。
  func nineKeyTapDigitButton(for character: String) -> UIButton? {
    guard character.count == 1, let digit = Int(character), (2...9).contains(digit) else { return nil }
    if let native = iosNativeNineKeyView, !native.isHidden {
      return native.isNumericMode ? nil : native.digitButtons[digit]
    }
    guard !nineKeyContainer.isHidden, !(nineGrid?.isHidden ?? true) else { return nil }
    return nineKeyGridKeys.first(where: { $0.digit == digit })?.button
  }

  /// 记录真实手指落点偏差（脱敏相对均值），并返回扣除系统偏心后的补偿落点供空间纠错引擎使用。
  func recordAndCompensateTouchOffset(
    character: String,
    touchDown: CGPoint,
    isRealTouch: Bool
  ) -> CGPoint {
    let keyButton: UIButton? = character == ";"
      ? microsoftFinalKey
      : (letterButtons.first(where: { $0.lowercase == character })?.button ?? nineKeyTapDigitButton(for: character))
    guard adaptiveTouchOffsetEnabled, !isCredentialField, !isVoiceOverRunning(),
          let root = keyboardRoot as? KeyAreaStackView,
          let keyButton else {
      return touchDown
    }
    let keyFrame = KeyAreaStackView.layoutFrame(of: keyButton, in: root)
    guard !keyFrame.isEmpty else { return touchDown }
    let posture = currentTouchPosture
    let compensated = touchOffsetTrainer.compensatedTouchPoint(
      touchDown, forKey: character, keyFrame: keyFrame, posture: posture)
    if isRealTouch {
      touchOffsetTrainer.record(key: character, touchPoint: touchDown, keyFrame: keyFrame, posture: posture)
    }
    return compensated
  }

  /// 计算落点相对于所按英文键中心的归一化偏移 `(dx, dy)`，供引擎英文邻键空间纠错使用。
  func normalizedEnglishKeyTouchOffset(character: String, touchDown: CGPoint) -> (Float, Float)? {
    let lower = character.lowercased()
    guard let root = keyboardRoot as? KeyAreaStackView,
          let keyButton = letterButtons.first(where: { $0.lowercase == lower })?.button else {
      return nil
    }
    let keyFrame = KeyAreaStackView.layoutFrame(of: keyButton, in: root)
    guard keyFrame.width > 1, keyFrame.height > 1 else { return nil }
    let dx = max(-0.75, min(0.75, Float((touchDown.x - keyFrame.midX) / keyFrame.width)))
    let dy = max(-0.75, min(0.75, Float((touchDown.y - keyFrame.midY) / keyFrame.height)))
    return (dx, dy)
  }

  /// 键盘区快速下滑收起键盘手势回调。
  @objc func handleBoardSwipeDismissPan(_ pan: UIPanGestureRecognizer) {
    let translation = pan.translation(in: view)
    let velocity = pan.velocity(in: view)
    let downwardCornerActive = swipeSymbolsEnabled && swipeSymbolsDirection == .down
    switch pan.state {
    case .began:
      boardSwipeDismissTriggered = false
    case .changed, .ended:
      guard !boardSwipeDismissTriggered else { return }
      if BoardSwipeDismissPolicy.shouldDismiss(
        translation: translation,
        velocity: velocity,
        downwardCornerSwipeActive: downwardCornerActive
      ) {
        boardSwipeDismissTriggered = true
        if hapticsEnabled {
          let profile = hapticProfile
          if !hapticsEngine.play(profile: profile, event: .glideStart) {
            triggerFallbackImpact(profile: profile)
          }
        }
        dismissKeyboard()
      }
    case .cancelled, .failed:
      boardSwipeDismissTriggered = false
    default:
      break
    }
  }

  /// 只有明确键入普通九键、即将用控制键的结果替换候选时才可省掉中间帧。
  private var canCoalescePlainNineKeyFrame: Bool {
    guard let stage = deferredInputSnapshot,
      inputScheme == .nineKey, isChineseMode, suppressesInlineComposition,
      hasComposition, !isInLocalMode, !hasHandwritingInk, !showsSymbols,
      candidatePanel == nil, morePicker == nil, nineKeyQuickSymbols.isEmpty,
      activeGlideLivePreview == nil, nineKeyLastGlideUndo == nil,
      !glideOriginTracker.origins.contains(.glide), !glideUndoTracker.hasActiveGlideComposition,
      visiblePhrasePrefix.isEmpty, inlineMarkedText.isEmpty, lastChosenNineKeySpelling == nil,
      armedSpaceConversion == nil, spaceHighlightedCandidateIndex == nil,
      !spaceCandidateSwipe.isActive, !nineKeySpellingSwipe.isActive, !cursorMovement.isActive,
      stage.isHandled, !stage.isInLocalMode, !stage.isPrediction, stage.gridComposing,
      !stage.requiresCandidateSelection, !stage.nineKeySingleCharacter, stage.nineKeyStrokes.isEmpty,
      !stage.candidates.isEmpty, stage.diagnosticText == nil, stage.phrasePrefix.isEmpty,
      stage.preedit == stage.editingText, !stage.editingText.isEmpty,
      stage.caretPosition == stage.editingText.utf8.count,
      stage.editingText.utf8.allSatisfy({ (50...57).contains($0) }) else { return false }
    return true
  }

  func handleSpace() {
    session.flushPendingCharacters()
    let coalescesInputFrame = canCoalescePlainNineKeyFrame
    if !coalescesInputFrame { flushDeferredInputSnapshot() }
    if hasHandwritingInk { _ = handwritingView?.commitFirst(); return }
    playInputClick(.space)
    if !nineKeyQuickSymbols.isEmpty {
      clearSmartPunctuationArming()
      let index = nineKeyQuickSymbols.indices.contains(nineKeyQuickSymbolIndex) ? nineKeyQuickSymbolIndex : 0
      commitNineKeyQuickSymbol(at: index, playClick: false)
      return
    }
    // A space right after a committed Chinese mark rewrites it as ASCII and is swallowed: the
    // user is correcting the mark they just typed, not typing a mark and then a space. Checked
    // before anything else claims the key, and before the English branch, because the mark it
    // corrects was committed while the keyboard was in Chinese.
    let conversion = session.smartPunctuationDecision(
      character: " ", preceding: precedingCharacter,
      timestampMilliseconds: smartPunctuationNow, editorGeneration: smartPunctuationEditor,
      repeatSnapshot: nil, spaceSnapshot: armedSpaceConversion)
    if let ascii = conversion["space_ascii"]
        .flatMap({ MetasequoiaInputSessionBridge.strictUInt64($0) })
        .flatMap(UInt8.init(exactly:)),
       let scalar = UnicodeScalar(UInt32(ascii)) {
      clearSmartPunctuationArming()
      replacePrecedingCharacter(with: String(Character(scalar)))
      return
    }
    clearSmartPunctuationArming()
    // 用户刚通过左右滑空格主动选中某候选词（含组字候选、中/英联想候选、邮箱后缀）时，轻点空格即确认上屏该高亮项。
    if let highlighted = spaceHighlightedCandidateIndex {
      spaceHighlightedCandidateIndex = nil
      if highlighted < activeStripCandidateCount, visibleCandidates.indices.contains(highlighted) {
        selectCandidate(at: highlighted)
        return
      }
    }
    if !isChineseMode {
      let document = KeyboardHostContext.documentIdentifier(for: textDocumentProxy)
      let now = ProcessInfo.processInfo.systemUptime
      if englishCorrectionsEnabled,
         englishTypingAssist.shouldTriggerDoubleSpacePeriod(
           now: now,
           beforeCursor: textDocumentProxy.documentContextBeforeInput,
           document: document
         ) {
        deleteOwnBackward()
        insertOwnText(". ")
        englishTypingAssist.recordDoubleSpacePeriodApplied(document: document)
        updateAutomaticCapitalization()
        refreshEnglishSuggestions()
        return
      }
      if commitEnglishBoundary(" ") {
        englishTypingAssist.recordSingleSpace(now: now, document: document, autoInserted: true)
        return
      }
      insertDirectText(" ")
      englishTypingAssist.recordSingleSpace(now: now, document: document, autoInserted: false)
      refreshEnglishSuggestions()
      return
    }
    if inputScheme.isJapanese && hasComposition
        && Self.japaneseSpaceConverts(candidateCount: visibleCandidates.count,
                                      firstSource: visibleCandidateSources.first ?? -1) {
      let next = (japaneseConversionIndex.map { $0 + 1 } ?? 0) % visibleCandidates.count
      japaneseConversionIndex = next
      renderCandidateStrip()
      updateSpaceKeyTitle()
      updateReturnKey()
      return
    }
    // In Zhuyin Space is a key of the spelling while the list is closed: tone 1 on a pending syllable, or the key that opens the list. With the list open it picks the highlighted row below, like any list.
    if typesZhuyin && hasComposition && !zhuyinListOpen {
      let snapshot = session.handleCharacter(" ")
      render(snapshot)
      if !snapshot.isHandled { insertDirectText(" ") }
      return
    }
    // 中文上屏后纯联想态（无组字）按空格与英文保持一致：收起联想条并直接插入空格，不选中首位联想词。
    if (enginePrediction || visibleCandidatesArePrediction) && !hasComposition {
      if enginePrediction {
        render(session.cancel())
      } else {
        updateCandidateStrip(preedit: "", candidates: [])
      }
      insertDirectText(" ")
      return
    }
    let snapshot = commitVisibleCandidate()
    // 只有正常结束组字的上屏才覆盖中间帧；未完成或遇到诊断时照常应用该候选帧。
    if coalescesInputFrame && (!snapshot.isHandled || snapshot.commitText == nil
                              || !snapshot.preedit.isEmpty || snapshot.diagnosticText != nil) {
      flushDeferredInputSnapshot()
    }
    // An unhandled Space can still carry a commit: the Korean syllable it ended. That goes in first and the space after it.
    render(snapshot)
    if !snapshot.isHandled {
      insertDirectText(" ")
    }
  }

  // Gated the same way as handleSpace: a Return that commits a composition has done its job, and
  // the newline is only the key's own character. Inserting it unconditionally appended a stray
  // newline after every committed word, and in a field whose return key is 发送 or 完成 it also
  // fired that field's primary action. macOS swallows Return during a composition for this reason.
  func handleReturn() {
    session.flushPendingCharacters()
    flushDeferredInputSnapshot()
    if hasHandwritingInk { _ = handwritingView?.commitFirst(); return }
    playInputClick(.enter)
    if !nineKeyQuickSymbols.isEmpty && !hasComposition {
      clearNineKeyQuickSymbols(refreshStrip: true)
    }
    if inputScheme.isJapanese && hasComposition {
      let index = japaneseConversionIndex
      japaneseConversionIndex = nil
      render(index.flatMap { visibleCandidateEngineIndices.indices.contains($0) ?
        session.selectCandidate(at: UInt(visibleCandidateEngineIndices[$0])) : nil }
        ?? session.commitReading())
      return
    }
    let snapshot = endComposition(at: .returnKey)
    // 未处理的回车仍可能带着上屏内容：它结束的韩语音节或越南语单词。先写入上屏内容，再换行。从打开的列表里选的汉字、注音转换结果和藏文音节以已处理返回，不换行。
    render(snapshot)
    if !snapshot.isHandled {
      pairedPunctuation.clear()
      insertOwnText("\n")
    }
  }

  /// Ends an open composition the way `boundary` calls for. An idle session still gets finishComposition, which reports itself unhandled so the caller knows nothing was committed.
  func endComposition(at boundary: CompositionBoundary) -> MetasequoiaInputSnapshot {
    switch CompositionBoundaryPolicy.action(composing: hasComposition, scheme: inputScheme, boundary: boundary,
                                            koreanHanjaListOpen: koreanHanjaListOpen,
                                            requiresCandidateSelection: requiresCandidateSelection,
                                            hasCandidates: !visibleCandidates.isEmpty) {
    case .commitRaw: session.commitRaw()
    case .commitCandidate: session.commitCandidate()
    case .finishComposition, .none: session.finishComposition()
    }
  }

  @objc func handleInputModeButton(_ sender: UIButton, event: UIEvent) {
    if event.allTouches?.contains(where: { touch in touch.phase == .began }) == true {
      countKeyPress(TypingKeyID.globe)
      render(endComposition(at: .modeSwitch))
    }
    handleInputModeList(from: sender, with: event)
  }

  /// 键盘每次经 `textDocumentProxy` 改动文档之后都记一笔，`textWillChange` 据此认出自己的回声。
  func noteOwnEdit() {
    ownEditEcho.recordOwnEdit(at: ProcessInfo.processInfo.systemUptime)
    scheduleEmailSuffixRefresh()
  }

  var typingSource: TypingSource {
    if localModeTrigger == "R" || (isChineseMode && inputScheme.isJapanese) { return .japanese }
    if localModeTrigger != nil { return .local }
    if !isChineseMode { return .english }
    if inputScheme == .nineKeyShuangpin { return .nineKey }
    if inputScheme == .cantoneseShuangpin { return .cantonese }
    return TypingSource(rawValue: inputScheme.rawValue) ?? .unknown
  }

  /// 运行时提交替换行内预编辑；显式定位在同一次临时标记里指定选区，再取消标记提交完整正文。`continuesComposition` 表示同一次渲染随后还要标记剩下的组字（部分选词）。
  func insertOwnText(_ text: String, source: TypingSource? = nil, replacingComposition: Bool = false,
                             cursorSuffix: String? = nil, continuesComposition: Bool = false) {
    clearUndoDeleteShortcut()
    glideUndoTracker.clearAll()
    lastEnglishGlideWord = nil
    nineKeyLastGlideUndo = nil
    englishTypingAssist.clearAll()
    lastChosenNineKeySpelling = nil
    clearNineKeyQuickSymbols(refreshStrip: true)
    let isSensitiveOrStructuredField =
      textDocumentProxy.isSecureTextEntry == true
      || [.URL, .emailAddress, .webSearch, .numberPad, .decimalPad, .asciiCapableNumberPad, .phonePad]
        .contains(inputContext.keyboardType)
      || [.password, .newPassword, .oneTimeCode, .username, .emailAddress, .URL]
        .contains(textDocumentProxy.textContentType ?? .init(rawValue: ""))
    let outputText = cursorSuffix == nil
      ? PanguSpacingPolicy.apply(
        inserting: text,
        beforeCursor: textDocumentProxy.documentContextBeforeInput,
        inlineMarkedText: replacingComposition ? inlineMarkedText : "",
        enabled: KeyboardLayoutPreference.autoSpaceCjkLatin,
        isSensitiveOrStructuredField: isSensitiveOrStructuredField
      )
      : text
    let cursor = cursorSuffix.flatMap { suffix -> Int? in
      guard !suffix.isEmpty, outputText.utf16.suffix(suffix.utf16.count).elementsEqual(suffix.utf16) else { return nil }
      return outputText.utf16.count - suffix.utf16.count
    }
    if replacingComposition && (!inlineMarkedText.isEmpty || cursor != nil) {
      // 正文与 UTF-16 选区一起交给 UIKit，避免方向移动在 emoji、组合字符或双向文本里猜错单位。
      inlineMarkedText = ""
      if cursor == nil && continuesComposition {
        // 部分选词：直接提交替换标记区；先重标记再 unmark、紧接着又标记剩余组字的跨进程调用，会让剩余组字覆盖已选汉字（#10284）。
        textDocumentProxy.insertText(outputText)
      } else {
        // 组字到此结束时用「改标记再取消标记」上屏，不用 insertText：系统文本框的 insertText 会替换标记文本，自绘输入框（如 Flutter 的 FlutterTextInputView）的 insertText 只替换当前选区，而选区是标记末尾的光标，拼音会留在原处、汉字插在后面（#10873）。
        if cursor != nil { pairedPunctuation.clear() }
        textDocumentProxy.setMarkedText(outputText, selectedRange: NSRange(location: cursor ?? outputText.utf16.count, length: 0))
        textDocumentProxy.unmarkText()
      }
      noteOwnEdit()
    } else {
      showInlineComposition("")
      textDocumentProxy.insertText(outputText)
      noteOwnEdit()
    }
    recordTypingStatistics(text, source: source ?? typingSource)
  }

  /// 韩语、越南语和藏文不论全角开关如何都写半角 ASCII，与运行时对它们上屏内容的处理一致。
  func insertDirectText(_ text: String, source: TypingSource? = nil) {
    insertOwnText(FullWidthInputPolicy.output(text, enabled: fullWidthInput && !typesKorean && !typesCasedLetters), source: source)
  }

  /// The runtime converts what it commits and the keyboard converts what it inserts itself, so both are told together.
  func setFullWidthInput(_ enabled: Bool) {
    fullWidthInput = enabled
    session.setCharacterWidth(fullwidth: enabled)
  }

  static func sharedChinesePunctuation(_ preferences: [String: Any]?) -> Bool {
    preferences?["chinese_punctuation"] as? Bool ?? true
  }

  func setChinesePunctuation(_ enabled: Bool) {
    chinesePunctuation = enabled
    session.setChinesePunctuation(enabled)
    // The Zhuyin panel's faces follow the switch, and it can flip while the panel is on screen.
    if typesZhuyin { updateSymbolKeyFaces() }
  }

  /// iOS 端已移除 AI 功能，始终清空运行时 AI 凭据。
  func synchronizeAICredential() {
    session.setAICredential(nil)
  }

  /// 精简版完全离线运行，不发起在线候选请求。
  func synchronizeOnlineCandidatePreference() {
    onlineCandidatesEnabled = false
    onlineCandidates.cancel()
  }

  /// A value changed in the settings app replaces the card's switch; a document that only changed something else leaves it.
  func synchronizeChinesePunctuation() {
    let shared = Self.sharedChinesePunctuation(session.sharedPreferences)
    defer { appliedChinesePunctuation = shared }
    guard shared != appliedChinesePunctuation else { return }
    setChinesePunctuation(shared)
  }

  /// A width changed in the settings app replaces the card's switch; a document that only changed something else leaves it.
  func synchronizeCharacterWidth() {
    let width = CharacterWidthPreference.value(in: session.sharedPreferences)
    defer { appliedCharacterWidth = width }
    guard CharacterWidthPreference.overridesToggle(previous: appliedCharacterWidth, next: width) else { return }
    setFullWidthInput(width == CharacterWidthPreference.fullwidth)
  }

  // Swallowing this left the settings screen showing zeros with nothing to explain them, which is how it reached a bug report rather than the person typing. The reason does not change between keystrokes and a banner on each one would bury the composition, so it is said once per session.
  // The shared store holds commits in this process and rewrites and fsyncs the file only once 30 seconds have passed since its last write (or on `flushTypingStatistics`), but that write, and the first read of the file, still happen inside a call, so it runs off main on a serial queue.
  /// 精简版已移除打字统计与按键热力落盘。
}
