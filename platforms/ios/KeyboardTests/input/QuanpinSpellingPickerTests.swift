import ObjectiveC
import UIKit
import XCTest

/// 26 键全拼候选拼音选择（收起态顶栏右侧 + 展开态三栏左栏）与临时单字筛选的控制器回归测试。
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

    let neiButton = try button("nativeNineKeySpelling_nei", in: controller)
    neiButton.sendActions(for: .primaryActionTriggered)
    controller.view.layoutIfNeeded()
    XCTAssertEqual(controller.currentNineKeyEditingText, "nei'you")
  }

  func testExpandedPanelUsesThreeColumnsWithSpellingListAndSingleCharFilter() throws {
    let controller = try makeKeyboard(Document())
    try typeLetters("xian", in: controller)

    try button("expandCandidates", in: controller).sendActions(for: .primaryActionTriggered)
    controller.view.layoutIfNeeded()

    let leadingColumn = try XCTUnwrap(descendants(controller.view).first {
      $0.accessibilityIdentifier == "candidatePanelSpellingColumn"
    })
    XCTAssertFalse(leadingColumn.isHidden, "展开态 26 键全拼应展示左栏备选拼音")
    XCTAssertNotNil(try? button("candidatePanelBack", in: controller), "26 键右栏顶部应为返回键")
    XCTAssertTrue(controller.nativeNineKeyTopSpellingBar.scrollView.isHidden, "展开态左栏已展示拼音，顶栏应退回纯 previewReading")

    let xiButton = try button("candidatePanelSpelling_xi", in: controller)
    xiButton.sendActions(for: .primaryActionTriggered)
    controller.view.layoutIfNeeded()
    XCTAssertEqual(controller.currentNineKeyEditingText, "xi'an")

    let singleToggle = try button("candidatePanelSingleToggle", in: controller)
    singleToggle.sendActions(for: .primaryActionTriggered)
    controller.view.layoutIfNeeded()
    XCTAssertTrue(controller.currentNineKeySingleCharacter)
    XCTAssertEqual(singleToggle.configuration?.title, "全部")

    try button("candidatePanelBack", in: controller).sendActions(for: .primaryActionTriggered)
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

    let spellings = controller.currentNineKeySpellings
    XCTAssertGreaterThanOrEqual(spellings.count, 2, "滑行后应露出 >= 2 条备选读音，实际: \(spellings)")
    let second = spellings[1]
    try button("nativeNineKeySpelling_\(second)", in: controller).sendActions(for: .primaryActionTriggered)
    controller.view.layoutIfNeeded()
    XCTAssertEqual(controller.currentNineKeySpellings, spellings, "滑行态切换备选读音后仍须保留原备选列表")
  }
}
