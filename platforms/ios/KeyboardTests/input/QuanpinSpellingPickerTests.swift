import ObjectiveC
import UIKit
import XCTest

/// 26 键全拼候选拼音选择（收起态与展开态均保留在顶栏右侧且不单独高亮首项）与临时单字筛选的控制器回归测试。
@MainActor
final class QuanpinSpellingPickerTests: XCTestCase {
  private final class Document: NSObject, UITextDocumentProxy {
    var text = ""
    private(set) var markedText = ""
    var documentContextBeforeInput: String? { text }
    var documentContextAfterInput: String? { nil }
    var selectedText: String? { nil }
    var documentInputMode: UITextInputMode? { nil }
    var documentIdentifier = UUID()
    var hasText: Bool { !text.isEmpty }
    func insertText(_ inserted: String) { text += inserted }
    func deleteBackward() { if !text.isEmpty { text.removeLast() } }
    func adjustTextPosition(byCharacterOffset offset: Int) {}
    func setMarkedText(_ marked: String, selectedRange: NSRange) { markedText = marked }
    func unmarkText() { markedText = "" }
  }

  private static let proxySelector = #selector(getter: UIInputViewController.textDocumentProxy)

  private func attach(_ document: Document) throws {
    let inherited = try XCTUnwrap(class_getInstanceMethod(UIInputViewController.self, Self.proxySelector))
    let original = method_getImplementation(inherited)
    let block: @convention(block) (AnyObject) -> AnyObject = { _ in document }
    let replacement = imp_implementationWithBlock(block)
    method_setImplementation(try XCTUnwrap(class_getInstanceMethod(KeyboardViewController.self, Self.proxySelector)), replacement)
    addTeardownBlock {
      if let own = class_getInstanceMethod(KeyboardViewController.self, Self.proxySelector) {
        method_setImplementation(own, original)
      }
      imp_removeBlock(replacement)
    }
  }

  private func makeKeyboard(_ document: Document) throws -> KeyboardViewController {
    enableAllInputSchemes()
    let previousScheme = InputSchemePreference.scheme
    addTeardownBlock { InputSchemePreference.scheme = previousScheme }
    InputSchemePreference.scheme = .quanpin
    let controller = KeyboardViewController()
    controller.loadViewIfNeeded()
    controller.view.frame = CGRect(x: 0, y: 0, width: 390, height: KeyboardViewController.defaultKeyboardHeight)
    controller.view.layoutIfNeeded()
    try attach(document)
    controller.viewWillAppear(false)
    controller.view.layoutIfNeeded()
    return controller
  }

  private func descendants(_ root: UIView) -> [UIView] {
    root.subviews + root.subviews.flatMap(descendants)
  }

  private func button(_ identifier: String, in controller: KeyboardViewController) throws -> UIButton {
    try XCTUnwrap(descendants(controller.view).compactMap { $0 as? UIButton }.first {
      $0.accessibilityIdentifier == identifier && !$0.isHidden
    }, "missing button \(identifier)")
  }

  private func typeLetters(_ letters: String, in controller: KeyboardViewController) throws {
    for letter in letters.uppercased() {
      let key = try XCTUnwrap(descendants(controller.view).first {
        $0.accessibilityLabel == "字母 \(letter)"
      } as? UIButton)
      key.sendActions(for: .primaryActionTriggered)
    }
    controller.view.layoutIfNeeded()
  }

  func testCollapsedTopBarShowsChoicesAlongsidePreviewReadingAndSwitchesSpelling() throws {
    let controller = try makeKeyboard(Document())
    try typeLetters("meiyou", in: controller)

    let bar = controller.nativeNineKeyTopSpellingBar
    XCTAssertFalse(bar.isHidden)
    let preview = try XCTUnwrap(descendants(bar).first {
      $0.accessibilityIdentifier == "iosNativeNineKeyTopSpellingBar_previewReading"
    } as? UILabel)
    XCTAssertFalse(preview.isHidden, "收起态应保留左侧 previewReading 标签")
    XCTAssertTrue((preview.text ?? "").filter(\.isLetter) == "meiyou")
    XCTAssertFalse(bar.scrollView.isHidden, "存在 >= 2 条备选拼音时右侧滚动条应可见")

    let meiButton = try button("nativeNineKeySpelling_mei", in: controller)
    let neiButton = try button("nativeNineKeySpelling_nei", in: controller)
    XCTAssertFalse(meiButton.isSelected, "26 键候选拼音首项不应单独显示已选中态")
    XCTAssertFalse(meiButton.accessibilityTraits.contains(.selected), "首项不应带有 selected 无障碍特性")
    XCTAssertEqual(meiButton.configuration?.background.backgroundColor, neiButton.configuration?.background.backgroundColor)
    XCTAssertEqual(meiButton.configuration?.background.strokeWidth ?? 0, 0)

    neiButton.sendActions(for: .primaryActionTriggered)
    controller.view.layoutIfNeeded()
    XCTAssertEqual(controller.currentNineKeyEditingText, "nei'you")
  }

  func testExpandedPanelKeepsTopBarSpellingsInPlaceAndSupportsSingleCharFilter() throws {
    let controller = try makeKeyboard(Document())
    try typeLetters("xian", in: controller)

    try button("expandCandidates", in: controller).sendActions(for: .primaryActionTriggered)
    controller.view.layoutIfNeeded()

    let leadingColumn = try XCTUnwrap(descendants(controller.view).first {
      $0.accessibilityIdentifier == "candidatePanelSpellingColumn"
    })
    XCTAssertTrue(leadingColumn.isHidden, "展开态 26 键全拼应隐藏左栏重复拼音列表")
    XCTAssertFalse(descendants(controller.view).contains {
      $0.accessibilityIdentifier == "candidatePanelBack" && !$0.isHidden
    }, "26 键右栏顶部应改为选拼音按钮而非返回键")
    let cycleButton = try button("candidatePanelSpellingCycle", in: controller)
    XCTAssertEqual(cycleButton.configuration?.title, "选拼音")
    XCTAssertTrue(cycleButton.gestureRecognizers?.contains { $0.name == "nineKeySpellingPan" } == true, "选拼音按钮应挂载左右滑动手势")
    XCTAssertFalse(controller.nativeNineKeyTopSpellingBar.isHidden, "展开态顶栏应继续保留在键盘顶部原位")
    XCTAssertFalse(controller.nativeNineKeyTopSpellingBar.scrollView.isHidden, "展开态顶栏右侧候选拼音滚动条应保持可见")
    XCTAssertTrue(controller.canSwipeNineKeySpelling)

    let initialSpellings = controller.currentNineKeySpellings
    XCTAssertGreaterThanOrEqual(initialSpellings.count, 3)
    XCTAssertEqual(initialSpellings.first, "xian")
    let second = initialSpellings[1]
    XCTAssertTrue(initialSpellings.contains("xi"))

    let xianButton = try button("nativeNineKeySpelling_xian", in: controller)
    let xiButton = try button("nativeNineKeySpelling_xi", in: controller)
    XCTAssertFalse(xianButton.isSelected, "展开态顶栏候选拼音首项同样不应单独高亮")
    XCTAssertEqual(xianButton.configuration?.background.backgroundColor, xiButton.configuration?.background.backgroundColor)
    XCTAssertEqual(xianButton.configuration?.background.strokeWidth ?? 0, 0)

    // 右滑原地切换到第 2 项，保留备选列表并高亮当前浏览项；左滑退回 xian，首项恢复无选中高亮。
    XCTAssertEqual(controller.stepNineKeySpelling(by: 1), second)
    controller.view.layoutIfNeeded()
    XCTAssertEqual(controller.currentNineKeySpellings, initialSpellings)
    XCTAssertTrue(try button("nativeNineKeySpelling_\(second)", in: controller).isSelected, "滑到第 2 项时应高亮当前浏览项")
    XCTAssertNotNil(try? button("candidatePanelSpellingCycle", in: controller), "滑动切换拼音后展开面板应保持打开")

    XCTAssertEqual(controller.stepNineKeySpelling(by: -1), "xian")
    controller.view.layoutIfNeeded()
    XCTAssertEqual(controller.currentNineKeyEditingText, "xian")
    XCTAssertFalse(try button("nativeNineKeySpelling_xian", in: controller).isSelected, "滑回首项后不应单独显示选中高亮")

    // 单击选拼音按钮原地循环切换并可回绕到首项。
    for expected in initialSpellings.dropFirst() {
      cycleButton.sendActions(for: .primaryActionTriggered)
      controller.view.layoutIfNeeded()
      XCTAssertEqual(controller.currentNineKeySpellings, initialSpellings)
      XCTAssertTrue(try button("nativeNineKeySpelling_\(expected)", in: controller).isSelected)
    }
    cycleButton.sendActions(for: .primaryActionTriggered)
    controller.view.layoutIfNeeded()
    XCTAssertEqual(controller.currentNineKeyEditingText, "xian")

    // 直接点顶栏 xi 锁定切分。
    try button("nativeNineKeySpelling_xi", in: controller).sendActions(for: .primaryActionTriggered)
    controller.view.layoutIfNeeded()
    XCTAssertEqual(controller.currentNineKeyEditingText, "xi'an")

    let singleToggle = try button("candidatePanelSingleToggle", in: controller)
    singleToggle.sendActions(for: .primaryActionTriggered)
    controller.view.layoutIfNeeded()
    XCTAssertTrue(controller.currentNineKeySingleCharacter)
    XCTAssertEqual(singleToggle.configuration?.title, "全部")

    try button("expandCandidates", in: controller).sendActions(for: .primaryActionTriggered)
    controller.view.layoutIfNeeded()
    XCTAssertFalse(controller.currentNineKeySingleCharacter, "收起面板后应自动清除临时单字筛选")
  }

  func testGlideQuanpinSwitchesBetweenAltReadingsAndKeepsList() throws {
    let previousGlide = KeyboardLayoutPreference.defaults.object(forKey: KeyboardLayoutPreference.glideTypingKey)
    let previousBilingual = KeyboardLayoutPreference.defaults.object(forKey: KeyboardLayoutPreference.bilingualGlideKey)
    let previousEngine = GlideEnginePreference.choice
    addTeardownBlock {
      if let previousGlide { KeyboardLayoutPreference.defaults.set(previousGlide, forKey: KeyboardLayoutPreference.glideTypingKey) }
      else { KeyboardLayoutPreference.defaults.removeObject(forKey: KeyboardLayoutPreference.glideTypingKey) }
      if let previousBilingual { KeyboardLayoutPreference.defaults.set(previousBilingual, forKey: KeyboardLayoutPreference.bilingualGlideKey) }
      else { KeyboardLayoutPreference.defaults.removeObject(forKey: KeyboardLayoutPreference.bilingualGlideKey) }
      GlideEnginePreference.choice = previousEngine
    }
    KeyboardLayoutPreference.glideTyping = true
    KeyboardLayoutPreference.bilingualGlide = false
    GlideEnginePreference.choice = .msime

    let controller = try makeKeyboard(Document())
    let glide = try XCTUnwrap(descendants(controller.view)
      .compactMap { ($0 as? KeyAreaStackView)?.gestureRecognizers?.first { $0 is GlideTypingGestureRecognizer } as? GlideTypingGestureRecognizer }
      .first)
    let frames = glide.keyFrames()
    let centers = "xuanyuan".map { letter -> CGPoint in
      let frame = frames[GlideTyping.letters.firstIndex(of: letter)!]
      return CGPoint(x: frame.midX, y: frame.midY)
    }
    var samples: [GlideTyping.Sample] = []
    for (from, to) in zip(centers, centers.dropFirst()) {
      let steps = max(1, Int((hypot(to.x - from.x, to.y - from.y) / 6).rounded(.up)))
      for step in 0..<steps {
        let t = CGFloat(step) / CGFloat(steps)
        samples.append(GlideTyping.Sample(x: from.x + (to.x - from.x) * t, y: from.y + (to.y - from.y) * t, milliseconds: Double(samples.count) * 8))
      }
    }
    samples.append(GlideTyping.Sample(x: centers.last!.x, y: centers.last!.y, milliseconds: Double(samples.count) * 8))
    glide.onEnded(samples, frames)
    controller.view.layoutIfNeeded()

    let bar = controller.nativeNineKeyTopSpellingBar
    let preview = try XCTUnwrap(descendants(bar).first {
      $0.accessibilityIdentifier == "iosNativeNineKeyTopSpellingBar_previewReading"
    } as? UILabel)
    let lockedBubble = try XCTUnwrap(descendants(bar).first {
      $0.accessibilityIdentifier == "iosNativeNineKeyTopSpellingBar_lockedPrefixBubble"
    })
    let lockedLabel = try XCTUnwrap(descendants(bar).first {
      $0.accessibilityIdentifier == "iosNativeNineKeyTopSpellingBar_readingPrefix"
    } as? UILabel)

    // 1. 刚抬手未锁定：无左侧重复预览、无气泡，顶栏直接横排首音节备选且首项无高亮。
    XCTAssertTrue(controller.currentQuanpinGlideSpellingActive)
    XCTAssertTrue(preview.isHidden, "26 键滑行应去掉左侧重复 previewReading")
    XCTAssertTrue(lockedBubble.isHidden, "未锁定时不应显示左侧气泡")
    XCTAssertFalse(bar.scrollView.isHidden)
    let firstSpellings = controller.currentNineKeySpellings
    XCTAssertFalse(firstSpellings.isEmpty)
    let firstBtn = try button("nativeNineKeySpelling_\(firstSpellings[0])", in: controller)
    XCTAssertFalse(firstBtn.isSelected, "未滑选时首项不应单独高亮")

    // 2. 点选首音节（优先选 `xuan`）：锁定进左侧气泡，右侧切到第二段音节（如 `yuan`）。
    let targetFirst = firstSpellings.contains("xuan") ? "xuan" : firstSpellings[0]
    try button("nativeNineKeySpelling_\(targetFirst)", in: controller).sendActions(for: .primaryActionTriggered)
    controller.view.layoutIfNeeded()
    XCTAssertFalse(lockedBubble.isHidden, "点选首音节后应显示左侧合并气泡")
    XCTAssertEqual(lockedLabel.text, targetFirst)
    let secondSpellings = controller.currentNineKeySpellings
    XCTAssertFalse(secondSpellings.isEmpty, "多音节滑行锁首段后右侧应露出第二段候选")
    let targetSecond = secondSpellings[0]
    XCTAssertFalse(try button("nativeNineKeySpelling_\(targetSecond)", in: controller).isSelected)

    // 3. 点选第二段音节：合并进左侧气泡并清空右侧待选。
    try button("nativeNineKeySpelling_\(targetSecond)", in: controller).sendActions(for: .primaryActionTriggered)
    controller.view.layoutIfNeeded()
    XCTAssertEqual(lockedLabel.text, "\(targetFirst)'\(targetSecond)")
    XCTAssertTrue(controller.currentNineKeySpellings.isEmpty)

    // 4. 退格逐段解锁。
    let deleteBtn = try XCTUnwrap(descendants(controller.view).first {
      $0.accessibilityLabel == "删除"
    } as? UIButton)
    deleteBtn.sendActions(for: .touchUpInside)
    controller.view.layoutIfNeeded()
    XCTAssertEqual(lockedLabel.text, targetFirst)
    XCTAssertFalse(controller.currentNineKeySpellings.isEmpty)
    deleteBtn.sendActions(for: .touchUpInside)
    controller.view.layoutIfNeeded()
    XCTAssertTrue(lockedBubble.isHidden)

    // 5. 展开面板「选拼音」：右滑第 1 步落到第 0 项高亮且不锁进气泡；单击锁定当前段进气泡并切下一段。
    try button("expandCandidates", in: controller).sendActions(for: .primaryActionTriggered)
    controller.view.layoutIfNeeded()
    let cycleBtn = try button("candidatePanelSpellingCycle", in: controller)
    let panelFirst = controller.currentNineKeySpellings[0]
    XCTAssertEqual(controller.stepNineKeySpelling(by: 1), panelFirst)
    controller.view.layoutIfNeeded()
    XCTAssertTrue(lockedBubble.isHidden, "右滑原地浏览不应提前锁进气泡")
    XCTAssertTrue(try button("nativeNineKeySpelling_\(panelFirst)", in: controller).isSelected)
    cycleBtn.sendActions(for: .primaryActionTriggered)
    controller.view.layoutIfNeeded()
    XCTAssertFalse(lockedBubble.isHidden, "多音节下单击「选拼音」应锁定当前段进左侧气泡")
    XCTAssertEqual(lockedLabel.text, panelFirst)
  }
}
