import ObjectiveC
import UIKit
import UIKit.UIGestureRecognizerSubclass
import XCTest
import os

/// 分别测量桥接与按键回调加布局，保留逐键尾延迟。
/// 测试宿主没有连接真实文档代理；系统键盘的跨进程输入另外验收。
@MainActor
final class KeystrokeLatencyTests: XCTestCase {
  override func setUp() {
    super.setUp()
    enableAllInputSchemes()
  }

  private func controller(_ scheme: ChineseInputScheme, width: CGFloat = 390) -> KeyboardViewController {
    InputSchemePreference.scheme = scheme
    let controller = KeyboardViewController()
    controller.loadViewIfNeeded()
    controller.view.frame = CGRect(
      x: 0, y: 0, width: width, height: KeyboardViewController.defaultKeyboardHeight)
    controller.viewWillAppear(false)
    controller.view.layoutIfNeeded()
    return controller
  }

  /// The bridge on its own: one C ABI round trip and the parse of what comes back, with no view
  /// work at all. What is left after this is what the keyboard itself costs.
  func testWhatTheBridgeAloneCosts() {
    let bridge = MetasequoiaInputSessionBridge()
    var samples: [Double] = []
    for _ in 0..<50 {
      _ = bridge.cancel()
      for letter in "nihao" {
        let started = Date()
        _ = bridge.handleCharacter(String(letter))
        samples.append(Date().timeIntervalSince(started) * 1000)
      }
    }
    report("bridge-character", samples)
  }

  /// A query with a great many candidates, which is the common case people type into.
  ///
  /// `yi` answers with hundreds. Anything on the keystroke path that walks the whole answer rather
  /// than the nine on screen costs in proportion to it, and those are exactly the syllables a fast
  /// typist hits most.
  func testWhatACrowdedQueryCosts() throws {
    let previous = InputSchemePreference.scheme
    // Glosses ship on. Other cases in this suite turn them off and the App Group keeps that, so
    // the default has to be restored here or this measures a configuration nobody runs.
    let previousGloss = CandidateGlossPreference.enabled
    defer {
      InputSchemePreference.scheme = previous
      CandidateGlossPreference.enabled = previousGloss
    }
    setCandidateGloss(true)
    let controller = self.controller(.quanpin)

    var samples: [Double] = []
    for _ in 0..<40 {
      for label in ["字母 Y", "字母 I"] {
        let button = try key(label, in: controller)
        let started = Date()
        button.sendActions(for: .primaryActionTriggered)
        controller.view.layoutIfNeeded()
        samples.append(Date().timeIntervalSince(started) * 1000)
      }
      let space = try key("空格", in: controller)
      space.sendActions(for: .primaryActionTriggered)
      controller.view.layoutIfNeeded()
    }
    report("crowded-query", samples)

    // And the call the gloss scheduler makes on every keystroke, on its own.
    let bridge = MetasequoiaInputSessionBridge()
    _ = bridge.cancel()
    _ = bridge.handleCharacter("y")
    _ = bridge.handleCharacter("i")
    var all: [Double] = []
    for _ in 0..<80 {
      let started = Date()
      _ = try? bridge.allCandidates()
      all.append(Date().timeIntervalSince(started) * 1000)
    }
    report("allCandidates(yi)", all)
    print("GLOSS resources=\(bridge.candidateGlossResources() ?? "nil") enabled=\(CandidateGlossPreference.enabled)")
  }

  /// 九键长句的桥接与控制器对照；独立会话隔离词频和临时学习。
  func testNineKeyLongCompositionCosts() throws {
    let root = try MSIMETestState.makeSeededState(in: self, prefix: "nine-key-long")
    defer { try? FileManager.default.removeItem(at: root) }
    let bridge = MetasequoiaInputSessionBridge(stateRoot: root)
    XCTAssertNil(bridge.switchToNineKey().diagnosticText)
    _ = bridge.setLearningEnabled(false)
    _ = bridge.setPrivateSession(true)
    let words = ["nihao", "zhongguo", "shurufa", "jintiantianqihenhao",
                 "womenyongshurufalianxudaziceshi", "zhonghuarenmingongheguo"]
    let digitsByLetter = Dictionary(uniqueKeysWithValues:
      zip(["abc", "def", "ghi", "jkl", "mno", "pqrs", "tuv", "wxyz"], "23456789")
        .flatMap { letters, digit in letters.map { ($0, digit) } })
    var bridgeSamples: [Double] = []
    for round in 0..<3 {
      for (caseIndex, word) in words.enumerated() {
        _ = bridge.cancel()
        var samples: [Double] = []
        for digit in word.compactMap({ digitsByLetter[$0] }) {
          let start = CACurrentMediaTime()
          let snapshot = bridge.handleCharacter(String(digit))
          samples.append((CACurrentMediaTime() - start) * 1000)
          XCTAssertNil(snapshot.diagnosticText)
        }
        report("nineKey-bridge-round\(round)-case\(caseIndex)", samples)
        bridgeSamples += samples
      }
    }
    report("nineKey-long-bridge", bridgeSamples)

    let previous = InputSchemePreference.scheme
    let previousGloss = CandidateGlossPreference.enabled
    defer {
      InputSchemePreference.scheme = previous
      CandidateGlossPreference.enabled = previousGloss
    }
    setCandidateGloss(true)
    let controller = self.controller(.nineKey)
    defer { controller.viewDidDisappear(false) }
    var controllerSamples: [Double] = []
    let buttons = Dictionary(uniqueKeysWithValues: try "23456789".map { digit in
      (digit, try XCTUnwrap(descendants(controller.view).first {
        $0.accessibilityIdentifier == "nineKey\(digit)"
      } as? UIButton))
    })
    let space = try key("空格", in: controller)
    let enter = try XCTUnwrap(descendants(controller.view).first {
      $0.accessibilityIdentifier == "returnKey"
    })
    for round in 0..<3 {
      for (caseIndex, word) in words.enumerated() {
        var samples: [Double] = []
        for digit in word.compactMap({ digitsByLetter[$0] }) {
          let start = CACurrentMediaTime()
          buttons[digit]?.sendActions(for: .primaryActionTriggered)
          controller.view.layoutIfNeeded()
          samples.append((CACurrentMediaTime() - start) * 1000)
        }
        report("nineKey-controller-round\(round)-case\(caseIndex)", samples)
        controllerSamples += samples
        // 连续选词直至组字消耗完，下一句必须从空组字开始。
        XCTAssertEqual(enter.accessibilityLabel, "确认", "必须确实进入九键组字")
        for _ in 0..<64 where enter.accessibilityLabel == "确认" {
          space.sendActions(for: .primaryActionTriggered)
          controller.view.layoutIfNeeded()
        }
        XCTAssertNotEqual(enter.accessibilityLabel, "确认", "下一句开始前必须消耗完组字")
      }
    }
    report("nineKey-long-controller", controllerSamples)
  }

  /// 异步路径分别记录逐键入队和整段查询加候选绘制，不将整段耗时当作单键延迟。
  func testEmailSuffixTapRechecksEditorAfterTheActualContextRead() throws {
    let previous = InputSchemePreference.scheme
    let layoutKey = TouchKeyLayoutStyle.nineKeyDocumentKey
    let stored = MetasequoiaInputSessionBridge.loadSharedPreferences()?[layoutKey]
    let mirror = TouchKeyLayoutStyle.mirrored
    defer {
      InputSchemePreference.scheme = previous
      _ = MetasequoiaInputSessionBridge.updateSharedPreferences { $0[layoutKey] = stored }
      TouchKeyLayoutStyle.mirrored = mirror
    }
    let doc = BoundaryDocument()
    try attachBoundaryDocument(doc)
    for style: TouchNineKeyStyle in [.standard, .iosNative] {
      XCTAssertTrue(MetasequoiaInputSessionBridge.updateSharedPreferences { $0[layoutKey] = style.rawValue })
      TouchKeyLayoutStyle.mirrored = TouchKeyLayoutStyle(nineKey: style)
      let keyboard = self.controller(.nineKey)
      defer { keyboard.viewWillDisappear(false); keyboard.viewDidDisappear(false) }
      if !keyboard.isChineseMode { keyboard.toggleInputMode(rememberChoice: false) }
      try keyboard.session.resumeDictionarySession()
      for scenario in ["same", "different prefix", "focus during read", "OTP during read",
                       "identity lost during read", "focus before tap", "OTP before tap"] {
        doc.documentIdentifier = UUID()
        doc.text = "example@gm"
        doc.textContentType = nil
        doc.hidesDocumentIdentifier = false
        doc.isSecureTextEntry = false
        doc.beforeReadsAtFirstDelete = nil
        doc.beforeReadsAtFirstInsert = nil
        doc.insertionTimes.removeAll(keepingCapacity: true)
        keyboard.textDidChange(nil)
        XCTAssertEqual(keyboard.visibleEmailSuffixes.first, "@gmail.com")
        XCTAssertEqual(keyboard.visibleEmailSuffixDocument, doc.documentIdentifier)
        let chip = try XCTUnwrap(keyboard.candidateStrip.buttons.first)
        switch scenario {
        case "different prefix": doc.text = "example@out"
        case "focus during read":
          doc.afterNextBeforeRead = {
            doc.documentIdentifier = UUID()
            doc.text = "other@gm"
          }
        case "OTP during read": doc.afterNextBeforeRead = { doc.textContentType = .oneTimeCode }
        case "identity lost during read": doc.afterNextBeforeRead = { doc.hidesDocumentIdentifier = true }
        case "focus before tap":
          doc.documentIdentifier = UUID()
          doc.text = "other@gm"
        case "OTP before tap": doc.textContentType = .oneTimeCode
        default: break
        }
        doc.readsBeforeCursor = 0
        chip.sendActions(for: .primaryActionTriggered)
        let writes = scenario == "same"
        let prefix = scenario.hasPrefix("focus") ? "other" : "example"
        let expected = scenario == "different prefix" ? "example@out" : prefix + (writes ? "@gmail.com" : "@gm")
        let detail = "\(style.rawValue) \(scenario)"
        XCTAssertEqual(doc.text, expected, detail)
        XCTAssertEqual(doc.insertionTimes.count, writes ? 1 : 0, detail)
        XCTAssertEqual(doc.beforeReadsAtFirstDelete != nil, writes, detail)
        if scenario == "OTP before tap" { XCTAssertEqual(doc.readsBeforeCursor, 0, detail) }
      }
    }
  }

  func testNineKeyTextEditArrowsNeverCommitAnotherEditorsComposition() async throws {
    let previous = InputSchemePreference.scheme
    let layoutKey = TouchKeyLayoutStyle.nineKeyDocumentKey
    let stored = MetasequoiaInputSessionBridge.loadSharedPreferences()?[layoutKey]
    let mirror = TouchKeyLayoutStyle.mirrored
    defer {
      InputSchemePreference.scheme = previous
      _ = MetasequoiaInputSessionBridge.updateSharedPreferences { $0[layoutKey] = stored }
      TouchKeyLayoutStyle.mirrored = mirror
    }
    let doc = BoundaryDocument()
    try attachBoundaryDocument(doc)
    for style: TouchNineKeyStyle in [.standard, .iosNative] {
      XCTAssertTrue(MetasequoiaInputSessionBridge.updateSharedPreferences { $0[layoutKey] = style.rawValue })
      TouchKeyLayoutStyle.mirrored = TouchKeyLayoutStyle(nineKey: style)
      let keyboard = self.controller(.nineKey)
      defer { keyboard.viewWillDisappear(false); keyboard.viewDidDisappear(false) }
      if !keyboard.isChineseMode { keyboard.toggleInputMode(rememberChoice: false) }
      try keyboard.session.resumeDictionarySession()
      _ = keyboard.session.setLearningEnabled(false)
      _ = keyboard.session.setPrivateSession(true)
      keyboard.asynchronousInputEnabled = true
      XCTAssertEqual(keyboard.activeKeyLayoutStyle.nineKey, style)
      for id in ["textEditLeft", "textEditUp", "textEditLineStart"] {
        for scenario in ["same", "switch", "OTP", "unknown"] {
          keyboard.closeKeyboardPicker()
          doc.documentIdentifier = UUID()
          doc.text = "甲\n乙丙"
          doc.textContentType = nil
          doc.hidesDocumentIdentifier = false
          doc.insertionTimes.removeAll(keepingCapacity: true)
          doc.cursorOffsets.removeAll(keepingCapacity: true)
          keyboard.textDidChange(nil)
          for digit in "64426" { keyboard.handleCharacter(String(digit)) }
          try await waitForNineKeyRefresh(keyboard)
          XCTAssertEqual(keyboard.visibleCandidates.first, "你好")
          keyboard.showTextEditPanel()
          XCTAssertTrue(keyboard.hasComposition)
          let panel = try XCTUnwrap(keyboard.textEditPanel)
          let button = try XCTUnwrap(descendants(panel).first { $0.accessibilityIdentifier == id } as? UIButton)
          if scenario == "switch" {
            doc.documentIdentifier = UUID()
            doc.text = "一\n二三"
          } else if scenario == "OTP" {
            doc.textContentType = .oneTimeCode
          } else if scenario == "unknown" {
            doc.hidesDocumentIdentifier = true
          }
          let before = doc.text
          let expectedOffset = id == "textEditLeft" ? -1
            : id == "textEditLineStart" ? TextCursorEditingPolicy.lineStartOffset(beforeCursor: before)
            : TextCursorEditingPolicy.moveUpOffset(beforeCursor: before)
          XCTAssertLessThan(expectedOffset, 0)
          if id == "textEditLineStart" {
            button.sendActions(for: .primaryActionTriggered)
          } else {
            // Directional controls begin on touchDown and only stop on touchUpInside.
            button.sendActions(for: .touchDown)
            button.sendActions(for: .touchUpInside)
          }
          let writes = scenario == "same"
          let detail = "\(style.rawValue) \(id) \(scenario)"
          XCTAssertEqual(doc.text, writes ? before + "你好" : before, detail)
          XCTAssertEqual(doc.insertionTimes.count, writes ? 1 : 0, detail)
          XCTAssertEqual(doc.cursorOffsets, scenario == "unknown" ? [] : [expectedOffset], detail)
        }
      }
    }
  }

  func testTextEditLineOffsetUsesOnlyItsOriginalEditorContext() async throws {
    let previous = InputSchemePreference.scheme
    let layoutKey = TouchKeyLayoutStyle.nineKeyDocumentKey
    let stored = MetasequoiaInputSessionBridge.loadSharedPreferences()?[layoutKey]
    let mirror = TouchKeyLayoutStyle.mirrored
    defer {
      InputSchemePreference.scheme = previous
      _ = MetasequoiaInputSessionBridge.updateSharedPreferences { $0[layoutKey] = stored }
      TouchKeyLayoutStyle.mirrored = mirror
    }
    let doc = BoundaryDocument()
    try attachBoundaryDocument(doc)
    var rows = [[String: Any]]()
    let actions = [
      ("textEditLineStart", -2), ("textEditLineEnd", 2), ("textEditUp", -3), ("textEditDown", 5)
    ]
    for style: TouchNineKeyStyle in [.standard, .iosNative] {
      XCTAssertTrue(MetasequoiaInputSessionBridge.updateSharedPreferences { $0[layoutKey] = style.rawValue })
      TouchKeyLayoutStyle.mirrored = TouchKeyLayoutStyle(nineKey: style)
      let keyboard = controller(.nineKey)
      defer { keyboard.viewWillDisappear(false); keyboard.viewDidDisappear(false) }
      if !keyboard.isChineseMode { keyboard.toggleInputMode(rememberChoice: false) }
      XCTAssertEqual(keyboard.activeKeyLayoutStyle.nineKey, style)
      keyboard.showTextEditPanel()
      let panel = try XCTUnwrap(keyboard.textEditPanel)
      for _ in 0..<2 {
        for (id, normalOffset) in actions {
          let primary = id == "textEditLineStart" || id == "textEditLineEnd"
          let button = try XCTUnwrap(descendants(panel).first { $0.accessibilityIdentifier == id } as? UIButton)
          let scenarios = ["same", "initiallyCredential", "switchInsideRead", "credentialInsideRead",
                           "unknownInsideRead", "initiallyUnknown"] + (id == "textEditDown" ? ["betweenReads"] : [])
          for scenario in scenarios {
            doc.documentIdentifier = UUID()
            doc.text = "甲乙\n丙丁"
            doc.textAfterCursor = "戊己\n庚辛壬"
            doc.textContentType = scenario == "initiallyCredential" ? .oneTimeCode : nil
            doc.hidesDocumentIdentifier = scenario == "initiallyUnknown"
            doc.insertionTimes.removeAll(keepingCapacity: true)
            doc.cursorOffsets.removeAll(keepingCapacity: true)
            doc.afterNextBeforeRead = nil
            doc.afterNextAfterRead = nil
            let beforeReads = doc.readsBeforeCursor
            let afterReads = doc.readsAfterCursor
            let switchInsideRead = {
              doc.documentIdentifier = UUID()
              doc.text = "一二"
              doc.textAfterCursor = "一\n二三四"
            }
            let mutation: (() -> Void)? = switch scenario {
            case "switchInsideRead", "betweenReads": switchInsideRead
            case "credentialInsideRead": { doc.textContentType = .oneTimeCode }
            case "unknownInsideRead": { doc.hidesDocumentIdentifier = true }
            default: nil
            }
            if id == "textEditLineEnd" || (id == "textEditDown" && scenario != "betweenReads") {
              doc.afterNextAfterRead = mutation
            } else {
              doc.afterNextBeforeRead = mutation
            }
            if primary {
              button.sendActions(for: .primaryActionTriggered)
            } else {
              button.sendActions(for: .touchDown)
              button.sendActions(for: .touchUpInside)
            }
            let detail = "\(style.rawValue) \(id) \(scenario)"
            let normal = scenario == "same" || scenario == "initiallyCredential"
            let switched = scenario == "switchInsideRead" || scenario == "betweenReads"
            let expected = normal ? [normalOffset] : []
            XCTAssertEqual(doc.cursorOffsets, expected, detail)
            XCTAssertTrue(doc.insertionTimes.isEmpty, detail)
            XCTAssertEqual(doc.text, switched ? "一二" : "甲乙\n丙丁", detail)
            if scenario == "betweenReads" {
              XCTAssertEqual(doc.readsAfterCursor - afterReads, 0, detail)
            }
            if scenario == "initiallyUnknown" {
              XCTAssertEqual(doc.readsBeforeCursor - beforeReads + doc.readsAfterCursor - afterReads, 0, detail)
            }
            rows.append(["layout":style.rawValue,"action":id,"scenario":scenario,"moves":doc.cursorOffsets,
                         "beforeReads":doc.readsBeforeCursor-beforeReads,"afterReads":doc.readsAfterCursor-afterReads])
            doc.afterNextBeforeRead = nil
            doc.afterNextAfterRead = nil
          }
        }
      }
      keyboard.closeKeyboardPicker()
    }
    XCTAssertEqual(rows.count, 100)
    let trace = XCTAttachment(data: try JSONSerialization.data(withJSONObject: rows), uniformTypeIdentifier: "public.json")
    trace.name = "cursor-line-context-editor-boundary.json"
    trace.lifetime = .keepAlways
    add(trace)
  }

  func testVerticalCursorGestureDoesNotMoveAfterSynchronousEditorSwitch() async throws {
    let previous = InputSchemePreference.scheme
    let layoutKey = TouchKeyLayoutStyle.nineKeyDocumentKey
    let stored = MetasequoiaInputSessionBridge.loadSharedPreferences()?[layoutKey]
    let mirror = TouchKeyLayoutStyle.mirrored
    defer {
      InputSchemePreference.scheme = previous
      _ = MetasequoiaInputSessionBridge.updateSharedPreferences { $0[layoutKey] = stored }
      TouchKeyLayoutStyle.mirrored = mirror
    }
    let doc = BoundaryDocument()
    try attachBoundaryDocument(doc)
    for style: TouchNineKeyStyle in [.standard, .iosNative] {
      XCTAssertTrue(MetasequoiaInputSessionBridge.updateSharedPreferences { $0[layoutKey] = style.rawValue })
      TouchKeyLayoutStyle.mirrored = TouchKeyLayoutStyle(nineKey: style)
      let keyboard = controller(.nineKey)
      defer { keyboard.viewWillDisappear(false); keyboard.viewDidDisappear(false) }
      XCTAssertEqual(keyboard.activeKeyLayoutStyle.nineKey, style)
      for gesture in ["vertical", "diagonal"] {
        for switchesEditor in [false, true] {
          doc.documentIdentifier = UUID()
          doc.text = "甲乙\n丙丁"
          doc.textAfterCursor = "戊己\n庚辛壬"
          doc.textContentType = nil
          doc.hidesDocumentIdentifier = false
          doc.cursorOffsets.removeAll(keepingCapacity: true)
          doc.insertionTimes.removeAll(keepingCapacity: true)
          doc.afterNextCursorMove = switchesEditor ? {
            doc.documentIdentifier = UUID()
            doc.text = "一二"
          } : nil
          if gesture == "vertical" {
            keyboard.moveCursorVertically(byLines: 3)
            XCTAssertEqual(doc.cursorOffsets, switchesEditor ? [5] : [5, 5, 5])
          } else {
            keyboard.handleSpaceCursorMovement(.began, at: 0, verticalPosition: 0, velocity: 0, space: nil)
            keyboard.handleSpaceCursorMovement(.changed, at: 120, verticalPosition: 120, velocity: 140, space: nil)
            keyboard.handleSpaceCursorMovement(.ended, at: 120, verticalPosition: 120, velocity: 0, space: nil)
            XCTAssertGreaterThan(doc.cursorOffsets.first ?? 0, 0)
            XCTAssertEqual(doc.cursorOffsets.count, switchesEditor ? 1 : 2)
            if !switchesEditor { XCTAssertEqual(doc.cursorOffsets.last, 5) }
          }
          XCTAssertEqual(doc.text, switchesEditor ? "一二" : "甲乙\n丙丁")
          XCTAssertTrue(doc.insertionTimes.isEmpty)
          doc.afterNextCursorMove = nil
        }
      }
    }
  }

  func testNineKeyStripGlossLateAccessibilityActionCannotRebindToAnotherEditor() async throws {
    let previous = InputSchemePreference.scheme
    let key = TouchKeyLayoutStyle.nineKeyDocumentKey
    let stored = MetasequoiaInputSessionBridge.loadSharedPreferences()?[key]
    let mirror = TouchKeyLayoutStyle.mirrored
    let online = CandidateTranslationPreference.onlineEnabled
    let primary = CandidateTranslationPreference.primaryIndex
    let pangu = KeyboardLayoutPreference.autoSpaceCjkLatin
    defer {
      InputSchemePreference.scheme = previous
      _ = MetasequoiaInputSessionBridge.updateSharedPreferences { $0[key] = stored }
      TouchKeyLayoutStyle.mirrored = mirror
      CandidateTranslationPreference.onlineEnabled = online
      CandidateTranslationPreference.primaryIndex = primary
      KeyboardLayoutPreference.autoSpaceCjkLatin = pangu
    }
    setCandidateGloss(true)
    let doc = BoundaryDocument()
    try attachBoundaryDocument(doc)
    var rows = [[String: Any]]()
    for style: TouchNineKeyStyle in [.standard, .iosNative] {
      XCTAssertTrue(MetasequoiaInputSessionBridge.updateSharedPreferences { $0[key] = style.rawValue })
      TouchKeyLayoutStyle.mirrored = TouchKeyLayoutStyle(nineKey: style)
      let keyboard = controller(.nineKey)
      defer { keyboard.viewWillDisappear(false); keyboard.viewDidDisappear(false) }
      if !keyboard.isChineseMode { keyboard.toggleInputMode(rememberChoice: false) }
      try keyboard.session.resumeDictionarySession()
      _ = keyboard.session.setPrivateSession(true)
      _ = keyboard.session.setLearningEnabled(false)
      keyboard.asynchronousInputEnabled = true
      keyboard.candidateTransitionStyle = .none
      CandidateTranslationPreference.onlineEnabled = false
      CandidateTranslationPreference.primaryIndex = 0
      KeyboardLayoutPreference.autoSpaceCjkLatin = false
      XCTAssertEqual(keyboard.activeKeyLayoutStyle.nineKey, style)
      for _ in 0..<2 {
        for scenario in ["same", "focusChanged", "credential", "unknown"] {
          keyboard.closeKeyboardPicker(animateCandidatePanel: false)
          keyboard.render(keyboard.discardComposition())
          doc.documentIdentifier = UUID()
          doc.text = "甲"
          doc.textContentType = nil
          doc.hidesDocumentIdentifier = false
          doc.insertionTimes.removeAll(keepingCapacity: true)
          keyboard.ownEditEcho.reset()
          keyboard.textDidChange(nil)
          for digit in "64426" { keyboard.handleCharacter(String(digit)) }
          try await waitForNineKeyRefresh(keyboard)
          keyboard.flushDeferredInputSnapshot()
          XCTAssertFalse(keyboard.visiblePreedit.isEmpty)
          XCTAssertFalse(keyboard.visibleCandidates.isEmpty)
          keyboard.visibleCandidateGlosses = Array(repeating: "hello", count: keyboard.visibleCandidates.count)
          let chip = try XCTUnwrap(keyboard.candidateStrip.buttons.first)
          let heldAction = try XCTUnwrap(chip.accessibilityCustomActions?.first { $0.name == "查看释义" })
          let before = keyboard.currentNineKeyPreedit
          if scenario == "focusChanged" {
            doc.documentIdentifier = UUID()
            doc.text = "乙"
          } else if scenario == "credential" {
            doc.textContentType = .oneTimeCode
          } else if scenario == "unknown" {
            doc.hidesDocumentIdentifier = true
          }
          // UIKit's text-change callback has not arrived yet; the old reading is still on screen.
          XCTAssertEqual(keyboard.currentNineKeyPreedit, before)
          let didOpen = withExtendedLifetime(chip) { heldAction.actionHandler?(heldAction) ?? false }
          let hadCard = keyboard.glossCard != nil
          let normal = scenario == "same"
          XCTAssertEqual(didOpen, normal, "\(style.rawValue) \(scenario)")
          XCTAssertEqual(hadCard, normal, "\(style.rawValue) \(scenario)")
          if let card = keyboard.glossCard {
            XCTAssertEqual(card.content.primaryTranslation, "hello")
            card.commitButton.sendActions(for: .primaryActionTriggered)
          }
          XCTAssertEqual(doc.text, normal ? "甲hello" : (scenario == "focusChanged" ? "乙" : "甲"),
                         "\(style.rawValue) \(scenario)")
          XCTAssertEqual(doc.insertionTimes.count, normal ? 1 : 0, "\(style.rawValue) \(scenario)")
          rows.append(["layout":style.rawValue,"scenario":scenario,"opened":didOpen,"card":hadCard,
                       "writes":doc.insertionTimes.count])
        }
      }
    }
    XCTAssertEqual(rows.count, 16)
    let trace = XCTAttachment(data: try JSONSerialization.data(withJSONObject: rows), uniformTypeIdentifier: "public.json")
    trace.name = "nine-key-strip-gloss-late-open-editor.json"
    trace.lifetime = .keepAlways
    add(trace)
  }

  func testGlossTranslationCommitChecksTheOriginalEditorAfterFocusAndSpacingReads() async throws {
    let previous = InputSchemePreference.scheme
    let key = TouchKeyLayoutStyle.nineKeyDocumentKey
    let stored = MetasequoiaInputSessionBridge.loadSharedPreferences()?[key]
    let mirror = TouchKeyLayoutStyle.mirrored
    let autoSpacing = KeyboardLayoutPreference.autoSpaceCjkLatin
    let online = CandidateTranslationPreference.onlineEnabled
    let primary = CandidateTranslationPreference.primaryIndex
    defer {
      InputSchemePreference.scheme = previous
      _ = MetasequoiaInputSessionBridge.updateSharedPreferences { $0[key] = stored }
      TouchKeyLayoutStyle.mirrored = mirror
      KeyboardLayoutPreference.autoSpaceCjkLatin = autoSpacing
      CandidateTranslationPreference.onlineEnabled = online
      CandidateTranslationPreference.primaryIndex = primary
    }
    setCandidateGloss(true)
    CandidateTranslationPreference.onlineEnabled = false
    CandidateTranslationPreference.primaryIndex = 0
    KeyboardLayoutPreference.autoSpaceCjkLatin = true
    let doc = BoundaryDocument()
    try attachBoundaryDocument(doc)
    var rows = [[String: Any]]()
    for style: TouchNineKeyStyle in [.standard, .iosNative] {
      XCTAssertTrue(MetasequoiaInputSessionBridge.updateSharedPreferences { $0[key] = style.rawValue })
      TouchKeyLayoutStyle.mirrored = TouchKeyLayoutStyle(nineKey: style)
      let keyboard = controller(.nineKey)
      defer { keyboard.viewWillDisappear(false); keyboard.viewDidDisappear(false) }
      if !keyboard.isChineseMode { keyboard.toggleInputMode(rememberChoice: false) }
      try keyboard.session.resumeDictionarySession()
      _ = keyboard.session.setLearningEnabled(false)
      _ = keyboard.session.setPrivateSession(true)
      keyboard.asynchronousInputEnabled = true
      keyboard.candidateTransitionStyle = .none
      CandidateTranslationPreference.onlineEnabled = false
      CandidateTranslationPreference.primaryIndex = 0
      KeyboardLayoutPreference.autoSpaceCjkLatin = true
      XCTAssertEqual(keyboard.activeKeyLayoutStyle.nineKey, style)
      for surface in ["strip", "panel"] {
        for scenario in ["same", "beforeTap", "credentialBeforeTap", "unknownBeforeTap", "afterSpacingRead",
                         "credentialAfterSpacingRead", "afterUnmark"] {
          keyboard.closeKeyboardPicker(animateCandidatePanel: false)
          keyboard.render(keyboard.discardComposition())
          doc.documentIdentifier = UUID()
          doc.text = "甲"
          doc.textContentType = nil
          doc.hidesDocumentIdentifier = false
          doc.insertionTimes.removeAll(keepingCapacity: true)
          doc.afterNextBeforeRead = nil
          doc.afterNextUnmark = nil
          keyboard.ownEditEcho.reset()
          keyboard.textDidChange(nil)
          for digit in "64426" { keyboard.handleCharacter(String(digit)) }
          try await waitForNineKeyRefresh(keyboard)
          keyboard.flushDeferredInputSnapshot()
          XCTAssertFalse(keyboard.visiblePreedit.isEmpty)
          XCTAssertFalse(keyboard.visibleCandidates.isEmpty)
          if surface == "strip" {
            keyboard.visibleCandidateGlosses = Array(repeating: "hello", count: keyboard.visibleCandidates.count)
            XCTAssertTrue(keyboard.showGlossCard(at: 0))
          } else {
            keyboard.showCandidatePanel()
            XCTAssertNotNil(keyboard.candidatePanel)
            let panel = try XCTUnwrap(keyboard.candidatePanelSnapshot)
            let candidates = panel.entries.map { entry in
              CandidatePanelSnapshot.Entry(text: entry.text, code: entry.code, translation: "hello",
                annotation: entry.annotation, source: entry.source, fixedPosition: entry.fixedPosition,
                index: entry.index, highlighted: entry.highlighted, confidentCorrection: entry.confidentCorrection)
            }
            keyboard.candidatePanelSnapshot = CandidatePanelSnapshot(generation: panel.generation, preedit: panel.preedit, entries: candidates)
            keyboard.showPanelGlossCard(at: 0)
          }
          let card = try XCTUnwrap(keyboard.glossCard)
          XCTAssertEqual(card.content.primaryTranslation, "hello")
          let switchEditor = { doc.documentIdentifier = UUID(); doc.text = "乙" }
          switch scenario {
          case "beforeTap": switchEditor()
          case "credentialBeforeTap": doc.textContentType = .oneTimeCode
          case "unknownBeforeTap": doc.hidesDocumentIdentifier = true
          case "afterSpacingRead": doc.afterNextBeforeRead = switchEditor
          case "credentialAfterSpacingRead": doc.afterNextBeforeRead = { doc.textContentType = .oneTimeCode }
          case "afterUnmark":
            keyboard.inlineMarkedText = "ni"
            doc.afterNextUnmark = switchEditor
          default: break
          }
          card.commitButton.sendActions(for: .primaryActionTriggered)
          let detail = "\(style.rawValue) \(surface) \(scenario)"
          let shouldWrite = scenario == "same"
          let switched = ["beforeTap", "afterSpacingRead", "afterUnmark"].contains(scenario)
          XCTAssertEqual(doc.text, shouldWrite ? "甲 hello" : (switched ? "乙" : "甲"), detail)
          XCTAssertEqual(doc.insertionTimes.count, shouldWrite ? 1 : 0, detail)
          XCTAssertNil(keyboard.glossCard, detail)
          card.commitButton.sendActions(for: .primaryActionTriggered)
          XCTAssertEqual(doc.insertionTimes.count, shouldWrite ? 1 : 0, detail)
          rows.append(["layout":style.rawValue,"surface":surface,"scenario":scenario,"writes":doc.insertionTimes.count])
          keyboard.inlineMarkedText = ""
          doc.afterNextBeforeRead = nil
          doc.afterNextUnmark = nil
        }
      }
    }
    XCTAssertEqual(rows.count, 28)
    let trace = XCTAttachment(data: try JSONSerialization.data(withJSONObject: rows), uniformTypeIdentifier: "public.json")
    trace.name = "gloss-translation-editor-commit.json"
    trace.lifetime = .keepAlways
    add(trace)
  }

  func testCandidateStripGlossHoldRetainsTheOriginalVisibleCandidate() async throws {
    let previous = InputSchemePreference.scheme
    let key = TouchKeyLayoutStyle.nineKeyDocumentKey
    let stored = MetasequoiaInputSessionBridge.loadSharedPreferences()?[key]
    let mirror = TouchKeyLayoutStyle.mirrored
    let online = CandidateTranslationPreference.onlineEnabled
    defer {
      InputSchemePreference.scheme = previous
      _ = MetasequoiaInputSessionBridge.updateSharedPreferences { $0[key] = stored }
      TouchKeyLayoutStyle.mirrored = mirror
      CandidateTranslationPreference.onlineEnabled = online
    }
    CandidateTranslationPreference.onlineEnabled = false
    let doc = BoundaryDocument()
    try attachBoundaryDocument(doc)
    var rows = [[String: Any]]()
    for style: TouchNineKeyStyle in [.standard, .iosNative] {
      XCTAssertTrue(MetasequoiaInputSessionBridge.updateSharedPreferences { $0[key] = style.rawValue })
      TouchKeyLayoutStyle.mirrored = TouchKeyLayoutStyle(nineKey: style)
      for entry in ["hold", "accessibility"] {
        for scenario in ["same", "annotation", "reordered", "composition", "focus"] {
          let keyboard = controller(.nineKey)
          defer { keyboard.viewWillDisappear(false); keyboard.viewDidDisappear(false) }
          if !keyboard.isChineseMode { keyboard.toggleInputMode(rememberChoice: false) }
          try keyboard.session.resumeDictionarySession()
          _ = keyboard.session.setLearningEnabled(false)
          _ = keyboard.session.setPrivateSession(true)
          keyboard.asynchronousInputEnabled = true
          keyboard.candidateTransitionStyle = .none
          XCTAssertEqual(keyboard.activeKeyLayoutStyle.nineKey, style)
          keyboard.closeGlossCard()
          keyboard.render(keyboard.discardComposition())
          doc.documentIdentifier = UUID()
          doc.text = ""
          doc.insertionTimes.removeAll(keepingCapacity: true)
          keyboard.ownEditEcho.reset()
          keyboard.textDidChange(nil)
          for digit in "64426" { keyboard.handleCharacter(String(digit)) }
          try await waitForNineKeyRefresh(keyboard)
          keyboard.flushDeferredInputSnapshot()
          let originalWord = try XCTUnwrap(keyboard.visibleCandidates.first)
          let alternate = try XCTUnwrap(keyboard.visibleCandidates.first { $0 != originalWord })
          let chip = try XCTUnwrap(keyboard.candidateStrip.buttons.first)
          XCTAssertFalse(chip.isHidden)
          let pressedAction = try XCTUnwrap(chip.accessibilityCustomActions?.first { $0.name == "查看释义" })
          let held = try XCTUnwrap(chip.candidateGlossHold)
          if entry == "hold" {
            XCTAssertEqual(held.state, .possible, "each physical control starts with a fresh recognizer")
            held.captureCandidateOnTouchBegin()
            chip.sendActions(for: .touchDown)
          }
          switch scenario {
          case "annotation":
            let originalIdentities = keyboard.visibleCandidateIdentities
            let originalSources = keyboard.visibleCandidateSources
            let originalGeneration = keyboard.visibleInputGeneration
            keyboard.visibleCandidateAnnotations = keyboard.visibleCandidates.map { _ in "合成释义" }
            keyboard.renderCandidateStrip()
            XCTAssertEqual(keyboard.visibleCandidateIdentities, originalIdentities)
            XCTAssertEqual(keyboard.visibleCandidateSources, originalSources)
            XCTAssertEqual(keyboard.visibleInputGeneration, originalGeneration)
            let updatedAction = chip.accessibilityCustomActions?.first
            XCTAssertTrue(updatedAction === pressedAction, "annotation repaint must keep the exact accessibility identity")
          case "reordered":
            keyboard.updateCandidateStrip(preedit: keyboard.visiblePreedit, candidates: [alternate, originalWord])
            XCTAssertEqual(keyboard.visibleCandidates.first, alternate)
          case "composition":
            keyboard.handleCharacter("2")
            try await waitForNineKeyRefresh(keyboard)
            keyboard.flushDeferredInputSnapshot()
            XCTAssertFalse(keyboard.visiblePreedit.isEmpty)
          case "focus":
            doc.documentIdentifier = UUID()
          default: break
          }
          var accepted: Bool
          if entry == "hold" {
            // UIKit may cancel the control before delivering the long-press callback.
            chip.sendActions(for: .touchCancel)
            held.state = .began
            keyboard.handleCandidateHold(held)
            accepted = keyboard.glossCard != nil
          } else {
            accepted = pressedAction.actionHandler?(pressedAction) ?? false
          }
          let opened = keyboard.glossCardTarget?.word
          let shouldOpen = scenario == "same" || scenario == "annotation"
          let context = "\(style.rawValue)/\(entry)/\(scenario)"
          XCTAssertEqual(accepted, shouldOpen, context)
          XCTAssertEqual(opened, shouldOpen ? originalWord : nil, context)
          XCTAssertTrue(doc.insertionTimes.isEmpty, context)
          rows.append(["layout": style.rawValue, "entry": entry, "scenario": scenario, "accepted": accepted,
                       "original": originalWord, "rebound": keyboard.visibleCandidates.first ?? "",
                       "opened": opened ?? "", "writes": doc.insertionTimes.count])
        }
      }
    }
    XCTAssertEqual(rows.count, 20)
    let trace = XCTAttachment(data: try JSONSerialization.data(withJSONObject: rows), uniformTypeIdentifier: "public.json")
    trace.name = "candidate-strip-gloss-hold.json"
    trace.lifetime = .keepAlways
    add(trace)
  }

  func testExpandedGlossMenuCachedIdentityStillRequiresTheLiveGeneration() async throws {
    let previous = InputSchemePreference.scheme
    let styleKey = TouchKeyLayoutStyle.nineKeyDocumentKey
    let previousStyle = MetasequoiaInputSessionBridge.loadSharedPreferences()?[styleKey]
    let mirror = TouchKeyLayoutStyle.mirrored
    let online = CandidateTranslationPreference.onlineEnabled
    defer {
      InputSchemePreference.scheme = previous
      _ = MetasequoiaInputSessionBridge.updateSharedPreferences { $0[styleKey] = previousStyle }
      TouchKeyLayoutStyle.mirrored = mirror
      CandidateTranslationPreference.onlineEnabled = online
    }
    CandidateTranslationPreference.onlineEnabled = false
    setCandidateGloss(false)
    let doc = BoundaryDocument()
    try attachBoundaryDocument(doc)
    var rows = [[String: Any]]()
    let digits = ["2", "6", "64", "64426", "94664486", "5468426842674436426"]
    for style: TouchNineKeyStyle in [.standard, .iosNative] {
      XCTAssertTrue(MetasequoiaInputSessionBridge.updateSharedPreferences { $0[styleKey] = style.rawValue })
      TouchKeyLayoutStyle.mirrored = TouchKeyLayoutStyle(nineKey: style)
      let board = controller(.nineKey)
      defer { board.viewWillDisappear(false); board.viewDidDisappear(false) }
      if !board.isChineseMode { board.toggleInputMode(rememberChoice: false) }
      try board.session.resumeDictionarySession()
      _ = board.session.setLearningEnabled(false)
      _ = board.session.setPrivateSession(true)
      board.asynchronousInputEnabled = true
      board.candidateTransitionStyle = .none
      CandidateTranslationPreference.onlineEnabled = false
      XCTAssertEqual(board.activeKeyLayoutStyle.nineKey, style)
      for sequence in digits {
        board.closeKeyboardPicker(animateCandidatePanel: false)
        board.render(board.discardComposition())
        doc.documentIdentifier = UUID()
        doc.text = ""
        doc.insertionTimes.removeAll(keepingCapacity: true)
        board.ownEditEcho.reset()
        board.textDidChange(nil)
        for digit in sequence { board.handleCharacter(String(digit)) }
        try await waitForNineKeyRefresh(board)
        board.flushDeferredInputSnapshot()
        board.showCandidatePanel()
        let full = try XCTUnwrap(board.candidatePanelFullSnapshot)
        let first = try XCTUnwrap(full.entries.first)
        let last = try XCTUnwrap(full.entries.last)
        for target in [first, last] {
          XCTAssertTrue(board.expandedGlossMenuCandidateIsCurrent(
            generation: full.generation, globalIndex: target.index, candidate: target.text))
        }
        XCTAssertFalse(board.expandedGlossMenuCandidateIsCurrent(
          generation: full.generation, globalIndex: last.index, candidate: last.text + "错"))
        XCTAssertFalse(board.expandedGlossMenuCandidateIsCurrent(
          generation: full.generation, globalIndex: UInt64.max, candidate: last.text))
        XCTAssertFalse(board.expandedGlossMenuCandidateIsCurrent(
          generation: full.generation &- 1, globalIndex: last.index, candidate: last.text))
        func old() throws -> Bool {
          let fresh = try CandidatePanelSnapshot.decode(board.session.allCandidates())
          return fresh.generation == full.generation
            && fresh.entries.contains { $0.index == last.index && $0.text == last.text }
        }
        func new() -> Bool {
          board.expandedGlossMenuCandidateIsCurrent(
            generation: full.generation, globalIndex: last.index, candidate: last.text)
        }
        for frame in -4..<48 {
          let order = frame.isMultiple(of: 2) ? ["old", "new"] : ["new", "old"]
          for arm in order {
            let began = CACurrentMediaTime()
            let accepted = arm == "old" ? try old() : new()
            let elapsed = (CACurrentMediaTime() - began) * 1000
            XCTAssertTrue(accepted)
            if frame >= 0 {
              rows.append(["layout": style.rawValue, "sequence": sequence, "candidateCount": full.entries.count,
                           "round": frame, "arm": arm, "ms": elapsed])
            }
          }
        }
        // The painted panel remains frozen, but the engine receives another key on its own thread.
        let freshEngine = board.session.handleCharacter("2")
        XCTAssertTrue(freshEngine.isHandled)
        XCTAssertNotEqual(freshEngine.generation, full.generation)
        XCTAssertEqual(board.candidatePanelFullSnapshot?.generation, full.generation)
        XCTAssertFalse(new())
        XCTAssertEqual(board.session.currentCandidateGeneration(), freshEngine.generation,
                       "the single-identity check must not expand or regenerate engine candidates")
        XCTAssertFalse(try old())
        board.closeKeyboardPicker(animateCandidatePanel: false)
        XCTAssertNil(board.candidatePanelFullSnapshot)
        XCTAssertFalse(new())
        XCTAssertTrue(doc.insertionTimes.isEmpty)
      }
    }
    XCTAssertEqual(rows.count, 1152)
    let attachment = XCTAttachment(data: try JSONSerialization.data(withJSONObject: rows), uniformTypeIdentifier: "public.json")
    attachment.name = "expanded-menu-single-identity-cache.json"
    attachment.lifetime = .keepAlways
    add(attachment)
  }

  func testExpandedNineKeyWordEdgeWritesOnlyItsOriginalEditorAndGeneration() async throws {
    let previous = InputSchemePreference.scheme
    let key = TouchKeyLayoutStyle.nineKeyDocumentKey
    let stored = MetasequoiaInputSessionBridge.loadSharedPreferences()?[key]
    let mirror = TouchKeyLayoutStyle.mirrored
    let autoSpacing = KeyboardLayoutPreference.autoSpaceCjkLatin
    let online = CandidateTranslationPreference.onlineEnabled
    let priorWordCharacter = MetasequoiaInputSessionBridge.loadSharedPreferences()?["word_character"]
    XCTAssertTrue(MetasequoiaInputSessionBridge.updateSharedPreferences {
      let keys = (priorWordCharacter as? [String: Any])?["keys"] as? String ?? "brackets"
      $0["word_character"] = ["enabled": true, "keys": keys]
    })
    defer {
      InputSchemePreference.scheme = previous
      _ = MetasequoiaInputSessionBridge.updateSharedPreferences { $0[key] = stored; $0["word_character"] = priorWordCharacter }
      TouchKeyLayoutStyle.mirrored = mirror
      KeyboardLayoutPreference.autoSpaceCjkLatin = autoSpacing
      CandidateTranslationPreference.onlineEnabled = online
    }
    KeyboardLayoutPreference.autoSpaceCjkLatin = true
    CandidateTranslationPreference.onlineEnabled = false
    let doc = BoundaryDocument()
    try attachBoundaryDocument(doc)
    var trace = [[String: Any]]()
    for style: TouchNineKeyStyle in [.standard, .iosNative] {
      XCTAssertTrue(MetasequoiaInputSessionBridge.updateSharedPreferences { $0[key] = style.rawValue })
      TouchKeyLayoutStyle.mirrored = TouchKeyLayoutStyle(nineKey: style)
      let board = controller(.nineKey)
      defer { board.viewWillDisappear(false); board.viewDidDisappear(false) }
      if !board.isChineseMode { board.toggleInputMode(rememberChoice: false) }
      try board.session.resumeDictionarySession()
      _ = board.session.setLearningEnabled(false)
      _ = board.session.setPrivateSession(true)
      board.asynchronousInputEnabled = true
      board.candidateTransitionStyle = .none
      KeyboardLayoutPreference.autoSpaceCjkLatin = true
      CandidateTranslationPreference.onlineEnabled = false
      XCTAssertEqual(board.activeKeyLayoutStyle.nineKey, style)
      for last in [false, true] {
        for scenario in ["firstPage", "same", "beforeTap", "credentialBeforeTap",
                         "unknownBeforeTap", "afterSpacingRead", "staleGeneration"] {
          board.closeKeyboardPicker(animateCandidatePanel: false)
          board.render(board.discardComposition())
          doc.documentIdentifier = UUID()
          doc.text = "A"
          doc.textContentType = nil
          doc.hidesDocumentIdentifier = false
          doc.insertionTimes.removeAll(keepingCapacity: true)
          doc.afterNextBeforeRead = nil
          doc.afterNextUnmark = nil
          board.ownEditEcho.reset()
          board.textDidChange(nil)
          for digit in "64426" { board.handleCharacter(String(digit)) }
          try await waitForNineKeyRefresh(board)
          board.flushDeferredInputSnapshot()
          board.showCandidatePanel()
          let full = try XCTUnwrap(board.candidatePanelSnapshot)
          let firstPage = Set(board.visibleCandidateIdentities.compactMap { $0?.index })
          let firstPageScenario = scenario == "firstPage"
          let index = try XCTUnwrap(full.entries.firstIndex { row in
            row.source == 0 && row.text.filter { $0.unicodeScalars.first?.properties.isUnifiedIdeograph == true }.count >= 2
            && firstPage.contains(row.index) == firstPageScenario
          })
          let row = full.entries[index]
          XCTAssertEqual(board.session.isOnCurrentPage(generation: full.generation, globalIndex: row.index), firstPageScenario)
          board.showPanelGlossCard(at: index)
          let card = try XCTUnwrap(board.glossCard)
          XCTAssertEqual(board.glossCardTarget?.word, row.text)
          let menu = try XCTUnwrap(card.moreButton.menu)
          let edge = try XCTUnwrap(menu.children.compactMap { $0 as? UIMenu }.first { $0.title == "以词定字" })
          let title = last ? "只上屏末字" : "只上屏首字"
          let action = try XCTUnwrap(edge.children.compactMap { $0 as? UIAction }.first { $0.title.hasPrefix(title) })
          let han = row.text.filter { $0.unicodeScalars.first?.properties.isUnifiedIdeograph == true }
          let expected = board.chineseOutput(String(try XCTUnwrap(last ? han.last : han.first)), source: row.source)
          XCTAssertEqual(action.title, "\(title)「\(expected)」")
          if !firstPageScenario {
            XCTAssertFalse(menu.children.contains { $0.title == "优先显示" || $0.title == "固定排位" || $0.title == "删除词条" })
          }
          board.inlineMarkedText = ""
          var spacingBoundary = false
          var staleSpelling: String?
          switch scenario {
          case "beforeTap":
            doc.documentIdentifier = UUID(); doc.text = "B"
          case "credentialBeforeTap":
            doc.textContentType = .oneTimeCode
          case "unknownBeforeTap":
            doc.hidesDocumentIdentifier = true
          case "afterSpacingRead":
            doc.afterNextBeforeRead = {
              spacingBoundary = true
              doc.documentIdentifier = UUID(); doc.text = "B"
            }
          case "staleGeneration":
            board.handleCharacter("2")
            try await waitForNineKeyRefresh(board)
            board.flushDeferredInputSnapshot()
            staleSpelling = board.currentNineKeyPreedit
            XCTAssertNotEqual(board.visibleInputGeneration, full.generation)
          default: break
          }
          action.performWithSender(nil, target: nil)
          let detail = "\(style.rawValue)/\(scenario)/\(last)"
          let shouldWrite = firstPageScenario || scenario == "same"
          XCTAssertEqual(doc.insertionTimes.count, shouldWrite ? 1 : 0, detail)
          if shouldWrite {
            XCTAssertEqual(doc.text.filter { !$0.isWhitespace }, "A" + expected, detail)
            XCTAssertTrue(board.currentNineKeyPreedit.isEmpty, detail)
          } else {
            XCTAssertEqual(doc.text, scenario == "beforeTap" || scenario == "afterSpacingRead" ? "B" : "A", detail)
          }
          if scenario == "afterSpacingRead" { XCTAssertTrue(spacingBoundary, detail) }
          if let staleSpelling { XCTAssertEqual(board.currentNineKeyPreedit, staleSpelling, detail) }
          trace.append(["layout": style.rawValue, "scenario": scenario, "last": last, "rank": row.index,
                        "word": row.text, "writes": doc.insertionTimes.count, "spacingBoundary": spacingBoundary])
          doc.afterNextBeforeRead = nil
          doc.afterNextUnmark = nil
        }
      }
    }
    XCTAssertEqual(trace.count, 28)
    let attachment = XCTAttachment(data: try JSONSerialization.data(withJSONObject: trace), uniformTypeIdentifier: "public.json")
    attachment.name = "expanded-word-edge-off-page-editor.json"
    attachment.lifetime = .keepAlways
    add(attachment)
  }

  func testGlossMoreMenuWordEdgeChecksTheOriginalEditorAfterFocusAndSpacingReads() async throws {
    let previous = InputSchemePreference.scheme
    let key = TouchKeyLayoutStyle.nineKeyDocumentKey
    let stored = MetasequoiaInputSessionBridge.loadSharedPreferences()?[key]
    let mirror = TouchKeyLayoutStyle.mirrored
    let autoSpacing = KeyboardLayoutPreference.autoSpaceCjkLatin
    let online = CandidateTranslationPreference.onlineEnabled
    let primary = CandidateTranslationPreference.primaryIndex
    let priorWordCharacter = MetasequoiaInputSessionBridge.loadSharedPreferences()?["word_character"]
    XCTAssertTrue(MetasequoiaInputSessionBridge.updateSharedPreferences {
      let keys = (priorWordCharacter as? [String: Any])?["keys"] as? String ?? "brackets"
      $0["word_character"] = ["enabled": true, "keys": keys]
    })
    defer {
      InputSchemePreference.scheme = previous
      _ = MetasequoiaInputSessionBridge.updateSharedPreferences { $0[key] = stored; $0["word_character"] = priorWordCharacter }
      TouchKeyLayoutStyle.mirrored = mirror
      KeyboardLayoutPreference.autoSpaceCjkLatin = autoSpacing
      CandidateTranslationPreference.onlineEnabled = online
      CandidateTranslationPreference.primaryIndex = primary
    }
    setCandidateGloss(true)
    CandidateTranslationPreference.onlineEnabled = false
    CandidateTranslationPreference.primaryIndex = 0
    KeyboardLayoutPreference.autoSpaceCjkLatin = true
    let doc = BoundaryDocument()
    try attachBoundaryDocument(doc)
    var rows = [[String: Any]]()
    for style: TouchNineKeyStyle in [.standard, .iosNative] {
      XCTAssertTrue(MetasequoiaInputSessionBridge.updateSharedPreferences { $0[key] = style.rawValue })
      TouchKeyLayoutStyle.mirrored = TouchKeyLayoutStyle(nineKey: style)
      let keyboard = controller(.nineKey)
      defer { keyboard.viewWillDisappear(false); keyboard.viewDidDisappear(false) }
      if !keyboard.isChineseMode { keyboard.toggleInputMode(rememberChoice: false) }
      try keyboard.session.resumeDictionarySession()
      _ = keyboard.session.setLearningEnabled(false)
      _ = keyboard.session.setPrivateSession(true)
      keyboard.asynchronousInputEnabled = true
      keyboard.candidateTransitionStyle = .none
      CandidateTranslationPreference.onlineEnabled = false
      CandidateTranslationPreference.primaryIndex = 0
      KeyboardLayoutPreference.autoSpaceCjkLatin = true
      XCTAssertEqual(keyboard.activeKeyLayoutStyle.nineKey, style)
      for surface in ["strip", "panel"] {
        for takeLast in [false, true] {
          for scenario in ["same", "beforeTap", "credentialBeforeTap", "unknownBeforeTap", "afterSpacingRead",
                           "credentialAfterSpacingRead"] {
            keyboard.closeKeyboardPicker(animateCandidatePanel: false)
            keyboard.render(keyboard.discardComposition())
            doc.documentIdentifier = UUID()
            doc.text = "A"
            doc.textContentType = nil
            doc.hidesDocumentIdentifier = false
            doc.insertionTimes.removeAll(keepingCapacity: true)
            doc.afterNextBeforeRead = nil
            doc.afterNextUnmark = nil
            keyboard.ownEditEcho.reset()
            keyboard.textDidChange(nil)
            for digit in "64426" { keyboard.handleCharacter(String(digit)) }
            try await waitForNineKeyRefresh(keyboard)
            keyboard.flushDeferredInputSnapshot()
            XCTAssertFalse(keyboard.visiblePreedit.isEmpty)
            XCTAssertFalse(keyboard.visibleCandidates.isEmpty)
            func hasTwoHan(_ word: String) -> Bool {
              word.filter { $0.unicodeScalars.first?.properties.isUnifiedIdeograph == true }.count >= 2
            }
            if surface == "strip" {
              keyboard.visibleCandidateGlosses = Array(repeating: "hello", count: keyboard.visibleCandidates.count)
              let index = try XCTUnwrap(keyboard.visibleCandidates.prefix(keyboard.candidatePageSize).firstIndex(where: hasTwoHan))
              XCTAssertTrue(keyboard.showGlossCard(at: index))
            } else {
              keyboard.showCandidatePanel()
              XCTAssertNotNil(keyboard.candidatePanel)
              let panel = try XCTUnwrap(keyboard.candidatePanelSnapshot)
              let candidates = panel.entries.map { entry in
                CandidatePanelSnapshot.Entry(text: entry.text, code: entry.code, translation: "hello",
                  annotation: entry.annotation, source: entry.source, fixedPosition: entry.fixedPosition,
                  index: entry.index, highlighted: entry.highlighted, confidentCorrection: entry.confidentCorrection)
              }
              keyboard.candidatePanelSnapshot = CandidatePanelSnapshot(generation: panel.generation, preedit: panel.preedit, entries: candidates)
              let index = try XCTUnwrap(candidates.firstIndex(where: { hasTwoHan($0.text) }))
              keyboard.showPanelGlossCard(at: index)
            }
            let card = try XCTUnwrap(keyboard.glossCard)
            XCTAssertEqual(card.content.primaryTranslation, "hello")
            let menu = try XCTUnwrap(card.moreButton.menu)
            let edgeMenu = try XCTUnwrap(menu.children.compactMap { $0 as? UIMenu }.first { $0.title == "以词定字" })
            let prefix = takeLast ? "只上屏末字" : "只上屏首字"
            let edge = try XCTUnwrap(edgeMenu.children.compactMap { $0 as? UIAction }.first { $0.title.hasPrefix(prefix) })
            let target = try XCTUnwrap(keyboard.glossCardTarget)
            let hans = target.word.filter { $0.unicodeScalars.first?.properties.isUnifiedIdeograph == true }
            let letter = try XCTUnwrap(takeLast ? hans.last : hans.first)
            let presented = keyboard.chineseOutput(String(letter), source: target.source)
            XCTAssertEqual(edge.title, "\(prefix)「\(presented)」")
            keyboard.inlineMarkedText = ""

            let switchEditor = { doc.documentIdentifier = UUID(); doc.text = "B" }
            switch scenario {
            case "beforeTap": switchEditor()
            case "credentialBeforeTap": doc.textContentType = .oneTimeCode
            case "unknownBeforeTap": doc.hidesDocumentIdentifier = true
            case "afterSpacingRead": doc.afterNextBeforeRead = switchEditor
            case "credentialAfterSpacingRead": doc.afterNextBeforeRead = { doc.textContentType = .oneTimeCode }
            default: break
            }
            edge.performWithSender(nil, target: nil)
            let detail = "\(style.rawValue) \(surface) \(scenario)"
            let shouldWrite = scenario == "same"
            let switched = ["beforeTap", "afterSpacingRead"].contains(scenario)
            XCTAssertEqual(doc.text, shouldWrite ? "A \(presented)" : (switched ? "B" : "A"), detail)
            XCTAssertEqual(doc.insertionTimes.count, shouldWrite ? 1 : 0, detail)
            XCTAssertNil(keyboard.glossCard, detail)
            edge.performWithSender(nil, target: nil)
            XCTAssertEqual(doc.insertionTimes.count, shouldWrite ? 1 : 0, detail)
            rows.append(["layout":style.rawValue,"surface":surface,"scenario":scenario,"last":takeLast,"writes":doc.insertionTimes.count])
            keyboard.inlineMarkedText = ""
            doc.afterNextBeforeRead = nil
            doc.afterNextUnmark = nil
          }
        }
      }
    }
    XCTAssertEqual(rows.count, 48)
    let trace = XCTAttachment(data: try JSONSerialization.data(withJSONObject: rows), uniformTypeIdentifier: "public.json")
    trace.name = "gloss-more-menu-word-edge-editor.json"
    trace.lifetime = .keepAlways
    add(trace)
  }


  func testGlossMoreMenuTranslationChecksTheOriginalEditorAfterFocusAndSpacingReads() async throws {
    let previous = InputSchemePreference.scheme
    let key = TouchKeyLayoutStyle.nineKeyDocumentKey
    let stored = MetasequoiaInputSessionBridge.loadSharedPreferences()?[key]
    let mirror = TouchKeyLayoutStyle.mirrored
    let autoSpacing = KeyboardLayoutPreference.autoSpaceCjkLatin
    let online = CandidateTranslationPreference.onlineEnabled
    let primary = CandidateTranslationPreference.primaryIndex
    defer {
      InputSchemePreference.scheme = previous
      _ = MetasequoiaInputSessionBridge.updateSharedPreferences { $0[key] = stored }
      TouchKeyLayoutStyle.mirrored = mirror
      KeyboardLayoutPreference.autoSpaceCjkLatin = autoSpacing
      CandidateTranslationPreference.onlineEnabled = online
      CandidateTranslationPreference.primaryIndex = primary
    }
    setCandidateGloss(true)
    CandidateTranslationPreference.onlineEnabled = false
    CandidateTranslationPreference.primaryIndex = 0
    KeyboardLayoutPreference.autoSpaceCjkLatin = true
    let doc = BoundaryDocument()
    try attachBoundaryDocument(doc)
    var rows = [[String: Any]]()
    for style: TouchNineKeyStyle in [.standard, .iosNative] {
      XCTAssertTrue(MetasequoiaInputSessionBridge.updateSharedPreferences { $0[key] = style.rawValue })
      TouchKeyLayoutStyle.mirrored = TouchKeyLayoutStyle(nineKey: style)
      let keyboard = controller(.nineKey)
      defer { keyboard.viewWillDisappear(false); keyboard.viewDidDisappear(false) }
      if !keyboard.isChineseMode { keyboard.toggleInputMode(rememberChoice: false) }
      try keyboard.session.resumeDictionarySession()
      _ = keyboard.session.setLearningEnabled(false)
      _ = keyboard.session.setPrivateSession(true)
      keyboard.asynchronousInputEnabled = true
      keyboard.candidateTransitionStyle = .none
      CandidateTranslationPreference.onlineEnabled = false
      CandidateTranslationPreference.primaryIndex = 0
      KeyboardLayoutPreference.autoSpaceCjkLatin = true
      XCTAssertEqual(keyboard.activeKeyLayoutStyle.nineKey, style)
      for surface in ["strip", "panel"] {
        for scenario in ["same", "beforeTap", "credentialBeforeTap", "unknownBeforeTap", "afterSpacingRead",
                         "credentialAfterSpacingRead", "afterUnmark"] {
          keyboard.closeKeyboardPicker(animateCandidatePanel: false)
          keyboard.render(keyboard.discardComposition())
          doc.documentIdentifier = UUID()
          doc.text = "甲"
          doc.textContentType = nil
          doc.hidesDocumentIdentifier = false
          doc.insertionTimes.removeAll(keepingCapacity: true)
          doc.afterNextBeforeRead = nil
          doc.afterNextUnmark = nil
          keyboard.ownEditEcho.reset()
          keyboard.textDidChange(nil)
          for digit in "64426" { keyboard.handleCharacter(String(digit)) }
          try await waitForNineKeyRefresh(keyboard)
          keyboard.flushDeferredInputSnapshot()
          XCTAssertFalse(keyboard.visiblePreedit.isEmpty)
          XCTAssertFalse(keyboard.visibleCandidates.isEmpty)
          if surface == "strip" {
            keyboard.visibleCandidateGlosses = Array(repeating: "hello", count: keyboard.visibleCandidates.count)
            XCTAssertTrue(keyboard.showGlossCard(at: 0))
          } else {
            keyboard.showCandidatePanel()
            XCTAssertNotNil(keyboard.candidatePanel)
            let panel = try XCTUnwrap(keyboard.candidatePanelSnapshot)
            let candidates = panel.entries.map { entry in
              CandidatePanelSnapshot.Entry(text: entry.text, code: entry.code, translation: "hello",
                annotation: entry.annotation, source: entry.source, fixedPosition: entry.fixedPosition,
                index: entry.index, highlighted: entry.highlighted, confidentCorrection: entry.confidentCorrection)
            }
            keyboard.candidatePanelSnapshot = CandidatePanelSnapshot(generation: panel.generation, preedit: panel.preedit, entries: candidates)
            keyboard.showPanelGlossCard(at: 0)
          }
          let card = try XCTUnwrap(keyboard.glossCard)
          XCTAssertEqual(card.content.primaryTranslation, "hello")
          let menu = try XCTUnwrap(card.moreButton.menu)
          let translationAction = try XCTUnwrap(menu.children.compactMap { $0 as? UIAction }.first { $0.title == "hello" })
          let switchEditor = { doc.documentIdentifier = UUID(); doc.text = "乙" }
          switch scenario {
          case "beforeTap": switchEditor()
          case "credentialBeforeTap": doc.textContentType = .oneTimeCode
          case "unknownBeforeTap": doc.hidesDocumentIdentifier = true
          case "afterSpacingRead": doc.afterNextBeforeRead = switchEditor
          case "credentialAfterSpacingRead": doc.afterNextBeforeRead = { doc.textContentType = .oneTimeCode }
          case "afterUnmark":
            keyboard.inlineMarkedText = "ni"
            doc.afterNextUnmark = switchEditor
          default: break
          }
          translationAction.performWithSender(nil, target: nil)
          let detail = "\(style.rawValue) \(surface) \(scenario)"
          let shouldWrite = scenario == "same"
          let switched = ["beforeTap", "afterSpacingRead", "afterUnmark"].contains(scenario)
          XCTAssertEqual(doc.text, shouldWrite ? "甲 hello" : (switched ? "乙" : "甲"), detail)
          XCTAssertEqual(doc.insertionTimes.count, shouldWrite ? 1 : 0, detail)
          XCTAssertNil(keyboard.glossCard, detail)
          translationAction.performWithSender(nil, target: nil)
          XCTAssertEqual(doc.insertionTimes.count, shouldWrite ? 1 : 0, detail)
          rows.append(["layout":style.rawValue,"surface":surface,"scenario":scenario,"writes":doc.insertionTimes.count])
          keyboard.inlineMarkedText = ""
          doc.afterNextBeforeRead = nil
          doc.afterNextUnmark = nil
        }
      }
    }
    XCTAssertEqual(rows.count, 28)
    let trace = XCTAttachment(data: try JSONSerialization.data(withJSONObject: rows), uniformTypeIdentifier: "public.json")
    trace.name = "gloss-more-menu-translation-editor.json"
    trace.lifetime = .keepAlways
    add(trace)
  }

  func testGlossMoreMenuRefreshCannotAnchorOldCardToNewEditor() async throws {
    let previous = InputSchemePreference.scheme
    let key = TouchKeyLayoutStyle.nineKeyDocumentKey
    let stored = MetasequoiaInputSessionBridge.loadSharedPreferences()?[key]
    let mirror = TouchKeyLayoutStyle.mirrored
    let autoSpacing = KeyboardLayoutPreference.autoSpaceCjkLatin
    let online = CandidateTranslationPreference.onlineEnabled
    let primary = CandidateTranslationPreference.primaryIndex
    defer {
      InputSchemePreference.scheme = previous
      _ = MetasequoiaInputSessionBridge.updateSharedPreferences { $0[key] = stored }
      TouchKeyLayoutStyle.mirrored = mirror
      KeyboardLayoutPreference.autoSpaceCjkLatin = autoSpacing
      CandidateTranslationPreference.onlineEnabled = online
      CandidateTranslationPreference.primaryIndex = primary
    }
    setCandidateGloss(true)
    CandidateTranslationPreference.onlineEnabled = false
    CandidateTranslationPreference.primaryIndex = 0
    KeyboardLayoutPreference.autoSpaceCjkLatin = true
    let doc = BoundaryDocument()
    try attachBoundaryDocument(doc)
    var rows = [[String: Any]]()
    for style: TouchNineKeyStyle in [.standard, .iosNative] {
      XCTAssertTrue(MetasequoiaInputSessionBridge.updateSharedPreferences { $0[key] = style.rawValue })
      TouchKeyLayoutStyle.mirrored = TouchKeyLayoutStyle(nineKey: style)
      let keyboard = controller(.nineKey)
      defer { keyboard.viewWillDisappear(false); keyboard.viewDidDisappear(false) }
      if !keyboard.isChineseMode { keyboard.toggleInputMode(rememberChoice: false) }
      try keyboard.session.resumeDictionarySession()
      _ = keyboard.session.setLearningEnabled(false)
      _ = keyboard.session.setPrivateSession(true)
      keyboard.asynchronousInputEnabled = true
      keyboard.candidateTransitionStyle = .none
      CandidateTranslationPreference.onlineEnabled = false
      CandidateTranslationPreference.primaryIndex = 0
      KeyboardLayoutPreference.autoSpaceCjkLatin = true
      XCTAssertEqual(keyboard.activeKeyLayoutStyle.nineKey, style)
      for surface in ["strip", "panel"] {
        for scenario in ["same", "focusChanged", "credential", "unknown"] {
          keyboard.closeKeyboardPicker(animateCandidatePanel: false)
          keyboard.render(keyboard.discardComposition())
          doc.documentIdentifier = UUID()
          doc.text = "甲"
          doc.textContentType = nil
          doc.hidesDocumentIdentifier = false
          doc.insertionTimes.removeAll(keepingCapacity: true)
          doc.afterNextBeforeRead = nil
          doc.afterNextUnmark = nil
          keyboard.ownEditEcho.reset()
          keyboard.textDidChange(nil)
          for digit in "64426" { keyboard.handleCharacter(String(digit)) }
          try await waitForNineKeyRefresh(keyboard)
          keyboard.flushDeferredInputSnapshot()
          XCTAssertFalse(keyboard.visiblePreedit.isEmpty)
          XCTAssertFalse(keyboard.visibleCandidates.isEmpty)
          if surface == "strip" {
            keyboard.visibleCandidateGlosses = Array(repeating: "hello", count: keyboard.visibleCandidates.count)
            XCTAssertTrue(keyboard.showGlossCard(at: 0))
          } else {
            keyboard.showCandidatePanel()
            XCTAssertNotNil(keyboard.candidatePanel)
            let panel = try XCTUnwrap(keyboard.candidatePanelSnapshot)
            let candidates = panel.entries.map { entry in
              CandidatePanelSnapshot.Entry(text: entry.text, code: entry.code, translation: "hello",
                annotation: entry.annotation, source: entry.source, fixedPosition: entry.fixedPosition,
                index: entry.index, highlighted: entry.highlighted, confidentCorrection: entry.confidentCorrection)
            }
            keyboard.candidatePanelSnapshot = CandidatePanelSnapshot(generation: panel.generation, preedit: panel.preedit, entries: candidates)
            keyboard.showPanelGlossCard(at: 0)
          }
          XCTAssertEqual(keyboard.glossCard?.content.primaryTranslation, "hello")
          let panelSnapshot = surface == "panel" ? keyboard.candidatePanelSnapshot : nil
          switch scenario {
          case "focusChanged":
            doc.documentIdentifier = UUID()
            doc.text = "乙"
          case "credential": doc.textContentType = .oneTimeCode
          case "unknown": doc.hidesDocumentIdentifier = true
          default: break
          }
          // Simulate a same-composition glossary repaint arriving before UIKit's focus callback.
          keyboard.refreshGlossCard(panelSnapshot: panelSnapshot)
          let shouldWrite = scenario == "same"
          let stillOpen = keyboard.glossCard != nil
          let detail = "\(style.rawValue) \(surface) \(scenario)"
          XCTAssertEqual(stillOpen, shouldWrite, detail)
          if let card = keyboard.glossCard {
            let menu = try XCTUnwrap(card.moreButton.menu)
            let translationAction = try XCTUnwrap(menu.children.compactMap { $0 as? UIAction }.first { $0.title == "hello" })
            translationAction.performWithSender(nil, target: nil)
          }
          XCTAssertEqual(doc.text, shouldWrite ? "甲 hello" : (scenario == "focusChanged" ? "乙" : "甲"), detail)
          XCTAssertEqual(doc.insertionTimes.count, shouldWrite ? 1 : 0, detail)
          rows.append(["layout":style.rawValue,"surface":surface,"scenario":scenario,"open":stillOpen,"writes":doc.insertionTimes.count])
          keyboard.inlineMarkedText = ""
          doc.afterNextBeforeRead = nil
          doc.afterNextUnmark = nil
        }
      }
    }
    XCTAssertEqual(rows.count, 16)
    let trace = XCTAttachment(data: try JSONSerialization.data(withJSONObject: rows), uniformTypeIdentifier: "public.json")
    trace.name = "gloss-more-menu-refresh-editor.json"
    trace.lifetime = .keepAlways
    add(trace)
  }

  func testTextEditPasteChecksTheEditorAfterClipboardAndSpacingReads() async throws {
    let previous = InputSchemePreference.scheme
    let key = TouchKeyLayoutStyle.nineKeyDocumentKey
    let stored = MetasequoiaInputSessionBridge.loadSharedPreferences()?[key]
    let mirror = TouchKeyLayoutStyle.mirrored
    let autoSpacing = KeyboardLayoutPreference.autoSpaceCjkLatin
    defer {
      InputSchemePreference.scheme = previous
      _ = MetasequoiaInputSessionBridge.updateSharedPreferences { $0[key] = stored }
      TouchKeyLayoutStyle.mirrored = mirror
      KeyboardLayoutPreference.autoSpaceCjkLatin = autoSpacing
    }
    let doc = BoundaryDocument()
    try attachBoundaryDocument(doc)
    var rows = [[String: Any]]()
    for style: TouchNineKeyStyle in [.standard, .iosNative] {
      XCTAssertTrue(MetasequoiaInputSessionBridge.updateSharedPreferences { $0[key] = style.rawValue })
      TouchKeyLayoutStyle.mirrored = TouchKeyLayoutStyle(nineKey: style)
      let keyboard = controller(.nineKey)
      defer { keyboard.viewWillDisappear(false); keyboard.viewDidDisappear(false) }
      XCTAssertEqual(keyboard.activeKeyLayoutStyle.nineKey, style)
      for _ in 0..<2 {
        for scenario in ["normal", "pangu", "sameCredential", "empty", "unknownBefore", "switchWhileReadingPaste",
                         "unknownWhileReadingPaste", "credentialWhileReadingPaste", "switchWhileSpacing",
                         "credentialWhileSpacing", "sameWithInlineMark", "switchWhileClearingInlineMark"] {
          keyboard.closeKeyboardPicker()
          doc.text = "甲"
          doc.documentIdentifier = UUID()
          doc.hidesDocumentIdentifier = scenario == "unknownBefore"
          doc.textContentType = scenario == "sameCredential" ? .oneTimeCode : nil
          doc.insertionTimes.removeAll(keepingCapacity: true)
          doc.afterNextBeforeRead = nil
          doc.afterNextUnmark = nil
          KeyboardLayoutPreference.autoSpaceCjkLatin = ["pangu", "switchWhileSpacing", "credentialWhileSpacing"].contains(scenario)
          var pasteReads = 0
          let moveToNewField = { doc.documentIdentifier = UUID(); doc.text = "乙" }
          keyboard.showTextEditPanel(readPasteboardText: {
            pasteReads += 1
            switch scenario {
            case "switchWhileReadingPaste": moveToNewField()
            case "unknownWhileReadingPaste": doc.hidesDocumentIdentifier = true
            case "credentialWhileReadingPaste": doc.textContentType = .oneTimeCode
            case "switchWhileSpacing": doc.afterNextBeforeRead = moveToNewField
            case "credentialWhileSpacing": doc.afterNextBeforeRead = { doc.textContentType = .oneTimeCode }
            case "switchWhileClearingInlineMark": doc.afterNextUnmark = moveToNewField
            default: break
            }
            return scenario == "empty" ? "" : "App"
          })
          if ["sameWithInlineMark", "switchWhileClearingInlineMark"].contains(scenario) {
            keyboard.inlineMarkedText = "ni"
          }
          let panel = try XCTUnwrap(keyboard.textEditPanel)
          let button = try XCTUnwrap(descendants(panel).first { $0.accessibilityIdentifier == "textEditPaste" } as? UIButton)
          button.sendActions(for: .primaryActionTriggered)
          let detail = "\(style.rawValue) \(scenario)"
          let safe = ["normal", "pangu", "sameCredential", "sameWithInlineMark"].contains(scenario)
          let switches = ["switchWhileReadingPaste", "switchWhileSpacing", "switchWhileClearingInlineMark"].contains(scenario)
          let expected = safe ? (scenario == "pangu" ? "甲 App" : "甲App") : (switches ? "乙" : "甲")
          XCTAssertEqual(doc.text, expected, detail)
          XCTAssertEqual(doc.insertionTimes.count, safe ? 1 : 0, detail)
          XCTAssertEqual(pasteReads, scenario == "unknownBefore" ? 0 : 1, detail)
          rows.append(["layout":style.rawValue,"scenario":scenario,"writes":doc.insertionTimes.count,"pasteReads":pasteReads])
          keyboard.inlineMarkedText = ""
          doc.afterNextBeforeRead = nil
          doc.afterNextUnmark = nil
        }
      }
    }
    XCTAssertEqual(rows.count, 48)
    let trace = XCTAttachment(data: try JSONSerialization.data(withJSONObject: rows), uniformTypeIdentifier: "public.json")
    trace.name = "text-edit-paste-origin.json"
    trace.lifetime = .keepAlways
    add(trace)
  }

  func testTextEditorRepeatNeverCarriesAHoldToAnotherField() async throws {
    let old = InputSchemePreference.scheme
    let layoutKey = TouchKeyLayoutStyle.nineKeyDocumentKey
    let stored = MetasequoiaInputSessionBridge.loadSharedPreferences()?[layoutKey]
    let mirrored = TouchKeyLayoutStyle.mirrored
    defer {
      InputSchemePreference.scheme = old
      _ = MetasequoiaInputSessionBridge.updateSharedPreferences { $0[layoutKey] = stored }
      TouchKeyLayoutStyle.mirrored = mirrored
    }
    let doc = BoundaryDocument()
    try attachBoundaryDocument(doc)
    for style: TouchNineKeyStyle in [.standard, .iosNative] {
      XCTAssertTrue(MetasequoiaInputSessionBridge.updateSharedPreferences { $0[layoutKey] = style.rawValue })
      TouchKeyLayoutStyle.mirrored = TouchKeyLayoutStyle(nineKey: style)
      let keyboard = self.controller(.nineKey)
      defer { keyboard.viewWillDisappear(false); keyboard.viewDidDisappear(false) }
      if !keyboard.isChineseMode { keyboard.toggleInputMode(rememberChoice: false) }
      try keyboard.session.resumeDictionarySession()
      XCTAssertEqual(keyboard.activeKeyLayoutStyle.nineKey, style)
      for id in ["textEditLeft", "textEditBackspace"] {
        let deleting = id == "textEditBackspace"
        for scenario in ["same", "switch", "OTP", "unknown", "switch after repeat started"] {
          keyboard.closeKeyboardPicker()
          doc.documentIdentifier = UUID()
          doc.text = "abcdefghij"
          doc.textContentType = nil
          doc.hidesDocumentIdentifier = false
          doc.cursorOffsets.removeAll(keepingCapacity: true)
          doc.insertionTimes.removeAll(keepingCapacity: true)
          keyboard.textDidChange(nil)
          keyboard.showTextEditPanel()
          let panel = try XCTUnwrap(keyboard.textEditPanel)
          let button = try XCTUnwrap(descendants(panel).first { $0.accessibilityIdentifier == id } as? UIButton)
          button.sendActions(for: .touchDown)
          defer { button.sendActions(for: .touchUpInside) }
          XCTAssertEqual(doc.text, deleting ? "abcdefghi" : "abcdefghij", "the deliberately pressed first action still works")
          XCTAssertEqual(doc.cursorOffsets.count, deleting ? 0 : 1)
          let changeLate = scenario == "switch after repeat started"
          if changeLate {
            try await Task.sleep(nanoseconds: 575_000_000)
            XCTAssertTrue(deleting ? doc.text.count < 9 : doc.cursorOffsets.count > 1)
          }
          if scenario == "switch" || changeLate {
            doc.documentIdentifier = UUID()
            doc.text = "uvwxyzabcd"
            doc.cursorOffsets.removeAll(keepingCapacity: true)
          } else if scenario == "OTP" { doc.textContentType = .oneTimeCode }
          else if scenario == "unknown" { doc.hidesDocumentIdentifier = true }
          let before = doc.text
          let movesBefore = doc.cursorOffsets.count
          try await Task.sleep(nanoseconds: changeLate ? 250_000_000 : 575_000_000)
          let repeatShouldWork = scenario == "same"
          let actual = deleting ? before.count - doc.text.count : doc.cursorOffsets.count - movesBefore
          let message = "\(style.rawValue) \(id) \(scenario)"
          if repeatShouldWork { XCTAssertGreaterThan(actual, 0, message) }
          else { XCTAssertEqual(actual, 0, message) }
          if !deleting { XCTAssertEqual(doc.text, before, message) }
          XCTAssertTrue(doc.insertionTimes.isEmpty, message)
        }
      }
    }
  }

  func testTextEditorClosingItsPanelStopsRetainedTimerWithoutATouchRelease() async throws {
    let old = InputSchemePreference.scheme
    let layoutKey = TouchKeyLayoutStyle.nineKeyDocumentKey
    let stored = MetasequoiaInputSessionBridge.loadSharedPreferences()?[layoutKey]
    let mirrored = TouchKeyLayoutStyle.mirrored
    defer {
      InputSchemePreference.scheme = old
      _ = MetasequoiaInputSessionBridge.updateSharedPreferences { $0[layoutKey] = stored }
      TouchKeyLayoutStyle.mirrored = mirrored
    }
    let doc = BoundaryDocument()
    try attachBoundaryDocument(doc)
    for style: TouchNineKeyStyle in [.standard, .iosNative] {
      XCTAssertTrue(MetasequoiaInputSessionBridge.updateSharedPreferences { $0[layoutKey] = style.rawValue })
      TouchKeyLayoutStyle.mirrored = TouchKeyLayoutStyle(nineKey: style)
      let keyboard = self.controller(.nineKey)
      defer { keyboard.viewWillDisappear(false); keyboard.viewDidDisappear(false) }
      if !keyboard.isChineseMode { keyboard.toggleInputMode(rememberChoice: false) }
      try keyboard.session.resumeDictionarySession()
      for id in ["textEditBackspace", "textEditLeft"] {
        let deleting = id == "textEditBackspace"
        for scenario in ["stays open", "closes before repeat", "closes after repeat"] {
          keyboard.closeKeyboardPicker()
          doc.documentIdentifier = UUID()
          doc.text = "abcdefghijklmnop"
          doc.textContentType = nil
          doc.hidesDocumentIdentifier = false
          doc.cursorOffsets.removeAll(keepingCapacity: true)
          doc.insertionTimes.removeAll(keepingCapacity: true)
          keyboard.textDidChange(nil)
          keyboard.showTextEditPanel()
          let retained = try XCTUnwrap(keyboard.textEditPanel)
          let button = try XCTUnwrap(descendants(retained).first { $0.accessibilityIdentifier == id } as? UIButton)
          button.sendActions(for: .touchDown)
          defer { button.sendActions(for: .touchUpInside) }
          XCTAssertEqual(doc.text.count, deleting ? 15 : 16)
          XCTAssertEqual(doc.cursorOffsets.count, deleting ? 0 : 1)
          if scenario == "closes after repeat" {
            try await Task.sleep(nanoseconds: 550_000_000)
            XCTAssertTrue(deleting ? doc.text.count < 15 : doc.cursorOffsets.count > 1)
          }
          if scenario != "stays open" {
            keyboard.closeKeyboardPicker()
            XCTAssertNil(retained.superview)
            XCTAssertNil(keyboard.textEditPanel)
          }
          let before = doc.text.count
          let movements = doc.cursorOffsets.count
          try await Task.sleep(nanoseconds: scenario == "closes after repeat" ? 240_000_000 : 560_000_000)
          let actual = deleting ? before - doc.text.count : doc.cursorOffsets.count - movements
          let context = "\(style.rawValue) \(id) \(scenario)"
          if scenario == "stays open" { XCTAssertGreaterThan(actual, 0, context) }
          else { XCTAssertEqual(actual, 0, context) }
          XCTAssertTrue(doc.insertionTimes.isEmpty, context)
          withExtendedLifetime(retained) {}
        }
      }
    }
  }

  func testAsyncNineKeyBurstCosts() async throws {
    let previous = InputSchemePreference.scheme
    let previousGloss = CandidateGlossPreference.enabled
    defer {
      InputSchemePreference.scheme = previous
      CandidateGlossPreference.enabled = previousGloss
    }
    setCandidateGloss(true)
    let controller = self.controller(.nineKey)
    controller.asynchronousInputEnabled = true
    defer { controller.viewWillDisappear(false) }
    let buttons = Dictionary(uniqueKeysWithValues: try "23456789".map { digit in
      (digit, try XCTUnwrap(descendants(controller.view).first {
        $0.accessibilityIdentifier == "nineKey\(digit)"
      } as? UIButton))
    })
    let space = try key("空格", in: controller)
    let enter = try XCTUnwrap(descendants(controller.view).first {
      $0.accessibilityIdentifier == "returnKey"
    })
    let sequences = ["64426", "94664486", "7487832", "5468426842674436426"]
    for interval in [0.0, 0.04, 0.07] {
      var enqueueSamples: [Double] = []
      var settledSamples: [Double] = []
      var finalKeySamples: [Double] = []
      var lateSamples: [Double] = []
      for _ in 0..<3 {
        for digits in sequences {
          let started = CACurrentMediaTime()
          var finalKeyStarted = started
          for (index, digit) in digits.enumerated() {
            let scheduled = started + Double(index) * interval
            let remaining = scheduled - CACurrentMediaTime()
            if remaining > 0 {
              try await Task.sleep(nanoseconds: UInt64(remaining * 1_000_000_000))
            }
            let enqueueStarted = CACurrentMediaTime()
            lateSamples.append(max(0, enqueueStarted - scheduled) * 1000)
            finalKeyStarted = enqueueStarted
            buttons[digit]?.sendActions(for: .primaryActionTriggered)
            enqueueSamples.append((CACurrentMediaTime() - enqueueStarted) * 1000)
          }
          // 等最后一个数字完成查询与绘制；首键把回车改成「确认」不代表整段完成。
          let deadline = CACurrentMediaTime() + 5
          while controller.hasPendingAsynchronousInput && CACurrentMediaTime() < deadline {
            try await Task.sleep(nanoseconds: 1_000_000)
          }
          guard !controller.hasPendingAsynchronousInput else {
            XCTFail("异步九键未完成最后一键的候选绘制")
            return
          }
          controller.view.layoutIfNeeded()
          let settled = CACurrentMediaTime()
          settledSamples.append((settled - started) * 1000)
          finalKeySamples.append((settled - finalKeyStarted) * 1000)
          XCTAssertEqual(enter.accessibilityLabel, "确认")
          for _ in 0..<64 where enter.accessibilityLabel == "确认" {
            space.sendActions(for: .primaryActionTriggered)
            controller.view.layoutIfNeeded()
          }
          XCTAssertNotEqual(enter.accessibilityLabel, "确认")
          // 让旧回调再走一轮，确认提交后不会重新恢复中间帧。
          await Task.yield()
          XCTAssertNotEqual(enter.accessibilityLabel, "确认")
        }
      }
      let cadence = Int(interval * 1000)
      report("nineKey-async-\(cadence)ms-enqueue", enqueueSamples)
      report("nineKey-async-\(cadence)ms-whole-sequence", settledSamples)
      report("nineKey-async-\(cadence)ms-final-key", finalKeySamples)
      report("nineKey-async-\(cadence)ms-schedule-lateness", lateSamples)
    }
  }

  /// 40 ms 的相同数字节奏，交替测有/无合成键心落点。只对比控制器入口到布局完成，不模拟硬件采样。
  func testNineKeyCenterTouchAndNoTouchLatency() async throws {
    let previous = InputSchemePreference.scheme
    let previousGloss = CandidateGlossPreference.enabled
    defer {
      InputSchemePreference.scheme = previous
      CandidateGlossPreference.enabled = previousGloss
    }
    setCandidateGloss(true)
    let sequences = ["64426", "94664486", "7487832", "5468426842674436426"]
    var callback: [Bool: [Double]] = [:]
    var finalKey: [Bool: [Double]] = [:]
    var lateness: [Bool: [Double]] = [:]
    var csv = ["mode,layout,block,metric,sample,ms"]

    for (block, touched) in [false, true, true, false].enumerated() {
      let controller = self.controller(.nineKey)
      defer { controller.viewWillDisappear(false); controller.viewDidDisappear(false) }
      if !controller.isChineseMode { controller.toggleInputMode(rememberChoice: false) }
      controller.asynchronousInputEnabled = true
      controller.adaptiveTouchOffsetEnabled = false
      _ = controller.session.setLearningEnabled(false)
      _ = controller.session.setPrivateSession(true)
      let area = try XCTUnwrap(controller.keyboardRoot as? KeyAreaStackView)
      let centers = Dictionary(uniqueKeysWithValues: try "23456789".map { digit in
        let key = try XCTUnwrap(controller.nineKeyTapDigitButton(for: String(digit)))
        let frame = KeyAreaStackView.layoutFrame(of: key, in: area)
        XCTAssertFalse(frame.isEmpty)
        return (digit, CGPoint(x: frame.midX, y: frame.midY))
      })
      if touched { _ = try XCTUnwrap(controller.registeredKeyGeometryID()) }

      var blockCallback: [Double] = []
      var blockFinal: [Double] = []
      var blockLateness: [Double] = []
      for round in 0...8 {
        for sequence in sequences {
          var lastKeyStart = CACurrentMediaTime()
          let start = lastKeyStart
          for (index, digit) in sequence.enumerated() {
            let scheduled = start + Double(index) * 0.04
            let remaining = scheduled - CACurrentMediaTime()
            if remaining > 0 { try await Task.sleep(nanoseconds: UInt64(remaining * 1_000_000_000)) }
            let point = touched ? try XCTUnwrap(centers[digit]) : nil
            let key = String(digit)
            lastKeyStart = CACurrentMediaTime()
            controller.handleCharacter(key, touchDown: point, isRealTouch: touched)
            let callbackMs = (CACurrentMediaTime() - lastKeyStart) * 1_000
            if round > 0 {
              blockCallback.append(callbackMs)
              blockLateness.append(max(0, lastKeyStart - scheduled) * 1_000)
            }
            if index == 0 {
              XCTAssertTrue(controller.hasPendingAsynchronousInput,
                "确认带落点、无落点都从主线程投递到会话线程")
            }
          }
          let deadline = CACurrentMediaTime() + 5
          while controller.hasPendingAsynchronousInput && CACurrentMediaTime() < deadline {
            try await Task.sleep(nanoseconds: 1_000_000)
          }
          guard !controller.hasPendingAsynchronousInput else {
            XCTFail("九键候选未完成")
            return
          }
          controller.view.layoutIfNeeded()
          if round > 0 { blockFinal.append((CACurrentMediaTime() - lastKeyStart) * 1_000) }
          XCTAssertEqual(controller.currentNineKeyPreedit, sequence, "整段组字不能漏键")
          XCTAssertFalse(controller.visibleCandidates.isEmpty, "必须真正产出候选")
          controller.render(controller.discardComposition())
          XCTAssertFalse(controller.hasComposition, "下一段需要从空组字开始")
        }
      }
      XCTAssertEqual(controller.touchCharacterCount, touched ? 9 * sequences.reduce(0) { $0 + $1.count } : 0)
      let mode = touched ? "touch" : "no-touch"
      let layout = controller.activeKeyLayoutStyle.nineKey.rawValue
      for (metric, values) in [("callback", blockCallback), ("final-key", blockFinal), ("schedule-lateness", blockLateness)] {
        for (sample, ms) in values.enumerated() {
          csv.append("\(mode),\(layout),\(block + 1),\(metric),\(sample + 1),\(ms)")
        }
      }
      report("nineKey-\(mode)-block\(block + 1)-final-key", blockFinal)
      callback[touched, default: []] += blockCallback
      finalKey[touched, default: []] += blockFinal
      lateness[touched, default: []] += blockLateness
    }
    for touched in [false, true] {
      let mode = touched ? "touch" : "no-touch"
      report("nineKey-\(mode)-40ms-callback", try XCTUnwrap(callback[touched]))
      report("nineKey-\(mode)-40ms-final-key", try XCTUnwrap(finalKey[touched]))
      report("nineKey-\(mode)-40ms-schedule-lateness", try XCTUnwrap(lateness[touched]))
    }
    let attachment = XCTAttachment(
      data: Data((csv.joined(separator: "\n") + "\n").utf8),
      uniformTypeIdentifier: "public.comma-separated-values-text")
    attachment.name = "nine-key-touch-latency.csv"
    attachment.lifetime = .keepAlways
    add(attachment)
  }

  /// 不等最后一键的候选，直接执行边界键；用内存文档对照同步组字。
  func testNineKeyImmediateBoundaryAfterBurst() async throws {
    let previousScheme = InputSchemePreference.scheme
    let previousGloss = CandidateGlossPreference.enabled
    let previousSyllable = TouchBackspaceSyllablePreference.isEnabled
    defer {
      InputSchemePreference.scheme = previousScheme
      CandidateGlossPreference.enabled = previousGloss
      TouchBackspaceSyllablePreference.isEnabled = previousSyllable
    }
    setCandidateGloss(true)
    TouchBackspaceSyllablePreference.isEnabled = false
    let doc = BoundaryDocument()
    try attachBoundaryDocument(doc)

    let controller = self.controller(.nineKey)
    defer { controller.viewWillDisappear(false); controller.viewDidDisappear(false) }
    if !controller.isChineseMode { controller.toggleInputMode(rememberChoice: false) }
    controller.adaptiveTouchOffsetEnabled = false
    _ = controller.session.setLearningEnabled(false)
    _ = controller.session.setPrivateSession(true)
    let actions = [("space", controller.handleSpace), ("backspace", controller.handleBackspace),
                   ("return", controller.handleReturn)]
    let sequences = ["64426", "94664486", "7487832", "5468426842674436426"]
    var samples: [String: [Double]] = [:]
    for (interval, gap) in [(0, 0), (20, 0), (40, 0), (40, 20), (40, 40)] {
      for repeatIndex in 0..<4 {
        for sequence in sequences {
          for (action, invoke) in actions {
            var reference: [String] = []
            for asynchronous in [false, true] {
              controller.render(controller.discardComposition())
              doc.text = "甲"
              controller.session.invalidateSurroundingContextCache()
              controller.asynchronousInputEnabled = asynchronous
              let start = CACurrentMediaTime()
              for (index, digit) in sequence.enumerated() {
                let remaining = start + Double(index * interval) / 1000 - CACurrentMediaTime()
                if asynchronous && remaining > 0 {
                  try await Task.sleep(nanoseconds: UInt64(remaining * 1_000_000_000))
                }
                controller.handleCharacter(String(digit), touchDown: nil, isRealTouch: false)
              }
              if asynchronous && gap > 0 {
                try await Task.sleep(nanoseconds: UInt64(gap * 1_000_000))
              }
              let pending = controller.hasPendingAsynchronousInput
              if asynchronous && interval == 0 { XCTAssertTrue(pending, "必须覆盖待处理分支") }
              let began = CACurrentMediaTime()
              invoke()
              let callbackMs = (CACurrentMediaTime() - began) * 1000
              controller.view.layoutIfNeeded()
              let layoutMs = (CACurrentMediaTime() - began) * 1000
              if repeatIndex > 0 {
                let mode = asynchronous ? (pending ? "pending" : "ready") : "sync"
                let group = "\(interval)ms-gap\(gap)-\(action)-\(mode)"
                samples["\(group)-callback", default: []].append(callbackMs)
                samples["\(group)-layout", default: []].append(layoutMs)
              }
              let readState = { [controller] in
                [doc.text, controller.currentNineKeyPreedit, controller.hasComposition ? "1" : "0"]
              }
              let detail = "\(action) \(interval)ms +\(gap)ms \(sequence)"
              if asynchronous {
                XCTAssertEqual(readState(), reference, detail)
                try await Task.sleep(nanoseconds: 1_000_000)
                XCTAssertFalse(controller.hasPendingAsynchronousInput, detail)
                XCTAssertEqual(readState(), reference, "旧回调不应覆盖结果：\(detail)")
              } else {
                reference = readState()
                if action == "backspace" {
                  XCTAssertEqual(doc.text, "甲", detail)
                  XCTAssertEqual(controller.currentNineKeyPreedit, String(sequence.dropLast()), detail)
                } else {
                  XCTAssertTrue(doc.text.hasPrefix("甲"), detail)
                  XCTAssertTrue(doc.text.count > 1, detail)
                  XCTAssertTrue(doc.text.dropFirst().contains { !$0.isWhitespace }, detail)
                }
              }
            }
          }
        }
      }
    }
    for label in samples.keys.sorted() { report("boundary-\(label)", samples[label, default: []]) }
  }

  /// 末位马上回删：旧按压即使回到同一文本也不能借用新身份；普通触发与特殊回退均对照显式交付。
  func testNineKeyDeleteAtPendingBoundaryKeepsGenerationAndGranularity() async throws {
    let previousScheme = InputSchemePreference.scheme
    let previousSyllable = TouchBackspaceSyllablePreference.isEnabled
    let previousGlideOnly = TouchBackspaceSyllablePreference.glideOnly
    defer {
      InputSchemePreference.scheme = previousScheme
      TouchBackspaceSyllablePreference.isEnabled = previousSyllable
      TouchBackspaceSyllablePreference.glideOnly = previousGlideOnly
    }
    let doc = BoundaryDocument()
    try attachBoundaryDocument(doc)
    let keyboard = controller(.nineKey)
    defer { keyboard.viewWillDisappear(false); keyboard.viewDidDisappear(false) }
    if !keyboard.isChineseMode { keyboard.toggleInputMode(rememberChoice: false) }
    _ = keyboard.session.setLearningEnabled(false)
    _ = keyboard.session.setPrivateSession(true)
    keyboard.asynchronousInputEnabled = true

    func reset(_ digits: String) async throws {
      keyboard.render(keyboard.discardComposition())
      doc.text = "甲"
      doc.insertionTimes.removeAll(keepingCapacity: true)
      keyboard.session.invalidateSurroundingContextCache()
      keyboard.syncSurroundingContext(explicitBeforeCursor: "甲")
      for digit in digits { keyboard.handleCharacter(String(digit)) }
      try await waitForNineKeyRefresh(keyboard)
    }

    for (prefix, pending, syllable, glideOnly) in [
      ("6442", "6", false, false), ("", "6", false, false), ("644", "26", false, false),
      ("6442", "6", true, false), ("6442", "6", true, true), ("6442'", "6", false, false),
    ] {
      TouchBackspaceSyllablePreference.isEnabled = syllable
      TouchBackspaceSyllablePreference.glideOnly = glideOnly
      try await reset(prefix)
      for digit in pending { keyboard.handleCharacter(String(digit)) }
      keyboard.session.flushPendingCharacters()
      keyboard.flushDeferredInputSnapshot()
      keyboard.handleBackspace()
      let expected = keyboard.currentNineKeyPreedit
      let words = keyboard.visibleCandidates
      let readings = keyboard.currentNineKeySpellings
      XCTAssertEqual(doc.text, "甲")

      try await reset(prefix)
      let oldGeneration = keyboard.visibleInputGeneration
      let held = prefix.isEmpty ? nil : keyboard.candidateStrip.buttons.first
      held?.sendActions(for: .touchDown)
      for digit in pending { keyboard.handleCharacter(String(digit)) }
      XCTAssertTrue(keyboard.hasPendingAsynchronousInput)
      let oldRevision = keyboard.candidateRevision
      keyboard.handleBackspace()
      XCTAssertFalse(keyboard.hasPendingAsynchronousInput)
      XCTAssertNil(keyboard.deferredInputSnapshot)
      if prefix == "6442", !syllable {
        XCTAssertEqual(keyboard.currentNineKeyPreedit, prefix)
        XCTAssertNotEqual(keyboard.visibleInputGeneration, oldGeneration)
        XCTAssertEqual(keyboard.candidateRevision &- oldRevision, 1)
      } else {
        XCTAssertEqual(keyboard.candidateRevision &- oldRevision, 2)
      }
      held?.sendActions(for: .primaryActionTriggered)
      try await Task.sleep(nanoseconds: 2_000_000)
      XCTAssertEqual(doc.text, "甲")
      XCTAssertTrue(doc.insertionTimes.isEmpty)
      XCTAssertEqual(keyboard.currentNineKeyPreedit, expected)
      XCTAssertEqual(keyboard.visibleCandidates, words)
      XCTAssertEqual(keyboard.currentNineKeySpellings, readings)
      if prefix == "6442", !syllable {
        keyboard.handleCharacter("6")
        try await waitForNineKeyRefresh(keyboard)
        let first = try XCTUnwrap(keyboard.visibleCandidates.first)
        let chip = try XCTUnwrap(keyboard.candidateStrip.buttons.first)
        chip.sendActions(for: .touchDown)
        chip.sendActions(for: .primaryActionTriggered)
        XCTAssertEqual(doc.text, "甲" + first)
        XCTAssertEqual(doc.insertionTimes.count, 1)
      }
    }
  }

  /// 不等待候选就触发下一动作，并分别测刷新、事件返回、宿主写入和布局。
  func testNineKeyRapidBoundaryLatency() async throws {
    let previous = InputSchemePreference.scheme
    let previousSyllable = TouchBackspaceSyllablePreference.isEnabled
    defer {
      InputSchemePreference.scheme = previous
      TouchBackspaceSyllablePreference.isEnabled = previousSyllable
    }
    TouchBackspaceSyllablePreference.isEnabled = false
    setCandidateGloss(false)
    let doc = BoundaryDocument()
    try attachBoundaryDocument(doc)
    let keyboard = controller(.nineKey)
    defer { keyboard.viewWillDisappear(false); keyboard.viewDidDisappear(false) }
    if !keyboard.isChineseMode { keyboard.toggleInputMode(rememberChoice: false) }
    keyboard.adaptiveTouchOffsetEnabled = false
    _ = keyboard.session.setLearningEnabled(false)
    _ = keyboard.session.setPrivateSession(true)
    XCTAssertFalse(keyboard.session.initializationFailed)

    let cases = [("short", "64426"), ("short", "94664486"),
                 ("long", "5468426842674436426"), ("long", "943687364264644274")]
    let actions = ["refresh", "space", "candidate", "backspace"]
    var samples: [String: [Double]] = [:]
    var outcomes: [String: Int] = [:]
    var timingRows = ["length,cadence_ms,requested_gap_ms,action,state,metric,ms"]
    var seenPending = Set<String>()
    var staleCandidateTaps = 0
    var successfulCandidateTaps = 0
    func sample(_ group: String, metric: String, seconds: Double) {
      let ms = seconds * 1000
      samples["\(group),\(metric)", default: []].append(ms)
      timingRows.append("\(group),\(metric),\(ms)")
    }
    func reset() {
      keyboard.render(keyboard.discardComposition())
      doc.text = "甲"
      doc.insertionTimes.removeAll(keepingCapacity: true)
      keyboard.session.invalidateSurroundingContextCache()
    }
    func state() -> [String] {
      [doc.text, keyboard.currentNineKeyPreedit, keyboard.hasComposition ? "1" : "0"]
    }
    func tapFirst() -> Bool {
      guard let chip = keyboard.candidateStrip.buttons.first,
            !keyboard.visibleCandidates.isEmpty else { return false }
      chip.sendActions(for: .touchDown)
      chip.sendActions(for: .primaryActionTriggered)
      return true
    }

    for (length, sequence) in cases {
      keyboard.asynchronousInputEnabled = false
      var references: [String: [String]] = [:]
      for action in actions {
        reset()
        for digit in sequence { keyboard.handleCharacter(String(digit)) }
        XCTAssertEqual(keyboard.currentNineKeyPreedit, sequence)
        if action == "space" { keyboard.handleSpace() }
        if action == "candidate" { XCTAssertTrue(tapFirst()) }
        if action == "backspace" { keyboard.handleBackspace() }
        references[action] = state()
        if action == "space" || action == "candidate" {
          XCTAssertGreaterThan(doc.text.count, 1)
        } else if action == "backspace" {
          XCTAssertEqual(doc.text, "甲")
          XCTAssertEqual(keyboard.currentNineKeyPreedit, String(sequence.dropLast()))
        }
      }

      keyboard.asynchronousInputEnabled = true
      // CI 跑一遍全部组合；手动跑配对计时时才多采样。
      let rounds = ProcessInfo.processInfo.environment["MSIME_RAPID_BOUNDARY_BENCHMARK"] == "1" ? 11 : 2
      for round in 0..<rounds {
        for cadence in [20, 40] {
          for gap in [0, 10, 30] {
            for action in actions where action != "refresh" || gap == 0 {
              reset()
              let started = CACurrentMediaTime()
              var finalKey = started
              for (index, digit) in sequence.enumerated() {
                let remaining = started + Double(index * cadence) / 1000 - CACurrentMediaTime()
                if remaining > 0 {
                  try await Task.sleep(nanoseconds: UInt64(remaining * 1_000_000_000))
                }
                finalKey = CACurrentMediaTime()
                keyboard.handleCharacter(String(digit))
              }
              let finalKeyCallback = CACurrentMediaTime()
              let remaining = finalKey + Double(gap) / 1000 - finalKeyCallback
              if gap > 0, remaining > 0 {
                try await Task.sleep(nanoseconds: UInt64(remaining * 1_000_000_000))
              }
              let pending = keyboard.hasPendingAsynchronousInput
              let hadCurrentCandidate = keyboard.currentNineKeyPreedit == sequence
              let status = pending ? "pending" : "ready"
              let group = "\(length),\(cadence),\(gap),\(action),\(status)"
              let invoke = CACurrentMediaTime()
              if pending { seenPending.insert(action) }
              if action == "space" { keyboard.handleSpace() }
              if action == "backspace" { keyboard.handleBackspace() }
              let tapped = action == "candidate" && tapFirst()
              let returned = CACurrentMediaTime()
              if action == "refresh" || action == "candidate" {
                try await waitForNineKeyRefresh(keyboard)
              } else {
                keyboard.view.layoutIfNeeded()
              }
              let settled = CACurrentMediaTime()
              let expected = try XCTUnwrap(references[action])
              if action == "candidate", !hadCurrentCandidate || !tapped {
                if tapped { staleCandidateTaps += 1 }
                XCTAssertEqual(state(), references["refresh"], "旧候选不应上屏，末键不能丢")
                XCTAssertTrue(doc.insertionTimes.isEmpty)
              } else {
                XCTAssertEqual(state(), expected, "\(action) \(length) \(cadence) ms + \(gap) ms")
                if action == "candidate" { successfulCandidateTaps += 1 }
              }
              if round > 0 {
                outcomes[group, default: 0] += 1
                sample(group, metric: "final-key-callback", seconds: finalKeyCallback - finalKey)
                sample(group, metric: "actual-gap", seconds: invoke - finalKey)
                sample(group, metric: "event-callback", seconds: returned - invoke)
                sample(group, metric: "event-to-settled", seconds: settled - invoke)
                sample(group, metric: "final-key-to-settled", seconds: settled - finalKey)
                if let first = doc.insertionTimes.first {
                  sample(group, metric: "event-to-host-insert", seconds: first - invoke)
                  sample(group, metric: "final-key-to-host-insert", seconds: first - finalKey)
                }
              }
              let settledState = state()
              let committedCount = doc.insertionTimes.count
              try await Task.sleep(nanoseconds: 1_000_000)
              XCTAssertFalse(keyboard.hasPendingAsynchronousInput)
              XCTAssertEqual(state(), settledState, "迟到回调不能覆盖结果")
              XCTAssertEqual(doc.insertionTimes.count, committedCount, "迟到回调不能重复上屏")
            }
          }
        }
      }
    }
    XCTAssertTrue(seenPending.isSuperset(of: Set(actions)))
    XCTAssertGreaterThan(staleCandidateTaps, 0)
    XCTAssertGreaterThan(successfulCandidateTaps, 0)
    print("BOUNDARY outcomes=\(outcomes.values.reduce(0, +)) stale=\(staleCandidateTaps) selection=\(successfulCandidateTaps)")
    for key in samples.keys.sorted() {
      report("rapid-boundary-\(key.replacingOccurrences(of: ",", with: "-"))", samples[key, default: []])
    }
    let attachment = XCTAttachment(
      data: Data((timingRows.joined(separator: "\n") + "\n").utf8),
      uniformTypeIdentifier: "public.comma-separated-values-text")
    attachment.name = "nine-key-rapid-boundary.csv"
    attachment.lifetime = .keepAlways
    add(attachment)
  }

  func testArmedNineKeySmartMarkDoesNotRewriteAnotherEditor() async throws {
    let previous = InputSchemePreference.scheme
    let key = TouchKeyLayoutStyle.nineKeyDocumentKey
    let preferences = MetasequoiaInputSessionBridge.loadSharedPreferences() ?? [:]
    let keys = ["smart_punctuation", "smart_punctuation_repeat", "smart_punctuation_space_convert",
                "smart_punctuation_direct_digit", "punctuation_lock", key]
    let mirror = TouchKeyLayoutStyle.mirrored
    let autoSpacing = KeyboardLayoutPreference.autoSpaceCjkLatin
    let online = CandidateTranslationPreference.onlineEnabled
    defer {
      InputSchemePreference.scheme = previous
      _ = MetasequoiaInputSessionBridge.updateSharedPreferences { prefs in
        for key in keys { prefs[key] = preferences[key] }
      }
      TouchKeyLayoutStyle.mirrored = mirror
      KeyboardLayoutPreference.autoSpaceCjkLatin = autoSpacing
      CandidateTranslationPreference.onlineEnabled = online
    }
    XCTAssertTrue(MetasequoiaInputSessionBridge.updateSharedPreferences { prefs in
      for item in keys.prefix(4) { prefs[item] = true }
      prefs["punctuation_lock"] = "follow"
    })
    KeyboardLayoutPreference.autoSpaceCjkLatin = true
    CandidateTranslationPreference.onlineEnabled = false
    let doc = BoundaryDocument()
    try attachBoundaryDocument(doc)
    var rows = [[String: Any]]()
    for style: TouchNineKeyStyle in [.standard, .iosNative] {
      XCTAssertTrue(MetasequoiaInputSessionBridge.updateSharedPreferences { $0[key] = style.rawValue })
      TouchKeyLayoutStyle.mirrored = TouchKeyLayoutStyle(nineKey: style)
      let board = controller(.nineKey)
      defer {
        doc.afterNextBeforeRead = nil
        doc.afterNextDelete = nil
        board.viewWillDisappear(false)
        board.viewDidDisappear(false)
      }
      if !board.isChineseMode { board.toggleInputMode(rememberChoice: false) }
      try board.session.resumeDictionarySession()
      board.session.setChinesePunctuation(true)
      _ = board.session.setLearningEnabled(false)
      _ = board.session.setPrivateSession(true)
      XCTAssertEqual(board.activeKeyLayoutStyle.nineKey, style)
      for action in ["repeat", "space"] {
        let repeatMark = action == "repeat"
        let original = repeatMark ? "甲1" : "甲"
        let armedText = original + (repeatMark ? "." : "。")
        let replacement = original + (repeatMark ? "。" : ".")
        for scenario in ["same", "plain", "alreadySwitched", "earlyFocus", "earlyCredential",
                         "earlyUnknown", "lateFocus", "lateCredential", "lateUnknown"] {
          board.render(board.discardComposition())
          board.clearSmartPunctuationArming()
          doc.afterNextBeforeRead = nil
          doc.documentIdentifier = UUID()
          doc.text = original
          doc.textContentType = nil
          doc.hidesDocumentIdentifier = false
          board.ownEditEcho.reset()
          board.textDidChange(nil)
          if scenario != "plain" {
            board.handleSymbol(".", playClick: false)
            XCTAssertEqual(doc.text, armedText, "\(style.rawValue)/\(action)/arming")
            XCTAssertNotNil(repeatMark ? board.armedPunctuationRepeat : board.armedSpaceConversion)
            XCTAssertFalse(board.hasComposition)
          }
          doc.beforeReadsAtFirstDelete = nil
          doc.afterNextDelete = nil
          doc.beforeReadsAtFirstInsert = nil
          doc.insertionTimes.removeAll(keepingCapacity: true)
          var reached = false
          let change = {
            reached = true
            if scenario.hasSuffix("Focus") {
              doc.documentIdentifier = UUID()
              doc.text = "B1"
            } else if scenario.hasSuffix("Credential") {
              doc.textContentType = .oneTimeCode
            } else {
              doc.hidesDocumentIdentifier = true
            }
          }
          if scenario == "alreadySwitched" {
            doc.documentIdentifier = UUID()
            doc.text = "B1"
          } else if scenario.hasPrefix("early") {
            doc.afterNextBeforeRead = change
          } else if scenario.hasPrefix("late") {
            doc.afterNextDelete = change
          }
          if repeatMark { board.handleSymbol(".", playClick: false) } else { board.handleSpace() }
          let detail = "\(style.rawValue)/\(action)/\(scenario)"
          let didDelete = doc.beforeReadsAtFirstDelete != nil
          if scenario == "same" {
            XCTAssertTrue(didDelete, detail)
            XCTAssertEqual(doc.insertionTimes.count, 1, detail)
            XCTAssertEqual(doc.text, replacement, detail)
          } else if scenario == "plain" || scenario == "alreadySwitched" {
            XCTAssertFalse(didDelete, detail)
            XCTAssertEqual(doc.insertionTimes.count, 1, detail)
            let startingText = scenario == "plain" ? original : "B1"
            XCTAssertEqual(doc.text, startingText + (repeatMark ? "." : " "), detail)
          } else {
            XCTAssertTrue(reached, detail)
            XCTAssertEqual(didDelete, scenario.hasPrefix("late"), detail)
            XCTAssertEqual(doc.insertionTimes.count, 0, detail)
            let remainingText = scenario.hasSuffix("Focus") ? "B1" : (scenario.hasPrefix("late") ? original : armedText)
            XCTAssertEqual(doc.text, remainingText, detail)
          }
          rows.append(["layout": style.rawValue, "action": action, "scenario": scenario,
                       "reached": reached, "deleted": didDelete, "writes": doc.insertionTimes.count, "result": doc.text])
          doc.afterNextBeforeRead = nil
        }
      }
    }
    XCTAssertEqual(rows.count, 36)
    let trace = XCTAttachment(data: try JSONSerialization.data(withJSONObject: rows), uniformTypeIdentifier: "public.json")
    trace.name = "nine-key-smart-mark-rewrite-editor.json"
    trace.lifetime = .keepAlways
    add(trace)
  }

  func testNineKeyPairedMarksReadOnlyRelevantRightContextAndKeepCaretInEditor() async throws {
    let previous = InputSchemePreference.scheme
    let key = TouchKeyLayoutStyle.nineKeyDocumentKey
    let preferences = MetasequoiaInputSessionBridge.loadSharedPreferences() ?? [:]
    let keys = ["paired_punctuation", "punctuation_lock", key]
    let mirror = TouchKeyLayoutStyle.mirrored
    let online = CandidateTranslationPreference.onlineEnabled
    defer {
      InputSchemePreference.scheme = previous
      _ = MetasequoiaInputSessionBridge.updateSharedPreferences { prefs in
        for key in keys { prefs[key] = preferences[key] }
      }
      TouchKeyLayoutStyle.mirrored = mirror
      CandidateTranslationPreference.onlineEnabled = online
    }
    XCTAssertTrue(MetasequoiaInputSessionBridge.updateSharedPreferences { prefs in
      prefs["paired_punctuation"] = true
      prefs["punctuation_lock"] = "follow"
    })
    CandidateTranslationPreference.onlineEnabled = false
    let doc = BoundaryDocument()
    try attachBoundaryDocument(doc)
    let scenarios = ["noPairComma", "noPairPeriod", "insideComma", "insidePeriod", "sameClose",
                     "sameCloseNoText", "wrongCloser",
                     "beforeKeySwitch", "duringReadFocus", "duringReadCredential", "duringReadUnknown"]
    var rows = [[String: Any]]()
    for style: TouchNineKeyStyle in [.standard, .iosNative] {
      XCTAssertTrue(MetasequoiaInputSessionBridge.updateSharedPreferences { $0[key] = style.rawValue })
      TouchKeyLayoutStyle.mirrored = TouchKeyLayoutStyle(nineKey: style)
      let board = controller(.nineKey)
      defer {
        doc.afterNextAfterRead = nil
        board.viewWillDisappear(false)
        board.viewDidDisappear(false)
      }
      if !board.isChineseMode { board.toggleInputMode(rememberChoice: false) }
      try board.session.resumeDictionarySession()
      board.session.setChinesePunctuation(true)
      _ = board.session.setLearningEnabled(false)
      _ = board.session.setPrivateSession(true)
      XCTAssertEqual(board.activeKeyLayoutStyle.nineKey, style)
      for scenario in scenarios {
        board.render(board.discardComposition())
        board.clearSmartPunctuationArming()
        board.pairedPunctuation.clear()
        doc.documentIdentifier = UUID()
        doc.text = "甲"
        doc.textAfterCursor = nil
        doc.textContentType = nil
        doc.hidesDocumentIdentifier = false
        doc.afterNextAfterRead = nil
        doc.cursorOffsets.removeAll(keepingCapacity: true)
        board.ownEditEcho.reset()
        board.textDidChange(nil)
        if !scenario.hasPrefix("noPair") {
          board.handleSymbol("(", playClick: false)
          XCTAssertEqual(doc.text, "甲（）", "actual open writes both symbols")
          XCTAssertEqual(doc.cursorOffsets, [-1], "actual open leaves caret inside")
          XCTAssertFalse(board.pairedPunctuation.isEmpty)
          doc.text = "甲（"
          doc.textAfterCursor = scenario == "sameCloseNoText" ? nil : "）"
        }
        let mark = scenario.hasSuffix("Comma") ? "," : scenario.hasSuffix("Period") ? "." : scenario == "wrongCloser" ? "]" : ")"
        doc.readsAfterCursor = 0
        doc.insertionTimes.removeAll(keepingCapacity: true)
        doc.cursorOffsets.removeAll(keepingCapacity: true)
        var reached = false
        if scenario == "beforeKeySwitch" {
          doc.documentIdentifier = UUID()
          doc.text = "乙"
          doc.textAfterCursor = "]"
        } else if scenario.hasPrefix("duringRead") {
          doc.afterNextAfterRead = {
            reached = true
            if scenario.hasSuffix("Focus") {
              doc.documentIdentifier = UUID()
              doc.text = "乙"
              doc.textAfterCursor = "]"
            } else if scenario.hasSuffix("Credential") {
              doc.textContentType = .oneTimeCode
            } else {
              doc.hidesDocumentIdentifier = true
            }
          }
        }
        board.handleSymbol(mark, playClick: false)
        let detail = "\(style.rawValue)/\(scenario)"
        let unnecessary = scenario.hasPrefix("noPair") || scenario.hasPrefix("inside")
        if unnecessary {
          XCTAssertEqual(doc.readsAfterCursor, 0, detail)
          XCTAssertEqual(doc.insertionTimes.count, 1, detail)
          let before = scenario.hasPrefix("inside") ? "甲（" : "甲"
          XCTAssertEqual(doc.text, before + (mark == "," ? "，" : "。"), detail)
          XCTAssertTrue(doc.cursorOffsets.isEmpty, detail)
          XCTAssertEqual(board.pairedPunctuation.isEmpty, scenario.hasPrefix("noPair"), detail)
        } else if scenario == "sameClose" || scenario == "sameCloseNoText" {
          XCTAssertEqual(doc.readsAfterCursor, 1, detail)
          XCTAssertEqual(doc.cursorOffsets, [1], detail)
          XCTAssertTrue(doc.insertionTimes.isEmpty, detail)
          XCTAssertEqual(doc.text, "甲（", detail)
          XCTAssertTrue(board.pairedPunctuation.isEmpty, detail)
        } else if scenario == "wrongCloser" {
          XCTAssertEqual(doc.readsAfterCursor, 0, detail)
          XCTAssertTrue(doc.cursorOffsets.isEmpty, detail)
          XCTAssertEqual(doc.insertionTimes.count, 1, detail)
          XCTAssertTrue(doc.text.hasPrefix("甲（") && doc.text.count == 3, detail)
          XCTAssertTrue(board.pairedPunctuation.isEmpty, detail)
        } else if scenario == "beforeKeySwitch" {
          XCTAssertTrue(doc.cursorOffsets.isEmpty, detail)
          XCTAssertEqual(doc.insertionTimes.count, 1, detail)
          XCTAssertEqual(doc.text, "乙）", detail)
          XCTAssertTrue(board.pairedPunctuation.isEmpty, detail)
        } else {
          XCTAssertTrue(reached, detail)
          XCTAssertEqual(doc.readsAfterCursor, 1, detail)
          XCTAssertTrue(doc.cursorOffsets.isEmpty, detail)
          XCTAssertTrue(doc.insertionTimes.isEmpty, detail)
          XCTAssertEqual(doc.text, scenario.hasSuffix("Focus") ? "乙" : "甲（", detail)
          XCTAssertTrue(board.pairedPunctuation.isEmpty, detail)
        }
        rows.append(["layout": style.rawValue, "scenario": scenario, "reads": doc.readsAfterCursor,
                     "cursor": doc.cursorOffsets, "writes": doc.insertionTimes.count, "text": doc.text,
                     "empty": board.pairedPunctuation.isEmpty, "reached": reached])
        doc.afterNextAfterRead = nil
      }
    }
    XCTAssertEqual(rows.count, 22)
    let trace = XCTAttachment(data: try JSONSerialization.data(withJSONObject: rows), uniformTypeIdentifier: "public.json")
    trace.name = "nine-key-paired-punctuation-host-read.json"
    trace.lifetime = .keepAlways
    add(trace)
  }

  func testNineKeyPairedOpeningDoesNotWriteOrMoveAnotherEditor() async throws {
    let previous = InputSchemePreference.scheme
    let key = TouchKeyLayoutStyle.nineKeyDocumentKey
    let preferences = MetasequoiaInputSessionBridge.loadSharedPreferences() ?? [:]
    let keys = ["paired_punctuation", "punctuation_lock", key]
    let mirror = TouchKeyLayoutStyle.mirrored
    let online = CandidateTranslationPreference.onlineEnabled
    defer {
      InputSchemePreference.scheme = previous
      _ = MetasequoiaInputSessionBridge.updateSharedPreferences { prefs in
        for key in keys { prefs[key] = preferences[key] }
      }
      TouchKeyLayoutStyle.mirrored = mirror
      CandidateTranslationPreference.onlineEnabled = online
    }
    XCTAssertTrue(MetasequoiaInputSessionBridge.updateSharedPreferences { prefs in
      prefs["paired_punctuation"] = true
      prefs["punctuation_lock"] = "follow"
    })
    CandidateTranslationPreference.onlineEnabled = false
    let doc = BoundaryDocument()
    try attachBoundaryDocument(doc)
    var rows = [[String: Any]]()
    for style: TouchNineKeyStyle in [.standard, .iosNative] {
      XCTAssertTrue(MetasequoiaInputSessionBridge.updateSharedPreferences { $0[key] = style.rawValue })
      TouchKeyLayoutStyle.mirrored = TouchKeyLayoutStyle(nineKey: style)
      let board = controller(.nineKey)
      defer {
        doc.afterNextBeforeRead = nil
        doc.afterNextInsert = nil
        doc.afterNextCursorMove = nil
        board.viewWillDisappear(false)
        board.viewDidDisappear(false)
      }
      if !board.isChineseMode { board.toggleInputMode(rememberChoice: false) }
      try board.session.resumeDictionarySession()
      board.session.setChinesePunctuation(true)
      _ = board.session.setLearningEnabled(false)
      _ = board.session.setPrivateSession(true)
      XCTAssertEqual(board.activeKeyLayoutStyle.nineKey, style)
      for mark in ["(", "\""] {
        let openings = mark == "(" ? ["（"] : ["“", "『"]
        let openingsPlusClosings = mark == "(" ? ["（）"] : ["“”", "『』"]
        for stage in ["same", "beforeKey", "afterContext", "afterOpening", "afterClosing", "afterMove"] {
          let mutations = ["same", "beforeKey"].contains(stage) ? ["Focus"] : ["Focus", "Credential", "Unknown"]
          for mutation in mutations {
            board.render(board.discardComposition())
            board.clearSmartPunctuationArming()
            board.pairedPunctuation.clear()
            doc.afterNextBeforeRead = nil
            doc.afterNextInsert = nil
            doc.afterNextCursorMove = nil
            doc.documentIdentifier = UUID()
            doc.text = "甲"
            doc.textAfterCursor = nil
            doc.textContentType = nil
            doc.hidesDocumentIdentifier = false
            board.ownEditEcho.reset()
            board.textDidChange(nil)
            doc.insertionTimes.removeAll(keepingCapacity: true)
            doc.cursorOffsets.removeAll(keepingCapacity: true)
            var reached = false
            let change = {
              reached = true
              if mutation == "Focus" {
                doc.documentIdentifier = UUID()
                doc.text = "乙"
              } else if mutation == "Credential" {
                doc.textContentType = .oneTimeCode
              } else {
                doc.hidesDocumentIdentifier = true
              }
            }
            switch stage {
            case "beforeKey": change()
            case "afterContext": doc.afterNextBeforeRead = change
            case "afterOpening": doc.afterNextInsert = change
            case "afterClosing": doc.afterNextInsert = { doc.afterNextInsert = change }
            case "afterMove": doc.afterNextCursorMove = change
            default: break
            }
            board.handleSymbol(mark, playClick: false)
            let detail = "\(style.rawValue)/\(mark)/\(stage)/\(mutation)"
            if stage == "same" || stage == "beforeKey" {
              let prefix = stage == "same" ? "甲" : "乙"
              XCTAssertTrue(openingsPlusClosings.contains { doc.text == prefix + $0 }, detail)
              XCTAssertEqual(doc.insertionTimes.count, 2, detail)
              XCTAssertEqual(doc.cursorOffsets, [-1], detail)
              XCTAssertFalse(board.pairedPunctuation.isEmpty, detail)
            } else {
              XCTAssertTrue(reached, detail)
              let expectedWrites = stage == "afterContext" ? 0 : stage == "afterOpening" ? 1 : 2
              XCTAssertEqual(doc.insertionTimes.count, expectedWrites, detail)
              XCTAssertEqual(doc.cursorOffsets, stage == "afterMove" ? [-1] : [], detail)
              let possible: [String] = mutation == "Focus" ? ["乙"]
                : stage == "afterContext" ? ["甲"]
                : (stage == "afterOpening" ? openings : openingsPlusClosings).map { "甲" + $0 }
              XCTAssertTrue(possible.contains(doc.text), detail)
              XCTAssertTrue(board.pairedPunctuation.isEmpty, detail)
            }
            rows.append(["layout": style.rawValue, "mark": mark, "stage": stage, "mutation": mutation,
                         "reached": reached, "writes": doc.insertionTimes.count, "cursor": doc.cursorOffsets,
                         "stackEmpty": board.pairedPunctuation.isEmpty, "result": doc.text])
          }
        }
      }
    }
    XCTAssertEqual(rows.count, 56)
    let trace = XCTAttachment(data: try JSONSerialization.data(withJSONObject: rows), uniformTypeIdentifier: "public.json")
    trace.name = "nine-key-paired-opening-editor.json"
    trace.lifetime = .keepAlways
    add(trace)
  }

  func testVisibleNineKeySidebarCommaAndPeriodKeepFirstPendingDigitInItsEditor() async throws {
    let previous = InputSchemePreference.scheme
    let layout = TouchKeyLayoutStyle.nineKeyDocumentKey
    let sidebar = TouchKeyLayoutStyle.nineKeySidebarDocumentKey
    let preferences = MetasequoiaInputSessionBridge.loadSharedPreferences() ?? [:]
    let mirror = TouchKeyLayoutStyle.mirrored
    let autoSpacing = KeyboardLayoutPreference.autoSpaceCjkLatin
    let online = CandidateTranslationPreference.onlineEnabled
    defer {
      InputSchemePreference.scheme = previous
      _ = MetasequoiaInputSessionBridge.updateSharedPreferences {
        for key in [layout, sidebar, "punctuation_lock"] { $0[key] = preferences[key] }
      }
      TouchKeyLayoutStyle.mirrored = mirror
      KeyboardLayoutPreference.autoSpaceCjkLatin = autoSpacing
      CandidateTranslationPreference.onlineEnabled = online
    }
    XCTAssertTrue(MetasequoiaInputSessionBridge.updateSharedPreferences {
      $0[layout] = TouchNineKeyStyle.standard.rawValue
      $0[sidebar] = [String]()
      $0["punctuation_lock"] = "follow"
    })
    TouchKeyLayoutStyle.mirrored = TouchKeyLayoutStyle(nineKey: .standard)
    KeyboardLayoutPreference.autoSpaceCjkLatin = true
    CandidateTranslationPreference.onlineEnabled = false
    let doc = BoundaryDocument()
    try attachBoundaryDocument(doc)
    let board = controller(.nineKey)
    defer { doc.afterNextBeforeRead = nil; board.viewWillDisappear(false); board.viewDidDisappear(false) }
    if !board.isChineseMode { board.toggleInputMode(rememberChoice: false) }
    try board.session.resumeDictionarySession()
    board.session.setChinesePunctuation(true)
    _ = board.session.setLearningEnabled(false)
    _ = board.session.setPrivateSession(true)
    board.asynchronousInputEnabled = true
    board.candidateTransitionStyle = .none
    XCTAssertEqual(board.activeKeyLayoutStyle.nineKey, .standard)
    XCTAssertTrue(board.builtLetterSidebar.isEmpty)
    func shown(_ target: UIView) -> Bool {
      var view: UIView? = target
      while let node = view {
        if node.isHidden || node.alpha < 0.01 { return false }
        if node === board.view { return true }
        view = node.superview
      }
      return false
    }
    var rows = [[String: Any]]()
    for (face, ascii) in [("，", ","), ("。", ".")] {
      let button = try XCTUnwrap(board.punctuationStack.arrangedSubviews.first {
        ($0 as? UIButton)?.configuration?.title == face
      } as? UIButton)
      XCTAssertEqual(button.accessibilityLabel, "符号 \(face)")
      for scenario in ["same", "idle", "beforeKey", "firstReadFocus", "firstReadCredential", "firstReadUnknown",
                       "spacingReadFocus", "spacingReadCredential", "spacingReadUnknown"] {
        board.closeKeyboardPicker(animateCandidatePanel: false)
        board.render(board.discardComposition())
        board.clearSmartPunctuationArming()
        doc.afterNextBeforeRead = nil
        doc.documentIdentifier = UUID()
        doc.text = "A"
        doc.textContentType = nil
        doc.hidesDocumentIdentifier = false
        doc.insertionTimes.removeAll(keepingCapacity: true)
        board.ownEditEcho.reset()
        board.textDidChange(nil)
        board.view.layoutIfNeeded()
        XCTAssertTrue(shown(button), "sidebar must really show \(face) before typing")
        if scenario != "idle" {
          let digitButton = try XCTUnwrap(board.nineKeyTapDigitButton(for: "6"))
          XCTAssertTrue(shown(digitButton))
          digitButton.sendActions(for: .primaryActionTriggered)
          XCTAssertTrue(board.hasPendingAsynchronousInput)
          XCTAssertTrue(board.currentNineKeyPreedit.isEmpty, "the first key has not painted spellings yet")
          XCTAssertEqual(board.asynchronousInputDocument, doc.documentIdentifier)
        }
        var reached = false
        let change = {
          reached = true
          if scenario.hasSuffix("Focus") {
            doc.documentIdentifier = UUID()
            doc.text = "B"
          } else if scenario.hasSuffix("Credential") {
            doc.textContentType = .oneTimeCode
          } else {
            doc.hidesDocumentIdentifier = true
          }
        }
        if scenario == "beforeKey" {
          doc.documentIdentifier = UUID()
          doc.text = "B"
        } else if scenario.hasPrefix("firstRead") {
          doc.afterNextBeforeRead = change
        } else if scenario.hasPrefix("spacingRead") {
          doc.afterNextBeforeRead = { doc.afterNextBeforeRead = change }
        }
        let visible = shown(button)
        XCTAssertTrue(visible, "press the actual visible punctuation button before the pending digit changes its sidebar")
        XCTAssertTrue(button.isUserInteractionEnabled)
        button.sendActions(for: .primaryActionTriggered)
        let detail = "\(face)/\(scenario)"
        let normalized = doc.text.filter { !$0.isWhitespace }
        if scenario == "same" {
          XCTAssertEqual(doc.insertionTimes.count, 1, detail)
          XCTAssertTrue(normalized.hasPrefix("A") && normalized.hasSuffix(face) && normalized.count == 3, detail)
        } else if scenario == "idle" || scenario == "beforeKey" {
          XCTAssertEqual(doc.insertionTimes.count, 1, detail)
          let prefix = scenario == "idle" ? "A" : "B"
          XCTAssertTrue([prefix + ascii, prefix + face].contains(normalized), detail)
        } else {
          XCTAssertTrue(reached, detail)
          XCTAssertTrue(doc.insertionTimes.isEmpty, detail)
          XCTAssertEqual(normalized, scenario.hasSuffix("Focus") ? "B" : "A", detail)
        }
        XCTAssertFalse(board.hasPendingAsynchronousInput, detail)
        rows.append(["face": face, "scenario": scenario, "visible": visible, "reached": reached,
                     "writes": doc.insertionTimes.count, "result": doc.text])
      }
    }
    XCTAssertEqual(rows.count, 18)
    let trace = XCTAttachment(data: try JSONSerialization.data(withJSONObject: rows), uniformTypeIdentifier: "public.json")
    trace.name = "nine-key-visible-fullwidth-punctuation-editor.json"
    trace.lifetime = .keepAlways
    add(trace)
  }

  func testActualNineKeySymbolPanelKeyCannotCommitAnotherEditorsSpelling() async throws {
    let previous = InputSchemePreference.scheme
    let key = TouchKeyLayoutStyle.nineKeyDocumentKey
    let preferences = MetasequoiaInputSessionBridge.loadSharedPreferences() ?? [:]
    let mirror = TouchKeyLayoutStyle.mirrored
    let autoSpacing = KeyboardLayoutPreference.autoSpaceCjkLatin
    let online = CandidateTranslationPreference.onlineEnabled
    defer {
      InputSchemePreference.scheme = previous
      _ = MetasequoiaInputSessionBridge.updateSharedPreferences { $0[key] = preferences[key] }
      TouchKeyLayoutStyle.mirrored = mirror
      KeyboardLayoutPreference.autoSpaceCjkLatin = autoSpacing
      CandidateTranslationPreference.onlineEnabled = online
    }
    KeyboardLayoutPreference.autoSpaceCjkLatin = true
    CandidateTranslationPreference.onlineEnabled = false
    let doc = BoundaryDocument()
    try attachBoundaryDocument(doc)
    var rows = [[String: Any]]()
    for style: TouchNineKeyStyle in [.standard, .iosNative] {
      XCTAssertTrue(MetasequoiaInputSessionBridge.updateSharedPreferences { $0[key] = style.rawValue })
      TouchKeyLayoutStyle.mirrored = TouchKeyLayoutStyle(nineKey: style)
      let board = controller(.nineKey)
      defer {
        doc.afterNextBeforeRead = nil
        board.closeKeyboardPicker(animateCandidatePanel: false)
        board.viewWillDisappear(false)
        board.viewDidDisappear(false)
      }
      if !board.isChineseMode { board.toggleInputMode(rememberChoice: false) }
      try board.session.resumeDictionarySession()
      _ = board.session.setLearningEnabled(false)
      _ = board.session.setPrivateSession(true)
      board.asynchronousInputEnabled = true
      board.candidateTransitionStyle = .none
      XCTAssertEqual(board.activeKeyLayoutStyle.nineKey, style)
      func shown(_ target: UIView) -> Bool {
        var view: UIView? = target
        while let node = view {
          if node.isHidden || node.alpha < 0.01 { return false }
          if node === board.view { return true }
          view = node.superview
        }
        return false
      }
      let identifier = style == .standard ? "symbolPanelKey" : "iosNativeNineKeySymbols"
      let button = try XCTUnwrap(descendants(board.view).compactMap { $0 as? UIButton }
        .first { $0.accessibilityIdentifier == identifier })
      for sequence in ["6", "64426"] {
        for scenario in ["same", "idle", "beforeKey", "spacingFocus", "spacingCredential", "spacingUnknown"] {
          board.closeKeyboardPicker(animateCandidatePanel: false)
          board.render(board.discardComposition())
          board.clearSmartPunctuationArming()
          doc.afterNextBeforeRead = nil
          doc.documentIdentifier = UUID()
          doc.text = "A"
          doc.textContentType = nil
          doc.hidesDocumentIdentifier = false
          doc.insertionTimes.removeAll(keepingCapacity: true)
          board.ownEditEcho.reset()
          board.textDidChange(nil)
          if scenario != "idle" {
            for digit in sequence.dropLast() {
              try XCTUnwrap(board.nineKeyTapDigitButton(for: String(digit))).sendActions(for: .primaryActionTriggered)
            }
            if sequence.count > 1 {
              try await waitForNineKeyRefresh(board)
              board.flushDeferredInputSnapshot()
              XCTAssertEqual(board.currentNineKeyPreedit, String(sequence.dropLast()))
            }
            try XCTUnwrap(board.nineKeyTapDigitButton(for: String(try XCTUnwrap(sequence.last))))
              .sendActions(for: .primaryActionTriggered)
            XCTAssertTrue(board.hasPendingAsynchronousInput)
            XCTAssertEqual(board.asynchronousInputDocument, doc.documentIdentifier)
          }
          var reached = false
          if scenario == "beforeKey" {
            doc.documentIdentifier = UUID()
            doc.text = "B"
          } else if scenario.hasPrefix("spacing") {
            doc.afterNextBeforeRead = {
              reached = true
              if scenario.hasSuffix("Focus") { doc.documentIdentifier = UUID(); doc.text = "B" }
              else if scenario.hasSuffix("Credential") { doc.textContentType = .oneTimeCode }
              else { doc.hidesDocumentIdentifier = true }
            }
          }
          let visible = shown(button)
          XCTAssertTrue(visible, "real symbol button must remain available \(style.rawValue)/\(scenario)")
          XCTAssertTrue(button.isUserInteractionEnabled)
          button.sendActions(for: .primaryActionTriggered)
          let detail = "\(style.rawValue)/\(sequence)/\(scenario)"
          let activePanel = board.symbolPanel != nil
          if scenario == "same" {
            XCTAssertTrue(activePanel, detail)
            XCTAssertEqual(doc.insertionTimes.count, 1, detail)
            XCTAssertTrue(doc.text.hasPrefix("A") && doc.text.contains { !$0.isASCII }, detail)
          } else if scenario == "beforeKey" || scenario == "idle" {
            XCTAssertTrue(activePanel, detail)
            XCTAssertTrue(doc.insertionTimes.isEmpty, detail)
            XCTAssertEqual(doc.text, scenario == "idle" ? "A" : "B", detail)
          } else {
            XCTAssertTrue(reached, detail)
            XCTAssertFalse(activePanel, detail)
            XCTAssertTrue(doc.insertionTimes.isEmpty, detail)
            XCTAssertEqual(doc.text, scenario.hasSuffix("Focus") ? "B" : "A", detail)
          }
          XCTAssertFalse(board.hasPendingAsynchronousInput, detail)
          rows.append(["layout": style.rawValue, "sequence": sequence, "scenario": scenario,
                       "visible": visible, "reached": reached, "panel": activePanel,
                       "writes": doc.insertionTimes.count, "result": doc.text])
        }
      }
    }
    XCTAssertEqual(rows.count, 24)
    let trace = XCTAttachment(data: try JSONSerialization.data(withJSONObject: rows), uniformTypeIdentifier: "public.json")
    trace.name = "nine-key-symbol-panel-open-editor.json"
    trace.lifetime = .keepAlways
    add(trace)
  }

  func testVisibleCustomNineKeySidebarDoesNotWriteOrMoveAnotherEditor() async throws {
    let previous = InputSchemePreference.scheme
    let key = TouchKeyLayoutStyle.nineKeyDocumentKey
    let sidebar = TouchKeyLayoutStyle.nineKeySidebarDocumentKey
    let preferences = MetasequoiaInputSessionBridge.loadSharedPreferences() ?? [:]
    let mirror = TouchKeyLayoutStyle.mirrored
    let autoSpacing = KeyboardLayoutPreference.autoSpaceCjkLatin
    let online = CandidateTranslationPreference.onlineEnabled
    defer {
      InputSchemePreference.scheme = previous
      _ = MetasequoiaInputSessionBridge.updateSharedPreferences {
        for k in [key, sidebar] { $0[k] = preferences[k] }
      }
      TouchKeyLayoutStyle.mirrored = mirror
      KeyboardLayoutPreference.autoSpaceCjkLatin = autoSpacing
      CandidateTranslationPreference.onlineEnabled = online
    }
    let items = ["，", "（）"]
    KeyboardLayoutPreference.autoSpaceCjkLatin = true
    CandidateTranslationPreference.onlineEnabled = false
    let doc = BoundaryDocument()
    try attachBoundaryDocument(doc)
    var rows = [[String: Any]]()
    for style: TouchNineKeyStyle in [.standard, .tallReturn] {
      XCTAssertTrue(MetasequoiaInputSessionBridge.updateSharedPreferences {
        $0[key] = style.rawValue
        $0[sidebar] = items
      })
      TouchKeyLayoutStyle.mirrored = TouchKeyLayoutStyle(nineKey: style, nineKeySidebar: items)
      let board = controller(.nineKey)
      defer {
        doc.afterNextBeforeRead = nil
        doc.afterNextInsert = nil
        board.viewWillDisappear(false)
        board.viewDidDisappear(false)
      }
      if !board.isChineseMode { board.toggleInputMode(rememberChoice: false) }
      try board.session.resumeDictionarySession()
      _ = board.session.setLearningEnabled(false)
      _ = board.session.setPrivateSession(true)
      board.asynchronousInputEnabled = true
      KeyboardLayoutPreference.autoSpaceCjkLatin = true
      CandidateTranslationPreference.onlineEnabled = false
      XCTAssertEqual(board.activeKeyLayoutStyle.nineKey, style)
      XCTAssertEqual(board.builtLetterSidebar, items)
      func shown(_ target: UIView) -> Bool {
        var view: UIView? = target
        while let node = view {
          if node.isHidden || node.alpha < 0.01 { return false }
          if node === board.view { return true }
          view = node.superview
        }
        return false
      }
      for (index, text) in items.enumerated() {
        let caret = index == 1 ? [-1] : []
        let button = try XCTUnwrap(board.customSidebarScroll.buttons.first {
          $0.accessibilityIdentifier == "nineKeySidebarSymbol\(index)"
        })
        for stage in ["same", "idle", "beforeKey", "context", "afterWord", "afterLiteral"] {
          let mutations = ["same", "idle", "beforeKey"].contains(stage) ? ["Focus"] : ["Focus", "Credential", "Unknown"]
          for mutation in mutations {
            board.closeKeyboardPicker(animateCandidatePanel: false)
            board.render(board.discardComposition())
            board.clearSmartPunctuationArming()
            doc.afterNextBeforeRead = nil
            doc.afterNextInsert = nil
            doc.documentIdentifier = UUID()
            doc.text = "A"
            doc.textContentType = nil
            doc.hidesDocumentIdentifier = false
            doc.insertionTimes.removeAll(keepingCapacity: true)
            doc.cursorOffsets.removeAll(keepingCapacity: true)
            board.ownEditEcho.reset()
            board.textDidChange(nil)
            board.view.layoutIfNeeded()
            if stage != "idle" {
              let digit = try XCTUnwrap(board.nineKeyTapDigitButton(for: "6"))
              XCTAssertTrue(shown(digit))
              digit.sendActions(for: .primaryActionTriggered)
              XCTAssertTrue(board.hasPendingAsynchronousInput)
              XCTAssertTrue(board.currentNineKeyPreedit.isEmpty)
              XCTAssertEqual(board.asynchronousInputDocument, doc.documentIdentifier)
            }
            var reached = false
            let change = {
              reached = true
              if mutation == "Focus" {
                doc.documentIdentifier = UUID()
                doc.text = "B"
              } else if mutation == "Credential" {
                doc.textContentType = .oneTimeCode
              } else {
                doc.hidesDocumentIdentifier = true
              }
            }
            switch stage {
            case "beforeKey": change()
            case "context": doc.afterNextBeforeRead = change
            case "afterWord": doc.afterNextInsert = change
            case "afterLiteral": doc.afterNextInsert = { doc.afterNextInsert = change }
            default: break
            }
            let visible = shown(button)
            XCTAssertTrue(visible && button.isUserInteractionEnabled)
            button.sendActions(for: .primaryActionTriggered)
            let detail = "\(style.rawValue)/\(text)/\(stage)/\(mutation)"
            let normalized = doc.text.filter { !$0.isWhitespace }
            if stage == "same" {
              XCTAssertTrue(normalized.hasPrefix("A") && normalized.hasSuffix(text) && normalized.count == text.count + 2, detail)
              XCTAssertEqual(doc.insertionTimes.count, 2, detail)
              XCTAssertEqual(doc.cursorOffsets, caret, detail)
            } else if stage == "idle" || stage == "beforeKey" {
              XCTAssertEqual(normalized, (stage == "idle" ? "A" : "B") + text, detail)
              XCTAssertEqual(doc.insertionTimes.count, 1, detail)
              XCTAssertEqual(doc.cursorOffsets, caret, detail)
            } else {
              XCTAssertTrue(reached, detail)
              XCTAssertTrue(doc.cursorOffsets.isEmpty, detail)
              let allowed = stage == "context" ? 0 : stage == "afterWord" ? 1 : 2
              XCTAssertEqual(doc.insertionTimes.count, allowed, detail)
              if mutation == "Focus" { XCTAssertEqual(normalized, "B", detail) }
              else if stage == "context" { XCTAssertEqual(normalized, "A", detail) }
              else if stage == "afterWord" { XCTAssertTrue(normalized.hasPrefix("A") && normalized.count == 2, detail) }
              else { XCTAssertTrue(normalized.hasPrefix("A") && normalized.hasSuffix(text) && normalized.count == text.count + 2, detail) }
            }
            XCTAssertFalse(board.hasPendingAsynchronousInput, detail)
            rows.append(["layout": style.rawValue, "text": text, "stage": stage, "mutation": mutation,
                         "visible": visible, "reached": reached, "writes": doc.insertionTimes.count,
                         "cursor": doc.cursorOffsets, "result": doc.text])
          }
        }
      }
    }
    XCTAssertEqual(rows.count, 48)
    let trace = XCTAttachment(data: try JSONSerialization.data(withJSONObject: rows), uniformTypeIdentifier: "public.json")
    trace.name = "nine-key-custom-sidebar-editor.json"
    trace.lifetime = .keepAlways
    add(trace)
  }

  func testActualSymbolPanelDeleteAndInsertCannotOperateOnAnotherEditorOrNewPanel() async throws {
    let previous = InputSchemePreference.scheme
    let key = TouchKeyLayoutStyle.nineKeyDocumentKey
    let preferences = MetasequoiaInputSessionBridge.loadSharedPreferences() ?? [:]
    let mirror = TouchKeyLayoutStyle.mirrored
    let online = CandidateTranslationPreference.onlineEnabled
    let defaults = KeyboardFeedbackPreference.defaults
    let recentKey = KeyboardSymbolRecents.key
    let previousRecents = defaults.object(forKey: recentKey)
    defer {
      InputSchemePreference.scheme = previous
      _ = MetasequoiaInputSessionBridge.updateSharedPreferences { $0[key] = preferences[key] }
      TouchKeyLayoutStyle.mirrored = mirror
      CandidateTranslationPreference.onlineEnabled = online
      defaults.set(previousRecents, forKey: recentKey)
    }
    CandidateTranslationPreference.onlineEnabled = false
    defaults.set([String](), forKey: recentKey)
    let doc = BoundaryDocument()
    try attachBoundaryDocument(doc)
    var rows = [[String: Any]]()
    for style: TouchNineKeyStyle in [.standard, .iosNative] {
      XCTAssertTrue(MetasequoiaInputSessionBridge.updateSharedPreferences { $0[key] = style.rawValue })
      TouchKeyLayoutStyle.mirrored = TouchKeyLayoutStyle(nineKey: style)
      let board = controller(.nineKey)
      defer {
        board.closeKeyboardPicker(animateCandidatePanel: false)
        board.viewWillDisappear(false)
        board.viewDidDisappear(false)
      }
      if !board.isChineseMode { board.toggleInputMode(rememberChoice: false) }
      try board.session.resumeDictionarySession()
      _ = board.session.setLearningEnabled(false)
      _ = board.session.setPrivateSession(true)
      XCTAssertEqual(board.activeKeyLayoutStyle.nineKey, style)
      func shown(_ target: UIView) -> Bool {
        var view: UIView? = target
        while let node = view {
          if node.isHidden || node.alpha < 0.01 { return false }
          if node === board.view { return true }
          view = node.superview
        }
        return false
      }
      let identifier = style == .standard ? "symbolPanelKey" : "iosNativeNineKeySymbols"
      let openButton = try XCTUnwrap(descendants(board.view).compactMap { $0 as? UIButton }
        .first { $0.accessibilityIdentifier == identifier })
      func open() throws -> KeyboardSymbolPanelView {
        board.view.layoutIfNeeded()
        XCTAssertTrue(shown(openButton))
        openButton.sendActions(for: .primaryActionTriggered)
        return try XCTUnwrap(board.symbolPanel)
      }
      for action in ["insert", "delete"] {
        let keyID = action == "insert" ? "symbolKey_，" : "symbolDeleteKey"
        for scenario in ["same", "blindFocus", "notifiedFocus", "credential", "unknown", "reopenedSame", "reopenedOther"] {
          board.closeKeyboardPicker(animateCandidatePanel: false)
          defaults.set([String](), forKey: recentKey)
          doc.documentIdentifier = UUID()
          doc.text = "AB"
          doc.hidesDocumentIdentifier = false
          doc.textContentType = nil
          doc.insertionTimes.removeAll(keepingCapacity: true)
          doc.beforeReadsAtFirstDelete = nil
          board.ownEditEcho.reset()
          board.textDidChange(nil)
          let initial = try open()
          let target = try XCTUnwrap(descendants(initial).compactMap { $0 as? UIButton }
            .first { $0.accessibilityIdentifier == keyID })
          let initiallyVisible = shown(target)
          XCTAssertTrue(initiallyVisible && target.isUserInteractionEnabled)
          var replacement: KeyboardSymbolPanelView?
          if ["blindFocus", "notifiedFocus", "reopenedOther"].contains(scenario) {
            doc.documentIdentifier = UUID()
            doc.text = "XY"
            if scenario == "notifiedFocus" { board.textDidChange(nil) }
          } else if scenario == "credential" {
            doc.textContentType = .oneTimeCode
          } else if scenario == "unknown" {
            doc.hidesDocumentIdentifier = true
          }
          if scenario.hasPrefix("reopened") {
            board.closeKeyboardPicker(animateCandidatePanel: false)
            replacement = try open()
            XCTAssertFalse(replacement === initial)
          }
          target.sendActions(for: .primaryActionTriggered)
          let detail = "\(style.rawValue)/\(action)/\(scenario)"
          let didDelete = doc.beforeReadsAtFirstDelete != nil
          let writes = doc.insertionTimes.count
          let panel = board.symbolPanel
          let recent = KeyboardSymbolRecents.stored.contains("，")
          XCTAssertEqual(recent, scenario == "same" && action == "insert", detail)
          if scenario == "same" {
            XCTAssertEqual(doc.text, action == "insert" ? "AB，" : "A", detail)
            XCTAssertEqual(writes, action == "insert" ? 1 : 0, detail)
            XCTAssertEqual(didDelete, action == "delete", detail)
            if action == "insert" { XCTAssertNil(panel, detail) }
            else { XCTAssertTrue(panel === initial, detail) }
          } else {
            XCTAssertEqual(writes, 0, detail)
            XCTAssertFalse(didDelete, detail)
            XCTAssertEqual(doc.text, ["blindFocus", "notifiedFocus", "reopenedOther"].contains(scenario) ? "XY" : "AB", detail)
            if let replacement { XCTAssertTrue(panel === replacement, detail) }
            else { XCTAssertNil(panel, detail) }
          }
          rows.append(["layout": style.rawValue, "action": action, "scenario": scenario,
                       "visibility": initiallyVisible, "deleted": didDelete, "writes": writes, "body": doc.text,
                       "initialRetained": panel === initial, "replacementRetained": replacement != nil && panel === replacement,
                       "closed": panel == nil, "recent": recent])
        }
      }
    }
    XCTAssertEqual(rows.count, 28)
    let trace = XCTAttachment(data: try JSONSerialization.data(withJSONObject: rows), uniformTypeIdentifier: "public.json")
    trace.name = "nine-key-stale-symbol-panel-actions.json"
    trace.lifetime = .keepAlways
    add(trace)
  }

  func testReusedLargeSymbolButtonsPreserveFreshSelectionAndRejectOldTouches() async throws {
    let previous = InputSchemePreference.scheme
    let key = TouchKeyLayoutStyle.nineKeyDocumentKey
    let prior = MetasequoiaInputSessionBridge.loadSharedPreferences()?[key]
    let mirror = TouchKeyLayoutStyle.mirrored
    let online = CandidateTranslationPreference.onlineEnabled
    let defaults = KeyboardFeedbackPreference.defaults
    let savedRecents = defaults.object(forKey: KeyboardSymbolRecents.key)
    defer {
      InputSchemePreference.scheme = previous
      _ = MetasequoiaInputSessionBridge.updateSharedPreferences { $0[key] = prior }
      TouchKeyLayoutStyle.mirrored = mirror
      CandidateTranslationPreference.onlineEnabled = online
      defaults.set(savedRecents, forKey: KeyboardSymbolRecents.key)
    }
    CandidateTranslationPreference.onlineEnabled = false
    defaults.set([String](), forKey: KeyboardSymbolRecents.key)
    let doc = BoundaryDocument()
    try attachBoundaryDocument(doc)
    var checks = 0
    var recycled = 0
    for style: TouchNineKeyStyle in [.standard, .iosNative] {
      for width: CGFloat in [360, 428] {
        XCTAssertTrue(MetasequoiaInputSessionBridge.updateSharedPreferences { $0[key] = style.rawValue })
        TouchKeyLayoutStyle.mirrored = TouchKeyLayoutStyle(nineKey: style)
        let board = controller(.nineKey, width: width)
        defer {
          board.closeKeyboardPicker(animateCandidatePanel: false)
          board.viewWillDisappear(false)
          board.viewDidDisappear(false)
        }
        if !board.isChineseMode { board.toggleInputMode(rememberChoice: false) }
        try board.session.resumeDictionarySession()
        _ = board.session.setLearningEnabled(false)
        _ = board.session.setPrivateSession(true)
        doc.documentIdentifier = UUID()
        doc.text = "A"
        doc.textContentType = nil
        doc.hidesDocumentIdentifier = false
        doc.insertionTimes.removeAll(keepingCapacity: true)
        board.textDidChange(nil)
        let keyID = style == .standard ? "symbolPanelKey" : "iosNativeNineKeySymbols"
        let open = try XCTUnwrap(descendants(board.view).first { $0.accessibilityIdentifier == keyID } as? UIButton)
        open.sendActions(for: .primaryActionTriggered)
        let panel = try XCTUnwrap(board.symbolPanel)
        board.view.layoutIfNeeded()
        XCTAssertFalse(descendants(panel).contains { $0 is UICollectionView }, "small common category retains its original grid")
        let categories = try XCTUnwrap(descendants(panel).first { $0.accessibilityIdentifier == "symbolCategories" } as? UIScrollView)
        let letterKey = try XCTUnwrap(descendants(categories).compactMap { $0 as? UIButton }
          .last { $0.title(for: .normal) == "字母" })
        categories.scrollRectToVisible(letterKey.convert(letterKey.bounds, to: categories), animated: false)
        board.view.layoutIfNeeded()
        XCTAssertTrue(categories.bounds.intersects(letterKey.convert(letterKey.bounds, to: categories)))
        letterKey.sendActions(for: .primaryActionTriggered)
        for _ in 0..<300 where panel.shownSymbols.isEmpty { try await Task.sleep(nanoseconds: 2_000_000) }
        board.view.layoutIfNeeded()
        let values = panel.shownSymbols
        XCTAssertGreaterThan(values.count, 500)
        let collection = try XCTUnwrap(descendants(panel).compactMap { $0 as? UICollectionView }.first { !$0.isHidden })
        let rows = KeyboardSymbolPanelView.rows(values)
        XCTAssertEqual(collection.contentSize.height, CGFloat(rows.count * 47 - 1), accuracy: 0.5)
        func activeButtons() -> [UIButton] {
          collection.visibleCells.flatMap { descendants($0).compactMap { $0 as? UIButton } }.filter {
            !$0.isHidden && $0.accessibilityIdentifier?.utf8.starts(with: "symbolKey_".utf8) == true
          }
        }
        let top = activeButtons()
        XCTAssertLessThan(top.count, 60)
        let held = top.map { button -> (UIButton, String) in
          let id = button.accessibilityIdentifier ?? ""
          button.sendActions(for: .touchDown)
          return (button, id)
        }
        for fraction in [0.4, 0.75, 1.0] {
          let bottom = max(0, collection.contentSize.height - collection.bounds.height)
          collection.setContentOffset(CGPoint(x: 0, y: bottom * fraction), animated: false)
          collection.layoutIfNeeded()
          board.view.layoutIfNeeded()
        }
        let lastID = "symbolKey_" + values[values.count - 1]
        let currentLast = try XCTUnwrap(activeButtons().first { $0.accessibilityIdentifier == lastID })
        if let stale = held.first(where: { $0.0.accessibilityIdentifier != nil && $0.0.accessibilityIdentifier != $0.1 }) {
          stale.0.sendActions(for: .primaryActionTriggered)
          XCTAssertTrue(doc.insertionTimes.isEmpty, "a physical button reused after touch-down cannot type its new symbol")
          XCTAssertTrue(board.symbolPanel === panel)
          recycled += 1
        }
        currentLast.sendActions(for: .touchDown)
        currentLast.sendActions(for: .primaryActionTriggered)
        XCTAssertEqual(doc.insertionTimes.count, 1)
        XCTAssertTrue(doc.text.hasSuffix(values[values.count - 1]))
        XCTAssertNil(board.symbolPanel)
        checks += 1
      }
    }
    XCTAssertEqual(checks, 4)
    XCTAssertGreaterThan(recycled, 0, "at least one held physical button must have been reused for a different symbol")
  }

  func testLargeSymbolSearchKeepsFreshResultsTouchesAndThreshold() async throws {
    let sixtyOne = (0..<61).map { "甲\($0)" }
    let sixty = (0..<60).map { "乙\($0)" }
    let oneTen = (0..<110).map { "丙\($0)" }
    for width: CGFloat in [360, 428] {
      var picks = [String]()
      var requestedClose = 0
      let panel = KeyboardSymbolPanelView(catalog: .init(parents: { [] }, symbols: { _ in [] }, search: { q in
        switch q {
        case "a": Thread.sleep(forTimeInterval: 0.015); return sixtyOne
        case "ab": return sixty
        case "b": return oneTen
        default: return []
        }
      }), onInsert: { picks.append($0) }, onDelete: {}, onClose: { requestedClose += 1 })
      panel.frame = CGRect(x: 0, y: 0, width: width, height: 260)
      panel.layoutIfNeeded()
      func button(_ id: String) throws -> UIButton {
        try XCTUnwrap(descendants(panel).compactMap { $0 as? UIButton }
          .first { $0.accessibilityIdentifier == id })
      }
      func tap(_ id: String) throws {
        try button(id).sendActions(for: .primaryActionTriggered)
      }
      func liveGrid() throws -> UIScrollView {
        panel.layoutIfNeeded()
        let grids = descendants(panel).compactMap { $0 as? UIScrollView }
          .filter { !$0.isHidden && $0.accessibilityIdentifier == "symbolGrid" }
        XCTAssertEqual(grids.count, 1)
        return try XCTUnwrap(grids.first)
      }
      func wait(_ expected: [String]) async throws {
        for _ in 0..<100 where panel.shownSymbols != expected { try await Task.sleep(nanoseconds: 2_000_000) }
        XCTAssertEqual(panel.shownSymbols, expected)
        panel.layoutIfNeeded()
      }

      try tap("symbolSearchKey")
      try tap("symbolLockKey")
      try tap("symbolSearchKey-a")
      try tap("symbolSearchKey-b")
      try await wait(sixty)
      XCTAssertEqual(panel.searchQuery, "ab", "the slow earlier query must not replace the newer result")
      XCTAssertFalse(try liveGrid() is UICollectionView)
      XCTAssertEqual(try liveGrid().contentOffset.y, 0)
      try tap("symbolKey_乙0")
      XCTAssertEqual(picks, ["乙0"])
      try tap("symbolSearchDelete")
      try await wait(sixtyOne)
      XCTAssertEqual(panel.searchQuery, "a")
      XCTAssertTrue(try liveGrid() is UICollectionView)
      let held = try button("symbolKey_甲0")
      held.sendActions(for: .touchDown)
      try tap("symbolSearchKey-b")
      try await wait(sixty)
      held.sendActions(for: .primaryActionTriggered)
      XCTAssertEqual(picks, ["乙0"], "a held old large-result key cannot act after a new small query")
      try tap("symbolSearchDelete")
      try tap("symbolSearchDelete")
      XCTAssertEqual(panel.searchQuery, "")
      try tap("symbolSearchKey-b")
      try await wait(oneTen)
      XCTAssertTrue(try liveGrid() is UICollectionView)
      try tap("symbolKey_丙0")
      XCTAssertEqual(picks, ["乙0", "丙0"])
      XCTAssertEqual(requestedClose, 0, "locking still retains search during real activation")

      try tap("symbolSearchKey-a")
      let status = try XCTUnwrap(descendants(panel).first { $0.accessibilityIdentifier == "symbolSearchStatus" } as? UILabel)
      for _ in 0..<100 where status.isHidden { try await Task.sleep(nanoseconds: 2_000_000) }
      XCTAssertEqual(panel.searchQuery, "ba")
      XCTAssertTrue(panel.shownSymbols.isEmpty)
      XCTAssertFalse(status.isHidden)
      XCTAssertEqual(status.text, "没有找到相关符号")
      XCTAssertFalse(try liveGrid() is UICollectionView)
      try tap("closeSymbolPanel")
      XCTAssertNil(panel.searchQuery)
      XCTAssertTrue(status.isHidden)
      XCTAssertEqual(panel.shownSymbols, KeyboardSymbolPanelView.categories[0].symbols)
      XCTAssertFalse(try liveGrid() is UICollectionView)
      XCTAssertEqual(requestedClose, 0, "back exits the search before closing the panel")
    }
  }

  func testActualEmojiPickerCannotCommitDeleteOrCloseAcrossEditors() async throws {
    let priorScheme = InputSchemePreference.scheme
    let prefKey = TouchKeyLayoutStyle.nineKeyDocumentKey
    let previous = MetasequoiaInputSessionBridge.loadSharedPreferences()?[prefKey]
    let mirror = TouchKeyLayoutStyle.mirrored
    let online = CandidateTranslationPreference.onlineEnabled
    let pangu = KeyboardLayoutPreference.autoSpaceCjkLatin
    let defaults = KeyboardFeedbackPreference.defaults
    let emojiKey = KeyboardEmojiRecents.key
    let faceKey = KeyboardKaomojiRecents.key
    let priorEmoji = defaults.object(forKey: emojiKey)
    let priorFaces = defaults.object(forKey: faceKey)
    let emojis = ["🙂", "🙃"]
    let faces = ["(^_^)", "O(∩_∩)O嗯！"]
    defer {
      InputSchemePreference.scheme = priorScheme
      _ = MetasequoiaInputSessionBridge.updateSharedPreferences { $0[prefKey] = previous }
      TouchKeyLayoutStyle.mirrored = mirror
      CandidateTranslationPreference.onlineEnabled = online
      KeyboardLayoutPreference.autoSpaceCjkLatin = pangu
      defaults.set(priorEmoji, forKey: emojiKey)
      defaults.set(priorFaces, forKey: faceKey)
    }
    CandidateTranslationPreference.onlineEnabled = false
    KeyboardLayoutPreference.autoSpaceCjkLatin = true
    let doc = BoundaryDocument()
    try attachBoundaryDocument(doc)
    var checks = 0
    for style: TouchNineKeyStyle in [.standard, .iosNative] {
      XCTAssertTrue(MetasequoiaInputSessionBridge.updateSharedPreferences { $0[prefKey] = style.rawValue })
      TouchKeyLayoutStyle.mirrored = TouchKeyLayoutStyle(nineKey: style)
      let board = controller(.nineKey)
      defer {
        board.closeKeyboardPicker(animateCandidatePanel: false)
        board.viewWillDisappear(false)
        board.viewDidDisappear(false)
      }
      if !board.isChineseMode { board.toggleInputMode(rememberChoice: false) }
      try board.session.resumeDictionarySession()
      _ = board.session.setLearningEnabled(false)
      _ = board.session.setPrivateSession(true)
      XCTAssertEqual(board.activeKeyLayoutStyle.nineKey, style)
      func shown(_ target: UIView) -> Bool {
        var view: UIView? = target
        while let node = view {
          if node.isHidden || node.alpha < 0.01 { return false }
          if node === board.view { return true }
          view = node.superview
        }
        return false
      }
      func open() throws -> KeyboardEmojiPickerView {
        board.view.layoutIfNeeded()
        let liveControls = descendants(board.view).compactMap { $0 as? UIControl }.filter { shown($0) }
        if let emoji = liveControls.first(where: { $0.accessibilityIdentifier == "emojiShortcut" }) {
          emoji.sendActions(for: .primaryActionTriggered)
        } else {
          let more = try XCTUnwrap(liveControls.first { $0.accessibilityIdentifier == "moreShortcut" })
          more.sendActions(for: .primaryActionTriggered)
          board.view.layoutIfNeeded()
          let tile = try XCTUnwrap(descendants(board.view).compactMap { $0 as? UIControl }
            .first { $0.accessibilityIdentifier == "moreCard-表情" && shown($0) })
          tile.sendActions(for: .primaryActionTriggered)
        }
        board.view.layoutIfNeeded()
        return try XCTUnwrap(board.emojiPicker)
      }
      for action in ["emoji", "kaomoji", "delete", "return"] {
        let baseScenarios = ["same", "blindFocus", "notifiedFocus", "credential", "unknown", "reopenedSame", "reopenedOther"]
        let insertionScenarios = action == "kaomoji" ? ["midReadFocus", "midReadCredential"] : []
        for scenario in baseScenarios + insertionScenarios {
          board.closeKeyboardPicker(animateCandidatePanel: false)
          defaults.set(emojis, forKey: emojiKey)
          defaults.set(faces, forKey: faceKey)
          doc.documentIdentifier = UUID()
          doc.text = "AB"
          doc.hidesDocumentIdentifier = false
          doc.textContentType = nil
          doc.insertionTimes.removeAll(keepingCapacity: true)
          doc.beforeReadsAtFirstDelete = nil
          board.ownEditEcho.reset()
          board.textDidChange(nil)
          let initial = try open()
          var perform: () -> Void
          var symbol = ""
          if action == "emoji" || action == "kaomoji" {
            if action == "kaomoji" {
              let tab = try XCTUnwrap(descendants(initial).compactMap { $0 as? UIButton }
                .first { $0.accessibilityLabel == "最近颜文字" })
              tab.sendActions(for: .primaryActionTriggered)
            }
            initial.layoutIfNeeded()
            let collection = try XCTUnwrap(descendants(initial).first { $0.accessibilityIdentifier == "emojiGrid" } as? UICollectionView)
            let index = IndexPath(item: 1, section: 0)
            symbol = (action == "emoji" ? emojis : faces)[1]
            let cell = try XCTUnwrap(collection.cellForItem(at: index))
            XCTAssertTrue(shown(cell) && collection.bounds.intersects(cell.frame))
            XCTAssertEqual(cell.accessibilityLabel, symbol)
            perform = { initial.collectionView(collection, didSelectItemAt: index) }
          } else {
            let id = action == "delete" ? "emojiDeleteKey" : "closeEmojiPicker"
            let button = try XCTUnwrap(descendants(initial).compactMap { $0 as? UIControl }
              .first { $0.accessibilityIdentifier == id })
            XCTAssertTrue(shown(button) && button.isUserInteractionEnabled)
            perform = { button.sendActions(for: .primaryActionTriggered) }
          }
          let focusChanged = ["blindFocus", "notifiedFocus", "reopenedOther", "midReadFocus"].contains(scenario)
          if focusChanged && scenario != "midReadFocus" {
            doc.documentIdentifier = UUID()
            doc.text = "XY"
            if scenario == "notifiedFocus" { board.textDidChange(nil) }
          } else if scenario == "credential" {
            doc.textContentType = .oneTimeCode
          } else if scenario == "unknown" {
            doc.hidesDocumentIdentifier = true
          }
          var replacement: KeyboardEmojiPickerView?
          if scenario.hasPrefix("reopened") {
            board.closeKeyboardPicker(animateCandidatePanel: false)
            replacement = try open()
            XCTAssertFalse(replacement === initial)
          }
          if scenario.hasPrefix("midRead") {
            doc.afterNextBeforeRead = {
              if scenario == "midReadFocus" {
                doc.documentIdentifier = UUID()
                doc.text = "XY"
              } else {
                doc.textContentType = .oneTimeCode
              }
            }
          }
          let beforePressReads = doc.readsBeforeCursor
          perform()
          if scenario == "same" && action == "emoji" {
            XCTAssertEqual(doc.readsBeforeCursor, beforePressReads, "a pictograph does not invoke Pangu context")
          }
          if scenario.hasPrefix("midRead") {
            XCTAssertNil(doc.afterNextBeforeRead, "the editor must change inside the actual before-cursor read")
          }
          let deletes = doc.beforeReadsAtFirstDelete != nil
          let inserts = doc.insertionTimes.count
          let panel = board.emojiPicker
          let recentEmoji = KeyboardEmojiRecents.stored
          let recentFaces = KeyboardKaomojiRecents.stored
          let detail = "\(style.rawValue)/\(action)/\(scenario)"
          if scenario == "same" {
            XCTAssertEqual(doc.text, action == "delete" ? "A" : "AB" + symbol, detail)
            XCTAssertEqual(inserts, symbol.isEmpty ? 0 : 1, detail)
            XCTAssertEqual(deletes, action == "delete", detail)
            XCTAssertEqual(recentEmoji, action == "emoji" ? Array(emojis.reversed()) : emojis, detail)
            XCTAssertEqual(recentFaces, action == "kaomoji" ? Array(faces.reversed()) : faces, detail)
            XCTAssertEqual(panel == nil, action == "return", detail)
          } else {
            XCTAssertEqual(doc.text, focusChanged ? "XY" : "AB", detail)
            XCTAssertEqual(inserts, 0, detail)
            XCTAssertFalse(deletes, detail)
            XCTAssertEqual(recentEmoji, emojis, detail)
            XCTAssertEqual(recentFaces, faces, detail)
            if let replacement { XCTAssertTrue(panel === replacement, detail) }
            else { XCTAssertNil(panel, detail) }
          }
          checks += 1
        }
      }
    }
    XCTAssertEqual(checks, 60)
  }

  func testActualNineKeyEmojiToolbarOpeningKeepsPendingDigitInItsEditor() async throws {
    let previous = InputSchemePreference.scheme
    let key = TouchKeyLayoutStyle.nineKeyDocumentKey
    let preferences = MetasequoiaInputSessionBridge.loadSharedPreferences() ?? [:]
    let mirror = TouchKeyLayoutStyle.mirrored
    let toolbarKey = TouchToolbarPreference.key
    var toolbar = TouchToolbarPreference(in: preferences)
    toolbar.emoji = true
    let autoSpacing = KeyboardLayoutPreference.autoSpaceCjkLatin
    let online = CandidateTranslationPreference.onlineEnabled
    let defaults = KeyboardFeedbackPreference.defaults
    let recentKey = KeyboardEmojiRecents.key
    let previousRecents = defaults.object(forKey: recentKey)
    defer {
      InputSchemePreference.scheme = previous
      _ = MetasequoiaInputSessionBridge.updateSharedPreferences { $0[key] = preferences[key]; $0[toolbarKey] = preferences[toolbarKey] }
      TouchKeyLayoutStyle.mirrored = mirror
      KeyboardLayoutPreference.autoSpaceCjkLatin = autoSpacing
      CandidateTranslationPreference.onlineEnabled = online
      defaults.set(previousRecents, forKey: recentKey)
    }
    KeyboardLayoutPreference.autoSpaceCjkLatin = true
    CandidateTranslationPreference.onlineEnabled = false
    defaults.set(["🙂"], forKey: recentKey)
    let doc = BoundaryDocument()
    try attachBoundaryDocument(doc)
    var checks = 0
    for style: TouchNineKeyStyle in [.standard, .iosNative] {
      XCTAssertTrue(MetasequoiaInputSessionBridge.updateSharedPreferences { $0[key] = style.rawValue; $0[toolbarKey] = toolbar.documentValue })
      TouchKeyLayoutStyle.mirrored = TouchKeyLayoutStyle(nineKey: style)
      let board = controller(.nineKey)
      defer {
        doc.afterNextBeforeRead = nil
        board.closeKeyboardPicker(animateCandidatePanel: false)
        board.viewWillDisappear(false)
        board.viewDidDisappear(false)
      }
      if !board.isChineseMode { board.toggleInputMode(rememberChoice: false) }
      try board.session.resumeDictionarySession()
      _ = board.session.setLearningEnabled(false)
      _ = board.session.setPrivateSession(true)
      board.asynchronousInputEnabled = true
      board.candidateTransitionStyle = .none
      XCTAssertEqual(board.activeKeyLayoutStyle.nineKey, style)
      func shown(_ target: UIView) -> Bool {
        var view: UIView? = target
        while let node = view {
          if node.isHidden || node.alpha < 0.01 { return false }
          if node === board.view { return true }
          view = node.superview
        }
        return false
      }
      let button = try XCTUnwrap(descendants(board.view).compactMap { $0 as? UIButton }
        .first { $0.accessibilityIdentifier == "emojiShortcut" })
      for sequence in ["6"] {
        for scenario in ["same", "idle", "beforeKey", "spacingFocus", "spacingCredential", "spacingUnknown"] {
          doc.afterNextBeforeRead = nil
          board.closeKeyboardPicker(animateCandidatePanel: false)
          board.render(board.discardComposition())
          board.clearSmartPunctuationArming()
          doc.documentIdentifier = UUID()
          doc.text = "A"
          doc.textContentType = nil
          doc.hidesDocumentIdentifier = false
          doc.insertionTimes.removeAll(keepingCapacity: true)
          board.ownEditEcho.reset()
          board.textDidChange(nil)
          if scenario != "idle" {
            try XCTUnwrap(board.nineKeyTapDigitButton(for: String(try XCTUnwrap(sequence.last))))
              .sendActions(for: .primaryActionTriggered)
            XCTAssertTrue(board.hasPendingAsynchronousInput)
            XCTAssertEqual(board.asynchronousInputDocument, doc.documentIdentifier)
          }
          var reached = false
          if scenario == "beforeKey" {
            doc.documentIdentifier = UUID()
            doc.text = "B"
          } else if scenario.hasPrefix("spacing") {
            doc.afterNextBeforeRead = {
              reached = true
              if scenario.hasSuffix("Focus") { doc.documentIdentifier = UUID(); doc.text = "B" }
              else if scenario.hasSuffix("Credential") { doc.textContentType = .oneTimeCode }
              else { doc.hidesDocumentIdentifier = true }
            }
          }
          let center = button.convert(CGPoint(x: button.bounds.midX, y: button.bounds.midY), to: board.view)
          let hit = board.view.hitTest(center, with: nil)
          let visible = shown(button) && button.isUserInteractionEnabled && !button.bounds.isEmpty
            && (hit === button || hit?.isDescendant(of: button) == true)
          if visible { button.sendActions(for: .primaryActionTriggered) }
          else { doc.afterNextBeforeRead = nil }
          let pendingAtReturn = board.hasPendingAsynchronousInput
          if visible {
            try await waitForNineKeyRefresh(board)
            board.flushDeferredInputSnapshot()
          }
          let activePanel = board.emojiPicker != nil
          let detail = "\(style.rawValue)/\(sequence)/\(scenario)"
          XCTAssertTrue(visible, detail)
          XCTAssertFalse(pendingAtReturn, detail)
          if scenario == "same" {
            XCTAssertTrue(activePanel, detail)
            XCTAssertEqual(doc.insertionTimes.count, 1, detail)
            XCTAssertTrue(doc.text.hasPrefix("A") && doc.text.contains { !$0.isASCII }, detail)
          } else if scenario == "beforeKey" || scenario == "idle" {
            XCTAssertTrue(activePanel, detail)
            XCTAssertTrue(doc.insertionTimes.isEmpty, detail)
            XCTAssertEqual(doc.text, scenario == "idle" ? "A" : "B", detail)
          } else {
            XCTAssertTrue(reached, detail)
            XCTAssertFalse(activePanel, detail)
            XCTAssertTrue(doc.insertionTimes.isEmpty, detail)
            XCTAssertEqual(doc.text, scenario.hasSuffix("Focus") ? "B" : "A", detail)
          }
          checks += 1
          if scenario == "beforeKey" {
            let picker = try XCTUnwrap(board.emojiPicker)
            let grid = try XCTUnwrap(descendants(picker).first { $0.accessibilityIdentifier == "emojiGrid" } as? UICollectionView)
            let index = IndexPath(item: 0, section: 0)
            board.view.layoutIfNeeded()
            picker.layoutIfNeeded()
            XCTAssertEqual(grid.cellForItem(at: index)?.accessibilityLabel, "🙂")
            picker.collectionView(grid, didSelectItemAt: index)
            XCTAssertEqual(doc.text, "B🙂", "the freshly opened picker still inserts its own Emoji in the new editor")
          }
        }
      }
    }
    XCTAssertEqual(checks, 12)
  }

  func testRapidSymbolSearchOnlyReadsLatestQueuedResultOrCategory() async throws {
    final class Calls: @unchecked Sendable {
      private let lock = NSLock()
      private var calls = [String]()
      func add(_ key: String) {
        lock.lock()
        calls.append(key)
        lock.unlock()
      }
      func all() -> [String] {
        lock.lock()
        defer { lock.unlock() }
        return calls
      }
    }
    var checks = 0
    for scenario in ["fast", "exit", "normal"] {
      for iteration in 0..<2 {
        let log = Calls()
        let gate = DispatchSemaphore(value: 0)
        defer { gate.signal() }
        var inserted = [String]()
        var closes = 0
        let panel = KeyboardSymbolPanelView(
          catalog: .init(parents: { ["队列目录"] }, symbols: { key in
            log.add("browse:" + key)
            return ["◆", "◇"]
          }, search: { query in
            log.add(query)
            if query == "a" && scenario != "normal" {
              _ = gate.wait(timeout: .now() + 2)
            }
            Thread.sleep(forTimeInterval: 0.006)
            return ["样本" + query]
          }),
          onInsert: { inserted.append($0) }, onDelete: {}, onClose: { closes += 1 })
        panel.frame = CGRect(x: 0, y: 0, width: iteration.isMultiple(of: 2) ? 360 : 428, height: 260)
        panel.layoutIfNeeded()
        func press(_ identifier: String) throws {
          let value = try XCTUnwrap(descendants(panel).compactMap { $0 as? UIButton }
            .first { $0.accessibilityIdentifier == identifier })
          value.sendActions(for: .primaryActionTriggered)
        }
        func waitForSymbols(_ expected: [String]) async throws {
          for _ in 0..<200 where panel.shownSymbols != expected {
            try await Task.sleep(nanoseconds: 1_000_000)
          }
          XCTAssertEqual(panel.shownSymbols, expected)
        }
        try press("symbolSearchKey")
        try press("symbolSearchKey-a")
        for _ in 0..<100 where log.all().isEmpty { try await Task.sleep(nanoseconds: 1_000_000) }
        XCTAssertEqual(log.all(), ["a"])
        if scenario == "normal" {
          try await waitForSymbols(["样本a"])
        }
        try press("symbolSearchKey-b")
        if scenario == "normal" { try await waitForSymbols(["样本ab"]) }
        try press("symbolSearchKey-c")
        if scenario == "normal" { try await waitForSymbols(["样本abc"]) }
        try press("symbolSearchKey-d")
        var result = ["样本abcd"]
        if scenario == "exit" {
          try press("closeSymbolPanel")
          let category = try XCTUnwrap(descendants(panel).compactMap { $0 as? UIButton }
            .first { $0.title(for: .normal) == "队列目录" })
          category.sendActions(for: .primaryActionTriggered)
          result = ["◆", "◇"]
        }
        gate.signal()
        try await waitForSymbols(result)
        XCTAssertEqual(panel.searchQuery, scenario == "exit" ? nil : "abcd")
        XCTAssertTrue(inserted.isEmpty)
        XCTAssertEqual(closes, 0)
        let expected = scenario == "fast" ? ["a", "abcd"]
          : scenario == "exit" ? ["a", "browse:队列目录"] : ["a", "ab", "abc", "abcd"]
        XCTAssertEqual(log.all(), expected)
        checks += 1
      }
    }
    XCTAssertEqual(checks, 6)
  }

  func testActualCommonPhraseCannotWriteOutsideItsOriginalEditorOrPanel() async throws {
    let previous = InputSchemePreference.scheme
    let prefKey = TouchKeyLayoutStyle.nineKeyDocumentKey
    let prior = MetasequoiaInputSessionBridge.loadSharedPreferences()?[prefKey]
    let mirror = TouchKeyLayoutStyle.mirrored
    let pangu = KeyboardLayoutPreference.autoSpaceCjkLatin
    defer {
      InputSchemePreference.scheme = previous
      _ = MetasequoiaInputSessionBridge.updateSharedPreferences { $0[prefKey] = prior }
      TouchKeyLayoutStyle.mirrored = mirror
      KeyboardLayoutPreference.autoSpaceCjkLatin = pangu
    }
    KeyboardLayoutPreference.autoSpaceCjkLatin = true
    let doc = BoundaryDocument()
    try attachBoundaryDocument(doc)
    var checks = 0
    let phrase = "合成短语\n第二行"
    for style: TouchNineKeyStyle in [.standard, .iosNative] {
      XCTAssertTrue(MetasequoiaInputSessionBridge.updateSharedPreferences { $0[prefKey] = style.rawValue })
      TouchKeyLayoutStyle.mirrored = TouchKeyLayoutStyle(nineKey: style)
      let board = controller(.nineKey)
      defer {
        board.closeKeyboardPicker(animateCandidatePanel: false)
        board.viewWillDisappear(false)
        board.viewDidDisappear(false)
      }
      if !board.isChineseMode { board.toggleInputMode(rememberChoice: false) }
      try board.session.resumeDictionarySession()
      _ = board.session.setLearningEnabled(false)
      _ = board.session.setPrivateSession(true)
      board.asynchronousInputEnabled = true
      board.candidateTransitionStyle = .none
      XCTAssertEqual(board.activeKeyLayoutStyle.nineKey, style)
      func present(_ text: String) throws -> KeyboardPhrasesView {
        // Do not read the stored phrases or the pasteboard; inject one synthetic phrase into the actual panel.
        board.presentPhrases(.success([.init(id: "fixture-phrase", text: text, pack: nil)]))
        board.view.layoutIfNeeded()
        return try XCTUnwrap(board.phrasesPanel)
      }
      for pending in [false, true] {
        for scenario in ["same", "blindFocus", "notifiedFocus", "credential", "unknown", "midReadFocus",
                         "midReadCredential", "reopenedSame", "reopenedOther"] {
          doc.afterNextBeforeRead = nil
          board.closeKeyboardPicker(animateCandidatePanel: false)
          board.render(board.discardComposition())
          doc.documentIdentifier = UUID()
          doc.text = "A"
          doc.hidesDocumentIdentifier = false
          doc.textContentType = nil
          doc.insertionTimes.removeAll(keepingCapacity: true)
          board.ownEditEcho.reset()
          board.textDidChange(nil)
          if pending {
            try XCTUnwrap(board.nineKeyTapDigitButton(for: "6")).sendActions(for: .primaryActionTriggered)
            XCTAssertTrue(board.hasPendingAsynchronousInput)
          }
          let initial = try present(phrase)
          let row = try XCTUnwrap(descendants(initial).compactMap { $0 as? UIControl }
            .first { $0.accessibilityIdentifier == "phraseRow-0" })
          let point = row.convert(CGPoint(x: row.bounds.midX, y: row.bounds.midY), to: board.view)
          let hit = board.view.hitTest(point, with: nil)
          XCTAssertTrue(hit === row || hit?.isDescendant(of: row) == true)
          let makesNewBody = ["blindFocus", "notifiedFocus", "reopenedOther", "midReadFocus"].contains(scenario)
          if makesNewBody && scenario != "midReadFocus" {
            doc.documentIdentifier = UUID()
            doc.text = "B"
            if scenario == "notifiedFocus" { board.textDidChange(nil) }
          } else if scenario == "credential" {
            doc.textContentType = .oneTimeCode
          } else if scenario == "unknown" {
            doc.hidesDocumentIdentifier = true
          }
          var replacement: KeyboardPhrasesView?
          if scenario.hasPrefix("reopened") {
            board.closeKeyboardPicker(animateCandidatePanel: false)
            replacement = try present("新合成内容")
          }
          var reached = false
          if scenario.hasPrefix("midRead") {
            doc.afterNextBeforeRead = {
              reached = true
              if scenario == "midReadFocus" { doc.documentIdentifier = UUID(); doc.text = "B" }
              else { doc.textContentType = .oneTimeCode }
            }
          }
          row.sendActions(for: .primaryActionTriggered)
          if scenario.hasPrefix("midRead") { XCTAssertTrue(reached) }
          if scenario == "same" {
            XCTAssertTrue(doc.text.hasPrefix("A") && doc.text.hasSuffix(phrase))
            XCTAssertEqual(doc.insertionTimes.count, pending ? 2 : 1)
            XCTAssertNil(board.phrasesPanel)
          } else {
            let detail = "\(style.rawValue)/\(pending)/\(scenario)"
            XCTAssertEqual(doc.insertionTimes.count, 0, detail)
            XCTAssertEqual(doc.text, makesNewBody ? "B" : "A", detail)
            if let replacement { XCTAssertTrue(board.phrasesPanel === replacement, detail) }
            else { XCTAssertNil(board.phrasesPanel, detail) }
          }
          checks += 1
        }
      }
    }
    XCTAssertEqual(checks, 36)
  }

  func testDelayedCommonPhraseLoadCannotAppearInAnotherEditor() async throws {
    let previous = InputSchemePreference.scheme
    let prefKey = TouchKeyLayoutStyle.nineKeyDocumentKey
    let prior = MetasequoiaInputSessionBridge.loadSharedPreferences()?[prefKey]
    let mirror = TouchKeyLayoutStyle.mirrored
    defer {
      InputSchemePreference.scheme = previous
      _ = MetasequoiaInputSessionBridge.updateSharedPreferences { $0[prefKey] = prior }
      TouchKeyLayoutStyle.mirrored = mirror
    }
    let doc = BoundaryDocument()
    try attachBoundaryDocument(doc)
    // An immediate-deadline poll never blocks the async test's main actor.
    func didSignal(_ signal: DispatchSemaphore) -> Bool {
      signal.wait(timeout: .now()) == .success
    }
    let oldPhrase = "延后返回的合成短语"
    let newPhrase = "新合成短语"
    var checks = 0
    for style in [TouchNineKeyStyle.standard, .iosNative] {
      XCTAssertTrue(MetasequoiaInputSessionBridge.updateSharedPreferences { $0[prefKey] = style.rawValue })
      TouchKeyLayoutStyle.mirrored = TouchKeyLayoutStyle(nineKey: style)
      let board = controller(.nineKey)
      defer {
        board.closeKeyboardPicker(animateCandidatePanel: false)
        board.viewWillDisappear(false)
        board.viewDidDisappear(false)
      }
      if !board.isChineseMode { board.toggleInputMode(rememberChoice: false) }
      try board.session.resumeDictionarySession()
      _ = board.session.setLearningEnabled(false)
      _ = board.session.setPrivateSession(true)
      XCTAssertEqual(board.activeKeyLayoutStyle.nineKey, style)
      for scenario in ["same", "blindFocus", "notifiedFocus", "credential", "unknown", "reopenedSame", "reopenedOther"] {
        board.closeKeyboardPicker(animateCandidatePanel: false)
        doc.documentIdentifier = UUID()
        doc.text = "A"
        doc.hidesDocumentIdentifier = false
        doc.textContentType = nil
        doc.insertionTimes.removeAll(keepingCapacity: true)
        board.ownEditEcho.reset()
        board.textDidChange(nil)
        let started = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let done = DispatchSemaphore(value: 0)
        defer { release.signal() }
        board.showPhrasesPanel(readPhrases: {
          started.signal()
          _ = release.wait(timeout: .now() + 2)
          defer { done.signal() }
          return [.init(id: "old-fixture", text: oldPhrase, pack: nil)]
        })
        var entered = false
        for _ in 0..<100 where !entered {
          entered = didSignal(started)
          if !entered { try await Task.sleep(nanoseconds: 1_000_000) }
        }
        XCTAssertTrue(entered)
        XCTAssertNotNil(board.phrasesRequest)
        XCTAssertNil(board.phrasesPanel)
        if ["blindFocus", "notifiedFocus", "reopenedOther"].contains(scenario) {
          doc.documentIdentifier = UUID()
          doc.text = "B"
          if scenario == "notifiedFocus" { board.textDidChange(nil) }
        } else if scenario == "credential" {
          doc.textContentType = .oneTimeCode
        } else if scenario == "unknown" {
          doc.hidesDocumentIdentifier = true
        }
        var replacement: KeyboardPhrasesView?
        if scenario.hasPrefix("reopened") {
          board.closeKeyboardPicker(animateCandidatePanel: false)
          board.presentPhrases(.success([.init(id: "new-fixture", text: newPhrase, pack: nil)]))
          replacement = try XCTUnwrap(board.phrasesPanel)
        }
        release.signal()
        var finished = false
        for _ in 0..<100 where !finished || board.phrasesRequest != nil {
          finished = finished || didSignal(done)
          if !finished || board.phrasesRequest != nil { try await Task.sleep(nanoseconds: 1_000_000) }
        }
        for _ in 0..<3 { try await Task.sleep(nanoseconds: 1_000_000) }
        XCTAssertTrue(finished)
        XCTAssertNil(board.phrasesRequest)
        let contents = board.phrasesPanel.flatMap { descendants($0).first { $0.accessibilityIdentifier == "phraseRow-0" } }
        let oldVisible = contents?.accessibilityLabel?.contains(oldPhrase) == true
        if scenario == "same" {
          XCTAssertTrue(oldVisible)
          try XCTUnwrap(contents as? UIControl).sendActions(for: .primaryActionTriggered)
          XCTAssertEqual(doc.insertionTimes.count, 1)
          XCTAssertTrue(doc.text.hasSuffix(oldPhrase))
          XCTAssertNil(board.phrasesPanel)
        } else if let replacement {
          XCTAssertTrue(board.phrasesPanel === replacement)
          XCTAssertFalse(oldVisible)
        } else {
          XCTAssertNil(board.phrasesPanel)
          XCTAssertFalse(oldVisible)
        }
        checks += 1
      }
    }
    XCTAssertEqual(checks, 14)
  }

  func testLetterKeyboardPhraseRowsStayWithTheirOriginalEditors() async throws {
    let previous = InputSchemePreference.scheme
    let pangu = KeyboardLayoutPreference.autoSpaceCjkLatin
    defer {
      InputSchemePreference.scheme = previous
      KeyboardLayoutPreference.autoSpaceCjkLatin = pangu
    }
    KeyboardLayoutPreference.autoSpaceCjkLatin = true
    let doc = BoundaryDocument()
    try attachBoundaryDocument(doc)
    let phrase = "合成短语\n第二行"
    var checks = 0
    for chinese in [true, false] {
      let board = controller(.quanpin)
      defer {
        board.closeKeyboardPicker(animateCandidatePanel: false)
        board.viewWillDisappear(false)
        board.viewDidDisappear(false)
      }
      if board.isChineseMode != chinese { board.toggleInputMode(rememberChoice: false) }
      XCTAssertEqual(board.isChineseMode, chinese)
      XCTAssertTrue(board.showsPhoneLetterRows)
      try board.session.resumeDictionarySession()
      _ = board.session.setLearningEnabled(false)
      _ = board.session.setPrivateSession(true)
      func present(_ text: String) throws -> KeyboardPhrasesView {
        board.presentPhrases(.success([.init(id: "latin-fixture", text: text, pack: nil)]))
        board.view.layoutIfNeeded()
        return try XCTUnwrap(board.phrasesPanel)
      }
      for scenario in ["same", "initiallyUnknown", "unknownBecomesKnown", "blindFocus", "notifiedFocus", "credential", "unknown",
                       "midReadFocus", "midReadCredential", "reopenedSame", "reopenedOther"] {
        doc.afterNextBeforeRead = nil
        board.closeKeyboardPicker(animateCandidatePanel: false)
        board.render(board.discardComposition())
        doc.documentIdentifier = UUID()
        doc.text = "A"
        doc.hidesDocumentIdentifier = scenario == "initiallyUnknown" || scenario == "unknownBecomesKnown"
        doc.textContentType = nil
        doc.insertionTimes.removeAll(keepingCapacity: true)
        board.ownEditEcho.reset()
        board.textDidChange(nil)
        let initial = try present(phrase)
        let row = try XCTUnwrap(descendants(initial).compactMap { $0 as? UIControl }
          .first { $0.accessibilityIdentifier == "phraseRow-0" })
        let point = row.convert(CGPoint(x: row.bounds.midX, y: row.bounds.midY), to: board.view)
        let hit = board.view.hitTest(point, with: nil)
        XCTAssertTrue(hit === row || hit?.isDescendant(of: row) == true)
        let moves = ["blindFocus", "notifiedFocus", "reopenedOther", "midReadFocus", "unknownBecomesKnown"].contains(scenario)
        if moves && scenario != "midReadFocus" {
          if scenario == "unknownBecomesKnown" { doc.hidesDocumentIdentifier = false }
          doc.documentIdentifier = UUID()
          doc.text = "B"
          if scenario == "notifiedFocus" { board.textDidChange(nil) }
        } else if scenario == "credential" {
          doc.textContentType = .oneTimeCode
        } else if scenario == "unknown" {
          doc.hidesDocumentIdentifier = true
        }
        var replacement: KeyboardPhrasesView?
        if scenario.hasPrefix("reopened") {
          board.closeKeyboardPicker(animateCandidatePanel: false)
          replacement = try present("新合成内容")
        }
        var reached = false
        if scenario.hasPrefix("midRead") {
          doc.afterNextBeforeRead = {
            reached = true
            if scenario == "midReadFocus" { doc.documentIdentifier = UUID(); doc.text = "B" }
            else { doc.textContentType = .oneTimeCode }
          }
        }
        row.sendActions(for: .primaryActionTriggered)
        if scenario.hasPrefix("midRead") { XCTAssertTrue(reached) }
        if ["same","initiallyUnknown"].contains(scenario) {
          XCTAssertTrue(doc.text.hasPrefix("A") && doc.text.hasSuffix(phrase))
          XCTAssertEqual(doc.insertionTimes.count, 1)
          XCTAssertNil(board.phrasesPanel)
        } else {
          XCTAssertEqual(doc.insertionTimes.count, 0, scenario)
          XCTAssertEqual(doc.text, moves ? "B" : "A", scenario)
          if let replacement { XCTAssertTrue(board.phrasesPanel === replacement, scenario) }
          else { XCTAssertNil(board.phrasesPanel, scenario) }
        }
        checks += 1
      }
    }
    XCTAssertEqual(checks, 22)
  }

  func testDelayedPhraseLoadStaysWithTheOriginalLetterKeyboardEditor() async throws {
    let previous = InputSchemePreference.scheme
    defer { InputSchemePreference.scheme = previous }
    let doc = BoundaryDocument()
    try attachBoundaryDocument(doc)
    // An immediate-deadline poll never blocks the async test's main actor.
    func didSignal(_ signal: DispatchSemaphore) -> Bool {
      signal.wait(timeout: .now()) == .success
    }
    let oldPhrase = "延后返回的合成短语"
    let newPhrase = "新合成短语"
    var checks = 0
    for chinese in [true, false] {
      let board = controller(.quanpin)
      defer {
        board.closeKeyboardPicker(animateCandidatePanel: false)
        board.viewWillDisappear(false)
        board.viewDidDisappear(false)
      }
      if board.isChineseMode != chinese { board.toggleInputMode(rememberChoice: false) }
      XCTAssertEqual(board.isChineseMode, chinese)
      XCTAssertTrue(board.showsPhoneLetterRows)
      try board.session.resumeDictionarySession()
      _ = board.session.setLearningEnabled(false)
      _ = board.session.setPrivateSession(true)
      for scenario in ["same", "initiallyUnknown", "unknownBecomesKnown", "blindFocus", "notifiedFocus",
                       "credential", "unknown", "reopenedSame", "reopenedOther"] {
        board.closeKeyboardPicker(animateCandidatePanel: false)
        doc.documentIdentifier = UUID()
        doc.text = "A"
        doc.hidesDocumentIdentifier = scenario == "initiallyUnknown" || scenario == "unknownBecomesKnown"
        doc.textContentType = nil
        doc.insertionTimes.removeAll(keepingCapacity: true)
        board.ownEditEcho.reset()
        board.textDidChange(nil)
        let started = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let done = DispatchSemaphore(value: 0)
        defer { release.signal() }
        board.showPhrasesPanel(readPhrases: {
          started.signal()
          _ = release.wait(timeout: .now() + 2)
          defer { done.signal() }
          return [.init(id: "old-fixture", text: oldPhrase, pack: nil)]
        })
        var entered = false
        for _ in 0..<100 where !entered {
          entered = didSignal(started)
          if !entered { try await Task.sleep(nanoseconds: 1_000_000) }
        }
        XCTAssertTrue(entered)
        XCTAssertNotNil(board.phrasesRequest)
        XCTAssertNil(board.phrasesPanel)
        if ["blindFocus", "notifiedFocus", "reopenedOther", "unknownBecomesKnown"].contains(scenario) {
          if scenario == "unknownBecomesKnown" { doc.hidesDocumentIdentifier = false }
          doc.documentIdentifier = UUID()
          doc.text = "B"
          if scenario == "notifiedFocus" { board.textDidChange(nil) }
        } else if scenario == "credential" {
          doc.textContentType = .oneTimeCode
        } else if scenario == "unknown" {
          doc.hidesDocumentIdentifier = true
        }
        var replacement: KeyboardPhrasesView?
        if scenario.hasPrefix("reopened") {
          board.closeKeyboardPicker(animateCandidatePanel: false)
          board.presentPhrases(.success([.init(id: "new-fixture", text: newPhrase, pack: nil)]))
          replacement = try XCTUnwrap(board.phrasesPanel)
        }
        release.signal()
        var finished = false
        for _ in 0..<100 where !finished || board.phrasesRequest != nil {
          finished = finished || didSignal(done)
          if !finished || board.phrasesRequest != nil { try await Task.sleep(nanoseconds: 1_000_000) }
        }
        for _ in 0..<3 { try await Task.sleep(nanoseconds: 1_000_000) }
        XCTAssertTrue(finished)
        XCTAssertNil(board.phrasesRequest)
        let contents = board.phrasesPanel.flatMap { descendants($0).first { $0.accessibilityIdentifier == "phraseRow-0" } }
        let oldVisible = contents?.accessibilityLabel?.contains(oldPhrase) == true
        if scenario == "same" || scenario == "initiallyUnknown" {
          XCTAssertTrue(oldVisible)
          try XCTUnwrap(contents as? UIControl).sendActions(for: .primaryActionTriggered)
          XCTAssertEqual(doc.insertionTimes.count, 1)
          XCTAssertTrue(doc.text.hasSuffix(oldPhrase))
          XCTAssertNil(board.phrasesPanel)
        } else if let replacement {
          XCTAssertTrue(board.phrasesPanel === replacement, scenario)
          XCTAssertFalse(oldVisible, scenario)
        } else {
          XCTAssertNil(board.phrasesPanel, scenario)
          XCTAssertFalse(oldVisible, scenario)
        }

        checks += 1
      }
    }
    XCTAssertEqual(checks, 18)
  }

  func testNumberLayerDoesNotDropCommonPhraseEditorProtection() async throws {
    let prior = InputSchemePreference.scheme
    let pangu = KeyboardLayoutPreference.autoSpaceCjkLatin
    defer {
      InputSchemePreference.scheme = prior
      KeyboardLayoutPreference.autoSpaceCjkLatin = pangu
    }
    KeyboardLayoutPreference.autoSpaceCjkLatin = true
    let doc = BoundaryDocument()
    try attachBoundaryDocument(doc)
    let phrase = "合成数字层短语"
    var checks = 0
    func available(_ event: DispatchSemaphore) -> Bool { event.wait(timeout: .now()) == .success }
    for chinese in [true, false] {
      let board = controller(.quanpin)
      defer {
        board.closeKeyboardPicker(animateCandidatePanel: false)
        board.viewWillDisappear(false)
        board.viewDidDisappear(false)
      }
      if board.isChineseMode != chinese { board.toggleInputMode(rememberChoice: false) }
      XCTAssertTrue(board.showsPhoneLetterRows)
      XCTAssertTrue(board.usesPhoneLetterBaseLayout)
      board.toggleLayout()
      board.view.layoutIfNeeded()
      XCTAssertTrue(board.showsSymbols)
      XCTAssertFalse(board.showsPhoneLetterRows)
      XCTAssertTrue(board.usesPhoneLetterBaseLayout)
      try board.session.resumeDictionarySession()
      _ = board.session.setLearningEnabled(false)
      _ = board.session.setPrivateSession(true)
      for action in ["row","load"] {
        for scenario in ["same","initiallyUnknown","blindFocus","credential","unknownBecomesKnown"] {
          board.closeKeyboardPicker(animateCandidatePanel: false)
          doc.documentIdentifier = UUID()
          doc.text = "A"
          doc.hidesDocumentIdentifier = ["initiallyUnknown","unknownBecomesKnown"].contains(scenario)
          doc.textContentType = nil
          doc.insertionTimes.removeAll(keepingCapacity: true)
          board.ownEditEcho.reset()
          board.textDidChange(nil)
          XCTAssertTrue(board.showsSymbols)
          XCTAssertFalse(board.showsPhoneLetterRows)
          let entered = DispatchSemaphore(value: 0)
          let release = DispatchSemaphore(value: 0)
          defer { release.signal() }
          if action == "row" {
            board.presentPhrases(.success([.init(id: "numeric-panel-fixture", text: phrase, pack: nil)]))
            XCTAssertNotNil(board.phrasesPanel)
          } else {
            board.showPhrasesPanel(readPhrases: {
              entered.signal()
              _ = release.wait(timeout: .now() + 2)
              return [.init(id: "numeric-load-fixture", text: phrase, pack: nil)]
            })
            var begun = false
            for _ in 0..<100 where !begun {
              begun = available(entered)
              if !begun { try await Task.sleep(nanoseconds: 1_000_000) }
            }
            XCTAssertTrue(begun)
          }
          if ["blindFocus","unknownBecomesKnown"].contains(scenario) {
            doc.documentIdentifier = UUID()
            doc.text = "B"
            doc.hidesDocumentIdentifier = false
          } else if scenario == "credential" {
            doc.textContentType = .oneTimeCode
          }
          if action == "load" {
            release.signal()
            for _ in 0..<100 where board.phrasesRequest != nil { try await Task.sleep(nanoseconds: 1_000_000) }
            XCTAssertNil(board.phrasesRequest)
          }
          let normal = ["same","initiallyUnknown"].contains(scenario)
          let mayShow = action == "row" || normal
          XCTAssertEqual(board.phrasesPanel != nil, mayShow, "\(action)/\(scenario)")
          if let panel = board.phrasesPanel {
            board.view.layoutIfNeeded()
            let key = try XCTUnwrap(descendants(panel).compactMap { $0 as? UIControl }
              .first { $0.accessibilityIdentifier == "phraseRow-0" })
            let point = key.convert(CGPoint(x: key.bounds.midX, y: key.bounds.midY), to: board.view)
            let hit = board.view.hitTest(point, with: nil)
            XCTAssertTrue(hit === key || hit?.isDescendant(of: key) == true)
            key.sendActions(for: .primaryActionTriggered)
          }
          let mustWrite = normal
          XCTAssertEqual(doc.insertionTimes.count, mustWrite ? 1 : 0, "\(action)/\(scenario)")
          XCTAssertEqual(doc.text.hasSuffix(phrase), mustWrite)
          XCTAssertNil(board.phrasesPanel)
          checks += 1
        }
      }
    }
    XCTAssertEqual(checks, 20)
  }

  func testLetterKeyboardEmojiActionsStayWithOriginalEditorAndPanel() async throws {
    let priorScheme = InputSchemePreference.scheme
    let online = CandidateTranslationPreference.onlineEnabled
    let pangu = KeyboardLayoutPreference.autoSpaceCjkLatin
    let defaults = KeyboardFeedbackPreference.defaults
    let emojiKey = KeyboardEmojiRecents.key
    let faceKey = KeyboardKaomojiRecents.key
    let priorEmoji = defaults.object(forKey: emojiKey)
    let priorFaces = defaults.object(forKey: faceKey)
    let emojis = ["🙂", "🙃"]
    let faces = ["(^_^)", "O(∩_∩)O嗯！"]
    defer {
      InputSchemePreference.scheme = priorScheme
      CandidateTranslationPreference.onlineEnabled = online
      KeyboardLayoutPreference.autoSpaceCjkLatin = pangu
      defaults.set(priorEmoji, forKey: emojiKey)
      defaults.set(priorFaces, forKey: faceKey)
    }
    CandidateTranslationPreference.onlineEnabled = false
    KeyboardLayoutPreference.autoSpaceCjkLatin = true
    let doc = BoundaryDocument()
    try attachBoundaryDocument(doc)
    var checks = 0
    for chinese in [true, false] {
      let board = controller(.quanpin)
      defer {
        board.closeKeyboardPicker(animateCandidatePanel: false)
        board.viewWillDisappear(false)
        board.viewDidDisappear(false)
      }
      if board.isChineseMode != chinese { board.toggleInputMode(rememberChoice: false) }
      try board.session.resumeDictionarySession()
      _ = board.session.setLearningEnabled(false)
      _ = board.session.setPrivateSession(true)
      XCTAssertEqual(board.isChineseMode, chinese)
      XCTAssertTrue(board.showsPhoneLetterRows)
      func shown(_ target: UIView) -> Bool {
        var view: UIView? = target
        while let node = view {
          if node.isHidden || node.alpha < 0.01 { return false }
          if node === board.view { return true }
          view = node.superview
        }
        return false
      }
      func open() throws -> KeyboardEmojiPickerView {
        board.view.layoutIfNeeded()
        let liveControls = descendants(board.view).compactMap { $0 as? UIControl }.filter { shown($0) }
        if let emoji = liveControls.first(where: { $0.accessibilityIdentifier == "emojiShortcut" }) {
          emoji.sendActions(for: .primaryActionTriggered)
        } else {
          let more = try XCTUnwrap(liveControls.first { $0.accessibilityIdentifier == "moreShortcut" })
          more.sendActions(for: .primaryActionTriggered)
          board.view.layoutIfNeeded()
          let tile = try XCTUnwrap(descendants(board.view).compactMap { $0 as? UIControl }
            .first { $0.accessibilityIdentifier == "moreCard-表情" && shown($0) })
          tile.sendActions(for: .primaryActionTriggered)
        }
        board.view.layoutIfNeeded()
        return try XCTUnwrap(board.emojiPicker)
      }
      for action in ["emoji", "kaomoji", "delete", "return"] {
        let normalScenarios = ["same", "initiallyUnknown", "unknownBecomesKnown", "blindFocus", "notifiedFocus", "credential", "unknown", "reopenedSame", "reopenedOther"]
        let spacingScenarios = action == "kaomoji" ? ["midReadFocus", "midReadCredential"] : []
        for scenario in normalScenarios + spacingScenarios {
          doc.afterNextBeforeRead = nil
          board.closeKeyboardPicker(animateCandidatePanel: false)
          defaults.set(emojis, forKey: emojiKey)
          defaults.set(faces, forKey: faceKey)
          doc.documentIdentifier = UUID()
          doc.text = "AB"
          doc.hidesDocumentIdentifier = scenario == "initiallyUnknown" || scenario == "unknownBecomesKnown"
          doc.textContentType = nil
          doc.insertionTimes.removeAll(keepingCapacity: true)
          doc.beforeReadsAtFirstDelete = nil
          board.ownEditEcho.reset()
          board.textDidChange(nil)
          let initial = try open()
          var perform: () -> Void
          var symbol = ""
          if action == "emoji" || action == "kaomoji" {
            if action == "kaomoji" {
              let tab = try XCTUnwrap(descendants(initial).compactMap { $0 as? UIButton }
                .first { $0.accessibilityLabel == "最近颜文字" })
              tab.sendActions(for: .primaryActionTriggered)
            }
            initial.layoutIfNeeded()
            let collection = try XCTUnwrap(descendants(initial).first { $0.accessibilityIdentifier == "emojiGrid" } as? UICollectionView)
            let index = IndexPath(item: 1, section: 0)
            symbol = (action == "emoji" ? emojis : faces)[1]
            let cell = try XCTUnwrap(collection.cellForItem(at: index))
            XCTAssertTrue(shown(cell) && collection.bounds.intersects(cell.frame))
            XCTAssertEqual(cell.accessibilityLabel, symbol)
            perform = { initial.collectionView(collection, didSelectItemAt: index) }
          } else {
            let id = action == "delete" ? "emojiDeleteKey" : "closeEmojiPicker"
            let button = try XCTUnwrap(descendants(initial).compactMap { $0 as? UIControl }
              .first { $0.accessibilityIdentifier == id })
            XCTAssertTrue(shown(button) && button.isUserInteractionEnabled)
            perform = { button.sendActions(for: .primaryActionTriggered) }
          }
          let focusChanged = ["blindFocus", "notifiedFocus", "reopenedOther", "midReadFocus", "unknownBecomesKnown"].contains(scenario)
          if focusChanged && scenario != "midReadFocus" {
            if scenario == "unknownBecomesKnown" { doc.hidesDocumentIdentifier = false }
            doc.documentIdentifier = UUID()
            doc.text = "XY"
            if scenario == "notifiedFocus" { board.textDidChange(nil) }
          } else if scenario == "credential" {
            doc.textContentType = .oneTimeCode
          } else if scenario == "unknown" {
            doc.hidesDocumentIdentifier = true
          }
          var replacement: KeyboardEmojiPickerView?
          if scenario.hasPrefix("reopened") {
            board.closeKeyboardPicker(animateCandidatePanel: false)
            replacement = try open()
            XCTAssertFalse(replacement === initial)
          }
          if scenario.hasPrefix("midRead") {
            doc.afterNextBeforeRead = {
              if scenario == "midReadFocus" { doc.documentIdentifier = UUID(); doc.text = "XY" }
              else { doc.textContentType = .oneTimeCode }
            }
          }
          perform()
          if scenario.hasPrefix("midRead") { XCTAssertNil(doc.afterNextBeforeRead) }
          let deletes = doc.beforeReadsAtFirstDelete != nil
          let inserts = doc.insertionTimes.count
          let panel = board.emojiPicker
          let recentEmoji = KeyboardEmojiRecents.stored
          let recentFaces = KeyboardKaomojiRecents.stored
          let detail = "\((chinese ? "pinyin26" : "english26"))/\(action)/\(scenario)"
          if ["same","initiallyUnknown"].contains(scenario) {
            XCTAssertEqual(doc.text, action == "delete" ? "A" : "AB" + symbol, detail)
            XCTAssertEqual(inserts, symbol.isEmpty ? 0 : 1, detail)
            XCTAssertEqual(deletes, action == "delete", detail)
            XCTAssertEqual(recentEmoji, action == "emoji" ? Array(emojis.reversed()) : emojis, detail)
            XCTAssertEqual(recentFaces, action == "kaomoji" ? Array(faces.reversed()) : faces, detail)
            XCTAssertEqual(panel == nil, action == "return", detail)
          } else {
            XCTAssertEqual(doc.text, focusChanged ? "XY" : "AB", detail)
            XCTAssertEqual(inserts, 0, detail)
            XCTAssertFalse(deletes, detail)
            XCTAssertEqual(recentEmoji, emojis, detail)
            XCTAssertEqual(recentFaces, faces, detail)
            if let replacement { XCTAssertTrue(panel === replacement, detail) }
            else { XCTAssertNil(panel, detail) }
          }
          checks += 1
        }
      }
    }
    XCTAssertEqual(checks, 76)
  }

  func testLetterKeyboardEmojiStaysWithItsEditorFromNumberLayer() async throws {
    let priorScheme = InputSchemePreference.scheme
    let online = CandidateTranslationPreference.onlineEnabled
    let pangu = KeyboardLayoutPreference.autoSpaceCjkLatin
    let defaults = KeyboardFeedbackPreference.defaults
    let emojiKey = KeyboardEmojiRecents.key
    let faceKey = KeyboardKaomojiRecents.key
    let priorEmoji = defaults.object(forKey: emojiKey)
    let priorFaces = defaults.object(forKey: faceKey)
    let emojis = ["🙂", "🙃"]
    let faces = ["(^_^)", "O(∩_∩)O嗯！"]
    defer {
      InputSchemePreference.scheme = priorScheme
      CandidateTranslationPreference.onlineEnabled = online
      KeyboardLayoutPreference.autoSpaceCjkLatin = pangu
      defaults.set(priorEmoji, forKey: emojiKey)
      defaults.set(priorFaces, forKey: faceKey)
    }
    CandidateTranslationPreference.onlineEnabled = false
    KeyboardLayoutPreference.autoSpaceCjkLatin = true
    let doc = BoundaryDocument()
    try attachBoundaryDocument(doc)
    var checks = 0
    for chinese in [true, false] {
      let board = controller(.quanpin)
      defer {
        board.closeKeyboardPicker(animateCandidatePanel: false)
        board.viewWillDisappear(false)
        board.viewDidDisappear(false)
      }
      if board.isChineseMode != chinese { board.toggleInputMode(rememberChoice: false) }
      try board.session.resumeDictionarySession()
      _ = board.session.setLearningEnabled(false)
      _ = board.session.setPrivateSession(true)
      XCTAssertEqual(board.isChineseMode, chinese)
      XCTAssertTrue(board.showsPhoneLetterRows)
      XCTAssertTrue(board.usesPhoneLetterBaseLayout)
      board.toggleLayout()
      board.view.layoutIfNeeded()
      XCTAssertTrue(board.showsSymbols)
      XCTAssertFalse(board.showsPhoneLetterRows)
      XCTAssertTrue(board.usesPhoneLetterBaseLayout)
      func shown(_ target: UIView) -> Bool {
        var view: UIView? = target
        while let node = view {
          if node.isHidden || node.alpha < 0.01 { return false }
          if node === board.view { return true }
          view = node.superview
        }
        return false
      }
      func open() throws -> KeyboardEmojiPickerView {
        board.view.layoutIfNeeded()
        let liveControls = descendants(board.view).compactMap { $0 as? UIControl }.filter { shown($0) }
        if let emoji = liveControls.first(where: { $0.accessibilityIdentifier == "emojiShortcut" }) {
          emoji.sendActions(for: .primaryActionTriggered)
        } else {
          let more = try XCTUnwrap(liveControls.first { $0.accessibilityIdentifier == "moreShortcut" })
          more.sendActions(for: .primaryActionTriggered)
          board.view.layoutIfNeeded()
          let tile = try XCTUnwrap(descendants(board.view).compactMap { $0 as? UIControl }
            .first { $0.accessibilityIdentifier == "moreCard-表情" && shown($0) })
          tile.sendActions(for: .primaryActionTriggered)
        }
        board.view.layoutIfNeeded()
        return try XCTUnwrap(board.emojiPicker)
      }
      for action in ["emoji", "kaomoji", "delete", "return"] {
        for scenario in ["same", "initiallyUnknown", "unknownBecomesKnown", "blindFocus", "credential"] {
          doc.afterNextBeforeRead = nil
          board.closeKeyboardPicker(animateCandidatePanel: false)
          defaults.set(emojis, forKey: emojiKey)
          defaults.set(faces, forKey: faceKey)
          doc.documentIdentifier = UUID()
          doc.text = "AB"
          doc.hidesDocumentIdentifier = scenario == "initiallyUnknown" || scenario == "unknownBecomesKnown"
          doc.textContentType = nil
          doc.insertionTimes.removeAll(keepingCapacity: true)
          doc.beforeReadsAtFirstDelete = nil
          board.ownEditEcho.reset()
          board.textDidChange(nil)
          XCTAssertTrue(board.showsSymbols)
          XCTAssertFalse(board.showsPhoneLetterRows)
          let initial = try open()
          var perform: () -> Void
          var symbol = ""
          if action == "emoji" || action == "kaomoji" {
            if action == "kaomoji" {
              let tab = try XCTUnwrap(descendants(initial).compactMap { $0 as? UIButton }
                .first { $0.accessibilityLabel == "最近颜文字" })
              tab.sendActions(for: .primaryActionTriggered)
            }
            initial.layoutIfNeeded()
            let collection = try XCTUnwrap(descendants(initial).first { $0.accessibilityIdentifier == "emojiGrid" } as? UICollectionView)
            let index = IndexPath(item: 1, section: 0)
            symbol = (action == "emoji" ? emojis : faces)[1]
            let cell = try XCTUnwrap(collection.cellForItem(at: index))
            XCTAssertTrue(shown(cell) && collection.bounds.intersects(cell.frame))
            XCTAssertEqual(cell.accessibilityLabel, symbol)
            perform = { initial.collectionView(collection, didSelectItemAt: index) }
          } else {
            let id = action == "delete" ? "emojiDeleteKey" : "closeEmojiPicker"
            let button = try XCTUnwrap(descendants(initial).compactMap { $0 as? UIControl }
              .first { $0.accessibilityIdentifier == id })
            XCTAssertTrue(shown(button) && button.isUserInteractionEnabled)
            perform = { button.sendActions(for: .primaryActionTriggered) }
          }
          let focusChanged = ["blindFocus", "unknownBecomesKnown"].contains(scenario)
          if focusChanged {
            doc.hidesDocumentIdentifier = false
            doc.documentIdentifier = UUID()
            doc.text = "XY"
          } else if scenario == "credential" {
            doc.textContentType = .oneTimeCode
          }
          perform()
          let deletes = doc.beforeReadsAtFirstDelete != nil
          let inserts = doc.insertionTimes.count
          let panel = board.emojiPicker
          let recentEmoji = KeyboardEmojiRecents.stored
          let recentFaces = KeyboardKaomojiRecents.stored
          let detail = "\((chinese ? "pinyin26" : "english26"))/\(action)/\(scenario)"
          if ["same","initiallyUnknown"].contains(scenario) {
            XCTAssertEqual(doc.text, action == "delete" ? "A" : "AB" + symbol, detail)
            XCTAssertEqual(inserts, symbol.isEmpty ? 0 : 1, detail)
            XCTAssertEqual(deletes, action == "delete", detail)
            XCTAssertEqual(recentEmoji, action == "emoji" ? Array(emojis.reversed()) : emojis, detail)
            XCTAssertEqual(recentFaces, action == "kaomoji" ? Array(faces.reversed()) : faces, detail)
            XCTAssertEqual(panel == nil, action == "return", detail)
          } else {
            XCTAssertEqual(doc.text, focusChanged ? "XY" : "AB", detail)
            XCTAssertEqual(inserts, 0, detail)
            XCTAssertFalse(deletes, detail)
            XCTAssertEqual(recentEmoji, emojis, detail)
            XCTAssertEqual(recentFaces, faces, detail)
            XCTAssertNil(panel, detail)
          }
          checks += 1
        }
      }
    }
    XCTAssertEqual(checks, 40)
  }

  func testLetterKeyboardSymbolActionsStayWithOriginalEditorAndPanel() async throws {
    let previous = InputSchemePreference.scheme
    let pangu = KeyboardLayoutPreference.autoSpaceCjkLatin
    let defaults = KeyboardFeedbackPreference.defaults
    let recentKey = KeyboardSymbolRecents.key
    let recents = defaults.object(forKey: recentKey)
    defer {
      InputSchemePreference.scheme = previous
      KeyboardLayoutPreference.autoSpaceCjkLatin = pangu
      defaults.set(recents, forKey: recentKey)
    }
    KeyboardLayoutPreference.autoSpaceCjkLatin = true
    let doc = BoundaryDocument()
    try attachBoundaryDocument(doc)
    var checks = 0
    for chinese in [true, false] {
      let board = controller(.quanpin)
      defer {
        board.closeKeyboardPicker(animateCandidatePanel: false)
        board.viewWillDisappear(false)
        board.viewDidDisappear(false)
      }
      if board.isChineseMode != chinese { board.toggleInputMode(rememberChoice: false) }
      XCTAssertEqual(board.isChineseMode, chinese)
      XCTAssertTrue(board.showsPhoneLetterRows)
      try board.session.resumeDictionarySession()
      _ = board.session.setLearningEnabled(false)
      _ = board.session.setPrivateSession(true)
      func open() throws -> KeyboardSymbolPanelView {
        board.showSymbolPanel()
        board.view.layoutIfNeeded()
        return try XCTUnwrap(board.symbolPanel)
      }
      for action in ["insert", "url", "delete", "back"] {
        let standard = ["same","initiallyUnknown","unknownBecomesKnown","blindFocus","notifiedFocus","credential","unknown","reopenedSame","reopenedOther"]
        let timing = action == "url" ? ["midReadFocus","midReadCredential"] : []
        for scenario in standard + timing {
          doc.afterNextBeforeRead = nil
          board.closeKeyboardPicker(animateCandidatePanel: false)
          board.render(board.discardComposition())
          defaults.set([String](), forKey: recentKey)
          doc.documentIdentifier = UUID()
          doc.hidesDocumentIdentifier = ["initiallyUnknown","unknownBecomesKnown"].contains(scenario)
          doc.text = "AB"
          doc.textContentType = nil
          doc.insertionTimes.removeAll(keepingCapacity: true)
          doc.beforeReadsAtFirstDelete = nil
          board.ownEditEcho.reset()
          board.textDidChange(nil)
          let initial = try open()
          func key(_ id: String) throws -> UIButton {
            try XCTUnwrap(descendants(initial).compactMap { $0 as? UIButton }.first { $0.accessibilityIdentifier == id })
          }
          let keyID: String
          switch action {
          case "insert": keyID = "symbolKey_，"
          case "url":
            let groups = try XCTUnwrap(descendants(initial).first { $0.accessibilityIdentifier == "symbolCategories" } as? UIScrollView)
            let networks = try key("symbolCategory_4")
            groups.scrollRectToVisible(networks.convert(networks.bounds, to: groups), animated: false)
            board.view.layoutIfNeeded()
            XCTAssertTrue(groups.bounds.intersects(networks.convert(networks.bounds, to: groups)))
            XCTAssertEqual(networks.title(for: .normal), "网络")
            networks.sendActions(for: .primaryActionTriggered)
            board.view.layoutIfNeeded()
            keyID = "symbolKey_http://"
            let url = try key(keyID)
            let grid = try XCTUnwrap(descendants(initial).first { $0.accessibilityIdentifier == "symbolGrid" } as? UIScrollView)
            grid.scrollRectToVisible(url.convert(url.bounds, to: grid), animated: false)
            board.view.layoutIfNeeded()
          case "delete": keyID = "symbolDeleteKey"
          default: keyID = "closeSymbolPanel"
          }
          let button = try key(keyID)
          let point = button.convert(CGPoint(x: button.bounds.midX, y: button.bounds.midY), to: board.view)
          let hit = board.view.hitTest(point, with: nil)
          XCTAssertTrue(hit === button || hit?.isDescendant(of: button) == true, "\(chinese)/\(action)/\(scenario)")
          let focus = ["unknownBecomesKnown","blindFocus","notifiedFocus","reopenedOther","midReadFocus"].contains(scenario)
          if focus && scenario != "midReadFocus" {
            doc.hidesDocumentIdentifier = false
            doc.documentIdentifier = UUID()
            doc.text = "XY"
            if scenario == "notifiedFocus" { board.textDidChange(nil) }
          } else if scenario == "credential" {
            doc.textContentType = .oneTimeCode
          } else if scenario == "unknown" {
            doc.hidesDocumentIdentifier = true
          }
          var replacement: KeyboardSymbolPanelView?
          if scenario.hasPrefix("reopened") {
            board.closeKeyboardPicker(animateCandidatePanel: false)
            replacement = try open()
            XCTAssertFalse(replacement === initial)
          }
          var reached = false
          if scenario.hasPrefix("midRead") {
            doc.afterNextBeforeRead = {
              reached = true
              if scenario == "midReadFocus" { doc.documentIdentifier = UUID(); doc.text = "XY" }
              else { doc.textContentType = .oneTimeCode }
            }
          }
          button.sendActions(for: .primaryActionTriggered)
          if scenario.hasPrefix("midRead") { XCTAssertTrue(reached) }
          let wrote = doc.insertionTimes.count
          let deleted = doc.beforeReadsAtFirstDelete != nil
          let recent = !KeyboardSymbolRecents.stored.isEmpty
          let panel = board.symbolPanel
          if ["same","initiallyUnknown"].contains(scenario) {
            let literal = action == "url" ? "http://" : action == "insert" ? "，" : ""
            XCTAssertEqual(doc.text, action == "delete" ? "A" : "AB" + literal)
            XCTAssertEqual(wrote, literal.isEmpty ? 0 : 1)
            XCTAssertEqual(deleted, action == "delete")
            XCTAssertEqual(recent, !literal.isEmpty)
            XCTAssertEqual(panel == nil, action != "delete")
          } else {
            let detail = "\(chinese)/\(action)/\(scenario)"
            XCTAssertEqual(doc.text, focus ? "XY" : "AB", detail)
            XCTAssertEqual(wrote, 0, detail)
            XCTAssertFalse(deleted, detail)
            XCTAssertFalse(recent, detail)
            if let replacement { XCTAssertTrue(panel === replacement, detail) }
            else { XCTAssertNil(panel, detail) }
          }
          checks += 1
        }
      }
    }
    XCTAssertEqual(checks, 76)
  }

  func testLetterKeyboardSymbolActionsKeepEditorProtectionFromNumberLayer() async throws {
    let previous = InputSchemePreference.scheme
    let pangu = KeyboardLayoutPreference.autoSpaceCjkLatin
    let defaults = KeyboardFeedbackPreference.defaults
    let recentKey = KeyboardSymbolRecents.key
    let recents = defaults.object(forKey: recentKey)
    defer {
      InputSchemePreference.scheme = previous
      KeyboardLayoutPreference.autoSpaceCjkLatin = pangu
      defaults.set(recents, forKey: recentKey)
    }
    KeyboardLayoutPreference.autoSpaceCjkLatin = true
    let doc = BoundaryDocument()
    try attachBoundaryDocument(doc)
    var checks = 0
    for chinese in [true, false] {
      let board = controller(.quanpin)
      defer {
        board.closeKeyboardPicker(animateCandidatePanel: false)
        board.viewWillDisappear(false)
        board.viewDidDisappear(false)
      }
      if board.isChineseMode != chinese { board.toggleInputMode(rememberChoice: false) }
      XCTAssertEqual(board.isChineseMode, chinese)
      XCTAssertTrue(board.showsPhoneLetterRows)
      XCTAssertTrue(board.usesPhoneLetterBaseLayout)
      board.toggleLayout()
      board.view.layoutIfNeeded()
      XCTAssertTrue(board.showsSymbols)
      XCTAssertFalse(board.showsPhoneLetterRows)
      XCTAssertTrue(board.usesPhoneLetterBaseLayout)
      try board.session.resumeDictionarySession()
      _ = board.session.setLearningEnabled(false)
      _ = board.session.setPrivateSession(true)
      func open() throws -> KeyboardSymbolPanelView {
        board.showSymbolPanel()
        board.view.layoutIfNeeded()
        return try XCTUnwrap(board.symbolPanel)
      }
      for action in ["insert", "url", "delete", "back"] {
        for scenario in ["same","initiallyUnknown","unknownBecomesKnown","blindFocus","credential"] {
          doc.afterNextBeforeRead = nil
          board.closeKeyboardPicker(animateCandidatePanel: false)
          board.render(board.discardComposition())
          defaults.set([String](), forKey: recentKey)
          doc.documentIdentifier = UUID()
          doc.hidesDocumentIdentifier = ["initiallyUnknown","unknownBecomesKnown"].contains(scenario)
          doc.text = "AB"
          doc.textContentType = nil
          doc.insertionTimes.removeAll(keepingCapacity: true)
          doc.beforeReadsAtFirstDelete = nil
          board.ownEditEcho.reset()
          board.textDidChange(nil)
          XCTAssertTrue(board.showsSymbols)
          XCTAssertFalse(board.showsPhoneLetterRows)
          let initial = try open()
          func key(_ id: String) throws -> UIButton {
            try XCTUnwrap(descendants(initial).compactMap { $0 as? UIButton }.first { $0.accessibilityIdentifier == id })
          }
          let keyID: String
          switch action {
          case "insert": keyID = "symbolKey_，"
          case "url":
            let groups = try XCTUnwrap(descendants(initial).first { $0.accessibilityIdentifier == "symbolCategories" } as? UIScrollView)
            let networks = try key("symbolCategory_4")
            groups.scrollRectToVisible(networks.convert(networks.bounds, to: groups), animated: false)
            board.view.layoutIfNeeded()
            XCTAssertTrue(groups.bounds.intersects(networks.convert(networks.bounds, to: groups)))
            XCTAssertEqual(networks.title(for: .normal), "网络")
            networks.sendActions(for: .primaryActionTriggered)
            board.view.layoutIfNeeded()
            keyID = "symbolKey_http://"
            let url = try key(keyID)
            let grid = try XCTUnwrap(descendants(initial).first { $0.accessibilityIdentifier == "symbolGrid" } as? UIScrollView)
            grid.scrollRectToVisible(url.convert(url.bounds, to: grid), animated: false)
            board.view.layoutIfNeeded()
          case "delete": keyID = "symbolDeleteKey"
          default: keyID = "closeSymbolPanel"
          }
          let button = try key(keyID)
          let point = button.convert(CGPoint(x: button.bounds.midX, y: button.bounds.midY), to: board.view)
          let hit = board.view.hitTest(point, with: nil)
          XCTAssertTrue(hit === button || hit?.isDescendant(of: button) == true, "\(chinese)/\(action)/\(scenario)")
          let focus = ["unknownBecomesKnown","blindFocus"].contains(scenario)
          if focus {
            doc.hidesDocumentIdentifier = false
            doc.documentIdentifier = UUID()
            doc.text = "XY"
          } else if scenario == "credential" {
            doc.textContentType = .oneTimeCode
          }
          button.sendActions(for: .primaryActionTriggered)
          let wrote = doc.insertionTimes.count
          let deleted = doc.beforeReadsAtFirstDelete != nil
          let recent = !KeyboardSymbolRecents.stored.isEmpty
          let panel = board.symbolPanel
          if ["same","initiallyUnknown"].contains(scenario) {
            let literal = action == "url" ? "http://" : action == "insert" ? "，" : ""
            XCTAssertEqual(doc.text, action == "delete" ? "A" : "AB" + literal)
            XCTAssertEqual(wrote, literal.isEmpty ? 0 : 1)
            XCTAssertEqual(deleted, action == "delete")
            XCTAssertEqual(recent, !literal.isEmpty)
            XCTAssertEqual(panel == nil, action != "delete")
          } else {
            let detail = "\(chinese)/\(action)/\(scenario)"
            XCTAssertEqual(doc.text, focus ? "XY" : "AB", detail)
            XCTAssertEqual(wrote, 0, detail)
            XCTAssertFalse(deleted, detail)
            XCTAssertFalse(recent, detail)
            XCTAssertNil(panel, detail)
          }
          checks += 1
        }
      }
    }
    XCTAssertEqual(checks, 40)
  }

  func testDelayedSymbolButtonCallbackAcrossSmallGridChanges() async throws {
    let large = (0..<82).map { "大集合\($0)" }
    let first = ["甲预备","甲备用"]
    let latest = ["乙当前","乙备用"]
    let aBound = ["browse","smallQuery","emptyQuery","leaveSearch","largeToSmall"]
    var checks = 0
    for width: CGFloat in [360, 428] {
      for scenario in aBound {
        for _ in 0..<6 {
          var inserted = [String]()
          var close = 0
          let panel = KeyboardSymbolPanelView(catalog: .init(parents: { [] }, symbols: { _ in [] }, search: { q in
            switch q {
            case "a": return first
            case "ab","lb": return latest
            case "l": return large
            default: return []
            }
          }), onInsert: { inserted.append($0) }, onDelete: {}, onClose: { close += 1 })
          panel.frame = CGRect(x: 0, y: 0, width: width, height: 260)
          panel.layoutIfNeeded()
          func key(_ id: String) throws -> UIButton {
            try XCTUnwrap(descendants(panel).compactMap { $0 as? UIButton }.first { $0.accessibilityIdentifier == id })
          }
          func push(_ id: String) throws {
            try key(id).sendActions(for: .primaryActionTriggered)
          }
          func shows(_ expected: [String]) async throws {
            for _ in 0..<100 where panel.shownSymbols != expected { try await Task.sleep(nanoseconds: 1_000_000) }
            XCTAssertEqual(panel.shownSymbols, expected)
            panel.layoutIfNeeded()
          }
          let old: UIButton
          if scenario == "browse" {
            old = try key("symbolKey_，")
          } else {
            try push("symbolSearchKey")
            try push("symbolSearchKey-" + (scenario == "largeToSmall" ? "l" : "a"))
            try await shows(scenario == "largeToSmall" ? large : first)
            old = try key("symbolKey_" + (scenario == "largeToSmall" ? large[0] : first[0]))
          }
          old.sendActions(for: .touchDown)
          var fresh = ""
          switch scenario {
          case "browse":
            try push("symbolCategory_2")
            panel.layoutIfNeeded()
            fresh = ","
          case "smallQuery", "largeToSmall":
            try push("symbolSearchKey-b")
            try await shows(latest)
            fresh = latest[0]
          case "emptyQuery":
            try push("symbolSearchKey-x")
            let label = try XCTUnwrap(descendants(panel).first { $0.accessibilityIdentifier == "symbolSearchStatus" } as? UILabel)
            for _ in 0..<100 where label.isHidden {
              try await Task.sleep(nanoseconds: 1_000_000)
            }
            XCTAssertEqual(label.text, "没有找到相关符号")
            XCTAssertFalse(label.isHidden)
          default:
            try push("closeSymbolPanel")
            panel.layoutIfNeeded()
            XCTAssertNil(panel.searchQuery)
            fresh = "，"
          }
          XCTAssertTrue(inserted.isEmpty)
          XCTAssertEqual(close, 0)
          old.sendActions(for: .primaryActionTriggered)
          let stale = inserted
          let staleClose = close
          XCTAssertTrue(stale.isEmpty, "\(scenario) width \(width) obsolete symbol action")
          XCTAssertEqual(staleClose, 0, "\(scenario) width \(width) obsolete close action")
          if fresh.isEmpty {
            XCTAssertEqual(panel.searchQuery, "ax")
            try push("closeSymbolPanel")
            panel.layoutIfNeeded()
            fresh = "，"
          }
          let freshKey = try key("symbolKey_" + fresh)
          XCTAssertFalse(freshKey.isHidden)
          freshKey.sendActions(for: .primaryActionTriggered)
          XCTAssertEqual(inserted.last, fresh, "\(scenario)/\(width)")
          XCTAssertEqual(inserted.count, stale.count + 1)
          XCTAssertEqual(close, staleClose + 1)
          checks += 1
        }
      }
    }
    XCTAssertEqual(checks, 60)
  }

  func testLockedSymbolPanelDropsObsoleteSmallGridWithoutBlockingFreshKeys() async throws {
    for width: CGFloat in [360, 428] {
      let common = "，", carried = "共享", first = "甲选项", next = "乙选项"
      var inserted = [String]()
      var closes = 0
      let panel = KeyboardSymbolPanelView(catalog: .init(parents: { [] }, symbols: { _ in [] }, search: { query in
        switch query {
        case "a": return [first, carried]
        case "ab": return [next, carried]
        default: return []
        }
      }), onInsert: { inserted.append($0) }, onDelete: {}, onClose: { closes += 1 })
      panel.frame = CGRect(x: 0, y: 0, width: width, height: 260)
      panel.layoutIfNeeded()
      func key(_ id: String) throws -> UIButton {
        try XCTUnwrap(descendants(panel).compactMap { $0 as? UIButton }.first { $0.accessibilityIdentifier == id })
      }
      func push(_ id: String) throws {
        try key(id).sendActions(for: .primaryActionTriggered)
      }
      func shows(_ expected: [String]) async throws {
        for _ in 0..<200 where panel.shownSymbols != expected { try await Task.sleep(nanoseconds: 1_000_000) }
        XCTAssertEqual(panel.shownSymbols, expected)
        panel.layoutIfNeeded()
      }
      try push("symbolLockKey")
      try push("symbolSearchKey")
      try push("symbolSearchKey-a")
      try await shows([first, carried])
      let old = try key("symbolKey_" + carried)
      old.sendActions(for: .touchDown)
      try push("symbolSearchKey-b")
      old.sendActions(for: .primaryActionTriggered) // The click arrives before the replacement has painted.
      try await shows([next, carried])
      old.sendActions(for: .primaryActionTriggered) // Same text appears in the replacement, but the old button is stale.
      XCTAssertTrue(inserted.isEmpty)
      XCTAssertEqual(closes, 0)
      try push("symbolKey_" + carried)
      try push("symbolKey_" + next)
      XCTAssertEqual(inserted, [carried, next])
      XCTAssertEqual(closes, 0)
      try push("closeSymbolPanel")
      panel.layoutIfNeeded()
      XCTAssertNil(panel.searchQuery)
      try push("symbolLockKey")
      try push("symbolKey_" + common)
      XCTAssertEqual(inserted, [carried, next, common])
      XCTAssertEqual(closes, 1)
    }
  }

  func testActualEmojiPickerQueuedSearchPageReads() async throws {
    final class Calls: @unchecked Sendable {
      private let lock = NSLock()
      private var values = [String]()
      func add(_ value: String) { lock.lock(); values.append(value); lock.unlock() }
      func snapshot() -> [String] { lock.lock(); defer { lock.unlock() }; return values }
    }
    let latestByScenario = ["rapid": "新表情-ef:abcd:0", "scope": "新表情-kf:abc:0",
                            "exit": "新表情-browse:0", "normal": "新表情-ef:abcd:0"]
    let index = IndexPath(item: 0, section: 0)
    let firstCategory = try XCTUnwrap(KeyboardEmojiCatalog.categories.first)
    var checks = 0
    for mode in ["header", "keys"] {
      for width: CGFloat in [360, 428] {
        for scenario in ["rapid", "scope", "exit", "normal"] {
          do {
            let calls = Calls()
            let gate = DispatchSemaphore(value: 0)
            defer { gate.signal() }
            var inserted = [String]()
            var closes = 0
            let picker = KeyboardEmojiPickerView(resources: "/synthetic", loader: { category, offset in
              let key = category.search.isEmpty ? "browse:\(offset)"
                : "\(category.isKaomoji ? "kf" : "ef"):\(category.search):\(offset)"
              calls.add(key)
              if key == "ef:a:0" && scenario != "normal" { _ = gate.wait(timeout: .now() + 2) }
              Thread.sleep(forTimeInterval: 0.005)
              return .init(items: [.init(text: "新表情-" + key, annotation: "", group: category.group)],
                           nextOffset: offset + 1, complete: true)
            }, showsHeader: mode == "header", onInsert: { inserted.append($0) }, onDelete: {},
              onClose: { closes += 1 }, mayRecordRecent: { false })
            let window = UIWindow(frame: CGRect(x: 0, y: 0, width: width, height: 400))
            let host = UIViewController()
            window.rootViewController = host
            window.isHidden = false
            defer { picker.removeFromSuperview(); window.isHidden = true }
            host.view.addSubview(picker)
            picker.frame = CGRect(x: 0, y: 20, width: width, height: 260)
            picker.layoutIfNeeded()
            let grid = try XCTUnwrap(descendants(picker).first { $0.accessibilityIdentifier == "emojiGrid" } as? UICollectionView)
            func waitVisible(_ expected: String) async throws {
              for _ in 0..<250 {
                picker.layoutIfNeeded()
                grid.layoutIfNeeded()
                if grid.cellForItem(at: index)?.accessibilityLabel == expected { break }
                try await Task.sleep(nanoseconds: 1_000_000)
              }
              guard let cell = grid.cellForItem(at: index) else { XCTFail("missing visible result: \(mode)/\(width)/\(scenario) \(expected)"); return }
              XCTAssertTrue(grid.visibleCells.contains(cell) && grid.bounds.intersects(cell.frame))
              XCTAssertEqual(cell.accessibilityLabel, expected)
            }
            func push(_ id: String) throws {
              try XCTUnwrap(descendants(picker).compactMap { $0 as? UIButton }
                .first { $0.accessibilityIdentifier == id }).sendActions(for: .primaryActionTriggered)
            }
            let category = try XCTUnwrap(descendants(picker).compactMap { $0 as? UIButton }
              .first { $0.accessibilityLabel == firstCategory.title })
            if !category.accessibilityTraits.contains(.selected) { category.sendActions(for: .primaryActionTriggered) }
            try await waitVisible("新表情-browse:0")
            let initialCalls = calls.snapshot()
            XCTAssertFalse(initialCalls.isEmpty)
            XCTAssertTrue(initialCalls.allSatisfy { $0 == "browse:0" })
            try push("emojiSearchButton")
            try push("emojiSearchKey-a")
            for _ in 0..<200 where !calls.snapshot().contains("ef:a:0") { try await Task.sleep(nanoseconds: 1_000_000) }
            XCTAssertTrue(calls.snapshot().contains("ef:a:0"))
            if scenario == "normal" { try await waitVisible("新表情-ef:a:0") }
            try push("emojiSearchKey-b")
            if scenario == "normal" { try await waitVisible("新表情-ef:ab:0") }
            if scenario == "scope" { try push("emojiSearchScopeKaomoji") }
            try push("emojiSearchKey-c")
            if scenario == "normal" { try await waitVisible("新表情-ef:abc:0") }
            if scenario != "scope" { try push("emojiSearchKey-d") }
            if scenario == "exit" { try push(mode == "header" ? "closeEmojiPicker" : "emojiSearchButton") }
            gate.signal()
            let latest = try XCTUnwrap(latestByScenario[scenario])
            try await waitVisible(latest)
            XCTAssertEqual(picker.searchQuery, scenario == "exit" ? nil : (scenario == "scope" ? "abc" : "abcd"))
            if scenario != "exit" { XCTAssertEqual(picker.searchesKaomoji, scenario == "scope") }
            XCTAssertEqual(grid.numberOfItems(inSection: 0), 1)
            XCTAssertTrue(inserted.isEmpty)
            picker.collectionView(grid, didSelectItemAt: index)
            XCTAssertEqual(inserted, [latest])
            XCTAssertEqual(closes, 0)
            let loads = Array(calls.snapshot().dropFirst(initialCalls.count))
            XCTAssertEqual(loads.first, "ef:a:0")
            XCTAssertEqual(loads.last, String(latest.dropFirst("新表情-".count)))
            let expected = scenario == "rapid" ? ["ef:a:0", "ef:abcd:0"]
              : (scenario == "scope" ? ["ef:a:0", "kf:abc:0"]
                : (scenario == "exit" ? ["ef:a:0", "browse:0"] : ["ef:a:0", "ef:ab:0", "ef:abc:0", "ef:abcd:0"]))
            XCTAssertEqual(loads, expected)
            checks += 1
          }
        }
      }
    }
    XCTAssertEqual(checks, 16)
  }

  func testActualLetterKeysAcrossAnEditorSwitchWithPendingOrPaintedComposition() async throws {
    try await verifyLetterEditorControlTransitions(losesIdentifier: false)
  }

  func testLetterEditorBecomesUnknownWithoutLosingTheNextControlKey() async throws {
    try await verifyLetterEditorControlTransitions(losesIdentifier: true)
  }

  private func verifyLetterEditorControlTransitions(losesIdentifier: Bool) async throws {
    struct Outcome: Equatable {
      let document: String
      let writes: Int
      let deleted: Bool
      let preedit: String
      let candidates: [String]
    }
    let oldScheme = InputSchemePreference.scheme
    let keyName = TouchShuangpinLayoutPreference.documentKey
    let oldDocumentValue = MetasequoiaInputSessionBridge.loadSharedPreferences()?[keyName]
    let oldLayout = TouchShuangpinLayoutPreference.layout
    let oldGloss = CandidateGlossPreference.enabled
    let oldOnline = CandidateTranslationPreference.onlineEnabled
    defer {
      InputSchemePreference.scheme = oldScheme
      TouchShuangpinLayoutPreference.layout = oldLayout
      _ = MetasequoiaInputSessionBridge.updateSharedPreferences { $0[keyName] = oldDocumentValue }
      CandidateGlossPreference.enabled = oldGloss
      CandidateTranslationPreference.onlineEnabled = oldOnline
    }
    XCTAssertTrue(MetasequoiaInputSessionBridge.updateSharedPreferences { $0[keyName] = TouchShuangpinLayoutPreference.Layout.twentySixKey.rawValue })
    TouchShuangpinLayoutPreference.layout = .twentySixKey
    CandidateGlossPreference.enabled = false
    CandidateTranslationPreference.onlineEnabled = false
    let doc = BoundaryDocument()
    try attachBoundaryDocument(doc)
    var checks = 0
    let schemes: [ChineseInputScheme] = losesIdentifier ? [.microsoft, .ziranma] : [.quanpin, .shuangpin]
    for scheme in schemes {
      for width: CGFloat in [360, 428] {
        let board = controller(scheme, width: width)
        defer { board.viewWillDisappear(false); board.viewDidDisappear(false) }
        if !board.isChineseMode { board.toggleInputMode(rememberChoice: false) }
        try board.session.resumeDictionarySession()
        _ = board.session.setLearningEnabled(false)
        _ = board.session.setPrivateSession(true)
        board.asynchronousInputEnabled = true
        board.candidateTransitionStyle = .none
        XCTAssertTrue(board.typesAsynchronously("n"))
        XCTAssertTrue(!board.usesLetterGrid)
        func type(_ letters: String) throws {
          for letter in letters {
            let child = try key("字母 " + String(letter).uppercased(), in: board)
            XCTAssertTrue(child.isUserInteractionEnabled)
            child.sendActions(for: .primaryActionTriggered)
          }
        }
        func settle(_ mustPaint: Bool = false) async throws {
          board.session.flushPendingCharacters()
          for _ in 0..<300 where board.hasPendingAsynchronousInput || (mustPaint && board.visiblePreedit.isEmpty) {
            try await Task.sleep(nanoseconds: 1_000_000)
          }
          board.flushDeferredInputSnapshot()
          board.view.layoutIfNeeded()
          if mustPaint { XCTAssertFalse(board.visiblePreedit.isEmpty) }
          XCTAssertFalse(board.hasPendingAsynchronousInput)
        }
        let oldLetters = losesIdentifier ? "ni" : (scheme == .quanpin ? "nihao" : "nihc")
        for phase in ["painted", "firstPending"] {
          for boundary in ["space", "return", "delete", "newLetters"] {
            var blind: Outcome?
            for scenario in ["same", "blind", "notified"] {
              board.inputDeliveryEpoch &+= 1
              board.session.flushPendingCharacters()
              board.deferredInputSnapshot = nil
              board.deferredInputRenderScheduled = false
              board.render(board.discardComposition())
              doc.documentIdentifier = UUID()
              doc.text = "甲X"
              doc.textContentType = nil
              doc.hidesDocumentIdentifier = losesIdentifier && scenario == "same"
              doc.afterNextBeforeRead = nil
              doc.afterNextAfterRead = nil
              doc.insertionTimes.removeAll(keepingCapacity: true)
              doc.beforeReadsAtFirstDelete = nil
              board.ownEditEcho.reset()
              board.textDidChange(nil)
              try type(phase == "painted" ? oldLetters : String(oldLetters.prefix(1)))
              if phase == "painted" {
                try await settle(true)
                XCTAssertFalse(board.visibleCandidates.isEmpty)
              } else {
                XCTAssertTrue(board.visiblePreedit.isEmpty)
              }
              let oldFirst = board.visibleCandidates.first
              XCTAssertEqual(board.asynchronousInputDocument, doc.hidesDocumentIdentifier ? nil : doc.documentIdentifier)
              XCTAssertTrue(doc.insertionTimes.isEmpty)
              if scenario != "same" {
                doc.documentIdentifier = UUID()
                doc.text = "乙X"
                doc.hidesDocumentIdentifier = losesIdentifier
                if scenario == "notified" { board.textDidChange(nil) }
              }
              switch boundary {
              case "space":
                try key("空格", in: board).sendActions(for: .primaryActionTriggered)
              case "return":
                let returnKey = try XCTUnwrap(descendants(board.view).compactMap { $0 as? UIButton }
                  .first { $0.accessibilityIdentifier == "returnKey" })
                returnKey.sendActions(for: .primaryActionTriggered)
              case "delete":
                let delete = try key("删除", in: board)
                delete.sendActions(for: .touchDown)
                delete.sendActions(for: .touchUpInside)
              default:
                try type("wo")
              }
              try await settle(boundary == "newLetters")
              if scenario == "notified" {
                let expected = ["space": "乙X ", "return": "乙X\n", "delete": "乙", "newLetters": "乙X"][boundary]
                XCTAssertEqual(doc.text, expected)
                if boundary == "newLetters" { XCTAssertFalse(board.visibleCandidates.isEmpty) }
                else { XCTAssertTrue(board.visiblePreedit.isEmpty) }
              }
              if scenario == "same", phase == "painted", boundary == "space" {
                let selected = try XCTUnwrap(oldFirst)
                if scheme == .quanpin { XCTAssertEqual(selected, "你好") }
                else { XCTAssertFalse(selected.isEmpty) }
                XCTAssertEqual(doc.text.filter { !$0.isWhitespace }, "甲X" + selected.filter { !$0.isWhitespace })
              }
              let outcome = Outcome(document: doc.text, writes: doc.insertionTimes.count,
                                    deleted: doc.beforeReadsAtFirstDelete != nil, preedit: board.visiblePreedit,
                                    candidates: board.visibleCandidates)
              if scenario == "blind" { blind = outcome }
              if scenario == "notified" {
                XCTAssertEqual(try XCTUnwrap(blind), outcome, "\(scheme)/\(width)/\(phase)/\(boundary)")
              }
              checks += 1
            }
          }
        }
      }
    }
    XCTAssertEqual(checks, 96)
  }

  func testActualLetterCandidateClickBeforeAndDuringAnEditorChange() async throws {
    try await verifyDirectLetterCandidateEditorBoundary(second: false)
  }

  func testLetterSecondCandidateAcrossCredentialAndUnknownContextReads() async throws {
    try await verifyDirectLetterCandidateEditorBoundary(second: true)
  }

  private func verifyDirectLetterCandidateEditorBoundary(second: Bool) async throws {
    let position = second ? 1 : 0
    let previous = InputSchemePreference.scheme
    let oldAuto = KeyboardLayoutPreference.autoSpaceCjkLatin
    let keyName = TouchShuangpinLayoutPreference.documentKey
    let oldDoc = MetasequoiaInputSessionBridge.loadSharedPreferences()?[keyName]
    let oldLayout = TouchShuangpinLayoutPreference.layout
    let oldOnline = CandidateTranslationPreference.onlineEnabled
    defer {
      InputSchemePreference.scheme = previous
      KeyboardLayoutPreference.autoSpaceCjkLatin = oldAuto
      TouchShuangpinLayoutPreference.layout = oldLayout
      _ = MetasequoiaInputSessionBridge.updateSharedPreferences { $0[keyName] = oldDoc }
      CandidateTranslationPreference.onlineEnabled = oldOnline
    }
    XCTAssertTrue(MetasequoiaInputSessionBridge.updateSharedPreferences { $0[keyName] = TouchShuangpinLayoutPreference.Layout.twentySixKey.rawValue })
    TouchShuangpinLayoutPreference.layout = .twentySixKey
    KeyboardLayoutPreference.autoSpaceCjkLatin = true
    CandidateTranslationPreference.onlineEnabled = false
    let doc = BoundaryDocument()
    try attachBoundaryDocument(doc)
    var checks = 0
    let cases = ["same", "stableUnknown", "alreadySwitched", "notified", "pressedBeforeSwitch", "directActivation", "credential", "lostIdentifier", "switchOnBeforeRead"]
      + (second ? ["credentialOnRead", "unknownOnRead"] : [])
    let schemes: [ChineseInputScheme] = second ? [.microsoft, .ziranma] : [.quanpin, .shuangpin]
    for scheme in schemes {
      for width: CGFloat in [360, 428] {
        let board = controller(scheme, width: width)
        defer { board.viewWillDisappear(false); board.viewDidDisappear(false) }
        if !board.isChineseMode { board.toggleInputMode(rememberChoice: false) }
        try board.session.resumeDictionarySession()
        _ = board.session.setLearningEnabled(false)
        _ = board.session.setPrivateSession(true)
        board.asynchronousInputEnabled = true
        board.candidateTransitionStyle = .none
        KeyboardLayoutPreference.autoSpaceCjkLatin = true
        CandidateTranslationPreference.onlineEnabled = false
        XCTAssertTrue(board.typesAsynchronously("n"))
        for _ in 0..<2 {
          for scenario in cases {
            board.inputDeliveryEpoch &+= 1
            board.session.flushPendingCharacters()
            board.deferredInputSnapshot = nil
            board.deferredInputRenderScheduled = false
            board.render(board.discardComposition())
            doc.documentIdentifier = UUID()
            doc.text = "A"
            doc.isSecureTextEntry = false
            doc.textContentType = nil
            doc.hidesDocumentIdentifier = scenario == "stableUnknown"
            doc.afterNextBeforeRead = nil
            doc.insertionTimes.removeAll(keepingCapacity: true)
            board.ownEditEcho.reset()
            board.textDidChange(nil)
            for letter in "ni" {
              try key("字母 " + String(letter).uppercased(), in: board).sendActions(for: .primaryActionTriggered)
            }
            board.session.flushPendingCharacters()
            for _ in 0..<350 where board.visibleCandidates.count <= position || board.hasPendingAsynchronousInput {
              try await Task.sleep(nanoseconds: 1_000_000)
            }
            board.flushDeferredInputSnapshot()
            board.view.layoutIfNeeded()
            let content = try XCTUnwrap(board.visibleCandidates.dropFirst(position).first)
            XCTAssertNotNil(board.visibleCandidateIdentities.dropFirst(position).first ?? nil)
            let old = try XCTUnwrap(board.candidateStrip.buttons.dropFirst(position).first)
            XCTAssertEqual(board.asynchronousInputDocument, scenario == "stableUnknown" ? nil : doc.documentIdentifier)
            XCTAssertTrue(doc.insertionTimes.isEmpty)
            let pressedBeforeSwitch = scenario == "notified" || scenario == "pressedBeforeSwitch"
            if pressedBeforeSwitch { old.sendActions(for: .touchDown) }
            var afterRead = false
            switch scenario {
            case "alreadySwitched", "notified", "pressedBeforeSwitch", "directActivation":
              doc.documentIdentifier = UUID()
              doc.text = "B"
              if scenario == "notified" { board.textDidChange(nil) }
            case "credential":
              doc.textContentType = .oneTimeCode
            case "lostIdentifier":
              doc.documentIdentifier = UUID()
              doc.hidesDocumentIdentifier = true
              doc.text = "B"
            case "switchOnBeforeRead", "credentialOnRead", "unknownOnRead":
              doc.afterNextBeforeRead = {
                afterRead = true
                if scenario == "credentialOnRead" { doc.textContentType = .oneTimeCode }
                else if scenario == "unknownOnRead" { doc.hidesDocumentIdentifier = true }
                else { doc.documentIdentifier = UUID(); doc.text = "B" }
              }
            default: break
            }
            if !pressedBeforeSwitch && scenario != "directActivation" && (!second || scenario != "stableUnknown") { old.sendActions(for: .touchDown) }
            old.sendActions(for: .primaryActionTriggered)
            doc.afterNextBeforeRead = nil
            if scenario == "same" || scenario == "stableUnknown" {
              XCTAssertEqual(doc.text.filter { !$0.isWhitespace }, "A" + content)
              XCTAssertEqual(doc.insertionTimes.count, 1)
            }
            if pressedBeforeSwitch {
              XCTAssertEqual(doc.text, "B")
              XCTAssertTrue(doc.insertionTimes.isEmpty)
            }
            let lateContext = ["switchOnBeforeRead", "credentialOnRead", "unknownOnRead"]
            if lateContext.contains(scenario) { XCTAssertTrue(afterRead) }
            if !["same", "stableUnknown", "notified", "pressedBeforeSwitch"].contains(scenario) {
              let expected = ["credential", "credentialOnRead", "unknownOnRead"].contains(scenario) ? "A" : "B"
              XCTAssertEqual(doc.text, expected)
              XCTAssertTrue(doc.insertionTimes.isEmpty)
              XCTAssertTrue(board.visiblePreedit.isEmpty)
            }
            if !second && (scenario == "alreadySwitched" || scenario == "switchOnBeforeRead") {
              for letter in "wo" {
                try key("字母 " + String(letter).uppercased(), in: board).sendActions(for: .primaryActionTriggered)
              }
              board.session.flushPendingCharacters()
              for _ in 0..<350 where board.visibleCandidates.isEmpty || board.hasPendingAsynchronousInput {
                try await Task.sleep(nanoseconds: 1_000_000)
              }
              board.flushDeferredInputSnapshot()
              let freshText = try XCTUnwrap(board.visibleCandidates.first)
              let fresh = try XCTUnwrap(board.candidateStrip.buttons.first)
              fresh.sendActions(for: .touchDown)
              fresh.sendActions(for: .primaryActionTriggered)
              XCTAssertEqual(doc.text.filter { !$0.isWhitespace }, "B" + freshText)
              XCTAssertEqual(doc.insertionTimes.count, 1)
            }
            checks += 1
          }
        }
      }
    }
    XCTAssertEqual(checks, second ? 88 : 72)
  }

  func testExpandedLetterCandidateBeforeAfterAndDuringEditorChange() async throws {
    try await verifyExpandedLetterEditorBoundary(deep: false)
  }

  func testExpandedLetterCandidateDeepScrollKeepsRowsAndChecksLateContextChanges() async throws {
    try await verifyExpandedLetterEditorBoundary(deep: true)
  }

  private func verifyExpandedLetterEditorBoundary(deep: Bool) async throws {
    let previous = InputSchemePreference.scheme
    let oldAuto = KeyboardLayoutPreference.autoSpaceCjkLatin
    let keyName = TouchShuangpinLayoutPreference.documentKey
    let oldDoc = MetasequoiaInputSessionBridge.loadSharedPreferences()?[keyName]
    let oldLayout = TouchShuangpinLayoutPreference.layout
    let oldOnline = CandidateTranslationPreference.onlineEnabled
    defer {
      InputSchemePreference.scheme = previous
      KeyboardLayoutPreference.autoSpaceCjkLatin = oldAuto
      TouchShuangpinLayoutPreference.layout = oldLayout
      _ = MetasequoiaInputSessionBridge.updateSharedPreferences { $0[keyName] = oldDoc }
      CandidateTranslationPreference.onlineEnabled = oldOnline
    }
    XCTAssertTrue(MetasequoiaInputSessionBridge.updateSharedPreferences { $0[keyName] = TouchShuangpinLayoutPreference.Layout.twentySixKey.rawValue })
    TouchShuangpinLayoutPreference.layout = .twentySixKey
    KeyboardLayoutPreference.autoSpaceCjkLatin = true
    CandidateTranslationPreference.onlineEnabled = false
    let doc = BoundaryDocument()
    try attachBoundaryDocument(doc)
    let cases = ["same", "stableUnknown", "openBeforeSwitch", "openAfterSwitch", "openAfterUnpaintedSwitch",
                 "notified", "credential", "unknownBeforeOpen", "switchOnBeforeRead"]
      + (deep ? ["credentialOnRead", "unknownOnRead"] : [])
    var checks = 0
    let schemes: [ChineseInputScheme] = deep ? [.microsoft, .ziranma] : [.quanpin, .shuangpin]
    for scheme in schemes {
      for width: CGFloat in [360, 428] {
        let board = controller(scheme, width: width)
        defer { board.viewWillDisappear(false); board.viewDidDisappear(false) }
        if !board.isChineseMode { board.toggleInputMode(rememberChoice: false) }
        try board.session.resumeDictionarySession()
        _ = board.session.setLearningEnabled(false)
        _ = board.session.setPrivateSession(true)
        board.asynchronousInputEnabled = true
        board.candidateTransitionStyle = .none
        KeyboardLayoutPreference.autoSpaceCjkLatin = true
        CandidateTranslationPreference.onlineEnabled = false
        XCTAssertTrue(board.typesAsynchronously("n"))
        let host = UIViewController()
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: width, height: 480))
        window.rootViewController = host
        window.isHidden = false
        host.view.addSubview(board.view)
        board.view.frame = CGRect(x: 0, y: 30, width: width, height: KeyboardViewController.defaultKeyboardHeight)
        defer { board.view.removeFromSuperview(); window.isHidden = true }
        func expand() async throws -> (KeyboardCandidatePanelView, UIButton, String, [String], Int)? {
          board.expandCandidatesButton.sendActions(for: .primaryActionTriggered)
          board.view.layoutIfNeeded()
          guard let panel = board.candidatePanel else { return nil }
          panel.layoutIfNeeded()
          let snapshot = try XCTUnwrap(board.candidatePanelSnapshot)
          if !deep {
            let matches = descendants(panel).compactMap { $0 as? UIButton }.filter { !$0.isHidden }
            for (offset, entry) in snapshot.entries.prefix(12).enumerated() {
              let hasHan = entry.text.unicodeScalars.contains { (0x3400...0x9fff).contains($0.value) }
              let id = "panelCandidate-\(offset + 1)"
              if hasHan, let key = matches.first(where: { $0.accessibilityIdentifier == id &&
                panel.convert($0.bounds, from: $0).intersects(panel.bounds) }) {
                return (panel, key, entry.text, snapshot.entries.map(\.text), offset)
              }
            }
            XCTFail("missing visible expanded Chinese candidate")
            return nil
          }
          let grid = try XCTUnwrap(descendants(panel).compactMap { $0 as? UICollectionView }.first)
          XCTAssertGreaterThan(snapshot.entries.count, 48, "long genuine candidate list")
          grid.setNeedsLayout()
          grid.layoutIfNeeded()
          let target = IndexPath(item: 48, section: 0)
          guard grid.numberOfItems(inSection: 0) > target.item else {
            XCTFail("refuse to scroll before the destination row exists"); return nil
          }
          grid.scrollToItem(at: target, at: .centeredVertically, animated: false)
          for _ in 0..<180 {
            grid.setNeedsLayout()
            grid.layoutIfNeeded()
            if grid.indexPathsForVisibleItems.contains(target) { break }
            try await Task.sleep(nanoseconds: 1_000_000)
          }
          XCTAssertGreaterThan(grid.contentOffset.y, 0)
          XCTAssertTrue(grid.indexPathsForVisibleItems.contains(target))
          for cellPath in grid.indexPathsForVisibleItems.sorted(by: { $0.item < $1.item }) where cellPath.item >= 32 {
            guard snapshot.entries.indices.contains(cellPath.item), let cell = grid.cellForItem(at: cellPath) else { continue }
            let entry = snapshot.entries[cellPath.item]
            let han = entry.text.unicodeScalars.contains { (0x3400...0x9fff).contains($0.value) }
            let id = "panelCandidate-\(cellPath.item + 1)"
            if han, let key = descendants(cell).compactMap({ $0 as? UIButton }).first(where: { $0.accessibilityIdentifier == id }) {
              return (panel, key, entry.text, snapshot.entries.map(\.text), cellPath.item)
            }
          }
          XCTFail("no visible Han candidate after scrolling in \(scheme) / \(width)")
          return nil
        }
        for _ in 0..<2 {
          for scenario in cases {
            board.closeKeyboardPicker(animateCandidatePanel: false)
            board.inputDeliveryEpoch &+= 1
            board.session.flushPendingCharacters()
            board.deferredInputSnapshot = nil
            board.deferredInputRenderScheduled = false
            board.render(board.discardComposition())
            doc.documentIdentifier = UUID()
            doc.text = "A"
            doc.isSecureTextEntry = false
            doc.textContentType = nil
            doc.hidesDocumentIdentifier = scenario == "stableUnknown"
            doc.afterNextBeforeRead = nil
            doc.insertionTimes.removeAll(keepingCapacity: true)
            board.ownEditEcho.reset()
            board.textDidChange(nil)
            for letter in (deep ? "yi" : "ni") {
              try key("字母 " + String(letter).uppercased(), in: board).sendActions(for: .primaryActionTriggered)
            }
            board.session.flushPendingCharacters()
            for _ in 0..<350 where board.visibleCandidates.isEmpty || board.hasPendingAsynchronousInput {
              try await Task.sleep(nanoseconds: 1_000_000)
            }
            board.flushDeferredInputSnapshot()
            let beforePending = board.visiblePreedit
            XCTAssertFalse(beforePending.isEmpty)
            XCTAssertFalse(board.expandCandidatesButton.isHidden, "expand must have a visible real key")
            if scenario == "openAfterUnpaintedSwitch" {
              try key("字母 H", in: board).sendActions(for: .primaryActionTriggered)
              XCTAssertEqual(board.visiblePreedit, beforePending)
            }
            XCTAssertTrue(doc.insertionTimes.isEmpty)
            let expandsAfter = ["openAfterSwitch", "openAfterUnpaintedSwitch", "unknownBeforeOpen"].contains(scenario)
            var opened: (KeyboardCandidatePanelView, UIButton, String, [String], Int)?
            if !expandsAfter { opened = try await expand() }
            if !expandsAfter { XCTAssertNotNil(opened, scenario) }
            var read = false
            switch scenario {
            case "openBeforeSwitch", "openAfterSwitch", "openAfterUnpaintedSwitch", "notified":
              doc.documentIdentifier = UUID()
              doc.text = "B"
              if scenario == "notified" { board.textDidChange(nil) }
            case "credential":
              doc.textContentType = .oneTimeCode
            case "unknownBeforeOpen":
              doc.documentIdentifier = UUID()
              doc.hidesDocumentIdentifier = true
              doc.text = "B"
            case "switchOnBeforeRead", "credentialOnRead", "unknownOnRead":
              doc.afterNextBeforeRead = {
                read = true
                if scenario == "credentialOnRead" { doc.textContentType = .oneTimeCode }
                else if scenario == "unknownOnRead" { doc.hidesDocumentIdentifier = true }
                else { doc.documentIdentifier = UUID(); doc.text = "B" }
              }
            default: break
            }
            if expandsAfter { opened = try await expand() }
            let content = opened?.2 ?? ""
            opened?.1.sendActions(for: .primaryActionTriggered)
            doc.afterNextBeforeRead = nil
            if scenario == "same" || scenario == "stableUnknown" {
              XCTAssertEqual(doc.text.filter { !$0.isWhitespace }, "A" + content)
              XCTAssertEqual(doc.insertionTimes.count, 1)
            }
            if scenario == "notified" || scenario == "openBeforeSwitch" {
              XCTAssertEqual(doc.text, "B")
              XCTAssertTrue(doc.insertionTimes.isEmpty)
            }
            let late = ["switchOnBeforeRead", "credentialOnRead", "unknownOnRead"]
            if late.contains(scenario) { XCTAssertTrue(read) }
            if expandsAfter || scenario == "credential" || late.contains(scenario) {
              XCTAssertTrue(doc.insertionTimes.isEmpty)
              let expected = ["credential", "credentialOnRead", "unknownOnRead"].contains(scenario) ? "A" : "B"
              XCTAssertEqual(doc.text, expected)
              XCTAssertTrue(board.visiblePreedit.isEmpty)
              XCTAssertNil(board.candidatePanel)
              if expandsAfter { XCTAssertNil(opened) }
            }
            if !deep && ["openAfterSwitch", "openAfterUnpaintedSwitch", "switchOnBeforeRead"].contains(scenario) {
              for letter in "wo" {
                try key("字母 " + String(letter).uppercased(), in: board).sendActions(for: .primaryActionTriggered)
              }
              board.session.flushPendingCharacters()
              for _ in 0..<350 where board.visibleCandidates.isEmpty || board.hasPendingAsynchronousInput {
                try await Task.sleep(nanoseconds: 1_000_000)
              }
              board.flushDeferredInputSnapshot()
              let freshPanel = try await expand()
              let fresh = try XCTUnwrap(freshPanel)
              fresh.1.sendActions(for: .primaryActionTriggered)
              XCTAssertEqual(doc.text.filter { !$0.isWhitespace }, "B" + fresh.2)
              XCTAssertEqual(doc.insertionTimes.count, 1)
            }
            checks += 1
            withExtendedLifetime(opened) {}
          }
        }
      }
    }
    XCTAssertEqual(checks, deep ? 88 : 72)
  }

  func testNineKeySpaceButtonOnlyConvertsArmedPunctuation() throws {
    let previous = InputSchemePreference.scheme
    let preferences = MetasequoiaInputSessionBridge.loadSharedPreferences() ?? [:]
    let keys = ["smart_punctuation", "smart_punctuation_space_convert"]
    defer {
      InputSchemePreference.scheme = previous
      _ = MetasequoiaInputSessionBridge.updateSharedPreferences { doc in
        for key in keys { doc[key] = preferences[key] }
      }
    }
    XCTAssertTrue(MetasequoiaInputSessionBridge.updateSharedPreferences { doc in
      for key in keys { doc[key] = true }
    })
    let doc = BoundaryDocument()
    try attachBoundaryDocument(doc)
    let keyboard = controller(.nineKey)
    defer { keyboard.viewWillDisappear(false); keyboard.viewDidDisappear(false) }
    if !keyboard.isChineseMode { keyboard.toggleInputMode(rememberChoice: false) }
    _ = keyboard.session.setLearningEnabled(false)
    _ = keyboard.session.setPrivateSession(true)
    let space = try key("空格", in: keyboard)
    func press() { space.sendActions(for: .primaryActionTriggered) }

    doc.text = "甲。"
    keyboard.clearSmartPunctuationArming()
    press()
    XCTAssertEqual(doc.text, "甲。 ")

    doc.text = "甲。"
    keyboard.armSmartPunctuation(".", commit: "。", editor: keyboard.smartPunctuationEditor)
    XCTAssertNotNil(keyboard.armedSpaceConversion)
    press()
    XCTAssertEqual(doc.text, "甲.", "有效武装仍改写句号，不添空格")

    doc.text = "甲。"
    keyboard.armSmartPunctuation(".", commit: "。", editor: keyboard.smartPunctuationEditor)
    XCTAssertNotNil(keyboard.armedSpaceConversion)
    doc.text = "甲好"
    press()
    XCTAssertEqual(doc.text, "甲好 ", "光标前不是同一标点时不得改写")
    XCTAssertNil(keyboard.armedSpaceConversion)

    doc.text = "甲"
    keyboard.asynchronousInputEnabled = true
    for digit in "64426" { keyboard.handleCharacter(String(digit)) }
    XCTAssertTrue(keyboard.hasPendingAsynchronousInput)
    press()
    XCTAssertTrue(doc.text.hasPrefix("甲"))
    XCTAssertGreaterThan(doc.text.count, 1)
    XCTAssertFalse(doc.text.hasSuffix(" "))
    XCTAssertFalse(keyboard.hasComposition)
  }

  func testNineKeyPunctuationCannotCommitOldSpellingAfterEitherHostRead() async throws {
    let previous = InputSchemePreference.scheme
    let key = TouchKeyLayoutStyle.nineKeyDocumentKey
    let stored = MetasequoiaInputSessionBridge.loadSharedPreferences()?[key]
    let mirror = TouchKeyLayoutStyle.mirrored
    let autoSpacing = KeyboardLayoutPreference.autoSpaceCjkLatin
    let online = CandidateTranslationPreference.onlineEnabled
    defer {
      InputSchemePreference.scheme = previous
      _ = MetasequoiaInputSessionBridge.updateSharedPreferences { $0[key] = stored }
      TouchKeyLayoutStyle.mirrored = mirror
      KeyboardLayoutPreference.autoSpaceCjkLatin = autoSpacing
      CandidateTranslationPreference.onlineEnabled = online
    }
    KeyboardLayoutPreference.autoSpaceCjkLatin = true
    CandidateTranslationPreference.onlineEnabled = false
    let doc = BoundaryDocument()
    try attachBoundaryDocument(doc)
    var rows = [[String: Any]]()
    for style: TouchNineKeyStyle in [.standard, .iosNative] {
      XCTAssertTrue(MetasequoiaInputSessionBridge.updateSharedPreferences { $0[key] = style.rawValue })
      TouchKeyLayoutStyle.mirrored = TouchKeyLayoutStyle(nineKey: style)
      let board = controller(.nineKey)
      defer {
        doc.afterNextBeforeRead = nil
        board.viewWillDisappear(false)
        board.viewDidDisappear(false)
      }
      if !board.isChineseMode { board.toggleInputMode(rememberChoice: false) }
      try board.session.resumeDictionarySession()
      _ = board.session.setLearningEnabled(false)
      _ = board.session.setPrivateSession(true)
      board.asynchronousInputEnabled = true
      board.candidateTransitionStyle = .none
      KeyboardLayoutPreference.autoSpaceCjkLatin = true
      CandidateTranslationPreference.onlineEnabled = false
      XCTAssertEqual(board.activeKeyLayoutStyle.nineKey, style)
      for symbol in [",", "."] {
        let shownMarks = symbol == "," ? ["，", ","] : ["。", "."]
        for scenario in ["same", "idle", "alreadySwitched", "earlyFocus", "earlyCredential",
                         "earlyUnknown", "lateFocus", "lateCredential", "lateUnknown"] {
          board.closeKeyboardPicker(animateCandidatePanel: false)
          board.render(board.discardComposition())
          board.clearSmartPunctuationArming()
          doc.documentIdentifier = UUID()
          doc.text = "A"
          doc.textContentType = nil
          doc.hidesDocumentIdentifier = false
          doc.afterNextBeforeRead = nil
          doc.insertionTimes.removeAll(keepingCapacity: true)
          board.ownEditEcho.reset()
          board.textDidChange(nil)
          if scenario != "idle" {
            for digit in "6442" { board.handleCharacter(String(digit)) }
            try await waitForNineKeyRefresh(board)
            board.flushDeferredInputSnapshot()
            XCTAssertEqual(board.currentNineKeyPreedit, "6442")
            XCTAssertEqual(board.asynchronousInputDocument, doc.documentIdentifier)
            board.handleCharacter("6")
            XCTAssertTrue(board.hasPendingAsynchronousInput)
          }
          var reached = false
          let change = {
            reached = true
            if scenario.hasSuffix("Focus") {
              doc.documentIdentifier = UUID(); doc.text = "B"
            } else if scenario.hasSuffix("Credential") {
              doc.textContentType = .oneTimeCode
            } else {
              doc.hidesDocumentIdentifier = true
            }
          }
          if scenario == "alreadySwitched" {
            doc.documentIdentifier = UUID(); doc.text = "B"
          } else if scenario.hasPrefix("early") {
            doc.afterNextBeforeRead = change
          } else if scenario.hasPrefix("late") {
            doc.afterNextBeforeRead = { doc.afterNextBeforeRead = change }
          }
          board.handleSymbol(symbol, playClick: false)
          let detail = "\(style.rawValue)/\(symbol)/\(scenario)"
          let normalized = doc.text.filter { !$0.isWhitespace }
          if ["same", "idle", "alreadySwitched"].contains(scenario) {
            XCTAssertEqual(doc.insertionTimes.count, 1, detail)
            let prefix = scenario == "same" ? "A你好" : scenario == "idle" ? "A" : "B"
            XCTAssertTrue(shownMarks.contains { normalized == prefix + $0 }, detail)
          } else {
            XCTAssertTrue(reached, detail)
            XCTAssertEqual(doc.insertionTimes.count, 0, detail)
            XCTAssertEqual(normalized, scenario.hasSuffix("Focus") ? "B" : "A", detail)
          }
          rows.append(["layout": style.rawValue, "symbol": symbol, "scenario": scenario,
                       "reached": reached, "writes": doc.insertionTimes.count, "result": doc.text])
          doc.afterNextBeforeRead = nil
        }
      }
    }
    XCTAssertEqual(rows.count, 36)
    let trace = XCTAttachment(data: try JSONSerialization.data(withJSONObject: rows), uniformTypeIdentifier: "public.json")
    trace.name = "nine-key-punctuation-write-editor.json"
    trace.lifetime = .keepAlways
    add(trace)
  }

  func testNineKeyPunctuationKeepsDecimalAndRepeatAndCommitsPendingInput() throws {
    let previous = InputSchemePreference.scheme
    let preferences = MetasequoiaInputSessionBridge.loadSharedPreferences() ?? [:]
    let enabled = ["smart_punctuation", "smart_punctuation_repeat", "smart_punctuation_direct_digit"]
    let changed = enabled + ["punctuation_lock"]
    defer {
      InputSchemePreference.scheme = previous
      _ = MetasequoiaInputSessionBridge.updateSharedPreferences { doc in
        for key in changed { doc[key] = preferences[key] }
      }
    }
    XCTAssertTrue(MetasequoiaInputSessionBridge.updateSharedPreferences { doc in
      for key in enabled { doc[key] = true }
      doc["punctuation_lock"] = "follow"
    })
    let doc = BoundaryDocument()
    try attachBoundaryDocument(doc)
    let keyboard = controller(.nineKey)
    defer { keyboard.viewWillDisappear(false); keyboard.viewDidDisappear(false) }
    if !keyboard.isChineseMode { keyboard.toggleInputMode(rememberChoice: false) }
    keyboard.session.setChinesePunctuation(true)
    _ = keyboard.session.setLearningEnabled(false)
    _ = keyboard.session.setPrivateSession(true)

    doc.text = "甲1"
    keyboard.handleSymbol(".")
    XCTAssertEqual(doc.text, "甲1.", "数字后的第一次句点保留 ASCII")
    XCTAssertNotNil(keyboard.armedPunctuationRepeat)
    keyboard.handleSymbol(".")
    XCTAssertEqual(doc.text, "甲1。", "重复句点仍替换，不是追加")

    doc.text = "甲2"
    keyboard.handleSymbol(".")
    XCTAssertNotNil(keyboard.armedPunctuationRepeat)
    doc.text = "乙2"
    keyboard.handleSymbol(".")
    XCTAssertEqual(doc.text, "乙2.", "宿主改掉上次的标点后，不得替换其他文字")

    var reference = ""
    for asynchronous in [false, true] {
      keyboard.render(keyboard.discardComposition())
      keyboard.clearSmartPunctuationArming()
      doc.text = "甲"
      keyboard.session.invalidateSurroundingContextCache()
      keyboard.asynchronousInputEnabled = asynchronous
      for digit in "64426" { keyboard.handleCharacter(String(digit)) }
      if asynchronous { XCTAssertTrue(keyboard.hasPendingAsynchronousInput) }
      keyboard.handleSymbol(",")
      XCTAssertTrue(doc.text.hasPrefix("甲"))
      XCTAssertTrue(doc.text.hasSuffix("，"))
      XCTAssertGreaterThan(doc.text.count, 2, "已有组字需先上屏，不吞词")
      if asynchronous { XCTAssertEqual(doc.text, reference) } else { reference = doc.text }
      XCTAssertFalse(keyboard.hasComposition)
      XCTAssertFalse(keyboard.hasPendingAsynchronousInput)
    }
  }

  /// 对照新控制器恢复、同会话连打和换输入框；计时不包含系统弹出动画。
  func testNineKeyFirstCandidatesDuringSessionResume() async throws {
    let previousScheme = InputSchemePreference.scheme
    let previousGloss = CandidateGlossPreference.enabled
    defer {
      InputSchemePreference.scheme = previousScheme
      CandidateGlossPreference.enabled = previousGloss
    }
    InputSchemePreference.scheme = .nineKey
    setCandidateGloss(true)
    let doc = BoundaryDocument()
    doc.text = ""
    try attachBoundaryDocument(doc)
    var samples: [String: [Double]] = [:]
    let sequence = "64426"

    func measure(_ controller: KeyboardViewController, group: String, touched: Bool,
                 cadence: Double, since focusStart: Double) async throws {
      let area = try XCTUnwrap(controller.keyboardRoot as? KeyAreaStackView)
      let firstStart = CACurrentMediaTime()
      let oldTouchCount = controller.touchCharacterCount
      var finalStart = firstStart
      var firstCandidate: Double?
      var resumeCompleted: Double?
      func observe() {
        let now = CACurrentMediaTime()
        if resumeCompleted == nil, !controller.session.isResumingSession { resumeCompleted = now }
        if firstCandidate == nil, !controller.visibleCandidates.isEmpty { firstCandidate = now }
      }
      let beganDuringResume = controller.session.isResumingSession
      for (index, digit) in sequence.enumerated() {
        let scheduled = firstStart + Double(index) * cadence
        while scheduled > CACurrentMediaTime() {
          observe()
          try await Task.sleep(nanoseconds: 1_000_000)
        }
        let key = try XCTUnwrap(controller.nineKeyTapDigitButton(for: String(digit)))
        let frame = KeyAreaStackView.layoutFrame(of: key, in: area)
        XCTAssertFalse(frame.isEmpty)
        let point = touched ? CGPoint(x: frame.midX, y: frame.midY) : nil
        finalStart = CACurrentMediaTime()
        controller.handleCharacter(String(digit), touchDown: point, isRealTouch: touched)
        if index == 0 {
          samples["\(group)-first-callback", default: []].append((CACurrentMediaTime() - finalStart) * 1000)
        }
        observe()
      }
      let deadline = CACurrentMediaTime() + 5
      while controller.hasPendingAsynchronousInput || controller.session.isResumingSession {
        guard CACurrentMediaTime() < deadline else {
          XCTFail("会话或候选未在 5 秒内完成：\(group)")
          return
        }
        observe()
        try await Task.sleep(nanoseconds: 1_000_000)
      }
      observe()
      controller.view.layoutIfNeeded()
      let settled = CACurrentMediaTime()
      XCTAssertEqual(controller.currentNineKeyPreedit, sequence, group)
      XCTAssertTrue(controller.visibleCandidates.contains("你好"), group)
      XCTAssertEqual(controller.touchCharacterCount - oldTouchCount, touched ? sequence.count : 0, group)
      XCTAssertEqual(doc.text, "", "候选不能擅自上屏：\(group)")
      let first = try XCTUnwrap(firstCandidate)
      samples["\(group)-first-candidate", default: []].append((first - firstStart) * 1000)
      samples["\(group)-focus-to-first-candidate", default: []].append((first - focusStart) * 1000)
      samples["\(group)-last-to-layout", default: []].append((settled - finalStart) * 1000)
      samples["\(group)-focus-to-layout", default: []].append((settled - focusStart) * 1000)
      if beganDuringResume {
        samples["\(group)-resume", default: []].append((try XCTUnwrap(resumeCompleted) - focusStart) * 1000)
      }
    }

    for (round, touched) in [false, true, true, false, false, true, true, false].enumerated() {
      doc.text = ""
      doc.documentIdentifier = UUID()
      let controller = KeyboardViewController()
      controller.resumesSessionAsynchronously = true
      controller.asynchronousInputEnabled = true
      controller.adaptiveTouchOffsetEnabled = false
      controller.loadViewIfNeeded()
      controller.view.frame = CGRect(x: 0, y: 0, width: 390, height: KeyboardViewController.defaultKeyboardHeight)
      if !controller.isChineseMode { controller.toggleInputMode(rememberChoice: false) }
      controller.view.layoutIfNeeded()
      defer { controller.viewWillDisappear(false); controller.viewDidDisappear(false) }
      XCTAssertTrue(controller.session.dictionarySessionSuspended)
      let mode = touched ? "center" : "no-touch"
      let start = CACurrentMediaTime()
      controller.viewWillAppear(false)
      controller.view.layoutIfNeeded()
      XCTAssertTrue(controller.session.isResumingSession, "必须覆盖会话未交付时抢跑首键")
      samples["rebuild-\(mode)-appearance", default: []].append((CACurrentMediaTime() - start) * 1000)
      try await measure(controller, group: "rebuild-\(mode)", touched: touched, cadence: 0.040, since: start)
      let first = try XCTUnwrap(samples["rebuild-\(mode)-focus-to-first-candidate"]?.last)
      let full = try XCTUnwrap(samples["rebuild-\(mode)-focus-to-layout"]?.last)
      print("NINECOLD round=\(round + 1) mode=\(mode) focusToFirst=\(first) focusToFull=\(full)")

      controller.render(controller.discardComposition())
      try await measure(controller, group: "warm-\(mode)", touched: touched,
                        cadence: 0.040, since: CACurrentMediaTime())

      controller.render(controller.discardComposition())
      controller.handleCharacter("9", touchDown: nil, isRealTouch: false)
      XCTAssertTrue(controller.hasPendingAsynchronousInput)
      let switchStart = CACurrentMediaTime()
      doc.documentIdentifier = UUID()
      controller.textDidChange(nil)
      XCTAssertFalse(controller.hasComposition, "旧输入框组字不能污染新输入框")
      try await measure(controller, group: "field-\(mode)", touched: touched, cadence: 0.040, since: switchStart)
    }
    for label in samples.keys.sorted() { report("cold-\(label)", samples[label, default: []]) }
  }

  func testNineKeyCandidateLabelFitsVisibleFirstWord() async throws {
    let previous = InputSchemePreference.scheme
    defer { InputSchemePreference.scheme = previous }
    setCandidateGloss(false)
    let controller = self.controller(.nineKey)
    defer { controller.viewWillDisappear(false); controller.viewDidDisappear(false) }
    if !controller.isChineseMode { controller.toggleInputMode(rememberChoice: false) }
    controller.asynchronousInputEnabled = true
    controller.candidateTransitionStyle = .none
    var measured = 0
    for round in 0..<3 {
      for sequence in ["64426", "43696", "5468426842674436426", "7487832"] {
        controller.render(controller.discardComposition())
        for digit in sequence {
          controller.handleCharacter(String(digit))
          let deadline = CACurrentMediaTime() + 3
          while controller.hasPendingAsynchronousInput && CACurrentMediaTime() < deadline {
            try await Task.sleep(nanoseconds: 1_000_000)
          }
          guard let word = controller.visibleCandidates.first, let chip = controller.candidateStrip.buttons.first else { continue }
          controller.view.layoutIfNeeded()
          chip.layoutIfNeeded()
          let label = try XCTUnwrap(chip.titleLabel)
          let natural = label.attributedText?.size().width
            ?? (word as NSString).size(withAttributes: [.font: label.font as Any]).width
          let available = label.bounds.width
          if word.count > 1 { measured += 1 }
          if round == 0 || available + 1 < natural {
            print("CHIP wordChars=\(word.count) label=\(available) natural=\(natural) chip=\(chip.bounds.width) row=\(controller.candidateScrollView.bounds.width) trunc=\(label.lineBreakMode.rawValue)")
          }
          XCTAssertEqual(label.numberOfLines, 1)
          XCTAssertGreaterThanOrEqual(available + 1 / max(1, label.traitCollection.displayScale), natural, "首选标题的布局必须容下实际候选")
        }
        controller.candidateStrip.buttons.first?.sendActions(for: .primaryActionTriggered)
      }
    }
    XCTAssertGreaterThan(measured, 0, "必须确实验证多字首选")
  }

  /// 最后一个数字已投递，按下时看见的还是旧词。无论新页在抬手前还是之后到达，不能按旧位置选新词。
  func testNineKeyTapAcrossPendingRefresh() async throws {
    let previous = InputSchemePreference.scheme
    defer { InputSchemePreference.scheme = previous }
    let doc = BoundaryDocument()
    try attachBoundaryDocument(doc)
    let keyboard = controller(.nineKey)
    defer { keyboard.viewWillDisappear(false); keyboard.viewDidDisappear(false) }
    if !keyboard.isChineseMode { keyboard.toggleInputMode(rememberChoice: false) }
    _ = keyboard.session.setLearningEnabled(false)
    _ = keyboard.session.setPrivateSession(true)
    keyboard.asynchronousInputEnabled = true
    for slot in 0...1 {
      for refreshBeforeLift in [false, true] {
        keyboard.render(keyboard.discardComposition())
        doc.text = "甲"
        for digit in "6442" { keyboard.handleCharacter(String(digit)) }
        try await waitForNineKeyRefresh(keyboard)
        let oldWord = try XCTUnwrap(keyboard.visibleCandidates.dropFirst(slot).first)
        let chip = try XCTUnwrap(keyboard.candidateStrip.buttons.dropFirst(slot).first)
        keyboard.handleCharacter("6")
        XCTAssertTrue(keyboard.hasPendingAsynchronousInput)
        chip.sendActions(for: .touchDown)
        if refreshBeforeLift { try await waitForNineKeyRefresh(keyboard) }
        chip.sendActions(for: .primaryActionTriggered)
        try await waitForNineKeyRefresh(keyboard)
        XCTAssertEqual(doc.text, "甲", "不应上屏位置相同的新词")
        XCTAssertEqual(keyboard.currentNineKeyPreedit, "64426", "保留末键和完整组字")
        guard keyboard.currentNineKeyPreedit == "64426" else { continue }
        if slot == 1 { XCTAssertNotEqual(oldWord, try XCTUnwrap(keyboard.visibleCandidates.dropFirst(slot).first)) }
        let expected = try XCTUnwrap(keyboard.visibleCandidates.first)
        let first = try XCTUnwrap(keyboard.candidateStrip.buttons.first)
        first.sendActions(for: .touchDown)
        first.sendActions(for: .primaryActionTriggered)
        XCTAssertEqual(doc.text, "甲" + expected)
      }
    }
  }

  /// 跨输入框和同一框重输相同候选：文本虽然没变，旧手势不能沿用。取消后读屏可直接激活当前项。
  func testNineKeyTapAfterSwitchOrRetype() async throws {
    let previous = InputSchemePreference.scheme
    defer { InputSchemePreference.scheme = previous }
    let doc = BoundaryDocument()
    try attachBoundaryDocument(doc)
    let keyboard = controller(.nineKey)
    defer { keyboard.viewWillDisappear(false); keyboard.viewDidDisappear(false) }
    if !keyboard.isChineseMode { keyboard.toggleInputMode(rememberChoice: false) }
    _ = keyboard.session.setLearningEnabled(false)
    _ = keyboard.session.setPrivateSession(true)
    keyboard.asynchronousInputEnabled = true
    for switchField in [false, true] {
      keyboard.render(keyboard.discardComposition())
      doc.text = "甲"
      for digit in "64426" { keyboard.handleCharacter(String(digit)) }
      try await waitForNineKeyRefresh(keyboard)
      let word = try XCTUnwrap(keyboard.visibleCandidates.first)
      let old = try XCTUnwrap(keyboard.candidateStrip.buttons.first)
      old.sendActions(for: .touchDown)
      keyboard.handleCharacter("6")
      XCTAssertTrue(keyboard.hasPendingAsynchronousInput)
      if switchField {
        doc.documentIdentifier = UUID()
        doc.text = "乙"
        keyboard.textDidChange(nil)
      } else {
        keyboard.render(keyboard.discardComposition())
      }
      let prefix = switchField ? "乙" : "甲"
      XCTAssertEqual(doc.text, prefix)
      for digit in "64426" { keyboard.handleCharacter(String(digit)) }
      try await waitForNineKeyRefresh(keyboard)
      XCTAssertEqual(keyboard.visibleCandidates.first, word)
      old.sendActions(for: .primaryActionTriggered)
      XCTAssertEqual(doc.text, prefix)
      XCTAssertEqual(keyboard.currentNineKeyPreedit, "64426")
      guard keyboard.currentNineKeyPreedit == "64426" else { continue }
      let first = try XCTUnwrap(keyboard.candidateStrip.buttons.first)
      first.sendActions(for: .touchDown)
      first.sendActions(for: switchField ? .touchCancel : .touchUpOutside)
      keyboard.handleCharacter("6")
      try await waitForNineKeyRefresh(keyboard)
      let next = try XCTUnwrap(keyboard.visibleCandidates.first)
      first.sendActions(for: .primaryActionTriggered)
      XCTAssertEqual(doc.text, prefix + next)
    }
  }

  /// 展开没找到时可以原样返回接着补键。面板的旧候选不能提交到新一代组字。
  func testNineKeyCloseExpandedPanelAndContinueTyping() async throws {
    let previous = InputSchemePreference.scheme
    defer { InputSchemePreference.scheme = previous }
    let doc = BoundaryDocument()
    try attachBoundaryDocument(doc)
    let keyboard = controller(.nineKey)
    defer { keyboard.viewWillDisappear(false); keyboard.viewDidDisappear(false) }
    if !keyboard.isChineseMode { keyboard.toggleInputMode(rememberChoice: false) }
    _ = keyboard.session.setLearningEnabled(false)
    _ = keyboard.session.setPrivateSession(true)
    keyboard.asynchronousInputEnabled = true
    keyboard.candidateTransitionStyle = .none

    for digit in "6442" { keyboard.handleCharacter(String(digit)) }
    try await waitForNineKeyRefresh(keyboard)
    let original = Array(keyboard.visibleCandidates.prefix(3))
    XCTAssertEqual(original.count, 3)
    keyboard.expandCandidatesButton.sendActions(for: .primaryActionTriggered)
    let oldPage = try XCTUnwrap(keyboard.candidatePanelSnapshot)
    let oldEntry = try XCTUnwrap(oldPage.entries.first)
    keyboard.expandCandidatesButton.sendActions(for: .primaryActionTriggered)
    XCTAssertNil(keyboard.candidatePanel)
    XCTAssertEqual(Array(keyboard.visibleCandidates.prefix(3)), original)
    XCTAssertEqual(keyboard.currentNineKeyPreedit, "6442")
    XCTAssertEqual(doc.text, "甲")

    keyboard.handleCharacter("6")
    try await waitForNineKeyRefresh(keyboard)
    keyboard.selectPanelCandidate(generation: oldPage.generation, globalIndex: oldEntry.index)
    XCTAssertEqual(doc.text, "甲")
    XCTAssertEqual(keyboard.currentNineKeyPreedit, "64426")

    let first = try XCTUnwrap(keyboard.visibleCandidates.first)
    keyboard.handleSpace()
    XCTAssertEqual(doc.text, "甲" + first, "展开再返回不影响正常的空格首选")
  }

  /// 真正触发展开网格的按钮，而不是仅在调用处手动传一个旧候选代次。
  func testExpandedNineKeyOldTouchCannotCommitAfterFieldChangeOrFilter() async throws {
    let previous = InputSchemePreference.scheme
    let layoutKey = TouchKeyLayoutStyle.nineKeyDocumentKey
    let previousLayout = MetasequoiaInputSessionBridge.loadSharedPreferences()?[layoutKey]
    let previousMirrored = TouchKeyLayoutStyle.mirrored
    defer {
      InputSchemePreference.scheme = previous
      _ = MetasequoiaInputSessionBridge.updateSharedPreferences { $0[layoutKey] = previousLayout }
      TouchKeyLayoutStyle.mirrored = previousMirrored
    }
    let document = BoundaryDocument()
    try attachBoundaryDocument(document)
    for style: TouchNineKeyStyle in [.iosNative, .standard] {
      XCTAssertTrue(MetasequoiaInputSessionBridge.updateSharedPreferences { $0[layoutKey] = style.rawValue })
      TouchKeyLayoutStyle.mirrored = TouchKeyLayoutStyle(nineKey: style)
      for switchesField in [true, false] {
        document.text = "甲"
        document.documentIdentifier = UUID()
        let keyboard = controller(.nineKey)
        defer { keyboard.viewWillDisappear(false); keyboard.viewDidDisappear(false) }
        if !keyboard.isChineseMode { keyboard.toggleInputMode(rememberChoice: false) }
        _ = keyboard.session.setLearningEnabled(false)
        _ = keyboard.session.setPrivateSession(true)
        keyboard.asynchronousInputEnabled = true
        keyboard.candidateTransitionStyle = .none
        XCTAssertEqual(keyboard.activeKeyLayoutStyle.nineKey, style)

        func typeAndOpen() async throws {
          for digit in "64" { keyboard.handleCharacter(String(digit)) }
          try await waitForNineKeyRefresh(keyboard)
          if keyboard.candidatePanel == nil { keyboard.expandCandidatesButton.sendActions(for: .primaryActionTriggered) }
          keyboard.view.layoutIfNeeded()
          keyboard.candidatePanel?.layoutIfNeeded()
        }
        func actualButton(_ identifier: String, in panel: UIView) throws -> UIButton {
          try XCTUnwrap(descendants(panel).first {
            $0.accessibilityIdentifier == identifier && !$0.isHidden
          } as? UIButton, "没有实际可见的 \(identifier)")
        }
        try await typeAndOpen()
        let oldPanel = try XCTUnwrap(keyboard.candidatePanel)
        let oldPage = try XCTUnwrap(keyboard.candidatePanelSnapshot)
        let oldButton = try actualButton("panelCandidate-1", in: oldPanel)
        oldButton.sendActions(for: .touchDown)

        let before = document.insertionTimes.count
        let expectedText = switchesField ? "乙" : "甲"
        if switchesField {
          document.documentIdentifier = UUID()
          document.text = expectedText
          keyboard.textDidChange(nil)
          XCTAssertTrue(keyboard.currentNineKeyPreedit.isEmpty)
          try await typeAndOpen()
        } else {
          try actualButton("candidatePanelSingleToggle", in: oldPanel).sendActions(for: .primaryActionTriggered)
          keyboard.view.layoutIfNeeded()
        }
        let newPanel = try XCTUnwrap(keyboard.candidatePanel)
        let newPage = try XCTUnwrap(keyboard.candidatePanelSnapshot)
        let expected = try XCTUnwrap(newPage.entries.first).text
        if !switchesField { XCTAssertNotEqual(oldPage.generation, newPage.generation) }
        XCTAssertEqual(keyboard.currentNineKeyPreedit, "64")
        oldButton.sendActions(for: .primaryActionTriggered)
        XCTAssertEqual(document.insertionTimes.count, before)
        XCTAssertEqual(document.text, expectedText, "旧手势不能写进当前输入框")
        XCTAssertEqual(keyboard.currentNineKeyPreedit, "64")

        let freshButton = try actualButton("panelCandidate-1", in: newPanel)
        freshButton.sendActions(for: .primaryActionTriggered)
        XCTAssertEqual(document.text, expectedText + expected, "新格无需旧 touchDown，读屏也能激活当前候选")
        XCTAssertEqual(document.insertionTimes.count, before + 1)
      }
    }
  }

  func testWarningBetweenLastNineKeyTouchAndCandidateDeliveryDoesNotLoseKeys() async throws {
    let scheme = InputSchemePreference.scheme
    let gloss = CandidateGlossPreference.enabled
    defer {
      InputSchemePreference.scheme = scheme
      setCandidateGloss(gloss)
    }
    setCandidateGloss(false)
    let document = BoundaryDocument()
    try attachBoundaryDocument(document)
    let keyboard = controller(.nineKey)
    defer { keyboard.viewWillDisappear(false); keyboard.viewDidDisappear(false) }
    if !keyboard.isChineseMode { keyboard.toggleInputMode(rememberChoice: false) }
    _ = keyboard.session.setLearningEnabled(false)
    _ = keyboard.session.setPrivateSession(true)
    keyboard.asynchronousInputEnabled = true
    keyboard.candidateTransitionStyle = .none

    func startDocument() {
      keyboard.render(keyboard.discardComposition())
      document.text = "甲"
      document.documentIdentifier = UUID()
      keyboard.textDidChange(nil)
    }
    startDocument()
    for digit in "64426" { keyboard.handleCharacter(String(digit)) }
    try await waitForNineKeyRefresh(keyboard)
    let expected = try XCTUnwrap(keyboard.visibleCandidates.first)
    let expectedRows = keyboard.visibleCandidates

    for initiallyActive in [false, true] {
      startDocument()
      if initiallyActive {
        keyboard.handleCharacter("6")
        try await waitForNineKeyRefresh(keyboard)
        XCTAssertTrue(keyboard.hasComposition)
      }
      for digit in initiallyActive ? "4426" : "64426" {
        keyboard.handleCharacter(String(digit))
      }
      XCTAssertTrue(keyboard.hasPendingAsynchronousInput, "must warn before candidate delivery")
      keyboard.didReceiveMemoryWarning()
      try await waitForNineKeyRefresh(keyboard)
      XCTAssertEqual(keyboard.currentNineKeyPreedit, "64426")
      XCTAssertEqual(keyboard.visibleCandidates, expectedRows)
      XCTAssertEqual(document.text, "甲")
      keyboard.handleSpace()
      try await waitForNineKeyRefresh(keyboard)
      try await Task.sleep(nanoseconds: 30_000_000)
      XCTAssertEqual(document.text, "甲" + expected)
      XCTAssertFalse(keyboard.engineCacheResetPending)
    }
  }

  func testOfflineGlossMetadataRenderKeepsTheRequestUntilInputChanges() throws {
    let previous = InputSchemePreference.scheme
    defer { InputSchemePreference.scheme = previous }
    setCandidateGloss(true)
    let document = BoundaryDocument()
    try attachBoundaryDocument(document)
    let keyboard = controller(.nineKey)
    defer { keyboard.viewWillDisappear(false); keyboard.viewDidDisappear(false) }
    if !keyboard.isChineseMode { keyboard.toggleInputMode(rememberChoice: false) }
    keyboard.asynchronousInputEnabled = false
    for digit in "64426" { keyboard.handleCharacter(String(digit)) }
    let generation = try XCTUnwrap(keyboard.visibleInputGeneration)
    let word = try XCTUnwrap(keyboard.visibleCandidates.first)
    keyboard.candidateGlossRequestedGeneration = generation
    keyboard.candidateGlossRequestedFullList = true
    keyboard.candidateTargetGlosses["FR"] = [word: "essai"]
    let epoch = keyboard.candidateGlossEpoch
    let translations = try CandidateGlossModel.decode([
      "generation": generation,
      "translations": [["text": word, "translation": "sample"]],
    ]).translations
    let applied = try keyboard.session.applyTranslations(generation: generation, translations: translations)
    XCTAssertEqual(applied["applied"] as? Bool, true)
    keyboard.render(try keyboard.session.snapshot(from: applied), glossResponseEpoch: epoch)
    XCTAssertEqual(keyboard.candidateGlossEpoch, epoch)
    XCTAssertEqual(keyboard.candidateGlossRequestedGeneration, generation)
    XCTAssertEqual(keyboard.candidateTargetGlosses["FR"]?[word], "essai")
    XCTAssertTrue(keyboard.visibleCandidateGlosses.contains("sample"))
    XCTAssertEqual(document.text, "甲")

    keyboard.handleCharacter("2")
    XCTAssertNotEqual(keyboard.candidateGlossEpoch, epoch)
    XCTAssertNil(keyboard.candidateGlossRequestedGeneration)
    XCTAssertTrue(keyboard.candidateTargetGlosses.isEmpty)
    XCTAssertEqual(document.text, "甲")
  }

  func testShortPendingNineKeyCommaAndPeriodPreserveTheHostAndFallbacks() async throws {
    let previous = InputSchemePreference.scheme
    defer { InputSchemePreference.scheme = previous }
    setCandidateGloss(false)
    let document = BoundaryDocument()
    try attachBoundaryDocument(document)
    let keyboard = controller(.nineKey)
    defer { keyboard.viewWillDisappear(false); keyboard.viewDidDisappear(false) }
    if !keyboard.isChineseMode { keyboard.toggleInputMode(rememberChoice: false) }
    keyboard.asynchronousInputEnabled = true
    keyboard.candidateTransitionStyle = .none
    func reset() {
      keyboard.render(keyboard.discardComposition())
      document.text = "甲"
      document.documentIdentifier = UUID()
      document.insertionTimes.removeAll(keepingCapacity: true)
      keyboard.textDidChange(nil)
      keyboard.selectionDidChange(nil)
      keyboard.session.invalidateSurroundingContextCache()
      keyboard.syncSurroundingContext(explicitBeforeCursor: "甲")
      keyboard.clearSmartPunctuationArming()
      _ = keyboard.session.setLearningEnabled(false)
      _ = keyboard.session.setPrivateSession(true)
    }
    func settlePrefix(_ prefix: String) async throws {
      for digit in prefix {
        if digit == "'" {
          try await waitForNineKeyRefresh(keyboard)
          keyboard.flushDeferredInputSnapshot()
          let identifier = keyboard.activeKeyLayoutStyle.nineKey == .iosNative ? "iosNativeNineKey1" : "nineKeyMiddleKey"
          let separator = try XCTUnwrap(descendants(keyboard.view).first {
            $0.accessibilityIdentifier == identifier && !$0.isHidden
          } as? UIButton)
          XCTAssertEqual(separator.accessibilityLabel, "拼音分词")
          separator.sendActions(for: .primaryActionTriggered)
        } else {
          keyboard.handleCharacter(String(digit))
        }
      }
      try await waitForNineKeyRefresh(keyboard)
      keyboard.flushDeferredInputSnapshot()
    }
    func state() -> [String] {
      [document.text, keyboard.currentNineKeyPreedit, String(keyboard.hasComposition),
       keyboard.visibleCandidates.debugDescription, keyboard.visibleCandidateEngineIndices.debugDescription]
    }
    for (prefix, last, mark, redundantFrames) in [
      ("6442","6",",",1), ("6442","6",".",1), ("","6",",",0),
      ("94'2","6",".",0), ("548744983944968342","6",",",0),
    ] {
      reset()
      try await settlePrefix(prefix)
      if prefix.contains("'") { XCTAssertTrue(keyboard.currentNineKeyPreedit.contains("'"), prefix) }
      keyboard.handleCharacter(last)
      let referenceRevision = keyboard.candidateRevision
      keyboard.session.flushPendingCharacters()
      keyboard.flushDeferredInputSnapshot()
      XCTAssertTrue(keyboard.hasComposition, "\(prefix)/\(last)")
      XCTAssertFalse(keyboard.visibleCandidates.isEmpty, "\(prefix)/\(last)")
      keyboard.handleSymbol(mark)
      let expected = state()
      let referenceFrames = keyboard.candidateRevision &- referenceRevision
      XCTAssertGreaterThan(document.text.count, 2, "the first digit must not be swallowed")
      XCTAssertEqual(document.insertionTimes.count, 1)

      reset()
      try await settlePrefix(prefix)
      if prefix.contains("'") { XCTAssertTrue(keyboard.currentNineKeyPreedit.contains("'"), prefix) }
      keyboard.handleCharacter(last)
      XCTAssertTrue(keyboard.hasPendingAsynchronousInput)
      let revision = keyboard.candidateRevision
      keyboard.handleSymbol(mark)
      XCTAssertGreaterThanOrEqual(referenceFrames, UInt64(redundantFrames))
      let actualFrames = keyboard.candidateRevision &- revision
      print("SHORT_PUNCT_FRAME_CONTROL \(prefix)/\(last)/\(mark) reference=\(referenceFrames) actual=\(actualFrames)")
      XCTAssertEqual(actualFrames, referenceFrames &- UInt64(redundantFrames), "\(prefix)/\(last)/\(mark)")
      XCTAssertEqual(document.insertionTimes.count, 1)
      XCTAssertEqual(state(), expected)
      XCTAssertFalse(keyboard.hasPendingAsynchronousInput)
      try await Task.sleep(nanoseconds: 2_000_000)
      XCTAssertEqual(state(), expected)
    }
  }

  func testPanguSpacingReadsOnlyWhenAnEligibleEditorNeedsContext() throws {
    let previousScheme = InputSchemePreference.scheme
    let previousSpacing = KeyboardLayoutPreference.autoSpaceCjkLatin
    defer {
      InputSchemePreference.scheme = previousScheme
      KeyboardLayoutPreference.autoSpaceCjkLatin = previousSpacing
    }
    setCandidateGloss(false)
    let doc = BoundaryDocument()
    try attachBoundaryDocument(doc)
    let keyboard = controller(.nineKey)
    defer { keyboard.viewWillDisappear(false); keyboard.viewDidDisappear(false) }
    if !keyboard.isChineseMode { keyboard.toggleInputMode(rememberChoice: false) }

    func check(_ name: String, enabled: Bool, before: String, inserted: String,
               secure: Bool = false, content: UITextContentType? = nil, suffix: String? = nil,
               expected: String, reads: Int) {
      KeyboardLayoutPreference.autoSpaceCjkLatin = enabled
      doc.isSecureTextEntry = secure
      doc.textContentType = content
      doc.text = before
      doc.documentIdentifier = UUID()
      keyboard.textDidChange(nil)
      keyboard.selectionDidChange(nil)
      let first = doc.readsBeforeCursor
      doc.insertionTimes.removeAll(keepingCapacity: true)
      keyboard.insertOwnText(inserted, cursorSuffix: suffix)
      let actual = doc.readsBeforeCursor - first
      XCTAssertEqual(doc.insertionTimes.count, 1, name)
      XCTAssertEqual(doc.text, expected, name)
      XCTAssertEqual(actual, reads, name)
    }
    check("off", enabled: false, before: "甲", inserted: "App", expected: "甲App", reads: 0)
    check("mark", enabled: true, before: "甲", inserted: "。", expected: "甲。", reads: 0)
    check("digit", enabled: true, before: "甲", inserted: "6", expected: "甲6", reads: 0)
    check("secure", enabled: true, before: "甲", inserted: "App", secure: true,
          expected: "甲App", reads: 0)
    check("one-time-code", enabled: true, before: "甲", inserted: "App", content: .oneTimeCode,
          expected: "甲App", reads: 0)
    check("CJK-to-Latin", enabled: true, before: "甲", inserted: "App",
          expected: "甲 App", reads: 1)
    check("Latin-to-CJK", enabled: true, before: "App", inserted: "甲",
          expected: "App 甲", reads: 1)
    check("explicit-cursor", enabled: true, before: "甲", inserted: "App", suffix: "pp",
          expected: "甲App", reads: 0)
  }

  func testStandardEnglishGlossLayoutDoesNotProbeOtherDictionaries() throws {
    let oldScheme = InputSchemePreference.scheme
    let oldLanguage = CandidateTranslationPreference.primaryIndex
    let oldPronunciation = CandidatePronunciationPreference.enabled
    let key = InputHabitPreference.primaryLanguageKey
    let pronunciationKey = CandidatePronunciationPreference.sharedKey
    let saved = MetasequoiaInputSessionBridge.loadSharedPreferences()
    defer {
      _ = MetasequoiaInputSessionBridge.updateSharedPreferences {
        $0[key] = saved?[key]
        $0[pronunciationKey] = saved?[pronunciationKey]
      }
      InputSchemePreference.scheme = oldScheme
      CandidateTranslationPreference.primaryIndex = oldLanguage
      CandidatePronunciationPreference.enabled = oldPronunciation
    }
    XCTAssertTrue(MetasequoiaInputSessionBridge.updateSharedPreferences {
      $0[key] = "en"
      $0[pronunciationKey] = false
    })
    setCandidateGloss(true)
    let keyboard = controller(.nineKey)
    defer { keyboard.viewWillDisappear(false); keyboard.viewDidDisappear(false) }
    XCTAssertEqual(CandidateTranslationPreference.primary.code, "EN")
    XCTAssertNotNil(keyboard.session.candidateGlossResources())
    keyboard.offlineGlossInstalled = nil
    let before = keyboard.view.bounds.height
    XCTAssertEqual(keyboard.currentGlossLines(), 1)
    XCTAssertNil(keyboard.offlineGlossInstalled, "bundled English never needs to search non-English packs")
    keyboard.view.layoutIfNeeded()
    XCTAssertEqual(keyboard.view.bounds.height, before)
  }

  func testNineKeyReusedKeyboardConfirmsEarlyDigitsOnlyInTheNewEditor() async throws {
    let previousScheme = InputSchemePreference.scheme
    let previousMirror = TouchKeyLayoutStyle.mirrored
    let layoutKey = TouchKeyLayoutStyle.nineKeyDocumentKey
    let previousLayout = MetasequoiaInputSessionBridge.loadSharedPreferences()?[layoutKey]
    defer {
      _ = MetasequoiaInputSessionBridge.updateSharedPreferences { $0[layoutKey] = previousLayout }
      TouchKeyLayoutStyle.mirrored = previousMirror
      InputSchemePreference.scheme = previousScheme
    }
    setCandidateGloss(false)
    let doc = BoundaryDocument()
    try attachBoundaryDocument(doc)
    func onScreen(_ v: UIView, under root: UIView) -> Bool {
      guard !v.isHidden else { return false }
      if v === root { return true }
      return v.superview.map { onScreen($0, under: root) } ?? false
    }
    var data = [[String: Any]]()
    for style in [TouchNineKeyStyle.iosNative, .standard] {
      XCTAssertTrue(MetasequoiaInputSessionBridge.updateSharedPreferences { $0[layoutKey] = style.rawValue })
      TouchKeyLayoutStyle.mirrored = TouchKeyLayoutStyle(in: MetasequoiaInputSessionBridge.loadSharedPreferences())
      let keyboard = KeyboardViewController()
      keyboard.resumesSessionAsynchronously = true
      keyboard.asynchronousInputEnabled = true
      keyboard.adaptiveTouchOffsetEnabled = false
      InputSchemePreference.scheme = .nineKey
      keyboard.loadViewIfNeeded()
      keyboard.view.frame = CGRect(x: 0, y: 0, width: 390, height: KeyboardViewController.defaultKeyboardHeight)
      if !keyboard.isChineseMode { keyboard.toggleInputMode(rememberChoice: false) }
      keyboard.view.layoutIfNeeded()
      defer { if keyboard.isPresented { keyboard.viewWillDisappear(false); keyboard.viewDidDisappear(false) } }
      func tap(_ digits: String) throws {
        for digit in digits {
          let key = try XCTUnwrap(keyboard.nineKeyTapDigitButton(for: String(digit)))
          XCTAssertTrue(onScreen(key, under: keyboard.view))
          key.sendActions(for: .primaryActionTriggered)
        }
      }
      for delayedDisappear in [false, true] {
        for iteration in 0..<3 {
          doc.documentIdentifier = UUID()
          doc.text = "甲"
          doc.insertionTimes.removeAll(keepingCapacity: true)
          keyboard.textDidChange(nil)
          keyboard.viewWillAppear(false)
          keyboard.view.layoutIfNeeded()
          XCTAssertEqual(keyboard.activeKeyLayoutStyle.nineKey, style)
          try tap("744543")
          XCTAssertTrue(keyboard.hasPendingAsynchronousInput)
          keyboard.viewWillDisappear(false)
          if !delayedDisappear { keyboard.viewDidDisappear(false) }
          XCTAssertTrue(keyboard.session.dictionarySessionSuspended)
          XCTAssertEqual(doc.insertionTimes.count, 1, "the old composition follows the existing dismissal policy in the old field")
          XCTAssertTrue(doc.text.hasPrefix("甲") && doc.text.count > 1)
          let oldDocument = doc.documentIdentifier

          doc.documentIdentifier = UUID()
          doc.text = "乙"
          doc.insertionTimes.removeAll(keepingCapacity: true)
          keyboard.textDidChange(nil)
          let began = CACurrentMediaTime()
          keyboard.viewWillAppear(false)
          if delayedDisappear { keyboard.viewDidDisappear(false) }
          keyboard.view.layoutIfNeeded()
          let duringResume = keyboard.session.isResumingSession
          XCTAssertTrue(duringResume, "cover queued typing during reappearance")
          try tap("64426")
          XCTAssertTrue(keyboard.hasPendingAsynchronousInput)
          let spaces = [keyboard.iosNativeNineKeyView?.spaceButton].compactMap { $0 } + keyboard.spaceKeys
          let button = try XCTUnwrap(spaces.first { onScreen($0, under: keyboard.view) }, style.rawValue + " visible space")
          let pressed = CACurrentMediaTime()
          button.sendActions(for: .primaryActionTriggered)
          keyboard.view.layoutIfNeeded()
          let write = try XCTUnwrap(doc.insertionTimes.first)
          XCTAssertNotEqual(doc.documentIdentifier, oldDocument)
          XCTAssertEqual(doc.insertionTimes.count, 1)
          XCTAssertEqual(doc.text, "乙你好")
          XCTAssertFalse(keyboard.hasPendingAsynchronousInput)
          XCTAssertFalse(keyboard.hasComposition)
          XCTAssertTrue(keyboard.currentNineKeyPreedit.isEmpty)
          keyboard.viewDidAppear(false)
          try await Task.sleep(nanoseconds: 20_000_000)
          XCTAssertEqual(doc.text, "乙你好", "late callbacks must not overwrite the new editor")
          XCTAssertEqual(doc.insertionTimes.count, 1)
          data.append(["style": style.rawValue, "late_did_disappear": delayedDisappear, "iteration": iteration,
            "during_resume": duringResume, "appear_to_write_ms": (write-began)*1000,
            "space_to_write_ms": (write-pressed)*1000])
          keyboard.viewWillDisappear(false)
          keyboard.viewDidDisappear(false)
          XCTAssertEqual(doc.text, "乙你好")
          XCTAssertTrue(keyboard.session.dictionarySessionSuspended)
        }
      }
    }
    let attachment = XCTAttachment(data: try JSONSerialization.data(withJSONObject: data), uniformTypeIdentifier: "public.json")
    attachment.name = "nine-key-early-commit-reused-host.json"
    attachment.lifetime = .keepAlways
    add(attachment)
  }


  func testNineKeyHostTextCallbackReadsOneContextSnapshotWithoutCrossingFields() throws {
    let previous = InputSchemePreference.scheme
    defer { InputSchemePreference.scheme = previous }
    let doc = BoundaryDocument()
    try attachBoundaryDocument(doc)
    let keyboard = controller(.nineKey)
    keyboard.asynchronousInputEnabled = false
    defer { keyboard.viewWillDisappear(false); keyboard.viewDidDisappear(false) }
    try keyboard.session.resumeDictionarySession()
    if !keyboard.isChineseMode { keyboard.toggleInputMode(rememberChoice: false) }
    let cases = ["甲乙","示例文本 ","alpha context ","新例子 ","不发邮箱 ","abc xyz"]
    var exactCandidates = [[String]]()
    for window in 0..<2 {
      for (index, text) in cases.enumerated() {
        doc.documentIdentifier = UUID()
        doc.text = text
        doc.isSecureTextEntry = false
        doc.beforeCursorUnavailable = false
        keyboard.textDidChange(nil)
        doc.readsBeforeCursor = 0
        keyboard.textDidChange(nil)
        XCTAssertEqual(doc.readsBeforeCursor,1)
        for digit in "64426" {
          try XCTUnwrap(keyboard.nineKeyTapDigitButton(for:String(digit))).sendActions(for:.primaryActionTriggered)
        }
        XCTAssertEqual(keyboard.visibleCandidates.first,"你好")
        if window==0 { exactCandidates.append(keyboard.visibleCandidates) }
        else { XCTAssertEqual(keyboard.visibleCandidates,exactCandidates[index]) }
        doc.readsBeforeCursor = 0
        keyboard.textDidChange(nil)
        XCTAssertEqual(doc.readsBeforeCursor,0, "active composition needs neither context refresh nor email completion")
        XCTAssertEqual(keyboard.visibleCandidates,exactCandidates[index])
        keyboard.render(keyboard.session.cancel())
      }
      doc.text = "synthetic@gm"
      keyboard.textDidChange(nil)
      let suffixes = keyboard.visibleEmailSuffixes
      XCTAssertTrue(suffixes.contains("@gmail.com"))
      doc.documentIdentifier = UUID()
      doc.text = "乙"
      doc.beforeCursorUnavailable = true
      keyboard.textDidChange(nil)
      XCTAssertTrue(keyboard.visibleEmailSuffixes.isEmpty)
      doc.readsBeforeCursor = 0
      keyboard.textDidChange(nil)
      XCTAssertEqual(doc.readsBeforeCursor,1,"nil is a valid snapshot; never read it twice")
      doc.beforeCursorUnavailable = false
      doc.isSecureTextEntry = true
      keyboard.textDidChange(nil)
      doc.readsBeforeCursor = 0
      keyboard.textDidChange(nil)
      XCTAssertEqual(doc.readsBeforeCursor,0,"password fields collect no text")
      XCTAssertEqual(doc.text,"乙")
    }
  }


  func testDirectEmailSuffixActivationRejectsOldOrUnverifiableFieldsAndCredentials() throws {
    let previous = InputSchemePreference.scheme
    defer { InputSchemePreference.scheme = previous }
    let doc = BoundaryDocument()
    try attachBoundaryDocument(doc)
    let keyboard = controller(.nineKey)
    defer { keyboard.viewWillDisappear(false); keyboard.viewDidDisappear(false) }
    try keyboard.session.resumeDictionarySession()
    func prepare(_ text: String = "example@gm") throws -> UIButton {
      doc.documentIdentifier = UUID()
      doc.text = text
      doc.hidesDocumentIdentifier = false
      doc.isSecureTextEntry = false
      doc.textContentType = nil
      doc.insertionTimes.removeAll(keepingCapacity:true)
      keyboard.textDidChange(nil)
      keyboard.view.layoutIfNeeded()
      XCTAssertEqual(keyboard.visibleEmailSuffixes.first,"@gmail.com")
      return try XCTUnwrap(keyboard.candidateStrip.buttons.first)
    }
    let current = try prepare()
    current.sendActions(for:.primaryActionTriggered)
    XCTAssertEqual(doc.text,"example@gmail.com")
    XCTAssertEqual(doc.insertionTimes.count,1)

    let switched = try prepare()
    doc.documentIdentifier = UUID()
    doc.text = "other@gm" // The host has not yet sent its field-change callback.
    switched.sendActions(for:.primaryActionTriggered)
    XCTAssertEqual(doc.text,"other@gm")
    XCTAssertTrue(doc.insertionTimes.isEmpty)
    keyboard.textDidChange(nil)
    try XCTUnwrap(keyboard.candidateStrip.buttons.first).sendActions(for:.primaryActionTriggered)
    XCTAssertEqual(doc.text,"other@gmail.com","a real callback may publish the same suffix for the new field")
    XCTAssertEqual(doc.insertionTimes.count,1)

    let missing = try prepare()
    doc.hidesDocumentIdentifier = true
    missing.sendActions(for:.primaryActionTriggered)
    XCTAssertEqual(doc.text,"example@gm")
    XCTAssertTrue(doc.insertionTimes.isEmpty)
    XCTAssertTrue(keyboard.visibleEmailSuffixes.isEmpty)

    let stalePassword = try prepare()
    doc.isSecureTextEntry = true
    doc.readsBeforeCursor = 0
    stalePassword.sendActions(for:.primaryActionTriggered)
    XCTAssertEqual(doc.text,"example@gm")
    XCTAssertTrue(doc.insertionTimes.isEmpty)
    XCTAssertEqual(doc.readsBeforeCursor,0)

    let staleCode = try prepare()
    doc.textContentType = .oneTimeCode
    doc.readsBeforeCursor = 0
    staleCode.sendActions(for:.primaryActionTriggered)
    XCTAssertEqual(doc.text,"example@gm")
    XCTAssertTrue(doc.insertionTimes.isEmpty)
    XCTAssertEqual(doc.readsBeforeCursor,0)

    let changed = try prepare()
    doc.text = "not an address"
    changed.sendActions(for:.primaryActionTriggered)
    XCTAssertEqual(doc.text,"not an address","activation must recheck the current prefix")
    XCTAssertTrue(doc.insertionTimes.isEmpty)
  }


  func testEnglishSuggestionsRecheckEditorIdentitySelectionAndCredentials() throws {
    let previous = InputSchemePreference.scheme
    let previousSuggestions = EnglishSuggestionsPreference.isEnabled
    defer {
      InputSchemePreference.scheme = previous
      EnglishSuggestionsPreference.isEnabled = previousSuggestions
    }
    EnglishSuggestionsPreference.isEnabled = true
    let doc = BoundaryDocument()
    try attachBoundaryDocument(doc)
    let keyboard = controller(.nineKey)
    defer { keyboard.viewWillDisappear(false); keyboard.viewDidDisappear(false) }
    try keyboard.session.resumeDictionarySession()
    if keyboard.isChineseMode { keyboard.toggleInputMode(rememberChoice:false) }
    func prepare(_ text:String, term:String, next:Bool) throws -> UIButton {
      doc.documentIdentifier = UUID()
      doc.text = text
      doc.keyboardType = .default
      doc.autocorrectionType = .yes
      doc.isSecureTextEntry = false
      doc.textContentType = nil
      doc.selectedText = nil
      doc.hidesDocumentIdentifier = false
      doc.insertionTimes.removeAll(keepingCapacity:true)
      keyboard.updateCandidateStrip(preedit:"",candidates:[term],prediction:next)
      keyboard.englishSuggestionPrefix = next ? "" : text
      keyboard.englishSuggestionDocument = doc.documentIdentifier
      keyboard.englishSuggestionIsNextWord = next
      return try XCTUnwrap(keyboard.candidateStrip.buttons.first)
    }

    let valid = try prepare("hello ",term:"world",next:true)
    valid.sendActions(for:.primaryActionTriggered)
    XCTAssertEqual(doc.text,"hello world ")
    XCTAssertEqual(doc.insertionTimes.count,1)

    for state in ["password","verification code","new editor","URL","unknown identity","selected text"] {
      let stale = try prepare("hello ",term:"world",next:true)
      switch state {
      case "password": doc.isSecureTextEntry = true
      case "verification code": doc.textContentType = .oneTimeCode
      case "new editor": doc.documentIdentifier = UUID()
      case "URL": doc.keyboardType = .URL
      case "unknown identity": doc.hidesDocumentIdentifier = true
      default: doc.selectedText = "hello"
      }
      doc.readsBeforeCursor = 0
      stale.sendActions(for:.primaryActionTriggered)
      XCTAssertTrue(doc.insertionTimes.isEmpty,state)
      XCTAssertEqual(doc.text,"hello ",state)
      if state == "password" || state == "verification code" { XCTAssertEqual(doc.readsBeforeCursor,0,state) }
    }

    let completion = try prepare("he",term:"hello",next:false)
    completion.sendActions(for:.primaryActionTriggered)
    XCTAssertEqual(doc.text,"hello")
    XCTAssertEqual(doc.insertionTimes.count,1)

    _ = try prepare("hello",term:"hello",next:false)
    doc.readsBeforeCursor = 0
    keyboard.refreshEnglishSuggestions()
    XCTAssertEqual(doc.readsBeforeCursor,1, "ordinary lookup derives prefix and context from one snapshot")

    doc.isSecureTextEntry = true
    doc.readsBeforeCursor = 0
    keyboard.refreshEnglishSuggestions()
    XCTAssertEqual(doc.readsBeforeCursor,0)
    XCTAssertTrue(keyboard.visibleCandidates.isEmpty)
  }

  func testEnglishBackspaceInCredentialFieldsStaysSingleCharacterWithoutReadingText() throws {
    let previous = InputSchemePreference.scheme
    defer { InputSchemePreference.scheme = previous }
    let doc = BoundaryDocument()
    try attachBoundaryDocument(doc)
    let keyboard = controller(.nineKey)
    defer { keyboard.viewWillDisappear(false); keyboard.viewDidDisappear(false) }
    try keyboard.session.resumeDictionarySession()
    if keyboard.isChineseMode { keyboard.toggleInputMode(rememberChoice: false) }
    let cases = ["glide", "autocorrect", "period", "ordinary"]
    let legacy = ["", "thre", "word ", "abc"]
    let single = ["wor", "there", "word.", "abc"]
    for _ in 0..<2 {
      for (index, name) in cases.enumerated() {
        for field in [nil, UITextContentType.password, UITextContentType.oneTimeCode] {
          doc.documentIdentifier = UUID()
          doc.isSecureTextEntry = false
          doc.textContentType = nil
          doc.selectedText = nil
          doc.hidesDocumentIdentifier = false
          keyboard.glideUndoTracker.clearAll()
          keyboard.englishTypingAssist.clearAll()
          switch name {
          case "glide":
            doc.text = "word"
            keyboard.glideUndoTracker.markGlideDecoded()
            keyboard.glideUndoTracker.recordCommittedIfFromGlide(
              text: "word", stillComposing: false, document: doc.documentIdentifier
            )
          case "autocorrect":
            doc.text = "there "
            keyboard.englishTypingAssist.recordAutocorrectApplied(
              typedRaw: "thre", committedWord: "there", suffix: " ", document: doc.documentIdentifier
            )
          case "period":
            doc.text = "word. "
            keyboard.englishTypingAssist.recordDoubleSpacePeriodApplied(document: doc.documentIdentifier)
          default:
            doc.text = "abcd"
          }
          doc.isSecureTextEntry = field == .password
          doc.textContentType = field
          doc.readsBeforeCursor = 0
          keyboard.handleBackspace()
          XCTAssertEqual(doc.text, field == nil ? legacy[index] : single[index], name)
          if field != nil {
            XCTAssertEqual(doc.readsBeforeCursor, 0, name)
            // Even if the same host changes its traits back, undo from before the credential field is gone.
            doc.isSecureTextEntry = false
            doc.textContentType = nil
            doc.text = ["word", "there ", "word. ", "abcd"][index]
            keyboard.handleBackspace()
            XCTAssertEqual(doc.text, single[index], name)
          }
        }
      }
    }
  }

  func testNineKeyCandidateTapCannotWriteAfterEditorChangesDuringHostReads() async throws {
    let previous = InputSchemePreference.scheme
    let key = TouchKeyLayoutStyle.nineKeyDocumentKey
    let stored = MetasequoiaInputSessionBridge.loadSharedPreferences()?[key]
    let mirror = TouchKeyLayoutStyle.mirrored
    let autoSpacing = KeyboardLayoutPreference.autoSpaceCjkLatin
    let online = CandidateTranslationPreference.onlineEnabled
    defer {
      InputSchemePreference.scheme = previous
      _ = MetasequoiaInputSessionBridge.updateSharedPreferences { $0[key] = stored }
      TouchKeyLayoutStyle.mirrored = mirror
      KeyboardLayoutPreference.autoSpaceCjkLatin = autoSpacing
      CandidateTranslationPreference.onlineEnabled = online
    }
    KeyboardLayoutPreference.autoSpaceCjkLatin = true
    CandidateTranslationPreference.onlineEnabled = false
    setCandidateGloss(false)
    let doc = BoundaryDocument()
    try attachBoundaryDocument(doc)
    var records = [[String: Any]]()
    for style: TouchNineKeyStyle in [.standard, .iosNative] {
      XCTAssertTrue(MetasequoiaInputSessionBridge.updateSharedPreferences { $0[key] = style.rawValue })
      TouchKeyLayoutStyle.mirrored = TouchKeyLayoutStyle(nineKey: style)
      let board = controller(.nineKey)
      defer { board.viewWillDisappear(false); board.viewDidDisappear(false) }
      if !board.isChineseMode { board.toggleInputMode(rememberChoice: false) }
      try board.session.resumeDictionarySession()
      _ = board.session.setLearningEnabled(false)
      _ = board.session.setPrivateSession(true)
      board.asynchronousInputEnabled = true
      board.candidateTransitionStyle = .none
      KeyboardLayoutPreference.autoSpaceCjkLatin = true
      CandidateTranslationPreference.onlineEnabled = false
      XCTAssertEqual(board.activeKeyLayoutStyle.nineKey, style)
      for surface in ["strip", "expanded"] {
        for scenario in ["same", "focusAfterBeforeRead", "credentialAfterBeforeRead",
                         "unknownAfterBeforeRead", "focusAfterMark", "focusAfterUnmark"] {
          board.closeKeyboardPicker(animateCandidatePanel: false)
          board.render(board.discardComposition())
          doc.documentIdentifier = UUID()
          doc.text = "A"
          doc.textContentType = nil
          doc.hidesDocumentIdentifier = false
          doc.afterNextBeforeRead = nil
          doc.afterNextUnmark = nil
          doc.afterNextMark = nil
          doc.tracksUnmarkedDocuments = scenario == "focusAfterMark"
          doc.unmarkedDocuments.removeAll(keepingCapacity: true)
          doc.insertionTimes.removeAll(keepingCapacity: true)
          board.ownEditEcho.reset()
          board.textDidChange(nil)
          for digit in "64426" { board.handleCharacter(String(digit)) }
          try await waitForNineKeyRefresh(board)
          board.flushDeferredInputSnapshot()
          let button: UIButton
          let expected: String
          if surface == "expanded" {
            board.showCandidatePanel()
            let panel = try XCTUnwrap(board.candidatePanel)
            board.view.layoutIfNeeded()
            panel.layoutIfNeeded()
            button = try XCTUnwrap(descendants(panel).first {
              $0.accessibilityIdentifier == "panelCandidate-1" && !$0.isHidden
            } as? UIButton)
            let entry = try XCTUnwrap(board.candidatePanelSnapshot?.entries.first)
            expected = board.chineseOutput(entry.text, source: entry.source)
          } else {
            button = try XCTUnwrap(board.candidateStrip.buttons.first)
            let first = try XCTUnwrap(board.visibleCandidates.first)
            expected = board.chineseOutput(first, source: board.visibleCandidateSources.first ?? -1)
          }
          XCTAssertFalse(expected.isEmpty)
          XCTAssertEqual(board.asynchronousInputDocument, doc.documentIdentifier)
          button.sendActions(for: .touchDown)
          var reached = false
          board.inlineMarkedText = ""
          switch scenario {
          case "focusAfterBeforeRead":
            doc.afterNextBeforeRead = {
              reached = true
              doc.documentIdentifier = UUID(); doc.text = "B"
            }
          case "credentialAfterBeforeRead":
            doc.afterNextBeforeRead = { reached = true; doc.textContentType = .oneTimeCode }
          case "unknownAfterBeforeRead":
            doc.afterNextBeforeRead = { reached = true; doc.hidesDocumentIdentifier = true }
          case "focusAfterMark":
            board.inlineMarkedText = "synthetic"
            doc.afterNextMark = {
              reached = true
              doc.documentIdentifier = UUID(); doc.text = "B"
            }
          case "focusAfterUnmark":
            board.inlineMarkedText = "synthetic"
            doc.afterNextUnmark = {
              reached = true
              doc.documentIdentifier = UUID(); doc.text = "B"
            }
          default: break
          }
          button.sendActions(for: .primaryActionTriggered)
          let control = scenario == "same"
          let detail = "\(style.rawValue)/\(surface)/\(scenario)"
          if !control { XCTAssertTrue(reached, detail) }
          XCTAssertEqual(doc.insertionTimes.count, control ? 1 : 0, detail)
          if control {
            XCTAssertEqual(doc.text.filter { !$0.isWhitespace }, "A" + expected, detail)
          } else {
            let unchanged = scenario == "focusAfterBeforeRead" || scenario == "focusAfterMark" || scenario == "focusAfterUnmark" ? "B" : "A"
            XCTAssertEqual(doc.text, unchanged, detail)
          }
          let unmarkedNewEditor = scenario == "focusAfterMark" && doc.unmarkedDocuments.contains(doc.documentIdentifier)
          XCTAssertFalse(unmarkedNewEditor, detail)
          records.append(["unmarkedNewEditor": unmarkedNewEditor, "layout": style.rawValue, "surface": surface, "scenario": scenario, "reached": reached,
                          "writes": doc.insertionTimes.count, "result": doc.text, "candidate": expected])
          board.inlineMarkedText = ""
          doc.afterNextBeforeRead = nil
          doc.afterNextUnmark = nil
          doc.afterNextMark = nil
        }
      }
    }
    XCTAssertEqual(records.count, 24)
    let attachment = XCTAttachment(data: try JSONSerialization.data(withJSONObject: records), uniformTypeIdentifier: "public.json")
    attachment.name = "nine-key-candidate-write-editor-boundary.json"
    attachment.lifetime = .keepAlways
    add(attachment)
  }

  func testNineKeySpaceAndReturnCannotCommitOldSpellingAfterHostReadChangesEditor() async throws {
    let previous = InputSchemePreference.scheme
    let key = TouchKeyLayoutStyle.nineKeyDocumentKey
    let stored = MetasequoiaInputSessionBridge.loadSharedPreferences()?[key]
    let mirror = TouchKeyLayoutStyle.mirrored
    let autoSpacing = KeyboardLayoutPreference.autoSpaceCjkLatin
    let online = CandidateTranslationPreference.onlineEnabled
    defer {
      InputSchemePreference.scheme = previous
      _ = MetasequoiaInputSessionBridge.updateSharedPreferences { $0[key] = stored }
      TouchKeyLayoutStyle.mirrored = mirror
      KeyboardLayoutPreference.autoSpaceCjkLatin = autoSpacing
      CandidateTranslationPreference.onlineEnabled = online
    }
    KeyboardLayoutPreference.autoSpaceCjkLatin = true
    CandidateTranslationPreference.onlineEnabled = false
    let doc = BoundaryDocument()
    try attachBoundaryDocument(doc)
    var rows = [[String: Any]]()
    for style: TouchNineKeyStyle in [.standard, .iosNative] {
      XCTAssertTrue(MetasequoiaInputSessionBridge.updateSharedPreferences { $0[key] = style.rawValue })
      TouchKeyLayoutStyle.mirrored = TouchKeyLayoutStyle(nineKey: style)
      let board = controller(.nineKey)
      defer { board.viewWillDisappear(false); board.viewDidDisappear(false) }
      if !board.isChineseMode { board.toggleInputMode(rememberChoice: false) }
      try board.session.resumeDictionarySession()
      _ = board.session.setLearningEnabled(false)
      _ = board.session.setPrivateSession(true)
      board.asynchronousInputEnabled = true
      board.candidateTransitionStyle = .none
      KeyboardLayoutPreference.autoSpaceCjkLatin = true
      CandidateTranslationPreference.onlineEnabled = false
      XCTAssertEqual(board.activeKeyLayoutStyle.nineKey, style)
      for action in ["space", "return"] {
        for scenario in ["same", "idle", "alreadySwitched", "focusAfterRead", "credentialAfterRead", "unknownAfterRead"] {
          board.closeKeyboardPicker(animateCandidatePanel: false)
          board.render(board.discardComposition())
          doc.documentIdentifier = UUID()
          doc.text = "A"
          doc.textContentType = nil
          doc.hidesDocumentIdentifier = false
          doc.afterNextBeforeRead = nil
          doc.afterNextUnmark = nil
          doc.insertionTimes.removeAll(keepingCapacity: true)
          board.ownEditEcho.reset()
          board.textDidChange(nil)
          if scenario != "idle" {
            for digit in "6442" { board.handleCharacter(String(digit)) }
            try await waitForNineKeyRefresh(board)
            board.flushDeferredInputSnapshot()
            XCTAssertEqual(board.currentNineKeyPreedit, "6442")
            XCTAssertEqual(board.asynchronousInputDocument, doc.documentIdentifier)
            board.handleCharacter("6")
            XCTAssertTrue(board.hasPendingAsynchronousInput)
          }
          var reached = false
          switch scenario {
          case "alreadySwitched":
            doc.documentIdentifier = UUID(); doc.text = "B"
          case "focusAfterRead":
            doc.afterNextBeforeRead = {
              reached = true
              doc.documentIdentifier = UUID(); doc.text = "B"
            }
          case "credentialAfterRead":
            doc.afterNextBeforeRead = { reached = true; doc.textContentType = .oneTimeCode }
          case "unknownAfterRead":
            doc.afterNextBeforeRead = { reached = true; doc.hidesDocumentIdentifier = true }
          default: break
          }
          if action == "space" { board.handleSpace() } else { board.handleReturn() }
          let detail = "\(style.rawValue)/\(action)/\(scenario)"
          let literal = (action == "space" ? " " : "\n")
          if scenario == "idle" || scenario == "alreadySwitched" {
            XCTAssertEqual(doc.insertionTimes.count, 1, detail)
            XCTAssertEqual(doc.text, (scenario == "idle" ? "A" : "B") + literal, detail)
          } else if scenario == "same" {
            XCTAssertEqual(doc.insertionTimes.count, 1, detail)
            XCTAssertEqual(doc.text.filter { !$0.isWhitespace }, "A你好", detail)
          } else {
            XCTAssertTrue(reached, detail)
            XCTAssertEqual(doc.insertionTimes.count, 0, detail)
            XCTAssertEqual(doc.text, scenario == "focusAfterRead" ? "B" : "A", detail)
          }
          rows.append(["layout": style.rawValue, "action": action, "scenario": scenario, "reached": reached,
                       "writes": doc.insertionTimes.count, "result": doc.text])
          doc.afterNextBeforeRead = nil
          doc.afterNextUnmark = nil
        }
      }
    }
    XCTAssertEqual(rows.count, 24)
    let attachment = XCTAttachment(data: try JSONSerialization.data(withJSONObject: rows), uniformTypeIdentifier: "public.json")
    attachment.name = "nine-key-confirm-write-editor-boundary.json"
    attachment.lifetime = .keepAlways
    add(attachment)
  }

  func testNineKeyLeavingCompositionDoesNotWriteIfTheHostChangesWhileReading() async throws {
    let previous = InputSchemePreference.scheme
    let key = TouchKeyLayoutStyle.nineKeyDocumentKey
    let stored = MetasequoiaInputSessionBridge.loadSharedPreferences()?[key]
    let mirror = TouchKeyLayoutStyle.mirrored
    let autoSpacing = KeyboardLayoutPreference.autoSpaceCjkLatin
    let online = CandidateTranslationPreference.onlineEnabled
    defer {
      InputSchemePreference.scheme = previous
      _ = MetasequoiaInputSessionBridge.updateSharedPreferences { $0[key] = stored }
      TouchKeyLayoutStyle.mirrored = mirror
      KeyboardLayoutPreference.autoSpaceCjkLatin = autoSpacing
      CandidateTranslationPreference.onlineEnabled = online
    }
    KeyboardLayoutPreference.autoSpaceCjkLatin = true
    CandidateTranslationPreference.onlineEnabled = false
    setCandidateGloss(false)
    let doc = BoundaryDocument()
    try attachBoundaryDocument(doc)
    var trace = [[String: Any]]()
    for style: TouchNineKeyStyle in [.standard, .iosNative] {
      XCTAssertTrue(MetasequoiaInputSessionBridge.updateSharedPreferences { $0[key] = style.rawValue })
      TouchKeyLayoutStyle.mirrored = TouchKeyLayoutStyle(nineKey: style)
      for route in ["language", "systemSwitchPreparation", "hide"] {
        for scenario in ["same", "alreadySwitched", "focusAfterRead", "credentialAfterRead", "unknownAfterRead", "firstPendingFocusAfterRead"] {
          doc.documentIdentifier = UUID()
          doc.text = "A"
          doc.textContentType = nil
          doc.hidesDocumentIdentifier = false
          doc.afterNextBeforeRead = nil
          doc.afterNextUnmark = nil
          doc.insertionTimes.removeAll(keepingCapacity: true)
          let board = controller(.nineKey)
          var alreadyHidden = false
          defer {
            doc.afterNextBeforeRead = nil
            if !alreadyHidden { board.viewWillDisappear(false); board.viewDidDisappear(false) }
          }
          if !board.isChineseMode { board.toggleInputMode(rememberChoice: false) }
          try board.session.resumeDictionarySession()
          _ = board.session.setLearningEnabled(false)
          _ = board.session.setPrivateSession(true)
          board.asynchronousInputEnabled = true
          board.candidateTransitionStyle = .none
          KeyboardLayoutPreference.autoSpaceCjkLatin = true
          CandidateTranslationPreference.onlineEnabled = false
          XCTAssertEqual(board.activeKeyLayoutStyle.nineKey, style)
          board.ownEditEcho.reset()
          board.textDidChange(nil)
          if scenario == "firstPendingFocusAfterRead" {
            board.handleCharacter("6")
            XCTAssertTrue(board.hasPendingAsynchronousInput)
            XCTAssertTrue(board.currentNineKeyPreedit.isEmpty)
          } else {
            for digit in "64426" { board.handleCharacter(String(digit)) }
            try await waitForNineKeyRefresh(board)
            board.flushDeferredInputSnapshot()
            XCTAssertEqual(board.currentNineKeyPreedit, "64426")
          }
          XCTAssertEqual(board.asynchronousInputDocument, doc.documentIdentifier)
          var reached = false
          switch scenario {
          case "alreadySwitched":
            doc.documentIdentifier = UUID(); doc.text = "B"
          case "focusAfterRead", "firstPendingFocusAfterRead":
            doc.afterNextBeforeRead = { reached = true; doc.documentIdentifier = UUID(); doc.text = "B" }
          case "credentialAfterRead":
            doc.afterNextBeforeRead = { reached = true; doc.textContentType = .oneTimeCode }
          case "unknownAfterRead":
            doc.afterNextBeforeRead = { reached = true; doc.hidesDocumentIdentifier = true }
          default: break
          }
          switch route {
          case "language": board.toggleInputMode(rememberChoice: false)
          case "systemSwitchPreparation": board.finishCompositionAtModeSwitch()
          default:
            board.viewWillDisappear(false)
            board.viewDidDisappear(false)
            alreadyHidden = true
          }
          let detail = "\(style.rawValue)/\(route)/\(scenario)"
          if scenario == "same" {
            XCTAssertEqual(doc.text.filter { !$0.isWhitespace }, "A你好", detail)
            XCTAssertEqual(doc.insertionTimes.count, 1, detail)
          } else {
            if scenario != "alreadySwitched" { XCTAssertTrue(reached, detail) }
            XCTAssertEqual(doc.text, ["alreadySwitched", "focusAfterRead", "firstPendingFocusAfterRead"].contains(scenario) ? "B" : "A", detail)
            XCTAssertEqual(doc.insertionTimes.count, 0, detail)
          }
          trace.append(["layout": style.rawValue, "route": route, "scenario": scenario, "reached": reached,
                        "writes": doc.insertionTimes.count, "result": doc.text])
        }
      }
    }
    XCTAssertEqual(trace.count, 36)
    let attachment = XCTAttachment(data: try JSONSerialization.data(withJSONObject: trace), uniformTypeIdentifier: "public.json")
    attachment.name = "nine-key-exit-composition-write-editor-boundary.json"
    attachment.lifetime = .keepAlways
    add(attachment)
  }

  func testNineKeyHostTextWillChangeDoesNotCommitIntoAChangingEditor() async throws {
    let previous = InputSchemePreference.scheme
    let key = TouchKeyLayoutStyle.nineKeyDocumentKey
    let stored = MetasequoiaInputSessionBridge.loadSharedPreferences()?[key]
    let mirror = TouchKeyLayoutStyle.mirrored
    let autoSpacing = KeyboardLayoutPreference.autoSpaceCjkLatin
    let online = CandidateTranslationPreference.onlineEnabled
    defer {
      InputSchemePreference.scheme = previous
      _ = MetasequoiaInputSessionBridge.updateSharedPreferences { $0[key] = stored }
      TouchKeyLayoutStyle.mirrored = mirror
      KeyboardLayoutPreference.autoSpaceCjkLatin = autoSpacing
      CandidateTranslationPreference.onlineEnabled = online
    }
    KeyboardLayoutPreference.autoSpaceCjkLatin = true
    CandidateTranslationPreference.onlineEnabled = false
    let doc = BoundaryDocument()
    try attachBoundaryDocument(doc)
    var rows = [[String: Any]]()
    for style: TouchNineKeyStyle in [.standard, .iosNative] {
      XCTAssertTrue(MetasequoiaInputSessionBridge.updateSharedPreferences { $0[key] = style.rawValue })
      TouchKeyLayoutStyle.mirrored = TouchKeyLayoutStyle(nineKey: style)
      let board = controller(.nineKey)
      defer {
        doc.afterNextBeforeRead = nil
        board.viewWillDisappear(false)
        board.viewDidDisappear(false)
      }
      if !board.isChineseMode { board.toggleInputMode(rememberChoice: false) }
      try board.session.resumeDictionarySession()
      _ = board.session.setLearningEnabled(false)
      _ = board.session.setPrivateSession(true)
      board.asynchronousInputEnabled = true
      board.candidateTransitionStyle = .none
      KeyboardLayoutPreference.autoSpaceCjkLatin = true
      CandidateTranslationPreference.onlineEnabled = false
      XCTAssertEqual(board.activeKeyLayoutStyle.nineKey, style)
      for scenario in ["same", "ownEcho", "alreadySwitched", "focusAfterRead",
                       "credentialAfterRead", "unknownAfterRead", "firstPendingFocusAfterRead"] {
        board.closeKeyboardPicker(animateCandidatePanel: false)
        board.render(board.discardComposition())
        doc.documentIdentifier = UUID()
        doc.text = "A"
        doc.textContentType = nil
        doc.hidesDocumentIdentifier = false
        doc.afterNextBeforeRead = nil
        doc.insertionTimes.removeAll(keepingCapacity: true)
        board.ownEditEcho.reset()
        board.textDidChange(nil)
        if scenario == "firstPendingFocusAfterRead" {
          board.handleCharacter("6")
          XCTAssertTrue(board.hasPendingAsynchronousInput)
          XCTAssertTrue(board.currentNineKeyPreedit.isEmpty)
        } else {
          for digit in "64426" { board.handleCharacter(String(digit)) }
          try await waitForNineKeyRefresh(board)
          board.flushDeferredInputSnapshot()
          XCTAssertEqual(board.currentNineKeyPreedit, "64426")
        }
        XCTAssertEqual(board.asynchronousInputDocument, doc.documentIdentifier)
        board.ownEditEcho.reset()
        var reached = false
        switch scenario {
        case "ownEcho":
          board.noteOwnEdit()
        case "alreadySwitched":
          doc.documentIdentifier = UUID(); doc.text = "B"
        case "focusAfterRead", "firstPendingFocusAfterRead":
          doc.afterNextBeforeRead = { reached = true; doc.documentIdentifier = UUID(); doc.text = "B" }
        case "credentialAfterRead":
          doc.afterNextBeforeRead = { reached = true; doc.textContentType = .oneTimeCode }
        case "unknownAfterRead":
          doc.afterNextBeforeRead = { reached = true; doc.hidesDocumentIdentifier = true }
        default: break
        }
        board.textWillChange(nil)
        let detail = "\(style.rawValue)/\(scenario)"
        if scenario == "same" {
          XCTAssertEqual(doc.insertionTimes.count, 1, detail)
          XCTAssertEqual(doc.text.filter { !$0.isWhitespace }, "A你好", detail)
        } else {
          XCTAssertEqual(doc.insertionTimes.count, 0, detail)
          let switches = ["alreadySwitched", "focusAfterRead", "firstPendingFocusAfterRead"].contains(scenario)
          XCTAssertEqual(doc.text, switches ? "B" : "A", detail)
          if scenario == "ownEcho" {
            XCTAssertEqual(board.currentNineKeyPreedit, "64426", detail)
          } else if scenario != "alreadySwitched" {
            XCTAssertTrue(reached, detail)
          }
        }
        rows.append(["layout": style.rawValue, "scenario": scenario, "reached": reached, "writes": doc.insertionTimes.count,
                     "result": doc.text, "spelling": board.currentNineKeyPreedit])
        doc.afterNextBeforeRead = nil
      }
    }
    XCTAssertEqual(rows.count, 14)
    let trace = XCTAttachment(data: try JSONSerialization.data(withJSONObject: rows), uniformTypeIdentifier: "public.json")
    trace.name = "nine-key-host-callback-write-editor.json"
    trace.lifetime = .keepAlways
    add(trace)
  }

  func testNineKeyDirectCandidateCannotCommitIntoAnotherEditorBeforeHostCallbacks() async throws {
    let saved = InputSchemePreference.scheme
    let layoutKey = TouchKeyLayoutStyle.nineKeyDocumentKey
    let savedLayout = MetasequoiaInputSessionBridge.loadSharedPreferences()?[layoutKey]
    let savedMirror = TouchKeyLayoutStyle.mirrored
    defer {
      InputSchemePreference.scheme = saved
      _ = MetasequoiaInputSessionBridge.updateSharedPreferences { $0[layoutKey] = savedLayout }
      TouchKeyLayoutStyle.mirrored = savedMirror
    }
    let doc = BoundaryDocument()
    try attachBoundaryDocument(doc)
    for style: TouchNineKeyStyle in [.standard, .iosNative] {
      XCTAssertTrue(MetasequoiaInputSessionBridge.updateSharedPreferences { $0[layoutKey] = style.rawValue })
      TouchKeyLayoutStyle.mirrored = TouchKeyLayoutStyle(nineKey: style)
      let keyboard = controller(.nineKey)
      defer { keyboard.viewWillDisappear(false); keyboard.viewDidDisappear(false) }
      if !keyboard.isChineseMode { keyboard.toggleInputMode(rememberChoice: false) }
      try keyboard.session.resumeDictionarySession()
      _ = keyboard.session.setLearningEnabled(false)
      _ = keyboard.session.setPrivateSession(true)
      keyboard.asynchronousInputEnabled = true
      XCTAssertEqual(keyboard.activeKeyLayoutStyle.nineKey, style)

      func prepare() {
        doc.documentIdentifier = UUID()
        doc.isSecureTextEntry = false
        doc.textContentType = nil
        doc.hidesDocumentIdentifier = false
        doc.text = "甲"
        doc.insertionTimes.removeAll(keepingCapacity: true)
        keyboard.textDidChange(nil)
      }

      func tapToCandidate() async throws -> UIButton {
        for digit in "64426" {
          try XCTUnwrap(keyboard.nineKeyTapDigitButton(for: String(digit)))
            .sendActions(for: .primaryActionTriggered)
        }
        try await waitForNineKeyRefresh(keyboard)
        XCTAssertEqual(keyboard.visibleCandidates.first, "你好")
        XCTAssertEqual(keyboard.asynchronousInputDocument, doc.documentIdentifier)
        XCTAssertNotNil(keyboard.visibleCandidateIdentities.first ?? nil)
        return try XCTUnwrap(keyboard.candidateStrip.buttons.first)
      }

      for _ in 0..<2 {
        for scenario in ["same editor", "new editor", "password", "OTP", "unknown", "touch-down before focus change"] {
          prepare()
          let candidate = try await tapToCandidate()
          if scenario == "touch-down before focus change" { candidate.sendActions(for: .touchDown) }
          switch scenario {
          case "new editor", "touch-down before focus change":
            doc.documentIdentifier = UUID()
            doc.text = "乙"
          case "password": doc.isSecureTextEntry = true
          case "OTP": doc.textContentType = .oneTimeCode
          case "unknown": doc.hidesDocumentIdentifier = true
          default: break
          }
          let before = doc.text
          candidate.sendActions(for: .primaryActionTriggered)
          let writes = scenario == "same editor"
          XCTAssertEqual(doc.text, before + (writes ? "你好" : ""), scenario)
          XCTAssertEqual(doc.insertionTimes.count, writes ? 1 : 0, scenario)
          if scenario == "new editor" {
            // Still no host notification: a new deliberate composition can commit once in this field.
            let fresh = try await tapToCandidate()
            fresh.sendActions(for: .primaryActionTriggered)
            XCTAssertEqual(doc.text, before + "你好")
            XCTAssertEqual(doc.insertionTimes.count, 1)
          }
        }
      }
    }
  }

  func testNineKeyTypingAfterBlindEditorSwitchStartsWithANewSpelling() async throws {
    let saved = InputSchemePreference.scheme
    let layoutKey = TouchKeyLayoutStyle.nineKeyDocumentKey
    let savedLayout = MetasequoiaInputSessionBridge.loadSharedPreferences()?[layoutKey]
    let savedMirror = TouchKeyLayoutStyle.mirrored
    defer {
      InputSchemePreference.scheme = saved
      _ = MetasequoiaInputSessionBridge.updateSharedPreferences { $0[layoutKey] = savedLayout }
      TouchKeyLayoutStyle.mirrored = savedMirror
    }
    let doc = BoundaryDocument()
    try attachBoundaryDocument(doc)
    for style: TouchNineKeyStyle in [.standard, .iosNative] {
      XCTAssertTrue(MetasequoiaInputSessionBridge.updateSharedPreferences { $0[layoutKey] = style.rawValue })
      TouchKeyLayoutStyle.mirrored = TouchKeyLayoutStyle(nineKey: style)
      let keyboard = controller(.nineKey)
      defer { keyboard.viewWillDisappear(false); keyboard.viewDidDisappear(false) }
      if !keyboard.isChineseMode { keyboard.toggleInputMode(rememberChoice: false) }
      try keyboard.session.resumeDictionarySession()
      _ = keyboard.session.setLearningEnabled(false)
      _ = keyboard.session.setPrivateSession(true)
      keyboard.asynchronousInputEnabled = true
      func tap(_ digits: String) throws {
        for digit in digits {
          try XCTUnwrap(keyboard.nineKeyTapDigitButton(for: String(digit))).sendActions(for: .primaryActionTriggered)
        }
      }
      for _ in 0..<2 {
        for settled in [true, false] {
          doc.documentIdentifier = UUID()
          doc.text = "甲"
          keyboard.textDidChange(nil)
          try tap("64")
          if settled { try await waitForNineKeyRefresh(keyboard) }
          doc.documentIdentifier = UUID()
          doc.text = "乙"
          doc.insertionTimes.removeAll(keepingCapacity: true)
          try tap("64426")
          try await waitForNineKeyRefresh(keyboard)
          XCTAssertEqual(keyboard.currentNineKeyEditingText, "64426")
          XCTAssertEqual(doc.text, "乙", "digits cannot write anything by themselves")
          XCTAssertEqual(keyboard.visibleCandidates.first, "你好")
          try XCTUnwrap(keyboard.candidateStrip.buttons.first).sendActions(for: .primaryActionTriggered)
          XCTAssertEqual(doc.text, "乙你好")
          XCTAssertEqual(doc.insertionTimes.count, 1)
        }
      }
    }
  }

  func testNineKeySynchronousFallbackAlsoStartsNewSpellingAfterEditorSwitch() throws {
    let saved = InputSchemePreference.scheme
    let layoutKey = TouchKeyLayoutStyle.nineKeyDocumentKey
    let savedLayout = MetasequoiaInputSessionBridge.loadSharedPreferences()?[layoutKey]
    let savedMirror = TouchKeyLayoutStyle.mirrored
    defer {
      InputSchemePreference.scheme = saved
      _ = MetasequoiaInputSessionBridge.updateSharedPreferences { $0[layoutKey] = savedLayout }
      TouchKeyLayoutStyle.mirrored = savedMirror
    }
    let doc = BoundaryDocument()
    try attachBoundaryDocument(doc)
    for style: TouchNineKeyStyle in [.standard, .iosNative] {
      XCTAssertTrue(MetasequoiaInputSessionBridge.updateSharedPreferences { $0[layoutKey] = style.rawValue })
      TouchKeyLayoutStyle.mirrored = TouchKeyLayoutStyle(nineKey: style)
      let keyboard = controller(.nineKey)
      defer { keyboard.viewWillDisappear(false); keyboard.viewDidDisappear(false) }
      if !keyboard.isChineseMode { keyboard.toggleInputMode(rememberChoice: false) }
      try keyboard.session.resumeDictionarySession()
      _ = keyboard.session.setLearningEnabled(false)
      _ = keyboard.session.setPrivateSession(true)
      keyboard.asynchronousInputEnabled = false
      func tap(_ digits: String) throws {
        for digit in digits {
          try XCTUnwrap(keyboard.nineKeyTapDigitButton(for: String(digit))).sendActions(for: .primaryActionTriggered)
        }
      }
      for _ in 0..<2 {
        for from in ["64", "64426"] {
          // Isolate independent trials without clearing the live composition at the tested handoff.
          keyboard.render(keyboard.discardComposition())
          doc.documentIdentifier = UUID()
          doc.text = "甲"
          keyboard.textDidChange(nil)
          try tap(from)
          XCTAssertEqual(keyboard.currentNineKeyEditingText, from)
          doc.documentIdentifier = UUID()
          doc.text = "乙"
          doc.insertionTimes.removeAll(keepingCapacity: true)
          try tap("64426")
          XCTAssertEqual(keyboard.currentNineKeyEditingText, "64426")
          XCTAssertEqual(doc.text, "乙", "digits cannot write anything by themselves")
          XCTAssertEqual(keyboard.visibleCandidates.first, "你好")
          try XCTUnwrap(keyboard.candidateStrip.buttons.first).sendActions(for: .primaryActionTriggered)
          XCTAssertEqual(doc.text, "乙你好")
          XCTAssertEqual(doc.insertionTimes.count, 1)
        }
      }
    }
  }

  func testNineKeyControlKeysDoNotUseAnOldCompositionInANewEditor() async throws {
    let saved = InputSchemePreference.scheme
    let layoutKey = TouchKeyLayoutStyle.nineKeyDocumentKey
    let savedLayout = MetasequoiaInputSessionBridge.loadSharedPreferences()?[layoutKey]
    let savedMirror = TouchKeyLayoutStyle.mirrored
    defer {
      InputSchemePreference.scheme = saved
      _ = MetasequoiaInputSessionBridge.updateSharedPreferences { $0[layoutKey] = savedLayout }
      TouchKeyLayoutStyle.mirrored = savedMirror
    }
    let doc = BoundaryDocument()
    try attachBoundaryDocument(doc)
    let keys = ["space", "return", "comma", "delete", "will-change"]
    for style: TouchNineKeyStyle in [.standard, .iosNative] {
      XCTAssertTrue(MetasequoiaInputSessionBridge.updateSharedPreferences { $0[layoutKey] = style.rawValue })
      TouchKeyLayoutStyle.mirrored = TouchKeyLayoutStyle(nineKey: style)
      let keyboard = controller(.nineKey)
      defer { keyboard.viewWillDisappear(false); keyboard.viewDidDisappear(false) }
      if !keyboard.isChineseMode { keyboard.toggleInputMode(rememberChoice: false) }
      try keyboard.session.resumeDictionarySession()
      _ = keyboard.session.setLearningEnabled(false)
      _ = keyboard.session.setPrivateSession(true)
      keyboard.asynchronousInputEnabled = true

      func use(_ key: String) {
        switch key {
        case "space": keyboard.handleSpace()
        case "return": keyboard.handleReturn()
        case "comma": keyboard.handleSymbol(",")
        case "delete": keyboard.handleBackspace()
        default:
          keyboard.ownEditEcho.reset()
          keyboard.textWillChange(nil)
        }
      }

      func reset() {
        doc.documentIdentifier = UUID()
        doc.text = "乙"
        doc.insertionTimes.removeAll(keepingCapacity: true)
        keyboard.ownEditEcho.reset()
        keyboard.textDidChange(nil)
      }

      func type(settled: Bool) async throws {
        for digit in "64426" {
          try XCTUnwrap(keyboard.nineKeyTapDigitButton(for: String(digit))).sendActions(for: .primaryActionTriggered)
        }
        if settled {
          try await waitForNineKeyRefresh(keyboard)
          XCTAssertEqual(keyboard.visibleCandidates.first, "你好")
        }
      }
      var cleanText = [String: String]()
      var cleanWrites = [String: Int]()
      for key in keys {
        reset()
        use(key)
        cleanText[key] = doc.text
        cleanWrites[key] = doc.insertionTimes.count
      }
      var sameText = [String: String]()
      var sameWrites = [String: Int]()
      for _ in 0..<2 {
        for key in keys {
          reset()
          try await type(settled: true)
          use(key)
          if let baseline = sameText[key] {
            XCTAssertEqual(doc.text, baseline, "same editor \(key)")
            XCTAssertEqual(doc.insertionTimes.count, sameWrites[key], "same editor \(key)")
          } else {
            sameText[key] = doc.text
            sameWrites[key] = doc.insertionTimes.count
          }
          for settled in [true, false] {
            reset()
            try await type(settled: settled)
            doc.documentIdentifier = UUID()
            doc.text = "乙"
            doc.insertionTimes.removeAll(keepingCapacity: true)
            use(key)
            XCTAssertEqual(doc.text, cleanText[key], "new editor \(key) settled=\(settled)")
            XCTAssertEqual(doc.insertionTimes.count, cleanWrites[key], "new editor \(key) settled=\(settled)")
            XCTAssertFalse(keyboard.hasComposition, key)
          }
        }
      }
    }
  }

  func testNineKeyChinesePredictionBelongsToItsOriginalEditor() async throws {
    let oldScheme = InputSchemePreference.scheme
    defer { InputSchemePreference.scheme = oldScheme }
    let enabledKey = NextWordPredictionButtons.enabledKey
    let stored = MetasequoiaInputSessionBridge.loadSharedPreferences()?[enabledKey]
    let layoutKey = TouchKeyLayoutStyle.nineKeyDocumentKey
    let storedLayout = MetasequoiaInputSessionBridge.loadSharedPreferences()?[layoutKey]
    let oldMirror = TouchKeyLayoutStyle.mirrored
    defer {
      _ = MetasequoiaInputSessionBridge.updateSharedPreferences {
        $0[enabledKey] = stored
        $0[layoutKey] = storedLayout
      }
      TouchKeyLayoutStyle.mirrored = oldMirror
    }
    let doc = BoundaryDocument()
    try attachBoundaryDocument(doc)
    for style: TouchNineKeyStyle in [.standard, .iosNative] {
      XCTAssertTrue(MetasequoiaInputSessionBridge.updateSharedPreferences {
        $0[enabledKey] = true
        $0[layoutKey] = style.rawValue
      })
      TouchKeyLayoutStyle.mirrored = TouchKeyLayoutStyle(nineKey: style)
      doc.documentIdentifier = UUID()
      doc.text = "甲"
      let keyboard = controller(.nineKey)
      defer { keyboard.viewWillDisappear(false); keyboard.viewDidDisappear(false) }
      if !keyboard.isChineseMode { keyboard.toggleInputMode(rememberChoice: false) }
      try keyboard.session.resumeDictionarySession()
      XCTAssertEqual(keyboard.session.sharedPreferences?[enabledKey] as? Bool, true)
      XCTAssertEqual(keyboard.activeKeyLayoutStyle.nineKey, style)
      _ = keyboard.session.setLearningEnabled(false)
      // Keep genuine dictionary prediction active without learning synthetic tests.
      keyboard.asynchronousInputEnabled = true

      func prediction() async throws -> String {
        doc.documentIdentifier = UUID()
        doc.hidesDocumentIdentifier = false
        doc.isSecureTextEntry = false
        doc.textContentType = nil
        doc.text = "甲"
        keyboard.textDidChange(nil)
        for digit in "64" {
          try XCTUnwrap(keyboard.nineKeyTapDigitButton(for: String(digit))).sendActions(for: .primaryActionTriggered)
        }
        try await waitForNineKeyRefresh(keyboard)
        let index = try XCTUnwrap(keyboard.visibleCandidates.firstIndex(of: "你"), "\(keyboard.visibleCandidates)")
        keyboard.selectCandidate(at: index)
        XCTAssertEqual(doc.text, "甲你")
        XCTAssertTrue(keyboard.enginePrediction)
        XCTAssertFalse(keyboard.hasComposition)
        return try XCTUnwrap(keyboard.visibleCandidates.first)
      }

      for _ in 0..<2 {
        for mode in ["same", "different", "password", "OTP", "unknown", "digit after switch", "highlight then switch", "highlight same editor", "plain space"] {
          let word = try await prediction()
          doc.insertionTimes.removeAll(keepingCapacity: true)
          let chip = try XCTUnwrap(keyboard.candidateStrip.buttons.first)
          if mode == "highlight then switch" || mode == "highlight same editor" { keyboard.spaceHighlightedCandidateIndex = 0 }
          switch mode {
          case "different", "digit after switch", "highlight then switch":
            doc.documentIdentifier = UUID()
            doc.text = "乙"
          case "password": doc.isSecureTextEntry = true
          case "OTP": doc.textContentType = .oneTimeCode
          case "unknown": doc.hidesDocumentIdentifier = true
          default: break
          }
          let before = doc.text
          if mode == "highlight then switch" || mode == "highlight same editor" {
            keyboard.handleSpace()
            XCTAssertEqual(doc.text, before + (mode == "highlight same editor" ? word : " "), mode)
            XCTAssertEqual(doc.insertionTimes.count, 1)
          } else if mode == "digit after switch" {
            keyboard.handleSymbol("1")
            // This nine-key surface treats 1 as a literal in both arms, unlike the 26-key engine route.
            XCTAssertEqual(doc.text, before + "1", mode)
            XCTAssertEqual(doc.insertionTimes.count, 1)
          } else if mode == "plain space" {
            keyboard.handleSpace()
            XCTAssertEqual(doc.text, before + " ", mode)
            XCTAssertEqual(doc.insertionTimes.count, 1)
          } else {
            chip.sendActions(for: .primaryActionTriggered)
            let writes = mode == "same"
            XCTAssertEqual(doc.text, before + (writes ? word : ""), mode)
            XCTAssertEqual(doc.insertionTimes.count, writes ? 1 : 0)
          }
        }
      }
    }
  }

  func testNineKeyExpandedCandidateKeepsItsEditorWhenPanelOpensLate() async throws {
    let previous = InputSchemePreference.scheme
    let layoutKey = TouchKeyLayoutStyle.nineKeyDocumentKey
    let prevLayout = MetasequoiaInputSessionBridge.loadSharedPreferences()?[layoutKey]
    let prevMirror = TouchKeyLayoutStyle.mirrored
    defer {
      InputSchemePreference.scheme = previous
      _ = MetasequoiaInputSessionBridge.updateSharedPreferences { $0[layoutKey] = prevLayout }
      TouchKeyLayoutStyle.mirrored = prevMirror
    }
    let doc = BoundaryDocument()
    try attachBoundaryDocument(doc)
    for style: TouchNineKeyStyle in [.standard, .iosNative] {
      XCTAssertTrue(MetasequoiaInputSessionBridge.updateSharedPreferences { $0[layoutKey] = style.rawValue })
      TouchKeyLayoutStyle.mirrored = TouchKeyLayoutStyle(nineKey: style)
      let keyboard = controller(.nineKey)
      defer { keyboard.viewWillDisappear(false); keyboard.viewDidDisappear(false) }
      if !keyboard.isChineseMode { keyboard.toggleInputMode(rememberChoice: false) }
      try keyboard.session.resumeDictionarySession()
      _ = keyboard.session.setLearningEnabled(false)
      _ = keyboard.session.setPrivateSession(true)
      keyboard.asynchronousInputEnabled = true
      keyboard.candidateTransitionStyle = .none
      XCTAssertEqual(keyboard.activeKeyLayoutStyle.nineKey, style)

      func type() async throws {
        keyboard.closeKeyboardPicker(animateCandidatePanel: false)
        doc.documentIdentifier = UUID()
        doc.text = "甲"
        doc.hidesDocumentIdentifier = false
        doc.isSecureTextEntry = false
        doc.textContentType = nil
        doc.insertionTimes.removeAll(keepingCapacity: true)
        keyboard.textDidChange(nil)
        for digit in "64426" {
          try XCTUnwrap(keyboard.nineKeyTapDigitButton(for: String(digit))).sendActions(for: .primaryActionTriggered)
        }
        try await waitForNineKeyRefresh(keyboard)
        XCTAssertEqual(keyboard.visibleCandidates.first, "你好")
      }
      func expand() {
        keyboard.expandCandidatesButton.sendActions(for: .primaryActionTriggered)
        keyboard.view.layoutIfNeeded()
        keyboard.candidatePanel?.layoutIfNeeded()
      }
      func activate() throws -> String {
        let p = try XCTUnwrap(keyboard.candidatePanel)
        let q = try XCTUnwrap(descendants(p).first { $0.accessibilityIdentifier == "panelCandidate-1" && !$0.isHidden } as? UIButton)
        let text = try XCTUnwrap(keyboard.candidatePanelSnapshot?.entries.first).text
        q.sendActions(for: .primaryActionTriggered)
        return text
      }

      for _ in 0..<2 {
        for mode in ["same editor", "late opening", "opened before switch", "password after opening", "otp after opening", "unknown before opening"] {
          try await type()
          if mode != "late opening" && mode != "unknown before opening" { expand() }
          switch mode {
          case "late opening", "opened before switch":
            doc.documentIdentifier = UUID()
            doc.text = "乙"
          case "password after opening": doc.isSecureTextEntry = true
          case "otp after opening": doc.textContentType = .oneTimeCode
          case "unknown before opening": doc.hidesDocumentIdentifier = true
          default: break
          }
          if mode == "late opening" || mode == "unknown before opening" { expand() }
          let before = doc.text
          if mode == "late opening" || mode == "unknown before opening" {
            XCTAssertNil(keyboard.candidatePanel, mode)
            XCTAssertEqual(doc.text, before, mode)
            XCTAssertTrue(doc.insertionTimes.isEmpty)
            if mode == "late opening" {
              for digit in "64426" {
                try XCTUnwrap(keyboard.nineKeyTapDigitButton(for: String(digit))).sendActions(for: .primaryActionTriggered)
              }
              try await waitForNineKeyRefresh(keyboard)
              XCTAssertEqual(keyboard.visibleCandidates.first, "你好")
              expand()
              let current = try activate()
              XCTAssertEqual(doc.text, before + current)
              XCTAssertEqual(doc.insertionTimes.count, 1)
            }
          } else {
            let selected = try activate()
            let writes = mode == "same editor"
            XCTAssertEqual(doc.text, before + (writes ? selected : ""), mode)
            XCTAssertEqual(doc.insertionTimes.count, writes ? 1 : 0, mode)
          }
        }
      }
    }
  }

  func testNineKeyHideDoesNotCommitCompositionIntoAnotherEditor() async throws {
    let saved = InputSchemePreference.scheme
    let key = TouchKeyLayoutStyle.nineKeyDocumentKey
    let stored = MetasequoiaInputSessionBridge.loadSharedPreferences()?[key]
    let mirrored = TouchKeyLayoutStyle.mirrored
    defer {
      InputSchemePreference.scheme = saved
      _ = MetasequoiaInputSessionBridge.updateSharedPreferences { $0[key] = stored }
      TouchKeyLayoutStyle.mirrored = mirrored
    }
    let doc = BoundaryDocument()
    try attachBoundaryDocument(doc)
    for style: TouchNineKeyStyle in [.standard, .iosNative] {
      XCTAssertTrue(MetasequoiaInputSessionBridge.updateSharedPreferences { $0[key] = style.rawValue })
      TouchKeyLayoutStyle.mirrored = TouchKeyLayoutStyle(nineKey: style)
      for _ in 0..<2 {
        for settled in [true, false] {
          for mode in ["same editor", "different editor", "late OTP", "unknown editor"] {
            doc.hidesDocumentIdentifier = false
            doc.documentIdentifier = UUID()
            doc.text = "甲"
            doc.isSecureTextEntry = false
            doc.textContentType = nil
            doc.insertionTimes.removeAll(keepingCapacity: true)
            let keyboard = controller(.nineKey)
            if !keyboard.isChineseMode { keyboard.toggleInputMode(rememberChoice: false) }
            try keyboard.session.resumeDictionarySession()
            _ = keyboard.session.setLearningEnabled(false)
            _ = keyboard.session.setPrivateSession(true)
            keyboard.asynchronousInputEnabled = true
            XCTAssertEqual(keyboard.activeKeyLayoutStyle.nineKey, style)
            for digit in "64426" {
              try XCTUnwrap(keyboard.nineKeyTapDigitButton(for: String(digit))).sendActions(for: .primaryActionTriggered)
            }
            if settled {
              try await waitForNineKeyRefresh(keyboard)
              XCTAssertEqual(keyboard.visibleCandidates.first, "你好")
            }
            if mode == "different editor" {
              doc.documentIdentifier = UUID()
              doc.text = "乙"
            } else if mode == "late OTP" {
              doc.textContentType = .oneTimeCode
              doc.text = "123456"
            } else if mode == "unknown editor" {
              doc.hidesDocumentIdentifier = true
              doc.text = "乙"
            }
            let before = doc.text
            keyboard.viewWillDisappear(false)
            keyboard.viewDidDisappear(false)
            let expected = before + (mode == "same editor" ? "你好" : "")
            XCTAssertEqual(doc.text, expected, "\(style) \(mode) settled=\(settled)")
            XCTAssertEqual(doc.insertionTimes.count, mode == "same editor" ? 1 : 0, mode)
          }
        }
      }
    }
  }

  func testNineKeySpellingAndFilterDoNotCarryAnOlderEditorsComposition() async throws {
    let previous = InputSchemePreference.scheme
    let key = TouchKeyLayoutStyle.nineKeyDocumentKey
    let stored = MetasequoiaInputSessionBridge.loadSharedPreferences()?[key]
    let mirror = TouchKeyLayoutStyle.mirrored
    defer {
      InputSchemePreference.scheme = previous
      _ = MetasequoiaInputSessionBridge.updateSharedPreferences { $0[key] = stored }
      TouchKeyLayoutStyle.mirrored = mirror
    }
    let doc = BoundaryDocument()
    try attachBoundaryDocument(doc)
    for style: TouchNineKeyStyle in [.standard, .iosNative] {
      XCTAssertTrue(MetasequoiaInputSessionBridge.updateSharedPreferences { $0[key] = style.rawValue })
      TouchKeyLayoutStyle.mirrored = TouchKeyLayoutStyle(nineKey: style)
      let keyboard = controller(.nineKey)
      defer { keyboard.viewWillDisappear(false); keyboard.viewDidDisappear(false) }
      if !keyboard.isChineseMode { keyboard.toggleInputMode(rememberChoice: false) }
      try keyboard.session.resumeDictionarySession()
      _ = keyboard.session.setLearningEnabled(false)
      _ = keyboard.session.setPrivateSession(true)
      keyboard.asynchronousInputEnabled = true
      keyboard.candidateTransitionStyle = .none
      XCTAssertEqual(keyboard.activeKeyLayoutStyle.nineKey, style)

      func type() async throws {
        for digit in "64426" {
          try XCTUnwrap(keyboard.nineKeyTapDigitButton(for: String(digit))).sendActions(for: .primaryActionTriggered)
        }
        try await waitForNineKeyRefresh(keyboard)
        XCTAssertEqual(keyboard.visibleCandidates.first, "你好")
        XCTAssertFalse(keyboard.currentNineKeySpellings.isEmpty)
      }

      var sameResult = [String:[String]]()
      for _ in 0..<2 {
        for action in ["choose", "browse", "filter"] {
          for stale in [false, true] {
            keyboard.closeKeyboardPicker(animateCandidatePanel: false)
            doc.documentIdentifier = UUID()
            doc.text = "甲"
            doc.insertionTimes.removeAll(keepingCapacity: true)
            keyboard.textDidChange(nil)
            try await type()
            if action == "filter" {
              keyboard.expandCandidatesButton.sendActions(for: .primaryActionTriggered)
              keyboard.view.layoutIfNeeded()
              keyboard.candidatePanel?.layoutIfNeeded()
            }
            if stale {
              doc.documentIdentifier = UUID()
              doc.text = "乙"
            }
            let expectedDoc = doc.text
            switch action {
            case "choose":
              keyboard.chooseVisibleNineKeySpelling(at: 0)
            case "browse":
              XCTAssertEqual(keyboard.browseVisibleNineKeySpelling(at: 0), !stale)
            default:
              let panel = try XCTUnwrap(keyboard.candidatePanel)
              let button = try XCTUnwrap(descendants(panel).first {
                $0.accessibilityIdentifier == "candidatePanelSingleToggle" && !$0.isHidden
              } as? UIButton)
              button.sendActions(for: .primaryActionTriggered)
            }
            XCTAssertEqual(doc.text, expectedDoc, action)
            XCTAssertTrue(doc.insertionTimes.isEmpty)
            if stale {
              XCTAssertFalse(keyboard.hasComposition, action)
              XCTAssertTrue(keyboard.currentNineKeyEditingText.isEmpty)
              XCTAssertTrue(keyboard.currentNineKeySpellings.isEmpty)
              XCTAssertFalse(keyboard.currentNineKeySingleCharacter)
              if action == "filter" {
                XCTAssertNil(keyboard.candidatePanel, "old options must not cover the new editor")
              }
              try await type()
              XCTAssertEqual(keyboard.currentNineKeyEditingText, "64426")
              if action == "filter" {
                keyboard.expandCandidatesButton.sendActions(for: .primaryActionTriggered)
                keyboard.view.layoutIfNeeded()
                let panel = try XCTUnwrap(keyboard.candidatePanel)
                let button = try XCTUnwrap(descendants(panel).first {
                  $0.accessibilityIdentifier == "candidatePanelSingleToggle" && !$0.isHidden
                } as? UIButton)
                button.sendActions(for: .primaryActionTriggered)
                XCTAssertTrue(keyboard.currentNineKeySingleCharacter, "the new editor can still filter explicitly")
                XCTAssertEqual(doc.text, expectedDoc)
              }
            } else {
              XCTAssertTrue(keyboard.hasComposition)
              if action == "filter" { XCTAssertTrue(keyboard.currentNineKeySingleCharacter) }
              let state = [keyboard.currentNineKeyEditingText, keyboard.currentNineKeyPreedit,
                           keyboard.lastChosenNineKeySpelling?.spelling ?? "",
                           String(keyboard.currentNineKeySingleCharacter)] + keyboard.visibleCandidates
              if let before = sameResult[action] { XCTAssertEqual(state, before, action) }
              else { sameResult[action] = state }
            }
          }
        }
      }
    }
  }

  func testNineKeyGlideStartsAndDeliversOnlyInItsOriginalEditor() async throws {
    let previous = InputSchemePreference.scheme
    let key = TouchKeyLayoutStyle.nineKeyDocumentKey
    let stored = MetasequoiaInputSessionBridge.loadSharedPreferences()?[key]
    let mirror = TouchKeyLayoutStyle.mirrored
    defer {
      InputSchemePreference.scheme = previous
      _ = MetasequoiaInputSessionBridge.updateSharedPreferences { $0[key] = stored }
      TouchKeyLayoutStyle.mirrored = mirror
    }
    let doc = BoundaryDocument()
    try attachBoundaryDocument(doc)
    var runtimeFirstSlips = [[String:Any]]()
    for style: TouchNineKeyStyle in [.standard, .iosNative] {
      XCTAssertTrue(MetasequoiaInputSessionBridge.updateSharedPreferences { $0[key] = style.rawValue })
      TouchKeyLayoutStyle.mirrored = TouchKeyLayoutStyle(nineKey: style)
      func run(_ mode: String) async throws -> (String, [String]) {
        doc.documentIdentifier = UUID()
        doc.text = mode == "typed in another editor" ? "甲" : "乙"
        doc.textContentType = nil
        doc.isSecureTextEntry = false
        doc.insertionTimes.removeAll(keepingCapacity: true)
        // 仅新建控制器仍共用 App Group 配置；此处从预热母版克隆独立隔离目录并立即注册清理，
        // 既避免跨轮次串扰，又避免 32 次循环重复触发 76.5 MB 词库全量拷贝与 `tmp/` 泄漏。
        let state = try MSIMETestState.makeSeededState(in: self, prefix: "nine-key-glide-fixture")
        defer { try? FileManager.default.removeItem(at: state) }
        XCTAssertTrue(MetasequoiaInputSessionBridge.updateSharedPreferences(stateRoot: state) {
          $0[key] = style.rawValue
          $0["learning"] = false
        })
        InputSchemePreference.scheme = .nineKey
        let keyboard = KeyboardViewController()
        keyboard.session = MetasequoiaInputSessionBridge(stateRoot: state, startsSuspended: true)
        keyboard.sessionPrepared = true
        keyboard.loadViewIfNeeded()
        keyboard.view.frame = CGRect(x: 0, y: 0, width: 390, height: KeyboardViewController.defaultKeyboardHeight)
        keyboard.viewWillAppear(false)
        keyboard.view.layoutIfNeeded()
        defer {
          keyboard.viewWillDisappear(false)
          keyboard.viewDidDisappear(false)
        }
        if !keyboard.isChineseMode { keyboard.toggleInputMode(rememberChoice: false) }
        try keyboard.session.resumeDictionarySession()
        _ = keyboard.session.setLearningEnabled(false)
        _ = keyboard.session.setPrivateSession(true)
        keyboard.asynchronousInputEnabled = true
        keyboard.glideTypingEnabled = true
        keyboard.bilingualGlideEnabled = false
        keyboard.view.layoutIfNeeded()
        keyboard.textDidChange(nil)
        XCTAssertEqual(keyboard.activeKeyLayoutStyle.nineKey, style)
        XCTAssertTrue(keyboard.nineKeyGlideArmed)
        let frames = keyboard.currentNineKeyGlideFrames()
        XCTAssertTrue(GlideTyping.isNineKeyFrames(frames))
        let points = try [9,6].map { digit -> CGPoint in
          let index = try XCTUnwrap(GlideTyping.nineKeyRepresentativeIndex(forDigit: digit))
          return CGPoint(x: frames[index].midX, y: frames[index].midY)
        }
        let stepCount = max(2, Int((hypot(points[1].x-points[0].x, points[1].y-points[0].y)/7).rounded(.up)))
        let stroke = (0...stepCount).map { step -> GlideTyping.Sample in
          let t = CGFloat(step)/CGFloat(stepCount)
          return .init(x: points[0].x+(points[1].x-points[0].x)*t,
                       y: points[0].y+(points[1].y-points[0].y)*t, milliseconds: Double(step)*10)
        }
        if mode == "typed in another editor" || mode == "typed in same editor" {
          for digit in "64" {
            try XCTUnwrap(keyboard.nineKeyTapDigitButton(for: String(digit))).sendActions(for: .primaryActionTriggered)
          }
          try await waitForNineKeyRefresh(keyboard)
          XCTAssertEqual(keyboard.currentNineKeyEditingText, "64")
          if mode == "typed in another editor" {
            doc.documentIdentifier = UUID()
            doc.text = "乙"
          }
        }
        keyboard.typeGlide(stroke, frames: frames)
        if mode == "late new editor" {
          doc.documentIdentifier = UUID()
          doc.text = "丙"
        } else if mode == "late OTP" {
          doc.textContentType = .oneTimeCode
        }
        let delivered = expectation(description: "nine-key glide worker and main delivery drained")
        MSIMEInputThread.shared.async { DispatchQueue.main.async { delivered.fulfill() } }
        await fulfillment(of:[delivered],timeout:10)
        XCTAssertEqual(doc.text, mode == "late new editor" ? "丙" : "乙", mode)
        XCTAssertTrue(doc.insertionTimes.isEmpty, mode)
        let shouldBeEmpty = mode == "late new editor" || mode == "late OTP"
        XCTAssertEqual(keyboard.hasComposition, !shouldBeEmpty, mode)
        XCTAssertEqual(keyboard.visibleCandidates.isEmpty, shouldBeEmpty, mode)
        let result = (keyboard.currentNineKeyEditingText, keyboard.visibleCandidates)
        if mode == "typed in another editor" {
          let first = try XCTUnwrap(result.1.first)
          try XCTUnwrap(keyboard.candidateStrip.buttons.first).sendActions(for: .primaryActionTriggered)
          XCTAssertEqual(doc.text, "乙" + first)
          XCTAssertEqual(doc.insertionTimes.count, 1)
        }
        return result
      }

      let firstRun = try await run("plain slide")
      runtimeFirstSlips.append(["layout":style.rawValue, "preedit":firstRun.0, "words":firstRun.1])
      var reference: (String,[String])?
      var mixedSame: (String,[String])?
      for trial in 0..<3 {
        // Each run is a new keyboard and uses the same destination text. 组字状态、候选数量和完整顺序都比较。
        let fresh = try await run("plain slide")
        if let r = reference {
          XCTAssertEqual(fresh.0, r.0, "clean same-editor spelling")
          XCTAssertEqual(fresh.1, r.1, "clean same-editor full order style=\(style) trial=\(trial)")
        } else { reference = fresh }
        let same = try await run("typed in same editor")
        if let r = mixedSame {
          XCTAssertEqual(same.0, r.0, "same-editor mixed spelling")
          XCTAssertEqual(same.1, r.1, "same-editor mixed full order")
        } else { mixedSame = same }
        _ = try await run("late new editor")
        _ = try await run("late OTP")
        let switched = try await run("typed in another editor")
        XCTAssertEqual(switched.0, fresh.0, "fresh editor must not inherit the old digits")
        XCTAssertEqual(switched.1, fresh.1, "fresh editor full candidate order")
      }
    }
    let firstRecord = XCTAttachment(data: try JSONSerialization.data(withJSONObject: runtimeFirstSlips),
      uniformTypeIdentifier: "public.json")
    firstRecord.name = "nine-key-first-glide-before-warm-checks.json"
    firstRecord.lifetime = .keepAlways
    add(firstRecord)
  }

  func testNineKeyPhysicalGlideCancelsIfEditorChangesBeforeLiftoff() async throws {
    let previous = InputSchemePreference.scheme
    let key = TouchKeyLayoutStyle.nineKeyDocumentKey
    let stored = MetasequoiaInputSessionBridge.loadSharedPreferences()?[key]
    let mirror = TouchKeyLayoutStyle.mirrored
    defer {
      InputSchemePreference.scheme = previous
      _ = MetasequoiaInputSessionBridge.updateSharedPreferences { $0[key] = stored }
      TouchKeyLayoutStyle.mirrored = mirror
    }
    let doc = BoundaryDocument()
    try attachBoundaryDocument(doc)
    for style: TouchNineKeyStyle in [.standard, .iosNative] {
      XCTAssertTrue(MetasequoiaInputSessionBridge.updateSharedPreferences { $0[key] = style.rawValue })
      TouchKeyLayoutStyle.mirrored = TouchKeyLayoutStyle(nineKey: style)
      func run(_ mode: String) async throws {
        doc.documentIdentifier = UUID()
        doc.text = "乙"
        doc.textContentType = nil
        doc.hidesDocumentIdentifier = false
        doc.isSecureTextEntry = false
        doc.insertionTimes.removeAll(keepingCapacity: true)
        // 仅新建控制器仍共用 App Group 配置；此处从预热母版克隆独立隔离目录并立即注册清理，
        // 既避免跨轮次串扰，又避免 32 次循环重复触发 76.5 MB 词库全量拷贝与 `tmp/` 泄漏。
        let state = try MSIMETestState.makeSeededState(in: self, prefix: "nine-key-glide-fixture")
        defer { try? FileManager.default.removeItem(at: state) }
        XCTAssertTrue(MetasequoiaInputSessionBridge.updateSharedPreferences(stateRoot: state) {
          $0[key] = style.rawValue
          $0["learning"] = false
        })
        InputSchemePreference.scheme = .nineKey
        let keyboard = KeyboardViewController()
        keyboard.session = MetasequoiaInputSessionBridge(stateRoot: state, startsSuspended: true)
        keyboard.sessionPrepared = true
        keyboard.loadViewIfNeeded()
        keyboard.view.frame = CGRect(x: 0, y: 0, width: 390, height: KeyboardViewController.defaultKeyboardHeight)
        keyboard.viewWillAppear(false)
        keyboard.view.layoutIfNeeded()
        defer {
          keyboard.viewWillDisappear(false)
          keyboard.viewDidDisappear(false)
        }
        if !keyboard.isChineseMode { keyboard.toggleInputMode(rememberChoice: false) }
        try keyboard.session.resumeDictionarySession()
        _ = keyboard.session.setLearningEnabled(false)
        _ = keyboard.session.setPrivateSession(true)
        keyboard.asynchronousInputEnabled = true
        keyboard.glideTypingEnabled = true
        keyboard.bilingualGlideEnabled = false
        keyboard.view.layoutIfNeeded()
        keyboard.textDidChange(nil)
        XCTAssertEqual(keyboard.activeKeyLayoutStyle.nineKey, style)
        XCTAssertTrue(keyboard.nineKeyGlideArmed)
        let frames = keyboard.currentNineKeyGlideFrames()
        XCTAssertTrue(GlideTyping.isNineKeyFrames(frames))
        let points = try [9,6].map { digit -> CGPoint in
          let index = try XCTUnwrap(GlideTyping.nineKeyRepresentativeIndex(forDigit: digit))
          return CGPoint(x: frames[index].midX, y: frames[index].midY)
        }
        let stepCount = max(2, Int((hypot(points[1].x-points[0].x, points[1].y-points[0].y)/7).rounded(.up)))
        let stroke = (0...stepCount).map { step -> GlideTyping.Sample in
          let t = CGFloat(step)/CGFloat(stepCount)
          return .init(x: points[0].x+(points[1].x-points[0].x)*t,
                       y: points[0].y+(points[1].y-points[0].y)*t, milliseconds: Double(step)*10)
        }
        if mode == "existing digits" {
          for digit in "64" {
            try XCTUnwrap(keyboard.nineKeyTapDigitButton(for: String(digit))).sendActions(for: .primaryActionTriggered)
          }
          try await waitForNineKeyRefresh(keyboard)
          XCTAssertEqual(keyboard.currentNineKeyEditingText, "64")
        }
        keyboard.glideGesture.onBegan()
        XCTAssertTrue(keyboard.glideActive)
        if mode == "new editor before lift" || mode == "existing digits" {
          doc.documentIdentifier = UUID()
          doc.text = "丙"
        } else if mode == "OTP before lift" {
          doc.textContentType = .oneTimeCode
        } else if mode == "identity lost" {
          doc.hidesDocumentIdentifier = true
        }
        let before = doc.text
        func drain() async {
          let delivered = expectation(description: "background glide and delivery finished")
          MSIMEInputThread.shared.async { DispatchQueue.main.async { delivered.fulfill() } }
          await fulfillment(of: [delivered], timeout: 10)
        }
        keyboard.glideGesture.onEnded(stroke, frames)
        await drain()
        XCTAssertEqual(doc.text, before)
        XCTAssertTrue(doc.insertionTimes.isEmpty)
        let shouldBeEmpty = mode != "same"
        XCTAssertEqual(keyboard.hasComposition, !shouldBeEmpty, mode)
        XCTAssertEqual(keyboard.visibleCandidates.isEmpty, shouldBeEmpty, mode)
        XCTAssertFalse(keyboard.glideActive)
        if shouldBeEmpty && mode == "new editor before lift" {
          keyboard.glideGesture.onBegan()
          keyboard.glideGesture.onEnded(stroke, frames)
          await drain()
          let first = try XCTUnwrap(keyboard.visibleCandidates.first)
          try XCTUnwrap(keyboard.candidateStrip.buttons.first).sendActions(for: .primaryActionTriggered)
          XCTAssertEqual(doc.text, "丙" + first)
          XCTAssertEqual(doc.insertionTimes.count, 1)
        }
      }

      for _ in 0..<2 {
        for mode in ["same", "new editor before lift", "existing digits", "OTP before lift", "identity lost"] {
          try await run(mode)
        }
      }
    }
  }

  func testNineKeyGlideLivePreviewNeverCrossesTheEditorWhileFingerIsDown() async throws {
    let previous = InputSchemePreference.scheme
    let layoutKey = TouchKeyLayoutStyle.nineKeyDocumentKey
    let stored = MetasequoiaInputSessionBridge.loadSharedPreferences()?[layoutKey]
    let mirrored = TouchKeyLayoutStyle.mirrored
    defer {
      InputSchemePreference.scheme = previous
      _ = MetasequoiaInputSessionBridge.updateSharedPreferences { $0[layoutKey] = stored }
      TouchKeyLayoutStyle.mirrored = mirrored
    }
    let doc = BoundaryDocument()
    try attachBoundaryDocument(doc)
    for style: TouchNineKeyStyle in [.standard, .iosNative] {
      XCTAssertTrue(MetasequoiaInputSessionBridge.updateSharedPreferences { $0[layoutKey] = style.rawValue })
      TouchKeyLayoutStyle.mirrored = TouchKeyLayoutStyle(nineKey: style)
      let controller = self.controller(.nineKey)
      defer { controller.viewWillDisappear(false); controller.viewDidDisappear(false) }
      if !controller.isChineseMode { controller.toggleInputMode(rememberChoice: false) }
      try controller.session.resumeDictionarySession()
      _ = controller.session.setLearningEnabled(false)
      _ = controller.session.setPrivateSession(true)
      controller.asynchronousInputEnabled = true
      controller.glideTypingEnabled = true
      controller.bilingualGlideEnabled = false
      controller.view.layoutIfNeeded()
      XCTAssertEqual(controller.activeKeyLayoutStyle.nineKey, style)
      let frames = controller.currentNineKeyGlideFrames()
      let pts = try [9, 6].map { d -> CGPoint in
        let idx = try XCTUnwrap(GlideTyping.nineKeyRepresentativeIndex(forDigit: d))
        return CGPoint(x: frames[idx].midX, y: frames[idx].midY)
      }
      let steps = max(5, Int((hypot(pts[1].x-pts[0].x, pts[1].y-pts[0].y)/6).rounded(.up)))
      let samples = (0...steps).map { i -> GlideTyping.Sample in
        let t = CGFloat(i)/CGFloat(steps)
        return .init(x: pts[0].x+(pts[1].x-pts[0].x)*t, y: pts[0].y+(pts[1].y-pts[0].y)*t,
                     milliseconds: Double(i)*10)
      }
      func drain() async {
        let ready = expectation(description: "preview operation and main delivery drained")
        MSIMEInputThread.shared.async { DispatchQueue.main.async { ready.fulfill() } }
        await fulfillment(of: [ready], timeout: 10)
      }
      func reset() {
        controller.glideGesture.onCancelled()
        doc.documentIdentifier = UUID()
        doc.text = "乙"
        doc.isSecureTextEntry = false
        doc.textContentType = nil
        doc.hidesDocumentIdentifier = false
        doc.insertionTimes.removeAll(keepingCapacity: true)
        controller.textDidChange(nil)
      }
      for scenario in ["same", "switch before query", "switch while waiting", "OTP while waiting",
                       "identity lost while waiting", "focus callback after preview", "OTP callback after preview",
                       "starts in credentials", "starts without identity"] {
        reset()
        if scenario == "starts in credentials" { doc.textContentType = .oneTimeCode }
        if scenario == "starts without identity" { doc.hidesDocumentIdentifier = true }
        controller.glideGesture.onBegan()
        XCTAssertTrue(controller.glideActive)
        XCTAssertTrue(controller.glideLivePreviewCanQuerySession)
        if scenario.hasPrefix("starts") {
          doc.textContentType = nil
          doc.hidesDocumentIdentifier = false
        }
        if scenario == "switch before query" {
          doc.documentIdentifier = UUID()
          doc.text = "丙"
        }
        controller.scheduleGlideLivePreview(samples: samples, frames: frames)
        if scenario == "switch while waiting" {
          doc.documentIdentifier = UUID()
          doc.text = "丙"
        } else if scenario == "OTP while waiting" {
          doc.textContentType = .oneTimeCode
        } else if scenario == "identity lost while waiting" {
          doc.hidesDocumentIdentifier = true
        }
        await drain()

        let shown = controller.activeGlidePreviewWords
        if scenario == "same" || scenario.hasSuffix("callback after preview") {
          XCTAssertFalse(shown.isEmpty, scenario)
          if scenario == "focus callback after preview" { doc.documentIdentifier = UUID(); doc.text = "丙" }
          if scenario == "OTP callback after preview" { doc.textContentType = .oneTimeCode }
          controller.textDidChange(nil)
          XCTAssertEqual(controller.activeGlidePreviewWords, scenario == "same" ? shown : [], scenario)
        } else {
          XCTAssertTrue(shown.isEmpty, scenario)
        }
        XCTAssertEqual(doc.text, scenario.hasPrefix("switch") || scenario == "focus callback after preview" ? "丙" : "乙",
                       scenario)
        XCTAssertTrue(doc.insertionTimes.isEmpty, scenario)
        XCTAssertFalse(controller.hasComposition, "preview never creates composition")
      }
    }
  }

  func testNineKeyLanguageButtonsNeverCommitAnotherEditorsComposition() async throws {
    let previous = InputSchemePreference.scheme
    let layoutKey = TouchKeyLayoutStyle.nineKeyDocumentKey
    let stored = MetasequoiaInputSessionBridge.loadSharedPreferences()?[layoutKey]
    let mirrored = TouchKeyLayoutStyle.mirrored
    let defaults = ImeModeMemoryPreference.defaults
    let lastMode = defaults.object(forKey: ImeModeMemoryPreference.lastChineseKey)
    defer {
      InputSchemePreference.scheme = previous
      _ = MetasequoiaInputSessionBridge.updateSharedPreferences { $0[layoutKey] = stored }
      TouchKeyLayoutStyle.mirrored = mirrored
      defaults.set(lastMode, forKey: ImeModeMemoryPreference.lastChineseKey)
    }
    let doc = BoundaryDocument()
    try attachBoundaryDocument(doc)
    for style: TouchNineKeyStyle in [.standard, .iosNative] {
      XCTAssertTrue(MetasequoiaInputSessionBridge.updateSharedPreferences { $0[layoutKey] = style.rawValue })
      TouchKeyLayoutStyle.mirrored = TouchKeyLayoutStyle(nineKey: style)
      let keyboard = self.controller(.nineKey)
      defer { keyboard.viewWillDisappear(false); keyboard.viewDidDisappear(false) }
      try keyboard.session.resumeDictionarySession()
      _ = keyboard.session.setLearningEnabled(false)
      _ = keyboard.session.setPrivateSession(true)
      keyboard.asynchronousInputEnabled = true
      XCTAssertEqual(keyboard.activeKeyLayoutStyle.nineKey, style)

      func reset() {
        doc.documentIdentifier = UUID()
        doc.text = "乙"
        doc.textContentType = nil
        doc.hidesDocumentIdentifier = false
        doc.insertionTimes.removeAll(keepingCapacity: true)
        keyboard.ownEditEcho.reset()
        keyboard.textDidChange(nil)
        if !keyboard.isChineseMode { keyboard.toggleInputMode(rememberChoice: false) }
        keyboard.view.layoutIfNeeded()
      }
      for route in ["language button", "globe boundary"] {
        for ready in [false, true] {
          for scenario in ["same", "new editor", "OTP", "unknown"] {
            reset()
            for digit in "64426" {
              try XCTUnwrap(keyboard.nineKeyTapDigitButton(for: String(digit))).sendActions(for: .primaryActionTriggered)
            }
            if ready {
              try await waitForNineKeyRefresh(keyboard)
              XCTAssertEqual(keyboard.visibleCandidates.first, "你好")
            }
            if scenario == "new editor" { doc.documentIdentifier = UUID() }
            if scenario == "OTP" { doc.textContentType = .oneTimeCode }
            if scenario == "unknown" { doc.hidesDocumentIdentifier = true }
            if route == "language button" {
              let id = style == .iosNative ? "iosNativeNineKeyABC" : "bottomLanguageKey"
              let key = try XCTUnwrap(descendants(keyboard.view).first { $0.accessibilityIdentifier == id } as? UIButton)
              XCTAssertTrue(sequence(first: key as UIView, next: \.superview).allSatisfy { !$0.isHidden })
              key.sendActions(for: .primaryActionTriggered)
              XCTAssertFalse(keyboard.isChineseMode, "the deliberate mode change still runs")
            } else {
              keyboard.finishCompositionAtModeSwitch()
              XCTAssertTrue(keyboard.isChineseMode, "the globe request passes off to iOS")
            }
            let context = "\(style.rawValue) \(route) \(scenario) ready=\(ready)"
            if scenario == "same" {
              XCTAssertEqual(doc.text, "乙你好", context)
              XCTAssertEqual(doc.insertionTimes.count, 1, context)
            } else {
              XCTAssertEqual(doc.text, "乙", context)
              XCTAssertTrue(doc.insertionTimes.isEmpty, context)
            }
            XCTAssertFalse(keyboard.hasComposition, context)
          }
        }
      }
    }
  }

  func testBackspaceHoldAndReleaseStayWithTheOriginalEditor() throws {
    let saved = InputSchemePreference.scheme
    defer { InputSchemePreference.scheme = saved }
    let doc = BoundaryDocument()
    try attachBoundaryDocument(doc)
    let keyboard = controller(.nineKey)
    defer { keyboard.viewWillDisappear(false); keyboard.viewDidDisappear(false) }
    if keyboard.isChineseMode { keyboard.toggleInputMode(rememberChoice: false) }
    try keyboard.session.resumeDictionarySession()
    XCTAssertFalse(keyboard.isChineseMode)
    let delete = keyboard.makeDeleteKey()
    func reset() {
      keyboard.cancelBackspacePress()
      doc.documentIdentifier = UUID()
      doc.hidesDocumentIdentifier = false
      doc.text = "some world"
      doc.isSecureTextEntry = false
      doc.textContentType = nil
      doc.selectedText = nil
      doc.readsBeforeCursor = 0
    }
    for _ in 0..<2 {

      reset()
      delete.sendActions(for: .touchUpInside)
      XCTAssertEqual(doc.text, "some worl", "a direct accessibility-style activation still works")

      reset()
      delete.sendActions(for: .touchDown)
      delete.sendActions(for: .touchUpInside)
      XCTAssertEqual(doc.text, "some worl", "a short physical tap deletes once")

      reset()
      delete.sendActions(for: .touchDown)
      try XCTUnwrap(keyboard.backspaceRepeatTimer).fire()
      XCTAssertEqual(doc.text, "some worl", "a same-editor hold really deletes")
      delete.sendActions(for: .touchUpInside)
      XCTAssertEqual(doc.text, "some worl", "release must not duplicate the repeat")

      reset()
      delete.sendActions(for: .touchDown)
      doc.documentIdentifier = UUID()
      doc.text = "other editor"
      delete.sendActions(for: .touchUpInside)
      XCTAssertEqual(doc.text, "other editor")

      reset()
      let original = doc.documentIdentifier
      delete.sendActions(for: .touchDown)
      let timer = try XCTUnwrap(keyboard.backspaceRepeatTimer)
      doc.documentIdentifier = UUID()
      doc.text = "other editor"
      timer.fire()
      XCTAssertEqual(doc.text, "other editor")
      XCTAssertNil(keyboard.backspaceRepeatTimer)
      doc.documentIdentifier = original
      doc.text = "some world"
      delete.sendActions(for: .touchUpInside)
      XCTAssertEqual(doc.text, "some world", "returning before release cannot reactivate the initial hold")

      reset()
      delete.sendActions(for: .touchDown)
      doc.textContentType = .oneTimeCode
      try XCTUnwrap(keyboard.backspaceRepeatTimer).fire()
      delete.sendActions(for: .touchUpInside)
      XCTAssertEqual(doc.text, "some world")
      XCTAssertEqual(doc.readsBeforeCursor, 0)

      reset()
      doc.hidesDocumentIdentifier = true
      delete.sendActions(for: .touchDown)
      try XCTUnwrap(keyboard.backspaceRepeatTimer).fire()
      XCTAssertEqual(doc.text, "some world", "unknown identity may not repeat")
      delete.sendActions(for: .touchUpInside)
      XCTAssertEqual(doc.text, "some worl", "unknown identity retains a single explicit key-up")

      reset()
      delete.sendActions(for: .touchDown)
      let expiredTimer = try XCTUnwrap(keyboard.backspaceRepeatTimer)
      delete.sendActions(for: .touchCancel)
      delete.sendActions(for: .touchDown)
      keyboard.repeatBackspace(expiredTimer)
      XCTAssertEqual(doc.text, "some world", "an old callback cannot replace the new timer")
      try XCTUnwrap(keyboard.backspaceRepeatTimer).fire()
      delete.sendActions(for: .touchUpInside)
      XCTAssertEqual(doc.text, "some worl")

      for secure in [false, true] {
        reset()
        doc.isSecureTextEntry = secure
        delete.sendActions(for: .touchDown)
        keyboard.backspaceRepeatSteps = BackspaceRepeatPolicy.wordDeleteAfterSteps - 1
        try XCTUnwrap(keyboard.backspaceRepeatTimer).fire()
        delete.sendActions(for: .touchUpInside)
        XCTAssertEqual(doc.text, secure ? "some worl" : "some ", "word repeat works only in ordinary English")
        if secure { XCTAssertEqual(doc.readsBeforeCursor, 0) }
      }
    }

    reset()
    keyboard.toggleInputMode(rememberChoice: false)
    XCTAssertTrue(keyboard.isChineseMode)
    for digit in "64426" {
      try XCTUnwrap(keyboard.nineKeyTapDigitButton(for: String(digit))).sendActions(for: .primaryActionTriggered)
    }
    XCTAssertTrue(keyboard.hasComposition)
    XCTAssertEqual(keyboard.visibleCandidates.first, "你好")
    delete.sendActions(for: .touchDown)
    try XCTUnwrap(keyboard.backspaceRepeatTimer).fire()
    XCTAssertFalse(keyboard.hasComposition)
    delete.sendActions(for: .touchUpInside)
    XCTAssertEqual(doc.text, "some world", "nine-key hold clears only its composition")
  }

  func testEnglishSpaceAndPunctuationCheckTrackingBeforeReadingContext() throws {
    let saved = InputSchemePreference.scheme
    defer { InputSchemePreference.scheme = saved }
    let doc = BoundaryDocument()
    try attachBoundaryDocument(doc)
    let keyboard = controller(.nineKey)
    defer { keyboard.viewWillDisappear(false); keyboard.viewDidDisappear(false) }
    try keyboard.session.resumeDictionarySession()
    if keyboard.isChineseMode { keyboard.toggleInputMode(rememberChoice: false) }
    XCTAssertTrue(keyboard.englishCorrectionsEnabled)
    keyboard.englishTypingAssist.markAutocorrectSuppressed("world")
    let cases = [
      ("fresh space", "hello world", " ", "hello world ", 2),
      ("expired space", "hello world ", " ", "hello world  ", 1),
      ("other editor space", "hello world ", " ", "hello world  ", 1),
      ("recent space", "hello world ", " ", "hello world. ", 1),
      ("bad suffix space", "hello world. ", " ", "hello world.  ", 2),
      ("no auto-space", "hello world ", ".", "hello world .", 1),
      ("other editor punctuation", "hello world ", ".", "hello world .", 1),
      ("unsupported punctuation", "hello world ", "@", "hello world @", 0),
      ("active punctuation", "hello world ", ".", "hello world.", 2),
      ("OTP space", "hello world ", " ", "hello world  ", 0),
      ("password punctuation", "hello world ", ".", "hello world .", 0)
    ]
    for _ in 0..<2 {
      for (name, from, key, want, reads) in cases {
        doc.documentIdentifier = UUID()
        doc.hidesDocumentIdentifier = false
        doc.text = from
        doc.selectedText = nil
        doc.isSecureTextEntry = name == "password punctuation"
        doc.textContentType = name == "OTP space" ? .oneTimeCode : nil
        doc.keyboardType = .default
        doc.readsBeforeCursor = 0
        doc.beforeReadsAtFirstInsert = nil
        doc.beforeReadsAtFirstDelete = nil
        keyboard.englishTypingAssist.clearAll()
        let now = ProcessInfo.processInfo.systemUptime
        switch name {
        case "expired space":
          keyboard.englishTypingAssist.recordSingleSpace(now: now - 2, document: doc.documentIdentifier, autoInserted: false)
        case "other editor space":
          keyboard.englishTypingAssist.recordSingleSpace(now: now, document: UUID(), autoInserted: false)
        case "recent space", "bad suffix space", "OTP space":
          keyboard.englishTypingAssist.recordSingleSpace(now: now, document: doc.documentIdentifier, autoInserted: false)
        case "other editor punctuation":
          keyboard.englishTypingAssist.recordSingleSpace(now: now, document: UUID(), autoInserted: true)
        case "unsupported punctuation", "active punctuation", "password punctuation":
          keyboard.englishTypingAssist.recordSingleSpace(now: now, document: doc.documentIdentifier, autoInserted: true)
        default: break
        }
        if key == " " { keyboard.handleSpace() }
        else { keyboard.handleSymbol(key) }
        XCTAssertEqual(doc.text, want, name)
        let observed = try XCTUnwrap(doc.beforeReadsAtFirstDelete ?? doc.beforeReadsAtFirstInsert, name)
        XCTAssertEqual(observed, reads, name)
        if name == "recent space" {
          keyboard.handleBackspace()
          XCTAssertEqual(doc.text, from, "double space remains undoable")
        }
      }
    }
  }

  func testNineKeyLearningUndoReadsContextOnlyWithAnActiveMatchingRecord() throws {
    let previousScheme = InputSchemePreference.scheme
    let layoutKey = TouchKeyLayoutStyle.nineKeyDocumentKey
    let previousLayout = MetasequoiaInputSessionBridge.loadSharedPreferences()?[layoutKey]
    let previousMirror = TouchKeyLayoutStyle.mirrored
    defer {
      InputSchemePreference.scheme = previousScheme
      _ = MetasequoiaInputSessionBridge.updateSharedPreferences { $0[layoutKey] = previousLayout }
      TouchKeyLayoutStyle.mirrored = previousMirror
    }
    let doc = BoundaryDocument()
    try attachBoundaryDocument(doc)
    let names = ["none", "different editor", "expired", "moved caret", "marked suffix", "valid",
                 "password", "OTP", "incognito"]
    for style: TouchNineKeyStyle in [.standard, .iosNative] {
      XCTAssertTrue(MetasequoiaInputSessionBridge.updateSharedPreferences { $0[layoutKey] = style.rawValue })
      TouchKeyLayoutStyle.mirrored = TouchKeyLayoutStyle(nineKey: style)
      let keyboard = controller(.nineKey)
      defer { keyboard.viewWillDisappear(false); keyboard.viewDidDisappear(false) }
      if !keyboard.isChineseMode { keyboard.toggleInputMode(rememberChoice: false) }
      try keyboard.session.resumeDictionarySession()
      XCTAssertEqual(keyboard.activeKeyLayoutStyle.nineKey, style)
      keyboard.asynchronousInputEnabled = false
      _ = keyboard.session.setLearningEnabled(false)
      _ = keyboard.session.setPrivateSession(true)

      for _ in 0..<2 {
        for name in names {
          doc.documentIdentifier = UUID()
          doc.selectedText = nil
          doc.isSecureTextEntry = name == "password"
          doc.textContentType = name == "OTP" ? .oneTimeCode : nil
          keyboard.incognito = name == "incognito"
          doc.text = name == "marked suffix" ? "你好，" : (name == "moved caret" ? "你好其他" : "你好")
          keyboard.commitLearningUndo.clear()
          if name != "none" {
            let now = ProcessInfo.processInfo.systemUptime
            keyboard.commitLearningUndo.record(
              committedWordInDocument: "你好", trailingLiteral: name == "marked suffix" ? "，" : "",
              engineCommittedText: "你好", document: name == "different editor" ? UUID() : doc.documentIdentifier,
              now: name == "expired" ? now - 60 : now
            )
          }
          doc.readsBeforeCursor = 0
          doc.beforeReadsAtFirstDelete = nil
          keyboard.handleBackspace()
          XCTAssertEqual(doc.text, name == "marked suffix" ? "你好" : (name == "moved caret" ? "你好其" : "你"), name)
          let requiresContext = name == "moved caret" || name == "marked suffix" || name == "valid"
          XCTAssertEqual(doc.beforeReadsAtFirstDelete, requiresContext ? 1 : 0, name)
          if name == "password" || name == "OTP" {
            XCTAssertEqual(doc.readsBeforeCursor, 0, name)
          }
          if name == "incognito" {
            // Local email-suffix matching still reads once after the edit; no pre-edit learning read.
            XCTAssertEqual(doc.readsBeforeCursor, 1, name)
            XCTAssertTrue(keyboard.visibleEmailSuffixes.isEmpty)
          }
          if name == "marked suffix" {
            XCTAssertEqual(keyboard.commitLearningUndo.pending?.trailingLiteral, "")
            doc.beforeReadsAtFirstDelete = nil
            doc.readsBeforeCursor = 0
            keyboard.handleBackspace()
            XCTAssertEqual(doc.text, "你")
            XCTAssertEqual(doc.beforeReadsAtFirstDelete, 1)
          }
          XCTAssertNil(keyboard.commitLearningUndo.pending)
        }

        keyboard.incognito = false
        doc.documentIdentifier = UUID()
        doc.isSecureTextEntry = false
        doc.textContentType = nil
        doc.text = "前文"
        for digit in "64426" {
          let key = try XCTUnwrap(keyboard.nineKeyTapDigitButton(for: String(digit)))
          key.sendActions(for: .primaryActionTriggered)
        }
        XCTAssertEqual(keyboard.visibleCandidates.first, "你好")
        keyboard.handleSpace()
        XCTAssertEqual(doc.text, "前文你好")
        XCTAssertEqual(keyboard.commitLearningUndo.pending?.committedWordInDocument, "你好")
        doc.beforeReadsAtFirstDelete = nil
        doc.readsBeforeCursor = 0
        keyboard.handleBackspace()
        XCTAssertEqual(doc.text, "前文你")
        XCTAssertEqual(doc.beforeReadsAtFirstDelete, 1)
        XCTAssertNil(keyboard.commitLearningUndo.pending)
      }
    }
  }

  func testEnglishBoundarySharesReadButRechecksCurrentEditorAndSelection() throws {
    let saved = InputSchemePreference.scheme
    defer { InputSchemePreference.scheme = saved }
    let doc = BoundaryDocument()
    try attachBoundaryDocument(doc)
    let keyboard = controller(.nineKey)
    defer { keyboard.viewWillDisappear(false); keyboard.viewDidDisappear(false) }
    try keyboard.session.resumeDictionarySession()
    if keyboard.isChineseMode { keyboard.toggleInputMode(rememberChoice: false) }
    XCTAssertTrue(keyboard.englishCorrectionsEnabled)
    keyboard.englishTypingAssist.markAutocorrectSuppressed("world")
    func reset(_ text: String = "hello world") {
      doc.documentIdentifier = UUID()
      doc.hidesDocumentIdentifier = false
      doc.text = text
      doc.isSecureTextEntry = false
      doc.textContentType = nil
      doc.keyboardType = .default
      doc.selectedText = nil
      doc.readsBeforeCursor = 0
      doc.afterNextBeforeRead = nil
      doc.beforeReadsAtFirstDelete = nil
      doc.beforeReadsAtFirstInsert = nil
      keyboard.englishTypingAssist.clearAll()
    }
    for _ in 0..<2 {
      for mark in [" ", ".", ","] {
        reset()
        XCTAssertTrue(keyboard.commitEnglishBoundary(mark))
        XCTAssertEqual(doc.text, "hello world" + (mark == " " ? " " : mark + " "))
        XCTAssertEqual(doc.beforeReadsAtFirstInsert, 2, mark)
        XCTAssertNil(doc.beforeReadsAtFirstDelete)
      }

      for mode in ["unknown", "selection", "password", "OTP", "url", "empty"] {
        reset(mode == "empty" ? "hello " : "hello world")
        switch mode {
        case "unknown": doc.hidesDocumentIdentifier = true
        case "selection": doc.selectedText = "world"
        case "password": doc.isSecureTextEntry = true
        case "OTP": doc.textContentType = .oneTimeCode
        case "url": doc.keyboardType = .URL
        default: break
        }
        XCTAssertFalse(keyboard.commitEnglishBoundary("."), mode)
        XCTAssertEqual(doc.text, mode == "empty" ? "hello " : "hello world", mode)
        XCTAssertEqual(doc.readsBeforeCursor, mode == "empty" ? 1 : 0, mode)
      }

      for mode in ["new editor same word", "credentials", "selection", "different word"] {
        reset()
        let change: () -> Void = { [weak doc] in
          switch mode {
          case "new editor same word":
            doc?.documentIdentifier = UUID()
            doc?.text = "there world"
          case "credentials": doc?.textContentType = .oneTimeCode
          case "selection": doc?.selectedText = "world"
          default: doc?.text = "hello edited"
          }
        }
        doc.afterNextBeforeRead = { [weak doc] in
          // A new word appears before final read; other host traits change as the final read returns.
          if mode == "different word" { change() }
          else { doc?.afterNextBeforeRead = change }
        }
        XCTAssertFalse(keyboard.commitEnglishBoundary("."), mode)
        let current = mode == "different word" ? "hello edited" : (mode == "new editor same word" ? "there world" : "hello world")
        XCTAssertEqual(doc.text, current, mode)
        XCTAssertNil(doc.beforeReadsAtFirstInsert, mode)
      }

      // Unidentifiable editors still receive the literal key; only an automatic rewrite is blocked.
      reset()
      doc.hidesDocumentIdentifier = true
      keyboard.handleSpace()
      XCTAssertEqual(doc.text, "hello world ")
      reset()
      doc.hidesDocumentIdentifier = true
      keyboard.handleSymbol(".")
      XCTAssertEqual(doc.text, "hello world.")
    }
  }

  func testOrdinaryEnglishBackspaceReadsUndoContextOnlyForCandidateUndo() throws {
    let saved = InputSchemePreference.scheme
    defer { InputSchemePreference.scheme = saved }
    let doc = BoundaryDocument()
    try attachBoundaryDocument(doc)
    let keyboard = controller(.nineKey)
    defer { keyboard.viewWillDisappear(false); keyboard.viewDidDisappear(false) }
    try keyboard.session.resumeDictionarySession()
    if keyboard.isChineseMode { keyboard.toggleInputMode(rememberChoice: false) }
    let cases = [
      ("glide", "", 1), ("autocorrect", "thre", 1), ("period", "word ", 1),
      ("ordinary", "abc", 0), ("different field", "wor", 0), ("unavailable context", "wor", 1)
    ]
    for _ in 0..<2 {
      for (name, expected, reads) in cases {
        doc.documentIdentifier = UUID()
        doc.beforeCursorUnavailable = name == "unavailable context"
        keyboard.glideUndoTracker.clearAll()
        keyboard.englishTypingAssist.clearAll()
        switch name {
        case "glide", "different field", "unavailable context":
          doc.text = "word"
          keyboard.glideUndoTracker.markGlideDecoded()
          keyboard.glideUndoTracker.recordCommittedIfFromGlide(
            text: "word", stillComposing: false,
            document: name == "different field" ? UUID() : doc.documentIdentifier
          )
          if name == "unavailable context" {
            keyboard.englishTypingAssist.recordAutocorrectApplied(
              typedRaw: "wrd", committedWord: "word", suffix: "", document: doc.documentIdentifier
            )
          }
        case "autocorrect":
          doc.text = "there "
          keyboard.englishTypingAssist.recordAutocorrectApplied(
            typedRaw: "thre", committedWord: "there", suffix: " ", document: doc.documentIdentifier
          )
        case "period":
          doc.text = "word. "
          keyboard.englishTypingAssist.recordDoubleSpacePeriodApplied(document: doc.documentIdentifier)
        default: doc.text = "abcd"
        }
        doc.beforeReadsAtFirstDelete = nil
        doc.readsBeforeCursor = 0
        keyboard.handleBackspace()
        XCTAssertEqual(doc.text, expected, name)
        XCTAssertEqual(doc.beforeReadsAtFirstDelete, reads, name)
      }
    }

    // A delayed host change between two undo checks must not reuse the other editor's snapshot.
    doc.beforeCursorUnavailable = false
    doc.documentIdentifier = UUID()
    doc.text = "there "
    let destination = UUID()
    keyboard.glideUndoTracker.clearAll()
    keyboard.englishTypingAssist.clearAll()
    keyboard.glideUndoTracker.markGlideDecoded()
    keyboard.glideUndoTracker.recordCommittedIfFromGlide(
      text: "mismatch", stillComposing: false, document: doc.documentIdentifier
    )
    keyboard.englishTypingAssist.recordAutocorrectApplied(
      typedRaw: "thre", committedWord: "there", suffix: " ", document: destination
    )
    doc.afterNextBeforeRead = { [weak doc] in
      doc?.documentIdentifier = destination
      doc?.text = "safe "
    }
    doc.beforeReadsAtFirstDelete = nil
    doc.readsBeforeCursor = 0
    keyboard.handleBackspace()
    XCTAssertEqual(doc.documentIdentifier, destination)
    XCTAssertEqual(doc.text, "safe")
    XCTAssertEqual(doc.beforeReadsAtFirstDelete, 2)
  }

  func testEnglishGlideDoesNotDeliverOldResultsIntoCredentialFields() async throws {
    let previous=InputSchemePreference.scheme
    defer { InputSchemePreference.scheme=previous }
    let doc=BoundaryDocument()
    try attachBoundaryDocument(doc)
    let keyboard=controller(.quanpin)
    keyboard.asynchronousInputEnabled=true
    keyboard.glideTypingEnabled=true
    defer { keyboard.viewWillDisappear(false); keyboard.viewDidDisappear(false) }
    try keyboard.session.resumeDictionarySession()
    if keyboard.isChineseMode { keyboard.toggleInputMode(rememberChoice:false) }
    keyboard.view.layoutIfNeeded()
    let frames=keyboard.glideGesture.keyFrames()
    XCTAssertEqual(frames.count,26)
    XCTAssertTrue(keyboard.englishGlideArmed)
    let centers=try "hello".map { letter -> CGPoint in
      let f=frames[try XCTUnwrap(GlideTyping.letters.firstIndex(of:letter))]
      return CGPoint(x:f.midX,y:f.midY)
    }
    var stroke=[GlideTyping.Sample]()
    for (a,b) in zip(centers,centers.dropFirst()) {
      let steps=max(1, Int((hypot(b.x-a.x,b.y-a.y)/6).rounded(.up)))
      for step in 0..<steps {
        let t=CGFloat(step)/CGFloat(steps)
        stroke.append(.init(x:a.x+(b.x-a.x)*t,y:a.y+(b.y-a.y)*t,milliseconds:Double(stroke.count)*8))
      }
    }
    let end=try XCTUnwrap(centers.last)
    stroke.append(.init(x:end.x,y:end.y,milliseconds:Double(stroke.count)*8))
    func settle() async {
      let drained=expectation(description:"read-only decode and delivery finished")
      MSIMEInputThread.shared.async { DispatchQueue.main.async { drained.fulfill() } }
      await fulfillment(of:[drained],timeout:10)
    }
    let words=MetasequoiaGlidePreview(reading:"world",candidates:["world","word"])
    func prepare() {
      doc.documentIdentifier=UUID()
      doc.text=""
      doc.isSecureTextEntry=false
      doc.textContentType=nil
      doc.insertionTimes.removeAll(keepingCapacity:true)
      keyboard.letterCaseState = .lowercase
    }
    for _ in 0..<2 {
      prepare()
      keyboard.commitEnglishGlidePreview(words)
      let alternative=keyboard.candidateStrip.buttons[1]
      alternative.sendActions(for:.primaryActionTriggered)
      XCTAssertEqual(doc.text,"word")
      keyboard.handleBackspace()
      XCTAssertEqual(doc.text,"","normal Glide keeps its one-key whole-word undo")

      prepare()
      keyboard.commitEnglishGlidePreview(words)
      doc.isSecureTextEntry=true
      doc.readsBeforeCursor=0
      doc.insertionTimes.removeAll(keepingCapacity:true)
      keyboard.candidateStrip.buttons[1].sendActions(for:.primaryActionTriggered)
      XCTAssertEqual(doc.text,"world")
      XCTAssertEqual(doc.insertionTimes.count,0)
      XCTAssertEqual(doc.readsBeforeCursor,0)

      prepare()
      keyboard.typeEnglishGlide(stroke,frames:frames)
      doc.textContentType = .oneTimeCode
      doc.readsBeforeCursor = 0
      await settle()
      XCTAssertEqual(doc.readsBeforeCursor,0)
      XCTAssertEqual(doc.text,"")
      XCTAssertEqual(doc.insertionTimes.count,0)

      prepare()
      keyboard.typeEnglishGlide(stroke,frames:frames)
      await settle()
      XCTAssertEqual(doc.text.lowercased(),"hello")
      XCTAssertEqual(doc.insertionTimes.count,1)
    }
  }

  func testOfflineGlossQueueSkipsInvalidatedEpochBeforeItReads() async {
    let previous = InputSchemePreference.scheme
    defer { InputSchemePreference.scheme = previous }
    let keyboard = controller(.nineKey)
    defer { keyboard.viewWillDisappear(false); keyboard.viewDidDisappear(false) }
    let ready = DispatchSemaphore(value: 0)
    let gate = DispatchSemaphore(value: 0)
    let readEpochs = OSAllocatedUnfairLock(initialState: [UInt64]())
    keyboard.candidateGlossQueue.async { ready.signal(); gate.wait() }
    XCTAssertEqual(ready.wait(timeout: .now() + 2), .success)
    let old = keyboard.candidateGlossEpoch
    keyboard.enqueueCandidateGlossLookup(forEpoch: old) {
      readEpochs.withLock { $0.append(old) }
    }
    keyboard.candidateGlossEpoch &+= 1
    let new = keyboard.candidateGlossEpoch
    keyboard.enqueueCandidateGlossLookup(forEpoch: new) {
      readEpochs.withLock { $0.append(new) }
    }
    gate.signal()
    await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
      keyboard.candidateGlossQueue.async { continuation.resume() }
    }
    XCTAssertEqual(readEpochs.withLock { $0 }, [new])
  }

  func testNineKeyMemoryWarningDefersCacheResetUntilAnActualDocumentCommit() throws {
    let scheme = InputSchemePreference.scheme
    let gloss = CandidateGlossPreference.enabled
    defer {
      InputSchemePreference.scheme = scheme
      setCandidateGloss(gloss)
    }
    setCandidateGloss(false)
    let document = BoundaryDocument()
    try attachBoundaryDocument(document)
    let keyboard = controller(.nineKey)
    defer { keyboard.viewWillDisappear(false); keyboard.viewDidDisappear(false) }
    if !keyboard.isChineseMode { keyboard.toggleInputMode(rememberChoice: false) }
    _ = keyboard.session.setLearningEnabled(false)
    _ = keyboard.session.setPrivateSession(true)
    keyboard.asynchronousInputEnabled = false

    for digit in "64426" { keyboard.handleCharacter(String(digit)) }
    keyboard.view.layoutIfNeeded()
    let prior = try CandidatePanelSnapshot.decode(keyboard.session.allCandidates())
    let displayedWord = try XCTUnwrap(keyboard.visibleCandidates.first)
    XCTAssertFalse(prior.entries.isEmpty)

    keyboard.didReceiveMemoryWarning()
    keyboard.view.layoutIfNeeded()
    XCTAssertTrue(keyboard.engineCacheResetPending)
    XCTAssertEqual(keyboard.currentNineKeyPreedit, "64426")
    XCTAssertEqual(try CandidatePanelSnapshot.decode(keyboard.session.allCandidates()), prior)
    let candidate = try XCTUnwrap(descendants(keyboard.view).first {
      $0.accessibilityIdentifier == "candidate-1" && !$0.isHidden
    } as? UIButton)
    candidate.sendActions(for: .primaryActionTriggered)
    keyboard.view.layoutIfNeeded()
    XCTAssertEqual(document.text, "甲" + displayedWord)
    XCTAssertFalse(keyboard.hasComposition)
    XCTAssertFalse(keyboard.engineCacheResetPending, "上屏后必须补完延后的缓存回收")

    keyboard.didReceiveMemoryWarning()
    XCTAssertFalse(keyboard.engineCacheResetPending)
    document.text = "甲"
    document.documentIdentifier = UUID()
    keyboard.textDidChange(nil)
    for digit in "64426" { keyboard.handleCharacter(String(digit)) }
    keyboard.view.layoutIfNeeded()
    XCTAssertEqual(keyboard.currentNineKeyPreedit, "64426")
    XCTAssertEqual(keyboard.visibleCandidates.first, displayedWord)
    XCTAssertEqual(document.text, "甲")
  }

  func testRepeatedPanelCloseReopenReleasesOldGridAndCachedActions() async throws {
    struct ReleasedPanel {
      weak var panel: KeyboardCandidatePanelView?
      weak var chip: UIButton?
    }
    let original = InputSchemePreference.scheme
    defer { InputSchemePreference.scheme = original }
    let doc = BoundaryDocument()
    try attachBoundaryDocument(doc)
    for mounted in [false, true] {
      let keyboard = controller(.nineKey)
      if !keyboard.isChineseMode { keyboard.toggleInputMode(rememberChoice: false) }
      _ = keyboard.session.setLearningEnabled(false)
      _ = keyboard.session.setPrivateSession(true)
      keyboard.asynchronousInputEnabled = true
      keyboard.candidateTransitionStyle = .none
      let host = UIViewController()
      let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 360))
      if mounted {
        window.rootViewController = host
        host.addChild(keyboard)
        host.view.addSubview(keyboard.view)
        keyboard.didMove(toParent: host)
        window.isHidden = false
      }
      defer {
        keyboard.viewWillDisappear(false)
        keyboard.viewDidDisappear(false)
        if mounted {
          keyboard.willMove(toParent: nil)
          keyboard.view.removeFromSuperview()
          keyboard.removeFromParent()
        }
        window.isHidden = true
      }
      doc.text = "甲"
      doc.documentIdentifier = UUID()
      keyboard.textDidChange(nil)
      for digit in "64426" { keyboard.handleCharacter(String(digit)) }
      try await waitForNineKeyRefresh(keyboard)
      var old: [ReleasedPanel] = []
      var heldAccessibilityActions: [UIAccessibilityCustomAction] = []
      var aliveWhileClosing: [Int] = []
      for round in 0..<24 {
        try autoreleasepool {
          keyboard.expandCandidatesButton.sendActions(for: .primaryActionTriggered)
          keyboard.view.layoutIfNeeded()
          let panel = try XCTUnwrap(keyboard.candidatePanel, "没打开第 \(round) 次")
          panel.layoutIfNeeded()
          let chip = try XCTUnwrap(descendants(panel).first { $0.accessibilityIdentifier == "panelCandidate-1" } as? UIButton)
          old.append(.init(panel: panel, chip: chip))
          if round.isMultiple(of: 3) {
            let cached = try XCTUnwrap(chip.accessibilityCustomActions?.first)
            heldAccessibilityActions.append(cached)
          }
          keyboard.expandCandidatesButton.sendActions(for: .primaryActionTriggered)
          keyboard.view.layoutIfNeeded()
          XCTAssertNil(keyboard.candidatePanel)
        }
        aliveWhileClosing.append(old.filter { $0.panel != nil }.count)
        XCTAssertEqual(keyboard.currentNineKeyPreedit, "64426")
        XCTAssertEqual(doc.text, "甲")
      }
      // 真正挂窗时给最后一个关闭动画及 UIKit 释放足够时间，
      // 不把动画为了显示而暂存的视图误判为常驻。
      try await Task.sleep(nanoseconds: 650_000_000)
      let livePanels = old.compactMap(\.panel).count
      let liveChips = old.compactMap(\.chip).count
      // During same-turn rapid reopening UIKit can still own the most recent
      // closing animation, but earlier detached grids must not pile up.
      XCTAssertLessThanOrEqual(aliveWhileClosing.max() ?? 0, mounted ? 2 : 0)
      XCTAssertEqual(livePanels, 0)
      XCTAssertEqual(liveChips, 0)
      for action in heldAccessibilityActions {
        XCTAssertFalse(action.actionHandler?(action) ?? false)
      }
      keyboard.expandCandidatesButton.sendActions(for: .primaryActionTriggered)
      keyboard.view.layoutIfNeeded()
      let fresh = try XCTUnwrap(keyboard.candidatePanel)
      fresh.layoutIfNeeded()
      let expected = try XCTUnwrap(keyboard.candidatePanelSnapshot?.entries.first).text
      let chip = try XCTUnwrap(descendants(fresh).first { $0.accessibilityIdentifier == "panelCandidate-1" } as? UIButton)
      chip.sendActions(for: .primaryActionTriggered)
      XCTAssertEqual(doc.text, "甲" + expected)
    }
  }

  func testExpandedCandidateGlossAccessibilityActionCannotCrossFields() async throws {
    let originalScheme = InputSchemePreference.scheme
    defer { InputSchemePreference.scheme = originalScheme }
    let doc = BoundaryDocument()
    try attachBoundaryDocument(doc)
    let keyboard = controller(.nineKey)
    defer { keyboard.viewWillDisappear(false); keyboard.viewDidDisappear(false) }
    if !keyboard.isChineseMode { keyboard.toggleInputMode(rememberChoice: false) }
    _ = keyboard.session.setPrivateSession(true)
    _ = keyboard.session.setLearningEnabled(false)
    keyboard.asynchronousInputEnabled = true
    keyboard.candidateTransitionStyle = .none

    func composeAndOpen(_ digits: String) async throws -> (KeyboardCandidatePanelView, UIButton, UIAccessibilityCustomAction) {
      for digit in digits { keyboard.handleCharacter(String(digit)) }
      try await waitForNineKeyRefresh(keyboard)
      if keyboard.candidatePanel == nil { keyboard.expandCandidatesButton.sendActions(for: .primaryActionTriggered) }
      keyboard.view.layoutIfNeeded()
      let view = try XCTUnwrap(keyboard.candidatePanel)
      view.layoutIfNeeded()
      let button = try XCTUnwrap(descendants(view).first { $0.accessibilityIdentifier == "panelCandidate-1" } as? UIButton)
      let action = try XCTUnwrap(button.accessibilityCustomActions?.first { $0.name == "查看释义" })
      return (view,button,action)
    }

    let (oldPanel,oldButton,oldAction) = try await composeAndOpen("64426")
    let oldTarget = try XCTUnwrap(keyboard.candidatePanelSnapshot?.entries.first?.text)
    XCTAssertTrue(oldAction.actionHandler?(oldAction) ?? false)
    XCTAssertEqual(keyboard.glossCardTarget?.word, oldTarget, "现焦点下读屏释义本来可以正常打开")
    keyboard.closeGlossCard()

    doc.documentIdentifier = UUID()
    doc.text = "乙"
    keyboard.textDidChange(nil)
    XCTAssertTrue(keyboard.currentNineKeyPreedit.isEmpty)
    let (freshPanel,freshButton,freshAction) = try await composeAndOpen("64")
    let expected = try XCTUnwrap(keyboard.candidatePanelSnapshot?.entries.first?.text)
    XCTAssertFalse(oldPanel === freshPanel)
    XCTAssertNil(keyboard.glossCard)
    // 让旧控件活到异步回调送达，模拟仍缓存着旧无障碍动作的读屏客户端。
    let staleWasHandled = withExtendedLifetime((oldPanel, oldButton)) {
      oldAction.actionHandler?(oldAction) ?? false
    }
    print("STALE_GLOSS handled=\(staleWasHandled) opens=\(keyboard.glossCard != nil) old=\(oldTarget) fresh=\(expected)")
    XCTAssertFalse(staleWasHandled)
    XCTAssertNil(keyboard.glossCard, "旧面板回调不应在新输入框打开释义")
    keyboard.closeGlossCard()

    XCTAssertTrue(withExtendedLifetime((freshPanel, freshButton)) { freshAction.actionHandler?(freshAction) ?? false })
    XCTAssertEqual(keyboard.glossCardTarget?.word, expected)
    XCTAssertEqual(keyboard.glossCardDocument, doc.documentIdentifier)
    XCTAssertEqual(doc.text, "乙")
  }

  private func waitForNineKeyRefresh(_ keyboard: KeyboardViewController) async throws {
    let deadline = CACurrentMediaTime() + 3
    while keyboard.hasPendingAsynchronousInput && CACurrentMediaTime() < deadline {
      try await Task.sleep(nanoseconds: 1_000_000)
    }
    XCTAssertFalse(keyboard.hasPendingAsynchronousInput)
    keyboard.view.layoutIfNeeded()
  }

  private func attachBoundaryDocument(_ doc: BoundaryDocument) throws {
    let selector = #selector(getter: UIInputViewController.textDocumentProxy)
    let inherited = try XCTUnwrap(class_getInstanceMethod(UIInputViewController.self, selector))
    let original = method_getImplementation(inherited)
    let block: @convention(block) (AnyObject) -> AnyObject = { _ in doc }
    let replacement = imp_implementationWithBlock(block)
    if !class_addMethod(KeyboardViewController.self, selector, replacement, method_getTypeEncoding(inherited)) {
      method_setImplementation(try XCTUnwrap(class_getInstanceMethod(KeyboardViewController.self, selector)), replacement)
    }
    addTeardownBlock {
      if let method = class_getInstanceMethod(KeyboardViewController.self, selector) {
        method_setImplementation(method, original)
      }
      imp_removeBlock(replacement)
    }
  }

  private final class BoundaryDocument: NSObject, UITextDocumentProxy {
    var text = "甲"
    var readsBeforeCursor = 0
    var isSecureTextEntry = false
    var textContentType: UITextContentType?
    var keyboardType: UIKeyboardType = .default
    var autocorrectionType: UITextAutocorrectionType = .yes
    var beforeCursorUnavailable = false
    var afterNextBeforeRead: (() -> Void)?
    var beforeReadsAtFirstDelete: Int?
    var afterNextDelete: (() -> Void)?
    var beforeReadsAtFirstInsert: Int?
    var documentContextBeforeInput: String? {
      readsBeforeCursor += 1
      let result = beforeCursorUnavailable ? nil : text
      let didRead = afterNextBeforeRead
      afterNextBeforeRead = nil
      didRead?()
      return result
    }
    var textAfterCursor: String?
    var readsAfterCursor = 0
    var afterNextAfterRead: (() -> Void)?
    var documentContextAfterInput: String? {
      readsAfterCursor += 1
      let result = textAfterCursor
      let didRead = afterNextAfterRead
      afterNextAfterRead = nil
      didRead?()
      return result
    }
    var selectedText: String?
    var documentInputMode: UITextInputMode? { nil }
    var documentIdentifier = UUID()
    var hidesDocumentIdentifier = false
    override func responds(to selector: Selector!) -> Bool {
      if hidesDocumentIdentifier && selector == #selector(getter: UITextDocumentProxy.documentIdentifier) { return false }
      return super.responds(to: selector)
    }
    var hasText: Bool { !text.isEmpty }
    var insertionTimes: [CFTimeInterval] = []
    var afterNextInsert: (() -> Void)?
    func insertText(_ value: String) {
      if beforeReadsAtFirstInsert == nil { beforeReadsAtFirstInsert = readsBeforeCursor }
      text += value
      insertionTimes.append(CACurrentMediaTime())
      let didInsert = afterNextInsert
      afterNextInsert = nil
      didInsert?()
    }
    func deleteBackward() {
      if beforeReadsAtFirstDelete == nil { beforeReadsAtFirstDelete = readsBeforeCursor }
      if !text.isEmpty { text.removeLast() }
      let didDelete = afterNextDelete
      afterNextDelete = nil
      didDelete?()
    }
    var cursorOffsets: [Int] = []
    var afterNextCursorMove: (() -> Void)?
    func adjustTextPosition(byCharacterOffset offset: Int) {
      cursorOffsets.append(offset)
      let didMove = afterNextCursorMove
      afterNextCursorMove = nil
      didMove?()
    }
    var afterNextMark: (() -> Void)?
    var tracksUnmarkedDocuments = false
    var unmarkedDocuments: [UUID] = []
    func setMarkedText(_ markedText: String, selectedRange: NSRange) {
      let didMark = afterNextMark
      afterNextMark = nil
      didMark?()
    }
    var afterNextUnmark: (() -> Void)?
    func unmarkText() {
      if tracksUnmarkedDocuments { unmarkedDocuments.append(documentIdentifier) }
      let didUnmark = afterNextUnmark
      afterNextUnmark = nil
      didUnmark?()
    }
  }

  private func descendants(_ view: UIView) -> [UIView] {
    [view] + view.subviews.flatMap { descendants($0) }
  }

  private func key(_ label: String, in controller: KeyboardViewController) throws -> UIButton {
    try XCTUnwrap(
      descendants(controller.view).first { $0.accessibilityLabel == label } as? UIButton,
      "no key labelled \(label)")
  }

  private func report(_ label: String, _ samples: [Double]) {
    let sorted = samples.sorted()
    let at = { (q: Double) in sorted[Int((Double(sorted.count - 1) * q).rounded())] }
    let mean = samples.reduce(0, +) / Double(samples.count)
    print(String(
      format: "LATENCY %@ n=%d mean=%.2fms p50=%.2fms p95=%.2fms max=%.2fms",
      label, samples.count, mean, at(0.5), at(0.95), at(1.0)))
  }

  func testWhatOneKeystrokeCosts() throws {
    let previous = InputSchemePreference.scheme
    // Glosses ship on, and other cases in this suite turn them off into the App Group where the
    // setting survives the run. Measuring with them off measures a configuration nobody has - it
    // is how the gloss path's cost stayed invisible here for as long as it did.
    let previousGloss = CandidateGlossPreference.enabled
    defer {
      InputSchemePreference.scheme = previous
      CandidateGlossPreference.enabled = previousGloss
    }
    setCandidateGloss(true)

    // 九键按「nihao」的数字 64426 打，量的是共享引擎逐键刷新九键拼写之后的整条按键路径。
    for scheme in [ChineseInputScheme.quanpin, .nineKey] {
      let controller = self.controller(scheme)
      let labels = scheme == .nineKey
        ? ["6 MNO", "4 GHI", "4 GHI", "2 ABC", "6 MNO"]
        : ["字母 N", "字母 I", "字母 H", "字母 A", "字母 O"]
      var letters: [Double] = []
      var spaces: [Double] = []
      for _ in 0..<50 {
        for label in labels {
          let button = try key(label, in: controller)
          let started = Date()
          button.sendActions(for: .primaryActionTriggered)
          controller.view.layoutIfNeeded()
          letters.append(Date().timeIntervalSince(started) * 1000)
        }
        let space = try key("空格", in: controller)
        let started = Date()
        space.sendActions(for: .primaryActionTriggered)
        controller.view.layoutIfNeeded()
        spaces.append(Date().timeIntervalSince(started) * 1000)
      }
      report("\(scheme.rawValue)-letter", letters)
      report("\(scheme.rawValue)-space", spaces)
    }
  }
}
