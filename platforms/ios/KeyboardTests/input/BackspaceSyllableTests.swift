import ObjectiveC
import UIKit
import XCTest

/// 「按音节回删」开关：打开后全拼 26 键组字里的单次 ⌫ 一次删掉最后一个完整音节（meiyou 退一格变 mei），关闭时照旧按字母删。组字真源在 Rust 会话，按音节路径就是长按 ⌫ 已有的 `segmentBackspace`（command 12，桥级行为在 CompositionCaretTests），这里验证的是开关接线和删除粒度。
@MainActor
final class BackspaceSyllableTests: XCTestCase {
  /// 中文拼音只显示在键盘顶栏，不应把未确认拼音写入宿主的标记文本。
  private final class Document: NSObject, UITextDocumentProxy {
    var text = ""
    private(set) var markedText = ""

    var documentContextBeforeInput: String? { text }
    var documentContextAfterInput: String? { nil }
    var selectedText: String? { nil }
    var documentInputMode: UITextInputMode? { nil }
    var documentIdentifier = UUID()
    var hasText: Bool { !text.isEmpty }

    func insertText(_ inserted: String) {
      text += inserted
    }
    func deleteBackward() {
      if !text.isEmpty { text.removeLast() }
    }
    func adjustTextPosition(byCharacterOffset offset: Int) {}
    func setMarkedText(_ marked: String, selectedRange: NSRange) {
      markedText = marked
    }
    func unmarkText() {
      markedText = ""
    }
  }

  private static let proxySelector = #selector(getter: UIInputViewController.textDocumentProxy)

  /// 让 `KeyboardViewController` 的 `textDocumentProxy` 返回 `document`，用例结束时换回父类的实现。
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
    // 会话在键盘出现时才建（#10634），出现时读到的已经是这份文档。
    controller.viewWillAppear(false)
    controller.view.layoutIfNeeded()
    return controller
  }

  /// 从键盘实际展示的拼音行核对删除粒度；同时校验宿主输入框里的行内预编辑与顶栏保持一致。
  private func spelling(_ controller: KeyboardViewController, _ document: Document) throws -> String {
    XCTAssertTrue(document.text.isEmpty)
    let preview = try XCTUnwrap(descendants(controller.view).first {
      $0.accessibilityIdentifier == "iosNativeNineKeyTopSpellingBar_previewReading"
    } as? UILabel)
    let displayed: String
    if controller.hasComposition {
      XCTAssertFalse(controller.nativeNineKeyTopSpellingBar.isHidden)
      if controller.showsQuanpinGlideTopSpellingBar {
        // 26 键滑行态对齐原生九键顶栏直排/合并气泡，无左侧重复 `previewLabel`。
        XCTAssertTrue(preview.isHidden)
        displayed = controller.topBarComposingReading.filter(\.isLetter)
      } else {
        XCTAssertFalse(preview.isHidden)
        displayed = (preview.text ?? "").filter(\.isLetter)
      }
      XCTAssertEqual(document.markedText.filter(\.isLetter), displayed, "宿主输入框行内预编辑应与当前拼音保持同步")
    } else {
      XCTAssertEqual(document.markedText, "")
      displayed = (preview.text ?? "").filter(\.isLetter)
    }
    return displayed
  }

  private func key(_ letter: Character, in controller: KeyboardViewController) throws -> UIButton {
    try XCTUnwrap(descendants(controller.view).first { $0.accessibilityLabel == "字母 \(letter)" } as? UIButton)
  }

  private func deleteKey(in controller: KeyboardViewController) throws -> UIButton {
    try XCTUnwrap(descendants(controller.view).first { $0.accessibilityLabel == "删除" } as? UIButton,
                  "No delete key.")
  }

  private func descendants(_ root: UIView) -> [UIView] {
    root.subviews + root.subviews.flatMap(descendants)
  }

  override func tearDown() {
    TouchBackspaceSyllablePreference.isEnabled = false
    TouchBackspaceSyllablePreference.glideOnly = false
    super.tearDown()
  }

  func testToggleOnTakesTheLastSyllableOffAtOnce() throws {
    let document = Document()
    let controller = try makeKeyboard(document)
    TouchBackspaceSyllablePreference.isEnabled = true
    TouchBackspaceSyllablePreference.glideOnly = false

    for letter in "MEIYOU" { try key(letter, in: controller).sendActions(for: .primaryActionTriggered) }
    XCTAssertEqual(try spelling(controller, document), "meiyou")

    try deleteKey(in: controller).sendActions(for: .touchUpInside)
    XCTAssertEqual(try spelling(controller, document), "mei", "一次 ⌫ 删掉整个 you，不是字母 y")
  }

  func testToggleOffStillTakesOneLetterOff() throws {
    let document = Document()
    let controller = try makeKeyboard(document)
    TouchBackspaceSyllablePreference.isEnabled = false
    TouchBackspaceSyllablePreference.glideOnly = false

    for letter in "MEIYOU" { try key(letter, in: controller).sendActions(for: .primaryActionTriggered) }
    XCTAssertEqual(try spelling(controller, document), "meiyou")

    try deleteKey(in: controller).sendActions(for: .touchUpInside)
    XCTAssertEqual(try spelling(controller, document), "meiyo", "开关关闭时照旧按字母删")
  }

  func testGlideOnlyDeletesTypedLettersAndUndoesActiveGlideStrokes() throws {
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

    let document = Document()
    let controller = try makeKeyboard(document)
    TouchBackspaceSyllablePreference.isEnabled = true
    TouchBackspaceSyllablePreference.glideOnly = true

    // 1. 纯点按输入：仅滑行生效开启时，仍逐字母删除。
    for letter in "MEIYOU" { try key(letter, in: controller).sendActions(for: .primaryActionTriggered) }
    XCTAssertEqual(try spelling(controller, document), "meiyou")
    try deleteKey(in: controller).sendActions(for: .touchUpInside)
    XCTAssertEqual(try spelling(controller, document), "meiyo", "仅滑行生效时，逐键点按的字母仍按单字母回删")

    // 清空残余组字。
    for _ in 0..<5 {
      try deleteKey(in: controller).sendActions(for: .touchUpInside)
    }
    XCTAssertFalse(controller.hasComposition)
    XCTAssertEqual(try spelling(controller, document), "")

    // 一笔覆盖两个音节，组字末尾退格先撤整笔，而不是仅删除 hao。
    let glide = try XCTUnwrap(descendants(controller.view)
      .compactMap { ($0 as? KeyAreaStackView)?.gestureRecognizers?.first { $0 is GlideTypingGestureRecognizer } as? GlideTypingGestureRecognizer }
      .first)
    let frames = glide.keyFrames()
    glide.onEnded(Self.stroke("nihao", in: frames), frames)
    XCTAssertEqual(try spelling(controller, document), "nihao")
    try deleteKey(in: controller).sendActions(for: .touchUpInside)
    XCTAssertFalse(controller.hasComposition)
    XCTAssertEqual(try spelling(controller, document), "", "nihao 来自同一笔，应一起撤销")

    // 两笔有独立的撤销边界：删去 hao 不应删掉之前滑出的 ni。
    glide.onEnded(Self.stroke("ni", in: frames), frames)
    XCTAssertEqual(try spelling(controller, document), "ni")
    glide.onEnded(Self.stroke("hao", in: frames), frames)
    XCTAssertEqual(try spelling(controller, document), "nihao")
    try deleteKey(in: controller).sendActions(for: .touchUpInside)
    XCTAssertEqual(try spelling(controller, document), "ni")
    try deleteKey(in: controller).sendActions(for: .touchUpInside)
    XCTAssertEqual(try spelling(controller, document), "")

    // 点按和滑行混打时，先撤末尾滑行笔划，回到点按部分后逐字母删。
    for letter in "NI" { try key(letter, in: controller).sendActions(for: .primaryActionTriggered) }
    glide.onEnded(Self.stroke("hao", in: frames), frames)
    XCTAssertEqual(try spelling(controller, document), "nihao")
    try deleteKey(in: controller).sendActions(for: .touchUpInside)
    XCTAssertEqual(try spelling(controller, document), "ni", "末尾滑行段 hao 一次按音节删掉")
    try deleteKey(in: controller).sendActions(for: .touchUpInside)
    XCTAssertEqual(try spelling(controller, document), "n", "退回点按段 ni 后恢复单字母回删")
  }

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

  func testWithoutACompositionBackspaceStillDeletesDocumentText() throws {
    let document = Document()
    document.insertText("abc")
    let controller = try makeKeyboard(document)
    TouchBackspaceSyllablePreference.isEnabled = true

    try deleteKey(in: controller).sendActions(for: .touchUpInside)
    XCTAssertEqual(document.text, "ab", "无组字时 ⌫ 照旧删正文，不受开关影响")
    XCTAssertEqual(document.markedText, "")
    XCTAssertFalse(controller.hasComposition)
  }
}
