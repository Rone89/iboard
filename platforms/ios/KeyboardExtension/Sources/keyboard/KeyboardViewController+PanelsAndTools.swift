import SwiftUI
import CoreFoundation
import UIKit

/// 释义卡片、选中文本回点重选、文本编辑面板、常用语、符号面板与键盘切换面板模块。
extension KeyboardViewController {
  // MARK: - 释义卡片（#10915）

  /// 长按候选条第 `index` 个候选：打开释义卡片。条件与原来的长按菜单相同：写中文的方案、不在本地模式、候选条上不是邮箱后缀；其余情况（英文建议、韩文汉字、日文）长按照旧什么也不做。
  @discardableResult
  func showGlossCard(at index: Int) -> Bool {
    guard isChineseMode, inputScheme.writesChinese, !isInLocalMode, visibleEmailSuffixes.isEmpty,
          visibleCandidates.indices.contains(index), index < candidatePageSize else { return false }
    if inputScheme == .nineKey, hasComposition || enginePrediction {
      let document = KeyboardHostContext.documentIdentifier(for: textDocumentProxy)
      let origin = asynchronousInputDocument ?? inputContext.documentIdentifier
      guard let document, document == origin, !isCredentialField else {
        discardNineKeyCompositionFromAnotherEditor(document: document)
        return false
      }
    }
    openGlossCard(CandidateGlossCardTarget(
      origin: .strip(index: index),
      word: visibleCandidates[index],
      source: visibleCandidateSources.indices.contains(index) ? visibleCandidateSources[index] : -1,
      offline: visibleCandidateGlosses.indices.contains(index) ? visibleCandidateGlosses[index] : "",
      onCurrentPage: true, composition: visiblePreedit))
    return true
  }

  /// 长按展开网格里的第 `index` 个候选，位置是网格这一代完整列表里的位置。
  func showPanelGlossCard(at index: Int) {
    guard isChineseMode, inputScheme.writesChinese, !isInLocalMode,
          let snapshot = candidatePanelSnapshot, snapshot.entries.indices.contains(index) else { return }
    let entry = snapshot.entries[index]
    openGlossCard(CandidateGlossCardTarget(
      origin: .panel(generation: snapshot.generation, globalIndex: entry.index, highlighted: entry.highlighted,
                     fixedPosition: entry.fixedPosition),
      word: entry.text, source: entry.source, offline: entry.translation,
      onCurrentPage: session.isOnCurrentPage(generation: snapshot.generation, globalIndex: entry.index),
      composition: visiblePreedit))
  }

  /// 卡片从候选条打开时装进按键区，与其他键区面板一样；从展开网格打开时叠在网格上，关掉卡片回到网格。顶栏上盖一层透明按钮，点卡片外的候选栏就关掉卡片。
  func openGlossCard(_ target: CandidateGlossCardTarget) {
    closeGlossCard()
    var panel: UIView?
    if case .panel = target.origin { panel = candidatePanel }
    if panel == nil, keyAreaPanel != nil { closeKeyboardPicker() }
    let card = CandidateGlossCardView(
      content: glossCardContent(target), skin: KeyboardTheme.current,
      onCommit: { [weak self] in self?.commitGlossCardTranslation() },
      onCopy: { [weak self] in self?.copyGlossCardTranslation() },
      onClose: { [weak self] in self?.closeGlossCard() })
    card.setMoreMenu(glossCardMenu(target))
    glossCard = card
    glossCardTarget = target
    glossCardDocument = KeyboardHostContext.documentIdentifier(for: textDocumentProxy)
    if let panel {
      card.translatesAutoresizingMaskIntoConstraints = false
      keyboardLayoutSurface.addSubview(card)
      NSLayoutConstraint.activate([
        card.topAnchor.constraint(equalTo: panel.topAnchor),
        card.bottomAnchor.constraint(equalTo: panel.bottomAnchor),
        card.leadingAnchor.constraint(equalTo: panel.leadingAnchor),
        card.trailingAnchor.constraint(equalTo: panel.trailingAnchor),
      ])
    } else {
      installPanel(card)
    }
    guard card.superview != nil, let topRow = compositionContainer else {
      closeGlossCard()
      return
    }
    let dismissArea = UIButton(type: .custom)
    dismissArea.accessibilityLabel = "关闭释义"
    dismissArea.accessibilityIdentifier = "glossCardDismissArea"
    dismissArea.addAction(UIAction { [weak self] _ in self?.closeGlossCard() }, for: .primaryActionTriggered)
    dismissArea.translatesAutoresizingMaskIntoConstraints = false
    keyboardLayoutSurface.addSubview(dismissArea)
    NSLayoutConstraint.activate([
      dismissArea.topAnchor.constraint(equalTo: topRow.topAnchor),
      dismissArea.bottomAnchor.constraint(equalTo: topRow.bottomAnchor),
      dismissArea.leadingAnchor.constraint(equalTo: topRow.leadingAnchor),
      dismissArea.trailingAnchor.constraint(equalTo: topRow.trailingAnchor),
    ])
    glossCardDismissArea = dismissArea
    requestGlossCardTranslation(target)
    UIAccessibility.post(notification: .layoutChanged, argument: card.initialAccessibilityElement)
  }

  /// 关掉卡片：从候选条打开的恢复按键，从网格打开的露出网格。为它发出的单个翻译请求一并取消。
  func closeGlossCard() {
    guard let card = glossCard else { return }
    glossCard = nil
    glossCardTarget = nil
    translations.cancelSingle()
    card.removeFromSuperview()
    glossCardDismissArea?.removeFromSuperview()
    glossCardDismissArea = nil
    if keyAreaPanel === card {
      keyAreaPanel = nil
      setKeyRowsCovered(false)
      updateToolbarActiveState()
    }
    UIAccessibility.post(notification: .layoutChanged, argument: candidatePanel ?? candidateStrip.buttons.first)
  }

  /// 释义或译文到了，或者候选换了一代：换上新内容。组字变了（上屏、退格、换了输入框）才关卡片；同一个组字里换代（云候选、AI 候选晚到）按文字重新找到这个候选。`panelSnapshot` 是网格刚读到的完整列表。
  func refreshGlossCard(panelSnapshot: CandidatePanelSnapshot? = nil) {
    guard let card = glossCard, var target = glossCardTarget else { return }
    guard let document = glossCardDocument,
          KeyboardHostContext.documentIdentifier(for: textDocumentProxy) == document,
          !isCredentialField,
          visiblePreedit == target.composition else {
      closeGlossCard()
      return
    }
    switch target.origin {
    case let .strip(index):
      guard visibleEmailSuffixes.isEmpty, !visibleCandidates.isEmpty else {
        closeGlossCard()
        return
      }
      // 这一页上暂时找不到它时卡片留着，「更多操作」里只剩不经词库的那几项，等它回来。
      if let found = CandidateGlossCardTarget.relocate(
        word: target.word, previous: index, in: Array(visibleCandidates.prefix(candidatePageSize))) {
        target = CandidateGlossCardTarget(
          origin: .strip(index: found), word: target.word, source: target.source,
          offline: visibleCandidateGlosses.indices.contains(found) ? visibleCandidateGlosses[found] : "",
          onCurrentPage: target.onCurrentPage, composition: target.composition)
      }
    case let .panel(_, globalIndex, _, _):
      guard candidatePanel != nil else {
        closeGlossCard()
        return
      }
      // 网格原地换成新的一代时（AI 回答到了，`refreshCandidatePanelAnnotations`）按文字跟过去，原位置上还是它就留在原位。
      if let panelSnapshot {
        let texts = panelSnapshot.entries.map(\.text)
        let previous = panelSnapshot.entries.firstIndex { $0.index == globalIndex } ?? -1
        if let found = CandidateGlossCardTarget.relocate(word: target.word, previous: previous, in: texts) {
          let entry = panelSnapshot.entries[found]
          target = CandidateGlossCardTarget(
            origin: .panel(generation: panelSnapshot.generation, globalIndex: entry.index, highlighted: entry.highlighted,
                           fixedPosition: entry.fixedPosition),
            word: target.word, source: target.source, offline: entry.translation,
            onCurrentPage: target.onCurrentPage, composition: target.composition)
        }
      }
    }
    glossCardTarget = target
    card.update(content: glossCardContent(target), moreMenu: glossCardMenu(target))
  }

  /// 卡片上的内容：每个目标语言一段，用的是候选条下面画的同一条译文（离线释义和在线译文谁优先也一样），不受「仅当前高亮」限制：缓存里已经有的译文都拿出来。
  func glossCardContent(_ target: CandidateGlossCardTarget) -> CandidateGlossCardContent {
    var languages = [CandidateTranslationPreference.primary]
    if let secondary = CandidateTranslationPreference.secondary { languages.append(secondary) }
    let allowed = CandidateGlossPreference.enabled && !CandidateTranslationStore.sourceGetsNoGloss(target.source)
    return CandidateGlossCardContent(
      candidate: chineseOutput(target.word, source: target.source),
      languages: languages.enumerated().map { position, language in
        (language.title, allowed ? glossEntry(word: target.word, language: language,
                                               offline: position == 0 ? target.offline : "", translated: true) : nil)
      },
      route: translationRoute,
      serviceAvailable: CandidateTranslationPreference.onlineEnabled && translationRoute != .none)
  }

  /// 还没有在线译文时，按候选条请求译文的同一套条件为这一个候选请求一次。只请求当前页上的候选：PRIVACY.md 写的是「当前页的中文候选词」。
  func requestGlossCardTranslation(_ target: CandidateGlossCardTarget) {
    guard target.onCurrentPage, CandidateGlossPreference.enabled, CandidateTranslationPreference.onlineEnabled,
          translationRoute != .none, hasFullAccess, glossesCandidates, !isInLocalMode,
          translationRoute != .account || translationAccountScope != nil else { return }
    var codes = [CandidateTranslationPreference.primary.code]
    if let secondary = CandidateTranslationPreference.secondary { codes.append(secondary.code) }
    translations.requestSingle(word: target.word, source: target.source, codes: codes)
  }

  /// 原来长按菜单里的全部操作（以词定字、可上屏释义、优先显示、固定排位、删除词条、朗读、加入生词本），收进卡片的「更多操作」。
  func glossCardMenu(_ target: CandidateGlossCardTarget) -> UIMenu? {
    let elements: [UIMenuElement]
    switch target.origin {
    case let .strip(index):
      // 换代后这一页上暂时没有它：词库操作没有对象，只留朗读和加入生词本。
      elements = visibleCandidates.indices.contains(index) && visibleCandidates[index] == target.word
        ? candidateMenuElements(at: index)
        : personalWordbookElements(
          candidate: target.word, glosses: glossCardContent(target).sections.map { $0.senses.joined(separator: "; ") })
    case let .panel(generation, globalIndex, highlighted, fixedPosition):
      elements = candidateMenuElements(
        generation: generation, globalIndex: globalIndex, candidate: target.word, offlineGloss: target.offline,
        source: target.source, highlighted: highlighted, fixedPosition: fixedPosition)
    }
    guard !elements.isEmpty else { return nil }
    return UIMenu(children: elements.map(closingGlossCard))
  }

  /// 「更多操作」里的一项：先关掉卡片，再做原来长按菜单里的那件事，与菜单选了一项就收起一样。
  func closingGlossCard(_ element: UIMenuElement) -> UIMenuElement {
    if let menu = element as? UIMenu { return menu.replacingChildren(menu.children.map(closingGlossCard)) }
    guard let action = element as? UIAction else { return element }
    return UIAction(title: action.title, image: action.image, discoverabilityTitle: action.discoverabilityTitle,
                    attributes: action.attributes, state: action.state) { [weak self] _ in
      self?.closeGlossCard()
      action.performWithSender(nil, target: nil)
    }
  }

  /// 卡片打开时的组字还在不在；不在了（上屏、退格、换了输入框）按钮不能再把译文写进文档。候选换代不算：上屏的是译文，用不着候选在哪个位置。
  func glossCardTargetIsCurrent(_ target: CandidateGlossCardTarget) -> Bool {
    visiblePreedit == target.composition
  }

  /// 「上屏译文」：结束组字，上屏第一目标语言的译文，不是候选原文。与长按菜单里上屏释义的做法相同。
  func commitGlossCardTranslation() {
    guard let target = glossCardTarget, let text = glossCard?.content.primaryTranslation else { return }
    guard let document = glossCardDocument else { closeGlossCard(); return }
    func editorIsCurrent() -> Bool {
      KeyboardHostContext.documentIdentifier(for: textDocumentProxy) == document && !isCredentialField
    }
    guard editorIsCurrent() else { closeGlossCard(); return }
    session.flushPendingCharacters()
    guard editorIsCurrent(), glossCardTargetIsCurrent(target) else { closeGlossCard(); return }
    playInputClick()
    closeKeyboardPicker()
    insertOwnText(text, source: .local, whileEditorIsCurrent: editorIsCurrent)
    guard editorIsCurrent() else { return }
    render(session.cancel())
    if editorIsCurrent() { UIAccessibility.post(notification: .announcement, argument: "已输入 \(text)") }
  }

  /// 「复制译文」：写进系统剪贴板。键盘扩展没有完全访问时 iOS 不让它写剪贴板，卡片上说明原因，不静默失败。
  func copyGlossCardTranslation() {
    guard let card = glossCard, let text = card.content.primaryTranslation else { return }
    guard hasFullAccess else {
      card.showNotice(CandidateGlossCardContent.copyNeedsFullAccess)
      UIAccessibility.post(notification: .announcement, argument: CandidateGlossCardContent.copyNeedsFullAccess)
      return
    }
    playInputClick()
    UIPasteboard.general.string = text
    card.showNotice(CandidateGlossCardContent.copied)
    UIAccessibility.post(notification: .announcement, argument: CandidateGlossCardContent.copied)
  }

  /// What a long press on a candidate's gloss offers. The action is deferred until the menu opens,
  /// so a chip reused for another composition cannot insert a stale translation.
  func glossMenuElements(
    _ glosses: [String], isCurrent: @escaping () -> Bool
  ) -> [UIMenuElement] {
    let saved = glosses.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
    guard !saved.isEmpty, let document = KeyboardHostContext.documentIdentifier(for: textDocumentProxy) else { return [] }
    return saved.map { gloss in
      UIAction(title: gloss, image: UIImage(systemName: "character.bubble")) { [weak self] _ in
        guard let self else { return }
        @MainActor func editorIsCurrent() -> Bool {
          KeyboardHostContext.documentIdentifier(for: textDocumentProxy) == document && !isCredentialField
        }
        guard editorIsCurrent() else { return }
        session.flushPendingCharacters()
        guard editorIsCurrent(), isCurrent() else { return }
        playInputClick()
        insertOwnText(gloss, source: .local, whileEditorIsCurrent: editorIsCurrent)
        guard editorIsCurrent() else { return }
        render(session.cancel())
        if editorIsCurrent() { UIAccessibility.post(notification: .announcement, argument: "已输入 \(gloss)") }
      }
    }
  }

  func glossMenuElements(at index: Int) -> [UIMenuElement] {
    guard visibleCandidates.indices.contains(index) else { return [] }
    let candidate = visibleCandidates[index]
    let revision = candidateRevision
    return glossMenuElements(candidateGlosses(at: index)) { [weak self] in
      guard let self, candidateRevision == revision,
            visibleCandidates.indices.contains(index), visibleCandidates[index] == candidate else {
        return false
      }
      return true
    }
  }

  /// What a long press on a strip candidate offers.
  ///
  /// The expanded panel shares this menu through the overload below. It built its own chips and
  /// gave them none, so the press that managed an entry on the strip did nothing once the list was
  /// expanded -- and the expanded list is exactly where a rarely used entry is reached.
  func candidateMenuElements(at index: Int) -> [UIMenuElement] {
    // 邮箱后缀不是词条，长按没有固定、删除或以词定字可做。
    guard isChineseMode, inputScheme.writesChinese, !isInLocalMode, visibleEmailSuffixes.isEmpty,
          visibleCandidates.indices.contains(index) else { return [] }
    let candidate = visibleCandidates[index]
    let revision = candidateRevision
    let glosses = glossMenuElements(at: index)
    let fixedPosition = visibleCandidateFixedPositions.indices.contains(index) ? visibleCandidateFixedPositions[index] : 0
    let identity = visibleCandidateIdentities.indices.contains(index) ? visibleCandidateIdentities[index] : nil
    // 上屏后联想不是正在输入的编码的候选，固定、删除和以词定字都没有对象，与 Android 一样只留释义、朗读和生词本。
    if visibleCandidatesArePrediction {
      return glosses + personalWordbookElements(candidate: candidate, glosses: candidateGlosses(at: index))
    }
    let management = candidateMenuElements(candidate: candidate, fixedPosition: fixedPosition) { [weak self] operation in
      guard let self, candidateRevision == revision,
            visibleCandidates.indices.contains(index), visibleCandidates[index] == candidate else { return nil }
      guard visibleCandidateEngineIndices.indices.contains(index) else { return nil }
      if let identity {
        return session.editCandidate(generation: identity.generation, globalIndex: identity.index, action: operation)
      }
      return session.editCandidate(at: UInt(visibleCandidateEngineIndices[index]), expectedWord: candidate, action: operation)
    }
    let source = visibleCandidateSources.indices.contains(index) ? visibleCandidateSources[index] : -1
    let edges = wordCharacterMenuElements(candidate: candidate, source: source) { [weak self] last in
      guard let self, candidateRevision == revision,
            visibleCandidates.indices.contains(index), visibleCandidates[index] == candidate else { return nil }
      guard visibleCandidateEngineIndices.indices.contains(index) else { return nil }
      if let identity {
        return session.selectCandidateEdge(generation: identity.generation, globalIndex: identity.index, last: last)
      }
      return session.selectCandidateEdge(at: UInt(visibleCandidateEngineIndices[index]), last: last)
    }
    return edges + glosses + management + personalWordbookElements(candidate: candidate, glosses: candidateGlosses(at: index))
  }

  /// The same menu for a candidate identified the way the expanded panel holds it. Panel positions
  /// index the engine's whole answer, not the visible strip, so they cannot use the visible index.
  func candidateMenuElements(generation: UInt64, globalIndex: UInt64) -> [UIMenuElement] {
    guard isChineseMode, inputScheme.writesChinese, !isInLocalMode, !enginePrediction else { return [] }
    let entry = (try? CandidatePanelSnapshot.decode(session.allCandidates()))
      .flatMap { $0.generation == generation ? $0.entries.first { $0.index == globalIndex } : nil }
    return candidateMenuElements(candidate: entry?.text, fixedPosition: entry?.fixedPosition ?? 0) { [weak self] operation in
      self?.session.editCandidate(generation: generation, globalIndex: globalIndex, action: operation)
    }
  }

  func candidateMenuElements(
    generation: UInt64, globalIndex: UInt64, candidate: String, offlineGloss: String, source: Int, highlighted: Bool,
    fixedPosition: Int
  ) -> [UIMenuElement] {
    guard isChineseMode, inputScheme.writesChinese, !isInLocalMode else { return [] }
    let glosses = glossMenuElements(glosses(word: candidate, offline: offlineGloss, source: source,
                                            highlighted: highlighted)) { [weak self] in
      guard let self else { return false }
      return expandedGlossMenuCandidateIsCurrent(generation: generation, globalIndex: globalIndex, candidate: candidate)
    }
    let personal = personalWordbookElements(
      candidate: candidate,
      glosses: self.glosses(word: candidate, offline: offlineGloss, source: source, highlighted: highlighted))
    guard !enginePrediction else { return glosses + personal }
    let onCurrentPage = session.isOnCurrentPage(generation: generation, globalIndex: globalIndex)
    // 后页只开放两种普通话九键的词库词取首/末字，词库操作和线上请求仍限原来位置。
    let maySelectExpandedWord = inputScheme == .nineKey && (source == 0 || source == 1)
    guard onCurrentPage || maySelectExpandedWord else { return glosses + personal }
    let management = onCurrentPage ? candidateMenuElements(candidate: candidate, fixedPosition: fixedPosition) { [weak self] operation in
      self?.session.editCandidate(generation: generation, globalIndex: globalIndex, action: operation)
    } : []
    let edges = wordCharacterMenuElements(candidate: candidate, source: source) { [weak self] last in
      guard let self else { return nil }
      closeKeyboardPicker()
      return onCurrentPage
        ? session.selectCandidateEdge(generation: generation, globalIndex: globalIndex, last: last)
        : session.selectExpandedCandidateEdge(generation: generation, globalIndex: globalIndex, last: last)
    }
    return edges + glosses + management + personal
  }

  /// 面板已保存经校验的完整快照；只复核缓存的身份与文字及实时引擎代次。
  func expandedGlossMenuCandidateIsCurrent(generation: UInt64, globalIndex: UInt64, candidate: String) -> Bool {
    guard candidatePanel != nil,
          let full = candidatePanelFullSnapshot, full.generation == generation,
          full.entries.contains(where: { $0.index == globalIndex && $0.text == candidate }) else {
      return false
    }
    return session.currentCandidateGeneration() == generation
  }

  /// 长按菜单最后一组：「朗读」和「加入生词本」，和 Android、鸿蒙的长按菜单、桌面的候选右键菜单同一个位置。「朗读」在有能读的英文（显示着的英文释义，或候选本身是英文）、又开了完全访问时排在前面：没有完全访问时 iOS 不让键盘扩展播放自己的声音，这一项也就不出。「加入生词本」把候选和它显示着的释义（几种语言各一行）收进背单词的生词本，没有释义时没有这一项。两项都不经过 Engine，组字不变。
  func personalWordbookElements(candidate: String, glosses: [String]) -> [UIMenuElement] {
    []
  }

  func showPersonalWordbookNotice(_ notice: String) {
    showDiagnostic(notice)
    renderCandidateStrip()
    UIAccessibility.post(notification: .announcement, argument: notice)
  }

  /// 以词定字: commit just the first or the last Han character of a longer candidate. Desktop hosts bind it to [ ] or - =; a keyboard extension receives no hardware keys, even on an iPad with one attached, so here it lives in the candidate's long-press menu and follows only the on/off half of the shared `word_character` preference.
  func wordCharacterMenuElements(
    candidate: String, source: Int, select: @escaping (_ last: Bool) -> MetasequoiaInputSnapshot?
  ) -> [UIMenuElement] {
    let stored = session.sharedPreferences?["word_character"] as? [String: Any] ?? [:]
    let han = candidate.filter { $0.unicodeScalars.first?.properties.isUnifiedIdeograph == true }
    guard stored["enabled"] as? Bool ?? true, han.count > 1, let first = han.first, let last = han.last,
          let document = KeyboardHostContext.documentIdentifier(for: textDocumentProxy) else { return [] }
    func action(_ title: String, _ character: Character, last: Bool) -> UIAction {
      UIAction(title: "\(title)「\(chineseOutput(String(character), source: source))」", image: UIImage(systemName: last ? "text.insert" : "text.append")) { [weak self] _ in
        guard let self else { return }
        @MainActor func editorIsCurrent() -> Bool {
          KeyboardHostContext.documentIdentifier(for: textDocumentProxy) == document && !isCredentialField
        }
        guard editorIsCurrent(), let result = select(last), editorIsCurrent() else { return }
        playInputClick()
        render(result, whileEditorIsCurrent: editorIsCurrent)
        if editorIsCurrent(), !result.isHandled { showDiagnostic("当前候选不支持以词定字") }
      }
    }
    return [UIMenu(title: "以词定字", options: .displayInline, children: [
      action("只上屏首字", first, last: false), action("只上屏末字", last, last: true),
    ])]
  }

  /// `fixedPosition` is the slot the word is pinned to, zero when it is not: the menu checks that slot and offers 取消固定 only then. Deleting is not offered for a single character, the same as the Windows candidate menu.
  ///
  /// 没有完全访问、运行时只读准备时整组不提供：这几项都要改词库，只读的会话一律拒绝（#10945），与没有完全访问时不提供「朗读」相同。
  func candidateMenuElements(
    candidate: String?, fixedPosition: Int,
    edit: @escaping (MetasequoiaCandidateAction) -> MetasequoiaInputSnapshot?
  ) -> [UIMenuElement] {
    guard !session.sharedStateIsReadOnly else { return [] }
    func action(_ title: String, _ symbol: String?, _ operation: MetasequoiaCandidateAction,
                destructive: Bool = false, announcement: String? = nil) -> UIAction {
      UIAction(title: title, image: symbol.flatMap { UIImage(systemName: $0) },
               attributes: destructive ? .destructive : []) { [weak self] _ in
        guard let self, let result = edit(operation) else { return }
        render(result)
        if operation == .remove, result.isHandled { recordDictionaryChange() }
        if !result.isHandled { showDiagnostic("当前候选不支持此操作") }
        else if result.diagnosticText == nil {
          playInputClick()
          UIAccessibility.post(notification: .announcement, argument: announcement ?? "已\(title)")
        }
      }
    }
    // The desktop candidate menu fixes a word at any of the first five slots, not only the first; a submenu keeps the five choices out of the top level, where a phone has room for few rows.
    let positions = (UInt8(1)...5).map { position in
      let item = action("第 \(position) 位", nil, .fix(position: position), announcement: "已固定到第 \(position) 位")
      item.state = Int(position) == fixedPosition ? .on : .off
      return item
    }
    var elements: [UIMenuElement] = [
      action("优先显示", "arrow.up", .promote),
      UIMenu(title: "固定排位", image: UIImage(systemName: "pin"), children: positions),
    ]
    if fixedPosition > 0 { elements.append(action("取消固定", "pin.slash", .clearPosition)) }
    if candidate.map({ $0.unicodeScalars.count != 1 }) ?? true {
      elements.append(UIMenu(title: "删除词条…", image: UIImage(systemName: "trash"), options: .destructive, children: [
        action("确认删除此词条", "trash", .remove, destructive: true),
      ]))
    }
    return elements
  }

  func makeSymbolKey(
    symbol: String, accessibilityLabel: String, action: (() -> Void)? = nil
  ) -> UIButton {
    makeIconKey(UIImage(systemName: symbol), accessibilityLabel: accessibilityLabel, action: action)
  }

  /// 显示 `image` 的功能键：SF Symbol 或设计稿的某个模板图标，用按键颜色着色。
  func makeIconKey(
    _ image: UIImage?,
    accessibilityLabel: String,
    symbolConfig: UIImage.SymbolConfiguration? = nil,
    action: (() -> Void)? = nil
  ) -> UIButton {
    let lokeyVisual = usesLokeyKeycapStyle
    var configuration = UIButton.Configuration.plain()
    // 固定圆角模式：避免系统动态字体（如小号 XS/S）把 `background.cornerRadius` 等比缩水，确保键帽圆角与设计/Lokey 精确对齐。
    configuration.cornerStyle = .fixed
    configuration.image = image
    if let symbolConfig {
      configuration.preferredSymbolConfigurationForImage = symbolConfig
    }
    let skin = activeSkin
    configuration.baseForegroundColor = lokeyVisual ? LokeyVisualStyle.foreground : skin.keyForeground
    configuration.background.backgroundColor = lokeyVisual
      ? LokeyVisualStyle.keyFill.resolvedColor(with: traitCollection)
      : skin.functionKeyBackground
    configuration.background.cornerRadius = currentKeyCornerRadius
    let button = KeyboardKeyButton(configuration: configuration)
    button.isFunctionKey = true
    button.pressSoundClass = .function
    if let action {
      button.addAction(UIAction { _ in action() }, for: .primaryActionTriggered)
    }
    button.accessibilityLabel = accessibilityLabel
    decorateKey(button)
    button.addTarget(self, action: #selector(keyPressFeedback(_:)), for: .touchDown)
    return button
  }

  func makeKey(
    title: String,
    accessibilityLabel: String,
    emphasized: Bool = false,
    function: Bool = false,
    action: @escaping () -> Void
  ) -> UIButton {
    makeKey(title: title, accessibilityLabel: accessibilityLabel, emphasized: emphasized, function: function,
            primaryAction: UIAction { _ in action() })
  }

  func makeKey(
    title: String,
    accessibilityLabel: String,
    emphasized: Bool = false,
    function: Bool = false,
    primaryAction: UIAction
  ) -> UIButton {
    let lokeyVisual = usesLokeyKeycapStyle
    var configuration = UIButton.Configuration.plain()
    configuration.cornerStyle = .fixed
    configuration.title = title
    configuration.titleLineBreakMode = .byClipping
    let skin = activeSkin
    configuration.baseForegroundColor = emphasized
      ? (lokeyVisual ? LokeyVisualStyle.actionForeground : skin.actionForeground)
      : (lokeyVisual ? LokeyVisualStyle.foreground : skin.keyForeground)
    configuration.background.backgroundColor =
      emphasized
      ? (lokeyVisual ? LokeyVisualStyle.actionBackground.resolvedColor(with: traitCollection) : skin.actionBackground)
      : lokeyVisual
        ? LokeyVisualStyle.keyFill.resolvedColor(with: traitCollection)
        : (function ? skin.functionKeyBackground : skin.keyBackground)
    configuration.background.cornerRadius = currentKeyCornerRadius
    configuration.titleTextAttributesTransformer = Self.keyLabelTransformer
    let button = KeyboardKeyButton(configuration: configuration, primaryAction: primaryAction)
    button.isFunctionKey = function
    if function {
      button.pressSoundClass = .function
    }
    button.accessibilityLabel = accessibilityLabel
    decorateKey(button)
    // 只挂在造按键的这两处，不放进 `decorateKey`：换皮肤时 `applyKeyboardSkin` 会对所有带底色的按钮再调一次 `decorateKey`，候选词块、面板按钮也在其中，它们不该按下就振。
    button.addTarget(self, action: #selector(keyPressFeedback(_:)), for: .touchDown)
    return button
  }

  /// 26 键的字母键和微软双拼的 `;`：与 `makeKey` 相同，但按键记下每次触摸的按下点（`recordsTouchDown`），动作拿到触发它的按键（`UIAction.sender`），好取走那个按下点。`sendActions` 这类没有触摸的激活也传按键，只是它没有按下点。
  func makeTouchKey(
    title: String, accessibilityLabel: String, action: @escaping (KeyboardKeyButton?) -> Void
  ) -> UIButton {
    let button = makeKey(title: title, accessibilityLabel: accessibilityLabel,
                         primaryAction: UIAction { action($0.sender as? KeyboardKeyButton) })
    (button as? KeyboardKeyButton)?.recordsTouchDown = true
    return button
  }

  /// 当前键盘界面是否处于九键布局（中文九键且未切换到英文或本地功能模式）。
  var isDisplayingNineKeySkinLayout: Bool {
    isChineseMode && !isInLocalMode && inputScheme.isMandarinNineKey
  }

  /// 当前布局生效的主题：若同一皮肤分别为 26 键和 9 键设置了外观参数，则自动按当前布局解析对应配置。
  var activeSkin: KeyboardTheme {
    KeyboardTheme.current.resolved(forNineKey: isDisplayingNineKeySkinLayout)
  }

  func decorateKey(_ button: UIButton) {
    button.addTarget(self, action: #selector(prepareKeyFeedback), for: .touchDown)
    button.layer.cornerCurve = .continuous
    if button.window == nil { keySkinNeedsWindowPass = true }
    let skin = activeSkin
    let lokeyVisual = usesLokeyKeycapStyle
    if let keyButton = button as? KeyboardKeyButton {
      if lokeyVisual {
        if keyButton.pressFeedback == .key { keyButton.pressFeedback = .lokeyKey }
        keyButton.usesLokeyPreviewStyle = true
      } else {
        if keyButton.pressFeedback == .lokeyKey { keyButton.pressFeedback = .key }
        keyButton.usesLokeyPreviewStyle = false
      }
    }
    guard var configuration = button.configuration else { return }
    if let design = skin.design {
      // 已经有按键表面就接着用，只在设计或底色变了时重画；以前每次换装、每次切换 ⇧ 都给按键新建一个表面，丢掉旧的位图重新画。
      let surface = configuration.background.customView as? SkinKeySurfaceView ?? SkinKeySurfaceView()
      if surface.design != design { surface.design = design }
      let fill = configuration.background.backgroundColor ?? skin.keyBackground
      if surface.fillColor != fill { surface.fillColor = fill }
      let stroke = skin.borderColor
      if surface.borderColor != stroke { surface.borderColor = stroke }
      configuration.background.customView = surface
      configuration.background.backgroundColor = .clear
      configuration.background.cornerRadius = 0
      configuration.background.strokeWidth = 0
      button.configuration = configuration
      if let keyButton = button as? KeyboardKeyButton {
        keyButton.setRestingShadow(color: nil, opacity: 0, radius: 0, offset: .zero)
      } else {
        button.layer.shadowOpacity = 0
      }
      return
    }
    configuration.background.customView = nil
    configuration.cornerStyle = .fixed
    configuration.background.cornerRadius = currentKeyCornerRadius
    let resolvedStrokeWidth = lokeyVisual ? 0 : skin.resolvedBorderWidth(for: button.traitCollection)
    configuration.background.strokeWidth = resolvedStrokeWidth
    if lokeyVisual {
      configuration.background.strokeColor = .clear
    } else if skin.isIBoard && (button === shiftButton || button === rightShiftButton) && letterCaseState == .shifted {
      configuration.background.strokeColor = IBoardKeyboardTokens.shiftActiveBorderColor
    } else if skin.isIBoard && returnKeys.contains(where: { $0 === button }) {
      configuration.background.strokeColor = UIColor.white.withAlphaComponent(button.traitCollection.accessibilityContrast == .high ? 0.45 : 0.18)
    } else {
      configuration.background.strokeColor = skin.borderColor
    }
    button.configuration = configuration
    let shadowColor = skin.shadowColor.resolvedColor(with: button.traitCollection).cgColor
    let shadowOpacity: Float = lokeyVisual ? 0 : (skin.hasShadow ? 1 : 0)
    let shadowRadius: CGFloat = lokeyVisual ? 0 : skin.shadowRadius
    let shadowOffset: CGSize = lokeyVisual ? .zero : CGSize(width: 0, height: skin.shadowOffset)
    if let keyButton = button as? KeyboardKeyButton {
      keyButton.setRestingShadow(color: shadowColor, opacity: shadowOpacity, radius: shadowRadius, offset: shadowOffset)
    } else {
      button.layer.shadowColor = shadowColor
      button.layer.shadowOpacity = shadowOpacity
      button.layer.shadowRadius = shadowRadius
      button.layer.shadowOffset = shadowOffset
    }
  }

  override func viewDidLayoutSubviews() {
    super.viewDidLayoutSubviews()
    // 键盘调整的外框按视图宽度算：第一次有了宽度、旋转、浮动与停靠切换，以及单手模式或分离式键盘让收窄失效时，在这里重新放一次（没变时什么也不做）。下面单手和缩进的计算读的是放好之后的宽度。
    applyKeyboardPlacement()
    let column = candidateColumnWidth()
    if abs(column - appliedCandidateColumnWidth) > 0.5 {
      appliedCandidateColumnWidth = column
      if !visibleCandidates.isEmpty { renderCandidateStrip() }
    }
    // iPad 单手的块宽和侧边数字键盘的宽度按键盘宽度算：第一次有了宽度、旋转和台前调度改窗口大小时在这里重排（排法没变时什么也不做）。
    applyOneHanded()
    updateLetterRowInsets()
    if let globe = actionGlobeButton, globe.isHidden != !needsInputModeSwitchKey {
      updateKeyboardLayout()
    }
    updateSplitKeyboardIfNeeded()
    // 转屏或尺寸变化时同步更新数字行显隐、手机左右内边距、横竖屏行距与底行占比。
    if actionRow != nil, let applied = appliedLayoutInputs,
       (keyLayoutStyle.numberRow && applied.numberRowFits != numberRowFits)
       || applied.landscape != isLandscape || applied.largeScreen != phonePaddingLargeScreen
       || applied.lokeyProfile != currentLokeyProfile {
      updateKeyboardLayoutIfNeeded()
    }
    // 单手或分离在上面变了，收窄随之生效或失效。
    applyKeyboardPlacement()
    applyKeyboardMetrics()
    syncTopRowAndSpellingHeights()
    syncTopBarCompactChrome()
    updatePreferredKeyboardHeight()
    topBandCoordinator?.handleViewDidLayoutSubviews()
    updateKeyboardAdjustOverlay()
  }

  override func viewSafeAreaInsetsDidChange() {
    super.viewSafeAreaInsetsDidChange()
    applyKeyboardMetrics()
    syncTopRowAndSpellingHeights()
    syncTopBarCompactChrome()
    updatePreferredKeyboardHeight()
  }

  var showsPhoneLetterRows: Bool {
    formFactor == .phone && letterRowViews.first?.isHidden == false
  }

  /// 当前输入模式（不看数字/符号层开关）在手机字母层是否采用 26 键排布（45pt 紧凑键高）。
  var usesPhoneLetterBaseLayout: Bool {
    guard isChineseMode, !isInLocalMode else { return true }
    if typesLetterGrid { return false }
    return !inputScheme.isMandarinNineKey
      && !inputScheme.isStroke
      && inputScheme != .handwriting
      && inputScheme != .japaneseNineKey
      && !inputScheme.isZhuyin
  }

  /// 手机竖屏当前是否使用 45pt 紧凑键高：26 键字母排本身，以及从它进入的数字九宫格（`123`）和符号层（`#+=`），使切层前后高度一致不跳动。
  var usesPhoneCompactKeyHeight: Bool {
    formFactor == .phone && (letterRowViews.first?.isHidden == false || (showsSymbols && usesPhoneLetterBaseLayout))
  }

  /// 当前样式与设备下实际生效的水平键距：皮肤显式覆盖优先，其次 Lokey 分档键距或全局键距。
  var effectiveKeySpacing: CGFloat {
    if let override = activeSkin.design?.keySpacing {
      return CGFloat(override)
    }
    let stored = KeyboardLayoutPreference.keySpacing
    if lokeyStyleActive && abs(stored - 6.0) < 0.05 {
      return currentLokeyMetrics.horizontalGap
    }
    return CGFloat(stored)
  }

  /// 当前设备形态与方向下生效的排距：皮肤显式覆盖优先，其次 Lokey 分档排距或全局排距。
  var keyRowSpacing: CGFloat {
    if let override = activeSkin.design?.rowSpacing {
      return CGFloat(KeyboardLayoutPreference.effectiveRowSpacing(rowSpacing: override, tablet: formFactor == .tablet, landscape: isLandscape))
    }
    let stored = KeyboardLayoutPreference.rowSpacing
    if lokeyStyleActive && abs(stored - KeyboardLayoutPreference.defaultRowSpacing) < 0.05 {
      return currentLokeyMetrics.verticalGap
    }
    return CGFloat(KeyboardLayoutPreference.effectiveRowSpacing(rowSpacing: stored, tablet: formFactor == .tablet, landscape: isLandscape))
  }

  /// 按键列使用用户设置的排距。
  var keyColumnSpacing: CGFloat {
    keyRowSpacing
  }

  /// 当前是否正显示手机竖屏下的九键「iOS 原生」十键样式（实测外边距 7.5pt、行距 7pt、单行键高 49pt、圆角 10pt）。
  var iosNativeNineKeyActive: Bool {
    formFactor == .phone && !isLandscape && iosNativeNineKeyView?.isHidden == false
  }

  /// 手机竖屏九键「iOS 原生」及其 `123` 数字层共用同一键区高度，避免点 `123` / `返回` 时整块键盘上下跳动 21 pt。
  var iosNativeNineKeyHeightActive: Bool {
    iosNativeNineKeyActive
      || (formFactor == .phone && !isLandscape && isChineseMode && !isInLocalMode && showsSymbols
        && inputScheme == .nineKey && activeKeyLayoutStyle.nineKey == .iosNative)
  }

  /// 九键「iOS 原生」视图在皮肤指定行距时优先跟随皮肤，否则在手机竖屏且用户未改排距默认值时采用实测原生 7 pt 行距。
  var effectiveIOSNativeNineKeyRowSpacing: CGFloat {
    if validationCompactNineKeyHeight != nil { return 3 }
    if let override = activeSkin.design?.rowSpacing {
      return CGFloat(override)
    }
    let stored = KeyboardLayoutPreference.rowSpacing
    if formFactor == .phone && !isLandscape && abs(stored - KeyboardLayoutPreference.defaultRowSpacing) < 0.05 {
      return IOSNativeNineKeyView.nativeRowSpacing
    }
    return keyRowSpacing
  }

  /// 当前键帽圆角：自定义设计皮肤与 `iBoard` 专调圆角优先，否则 iOS 原生九键 10pt、iOS 原生 26 键 9pt（折叠屏 10.5–11.5pt）连续曲率圆角，其余跟随主题默认圆角。
  var currentKeyCornerRadius: CGFloat {
    let skin = activeSkin
    if let design = skin.design { return CGFloat(design.cornerRadius) }
    if skin.isIBoard { return skin.cornerRadius }
    if iosNativeNineKeyActive { return IOSNativeNineKeyView.nativeCornerRadius }
    if lokeyStyleActive { return currentLokeyMetrics.cornerRadius }
    return skin.cornerRadius
  }

  /// 当前设备形态与样式下的键盘四周内边距与顶栏下间距。
  var currentKeyboardPadding: NSDirectionalEdgeInsets {
    if lokeyStyleActive {
      let m = currentLokeyMetrics
      return NSDirectionalEdgeInsets(top: 0, leading: m.horizontalMargin, bottom: m.bottomInset, trailing: m.horizontalMargin)
    }
    if iosNativeNineKeyActive {
      let margin = IOSNativeNineKeyView.nativeHorizontalMargin(largeScreen: isLargeScreen)
      let topInset: CGFloat = measuredHostTopPadding > 0 ? 0 : 2
      return NSDirectionalEdgeInsets(top: topInset, leading: margin, bottom: 4, trailing: margin)
    }
    var insets = formFactor.padding(landscape: isLandscape, largeScreen: phonePaddingLargeScreen)
    if measuredHostTopPadding > 0 { insets.top = 0 }
    return insets
  }

  var currentTopRowGap: CGFloat {
    lokeyStyleActive ? currentLokeyMetrics.topGap : formFactor.topRowGap
  }

  /// 可用行宽（视图尚未给出尺寸时回退屏幕宽度，供 Lokey 像素级约束首帧计算）。
  var effectiveKeyRowWidth: CGFloat {
    if keyRowWidth > 120 { return keyRowWidth }
    let padding = currentKeyboardPadding
    return max(0, UIScreen.main.bounds.width - padding.leading - padding.trailing)
  }

  /// 26 键收紧键帽后保留上下对齐留白，排间距只使用一份额外间距。
  func applyPhoneLetterVerticalPadding() {
    let spacing = keyColumnSpacing
    if keyColumn.spacing != spacing { keyColumn.spacing = spacing }
    let inset = phoneLetterVerticalInset
    let margins = UIEdgeInsets(top: inset, left: 0, bottom: inset, right: 0)
    if keyColumn.layoutMargins != margins || keyColumn.isLayoutMarginsRelativeArrangement != (inset > 0) {
      keyColumn.isLayoutMarginsRelativeArrangement = inset > 0
      keyColumn.layoutMargins = margins
    }
  }

  /// 用户调整之前的键盘高度：按指定 `hostTopPadding` 计算（`0` 为未扣减完整高度，`17` 为带顶部系统带时的实际高度）。
  func preferredKeyboardHeight(forHostTopPadding hostTopPadding: CGFloat) -> CGFloat {
    let baseTop = currentTopRowHeight
    let standardTop = Self.topRowHeight(glossLines: 0)
    let topPinyin = reservesTopPinyinRow ? Self.nativeNineKeyTopSpellingRowHeight(barScale: candidateBarScale) : 0
    if lokeyStyleActive && usesPhoneCompactKeyHeight {
      let rows = formFactor.keyRows(
        numberRow: showsKeyboardNumberRow, handwriting: false,
        landscape: isLandscape, phoneNumberRow: showsPhoneNumberRow)
      return LokeyLayoutMetrics.keyboardHeight(
        topRow: baseTop,
        standardTopRow: standardTop,
        rows: rows,
        metrics: currentLokeyMetrics,
        hostTopPadding: hostTopPadding,
        rowSpacing: keyRowSpacing,
        topPinyinRowHeight: topPinyin
      )
    }
    let defaultTopInset = formFactor.padding(landscape: isLandscape, largeScreen: phonePaddingLargeScreen).top
    let savedTopInset: CGFloat = hostTopPadding > 0
      ? (iosNativeNineKeyHeightActive ? 2 : (lokeyStyleActive ? 0 : defaultTopInset))
      : 0
    let resolvedTopRow = LokeyLayoutMetrics.compactGeneralTopRowHeight(
      baseTopRow: baseTop,
      standardTopRow: standardTop,
      hostTopPadding: hostTopPadding,
      savedTopInset: savedTopInset,
      topPinyinRowHeight: topPinyin
    )
    if iosNativeNineKeyHeightActive {
      let rowSpacing = effectiveIOSNativeNineKeyRowSpacing
      let keyBlock = KeyboardHeightPercent.keyBlockHeight(
        keyHeight: IOSNativeNineKeyView.nativeRowHeight,
        rows: 4,
        rowSpacing: rowSpacing)
      let topInset: CGFloat = hostTopPadding > 0 ? 0 : 2
      return max(120, topInset + resolvedTopRow
        + (resolvedTopRow > 0 ? currentTopRowGap : 0)
        + keyBlock + 4)
    }
    let baseHeight = formFactor.keyboardHeight(
      topRow: resolvedTopRow, rowSpacing: keyRowSpacing,
      landscape: isLandscape, handwriting: isHandwritingVisible, numberRow: showsKeyboardNumberRow,
      letterKeys: usesPhoneCompactKeyHeight, phoneNumberRow: showsPhoneNumberRow, largeScreen: isLargeScreen)
    let effectiveTopInset: CGFloat = hostTopPadding > 0 ? 0 : (lokeyStyleActive ? 0 : defaultTopInset)
    let resolvedSavedTopInset = max(0, defaultTopInset - effectiveTopInset)
    return max(120, baseHeight - resolvedSavedTopInset)
  }

  /// 用户调整之前的键盘高度：Lokey 26 键样式按 7 档分档总高并扣减 iOS 26/27 `hostTopPadding`，其余由内边距、顶栏与各排按键累加而成。
  var preferredKeyboardHeight: CGFloat {
    preferredKeyboardHeight(forHostTopPadding: measuredHostTopPadding)
  }

  /// 手机上画着「按键布局」的顶部数字行，或者数字和符号页上替它占位的补充行：键盘多一排高。
  var showsPhoneNumberRow: Bool {
    formFactor == .phone && (numberRowView?.isHidden == false || symbolExtraRowView?.isHidden == false)
  }

  /// 是否显示第五排按键：iPad 数字行、数字符号页补充行或大千各排。
  var showsKeyboardNumberRow: Bool {
    numberRowView?.isHidden == false || symbolExtraRowView?.isHidden == false
      || zhuyinRowViews.first?.isHidden == false
  }

  /// 实际生效的键盘高度微调：当前皮肤定义了独立高度覆盖时优先采用，切回无覆盖皮肤时自动还原全局高度。
  var effectiveKeyboardHeightAdjustment: CGFloat {
    if let override = activeSkin.design?.heightAdjustment {
      return CGFloat(override)
    }
    return sharedKeyboardHeightAdjustment
  }

  // Only the native portrait nine-key layout (including its 123 layer) has
  // been budgeted for this experimental height.
  var canUseValidationCompactNineKey: Bool {
    iosNativeNineKeyHeightActive && keyboardFrame.bottomLift <= 0.5 && shownTopRowHeight <= 82
  }

  var validationCompactNineKeyHeight: CGFloat? {
    let enabled = compactNineKeyForTesting
      ?? (ValidationCompactNineKey.available && ValidationCompactNineKey.enabled)
    return enabled && canUseValidationCompactNineKey ? ValidationCompactNineKey.height : nil
  }

  var validationCompactNineKeyTool: KeyboardTool? {
    guard ValidationCompactNineKey.available else { return nil }
    return KeyboardTool(id: "validationCompactNineKey", title: "紧凑九键", face: .icon(.keyboardHeight),
                        isToggle: true, selected: ValidationCompactNineKey.enabled,
                        enabled: canUseValidationCompactNineKey || ValidationCompactNineKey.enabled) { [weak self] in
      guard let self else { return }
      ValidationCompactNineKey.enabled.toggle()
      closeKeyboardPicker(animateCandidatePanel: false)
      applyLayoutPreferences()
      updatePreferredKeyboardHeight()
    }
  }

  /// 计算键盘根视图的目标高度（扣除当前设备形态的上下内边距），确保多余宿主高度不会把按钮撑大。
  func expectedKeyboardRootHeight(for visiblePreferred: CGFloat) -> CGFloat {
    let padding = currentKeyboardPadding
    let effective = validationCompactNineKeyHeight ?? (visiblePreferred + effectiveKeyboardHeightAdjustment)
    return max(120, effective - padding.top - padding.bottom)
  }

  /// 键盘视图的高度：键盘本身（默认高度加用户的高度调整），再加键盘调整的底部抬高与兜底 `heightNudge`，
  /// 同步刷新 `preferredContentSize`、`KeyboardInputView.targetKeyboardHeight` 与 `skinBackdrop` 负偏移裁切量。
  func updatePreferredKeyboardHeight() {
    let visiblePreferred = preferredKeyboardHeight
    let expectedRootHeight = expectedKeyboardRootHeight(for: visiblePreferred)
    let nudge = topBandCoordinator?.heightGuard.heightNudge ?? 0
    let adjustedHeight = validationCompactNineKeyHeight
      ?? (visiblePreferred + effectiveKeyboardHeightAdjustment + keyboardFrame.bottomLift + nudge)
    if keyboardHeightConstraint?.constant != adjustedHeight { keyboardHeightConstraint?.constant = adjustedHeight }
    if let maxRootHeight = keyboardRootMaxHeightConstraint, abs(maxRootHeight.constant - expectedRootHeight) > 0.01 {
      maxRootHeight.constant = expectedRootHeight
    }
    if let shell = viewIfLoaded as? ValidationKeyboardSizingShell {
      (keyboardLayoutSurface as? KeyboardInputView)?.targetKeyboardHeight = adjustedHeight
      shell.updateHeight(adjustedHeight)
    } else if let rootInputView = viewIfLoaded as? KeyboardInputView {
      rootInputView.targetKeyboardHeight = adjustedHeight
    }
    if topBandCoordinator?.useIntrinsicHeightOnly != true {
      let targetPreferredSize = CGSize(width: 0, height: adjustedHeight)
      if abs(preferredContentSize.height - targetPreferredSize.height) > 0.01
        || abs(preferredContentSize.width - targetPreferredSize.width) > 0.01 {
        preferredContentSize = targetPreferredSize
      }
    }
    let uncompensatedHeight = preferredKeyboardHeight(forHostTopPadding: 0)
    let topCut = max(0, uncompensatedHeight - visiblePreferred)
    if let backdropTop = skinBackdropTopConstraint, abs(backdropTop.constant - (-topCut)) > 0.01 {
      backdropTop.constant = -topCut
    }
  }

  /// 同步刷新指标、顶栏/拼音行高度与首帧目标高度，供 `topBandCoordinator` 的状态变更与 `hostReady` 共用。
  func applyTopBandMetricsAndHeight() {
    guard isViewLoaded else { return }
    applyKeyboardMetrics()
    syncTopRowAndSpellingHeights()
    syncTopBarCompactChrome()
    updatePreferredKeyboardHeight()
  }

  /// 构造并接线 iOS 26/27 顶部系统带与 ViewService 高度协调器（幂等，支持 `hostReady` 先于 `viewDidLoad` 触发）。
  func configureTopBandCoordinator() {
    guard topBandCoordinator == nil else { return }
    let coordinator = KeyboardTopBandCoordinator(controller: self)
    coordinator.isPortraitPhone = { [weak self] in
      guard let self else { return false }
      return self.formFactor == .phone && !self.isLandscape
    }
    coordinator.isPresented = { [weak self] in
      self?.isPresented == true
    }
    coordinator.isAdjustOverlayOpen = { [weak self] in
      self?.adjustOverlay != nil
    }
    coordinator.isSecureInputField = { [weak self] in
      self?.textDocumentProxy.isSecureTextEntry == true
    }
    coordinator.currentHostTopPadding = { [weak self] in
      self?.measuredHostTopPadding ?? 0
    }
    coordinator.validationPaddingSample = { [weak self] in
      guard let self else { return nil }
      let padding = self.hostTopPaddingSample
      return (padding.value, padding.source, self.skinBackdropTopConstraint.map { -$0.constant })
    }
    coordinator.allowsValidationHeightTrace = { [weak self] in
      self?.privacyGate.allows(.diagnosticLog) == true
    }
    coordinator.currentRequestedHeight = { [weak self] in
      self?.keyboardHeightConstraint?.constant ?? 0
    }
    coordinator.expectedHeightsForEarlyCheck = { [weak self] in
      guard let self else { return [] }
      let extra = self.effectiveKeyboardHeightAdjustment + self.keyboardFrame.bottomLift
      return [
        self.preferredKeyboardHeight + extra,
        self.preferredKeyboardHeight(forHostTopPadding: 0) + extra,
        self.preferredKeyboardHeight(forHostTopPadding: KeyboardTopBandClassifier.systemStripHeight) + extra
      ]
    }
    coordinator.onStripHeightChanged = { [weak self] in
      self?.applyTopBandMetricsAndHeight()
    }
    coordinator.onEnsurePreferredHeightApplied = { [weak self] in
      self?.applyTopBandMetricsAndHeight()
    }
    coordinator.onApplyHeightNudge = { [weak self] _ in
      guard let self, self.isViewLoaded else { return }
      self.updatePreferredKeyboardHeight()
      self.view.setNeedsUpdateConstraints()
      self.view.setNeedsLayout()
    }
    coordinator.onDismissForLeave = { [weak self] in
      self?.dismissKeyboard()
    }
    coordinator.currentLayoutGeometry = { [weak self] in
      guard let self, self.isViewLoaded else { return (-1, -1, -1, -1) }
      let rootRect = self.keyboardRoot.map { $0.convert($0.bounds, to: self.view) }
      let barRect = self.compositionContainer.map { $0.convert($0.bounds, to: self.view) }
      return (rootRect?.minY ?? -1, rootRect?.height ?? -1, barRect?.minY ?? -1, barRect?.height ?? -1)
    }
    topBandCoordinator = coordinator
    coordinator.prepareOnViewDidLoad()
  }

  /// ViewService 宿主通道就绪回调：若早于 `viewDidLoad` 到达先拉起视图装载与诊断配置，再于首帧呈现前推高。
  func handleViewServiceHostReady() {
    loadViewIfNeeded()
    topBandCoordinator?.handleViewServiceHostReady()
  }

  /// 此刻键盘调整的哪些项生效（`KeyboardAdjustCapabilities`）：iPhone 横屏和 iPad 上的手机形态不抬高、不收窄；单手模式和分离式键盘不收窄。
  var adjustCapabilities: KeyboardAdjustCapabilities {
    let formFactor = formFactor
    return KeyboardAdjustCapabilities.resolve(
      idiom: traitCollection.userInterfaceIdiom, formFactor: formFactor, landscape: isLandscape,
      oneHanded: KeyboardOneHandLayout.effective(oneHandedMode, formFactor: formFactor, split: splitKeyboardShown) != .off,
      split: splitKeyboardShown)
  }

  /// 键盘外框此刻在视图里的横向位置和底部抬高，按视图宽度和生效的项算出。
  var keyboardFrame: KeyboardAdjustFrame {
    KeyboardAdjustLayout.frame(containerWidth: view.bounds.width, placement: keyboardPlacement, capabilities: adjustCapabilities)
  }

  /// 仅真实大屏手机本体才把左右外边距收紧到 3pt；iPad 浮动/窄屏键盘虽然沿用手机布局，仍保留 6pt 竖屏外边距。
  var phonePaddingLargeScreen: Bool {
    formFactor == .phone && traitCollection.userInterfaceIdiom == .phone && isLargeScreen
  }

  /// 按键行可用的宽度：键盘外框减去两侧内边距。单手模式的块宽、中间一排的缩进和 iPhone 横屏能不能分离都按它算，所以键盘调整收窄之后它们跟着整块键盘走，而不是按整个视图宽度。
  var keyRowWidth: CGFloat {
    let padding = currentKeyboardPadding
    return keyboardFrame.width - padding.leading - padding.trailing
  }

  /// 把键盘外框放到 `keyboardFrame` 的位置：左右离视图边各空出多少、底边抬高多少。值没变时不碰约束，所以在 `viewDidLayoutSubviews` 里每次调用也不会引起多余的布局。
  func applyKeyboardPlacement() {
    guard keyboardFrameConstraints.count == 4 else { return }
    let frame = keyboardFrame
    let trailing = -max(0, view.bounds.width - frame.leading - frame.width)
    if keyboardFrameConstraints[1].constant != frame.leading { keyboardFrameConstraints[1].constant = frame.leading }
    if keyboardFrameConstraints[2].constant != trailing { keyboardFrameConstraints[2].constant = trailing }
    if keyboardFrameConstraints[3].constant != -frame.bottomLift { keyboardFrameConstraints[3].constant = -frame.bottomLift }
  }

  /// 当前设备形态下键盘四周的内边距和顶栏下的间距（dc.html `kbPad`、`kbGap`；Lokey 样式下按 7 档表取 `6.5pt` 左右边距与 `4.5pt` 顶距）。
  func applyKeyboardMetrics() {
    guard let root = keyboardRoot, let topRow = compositionContainer, keyboardPaddingConstraints.count == 4 else { return }
    let padding = currentKeyboardPadding
    keyboardPaddingConstraints[0].constant = padding.top
    keyboardPaddingConstraints[1].constant = padding.leading
    keyboardPaddingConstraints[2].constant = -padding.trailing
    keyboardPaddingConstraints[3].constant = -padding.bottom
    keyboardBottomBoundConstraint?.constant = -padding.bottom
    let expectedRootHeight = expectedKeyboardRootHeight(for: preferredKeyboardHeight)
    if let maxRootHeight = keyboardRootMaxHeightConstraint, abs(maxRootHeight.constant - expectedRootHeight) > 0.01 {
      maxRootHeight.constant = expectedRootHeight
    }
    (root as? KeyAreaStackView)?.outerHitInsets = UIEdgeInsets(top: 0, left: padding.leading, bottom: padding.bottom, right: padding.trailing)
    // 原生九键顶栏左缘外边距透传给候选拼音条，让首项吸收屏幕边缘留白并消除左上角不可点死区。
    topRow.outerHitInsets = UIEdgeInsets(top: 0, left: padding.leading, bottom: 0, right: 0)
    nativeNineKeyTopSpellingBar.leadingEdgeHitExpansion = padding.leading + 2
    root.setCustomSpacing(currentTopRowGap, after: topRow)
  }

  /// 为 iOS 原生（Lokey 几何）对称底行生成像素级等宽约束（无地球键时 `123 + hGap + 中/英 == 换行`；有地球键时左三键均等 `keyW`），空格自然填充剩余宽度。
  func buildLokeyActionWidths(_ row: [TouchBottomRowLayout.Key]) -> [(slot: TouchBottomRowLayout.Slot, constraint: NSLayoutConstraint)] {
    let keysWidth = KeyboardOneHandLayout.keysWidth(
      available: effectiveKeyRowWidth, mode: appliedOneHanded ?? .off, formFactor: formFactor)
    let widths = LokeyLayoutMetrics.bottomRowWidths(
      keysWidth: keysWidth, keySpacing: effectiveKeySpacing,
      globe: row.contains { $0.slot == .globe }, profile: currentLokeyProfile)
    var built: [(slot: TouchBottomRowLayout.Slot, constraint: NSLayoutConstraint)] = []
    for key in row where key.slot != .space {
      guard let view = actionRowKey(key.slot) else { continue }
      let constant: CGFloat
      switch key.slot {
      case .layer: constant = widths.layerWidth
      case .globe: constant = widths.globeWidth
      case .emoji, .language: constant = widths.languageWidth
      case .returnKey: constant = widths.returnWidth
      default: continue
      }
      let constraint = view.widthAnchor.constraint(equalToConstant: constant)
      // 表里只有此刻可见的键（切层前已先停用旧约束），所有定宽约束必须保持 required（1000）：
      // 分离式键盘隐藏的 `splitSpace` 带有 `999` 优先级的 `splitSpace.width == space.width`，
      // 若把 `language`/`globe` 降为 999，会与 `space.width == 0 @ 999` 打平导致中/英键吃掉整行、空格被压扁。
      built.append((key.slot, constraint))
    }
    return built
  }

  /// 视图宽度或单手模式变化后同步刷新底行各键的像素宽度常量。
  func updateLokeyActionWidthConstants() {
    guard !lokeyActionWidthConstraints.isEmpty else { return }
    let keysWidth = KeyboardOneHandLayout.keysWidth(
      available: effectiveKeyRowWidth, mode: appliedOneHanded ?? .off, formFactor: formFactor)
    guard keysWidth > 0 else { return }
    let hasGlobe = lokeyActionWidthConstraints.contains { $0.slot == .globe }
    let widths = LokeyLayoutMetrics.bottomRowWidths(
      keysWidth: keysWidth, keySpacing: effectiveKeySpacing,
      globe: hasGlobe, profile: currentLokeyProfile)
    for (slot, constraint) in lokeyActionWidthConstraints {
      let target: CGFloat
      switch slot {
      case .layer: target = widths.layerWidth
      case .globe: target = widths.globeWidth
      case .emoji, .language: target = widths.languageWidth
      case .returnKey: target = widths.returnWidth
      default: continue
      }
      if abs(constraint.constant - target) > 0.01 { constraint.constant = target }
    }
  }

  /// 在 Lokey（7pt、无阴影纯白/透底）与其他样式（9pt）之间切换时同步刷新已建键帽圆角与视觉皮肤。
  func updateLokeyKeyCornerRadiusIfNeeded() {
    guard activeSkin.design == nil else {
      appliedKeyCornerRadius = nil
      return
    }
    if appliedLokeyKeycapStyle != nil && appliedLokeyKeycapStyle != usesLokeyKeycapStyle {
      appliedKeyCornerRadius = currentKeyCornerRadius
      applyKeyboardSkin(onlyIfChanged: false)
      return
    }
    let target = currentKeyCornerRadius
    guard appliedKeyCornerRadius != target else { return }
    appliedKeyCornerRadius = target
    func update(in root: UIView) {
      for subview in root.subviews {
        if let button = subview as? KeyboardKeyButton, var config = button.configuration, config.background.customView == nil {
          if config.cornerStyle != .fixed || abs(config.background.cornerRadius - target) > 0.01 {
            config.cornerStyle = .fixed
            config.background.cornerRadius = target
            button.configuration = config
          }
        } else {
          update(in: subview)
        }
      }
    }
    update(in: keyColumn)
  }

  /// 绑定 Lokey 触控热区路由器：在 Lokey 26 键字母页激活顶排防吞直通与组字态/空闲态边缘防误触重映射。
  func configureLokeyTouchRouter(on root: KeyAreaStackView, topBar: UIView) {
    let byLetter = Dictionary(uniqueKeysWithValues: letterButtons.map { ($0.lowercase, $0.button) })
    let topKeys = "qwertyuiop".compactMap { byLetter[String($0)] }
    let bottomKeys = "zxcvbnm".compactMap { byLetter[String($0)] }
    let keyA = byLetter["a"]
    let keyL = byLetter["l"]
    lokeyTouchRouter.topBarView = topBar
    lokeyTouchRouter.candidateScrollView = candidateScrollView
    lokeyTouchRouter.isActive = { [weak self] in
      guard let self else { return false }
      return self.lokeyStyleActive && self.showsPhoneLetterRows && !self.splitKeyboardShown
    }
    lokeyTouchRouter.isComposing = { [weak self] in self?.hasComposition ?? false }
    lokeyTouchRouter.topRowKeys = { topKeys }
    lokeyTouchRouter.edgeKeys = { [weak self] in
      (keyA: keyA, keyL: keyL, keyShift: self?.shiftButton, keyDelete: self?.letterDeleteKey, bottomLetters: bottomKeys)
    }
    lokeyTouchRouter.bottomRowSlot = { [weak self] control in
      guard let self else { return nil }
      if control === self.layoutToggleButton { return .layer }
      if control === self.actionGlobeButton { return .globe }
      if control === self.bottomLanguageButton { return .language }
      if control === self.layerEmojiButton { return .emoji }
      if control === self.spaceButton { return .space }
      if control === self.enterButton { return .returnKey }
      if control === self.quickPunctuationButton { return .comma }
      if control === self.periodKey { return .period }
      return nil
    }
    root.lokeyTouchRouter = lokeyTouchRouter
  }

  /// 假名面板的四排：按存储行距排列的手机竖屏按键区高度，所以竖屏时假名键盘与字母键盘一样高。面板自己决定按键尺寸，在所有设备形态上都保持这个高度。
  static var japaneseKeyBlockHeight: CGFloat {
    KeyboardHeightPercent.portraitKeyBlockHeight(
      tablet: false, numberRow: false, rowSpacing: CGFloat(KeyboardLayoutPreference.rowSpacing))
  }

  func showClipboardHistory() {
    closeKeyboardService()
    closeKeyboardPicker()
    let panel = KeyboardClipboardView(
      hasFullAccess: hasFullAccess, cloud: nil,
      capturesHistory: { [weak self] in self?.privacyGate.allows(.clipboardHistory) ?? false },
      showsHeader: false, onInsert: { [weak self] text in
      guard let self else { return }
      render(session.finishComposition())
      insertOwnText(text)
      closeKeyboardPicker()
    }, onClose: { [weak self] in self?.closeKeyboardPicker() })
    clipboardPanel = panel
    installPanel(panel)
  }

  private var canOfferReconversion: Bool {
    !hasComposition && !isInLocalMode && !isCredentialField && visibleEmailSuffixes.isEmpty
      && nineKeyQuickSymbols.isEmpty && activeGlideLivePreview == nil
  }

  private func clearReconversionCandidates() {
    guard reconversionTarget != nil else { return }
    reconversionTarget = nil
    updateCandidateStrip(preedit: "", candidates: [])
  }

  func reconversionSelectionIsCurrent(_ original: String, document: UUID) -> Bool {
    let proxy = textDocumentProxy
    guard !isCredentialField,
          KeyboardHostContext.documentIdentifier(for: proxy) == document,
          proxy.selectedText == original else { return false }
    // The proxy can change editors while UIKit is answering the selected-text read.
    return KeyboardHostContext.documentIdentifier(for: proxy) == document && !isCredentialField
  }

  func discardReconversionAfterEditorChange(document: UUID?) {
    guard let target = reconversionTarget,
          document != target.document || isCredentialField else { return }
    clearReconversionCandidates()
  }

  /// 空闲态回点重选：英文模式光标回到单词末尾时自动刷新纠错/补全；中文模式框选 1–4 字汉字时通过只读同音预览提供就地替换候选。
  func refreshReconversionCandidates(
    preview: (Data, Int, @escaping @MainActor (MetasequoiaGlidePreview?) -> Void) -> Void
  ) {
    // 选区撤销时第一份结果可能还没回来，不能等已有可见候选才让旧查询失效。
    reconversionGeneration &+= 1
    let generation = reconversionGeneration
    guard canOfferReconversion else {
      clearReconversionCandidates()
      return
    }
    if !isChineseMode {
      reconversionTarget = nil
      if englishCorrectionsEnabled {
        refreshEnglishSuggestions()
      }
      return
    }
    guard inputScheme == .quanpin || inputScheme == .nineKey else {
      reconversionTarget = nil
      return
    }
    guard let document = KeyboardHostContext.documentIdentifier(for: textDocumentProxy) else {
      clearReconversionCandidates()
      return
    }
    let selection = ReconversionPolicy.selectedHanziToReconvert(textDocumentProxy.selectedText)
    guard document == KeyboardHostContext.documentIdentifier(for: textDocumentProxy), !isCredentialField else {
      clearReconversionCandidates()
      return
    }
    if let target = reconversionTarget, target.original != selection || target.document != document {
      clearReconversionCandidates()
    }
    guard let selected = selection,
          let pinyin = ReconversionPolicy.mandarinPinyin(for: selected),
          let request = GlideTyping.request(
            frames: ReconversionPolicy.synthetic26Frames,
            samples: ReconversionPolicy.syntheticSamples,
            bilingual: false,
            readings: [pinyin],
            preview: true,
            landscape: isLandscape,
            posture: currentTouchPosture
          ) else {
      clearReconversionCandidates()
      return
    }
    let revision = candidateRevision
    let scheme = inputScheme
    preview(request, 9) { [weak self] preview in
      guard let self,
            generation == self.reconversionGeneration,
            revision == self.candidateRevision,
            self.isPresented, self.isChineseMode, self.inputScheme == scheme,
            self.canOfferReconversion,
            self.reconversionSelectionIsCurrent(selected, document: document) else { return }
      let alternatives = ReconversionPolicy.filterHomophones(
        candidates: preview?.candidates ?? [],
        original: selected
      )
      guard !alternatives.isEmpty else {
        self.clearReconversionCandidates()
        return
      }
      self.reconversionTarget = (original: selected, document: document)
      self.updateCandidateStrip(preedit: "", candidates: alternatives)
    }
  }

  /// 打开原生文本编辑面板（方向键、行首/行尾、粘贴、退格与撤销删除）。
  func showTextEditPanel(readPasteboardText: @escaping () -> String? = { UIPasteboard.general.string }) {
    closeKeyboardService()
    closeKeyboardPicker()
    let panel = KeyboardTextEditPanelView(
      skin: KeyboardTheme.current,
      canUndoDelete: undoDeleteRecord != nil,
      repeatDocumentIdentifier: { [weak self] in
        guard let self, !isCredentialField else { return nil }
        return KeyboardHostContext.documentIdentifier(for: textDocumentProxy)
      }
    ) { [weak self] action in
      self?.handleTextEditAction(action, readPasteboardText: readPasteboardText)
    }
    textEditPanel = panel
    installPanel(panel)
  }

  private func handleTextEditAction(_ action: KeyboardTextEditPanelView.Action, readPasteboardText: () -> String?) {
    playInputClick()
    switch action {
    case .moveLeft:
      moveCursor(by: -1)
    case .moveRight:
      moveCursor(by: 1)
    case .moveUp:
      moveCursorVertically(byLines: -1)
    case .moveDown:
      moveCursorVertically(byLines: 1)
    case .lineStart:
      moveCursorAlongLine(.start)
    case .lineEnd:
      moveCursorAlongLine(.end)
    case .backspace:
      handleBackspace()
      textEditPanel?.updateUndoAvailable(undoDeleteRecord != nil)
    case .paste:
      guard let document = KeyboardHostContext.documentIdentifier(for: textDocumentProxy) else { return }
      let credential = isCredentialField
      func editorIsCurrent() -> Bool {
        KeyboardHostContext.documentIdentifier(for: textDocumentProxy) == document && isCredentialField == credential
      }
      guard let text = readPasteboardText(), !text.isEmpty, editorIsCurrent() else { return }
      insertDirectText(text, whileEditorIsCurrent: editorIsCurrent)
    case .undoDelete:
      performUndoDelete()
      textEditPanel?.updateUndoAvailable(undoDeleteRecord != nil)
    case .close:
      closeKeyboardPicker()
    }
  }

  private func localPickerEditorGuard() -> (@MainActor @Sendable () -> Bool)? {
    let requiresDocument = inputScheme == .nineKey && isChineseMode && !isInLocalMode
    // The symbol layer hides letter rows without changing the underlying input mode.
    let bindsLetterEditor = formFactor == .phone && usesPhoneLetterBaseLayout
    guard requiresDocument || bindsLetterEditor else { return nil }
    let document = KeyboardHostContext.documentIdentifier(for: textDocumentProxy)
    let credential = isCredentialField
    return { [weak self] in
      guard let self, !requiresDocument || document != nil else { return false }
      return KeyboardHostContext.documentIdentifier(for: textDocumentProxy) == document && isCredentialField == credential
    }
  }

  /// 常用语：已存储的短语，每次打开面板时在主线程之外读取，再显示在键区。点一条会在已组的内容之后发出它；「添加常用语」打开 app 的常用语页面，因为键盘只列出已存储的内容。
  func showPhrasesPanel(readPhrases: @escaping @Sendable () throws -> [CommonPhrasesBridge.Phrase] = { try CommonPhrasesBridge.load() }) {
    closeKeyboardService()
    closeKeyboardPicker()
    let request = UUID()
    phrasesRequest = request
    let editorIsCurrent = localPickerEditorGuard()
    DispatchQueue.global(qos: .userInitiated).async { [weak self] in
      let loaded = Result { try readPhrases() }
      DispatchQueue.main.async { [weak self] in
        guard let self, phrasesRequest == request else { return }
        phrasesRequest = nil
        guard editorIsCurrent?() != false else { return }
        presentPhrases(loaded)
      }
    }
  }

  func presentPhrases(_ loaded: Result<[CommonPhrasesBridge.Phrase], Error>) {
    let phrases = (try? loaded.get()) ?? []
    var failed = false
    if case .failure(let error) = loaded {
      failed = true
      DiagnosticLog.shared.write("common_phrases_failed \(error)")
    }
    let editorIsCurrent = localPickerEditorGuard()
    weak var openedPanel: KeyboardPhrasesView?
    func panelIsCurrent(_ keyboard: KeyboardViewController) -> Bool {
      guard let openedPanel else { return false }
      return keyboard.phrasesPanel === openedPanel
    }
    func mayEdit(_ keyboard: KeyboardViewController) -> Bool {
      panelIsCurrent(keyboard) && editorIsCurrent?() != false
    }
    let panel = KeyboardPhrasesView(phrases: phrases, skin: KeyboardTheme.current, loadFailed: failed,
      onInsert: { [weak self] text in
        guard let self else { return }
        @MainActor func stopIfStale() -> Bool {
          guard !mayEdit(self) else { return false }
          if panelIsCurrent(self) {
            discardStaleNineKeyCompositionAtControlBoundary()
            closeKeyboardPicker()
          }
          return true
        }
        if stopIfStale() { return }
        discardStaleNineKeyCompositionAtControlBoundary()
        if stopIfStale() { return }
        render(session.finishComposition(), whileEditorIsCurrent: { mayEdit(self) })
        if stopIfStale() { return }
        insertOwnText(text, whileEditorIsCurrent: { mayEdit(self) })
        if panelIsCurrent(self) { closeKeyboardPicker() }
      },
      onAddPhrase: { [weak self] in self?.openApp(KeyboardAppLauncher.phrasesURL) })
    openedPanel = panel
    phrasesPanel = panel
    installPanel(panel)
  }

  /// 在键区显示 `panel`：位于顶栏之下、按键之上，面板打开期间按键隐藏，透明面板就不会透出它们。工具栏留在上方且可操作，因为关面板靠的就是它的按钮。
  /// `keepsKeyTouches` 为真时键区只是看不见，按着的手指（按住空格说话）照常收到松开和移动；新的触摸落在面板上。
  func installPanel(_ panel: UIView, keepsKeyTouches: Bool = false, animated: Bool = false) {
    candidatePanelTransitionController.cancelActiveClose()
    guard let root = keyboardRoot, let topRow = compositionContainer else { return }
    // 面板替换回复面板的方式与替换按键相同。
    if replyKeyboardShown { closeReplyKeyboard() }
    keyAreaPanel = panel
    // 面板展示期间放开最大高度上限以铺满宿主给定容器，避免把功能面板缩成小块。
    keyboardRootMaxHeightConstraint?.isActive = false
    panel.accessibilityViewIsModal = false
    panel.translatesAutoresizingMaskIntoConstraints = false
    keyboardLayoutSurface.addSubview(panel)
    NSLayoutConstraint.activate([
      panel.topAnchor.constraint(equalTo: topRow.bottomAnchor),
      panel.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -phoneLetterVerticalInset),
      panel.leadingAnchor.constraint(equalTo: root.leadingAnchor),
      panel.trailingAnchor.constraint(equalTo: root.trailingAnchor),
    ])
    setKeyRowsCovered(true, keepsTouches: keepsKeyTouches, hidesImmediately: !animated)
    updateToolbarActiveState()
    UIAccessibility.post(notification: .layoutChanged, argument: panel)
  }

  /// 26 键收紧键帽后键区上下的留白。键区面板也要停在实际按键的底边，不能盖住它。
  var phoneLetterVerticalInset: CGFloat {
    guard showsPhoneLetterRows && !isLandscape,
          !TouchKeyLayoutOffering.nineKeySchemes.contains(inputScheme) else { return 0 }
    return KeyboardFormFactor.phoneLetterVerticalPadding(
      rows: formFactor.keyRows(numberRow: false, phoneNumberRow: showsPhoneNumberRow))
  }

  func coveredKeyRowViews() -> [UIView] {
    keyColumn.arrangedSubviews + [oneHandGutter, oneHandSidePad] + [tallReturnKey].compactMap { $0 }
  }

  func setKeyRowsAlpha(_ alpha: CGFloat) {
    for row in coveredKeyRowViews() {
      row.alpha = alpha
    }
  }

  /// 打开或收起面板时，让键区各行带轻微下沉与缩放的退场/复位动画。
  func setKeyRowsExitState(hidden: Bool) {
    setKeyRowsInteractiveExpandProgress(hidden ? 1 : 0)
  }

  /// 按 `0...1` 交互下拉进度同步键区各行的透明度与原地缩放景深（对齐 Y 键盘 `0.97` 缩放）。
  func setKeyRowsInteractiveExpandProgress(_ progress: CGFloat) {
    let clamped = min(1, max(0, progress))
    let transform = KeyboardCandidatePanelView.coveredKeyRowsTransform(
      progress: clamped,
      reduceMotion: UIAccessibility.isReduceMotionEnabled
    )
    for row in coveredKeyRowViews() {
      row.alpha = 1 - clamped
      row.transform = transform
    }
  }

  /// 隐藏或恢复顶栏下面的所有行，以及它们旁边的单手模式侧栏和 iPad 单手的侧边数字键盘。这些行保留布局，键盘高度不变；它们只是不再绘制、不再接收触摸。
  func setKeyRowsCovered(_ covered: Bool, keepsTouches: Bool = false, hidesImmediately: Bool = true) {
    // 「右侧大回车」的回车和数字层右列的空格叠在按键列上、不在任何一行里，跟着这些行一起盖住；侧边数字键盘和侧栏一样在按键列旁边，也一起盖住。
    for row in coveredKeyRowViews() {
      if hidesImmediately {
        row.layer.removeAllAnimations()
        row.alpha = covered ? 0 : 1
        row.transform = .identity
      }
      row.isUserInteractionEnabled = !covered || keepsTouches
      row.accessibilityElementsHidden = covered
    }
  }

  // The drags report on every gesture frame; the shared document is written once the value has
  // settled, so a single adjustment does not take a file lock a hundred times.
  func commitTouchKeyboardGeometry() {
    let saved = session.persistTouchKeyboardGeometry(
      keySpacing: KeyboardLayoutPreference.keySpacing,
      rowSpacing: KeyboardLayoutPreference.rowSpacing,
      heightAdjustment: KeyboardLayoutPreference.heightAdjustment)
    guard !saved else { return }
    // 共享文档没写成（多半是和设置 App 同时写、比较交换输了）。原先不声不响：App Group 和这个键盘用着新值，文档里还是旧值，下次键盘出现时被文档盖回去，看起来就是「调的高度自己变回去了」。现在记一笔日志，并按文档把 App Group 和键盘对齐，用户当场看到的就是实际留下的值。
    DiagnosticLog.shared.write("touch_geometry_not_persisted")
    guard let document = MetasequoiaInputSessionBridge.loadSharedPreferences() else { return }
    KeyboardLayoutPreference.mirrorGeometry(document)
    sharedKeyboardHeightAdjustment = CGFloat(KeyboardLayoutPreference.heightAdjustment)
    applyLayoutPreferences()
    // 文档里的键距可能与键盘刚才用的不同。applyLayoutPreferences 只改各行的 spacing，九键「右侧大回车」中列的宽度约束在常数里扣的是建约束时的键距，要重排底行才会换成新键距的那一组；几何是 layoutInputs 的一部分，键距变了这里就会重排，没变什么也不做。
    updateKeyboardLayoutIfNeeded()
    updatePreferredKeyboardHeight()
  }

  /// 品牌键：关掉盖住按键的任何东西（面板、候选网格、回复面板或菜单本身），否则在第一页打开菜单。
  func toggleMorePicker() {
    if keyAreaPanel != nil || phrasesRequest != nil {
      closeKeyboardPicker()
      return
    }
    if replyKeyboardShown {
      closeReplyKeyboard()
      return
    }
    showMorePicker()
  }

  /// 收起键：面板、候选网格或回复面板盖住按键时先回到键盘，与 Android 一致；没有盖住时收起整个键盘。
  func dismissOrReturnToKeys() {
    if keyAreaPanel != nil || phrasesRequest != nil {
      closeKeyboardPicker()
      return
    }
    if replyKeyboardShown {
      closeReplyKeyboard()
      return
    }
    dismissKeyboard()
  }

  func showMorePicker() {
    closeKeyboardService()
    closeKeyboardPicker()
    moreToolsPage = .root
    let picker = KeyboardMorePickerView(tools: makeTools(), formFactor: formFactor, landscape: isLandscape)
    pickerLandscape = isLandscape
    morePicker = picker
    installPanel(picker)
    picker.resetToFirstPage()
  }

  /// 默认高度下按键区的高度：`rows` 排高为 `keyHeight` 的按键加上排间距。手机竖屏为 189pt。公式取自 `KeyboardHeightPercent`，app 的键盘页面也用它。
  static func keyBlockHeight(keyHeight: CGFloat, rows: Int, rowSpacing: CGFloat) -> CGFloat {
    KeyboardHeightPercent.keyBlockHeight(keyHeight: keyHeight, rows: rows, rowSpacing: rowSpacing)
  }

  /// 把存储的高度调整值（单位为点）换算成按键区百分比：键盘调整的上沿柄朗读它，App 的「键盘」页显示同一个数。
  static func heightPercent(adjustment: CGFloat, keyBlock: CGFloat) -> Int {
    KeyboardHeightPercent.percent(adjustment: adjustment, keyBlock: keyBlock)
  }

  /// 把按键区百分比换回以整点存储的调整值，限制在共用的 -12…48 范围内。
  static func heightAdjustment(percent: Int, keyBlock: CGFloat) -> CGFloat {
    KeyboardHeightPercent.adjustment(percent: percent, keyBlock: keyBlock)
  }

  var currentKeyBlockHeight: CGFloat {
    Self.keyBlockHeight(
      keyHeight: formFactor.keyHeight(landscape: isLandscape, handwriting: false, largeScreen: isLargeScreen),
      rows: formFactor.keyRows(numberRow: showsKeyboardNumberRow, phoneNumberRow: showsPhoneNumberRow),
      rowSpacing: CGFloat(KeyboardLayoutPreference.rowSpacing))
  }

  /// 键盘调整：整块键盘上盖一层遮罩（`KeyboardAdjustOverlay`），四个柄分别改高度、底部抬高和左右两边，「移动」整块平移和抬高。打开期间下面的键盘照常按预览画出来，但所有触摸都落在遮罩上。高度仍以点为单位存储，读屏按按键区高度的百分比报。
  func showKeyboardAdjust() {
    closeKeyboardService()
    closeKeyboardPicker()
    // 已经开着时保留它和正在预览的值，不再叠一层。
    guard adjustOverlay == nil else { return }
    let overlay = KeyboardAdjustOverlay()
    overlay.translatesAutoresizingMaskIntoConstraints = false
    keyboardLayoutSurface.addSubview(overlay)
    NSLayoutConstraint.activate([
      overlay.leadingAnchor.constraint(equalTo: keyboardLayoutSurface.leadingAnchor),
      overlay.trailingAnchor.constraint(equalTo: keyboardLayoutSurface.trailingAnchor),
      overlay.topAnchor.constraint(equalTo: keyboardLayoutSurface.topAnchor),
      overlay.bottomAnchor.constraint(equalTo: keyboardLayoutSurface.bottomAnchor),
    ])
    overlay.onDrag = { [weak self] part, phase, dx, rise in self?.dragKeyboardAdjust(part, phase: phase, dx: dx, rise: rise) }
    overlay.onStep = { [weak self] part, increment in self?.changeKeyboardAdjust { $0.step(part, increment: increment) } }
    overlay.onStepPosition = { [weak self] right in self?.changeKeyboardAdjust { $0.stepPosition(right: right) } }
    overlay.onReset = { [weak self] in self?.changeKeyboardAdjust { $0.reset() } }
    overlay.onConfirm = { [weak self] in self?.closeKeyboardAdjust() }
    adjustOverlay = overlay
    adjustDocument = KeyboardHostContext.documentIdentifier(for: textDocumentProxy)
    adjustSession = KeyboardAdjustSession(
      state: KeyboardAdjustState(heightAdjustment: Int(sharedKeyboardHeightAdjustment.rounded()), placement: keyboardPlacement),
      capabilities: adjustCapabilities, containerWidth: view.bounds.width, keyBlock: currentKeyBlockHeight)
    updateKeyboardAdjustOverlay()
    UIAccessibility.post(notification: .screenChanged, argument: overlay)
  }

  func dragKeyboardAdjust(_ part: KeyboardAdjustSession.Part, phase: UIGestureRecognizer.State, dx: CGFloat, rise: CGFloat) {
    switch phase {
    case .began: adjustSession?.beginDrag()
    case .changed: changeKeyboardAdjust { $0.drag(part, dx: dx, rise: rise) }
    case .ended: changeKeyboardAdjust { $0.drag(part, dx: dx, rise: rise); $0.endDrag() }
    default: adjustSession?.endDrag()
    }
  }

  /// 改预览并当场画出来：高度和摆放交给键盘，外框和高度约束跟着变。只预览，不保存。
  func changeKeyboardAdjust(_ change: (inout KeyboardAdjustSession) -> Void) {
    guard var session = adjustSession else { return }
    change(&session)
    adjustSession = session
    sharedKeyboardHeightAdjustment = CGFloat(session.state.heightAdjustment)
    keyboardPlacement = session.state.placement
    applyKeyboardPlacement()
    updatePreferredKeyboardHeight()
    updateKeyboardAdjustOverlay()
  }

  /// 把遮罩对齐此刻的外框、能力和读屏数值。转屏、浮动与停靠切换之后会话里的视图宽度、按键区高度和能力也在这里跟上，不生效的柄随之藏起或回来。
  func updateKeyboardAdjustOverlay() {
    guard let overlay = adjustOverlay, var session = adjustSession else { return }
    session.capabilities = adjustCapabilities
    session.containerWidth = view.bounds.width
    session.keyBlock = currentKeyBlockHeight
    adjustSession = session
    overlay.capabilities = session.capabilities
    overlay.keyboardFrame = keyboardFrameGuide.layoutFrame
    overlay.topGripStrip = toolbarIconInset
    let state = session.state
    let lift = "抬高 \(state.placement.bottomLift) 点"
    overlay.setAccessibilityValues(
      height: "\(Self.heightPercent(adjustment: CGFloat(state.heightAdjustment), keyBlock: session.keyBlock))%",
      bottom: lift,
      width: "\(state.placement.widthPercent)%",
      move: session.capabilities.width ? "\(lift)，水平位置 \(state.placement.positionX / 10)%" : lift)
  }

  /// 键盘外框上沿到工具栏图标上沿的距离：图标在顶栏里上下居中，跟着顶栏行高等比缩小（`KeyboardToolbarButton.contentScale`）。键盘调整的上沿把手画在这一条里，与 Android 一样在图标之上，收窄时也不压住图标。
  var toolbarIconInset: CGFloat {
    guard let topRow = compositionContainer else { return 0 }
    let row = topRow.convert(topRow.bounds, to: view)
    let icon = KeyboardToolbarButton.iconSide * KeyboardToolbarButton.contentScale(rowHeight: row.height)
    return max(0, row.minY - keyboardFrameGuide.layoutFrame.minY + (row.height - icon) / 2)
  }

  /// 离开键盘调整：「确认」、收起键盘、换输入框和切到别的应用都走这里，一律把预览的四项存下，没有取消。高度写 App Group 和共享文档（与设置 App 的「键盘高度」同一份），抬高、宽度和水平位置只写本机 App Group。
  func closeKeyboardAdjust() {
    guard let overlay = adjustOverlay else { return }
    overlay.removeFromSuperview()
    adjustOverlay = nil
    adjustSession = nil
    adjustDocument = nil
    KeyboardLayoutPreference.placement = keyboardPlacement
    KeyboardLayoutPreference.heightAdjustment = Double(sharedKeyboardHeightAdjustment)
    commitTouchKeyboardGeometry()
    UIAccessibility.post(notification: .screenChanged, argument: moreShortcut)
  }

  @objc func saveKeyboardAdjustOnResign() {
    topBandCoordinator?.handleHostWillResignActive()
    closeKeyboardAdjust()
  }

  @objc func handleHostDidBecomeActiveNotification() {
    topBandCoordinator?.handleHostDidBecomeActive()
  }

  /// 粤拼和粤语双拼的词库是繁体：在这两个方案下，简繁按钮切换的是粤拼自己的输出字形（`cantonese_simplified_output`，繁转简在 Engine 里做），全局简繁开关不动，切回普通话方案时仍是原来的字形。
  var characterSetFollowsCantonese: Bool { isChineseMode && inputScheme.isCantonese }

  /// 简繁按钮和功能菜单「繁体」显示的字形：粤拼下看粤拼自己的选择，其他方案看全局开关。
  var showsTraditionalCharacterSet: Bool {
    characterSetFollowsCantonese ? !session.cantoneseSimplifiedOutput : usesTraditionalOutput
  }

  /// 不写汉字或自带字形的方案（日文、韩文、注音、笔画等）下简繁按钮不可用；粤拼例外。
  var characterSetSwitchApplies: Bool {
    characterSetFollowsCantonese || !(isChineseMode && !inputScheme.writesChinese)
  }

  func toggleCharacterSet() {
    guard characterSetFollowsCantonese else {
      selectTraditionalOutput(!usesTraditionalOutput)
      return
    }
    _ = session.setCantoneseSimplifiedOutput(!session.cantoneseSimplifiedOutput)
    closeCandidatePanel()
    render(session.currentSnapshot())
    updateShortcutButtons()
  }

  @objc func noteSessionInBackground() {
    DiagnosticLog.shared.write("host_background session_held=\(session.holdsSession ? 1 : 0) presented=\(isPresented ? 1 : 0)")
    topBandCoordinator?.handleHostDidEnterBackground()
  }

  func selectTraditionalOutput(_ traditional: Bool) {
    usesTraditionalOutput = traditional
    ChineseOutputPreference.usesTraditional = traditional
    _ = session.setTraditionalChineseOutput(traditional)
    closeCandidatePanel()
    render(session.currentSnapshot())
    updateShortcutButtons()
  }

  func showEmojiPicker() {
    discardStaleNineKeyCompositionAtControlBoundary()
    let editorIsCurrent = hasComposition ? nineKeyCandidateEditorGuard() : nil
    func discardIfEditorChanged() -> Bool {
      guard editorIsCurrent?() == false else { return false }
      discardNineKeyCompositionFromAnotherEditor(document: KeyboardHostContext.documentIdentifier(for: textDocumentProxy))
      return true
    }
    closeKeyboardService()
    closeKeyboardPicker()
    guard let resources = session.candidateGlossResources(), !resources.isEmpty else {
      showDiagnostic("表情目录尚未就绪")
      return
    }
    // Keep pending pinyin ahead of Emoji only while it still belongs to this editor.
    if discardIfEditorChanged() { return }
    render(session.finishComposition(), whileEditorIsCurrent: editorIsCurrent)
    if discardIfEditorChanged() { return }
    let protectsPanelEditor = inputScheme == .nineKey && isChineseMode && !isInLocalMode
    let pickerEditorIsCurrent = localPickerEditorGuard()
    weak var openedPicker: KeyboardEmojiPickerView?
    func isCurrent(_ keyboard: KeyboardViewController) -> Bool {
      guard let openedPicker else { return false }
      return keyboard.emojiPicker === openedPicker
    }
    func mayEdit(_ keyboard: KeyboardViewController) -> Bool {
      isCurrent(keyboard) && pickerEditorIsCurrent?() != false
    }
    func closeIfCurrent(_ keyboard: KeyboardViewController) {
      if isCurrent(keyboard) { keyboard.closeKeyboardPicker() }
    }
    let picker = KeyboardEmojiPickerView(
      resources: resources,
      showsHeader: false,
      onInsert: { [weak self] emoji in
        guard let self else { return }
        guard mayEdit(self) else { closeIfCurrent(self); return }
        insertOwnText(emoji, source: .local, whileEditorIsCurrent: { mayEdit(self) })
        if !mayEdit(self) { closeIfCurrent(self) }
      },
      onDelete: { [weak self] in
        guard let self else { return }
        guard mayEdit(self) else { closeIfCurrent(self); return }
        countKeyPress(TypingKeyID.backspace)
        deleteOwnBackward()
      },
      onClose: { [weak self] in if let self { closeIfCurrent(self) } },
      mayRecordRecent: { [weak self] in
        guard let self, mayEdit(self) else { return false }
        return !protectsPanelEditor || !isCredentialField
      },
      // iBoard 不挂载水杉娘贴纸包，打开表情面板直接展示原生 Emoji 与颜文字分类。
      onSticker: nil,
      pluginKaomoji: [])
    openedPicker = picker
    applyEmojiPickerAppearance(picker)
    emojiPicker = picker
    installPanel(picker)
  }

  /// 插件目录：会话的状态目录（App Group 里与设置 App 共用的那一个）下的 `plugins`，符号集插件从这里读。会话没准备好时为 nil。
  var pluginsDirectory: String? {
    session.stateDirectory.map { ($0 as NSString).appendingPathComponent("plugins") }
  }

  /// 键盘扩展没有把图片插进输入框的接口，表情包转成 PNG 放进系统剪贴板，由用户长按输入框粘贴。没有完全访问时写剪贴板会被系统静默丢弃，所以先提示去打开。
  func copySticker(_ sticker: KeyboardStickerCatalog.Sticker) {
    playInputClick()
    guard hasFullAccess else {
      showDiagnostic(KeyboardStickerCatalog.needsFullAccessMessage)
      renderCandidateStrip()
      return
    }
    DispatchQueue.global(qos: .userInitiated).async {
      let png = KeyboardStickerCatalog.pngData(sticker)
      DispatchQueue.main.async { [weak self] in
        guard let self else { return }
        if let png {
          UIPasteboard.general.setData(png, forPasteboardType: KeyboardStickerCatalog.pasteboardType)
          showDiagnostic(KeyboardStickerCatalog.copiedMessage(sticker))
        } else {
          showDiagnostic(KeyboardStickerCatalog.copyFailedMessage)
        }
        renderCandidateStrip()
      }
    }
  }

  /// 按键区里的表情面板与键盘明暗一致时透出键盘背景；表情面板单独设成另一种明暗时铺上自己的皮肤底色，否则按键和颜文字会按面板的明暗着色、却画在键盘明暗的背景上。
  func applyEmojiPickerAppearance(_ picker: KeyboardEmojiPickerView) {
    let style = KeyboardAppearancePreference.style(KeyboardAppearancePreference.emojiKey, in: session.sharedPreferences)
    picker.overrideUserInterfaceStyle = style
    let showsKeyboard = Self.emojiPanelShowsKeyboardBackground(panel: style, keyboard: view.traitCollection.userInterfaceStyle)
    picker.backgroundColor = showsKeyboard ? .clear : KeyboardTheme.current.background
  }

  /// 表情面板是否透出键盘背景：面板跟随键盘（`.unspecified`）或与键盘明暗相同时透出，否则铺自己的底色。不是 private：测试会固定它。
  static func emojiPanelShowsKeyboardBackground(panel: UIUserInterfaceStyle, keyboard: UIUserInterfaceStyle) -> Bool {
    panel == .unspecified || panel == keyboard
  }

  /// 长按字母层的 123（见 `makeActionRow`）：直接打开符号面板。
  @objc func handleLayoutToggleHold(_ gesture: UILongPressGestureRecognizer) {
    guard gesture.state == .began else { return }
    if numberPadShown && (inputContext.keyboardType == .decimalPad || inputContext.keyboardType == .phonePad) {
      countKeyPress(TypingKeyID.layer)
      toggleLayout()
      return
    }
    guard !showsSymbols else { return }
    openSymbolPanelFromLayoutToggle()
  }

  /// 从 123 打开符号面板，记一次「符」键，与点 #+= 层的「符」相同。
  func openSymbolPanelFromLayoutToggle() {
    countKeyPress(TypingKeyID.symbol)
    showSymbolPanel()
  }

  /// Replace the keyboard with the categorized symbol surface, finishing any active composition
  /// before direct local insertion can occur.
  func showSymbolPanel() {
    discardStaleNineKeyCompositionAtControlBoundary()
    let panelEditorIsCurrent = localPickerEditorGuard()
    let editorIsCurrent = hasComposition ? nineKeyCandidateEditorGuard() : nil
    func discardIfEditorChanged() -> Bool {
      guard editorIsCurrent?() == false else { return false }
      discardNineKeyCompositionFromAnotherEditor(document: KeyboardHostContext.documentIdentifier(for: textDocumentProxy))
      return true
    }
    closeKeyboardService()
    closeKeyboardPicker()
    playInputClick()
    if discardIfEditorChanged() { return }
    render(session.finishComposition(), whileEditorIsCurrent: editorIsCurrent)
    if discardIfEditorChanged() { return }
    // Without staged resources the phone categories still work; only the Engine catalog's categories are missing.
    let plugins = pluginsDirectory
    let catalog = session.candidateGlossResources().flatMap {
      $0.isEmpty ? nil : KeyboardSymbolPanelView.Catalog.engine(resources: $0, plugins: plugins)
    }
    weak var openedPanel: KeyboardSymbolPanelView?
    func panelIsCurrent(_ keyboard: KeyboardViewController) -> Bool {
      guard let openedPanel else { return false }
      return keyboard.symbolPanel === openedPanel
    }
    func mayEdit(_ keyboard: KeyboardViewController) -> Bool {
      panelIsCurrent(keyboard) && panelEditorIsCurrent?() != false
    }
    func closeIfCurrent(_ keyboard: KeyboardViewController) {
      if panelIsCurrent(keyboard) { keyboard.closeKeyboardPicker() }
    }
    let panel = KeyboardSymbolPanelView(catalog: catalog, recents: KeyboardSymbolRecents.stored, onInsert: { [weak self] symbol in
      guard let self else { return }
      guard mayEdit(self) else { closeIfCurrent(self); return }
      countKeyPress(TypingKeyID.character(symbol))
      playInputClick()
      insertOwnText(symbol, source: .local, whileEditorIsCurrent: { mayEdit(self) })
      guard mayEdit(self) else { closeIfCurrent(self); return }
      if !isCredentialField { KeyboardSymbolRecents.record(symbol) }
    }, onDelete: { [weak self] in
      guard let self else { return }
      guard mayEdit(self) else { closeIfCurrent(self); return }
      countKeyPress(TypingKeyID.backspace)
      deleteOwnBackward()
    }, onClose: { [weak self] in
      if let self { closeIfCurrent(self) }
    })
    openedPanel = panel
    panel.accessibilityViewIsModal = true
    panel.translatesAutoresizingMaskIntoConstraints = false
    keyboardLayoutSurface.addSubview(panel)
    NSLayoutConstraint.activate([
      panel.leadingAnchor.constraint(equalTo: keyboardFrameGuide.leadingAnchor),
      panel.trailingAnchor.constraint(equalTo: keyboardFrameGuide.trailingAnchor),
      panel.topAnchor.constraint(equalTo: keyboardFrameGuide.topAnchor),
      panel.bottomAnchor.constraint(equalTo: keyboardFrameGuide.bottomAnchor),
    ])
    // 把背景交给系统底板的皮肤（原生皮肤、经典兜底）面板是透明的，与主键盘透出同一块系统底板（iOS 26 起是 Liquid Glass），而不是铺一块量出来的不透明色；面板整块盖住键盘，所以下面的工具栏和按键先藏起来，关面板时再放出来。
    if KeyboardTheme.current.drawsNativeBackground { keyboardRoot?.alpha = 0 }
    symbolPanel = panel
    UIAccessibility.post(notification: .screenChanged, argument: panel)
  }

  func showSchemePicker() {
    closeKeyboardService()
    closeKeyboardPicker()
    pickerLandscape = isLandscape
    let picker = KeyboardSchemePickerView(
      selected: inputScheme, isChineseMode: isChineseMode, showsHeader: false, formFactor: formFactor, landscape: isLandscape,
      shuangpinProfile: session.sharedPreferences?["shuangpin_profile"] as? String,
      onSelect: { [weak self] scheme in
        guard let self else { return }
        closeKeyboardPicker()
        if !isChineseMode { toggleInputMode() }
        selectInputScheme(scheme)
      }, onSelectEnglish: { [weak self] in
        guard let self else { return }
        closeKeyboardPicker()
        if isChineseMode { toggleInputMode() }
      }, onSettings: { [weak self] in
        self?.showMorePicker()
      }, onAddLanguage: nil, onClose: { [weak self] in self?.closeKeyboardPicker() })
    schemePicker = picker
    installPanel(picker)
  }

  func showSkinPicker() {
    guard skinPicker == nil else { return }
    closeKeyboardService()
    closeKeyboardPicker()
    let picker = KeyboardSkinPickerView(
      selected: KeyboardTheme.current.id, document: session.sharedPreferences, dark: drawsDark, showsHeader: false,
      formFactor: formFactor,
      onSelect: { [weak self] id in
        self?.selectTheme(GlobalThemePreference.selecting(id), statisticsID: id)
      }, onSelectDesign: { [weak self] design in
        guard let mapping = GlobalThemePreference.applyingDesign(design) else { return }
        // 与 Android 的皮肤面板一样，任何设计都算作 `custom`。
        self?.selectTheme(mapping, statisticsID: GlobalThemeCatalog.customId)
      }, onClose: { [weak self] in self?.closeKeyboardPicker() })
    skinPicker = picker
    installPanel(picker)
  }

  /// 把在键盘里选的主题写进共享文档，再画出来。App Group 里的副本跟着文档走，与 App 写入选择时一样。文档接受的选择以 `statisticsID` 计入「换装达人」，隐私模式和凭据输入框里除外（`KeyboardPrivacyGate` 的 `typing`），与 Android 的 `recordSkinStatistics` 一致；没有完全访问权限时键盘访问不到统计存储。
  func selectTheme(_ mapping: @escaping (inout [String: Any]) -> Void, statisticsID: String) {
    if session.updateTheme(mapping) {
      if let document = session.sharedPreferences { GlobalThemePreference.mirror(document) }
    }
    KeyboardTheme.reload(session.sharedPreferences, dark: drawsDark)
    closeKeyboardPicker()
    applyKeyboardAppearance()
    applyKeyboardSkin()
    playInputClick()
  }

  func closeKeyboardPicker(animateCandidatePanel: Bool = true) {
    closeGlossCard()
    dismissNineKeyHoldOptions()
    phrasesRequest = nil
    if let panel = phrasesPanel {
      panel.removeFromSuperview()
      phrasesPanel = nil
      UIAccessibility.post(notification: .layoutChanged, argument: phrasesShortcut)
    }
    closeCandidatePanel(animated: animateCandidatePanel)
    // 键区面板不是模态的，所以焦点只回到打开它们的工具栏按钮上。
    if let picker = morePicker {
      picker.removeFromSuperview()
      morePicker = nil
      moreToolsPage = .root
      UIAccessibility.post(notification: .layoutChanged, argument: moreShortcut)
    }
    if let picker = schemePicker {
      picker.removeFromSuperview()
      schemePicker = nil
      UIAccessibility.post(notification: .layoutChanged, argument: schemeButton)
    }
    if let panel = clipboardPanel {
      panel.removeFromSuperview()
      clipboardPanel = nil
      UIAccessibility.post(notification: .layoutChanged, argument: clipboardShortcut.isHidden ? moreShortcut : clipboardShortcut)
    }
    if let panel = textEditPanel {
      panel.removeFromSuperview()
      textEditPanel = nil
      UIAccessibility.post(notification: .layoutChanged, argument: moreShortcut)
    }
    if let picker = emojiPicker {
      picker.removeFromSuperview()
      emojiPicker = nil
      UIAccessibility.post(notification: .layoutChanged, argument: emojiShortcut.isHidden ? moreShortcut : emojiShortcut)
    }
    if let panel = symbolPanel {
      panel.removeFromSuperview()
      symbolPanel = nil
      keyboardRoot?.alpha = 1
      UIAccessibility.post(notification: .screenChanged, argument: nineKeySymbolsButton)
    }
    if let picker = skinPicker {
      picker.removeFromSuperview()
      skinPicker = nil
      UIAccessibility.post(notification: .layoutChanged, argument: skinShortcut.isHidden ? moreShortcut : skinShortcut)
    }
    if let panel = voicePanel {
      panel.removeFromSuperview()
      voicePanel = nil
      UIAccessibility.post(notification: .layoutChanged, argument: spaceButton)
    }
    // 听写还没结束时面板被关掉（点面板、上滑取消、键盘收起、换出别的面板）就取消它。
    if let dictation = voiceDictation {
      voiceDictation = nil
      voiceDictationContext = nil
      voiceHoldOriginY = nil
      dictation.cancel()
    }
    if keyAreaPanel != nil {
      keyAreaPanel = nil
      keyboardRootMaxHeightConstraint?.isActive = true
      let fadeKeysIn = animateCandidatePanel && candidatePanelTransitionController.isClosingPanel
      setKeyRowsCovered(false, hidesImmediately: !fadeKeysIn)
    }
    updateToolbarActiveState()
  }

  /// The top row's fill for what it shows now. With nothing to show it is the toolbar, part of the keyboard, so it takes the keyboard's own fill: the candidate palette's surface there put keyboard-coloured icons on, say, a white skin card over a dark keyboard, where they all but vanished. While a canvas panel is still decoding or failed to, the same holds.
  func currentStripBackground(_ skin: KeyboardTheme) -> UIColor {
    guard stripShowsCandidates else { return Self.stripBackground(skin, palette: nil) }
    return candidateCanvasSkin?.panelLoaded == true ? .clear : Self.stripBackground(skin, palette: candidatePalette)
  }

  /// 将皮肤自带的候选栏样式覆盖合并到全局候选标识配置上。
  func resolvedCandidateSelectionConfig(for skin: KeyboardTheme) -> CandidateSelectionConfiguration {
    let base = CandidateSelectionPreference.current
    guard let design = skin.design else { return base }
    return design.applyingCandidateOverrides(to: base)
  }

  /// The top row sits straight on the keyboard in the design (dc.html `mobCands`, the 48px row); the desktop palette brings its own surface, and a keyboard design keeps a veil of its key fill so the candidates stay legible over a photo or pattern.
  static func stripBackground(_ skin: KeyboardTheme, palette: CandidatePalette?) -> UIColor {
    if let palette { return palette.surface }
    if let opacity = skin.design?.candidateBarOpacity {
      if opacity > 0.01 {
        return skin.opaqueKeyBackground.withAlphaComponent(CGFloat(opacity))
      }
      return skin.drawsNativeBackground ? skin.nativeBackgroundFill : .clear
    }
    // 把背景交给系统底板的皮肤（「原生」、「跟随系统」及启用系统透底的自定义模板）始终优先返回几乎透明的
    // `nativeBackgroundFill`，避免被自定义设计分支盖上一层 0.6 透明度的色条；同时留 1% 填充维持触摸命中（#10173）。
    if skin.drawsNativeBackground { return skin.nativeBackgroundFill }
    if skin.design != nil { return skin.keyBackground.withAlphaComponent(0.6) }
    return .clear
  }

  /// 给键盘换上 `KeyboardTheme.current`。`onlyIfChanged` 时（每次出现由 `viewWillAppear` 调用），皮肤和 trait 都与上一次换装相同、也没有按键在窗口外建过，就跳过重画背景、重走整棵按键树重设每个按键的配置这些重活；按键状态相关的更新（回车、方案键、工具栏、候选条）照常做。视图不在窗口里时只看皮肤：trait 还没定，在窗口外走的一遍也只会留下标记让 `viewIsAppearing` 再走一遍，这两项交给它判断。`recolorBuiltKeys` 为 false 时（仅 `viewDidLoad` 刚建完按键调用）跳过对刚建按键的重复重涂，避免冷启动首帧前整棵树走两遍。
  func applyKeyboardSkin(onlyIfChanged: Bool = false, recolorBuiltKeys: Bool = true) {
    isApplyingKeyboardSkin = true
    defer { isApplyingKeyboardSkin = false }
    let skin = activeSkin
    let lokeyVisual = usesLokeyKeycapStyle
    let reskinsKeys = !onlyIfChanged || appliedKeySkin != skin || appliedLokeyKeycapStyle != lokeyVisual
      || (view.window != nil && (keySkinNeedsWindowPass || appliedKeySkinTraits != traitCollection))
    let latestSelectionConfig = resolvedCandidateSelectionConfig(for: skin)
    if latestSelectionConfig != candidateSelectionConfig {
      candidateSelectionConfig = latestSelectionConfig
    }
    if reskinsKeys {
      handwritingView?.canvas.setNeedsDisplay()
      replyModel.objectWillChange.send()
    }
    candidatePalette = currentCandidatePalette()
    refreshCandidatePalette()
    candidateButtonStyleRevision &+= 1
    if reskinsKeys {
      recolorKeys(skin, recolorTree: recolorBuiltKeys)
      applyLayoutPreferences()
      applyCandidateGlossLayout()
      updatePreferredKeyboardHeight()
    }
    styleReturnKey()
    styleShiftKeys()
    updateLanguageModeButton()
    updateSchemeButton()
    updateShortcutButtons()
    renderCandidateStrip()
    updateSpellingStrip()
    updateSpaceKeyTitle()
    exitLocalModeButton.configuration?.baseForegroundColor = candidatePalette?.accent ?? skin.accent
    preeditButton.configuration?.baseForegroundColor = candidatePalette?.preeditText ?? candidatePalette?.secondary ?? skin.secondary
    expandCandidatesButton.configuration?.baseForegroundColor = candidatePalette?.secondary ?? skin.secondary
    closePredictionButton.configuration?.baseForegroundColor = candidatePalette?.secondary ?? skin.secondary
    expandDivider.backgroundColor = skin.hairline
    adjustOverlay?.apply(skin: skin)
    oneHandGutter.apply(skin: skin)
    voicePanel?.apply(skin: skin)
    for (_, _, hint, corner) in letterButtons {
      hint.textColor = skin.accent
      corner.textColor = skin.secondary
    }
    keyboardLayoutSurface.tintColor = skin.accent
    applyCandidateAppearance()
  }

  /// 换装里的重活：键盘背景、整棵按键树和回车键的配置。每个按键重设一遍配置，设计皮肤还要重画每个按键表面，键盘图片或花纹的背景整块重画。
  func recolorKeys(_ skin: KeyboardTheme, recolorTree: Bool = true) {
    let lokeyVisual = usesLokeyKeycapStyle
    // 把背景交给系统底板时不是完全透明，而是铺一层几乎看不出的 `nativeBackgroundFill`，按键之间的空白也带内容（#10173）。只铺这一层不够：#7682 里背后不透明的根视图没让透明按钮收到触摸，所以面板、网格、格子和候选栏各自也铺一层，见 `nativeBackgroundFill`。
    keyboardLayoutSurface.backgroundColor = skin.drawsNativeBackground ? .clear : skin.background
    skinBackdrop.skin = skin
    // 只在这里改，不改 KeyboardSkinBackgroundView：App 里的皮肤预览背后没有系统底板。底板关了交互，它这一层对系统命中是否有用不确定，铺上只是多一层保险，也是键盘自己的底色。
    if skin.drawsNativeBackground { skinBackdrop.backgroundColor = skin.nativeBackgroundFill }
    // 候选在这个滚动视图里左右滑；原生皮肤下它自己也带一层内容，从候选之间的空白起手的滑动才有收触摸的视图。
    candidateScrollView.backgroundColor = .clear
    if recolorTree {
      let lokeyFill = lokeyVisual ? LokeyVisualStyle.keyFill.resolvedColor(with: traitCollection) : nil
      func recolor(_ node: UIView) {
        // 原生九键按钮由下方 `iosNativeNineKeyView?.applyTheme(skin)` 统一单层绘制，跳过此处避免叠加 `SkinKeySurfaceView` 产生双层边缘重影。
        if let nativeNineKey = iosNativeNineKeyView, node === nativeNineKey { return }
        if let button = node as? UIButton, var configuration = button.configuration {
          if configuration.background.customView is SkinKeySurfaceView || (configuration.background.backgroundColor?.cgColor.alpha ?? 0) > 0 {
            if let lokeyFill {
              configuration.background.backgroundColor = lokeyFill
              configuration.baseForegroundColor = LokeyVisualStyle.foreground
            } else {
              configuration.background.backgroundColor = (button as? KeyboardKeyButton)?.isFunctionKey == true
                ? skin.functionKeyBackground.resolvedColor(with: traitCollection) : skin.keyBackground.resolvedColor(with: traitCollection)
              configuration.baseForegroundColor = skin.keyForeground
            }
          }
          // 只有真正画出来的描边才换成强调色。iOS 27 起每个按钮配置默认带一条透明的 1pt 描边，只看宽度会给拼写和展开箭头加上描边；`iBoard` 走自己的光学细边，跳过这里的通用强调描边覆写。
          if !lokeyVisual, !skin.isIBoard, configuration.background.strokeWidth > 0, (configuration.background.strokeColor?.cgColor.alpha ?? 0) > 0 {
            configuration.background.strokeColor = skin.accent.withAlphaComponent(0.3)
          }
          button.configuration = configuration
          if let color = configuration.background.backgroundColor, color.cgColor.alpha > 0 { decorateKey(button) }
        }
        if node.accessibilityIdentifier == "nineKeySidebar" || node.accessibilityIdentifier == "candidateStrip" {
          node.backgroundColor = node.accessibilityIdentifier == "candidateStrip"
            ? currentStripBackground(skin)
            : skin.opaqueKeyBackground.withAlphaComponent(0.6)
        }
        if let label = node as? UILabel, label.accessibilityIdentifier == "keyNumberHint" { label.textColor = skin.secondary }
        node.subviews.forEach { recolor($0) }
      }
      recolor(keyboardLayoutSurface)
    } else {
      compositionContainer?.backgroundColor = currentStripBackground(skin)
      nineKeySidebarView?.backgroundColor = skin.opaqueKeyBackground.withAlphaComponent(0.6)
    }
    iosNativeNineKeyView?.applyTheme(skin)
    if skin.design != nil {
      for enter in returnKeys {
        // 原生九键回车已由上方 `iosNativeNineKeyView?.applyTheme(skin)` 统一单层渲染，避免叠加 `SkinKeySurfaceView`。
        if enter === iosNativeNineKeyView?.returnButton { continue }
        guard var configuration = enter.configuration else { continue }
        configuration.background.backgroundColor = skin.actionBackground
        configuration.baseForegroundColor = skin.actionForeground
        enter.configuration = configuration
        decorateKey(enter)
      }
    } else {
      styleReturnKey()
      for enter in returnKeys {
        if enter === iosNativeNineKeyView?.returnButton { continue }
        decorateKey(enter)
      }
    }
    appliedKeySkin = skin
    appliedKeySkinTraits = traitCollection
    appliedLokeyKeycapStyle = lokeyVisual
    // 在窗口外走完的这一遍，阴影色仍按默认外观解析，下一次出现还要再走。
    keySkinNeedsWindowPass = view.window == nil
    // 在设备上确认出现时重走按键树的次数：皮肤没变时再出现应当一行都没有。
    DiagnosticLog.shared.write("keys_reskinned in_window=\(keySkinNeedsWindowPass ? 0 : 1)")
  }

  /// 键盘画在深色下：「键盘明暗」设成深色，或者跟随时宿主是深色。
}
