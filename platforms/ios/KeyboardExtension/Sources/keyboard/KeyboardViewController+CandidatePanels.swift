import SwiftUI
import CoreFoundation
import UIKit

/// 展开候选面板、九宫格筛选列与候选面板过渡动画模块。
extension KeyboardViewController {
  func dismissReplyPanel() {
    guard let panel = replyPanel else { return }
    panel.willMove(toParent: nil)
    panel.view.removeFromSuperview()
    panel.removeFromParent()
    replyPanel = nil
    // 键区面板会替换回复面板，它自己会再次盖住按键；只有没有键区面板接手时才恢复按键行。
    if keyAreaPanel == nil { setKeyRowsCovered(false) }
    updateShortcutButtons()
  }

  func generateReply(style: String) {
    guard hasFullAccess else { replyModel.status = "请在系统键盘设置中允许完全访问"; return }
    guard let configuration = KeyboardAIService.configuration() else {
      replyModel.status = "请在iBoard App → AI 设置中保存键盘 AI 配置"; return
    }
    guard !hasComposition, let document = KeyboardHostContext.documentIdentifier(for: textDocumentProxy) else {
      replyModel.status = "请先完成输入，再选择回复方式"; return
    }
    let context = KeyboardDocumentContext(document: document,
      before: textDocumentProxy.documentContextBeforeInput, selected: textDocumentProxy.selectedText,
      after: textDocumentProxy.documentContextAfterInput)
    let matches: () -> Bool = { [weak self] in
      guard let self, hasFullAccess, replyKeyboardShown,
            KeyboardAIService.configuration() == configuration else { return false }
      return context.matches(document: KeyboardHostContext.documentIdentifier(for: textDocumentProxy),
        before: textDocumentProxy.documentContextBeforeInput, selected: textDocumentProxy.selectedText,
        after: textDocumentProxy.documentContextAfterInput)
    }
    playInputClick()
    replyModel.generate(style: style, request: { text, prompt in
      guard matches() else { throw ServiceFailure(message: "输入位置已变化，请重试") }
      var requestConfiguration = configuration
      requestConfiguration.prompt = prompt
      let result = try await CustomServiceClient.request(kind: .ai, configuration: requestConfiguration,
        text: text, token: KeyboardAIService.token(for: configuration))
      guard matches() else { throw ServiceFailure(message: "输入位置已变化，请重试") }
      return result
    }, insert: { [weak self] result in
      guard let self, matches() else { return false }
      insertOwnText(result, source: .reply)
      // 面板贴满键区，会挡住刚插入的文字和能修改它的退格键——留在屏幕上的唯一删除键改的是粘贴进来的原文。面板自己的状态已经提示去聊天应用里确认，所以插入后它像其他选择器一样收起，回到原来的键盘；工具栏的「回复」按钮能再打开它，粘贴的原文仍保留在模型里。
      closeReplyKeyboard()
      return true
    })
  }

  func showKeyboardAI() {
    guard hasFullAccess else { showDiagnostic("AI 需要开启键盘的“允许完全访问”。"); return }
    guard let configuration = KeyboardAIService.configuration() else {
      showDiagnostic("请在iBoard App 的 AI 设置中启用键盘 AI 并保存配置。"); return
    }
    guard !hasComposition, let document = KeyboardHostContext.documentIdentifier(for: textDocumentProxy),
          let selected = textDocumentProxy.selectedText, !selected.isEmpty, selected.count <= 10_000 else {
      showDiagnostic("请先完成输入，再选中要润色的文字（最多一万字）。"); return
    }
    closeKeyboardPicker()
    closeKeyboardService()
    let selection = KeyboardDocumentContext(document: document, before: textDocumentProxy.documentContextBeforeInput,
                                         selected: selected, after: textDocumentProxy.documentContextAfterInput)
    let matches: () -> Bool = { [weak self] in
      guard let self, hasFullAccess, servicePanel != nil else { return false }
      return selection.matches(document: KeyboardHostContext.documentIdentifier(for: textDocumentProxy),
        before: textDocumentProxy.documentContextBeforeInput, selected: textDocumentProxy.selectedText,
        after: textDocumentProxy.documentContextAfterInput)
    }
    let panel = UIHostingController(rootView: KeyboardAIView(text: selected, configuration: configuration,
      canSend: matches, insert: { [weak self] result in
        guard let self, matches(), KeyboardAIService.configuration() == configuration else { return false }
        insertOwnText(result, source: .ai)
        return true
      }, close: { [weak self] in self?.closeKeyboardService() }))
    attachServicePanel(panel)
  }

  func showKeyboardVoice() {
    guard hasFullAccess else { showDiagnostic("语音结果需要开启键盘的“允许完全访问”。"); return }
    guard !hasComposition, !isInLocalMode else { showDiagnostic("请先完成当前输入，再插入语音结果。"); return }
    do {
      let store = VoiceTextHandoffStore()
      let entry = try store.read()
      let document = KeyboardHostContext.documentIdentifier(for: textDocumentProxy)
      let context = document.map { KeyboardDocumentContext(document: $0,
        before: textDocumentProxy.documentContextBeforeInput, selected: textDocumentProxy.selectedText,
        after: textDocumentProxy.documentContextAfterInput) }
      closeKeyboardPicker()
      closeKeyboardService()
      let panel = UIHostingController(rootView: KeyboardVoiceView(entry: entry, insert: { [weak self] in
        guard let self, hasFullAccess, servicePanel != nil, let context, let entry,
              context.matches(document: KeyboardHostContext.documentIdentifier(for: textDocumentProxy),
                before: textDocumentProxy.documentContextBeforeInput, selected: textDocumentProxy.selectedText,
                after: textDocumentProxy.documentContextAfterInput) else {
          throw ServiceFailure(message: "输入位置已变化，请关闭后重新打开语音结果。")
        }
        let text = try store.consume(entry.id)
        insertOwnText(text, source: .voice)
      }, close: { [weak self] in self?.closeKeyboardService() }, record: { [weak self] in
        guard let self else { return }
        closeKeyboardService()
        KeyboardAppLauncher.open(KeyboardAppLauncher.voiceURL, from: self)
      }))
      panel.overrideUserInterfaceStyle = KeyboardAppearancePreference.style(KeyboardAppearancePreference.voiceKey, in: session.sharedPreferences)
      attachServicePanel(panel)
    } catch { showDiagnostic(error.localizedDescription) }
  }

  @objc func handleSpaceVoiceHold(_ hold: UILongPressGestureRecognizer) {
    if hold.state == .began {
      // 路由在按下时固定，跳到主 App 后也不把同一次长按转成光标拖动。
      spaceHoldMovesCursor = !spaceVoiceEnabled
      if !spaceHoldMovesCursor {
        countKeyPress(TypingKeyID.space)
        playInputClick(.space)
        startVoiceFromSpace(held: true, originY: hold.location(in: view).y)
      }
    }
    if spaceHoldMovesCursor {
      let location = hold.location(in: view)
      handleSpaceCursorMovement(hold.state, at: location.x, verticalPosition: location.y,
                                velocity: 0, space: hold.view as? UIButton)
    } else if let dictation = voiceDictation, let originY = voiceHoldOriginY {
      // 按住说话：松开结束，上滑超过键盘高度的四分之一后松开取消（Android 的 `VoiceHoldPolicy`）。
      switch hold.state {
      case .changed:
        voicePanel?.setCancelling(Self.voiceHoldCancels(originY: originY, y: hold.location(in: view).y,
                                                        height: view.bounds.height))
      case .ended:
        voiceHoldOriginY = nil
        if voicePanel?.isCancelling == true { closeKeyboardPicker() } else { dictation.finish() }
      case .cancelled, .failed:
        closeKeyboardPicker()
      default:
        break
      }
    }
    if [.ended, .cancelled, .failed].contains(hold.state) { spaceHoldMovesCursor = false }
  }

  /// 对应 Android 的 `VoiceHoldPolicy.CANCEL_ZONE_FRACTION`。
  static let voiceCancelFraction: CGFloat = 0.25

  /// 按住说话时手指从按下处上滑超过键盘高度的四分之一就进入取消区。
  static func voiceHoldCancels(originY: CGFloat, y: CGFloat, height: CGFloat) -> Bool {
    originY - y > height * voiceCancelFraction
  }

  /// 长按空格说话。键盘扩展不能录音，录音识别由后台的主 App 做（`VoiceSessionService`）：会话开着时在键区显示聆听界面并开始听写，结果回来直接上屏；会话还没开或已经过期时打开 App 开启它，用户回来再按住空格。`held` 为假时由工具栏、功能菜单或读屏操作开始听写，点「说完了」结束；App 用本地模型识别时还会在出字后停顿「本地停顿时间」那么久自己结束（#10310）。
  func startVoiceFromSpace(held: Bool, originY: CGFloat? = nil) {
    guard hasFullAccess else {
      showDiagnostic("语音输入需要开启键盘的“允许完全访问”。")
      renderCandidateStrip()
      return
    }
    guard voiceInsertionReady else { return }
    closeKeyboardService()
    closeKeyboardPicker()
    let dictation = KeyboardVoiceDictation()
    guard dictation.sessionAvailable else {
      openVoiceSession()
      return
    }
    voiceDictationContext = KeyboardHostContext.documentIdentifier(for: textDocumentProxy).map {
      KeyboardDocumentContext(document: $0, before: textDocumentProxy.documentContextBeforeInput,
                              selected: textDocumentProxy.selectedText, after: textDocumentProxy.documentContextAfterInput)
    }
    voiceDictationPunctuation = VoicePunctuation.mode(session.sharedPreferences ?? MetasequoiaInputSessionBridge.loadSharedPreferences())
    voiceHoldOriginY = held ? originY : nil
    let panel = KeyboardVoicePanelView(dictationHeld: held, skin: KeyboardTheme.current)
    panel.onCancel = { [weak self] in self?.closeKeyboardPicker() }
    panel.onFinish = { [weak self] in self?.voiceDictation?.finish() }
    dictation.onEvent = { [weak self] event in self?.handleVoiceDictation(event) }
    voiceDictation = dictation
    voicePanel = panel
    // 按着的手指属于空格键，面板盖住键区时不能让这一行停止接收触摸，否则松开和上滑都收不到。
    installPanel(panel, keepsKeyTouches: held)
    dictation.start(held: held)
  }

  /// 打开 App 的语音会话页。打不开时说明原因，不让长按空格看起来毫无反应。
  func openVoiceSession() {
    KeyboardAppLauncher.open(KeyboardAppLauncher.voiceSessionURL, from: self) { [weak self] opened in
      guard !opened else { return }
      DispatchQueue.main.async {
        self?.showDiagnostic("未能打开 iBoard，请手动打开iBoard App 开启语音。")
        self?.renderCandidateStrip()
      }
    }
  }

  func handleVoiceDictation(_ event: KeyboardVoiceDictation.Event) {
    switch event {
    case .listening(let text):
      voicePanel?.showListening(text)
    case .level(let level):
      voicePanel?.setLevel(level)
    case .endsOnPause:
      voicePanel?.showEndsOnPause()
    case .recognizing(let text, let message):
      voicePanel?.showRecognizing(text: text, message: message)
    case .finished(let text):
      let context = voiceDictationContext
      let punctuation = voiceDictationPunctuation
      endVoiceDictation()
      insertVoiceResult(text, context: context, punctuation: punctuation)
    case .failed(let message, let reopensSession):
      endVoiceDictation()
      showDiagnostic(message)
      renderCandidateStrip()
      if reopensSession { openVoiceSession() }
    }
  }

  /// 听写已经结束：收起面板，不再向 App 发取消。
  func endVoiceDictation() {
    voiceDictation = nil
    voiceDictationContext = nil
    voiceDictationPunctuation = VoicePunctuation.auto
    voiceHoldOriginY = nil
    closeKeyboardPicker()
  }

  /// 输入位置还和听写开始时一样就直接上屏；变了就把结果留在语音交接里，可以在功能菜单的「语音结果」里插入（Android 留在语音结果面板里）。所有识别服务和 App 里的润色都在这之前结束，语音标点在这里处理一次，直接上屏的和存进语音交接的都是处理后的文字，领取语音结果时不再处理；只剩标点时与 Android 一样提示没有识别到文字。
  func insertVoiceResult(_ recognized: String, context: KeyboardDocumentContext?, punctuation: String) {
    guard let text = VoicePunctuation.finalText(recognized, mode: punctuation) else {
      showDiagnostic("没有识别到文字")
      renderCandidateStrip()
      return
    }
    guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
      showDiagnostic("没有听到内容，请靠近麦克风再试。")
      renderCandidateStrip()
      return
    }
    if hasFullAccess, voiceInsertionReady, let context,
       context.matches(document: KeyboardHostContext.documentIdentifier(for: textDocumentProxy),
                       before: textDocumentProxy.documentContextBeforeInput, selected: textDocumentProxy.selectedText,
                       after: textDocumentProxy.documentContextAfterInput) {
      insertOwnText(text, source: .voice)
      return
    }
    do {
      try VoiceTextHandoffStore().save(text)
      showDiagnostic("输入位置已变化，结果已保留，可在功能菜单的“语音结果”里插入。")
    } catch {
      showDiagnostic(error.localizedDescription)
    }
    renderCandidateStrip()
  }

  /// 把 AI 润色、语音结果这类服务面板盖在整块键盘上：钉在键盘外框（`keyboardFrameGuide`）上，键盘调整收窄、平移或抬高之后与工具栏和按键一起收窄，不铺到两侧和底下空出来的地方。
  func attachServicePanel(_ panel: UIViewController) {
    servicePanel = panel
    addChild(panel)
    panel.view.translatesAutoresizingMaskIntoConstraints = false
    keyboardLayoutSurface.addSubview(panel.view)
    NSLayoutConstraint.activate([
      panel.view.leadingAnchor.constraint(equalTo: keyboardFrameGuide.leadingAnchor),
      panel.view.trailingAnchor.constraint(equalTo: keyboardFrameGuide.trailingAnchor),
      panel.view.topAnchor.constraint(equalTo: keyboardFrameGuide.topAnchor),
      panel.view.bottomAnchor.constraint(equalTo: keyboardFrameGuide.bottomAnchor),
    ])
    panel.didMove(toParent: self)
  }

  func closeKeyboardService() {
    guard let panel = servicePanel else { return }
    servicePanel = nil
    panel.willMove(toParent: nil)
    panel.view.removeFromSuperview()
    panel.removeFromParent()
  }

  func synchronizePersonalDictionary(force: Bool, fullAccess: Bool? = nil) {
    guard !hasComposition, !isInLocalMode, !synchronizingPersonalDictionary,
          fullAccess ?? hasFullAccess else { return }
    let store = PersonalDictionaryStore()
    // 这一轮有编辑写进了 Engine：结束后让词库同步记下来，包括后面一步失败的情况。
    var applied = false
    defer { if applied { recordDictionaryChange() } }
    do {
      let state = try store.read()
      guard force || state.needsKeyboardSynchronization || store.listingIsStale() else { return }
      synchronizingPersonalDictionary = true
      defer { synchronizingPersonalDictionary = false }
      try store.synchronize(apply: { request in
        try session.applyPersonalPrevious(request.previous?.bridgeValue, replacement: request.replacement?.bridgeValue,
                                          requestID: request.id)
        applied = true
      }, page: { request in
        try PersonalWordPage(bridgeResult: session.personalEntries(atOffset: UInt(request.offset), kind: request.kind,
                                                                   query: request.query))
      }, export: { request in
        try self.session.personalExport(kind: request.kind, format: request.format)
      })
    } catch PersonalDictionaryStore.StoreError.busy {
      // Another process owns this short transaction; the timer retries without interrupting typing.
    } catch {
      showDiagnostic(error.localizedDescription)
    }
  }

  /// 「我的词条」刚在键盘里变了（应用了 App 排队的编辑、候选栏删除了词条）。只在主线程拿会话准备好的选项，记录在后台做。
  func recordDictionaryChange() {
    dictionarySync.recordLocalChange(options: try? session.dictionaryStateVersionOptions(), fullAccess: hasFullAccess,
                                     deviceName: IOSCloudClipboardDriver.deviceName(UIDevice.current))
  }

  func synchronizeInputSchemePreference() {
    guard !hasComposition else { return }
    let sharedValue = InputSchemePreference.scheme
    guard sharedValue != inputScheme else { return }
    let source = typingSource
    inputScheme = sharedValue
    let snapshot = applyInputScheme()
    updateSchemeButton()
    updateLanguageModeButton()
    render(snapshot, source: source)
    applyCandidateGlossLayout()
    synchronizeReplyKeyboard()
  }

  // Reads the same table the writer uses, so a scheme can never be persisted under a spelling this
  // side then fails to recognise.
  static func sharedInputScheme(_ value: String) -> ChineseInputScheme? {
    ChineseInputScheme.scheme(sharedIdentifier: value)
  }

  /// Apply settings written by the Tauri iOS host to the native keyboard's
  /// legacy App Group preferences. Scheme changes are intentionally deferred
  /// while composing so a settings reload cannot interrupt Engine state.
  func synchronizeSharedTouchPreferences() -> Bool {
    guard let preferences = session.sharedPreferences else { return false }
    let previousRequestedHeight = keyboardHeightConstraint?.constant ?? 0
    TouchShuangpinLayoutPreference.mirror(preferences)
    TouchWubiLayoutPreference.mirror(preferences)
    let previousTranslationSettings = InputHabitPreference.mirrored
    // The Tauri host stores learning and frequency settings in the canonical
    // PreferencesStore. Keep the legacy App Group values in sync because the
    // keyboard's native settings and compatibility paths still read them.
    if let learning = preferences["learning"] as? Bool,
       learning != DictionaryLearningPreference.enabled {
      KeyboardFeedbackPreference.defaults.set(learning, forKey: DictionaryLearningPreference.key)
    }
    if let frequency = preferences["frequency"] as? [String: Any] {
      if let rawMode = frequency["mode"] as? String,
         let mode = FrequencyAdjustmentMode(rawValue: rawMode) {
        FrequencyAdjustmentPreference.mode = mode
      }
      // Ignore values outside the shared range rather than replacing a valid setting with a clamped surprise value.
      if let triggerCount = Self.sharedPreferenceInt(frequency["trigger_count"],
                                                      range: FrequencyAdjustmentPreference.countRange) {
        FrequencyAdjustmentPreference.triggerCount = triggerCount
      }
      if let linearStep = Self.sharedPreferenceInt(frequency["linear_step"],
                                                   range: FrequencyAdjustmentPreference.countRange) {
        FrequencyAdjustmentPreference.linearStep = linearStep
      }
    }
    if let glossEnabled = preferences["candidate_english_gloss"] as? Bool,
       glossEnabled != CandidateGlossPreference.enabled {
      CandidateGlossPreference.enabled = glossEnabled
      candidateGlossEpoch &+= 1
      candidateGlossRequestedGeneration = nil
      visibleCandidateGlosses = []
      candidateTargetGlosses = [:]
    }
    if let translationsEnabled = preferences["candidate_translations"] as? Bool {
      CandidateTranslationPreference.onlineEnabled = translationsEnabled
    }
    // 缺键按关闭，与共享默认相同；变了的话候选栏布局（`applyCandidateGlossLayout`）重查音标表、重算顶栏高度。
    let pronunciationEnabled = preferences[CandidatePronunciationPreference.sharedKey] as? Bool ?? false
    if pronunciationEnabled != CandidatePronunciationPreference.enabled {
      CandidatePronunciationPreference.enabled = pronunciationEnabled
      invalidateCandidatePronunciations()
    }
    // 缺键按「仅当前高亮」，与会话读到的范围一致（`InputHabitPreference.settings`）。
    CandidateTranslationPreference.translationScope = CandidateTranslationScope(
      sharedValue: preferences[InputHabitPreference.translationScopeKey])
    // 五笔版本由会话直接从文档读取；这里只更新方案名和方案卡片角标读的 App Group 镜像。
    WubiProfilePreference.mirror(preferences)
    if let traditional = preferences["traditional_chinese_output"] as? Bool,
       traditional != ChineseOutputPreference.usesTraditional {
      ChineseOutputPreference.usesTraditional = traditional
    }
    if let target = preferences["translation_target_language"] as? String,
       let index = CandidateTranslationPreference.languages.firstIndex(where: { $0.code == target.uppercased() }) {
      CandidateTranslationPreference.primaryIndex = index
    }
    if let secondary = preferences["translation_secondary_language"] as? String {
      let index = CandidateTranslationPreference.languages.firstIndex {
        $0.code == secondary.uppercased()
      } ?? -1
      CandidateTranslationPreference.secondaryIndex = index
    } else if preferences.keys.contains("translation_secondary_language") {
      CandidateTranslationPreference.secondaryIndex = -1
    }
    let nextTranslationSettings = InputHabitPreference.settings(in: preferences,
                                                                 fallback: previousTranslationSettings)
    let translationSettingsChanged = InputHabitPreference.translationDisplaySettingsChanged(
      previousTranslationSettings, nextTranslationSettings)
    let languageChanged = previousTranslationSettings.primaryLanguage != nextTranslationSettings.primaryLanguage
      || previousTranslationSettings.secondaryLanguage != nextTranslationSettings.secondaryLanguage
    if languageChanged {
      candidateGlossEpoch &+= 1
      candidateGlossRequestedGeneration = nil
      candidateTargetGlosses = [:]
    }
    GlobalThemePreference.mirror(preferences)
    let previousTheme = KeyboardTheme.current
    let skinChanged = KeyboardTheme.reload(preferences, dark: drawsDark) != previousTheme
    mirrorSharedKeyboardGeometry(preferences)
    KeyboardLayoutPreference.shuangpinKeyHints = KeyboardLayoutPreference.sharedShuangpinKeyHints(in: preferences)
    if shuangpinKeyHintsEnabled != KeyboardLayoutPreference.shuangpinKeyHints {
      shuangpinKeyHintsEnabled = KeyboardLayoutPreference.shuangpinKeyHints
      updateLetterCaseControls()
    }
    // 「九键滑动输入数字」不改键面，下一次触摸判定时就用新值，不用重画。
    NineKeySwipeDigits.mirror(preferences)
    nineKeySwipeDigits = NineKeySwipeDigits(in: preferences)
    // 「按键布局」：样式或数字行变了，下面的 `updateKeyboardLayoutIfNeeded` 当场重排底行和数字行。只动键面，不碰会话，正在组的字照常继续。
    TouchKeyLayoutStyle.mirror(preferences)
    keyLayoutStyle = TouchKeyLayoutStyle(in: preferences)
    // 「大屏单手时侧边显示数字键盘」：变了当场重排单手那一行（`applyOneHanded` 只在排法变了时才动），同样不碰会话。
    oneHandedSidePanel = TouchOneHandedSidePanel(in: preferences)
    applyOneHanded()

    var selectedScheme: ChineseInputScheme?
    if let schemes = preferences["touch_keyboard_schemes"] as? [String: Any] {
      let enabled = (schemes["enabled"] as? [String] ?? []).compactMap(Self.sharedInputScheme)
      if !enabled.isEmpty { InputSchemePreference.enabledSchemes = enabled }
      selectedScheme = (schemes["selected"] as? String).flatMap(Self.sharedInputScheme)
    }
    if !hasComposition, let selectedScheme, InputSchemePreference.offeredSchemes.contains(selectedScheme) {
      selectInputScheme(selectedScheme, persistShared: false)
    }
    synchronizeShuangpinLayoutPreference()
    if inputScheme == .nineKeyShuangpin {
      nineKeyShuangpinLayout = try? .current(in: preferences)
    }
    if skinChanged { applyKeyboardSkin() }
    applyLayoutPreferences()
    updateKeyboardLayoutIfNeeded()
    updateShortcutButtons()
    updatePreferredKeyboardHeight()
    topBandCoordinator?.handleRequestedHeightChanged(
      from: previousRequestedHeight,
      to: keyboardHeightConstraint?.constant ?? 0
    )
    scheduleCandidateGlosses()
    renderCandidateStrip()
    return translationSettingsChanged
  }

  func mirrorSharedKeyboardGeometry(_ preferences: [String: Any]) {
    KeyboardLayoutPreference.mirrorGeometry(preferences)
    // 重读偏好不能覆盖用户正在拖动预览的高度，提交时仍以预览值为准。
    if adjustOverlay == nil,
       let adjustment = KeyboardLayoutPreference.sharedHeightAdjustment(preferences["touch_keyboard_height_adjustment"]) {
      sharedKeyboardHeightAdjustment = CGFloat(adjustment)
    }
  }

  /// 组字结束后再切布局，与 Host API 延迟应用设置的时机一致；相同方案的 26/14 切换也要重画。双拼和五笔的布局各自保存，只有当前方案的网格变了才重新切会话。
  func synchronizeShuangpinLayoutPreference() {
    guard !hasComposition, let preferences = session.sharedPreferences else { return }
    let nextShuangpin = TouchShuangpinLayoutPreference.layout(in: preferences)
    let nextWubi = TouchWubiLayoutPreference.layout(in: preferences)
    guard nextShuangpin != shuangpinLayout || nextWubi != wubiLayout else { return }
    let previousGrid = letterGrid
    shuangpinLayout = nextShuangpin
    wubiLayout = nextWubi
    if letterGrid != previousGrid {
      let source = typingSource
      render(applyInputScheme(), source: source)
      synchronizeReplyKeyboard()
    }
  }

  static func sharedPreferenceInt(_ value: Any?, range: ClosedRange<Int> = 1...6) -> Int? {
    guard let integer = SharedNumber.strictInt(value),
          range.contains(integer) else { return nil }
    return integer
  }

  // The output script may change in the host app while the keyboard is loaded, so it is re-read on
  // every appearance. Unlike the input scheme it never touches the session, so an active composition
  // only needs its visible candidates redrawn.
  func synchronizeChineseOutputPreference() {
    let sharedValue = ChineseOutputPreference.usesTraditional
    guard sharedValue != usesTraditionalOutput else { return }

    usesTraditionalOutput = sharedValue
    renderCandidateStrip()
  }

  /// 候选行的展开控件：一条 1×22 细线，后面是按键前景色的 40pt 箭头，候选网格打开时箭头翻转。
  func configureExpandButton() {
    var configuration = UIButton.Configuration.plain()
    configuration.image = KeyboardIcon.candidateExpand.image(pointSize: Self.expandIconSide)
    configuration.baseForegroundColor = KeyboardTheme.current.secondary
    configuration.contentInsets = .zero
    expandCandidatesButton.configuration = configuration
    expandCandidatesButton.accessibilityLabel = "展开全部候选"
    expandCandidatesButton.accessibilityIdentifier = "expandCandidates"
    expandCandidatesButton.isHidden = true
    let side = Self.expandButtonSide
    expandCandidatesButton.widthAnchor.constraint(equalToConstant: side).isActive = true
    topStripModeTransitionController.installExpandButtonHighlightIfNeeded(on: expandCandidatesButton)
    var closeConfiguration = configuration
    closeConfiguration.image = KeyboardIcon.candidateClose.image(pointSize: Self.expandIconSide)
    closePredictionButton.configuration = closeConfiguration
    closePredictionButton.accessibilityLabel = "关闭联想"
    closePredictionButton.accessibilityIdentifier = "closePrediction"
    closePredictionButton.isHidden = true
    closePredictionButton.widthAnchor.constraint(equalToConstant: side).isActive = true
    expandDivider.isUserInteractionEnabled = false
    expandDivider.isAccessibilityElement = false
    expandDivider.accessibilityIdentifier = "expandCandidatesDivider"
    expandDivider.backgroundColor = KeyboardTheme.current.hairline
    expandDivider.isHidden = true
    NSLayoutConstraint.activate([
      expandDivider.widthAnchor.constraint(equalToConstant: 1),
      expandDivider.heightAnchor.constraint(equalToConstant: 22),
    ])
  }

  static let expandButtonSide: CGFloat = 40
  static let expandIconSide: CGFloat = 20

  /// 展开箭头：打开候选网格，已打开时关掉。
  func toggleCandidatePanel() {
    if candidatePanel != nil {
      closeKeyboardPicker()
    } else {
      showCandidatePanel()
    }
  }

  /// 候选栏下滑交互式渐显展开候选网格（含满行程后橡皮筋阻尼与释放初速度继承），已展开时上滑收起。
  @objc func handleCandidateStripVerticalSwipe(_ recognizer: CandidateStripVerticalSwipeRecognizer) {
    switch recognizer.recognizedDirection {
    case .down:
      switch recognizer.state {
      case .began:
        guard candidatePanel == nil, !expandCandidatesButton.isHidden else { return }
        showCandidatePanel(interactive: true)
        if let panel = candidatePanel {
          let dragDistance = max(90, panel.bounds.height * 0.45)
          let progress = CandidatePanelTransitionController.applyInteractivePull(
            to: panel,
            translationY: recognizer.translationY,
            dragDistance: dragDistance
          )
          setKeyRowsInteractiveExpandProgress(progress)
          expandCandidatesButton.transform = CGAffineTransform(rotationAngle: .pi * progress)
        }
      case .changed:
        guard let panel = candidatePanel else { return }
        let dragDistance = max(90, panel.bounds.height * 0.45)
        let progress = CandidatePanelTransitionController.applyInteractivePull(
          to: panel,
          translationY: recognizer.translationY,
          dragDistance: dragDistance
        )
        setKeyRowsInteractiveExpandProgress(progress)
        expandCandidatesButton.transform = CGAffineTransform(rotationAngle: .pi * progress)
      case .ended, .cancelled:
        guard let panel = candidatePanel else {
          // UIKit 中 `.recognized` 与 `.ended` 原始值相同：快滑直接松手或非交互识别器落到这里时直接展开面板。
          if recognizer.state == .ended, !expandCandidatesButton.isHidden {
            showCandidatePanel()
          }
          return
        }
        let dragDistance = max(90, panel.bounds.height * 0.45)
        let progress = min(1, max(0, recognizer.translationY / dragDistance))
        let shouldOpen = recognizer.state == .ended && (progress >= 0.22 || recognizer.velocityY >= 200)
        if shouldOpen {
          let remaining = max(0, dragDistance - recognizer.translationY)
          CandidatePanelTransitionController.animateInteractiveRelease(
            opening: true,
            velocityY: recognizer.velocityY,
            remainingDistance: remaining,
            animations: {
              self.setKeyRowsExitState(hidden: true)
              self.updateExpandRotation()
              panel.commitExpandTransition()
            },
            completion: { _ in
              panel.finishExpandTransition()
            }
          )
        } else {
          CandidatePanelTransitionController.animateInteractiveRelease(
            opening: false,
            velocityY: 0,
            remainingDistance: recognizer.translationY,
            animations: {
              panel.applyInteractiveExpandProgress(0)
              self.setKeyRowsExitState(hidden: false)
              self.expandCandidatesButton.transform = .identity
            },
            completion: { _ in
              guard self.candidatePanel === panel else { return }
              self.closeCandidatePanel(animated: false)
              self.setKeyRowsCovered(false)
            }
          )
        }
      default:
        break
      }
    case .up:
      guard recognizer.state == .recognized, candidatePanel != nil else { return }
      closeKeyboardPicker()
    case nil:
      break
    }
  }

  /// 候选网格关闭时箭头朝下，打开时立即朝上。
  func updateExpandRotation() {
    let transform: CGAffineTransform = candidatePanel != nil ? CGAffineTransform(rotationAngle: .pi) : .identity
    expandCandidatesButton.accessibilityLabel = candidatePanel != nil ? "收起候选" : "展开全部候选"
    guard expandCandidatesButton.transform != transform else { return }
    expandCandidatesButton.transform = transform
  }

  private func dropStaleLetterCandidatePanel() {
    discardPinyinCompositionFromAnotherEditor(
      document: KeyboardHostContext.documentIdentifier(for: textDocumentProxy))
    if candidatePanel != nil { closeKeyboardPicker(animateCandidatePanel: false) }
  }

  func showCandidatePanel(interactive: Bool = false) {
    if discardStaleNineKeyCompositionAtControlBoundary() { return }
    let letterEditorIsCurrent = letterCandidateEditorGuard {}
    if letterEditorIsCurrent?() == false {
      dropStaleLetterCandidatePanel()
      return
    }
    session.flushPendingCharacters()
    flushDeferredInputSnapshot()
    closeKeyboardService()
    closeKeyboardPicker(animateCandidatePanel: false)
    playInputClick()
    do {
      view.layoutIfNeeded()
      let columns = opensNineKeyPanel ? makeNineKeyPanelColumns() : nil
      // 标准九键把拼音移进候选行，候选词全部进网格；iOS 原生九键的拼音本来就在上方独立拼音行，
      // 展开时候选条留在原位，只把完整可见的候选从网格里去掉。
      let movesSpellingsToStrip = columns != nil
        && inputScheme.isMandarinNineKey
        && !usesNativeNineKeyTopSpellingRow
      let keptOffsets: Set<Int> = movesSpellingsToStrip ? [] : visibleStripOffsetsForExpandedPanel()
      let allCandidates = try session.allCandidates()
      let fullSnapshot = try CandidatePanelSnapshot.decode(allCandidates)
      if letterEditorIsCurrent?() == false {
        dropStaleLetterCandidatePanel()
        return
      }
      guard !fullSnapshot.entries.isEmpty else { return }
      let snapshot = filteredPanelSnapshot(from: fullSnapshot, keptOffsets: keptOffsets)
      let panel = KeyboardCandidatePanelView(
        candidates: candidatePanelTexts(snapshot), preedit: snapshot.preedit,
        annotations: candidatePanelAnnotations(snapshot),
        markers: candidatePanelMarkers(snapshot),
        aiPlaceholders: candidatePanelAIPlaceholders(snapshot),
        confidentCorrections: candidatePanelConfidentCorrections(snapshot),
        candidateScale: candidateFontScale, preeditScale: preeditFontScale, candidateFamilies: candidateFontFamilies,
        selectedIndex: selectedPanelIndex(in: snapshot),
        showsHeader: false, palette: candidatePalette, canvas: candidateCanvasSkin,
        display: { $0 },
        onLongPress: { [weak self] index in self?.showPanelGlossCard(at: index) },
        onSelect: { [weak self] index in
          guard let self, let snapshot = candidatePanelSnapshot, snapshot.entries.indices.contains(index) else { return }
          selectPanelCandidate(generation: snapshot.generation, globalIndex: snapshot.entries[index].index)
        },
        onClose: { [weak self] in self?.closeKeyboardPicker() },
        columns: columns.map { ($0.leading, $0.trailing) })
      let epoch = inputDeliveryEpoch
      let document = KeyboardHostContext.documentIdentifier(for: textDocumentProxy)
      panel.selectionIsCurrent = { [weak self, weak panel] in
        guard let self, let panel, self.candidatePanel === panel, self.inputDeliveryEpoch == epoch else { return false }
        if self.inputScheme == .nineKey, self.isChineseMode, (document == nil || self.isCredentialField) {
          return false
        }
        return KeyboardHostContext.documentIdentifier(for: self.textDocumentProxy) == document
      }
      candidatePanel = panel
      refreshDecorationWords()
      candidatePanelFullSnapshot = fullSnapshot
      candidatePanelSnapshot = snapshot
      nineKeyPanelColumns = columns
      expandedStripKeptOffsets = keptOffsets
      applyExpandedStripVisibility(keptOffsets: keptOffsets)
      let animateExpand = shouldAnimateCandidatePanel
      // 九键三栏面板和普通候选网格一样装在键区：上面的候选栏和读音留着，用户看得到选拼音、筛选之后读音和首选怎么变。
      installPanel(panel, animated: animateExpand)
      updateNineKeyPanelColumns()
      if interactive {
        view.layoutIfNeeded()
        UIView.performWithoutAnimation {
          self.syncCandidateSelectionPillGeometry(allowWhileMorphing: true)
          panel.applyInteractiveExpandProgress(0)
          setKeyRowsInteractiveExpandProgress(0)
        }
      } else if animateExpand {
        // 先完成一次几何布局与选中胶囊同步，再用单次统一弹簧动画驱动面板与键区景深，对齐 Y 键盘展开节奏。
        view.layoutIfNeeded()
        UIView.performWithoutAnimation {
          self.syncCandidateSelectionPillGeometry(allowWhileMorphing: true)
          panel.prepareExpandTransition()
        }
        animateCandidatePanelTransition(animations: {
          self.setKeyRowsExitState(hidden: true)
          self.updateExpandRotation()
          panel.commitExpandTransition()
        }, completion: { [weak panel] _ in
          panel?.finishExpandTransition()
        })
      } else {
        view.layoutIfNeeded()
        UIView.performWithoutAnimation {
          self.syncCandidateSelectionPillGeometry(allowWhileMorphing: true)
        }
        updateExpandRotation()
      }
      // 收起时候选条只查了自己那一页的释义，网格里其余候选的释义在打开时补查，用的就是上面刚读出的这份完整列表。
      if visibleEmailSuffixes.isEmpty {
        candidateGlossTimer?.invalidate()
        candidateGlossTimer = nil
        requestCandidateGlosses(allCandidates: allCandidates)
      }
    } catch {
      showDiagnostic("候选列表暂不可用")
    }
  }

  /// 面板里点中一个候选。只选掉前面一段、组字还在时面板留着，换上剩下组字的全部候选，用户接着在面板里往下选（#9193，规则在 `CandidatePanelSelectionPolicy`）；整句上屏、组字清空或引擎拒绝了这次选择就收起，组字还在的话照旧清掉九键筛选。九键面板开着笔画筛选时顺带清掉笔画：它比的是刚被选掉的那个字。
  ///
  /// 先选再决定收不收：先收起面板再清筛选会换一代候选，这次选择就成了过期的。画这次快照时 `candidatePanelFollowsSelection` 让普通网格也按新的一代原地重建，不在换代时先收起。
  func selectPanelCandidate(generation: UInt64, globalIndex: UInt64) {
    var lostLetterEditor = false
    let editorIsCurrent = nineKeyCandidateEditorGuard() ?? letterCandidateEditorGuard { lostLetterEditor = true }
    if editorIsCurrent?() == false {
      if lostLetterEditor {
        dropStaleLetterCandidatePanel()
      } else {
        discardNineKeyCompositionFromAnotherEditor(
          document: KeyboardHostContext.documentIdentifier(for: textDocumentProxy))
      }
      return
    }
    defer {
      if lostLetterEditor { dropStaleLetterCandidatePanel() }
    }
    playInputClick()
    applyPanelAwareSelection(whileEditorIsCurrent: editorIsCurrent) {
      session.selectAnyCandidate(generation: generation, globalIndex: globalIndex)
    }
  }

  func applyPanelAwareSelection(whileEditorIsCurrent: (() -> Bool)? = nil,
                                _ select: () -> MetasequoiaInputSnapshot) {
    let wasPanelOpen = candidatePanel != nil
    let nineKeyPanel = nineKeyPanelColumns != nil
    let snapshot = select()
    candidatePanelFollowsSelection = wasPanelOpen
    render(snapshot, whileEditorIsCurrent: whileEditorIsCurrent)
    candidatePanelFollowsSelection = false
    guard wasPanelOpen, whileEditorIsCurrent?() ?? true else { return }
    guard candidatePanel != nil,
          CandidatePanelSelectionPolicy.keepsOpen(handled: snapshot.isHandled, editingText: snapshot.editingText) else {
      closeKeyboardPicker()
      return
    }
    if nineKeyPanel, nineKeyPanelColumns != nil,
       let strokes = CandidatePanelSelectionPolicy.strokesAfterPartialSelection(currentNineKeyStrokes) {
      setNineKeyFilter(singleCharacter: currentNineKeySingleCharacter, strokes: strokes)
    }
  }

  /// 全拼九键、26 键全拼、拼音的 14 键或 18 键正在组字时，展开的是三栏面板（选拼音、单字和笔画筛选照常可用）；其他方案、五笔 14 键（引擎不给它拼音选择和筛选）、注音九键和本地模式使用铺满键区的候选网格，由顶部箭头收起。
  var opensNineKeyPanel: Bool {
    (inputScheme.isMandarinNineKey || inputScheme == .quanpin || (usesLetterGrid && inputScheme != .wubi))
      && isChineseMode && hasComposition && !isInLocalMode
  }

  /// 面板格子上的字：打开和换代重建都按繁体输出偏好转换，换代后不能退回引擎原文（部分选词后普通网格也走换代重建，#9193）。
  func candidatePanelTexts(_ snapshot: CandidatePanelSnapshot) -> [String] {
    snapshot.entries.map { chineseOutput($0.text, source: $0.source) }
  }

  func candidatePanelAnnotations(_ snapshot: CandidatePanelSnapshot) -> [KeyboardCandidateAnnotation] {
    var missing: [String] = []
    defer { if !missing.isEmpty { requestCandidatePronunciations(missing) } }
    return snapshot.entries.map {
      candidatePanelAnnotation(code: $0.code, gloss: $0.translation, word: $0.text, engine: $0.annotation,
                               source: $0.source, highlighted: $0.highlighted, typed: snapshot.preedit,
                               missingPronunciations: &missing)
    }
  }

  func candidatePanelMarkers(_ snapshot: CandidatePanelSnapshot) -> [[CandidateMarker]] {
    snapshot.entries.map { CandidateMarker.markers(source: $0.source, fixedPosition: $0.fixedPosition) }
  }

  /// 打开候选面板时，找出当前在候选栏视口内完整可见的候选下标；若首词超出宽度，至少保留第 0 个。
  func visibleStripOffsetsForExpandedPanel() -> Set<Int> {
    let count = visibleEmailSuffixes.isEmpty ? min(visibleCandidates.count, candidatePageSize) : visibleEmailSuffixes.count
    guard count > 0 else { return [] }
    let viewport = candidateScrollView.bounds
    guard viewport.width > 0 else { return [0] }
    var kept: [Int] = []
    var firstOverlapping: Int?
    for offset in 0..<count where candidateStrip.buttons.indices.contains(offset) {
      let button = candidateStrip.buttons[offset]
      guard !button.isHidden else { continue }
      let rect = button.convert(button.bounds, to: candidateScrollView)
      guard rect.width > 0 else { continue }
      if firstOverlapping == nil, rect.maxX > viewport.minX + 1, rect.minX < viewport.maxX - 1 {
        firstOverlapping = offset
      }
      if rect.minX >= viewport.minX - 1, rect.maxX <= viewport.maxX + 1 {
        kept.append(offset)
      }
    }
    if kept.isEmpty {
      kept = [firstOverlapping ?? 0]
    }
    var result = Set(kept)
    // 系统自定义短语不在引擎 `allCandidates()` 内，展开候选面板时保留在候选条上以免消失。
    for offset in visibleLexiconOverrides.keys where offset < count {
      result.insert(offset)
    }
    return result
  }

  func applyExpandedStripVisibility(keptOffsets: Set<Int>?) {
    let pageCount = visibleEmailSuffixes.isEmpty ? min(visibleCandidates.count, candidatePageSize) : visibleEmailSuffixes.count
    let keepsTopStrip = nativeNineKeyPanelExpanded || quanpinTopSpellingPanelExpanded
    for offset in 0..<candidateStrip.buttons.count {
      let visible: Bool
      if offset >= pageCount {
        visible = false
      } else if let keptOffsets {
        visible = keptOffsets.contains(offset)
      } else {
        visible = true
      }
      // 原生九键与 26 键全拼展开时候选条停在原位，页内的词块只隐藏不收起，横滑后左边的词块仍占着位置。
      candidateStrip.setHidden(!visible, at: offset, preservingSpace: keepsTopStrip && offset < pageCount)
    }
    candidateScrollView.isScrollEnabled = keptOffsets == nil
    if keptOffsets != nil, !keepsTopStrip, candidateScrollView.contentOffset != .zero {
      candidateScrollView.setContentOffset(.zero, animated: false)
    }
    syncCandidateSelectionPillGeometry(allowWhileMorphing: true)
  }

  func keptPanelGlobalIndices(for snapshot: CandidatePanelSnapshot, keptOffsets: Set<Int>) -> Set<UInt64> {
    Set(keptOffsets.compactMap { offset in
      if visibleCandidateIdentities.indices.contains(offset), let identity = visibleCandidateIdentities[offset],
         identity.generation == snapshot.generation {
        return identity.index
      }
      guard visibleCandidateEngineIndices.indices.contains(offset),
            visibleCandidateEngineIndices[offset] >= 0 else { return nil }
      return UInt64(visibleCandidateEngineIndices[offset])
    })
  }

  func filteredPanelSnapshot(from snapshot: CandidatePanelSnapshot, keptOffsets: Set<Int>) -> CandidatePanelSnapshot {
    let hidden = keptPanelGlobalIndices(for: snapshot, keptOffsets: keptOffsets)
    let remaining = snapshot.entries.filter { !hidden.contains($0.index) }
    return CandidatePanelSnapshot(generation: snapshot.generation, preedit: snapshot.preedit, entries: remaining)
  }

  func selectedPanelIndex(in snapshot: CandidatePanelSnapshot) -> Int {
    snapshot.entries.firstIndex(where: \.highlighted) ?? -1
  }

  /// 网格里哪些格子是在线占位行，和候选条一样画成次要色。
  func candidatePanelAIPlaceholders(_ snapshot: CandidatePanelSnapshot) -> Set<Int> {
    Set(snapshot.entries.indices.filter {
      snapshot.entries[$0].source == CandidateMarker.aiPendingSource ||
      snapshot.entries[$0].source == CandidateMarker.cloudPendingSource
    })
  }

  /// 网格里哪些格子是坐了首选的双拼纠错，和候选条一样用强调色画、读屏念「已纠正」。
  func candidatePanelConfidentCorrections(_ snapshot: CandidatePanelSnapshot) -> Set<Int> {
    Set(snapshot.entries.indices.filter { snapshot.entries[$0].confidentCorrection })
  }

  func makeNineKeyPanelColumns() -> KeyboardNineKeyPanelColumns {
    let columns = KeyboardNineKeyPanelColumns(
      cyclesSpellings: inputScheme.isMandarinNineKey || inputScheme == .quanpin,
      makeKey: { [unowned self] title, label, action in
        makeKey(title: title, accessibilityLabel: label, function: true, action: action)
      })
    columns.onAction = { [weak self] action in self?.handleNineKeyPanelAction(action) }
    if let cycleButton = columns.cycleSpellingButton {
      installNineKeySpellingPan(on: cycleButton)
    }
    return columns
  }

  /// 非原生普通话九键展开候选面板时，把「选拼音」放到顶部候选栏、把全部候选词放到下方候选面板；14/18 键已在读音行常驻拼音条，保持原面板结构。
  var nineKeyPanelUsesTopBarSpellings: Bool {
    candidatePanel != nil && nineKeyPanelColumns != nil && inputScheme.isMandarinNineKey
      && !usesNativeNineKeyTopSpellingRow
  }

  /// iOS 原生九键展开候选面板时保留顶部原生拼音行和下方候选词行不动。
  var nativeNineKeyPanelExpanded: Bool {
    candidatePanel != nil && nineKeyPanelColumns != nil && usesNativeNineKeyTopSpellingRow
  }

  /// 26 键全拼展开候选面板时与原生九键一致：保留顶部候选拼音行和下方候选词行原位不动，不搬移到左栏。
  var quanpinTopSpellingPanelExpanded: Bool {
    candidatePanel != nil && nineKeyPanelColumns != nil && inputScheme == .quanpin
  }

  func updateNineKeyPanelColumns() {
    let hidesDuplicateSpellings = nineKeyPanelUsesTopBarSpellings
      || nativeNineKeyPanelExpanded
      || quanpinTopSpellingPanelExpanded
    candidatePanel?.setLeadingColumnHidden(hidesDuplicateSpellings && !nineKeyPanelStrokeMode)
    nineKeyPanelColumns?.update(
      spellings: hidesDuplicateSpellings ? [] : currentNineKeySpellings,
      strokeMode: nineKeyPanelStrokeMode, strokes: currentNineKeyStrokes,
      singleCharacter: currentNineKeySingleCharacter,
      // 不知道有没有词库时（测试宿主以外没有 EngineResources 的 bundle）照常提供，Engine 会报词库不可用。
      strokesAvailable: InputSchemePreference.installedLanguageSchemes?.contains(.stroke) ?? true)
    updateNineKeyStripSpellingBar()
  }

  /// iOS 原生九键顶栏与展开面板顶栏展示的候选拼音项：
  /// 单键态只展示小写首字母，多键态仅展示长度不超过当前未锁定按键数的可组合音节（未锁定段源自滑行时额外放行同折叠轨迹的跨码重键音节，如 `24` 下的 `cai/bai/chi`；无组合音节时回退小写首字母）；非原生九键保持引擎原列表。
  var visibleTopBarNineKeySpellings: [NineKeySpellingCyclePolicy.DisplayedItem] {
    if inputScheme == .nineKey && activeKeyLayoutStyle.nineKey == .iosNative {
      let lastChosenIsLetter = lastChosenNineKeySpelling.map { NineKeySpellingCyclePolicy.isLetter($0.spelling) } ?? false
      let isBrowsing = lastChosenNineKeySpelling?.isBrowsing == true
      let lockedCount = NineKeySpellingCyclePolicy.lockedSegments(
        preedit: currentNineKeyPreedit,
        editingText: currentNineKeyEditingText,
        lastChosenIsLetter: lastChosenIsLetter,
        isBrowsing: isBrowsing
      ).reduce(0) { $0 + $1.utf8.count }
      let allowGlideCollapsedAlternatives =
        lockedCount < glideOriginTracker.origins.count
        && glideOriginTracker.origins[lockedCount] == .glide
      return NineKeySpellingCyclePolicy.nativeDisplayedItems(
        from: currentNineKeySpellings,
        preedit: currentNineKeyPreedit,
        editingText: currentNineKeyEditingText,
        lastChosenIsLetter: lastChosenIsLetter,
        isBrowsing: isBrowsing,
        browsingSingleDigit: lastChosenNineKeySpelling?.isSingleDigit,
        allowGlideCollapsedAlternatives: allowGlideCollapsedAlternatives)
    }
    return currentNineKeySpellings.enumerated().map {
      NineKeySpellingCyclePolicy.DisplayedItem(title: $0.element, raw: $0.element, engineIndex: $0.offset)
    }
  }

  /// 同步顶部候选栏里「普通候选条 / 展开面板横向选拼音条 / 原生九键上方候选拼音条 / 占位空白」的显示与动态顶栏高度。
  @discardableResult
  func updateNineKeyStripSpellingBar() -> Bool {
    let skin = activeSkin
    let showsGlidePreview = !activeGlidePreviewWords.isEmpty
    let usesTopBarSpellings = !showsGlidePreview && nineKeyPanelUsesTopBarSpellings
    let lockedBubbleText = currentNativeNineKeyLockedBubbleText
    let lastChosenIsLetter = lastChosenNineKeySpelling.map { NineKeySpellingCyclePolicy.isLetter($0.spelling) } ?? false
    let isBrowsing = lastChosenNineKeySpelling?.isBrowsing == true
    let hasPendingSpelling = NineKeySpellingCyclePolicy.hasPendingSpellingSelection(
      preedit: currentNineKeyPreedit,
      editingText: currentNineKeyEditingText,
      lastChosenIsLetter: lastChosenIsLetter,
      isBrowsing: isBrowsing
    )
    let hidesRightChoices = !lockedBubbleText.isEmpty && !hasPendingSpelling && !isBrowsing
    let showPanelSpellings = usesTopBarSpellings
      && !nineKeyPanelStrokeMode
      && visibleDiagnostic == nil
      && (!currentNineKeySpellings.isEmpty || !lockedBubbleText.isEmpty)
    let showNativeTopSpellings = showsNativeNineKeyTopSpellingBar
    let displayedItems: [NineKeySpellingCyclePolicy.DisplayedItem] = ((showPanelSpellings || showNativeTopSpellings) && !hidesRightChoices)
      ? visibleTopBarNineKeySpellings
      : []
    let rawSelectedIndex: Int? = ((showPanelSpellings || showNativeTopSpellings) && !hidesRightChoices)
      ? NineKeySpellingCyclePolicy.selectedIndex(
          in: currentNineKeySpellings,
          preedit: currentNineKeyPreedit,
          reading: currentNineKeyReading,
          lastChosen: lastChosenNineKeySpelling.map { ($0.spelling, $0.spellings, $0.isBrowsing) })
      : nil
    let selectedSpellingIndex = NineKeySpellingCyclePolicy.displayedSelectedIndex(
      in: displayedItems,
      rawSelectedIndex: rawSelectedIndex,
      rawSpellings: currentNineKeySpellings)
    let bubblePrefixArg = lockedBubbleText.isEmpty ? nil : lockedBubbleText

    let showTopBarPinyinPreview = showsTopBarPinyinPreview
    let showQuanpinGlideTopSpellings = showsQuanpinGlideTopSpellingBar
    let showNativeTopBar = showNativeTopSpellings || showQuanpinGlideTopSpellings || showTopBarPinyinPreview
    if showTopBarPinyinPreview {
      let showQuanpinChoicesInStrip = !nineKeyPanelStrokeMode
        && activeGlidePreviewWords.isEmpty
        && QuanpinSpellingPickerPolicy.isActive(
          scheme: inputScheme,
          isChineseMode: isChineseMode,
          hasComposition: hasComposition,
          isInLocalMode: isInLocalMode,
          showsSymbols: showsSymbols)
        && currentNineKeySpellings.count >= 2
      if showQuanpinChoicesInStrip {
        let items = currentNineKeySpellings.enumerated().map {
          NineKeySpellingCyclePolicy.DisplayedItem(title: $0.element, raw: $0.element, engineIndex: $0.offset)
        }
        // 首项不单独显示已选中态；仅当用户主动滑选/循环浏览到第 2 项及之后时高亮当前浏览项。
        let browsingSelected: Int? = {
          guard let last = lastChosenNineKeySpelling,
                last.isBrowsing,
                last.spellings == currentNineKeySpellings,
                let idx = currentNineKeySpellings.firstIndex(of: last.spelling),
                idx > 0 else { return nil }
          return idx
        }()
        nativeNineKeyTopSpellingBar.showPreviewReadingWithChoices(
          reading: topBarComposingReading,
          items: items,
          selectedIndex: browsingSelected,
          skin: skin,
          palette: candidatePalette,
          canvasLoaded: candidateCanvasSkin?.panelLoaded == true,
          selectionConfig: effectiveSpellingSelectionConfig)
      } else {
        nativeNineKeyTopSpellingBar.showPreviewReading(
          topBarComposingReading,
          skin: skin,
          palette: candidatePalette)
      }
      let usesDesktopPalette = candidatePalette.map { !$0.usesKeyboardStyle } ?? false
      nativeNineKeyTopSpellingDivider.backgroundColor = usesDesktopPalette
        ? (candidatePalette?.border ?? skin.hairline)
        : skin.keyForeground.withAlphaComponent(0.10)
    } else if showQuanpinGlideTopSpellings {
      let items = currentNineKeySpellings.enumerated().map {
        NineKeySpellingCyclePolicy.DisplayedItem(title: $0.element, raw: $0.element, engineIndex: $0.offset)
      }
      let bubbleText = visiblePhrasePrefix + currentQuanpinLockedSpelling
      let browsingSelected: Int? = {
        guard let last = lastChosenNineKeySpelling,
              last.isBrowsing,
              last.spellings == currentNineKeySpellings,
              let idx = currentNineKeySpellings.firstIndex(of: last.spelling) else { return nil }
        return idx
      }()
      nativeNineKeyTopSpellingBar.update(
        items: items,
        selectedIndex: browsingSelected,
        readingPrefix: bubbleText.isEmpty ? nil : bubbleText,
        skin: skin,
        palette: candidatePalette,
        canvasLoaded: candidateCanvasSkin?.panelLoaded == true,
        selectionConfig: effectiveSpellingSelectionConfig)
      let usesDesktopPalette = candidatePalette.map { !$0.usesKeyboardStyle } ?? false
      nativeNineKeyTopSpellingDivider.backgroundColor = usesDesktopPalette
        ? (candidatePalette?.border ?? skin.hairline)
        : skin.keyForeground.withAlphaComponent(0.10)
    } else if showNativeTopSpellings {
      nativeNineKeyTopSpellingBar.update(
        items: displayedItems,
        selectedIndex: selectedSpellingIndex,
        readingPrefix: bubblePrefixArg,
        skin: skin,
        palette: candidatePalette,
        canvasLoaded: candidateCanvasSkin?.panelLoaded == true,
        selectionConfig: effectiveSpellingSelectionConfig)
      let usesDesktopPalette = candidatePalette.map { !$0.usesKeyboardStyle } ?? false
      nativeNineKeyTopSpellingDivider.backgroundColor = usesDesktopPalette
        ? (candidatePalette?.border ?? skin.hairline)
        : skin.keyForeground.withAlphaComponent(0.10)
    } else {
      nativeNineKeyTopSpellingBar.clearPreviewReading()
    }
    if nativeNineKeyTopSpellingBar.isHidden == showNativeTopBar {
      nativeNineKeyTopSpellingBar.isHidden = !showNativeTopBar
    }
    if nativeNineKeyTopSpellingDivider.isHidden == showNativeTopBar {
      nativeNineKeyTopSpellingDivider.isHidden = !showNativeTopBar
    }
    let topSpellingHeightChanged = syncNativeTopSpellingBandConstraints()
    let targetTopRowHeight = shownTopRowHeight
    let topRowHeightChanged = topRowHeightConstraint?.constant != targetTopRowHeight || topSpellingHeightChanged
    if topRowHeightChanged {
      topRowHeightConstraint?.constant = targetTopRowHeight
      syncTopBarCompactChrome()
      updatePreferredKeyboardHeight()
      updateCandidateCanvasMetrics()
    }

    if showPanelSpellings {
      nineKeyStripSpellingBar.update(
        items: displayedItems,
        selectedIndex: selectedSpellingIndex,
        readingPrefix: bubblePrefixArg,
        skin: skin,
        palette: candidatePalette,
        canvasLoaded: candidateCanvasSkin?.panelLoaded == true,
        selectionConfig: effectiveSpellingSelectionConfig)
    }
    if nineKeyStripSpellingBar.isHidden == showPanelSpellings {
      nineKeyStripSpellingBar.isHidden = !showPanelSpellings
    }
    let hideCandidateScroll = (!showsGlidePreview && visibleCandidates.isEmpty)
      || (!showsGlidePreview && visibleDiagnostic != nil)
      || usesTopBarSpellings
    if candidateScrollView.isHidden != hideCandidateScroll {
      candidateScrollView.isHidden = hideCandidateScroll
    }
    let hideSpacer = !hideCandidateScroll || showPanelSpellings || (!showsGlidePreview && visibleDiagnostic != nil)
    if candidateEmptySpacer.isHidden != hideSpacer {
      candidateEmptySpacer.isHidden = hideSpacer
    }
    return topRowHeightChanged
  }

  /// 九键点击「选拼音」：多音节时确认锁定当前高亮（或首段）候选拼音并切到剩余音节；单音节不误锁，交由左右滑动原地切换。
  func confirmMultiSyllableNineKeySpelling() {
    guard hasComposition, !currentNineKeySpellings.isEmpty else { return }
    let displayedItems = visibleTopBarNineKeySpellings
    guard !displayedItems.isEmpty else { return }
    let lastChosenIsLetter = lastChosenNineKeySpelling.map { NineKeySpellingCyclePolicy.isLetter($0.spelling) } ?? false
    let isBrowsing = lastChosenNineKeySpelling?.isBrowsing == true
    let lockedSegments = NineKeySpellingCyclePolicy.lockedSegments(
      preedit: currentNineKeyPreedit,
      editingText: currentNineKeyEditingText,
      lastChosenIsLetter: lastChosenIsLetter,
      isBrowsing: isBrowsing
    )
    let unlockedDigits = NineKeySpellingCyclePolicy.unlockedDigitCount(
      preedit: currentNineKeyPreedit,
      editingText: currentNineKeyEditingText,
      lastChosenIsLetter: lastChosenIsLetter,
      isBrowsing: isBrowsing
    )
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
    guard let target = SpaceCandidateSwipePolicy.confirmMultiSyllableSpellingTarget(
      in: displayedItems,
      currentDisplayed: currentDisplayed,
      unlockedDigits: unlockedDigits,
      lockedSegmentCount: lockedSegments.count,
      reading: currentNineKeyReading
    ) else { return }
    chooseVisibleNineKeySpelling(at: UInt(target.engineIndex))
  }

  /// 26 键全拼滑行态点击「选拼音」：多音节时确认锁定当前高亮项（未浏览时锁首项）进左侧气泡并切下一段；仅剩最后一段时原地循环浏览。
  func confirmOrCycleQuanpinGlideSpelling() {
    guard hasComposition, !currentNineKeySpellings.isEmpty else { return }
    let displayedItems = visibleTopBarNineKeySpellings
    guard !displayedItems.isEmpty else { return }
    let readingWithoutPrefix = topBarComposingReading.hasPrefix(visiblePhrasePrefix)
      ? String(topBarComposingReading.dropFirst(visiblePhrasePrefix.count))
      : topBarComposingReading
    let totalSyllables = readingWithoutPrefix.split(separator: "'", omittingEmptySubsequences: true).count
    let lockedSyllables = currentQuanpinLockedSpelling.split(separator: "'", omittingEmptySubsequences: true).count
    if totalSyllables > lockedSyllables + 1 {
      let targetDisplayed: Int = {
        guard let last = lastChosenNineKeySpelling,
              last.isBrowsing,
              last.spellings == currentNineKeySpellings,
              let idx = displayedItems.firstIndex(where: { $0.raw == last.spelling }) else { return 0 }
        return idx
      }()
      chooseVisibleNineKeySpelling(at: UInt(displayedItems[targetDisplayed].engineIndex))
    } else {
      cycleQuanpinSpellingInPlace()
    }
  }

  /// 26 键全拼展开面板点击「选拼音」：原地循环浏览下一个候选拼音（不提前锁段）。
  func cycleQuanpinSpellingInPlace() {
    guard hasComposition, currentNineKeySpellings.count >= 2 else { return }
    let displayedItems = visibleTopBarNineKeySpellings
    guard displayedItems.count >= 2 else { return }
    let currentIndex: Int = {
      guard let last = lastChosenNineKeySpelling,
            last.isBrowsing,
            last.spellings == currentNineKeySpellings,
            let idx = displayedItems.firstIndex(where: { $0.raw == last.spelling }) else { return 0 }
      return idx
    }()
    let nextIndex = (currentIndex + 1) % displayedItems.count
    _ = browseVisibleNineKeySpelling(at: UInt(displayedItems[nextIndex].engineIndex))
  }

  /// 九键面板两栏里的按键。选拼音、退格、筛选都会让 Engine 换一代候选，`refreshCandidatePanelAnnotations` 按新的一代重建面板，面板不关。
  func handleNineKeyPanelAction(_ action: KeyboardNineKeyPanelColumns.Action) {
    switch action {
    case .spelling(let index):
      playInputClick()
      chooseVisibleNineKeySpelling(at: UInt(index))
    case .stroke(let key):
      playInputClick()
      setNineKeyFilter(singleCharacter: currentNineKeySingleCharacter, strokes: currentNineKeyStrokes + key)
    case .back:
      playInputClick()
      closeKeyboardPicker()
    case .cycleSpelling:
      playInputClick()
      if nineKeyPanelStrokeMode {
        nineKeyPanelStrokeMode = false
        if !currentNineKeyStrokes.isEmpty {
          setNineKeyFilter(singleCharacter: currentNineKeySingleCharacter, strokes: "")
        } else {
          updateNineKeyPanelColumns()
        }
        return
      }
      if inputScheme == .quanpin {
        if currentQuanpinGlideSpellingActive {
          confirmOrCycleQuanpinGlideSpelling()
        } else {
          cycleQuanpinSpellingInPlace()
        }
      } else {
        confirmMultiSyllableNineKeySpelling()
      }
    case .delete:
      // 笔画模式下先删笔画，删完了才删拼音。
      if nineKeyPanelStrokeMode && !currentNineKeyStrokes.isEmpty {
        playInputClick(.backspace)
        setNineKeyFilter(singleCharacter: currentNineKeySingleCharacter,
                         strokes: String(currentNineKeyStrokes.dropLast()))
      } else {
        handleBackspace()
      }
    case .clear:
      playInputClick()
      render(discardComposition())
    case .toggleStrokes:
      playInputClick()
      nineKeyPanelStrokeMode.toggle()
      // 回到拼音时把笔画筛选一起去掉，否则左栏已经看不见笔画，候选却还按它筛。
      if !nineKeyPanelStrokeMode && !currentNineKeyStrokes.isEmpty {
        setNineKeyFilter(singleCharacter: currentNineKeySingleCharacter, strokes: "")
      } else {
        updateNineKeyPanelColumns()
      }
    case .toggleSingleCharacter:
      playInputClick()
      setNineKeyFilter(singleCharacter: !currentNineKeySingleCharacter, strokes: currentNineKeyStrokes)
    }
  }

  func setNineKeyFilter(singleCharacter: Bool, strokes: String) {
    if discardStaleNineKeyCompositionAtControlBoundary() { return }
    let snapshot = session.setNineKeyFilter(singleCharacter: singleCharacter, strokes: strokes)
    render(snapshot)
    // Engine 用诊断码报笔画词库不可用，换成用户看得懂的话。
    if snapshot.diagnosticText?.contains("LANGUAGE_DICTIONARY_UNAVAILABLE") == true {
      showDiagnostic("笔画词库不可用")
      renderCandidateStrip()
    }
  }

  /// 组字还在、筛选还开着时把单字和笔画筛选都关掉：面板收起之后看不到筛选状态，候选不该还被筛着。
  func clearNineKeyFilter() {
    guard hasComposition, currentNineKeySingleCharacter || !currentNineKeyStrokes.isEmpty else { return }
    render(session.setNineKeyFilter(singleCharacter: false, strokes: ""))
  }

  /// 键区里的按键行由 `closeKeyboardPicker` 末尾随 `keyAreaPanel` 一起恢复，这里以 `0.162s` 实景快收面板并同步驱动键区弹簧复位。
  func closeCandidatePanel(clearingNineKeyFilter: Bool = true, animated: Bool = true) {
    guard let panel = candidatePanel else {
      if !animated { candidatePanelTransitionController.cancelActiveClose() }
      return
    }
    let shouldAnimateClose = animated && shouldAnimateCandidatePanel && !panel.bounds.isEmpty
    candidatePanel = nil
    candidatePanelFullSnapshot = nil
    candidatePanelSnapshot = nil
    let hadStripFilter = expandedStripKeptOffsets != nil
    expandedStripKeptOffsets = nil
    candidateScrollView.isScrollEnabled = true
    let wasNineKeyPanel = nineKeyPanelColumns != nil
    nineKeyPanelColumns = nil
    nineKeyPanelStrokeMode = false
    if !hasComposition { lastChosenNineKeySpelling = nil }
    if hadStripFilter || wasNineKeyPanel {
      renderCandidateStrip()
    } else {
      updateNineKeyStripSpellingBar()
    }
    candidatePanelTransitionController.closeLivePanel(
      panel,
      animated: shouldAnimateClose,
      alongsideKeyRestore: {
        if shouldAnimateClose {
          self.animateCandidatePanelTransition(animations: {
            self.setKeyRowsExitState(hidden: false)
            self.updateExpandRotation()
          })
        } else {
          self.updateExpandRotation()
        }
      }
    )
    UIAccessibility.post(notification: .layoutChanged, argument: expandCandidatesButton)
    if wasNineKeyPanel && clearingNineKeyFilter { clearNineKeyFilter() }
  }

  /// 仅同步展开控件模型显隐（在候选栈布局前无动画执行，避免右侧 `⌄` / `×` 滞后改宽触发同帧二次重排）。
  @discardableResult
  func syncExpandControlVisibility() -> Bool {
    let expandHidden: Bool
    let closeHidden: Bool
    let dividerHidden: Bool
    if activeGlideLivePreview != nil {
      expandHidden = true
      closeHidden = true
      dividerHidden = true
    } else {
      // 只要组字有候选就提供，与设计稿一致。网格列出会话的完整结果，所以会话不持有的列表不提供这个控件：英文联想和手写识别结果。
      // 上屏后联想没有组字，但候选同样是会话的，展开键和关闭键按用户在「联想栏按键」里选的样式出现（`NextWordPredictionButtons`）。
      let prediction = visibleCandidatesArePrediction && visibleDiagnostic == nil
      let buttons = prediction ? NextWordPredictionButtons.style(in: session.sharedPreferences) : .expandOnly
      expandHidden = !(hasComposition || prediction) || visibleCandidates.isEmpty || visibleDiagnostic != nil
        || !buttons.allowsExpand(prediction: prediction)
      closeHidden = !buttons.showsClose(prediction: prediction)
      dividerHidden = expandHidden && closeHidden
    }
    var changed = false
    if expandCandidatesButton.isHidden != expandHidden {
      expandCandidatesButton.isHidden = expandHidden
      changed = true
    }
    if closePredictionButton.isHidden != closeHidden {
      closePredictionButton.isHidden = closeHidden
      changed = true
    }
    if expandDivider.isHidden != dividerHidden {
      expandDivider.isHidden = dividerHidden
      changed = true
    }
    return changed
  }

  /// 在候选行完成几何布局后同步展开按钮高亮底衬并按需触发首次显现弹簧。
  func finalizeExpandControlAppearance() {
    if activeGlideLivePreview == nil {
      let skin = activeSkin
      topStripModeTransitionController.syncExpandButtonHighlightGeometry(
        on: expandCandidatesButton,
        tintColor: candidatePalette?.secondary ?? skin.secondary
      )
    }
    topStripModeTransitionController.animateExpandControlsVisibilityIfNeeded(
      expandButton: expandCandidatesButton,
      closeButton: closePredictionButton,
      divider: expandDivider,
      style: candidateTransitionStyle
    )
  }

  /// 联想候选栏上的关闭键：送取消清掉上屏后联想。引擎对联想的取消报已处理，不上屏、不往文档写任何字符（空格会选中高亮的一条），已上屏的词序照旧保留；候选清空后候选条换回工具栏。候选网格开着时先收起，再取消。
  func dismissPrediction() {
    playInputClick()
    guard enginePrediction else {
      renderCandidateStrip()
      return
    }
    if candidatePanel != nil { closeKeyboardPicker() }
    render(session.cancel())
  }

  // The engine's local input modes open on a capital carried with a shift-only modifier, which this
  // keyboard has no key for. While nothing is being composed the strip's own name is dead space, so
  // it doubles as the way in; during a composition it goes back to showing the preedit and the menu
  // is withdrawn, because a mode cannot open on top of a composition anyway.
  // `key` is the mode's field in the shared `local_modes` preference.
}
