import UIKit
import XCTest

/// The expanded candidate panel lists the Engine's whole answer, so its entries are named by their index in that answer rather than by a slot on the visible page.
final class CandidatePanelSelectionTests: XCTestCase {
  private var state: URL!

  override func setUp() {
    super.setUp()
    state = FileManager.default.temporaryDirectory
      .appendingPathComponent("msime-candidate-panel-\(UUID().uuidString)", isDirectory: true)
  }

  override func tearDown() {
    try? FileManager.default.removeItem(at: state)
    super.tearDown()
  }

  func testAnEntryPastTheVisiblePageCommits() throws {
    let bridge = MetasequoiaInputSessionBridge(stateRoot: state)
    _ = bridge.cancel()
    let visible = bridge.handleCharacter("y").candidates
    let (generation, entries) = try panel(bridge)
    let later = try XCTUnwrap(entries.first { $0.position >= visible.count && $0.position >= 9 },
                              "the answer for y should run past the first page")

    XCTAssertFalse(bridge.isOnCurrentPage(generation: generation, globalIndex: later.index))
    let refused = bridge.selectCandidate(generation: generation, globalIndex: later.index)
    XCTAssertNil(refused.commitText, "the page-bounded select still refuses an off-page entry")

    let selected = bridge.selectAnyCandidate(generation: generation, globalIndex: later.index)
    XCTAssertEqual(selected.commitText, later.text)
  }

  /// #9193：只选掉前面一段、组字还在时面板留着；整句上屏、组字清空或引擎拒绝时收起。
  func testPanelStaysOpenOnlyWhileASelectionLeavesComposition() {
    XCTAssertTrue(CandidatePanelSelectionPolicy.keepsOpen(handled: true, editingText: "hao"))
    XCTAssertFalse(CandidatePanelSelectionPolicy.keepsOpen(handled: true, editingText: ""), "整句上屏后收起")
    XCTAssertFalse(CandidatePanelSelectionPolicy.keepsOpen(handled: false, editingText: "hao"), "过期的一代被拒绝时不留旧面板")
  }

  /// 笔画比的是刚被选掉的那个字，部分选词后清空；没有笔画时不发请求。
  func testAPartialSelectionClearsOnlyTheStrokePrefix() {
    XCTAssertEqual(CandidatePanelSelectionPolicy.strokesAfterPartialSelection("hs"), "")
    XCTAssertNil(CandidatePanelSelectionPolicy.strokesAfterPartialSelection(""))
  }

  func testAStaleGenerationIsRefused() throws {
    let bridge = MetasequoiaInputSessionBridge(stateRoot: state)
    _ = bridge.cancel()
    _ = bridge.handleCharacter("y")
    let (generation, entries) = try panel(bridge)
    let first = try XCTUnwrap(entries.first)
    XCTAssertTrue(bridge.isOnCurrentPage(generation: generation, globalIndex: first.index))
    _ = bridge.handleCharacter("i")

    XCTAssertFalse(bridge.isOnCurrentPage(generation: generation, globalIndex: first.index))
    XCTAssertNil(bridge.selectAnyCandidate(generation: generation, globalIndex: first.index).commitText)
  }

  @MainActor
  func testPanelPressCannotSelectReplacementCandidate() throws {
    var words = ["原词"]
    var selections: [String] = []
    let panel = KeyboardCandidatePanelView(
      candidates: words, preedit: "y", showsHeader: false, display: { $0 },
      onSelect: { selections.append(words[$0]) }, onClose: {})
    let controller = UIViewController()
    controller.view = panel
    let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 240))
    window.rootViewController = controller
    window.isHidden = false
    defer { window.isHidden = true }
    panel.frame = window.bounds
    panel.layoutIfNeeded()
    let pressed = try XCTUnwrap(candidateButtons(panel).first)
    XCTAssertTrue(pressed.accessibilityLabel?.contains("原词") == true)
    pressed.sendActions(for: .touchDown)
    // Controller updates its selection snapshot before the collection's next layout.
    words = ["新词"]
    panel.reload(candidates: words, annotations: [], markers: [], keepingScrollPosition: true)
    pressed.sendActions(for: .primaryActionTriggered)
    XCTAssertTrue(selections.isEmpty, "旧手势选中了新一代候选：\(selections)")
    panel.layoutIfNeeded()
    let current = try XCTUnwrap(candidateButtons(panel).first)
    XCTAssertTrue(current.accessibilityLabel?.contains("新词") == true)
    current.sendActions(for: .touchDown)
    current.sendActions(for: .primaryActionTriggered)
    XCTAssertEqual(selections, ["新词"])
    current.sendActions(for: .touchDown)
    panel.reload(candidates: words, annotations: [], markers: [])
    current.sendActions(for: .primaryActionTriggered)
    XCTAssertEqual(selections, ["新词"], "同词换代也不能复用旧手势")
    panel.layoutIfNeeded()
    let latest = try XCTUnwrap(candidateButtons(panel).first)
    latest.sendActions(for: .primaryActionTriggered)
    XCTAssertEqual(selections, ["新词", "新词"], "无按下事件的读屏直接激活仍然选取当前候选")
    latest.sendActions(for: .touchDown)
    panel.selectionIsCurrent = { false }
    latest.sendActions(for: .primaryActionTriggered)
    XCTAssertEqual(selections.count, 2, "已关闭或换框的面板不得响应")
    panel.selectionIsCurrent = { true }
    for cancel in [UIControl.Event.touchCancel, .touchUpOutside] {
      latest.sendActions(for: .touchDown)
      latest.sendActions(for: cancel)
    }
    XCTAssertEqual(selections.count, 2)
    latest.sendActions(for: .touchDown)
    panel.updateAnnotations([KeyboardCandidateAnnotation(text: "释义", accessibilityDescription: "释义")])
    latest.sendActions(for: .primaryActionTriggered)
    XCTAssertEqual(selections.count, 3, "仅释义刷新不应吞掉点击")
  }

  @MainActor
  func testPanelGlossActionKeepsItsOriginalCandidateBinding() throws {
    var words = ["原词"]
    var opened: [String] = []
    let panel = KeyboardCandidatePanelView(
      candidates: words, preedit: "64", showsHeader: false, display: { $0 },
      onLongPress: { opened.append(words[$0]) }, onSelect: { _ in }, onClose: {})
    let host = UIViewController()
    host.view = panel
    let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 240))
    window.rootViewController = host
    window.isHidden = false
    defer { window.isHidden = true }
    panel.frame = window.bounds
    panel.layoutIfNeeded()
    let oldButton = try XCTUnwrap(candidateButtons(panel).first)
    let oldAction = try XCTUnwrap(oldButton.accessibilityCustomActions?.first)
    XCTAssertTrue(oldAction.actionHandler?(oldAction) ?? false)
    XCTAssertEqual(opened, ["原词"])

    words = ["新词"]
    panel.reload(candidates: words, annotations: [], markers: [])
    panel.layoutIfNeeded()
    let current = try XCTUnwrap(candidateButtons(panel).first)
    let currentAction = try XCTUnwrap(current.accessibilityCustomActions?.first)
    let late = withExtendedLifetime(oldButton) { oldAction.actionHandler?(oldAction) ?? false }
    XCTAssertFalse(late, "读屏延迟回调不能拿新候选替代原词")
    XCTAssertEqual(opened, ["原词"])
    opened = ["原词"]

    panel.updateAnnotations([KeyboardCandidateAnnotation(text: "新释义", accessibilityDescription: "新释义")])
    panel.layoutIfNeeded()
    XCTAssertTrue(withExtendedLifetime(current) { currentAction.actionHandler?(currentAction) ?? false })
    XCTAssertEqual(opened, ["原词", "新词"], "仅视觉注释刷新不应使当前候选释义失效")

    panel.selectionIsCurrent = { false }
    XCTAssertFalse(currentAction.actionHandler?(currentAction) ?? false)
    XCTAssertEqual(opened, ["原词", "新词"])
    final class BeganHold: UILongPressGestureRecognizer {
      override var state: UIGestureRecognizer.State { get { .began } set {} }
    }
    let held = BeganHold()
    current.addGestureRecognizer(held)
    _ = panel.perform(NSSelectorFromString("holdCandidate:"), with: held)
    XCTAssertEqual(opened, ["原词", "新词"], "已过期的面板不接受迟到的真实长按入口")
    panel.selectionIsCurrent = { true }
    _ = panel.perform(NSSelectorFromString("holdCandidate:"), with: held)
    XCTAssertEqual(opened.last, "新词", "当前面板的长按入口仍然有效")
  }

  @MainActor
  func testLargePanelReusesVisibleButtonsAndKeepsTailSelectionAfterRotation() throws {
    for threeColumns in [false, true] {
      var selections: [Int] = []
      var holds: [Int] = []
      let panel = KeyboardCandidatePanelView(
        candidates: (0..<10000).map { "合成词\($0)" }, preedit: "y", showsHeader: false,
        display: { $0 }, onLongPress: { holds.append($0) },
        onSelect: { selections.append($0) }, onClose: {},
        columns: threeColumns ? (UIView(), UIView()) : nil)
      let controller = UIViewController()
      controller.view = panel
      let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 300))
      window.rootViewController = controller
      window.isHidden = false
      defer { window.isHidden = true }
      panel.frame = window.bounds
      panel.layoutIfNeeded()
      let collection = try XCTUnwrap(descendants(panel).compactMap { $0 as? UICollectionView }.first)
      XCTAssertEqual(collection.numberOfItems(inSection: 0), 10000)
      XCTAssertLessThan(candidateButtons(panel).count, 200, "常驻按钮不能随完整候选数增长")
      for width in [390.0, 780.0] {
        window.frame.size.width = width
        panel.frame = window.bounds
        panel.setNeedsLayout()
        panel.layoutIfNeeded()
        XCTAssertGreaterThan(collection.bounds.width, width * 0.6)
        collection.scrollToItem(at: IndexPath(item: 9999, section: 0), at: .bottom, animated: false)
        collection.layoutIfNeeded()
        let last = try XCTUnwrap(candidateButtons(panel).first { $0.accessibilityIdentifier == "panelCandidate-10000" })
        XCTAssertTrue(last.accessibilityLabel?.contains("合成词9999") == true)
        // 复用的格子长按时报的是它眼下显示的候选，不是它第一次显示的那个。
        XCTAssertTrue(last.gestureRecognizers?.contains { $0 is UILongPressGestureRecognizer } == true)
        let hold = try XCTUnwrap(last.accessibilityCustomActions?.first { $0.name == "查看释义" })
        XCTAssertTrue(hold.actionHandler?(hold) ?? false)
        XCTAssertEqual(holds.last, 9999)
        last.sendActions(for: .primaryActionTriggered)
        XCTAssertEqual(selections.last, 9999)
        XCTAssertLessThan(candidateButtons(panel).count, 200)
      }
      let oldOffset = collection.contentOffset.y
      panel.reload(candidates: (0..<10000).map { "合成词\($0)" }, annotations: [], markers: [], keepingScrollPosition: true)
      panel.layoutIfNeeded()
      XCTAssertEqual(collection.contentOffset.y, oldOffset, accuracy: 0.1, "只换代不应跳回开头")
      panel.updateAnnotations((0..<10000).map { _ in KeyboardCandidateAnnotation(text: "合成释义", accessibilityDescription: "合成释义") })
      panel.layoutIfNeeded()
      collection.scrollToItem(at: IndexPath(item: 9999, section: 0), at: .bottom, animated: false)
      collection.layoutIfNeeded()
      let annotated = try XCTUnwrap(candidateButtons(panel).first { $0.accessibilityIdentifier == "panelCandidate-10000" })
      XCTAssertTrue(annotated.accessibilityLabel?.contains("合成释义") == true)
      annotated.sendActions(for: .primaryActionTriggered)
      XCTAssertEqual(selections, [9999, 9999, 9999], "复用不能保留上一条候选的动作")
      panel.reload(candidates: ["合成甲", "合成乙"], annotations: [], markers: [], keepingScrollPosition: true)
      panel.layoutIfNeeded()
      XCTAssertEqual(collection.contentOffset.y, 0, accuracy: 0.1)
      XCTAssertEqual(collection.numberOfItems(inSection: 0), 2)
      let first = try XCTUnwrap(candidateButtons(panel).first { $0.accessibilityIdentifier == "panelCandidate-1" })
      first.sendActions(for: .primaryActionTriggered)
      XCTAssertEqual(selections.last, 0)
    }
  }

  func testAnnotationLineCountingPreservesEmptyAndUnicodeSeparatedRows() {
    let atoms = ["", "释", "\n", "\r\n", "\r", "\u{2028}", "\u{2029}", "e\u{0301}", "👩‍🔧"]
    for a in atoms {
      for b in atoms {
        for c in atoms {
          for d in atoms {
            let text = a + b + c + d
            let expected = text.isEmpty ? 0 : text.split(separator: "\n", omittingEmptySubsequences: false).count
            XCTAssertEqual(KeyboardCandidateAnnotation(text: text, accessibilityDescription: "").lineCount, expected, "\(text.debugDescription)")
          }
        }
      }
    }
  }

  @MainActor
  func testExpandedPanelCandidatesRenderWithoutBottomContainers() throws {
    let panel = KeyboardCandidatePanelView(
      candidates: ["你好", "你号", "尼豪"], preedit: "nihao",
      selectedIndex: 0, showsHeader: false,
      display: { $0 }, onSelect: { _ in }, onClose: {})
    let controller = UIViewController()
    controller.view = panel
    let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 240))
    window.rootViewController = controller
    window.isHidden = false
    defer { window.isHidden = true }
    panel.frame = window.bounds
    panel.layoutIfNeeded()

    let first = try XCTUnwrap(candidateButtons(panel).first { $0.accessibilityIdentifier == "panelCandidate-1" })
    let second = try XCTUnwrap(candidateButtons(panel).first { $0.accessibilityIdentifier == "panelCandidate-2" })
    for button in [first, second] {
      let bg = try XCTUnwrap(button.configuration?.background)
      XCTAssertEqual(bg.backgroundColor?.cgColor.alpha ?? 0, 0, accuracy: 0.001, "候选面板候选词不应绘制底部背景容器")
      XCTAssertEqual(bg.strokeWidth, 0, accuracy: 0.001, "候选面板候选词不应绘制外框描边")
      XCTAssertEqual(button.layer.shadowOpacity, 0, accuracy: 0.001, "候选面板候选词不应绘制按键阴影")
    }
    XCTAssertTrue(first.accessibilityTraits.contains(.selected))
    XCTAssertEqual(first.configuration?.baseForegroundColor, KeyboardTheme.current.accent)
    XCTAssertEqual(second.configuration?.baseForegroundColor, KeyboardTheme.current.keyForeground)
  }

  @MainActor
  private func descendants(_ view: UIView) -> [UIView] {
    [view] + view.subviews.flatMap { descendants($0) }
  }

  @MainActor
  private func candidateButtons(_ panel: UIView) -> [UIButton] {
    descendants(panel).compactMap { $0 as? UIButton }.filter { $0.accessibilityIdentifier?.hasPrefix("panelCandidate-") == true }
  }

  private func panel(_ bridge: MetasequoiaInputSessionBridge) throws -> (UInt64, [(position: Int, index: UInt64, text: String)]) {
    let answer = try bridge.allCandidates()
    let generation = try XCTUnwrap((answer["generation"] as? NSNumber)?.uint64Value)
    let rows = try XCTUnwrap(answer["candidates"] as? [[String: Any]])
    let entries = rows.enumerated().compactMap { position, row -> (position: Int, index: UInt64, text: String)? in
      guard let identity = row["id"] as? [String: Any], let index = (identity["index"] as? NSNumber)?.uint64Value,
            let text = row["text"] as? String else { return nil }
      return (position, index, text)
    }
    return (generation, entries)
  }
}
