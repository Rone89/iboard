import UIKit
import SwiftUI

// A separate host lets keyboard integration tests run without loading the production app.
// The current iOS SDK requires a scene-based lifecycle before XCTest can attach.
@main
final class AppDelegate: UIResponder, UIApplicationDelegate {
  func application(_ application: UIApplication,
                   configurationForConnecting session: UISceneSession,
                   options: UIScene.ConnectionOptions) -> UISceneConfiguration {
    let configuration = UISceneConfiguration(name: nil, sessionRole: session.role)
    configuration.delegateClass = SceneDelegate.self
    return configuration
  }
}

final class SceneDelegate: UIResponder, UIWindowSceneDelegate {
  var window: UIWindow?

  func scene(_ scene: UIScene, willConnectTo session: UISceneSession,
             options: UIScene.ConnectionOptions) {
    guard let windowScene = scene as? UIWindowScene else { return }
    let window = UIWindow(windowScene: windowScene)
    let arguments = ProcessInfo.processInfo.arguments
    window.rootViewController = arguments.contains("--system-keyboard-editor") ? SystemKeyboardEditorViewController()
      : arguments.contains("--selection-only-insert-editor") ? SelectionOnlyInsertEditorViewController()
      : UIHostingController(rootView: KeyboardQuickCheckView())
    window.makeKeyAndVisible()
    self.window = window
  }
}

/// 独立编辑器只使用系统键盘，不在进程内构造产品的键盘控制器。
private final class SystemKeyboardEditorViewController: UIViewController {
  private let field = UITextField()

  override func viewDidLoad() {
    super.viewDidLoad()
    view.backgroundColor = .systemBackground
    field.accessibilityIdentifier = "systemKeyboardEditor"
    field.placeholder = "输入合成测试文字"
    field.borderStyle = .roundedRect
    field.autocapitalizationType = .none
    field.autocorrectionType = .no
    field.translatesAutoresizingMaskIntoConstraints = false
    view.addSubview(field)
    NSLayoutConstraint.activate([
      field.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 24),
      field.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 20),
      field.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -20),
      field.heightAnchor.constraint(equalToConstant: 48),
    ])
    if ProcessInfo.processInfo.arguments.contains("--height-probe") {
      KeyboardHeightRecorder(frame: .zero).install(below: field, in: view)
    }
  }

  override func viewDidAppear(_ animated: Bool) {
    super.viewDidAppear(animated)
    field.becomeFirstResponder()
  }
}

/// 只在独立编辑器的高度探针中创建。读数为竖屏全宽贴底键盘在窗口内占用的点数，不含文档内容。
private final class KeyboardHeightRecorder: UILabel {
  private weak var field: UITextField?
  private var epoch = 0
  private var revision = 0
  private var values: [String: Double] = [:]

  func install(below field: UITextField, in host: UIView) {
    self.field = field
    translatesAutoresizingMaskIntoConstraints = false
    isAccessibilityElement = true
    accessibilityIdentifier = "keyboardHeightRecorder"
    accessibilityLabel = "键盘高度测量"
    font = .monospacedDigitSystemFont(ofSize: 13, weight: .regular)
    host.addSubview(self)
    NSLayoutConstraint.activate([
      leadingAnchor.constraint(equalTo: field.leadingAnchor),
      trailingAnchor.constraint(equalTo: field.trailingAnchor),
      topAnchor.constraint(equalTo: field.bottomAnchor, constant: 12),
      heightAnchor.constraint(equalToConstant: 24),
    ])
    #if targetEnvironment(simulator)
    if ProcessInfo.processInfo.arguments.contains("--height-recovery") {
      let resign = UIButton(type: .system)
      resign.accessibilityIdentifier = "heightProbeResign"
      resign.setTitle("结束本次输入", for: .normal)
      resign.addAction(UIAction { [weak field] _ in field?.resignFirstResponder() }, for: .touchUpInside)
      resign.translatesAutoresizingMaskIntoConstraints = false
      host.addSubview(resign)
      NSLayoutConstraint.activate([
        resign.leadingAnchor.constraint(equalTo: field.leadingAnchor),
        resign.topAnchor.constraint(equalTo: bottomAnchor, constant: 12),
        resign.heightAnchor.constraint(equalToConstant: 48),
      ])
      // 只验证测试键盘能否往空白框提交一个空格，不记录文本。
      field.addAction(UIAction { [weak self, weak field] _ in
        self?.values["syntheticSpace"] = field?.text == " " ? 1 : 0
        self?.publish()
      }, for: .editingChanged)
    }
    #endif
    reset()
    let center = NotificationCenter.default
    for name in [UIResponder.keyboardWillChangeFrameNotification, UIResponder.keyboardDidChangeFrameNotification,
                 UIResponder.keyboardDidShowNotification, UIResponder.keyboardDidHideNotification,
                 UIScene.willDeactivateNotification] {
      center.addObserver(self, selector: #selector(observeHeight(_:)), name: name, object: nil)
    }
  }

  private func reset() {
    epoch += 1
    revision += 1
    values = ["epoch": Double(epoch), "ready": 0]
    publish()
  }

  private func publish() {
    text = "高度 \(Int(values["last"] ?? 0)) pt · \(epoch)"
    if let data = try? JSONEncoder().encode(values) {
      accessibilityValue = String(decoding: data, as: UTF8.self)
    }
  }

  @objc private func observeHeight(_ note: Notification) {
    guard let window, let scene = window.windowScene else { return }
    if note.name == UIScene.willDeactivateNotification {
      if (note.object as? UIScene) === scene { reset() }
      return
    }
    if note.name == UIResponder.keyboardDidHideNotification {
      reset()
      #if targetEnvironment(simulator)
      if ProcessInfo.processInfo.arguments.contains("--height-recovery"), scene.activationState == .foregroundActive,
         field?.isFirstResponder == false {
        values["didHideNoFocus"] = 1
        publish()
      }
      #endif
      return
    }
    guard scene.activationState == .foregroundActive, field?.isFirstResponder == true,
          let info = note.userInfo, (info[UIResponder.keyboardIsLocalUserInfoKey] as? NSNumber)?.boolValue == true,
          let raw = (info[UIResponder.keyboardFrameEndUserInfoKey] as? NSValue)?.cgRectValue else { return }
    let screen = scene.screen
    let rect = window.convert(raw, from: screen.coordinateSpace)
    let bounds = window.bounds
    let pixels = 1 / max(1, screen.scale)
    guard bounds.width < bounds.height, rect.height > 0, rect.height < bounds.height,
          abs(rect.minX - bounds.minX) <= pixels, abs(rect.maxX - bounds.maxX) <= pixels,
          abs(rect.maxY - bounds.maxY) <= pixels else {
      reset()
      return
    }
    let height = Double(bounds.intersection(rect).height)
    let time = ProcessInfo.processInfo.systemUptime
    values["width"] = Double(bounds.width)
    values["height"] = Double(bounds.height)
    values["scale"] = Double(screen.scale)
    if note.name == UIResponder.keyboardWillChangeFrameNotification {
      values["will"] = height
      values["willTime"] = time
      publish()
      return
    }

    values["last"] = height
    values["lastTime"] = time
    values["events", default: 0] += 1
    if note.name == UIResponder.keyboardDidShowNotification && values["first"] == nil {
      values["first"] = height
      values["firstTime"] = time
    }
    guard values["first"] != nil else { publish(); return }
    values["min"] = min(height, values["min"] ?? height)
    values["max"] = max(height, values["max"] ?? height)
    // 每次新的已生效帧都重启稳定期，但不丢掉首次显示以来的范围。
    revision += 1
    let ticket = revision
    values["ready"] = 0
    publish()
    for delay in [350, 1000] {
      DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(delay)) { [weak self] in
        guard let self, self.revision == ticket, let host = self.superview, let window = self.window,
              window.windowScene?.activationState == .foregroundActive,
              self.field?.isFirstResponder == true else { return }
        let guide = host.convert(host.keyboardLayoutGuide.layoutFrame, to: window)
        self.values["guide\(delay)"] = Double(window.bounds.maxY - guide.minY)
        self.values["sample\(delay)"] = ProcessInfo.processInfo.systemUptime
        if delay == 1000 { self.values["ready"] = 1 }
        self.publish()
      }
    }
  }
}

/// 按自绘输入框（Flutter 的 `FlutterTextInputView` 一类）的规则编辑的文档，用来在真实的跨进程键盘代理后面核对上屏（#10873）：`insertText` 只替换当前选区并清掉标记，不替换标记文本；`setMarkedText` 替换标记文本，没有标记时替换选区；`unmarkText` 只把标记变成普通文字。系统 `UITextField` 的 `insertText` 会顺带替换标记文本，测不出这类宿主的问题。
private final class SelectionOnlyInsertEditor: UIView, UITextInput {
  private final class Position: UITextPosition {
    let offset: Int
    init(_ offset: Int) { self.offset = offset }
  }

  private final class Range: UITextRange {
    let range: NSRange
    init(_ range: NSRange) { self.range = range }
    override var start: UITextPosition { Position(range.location) }
    override var end: UITextPosition { Position(NSMaxRange(range)) }
    override var isEmpty: Bool { range.length == 0 }
  }

  private var text = "" as NSString
  private var selection = NSRange(location: 0, length: 0)
  private var marked: NSRange?
  private let label = UILabel()

  weak var inputDelegate: UITextInputDelegate?
  lazy var tokenizer: UITextInputTokenizer = UITextInputStringTokenizer(textInput: self)
  var markedTextStyle: [NSAttributedString.Key: Any]?
  var autocorrectionType: UITextAutocorrectionType = .no
  var autocapitalizationType: UITextAutocapitalizationType = .none
  var spellCheckingType: UITextSpellCheckingType = .no

  override init(frame: CGRect) {
    super.init(frame: frame)
    layer.borderWidth = 1
    layer.borderColor = UIColor.separator.cgColor
    label.translatesAutoresizingMaskIntoConstraints = false
    addSubview(label)
    NSLayoutConstraint.activate([
      label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
      label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
      label.centerYAnchor.constraint(equalTo: centerYAnchor),
    ])
    isAccessibilityElement = true
    accessibilityIdentifier = "selectionOnlyInsertEditor"
    accessibilityTraits = .staticText
    accessibilityValue = ""
    addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(focus)))
  }

  required init?(coder: NSCoder) { nil }

  override var canBecomeFirstResponder: Bool { true }

  @objc private func focus() { becomeFirstResponder() }

  private func clamp(_ range: NSRange) -> NSRange {
    let location = min(max(range.location, 0), text.length)
    return NSRange(location: location, length: min(max(range.length, 0), text.length - location))
  }

  private func offset(_ position: UITextPosition) -> Int { (position as? Position)?.offset ?? 0 }

  private func replaceCharacters(in range: NSRange, with string: String) {
    text = text.replacingCharacters(in: clamp(range), with: string) as NSString
  }

  private func changed() {
    label.text = text as String
    accessibilityValue = text as String
  }

  var hasText: Bool { text.length > 0 }

  func insertText(_ string: String) {
    let range = clamp(selection)
    replaceCharacters(in: range, with: string)
    selection = NSRange(location: range.location + (string as NSString).length, length: 0)
    marked = nil
    changed()
  }

  func deleteBackward() {
    marked = nil
    let range = clamp(selection)
    if range.length > 0 {
      replaceCharacters(in: range, with: "")
      selection = NSRange(location: range.location, length: 0)
    } else if range.location > 0 {
      let removed = text.rangeOfComposedCharacterSequence(at: range.location - 1)
      replaceCharacters(in: removed, with: "")
      selection = NSRange(location: removed.location, length: 0)
    }
    changed()
  }

  func text(in range: UITextRange) -> String? {
    (range as? Range).map { text.substring(with: clamp($0.range)) }
  }

  func replace(_ range: UITextRange, withText string: String) {
    guard let range = (range as? Range).map({ clamp($0.range) }) else { return }
    replaceCharacters(in: range, with: string)
    selection = NSRange(location: range.location + (string as NSString).length, length: 0)
    changed()
  }

  var selectedTextRange: UITextRange? {
    get { Range(selection) }
    set { if let range = newValue as? Range { selection = clamp(range.range) } }
  }

  var markedTextRange: UITextRange? { marked.map { Range($0) } }

  func setMarkedText(_ markedText: String?, selectedRange: NSRange) {
    let string = markedText ?? ""
    let range = clamp(marked ?? selection)
    replaceCharacters(in: range, with: string)
    let length = (string as NSString).length
    marked = length == 0 ? nil : NSRange(location: range.location, length: length)
    selection = clamp(NSRange(location: range.location + selectedRange.location, length: selectedRange.length))
    changed()
  }

  func unmarkText() {
    marked = nil
    changed()
  }

  var beginningOfDocument: UITextPosition { Position(0) }
  var endOfDocument: UITextPosition { Position(text.length) }

  func textRange(from fromPosition: UITextPosition, to toPosition: UITextPosition) -> UITextRange? {
    let from = offset(fromPosition), to = offset(toPosition)
    return Range(NSRange(location: min(from, to), length: abs(to - from)))
  }

  func position(from position: UITextPosition, offset delta: Int) -> UITextPosition? {
    let target = offset(position) + delta
    return (0...text.length).contains(target) ? Position(target) : nil
  }

  func position(from position: UITextPosition, in direction: UITextLayoutDirection, offset delta: Int) -> UITextPosition? {
    switch direction {
    case .left, .up: return self.position(from: position, offset: -delta)
    default: return self.position(from: position, offset: delta)
    }
  }

  func compare(_ position: UITextPosition, to other: UITextPosition) -> ComparisonResult {
    let lhs = offset(position), rhs = offset(other)
    return lhs < rhs ? .orderedAscending : lhs > rhs ? .orderedDescending : .orderedSame
  }

  func offset(from: UITextPosition, to toPosition: UITextPosition) -> Int { offset(toPosition) - offset(from) }

  func position(within range: UITextRange, farthestIn direction: UITextLayoutDirection) -> UITextPosition? {
    switch direction {
    case .left, .up: return range.start
    default: return range.end
    }
  }

  func characterRange(byExtending position: UITextPosition, in direction: UITextLayoutDirection) -> UITextRange? {
    switch direction {
    case .left, .up: return textRange(from: beginningOfDocument, to: position)
    default: return textRange(from: position, to: endOfDocument)
    }
  }

  func baseWritingDirection(for position: UITextPosition, in direction: UITextStorageDirection) -> NSWritingDirection {
    .leftToRight
  }

  func setBaseWritingDirection(_ writingDirection: NSWritingDirection, for range: UITextRange) {}

  func firstRect(for range: UITextRange) -> CGRect { bounds }

  func caretRect(for position: UITextPosition) -> CGRect {
    CGRect(x: max(bounds.maxX - 10, 0), y: 4, width: 2, height: max(bounds.height - 8, 0))
  }

  func selectionRects(for range: UITextRange) -> [UITextSelectionRect] { [] }

  func closestPosition(to point: CGPoint) -> UITextPosition? { endOfDocument }

  func closestPosition(to point: CGPoint, within range: UITextRange) -> UITextPosition? { range.end }

  func characterRange(at point: CGPoint) -> UITextRange? { nil }
}

private final class SelectionOnlyInsertEditorViewController: UIViewController {
  private let editor = SelectionOnlyInsertEditor()

  override func viewDidLoad() {
    super.viewDidLoad()
    view.backgroundColor = .systemBackground
    editor.translatesAutoresizingMaskIntoConstraints = false
    view.addSubview(editor)
    NSLayoutConstraint.activate([
      editor.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 24),
      editor.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 20),
      editor.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -20),
      editor.heightAnchor.constraint(equalToConstant: 48),
    ])
  }

  override func viewDidAppear(_ animated: Bool) {
    super.viewDidAppear(animated)
    editor.becomeFirstResponder()
  }
}


// Only the independent test host shows this page. The checks compare synthetic text in memory.
private struct KeyboardQuickCheckView: View {
  private enum Probe: String, CaseIterable, Identifiable {
    case switchField = "glide-switch-field"
    case nineKey = "nine-key-selection"
    case undo = "glide-undo"

    var id: String { rawValue }
    var title: String {
      switch self {
      case .switchField: return "换框不串字"
      case .nineKey: return "九键候选上屏"
      case .undo: return "退格撤销整词"
      }
    }
    var instruction: String {
      switch self {
      case .switchField: return "切到 iBoard 英文 26 键并启用滑行。在 A 框滑出 hello，松手后立刻点 B 框，不要在 B 框输入，再点「检查」。"
      case .nineKey: return "切到 iBoard 中文九键。在 A 框快速点 6、4，然后点汉字候选「你」，再点「检查」。"
      case .undo: return "切到 iBoard 英文 26 键。在 A 框滑出 hello，先点「确认已上屏」，再按一次退格，最后点「检查」。"
      }
    }
  }

  private enum Field: Hashable { case a, b }
  private enum Outcome: String, Encodable {
    case passed, failed, inconclusive
    var title: String {
      switch self {
      case .passed: return "通过"
      case .failed: return "失败"
      case .inconclusive: return "未验证，请重试"
      }
    }
  }
  private struct Result: Encodable {
    let outcome: Outcome
    let elapsedMs: Int
  }
  private struct Report: Encodable {
    let testHostVersion: String
    let systemVersion: String
    let results: [String: Result]
  }

  private let sentinel = "保留🙂"
  @State private var probe: Probe?
  @State private var first = ""
  @State private var second = ""
  @State private var visitedSecond = false
  @State private var checkedInsertion = false
  @State private var started = ContinuousClock().now
  @State private var results: [String: Result] = [:]
  @FocusState private var focus: Field?

  var body: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 14) {
        Text("iBoard 快测").font(.title2.bold()).accessibilityAddTraits(.isHeader)
        if let probe {
          Text(probe.title).font(.headline)
          Text(probe.instruction).font(.subheadline)
          TextField("测试框 A", text: $first)
            .accessibilityIdentifier("quickCheckFieldA")
            .focused($focus, equals: .a)
          TextField("测试框 B", text: $second)
            .accessibilityIdentifier("quickCheckFieldB")
            .focused($focus, equals: .b)
            .disabled(probe != .switchField)
          HStack {
            if probe == .undo && !checkedInsertion {
              Button("确认已上屏") { checkUndoInsertion() }
            } else {
              Button("检查") { finish(evaluate(probe)) }
            }
            Button("重试") { begin(probe) }
            Button("返回") {
              focus = nil
              self.probe = nil
              first = ""
              second = ""
            }
          }.buttonStyle(.bordered)
          if let result = results[probe.rawValue] {
            Text(result.outcome.title).font(.callout.bold())
              .accessibilityIdentifier("quickCheckResult")
            if result.outcome != .inconclusive {
              if let next = Probe.allCases.drop(while: { $0 != probe }).dropFirst().first {
                Button("下一项") { begin(next) }.buttonStyle(.borderedProminent)
              } else {
                Button("查看结果") {
                  focus = nil
                  self.probe = nil
                  first = ""
                  second = ""
                }
                .buttonStyle(.borderedProminent)
              }
            }
          }
        } else {
          Text("切换到 iBoard 系统键盘，按提示使用合成文字。不会记录测试框文本。")
            .font(.subheadline)
          Button("开始快测") { begin(.switchField) }.buttonStyle(.borderedProminent)
          ForEach(Probe.allCases) { test in
            Button {
              begin(test)
            } label: {
              Label("\(test.title)：\(results[test.rawValue]?.outcome.title ?? "没跑")", systemImage: "keyboard")
            }
            .buttonStyle(.bordered)
          }
        }
        if let diagnostics {
          ShareLink(item: diagnostics, subject: Text("iBoard 快测诊断")) {
            Label("分享诊断", systemImage: "square.and.arrow.up")
          }
        }
      }
      .textFieldStyle(.roundedBorder)
      .textInputAutocapitalization(.never)
      .autocorrectionDisabled()
      .padding(20)
      .frame(maxWidth: 560, alignment: .leading)
      .frame(maxWidth: .infinity, alignment: .center)
    }
    .scrollDismissesKeyboard(.never)
    .onChange(of: focus) { _, newValue in
      if probe == .switchField && newValue == .b { visitedSecond = true }
    }
  }

  private var receivedWord: Bool {
    first == "hello" || first == " hello"
  }

  private func begin(_ probe: Probe) {
    focus = nil
    self.probe = probe
    first = ""
    second = probe == .switchField ? sentinel : ""
    visitedSecond = false
    checkedInsertion = false
    results.removeValue(forKey: probe.rawValue)
    started = ContinuousClock().now
  }

  private func checkUndoInsertion() {
    guard receivedWord else {
      finish(first.isEmpty ? .inconclusive : .failed)
      return
    }
    checkedInsertion = true
    // Require a new check after the user presses exactly one backspace.
    results.removeValue(forKey: Probe.undo.rawValue)
  }

  private func evaluate(_ probe: Probe) -> Outcome {
    switch probe {
    case .switchField:
      guard visitedSecond, focus == .b else { return .inconclusive }
      guard second == sentinel else { return .failed }
      // A cancelled or unrecognised gesture alone doesn't prove the cross-field case ran.
      return receivedWord ? .passed : .inconclusive
    case .nineKey:
      if first.isEmpty { return .inconclusive }
      return first == "你" && second.isEmpty ? .passed : .failed
    case .undo:
      guard checkedInsertion else { return .inconclusive }
      return first.isEmpty && second.isEmpty ? .passed : .failed
    }
  }

  private func finish(_ outcome: Outcome) {
    guard let probe else { return }
    let duration = started.duration(to: ContinuousClock().now).components
    let elapsed = Int(duration.seconds * 1_000 + duration.attoseconds / 1_000_000_000_000_000)
    results[probe.rawValue] = Result(outcome: outcome, elapsedMs: elapsed)
  }

  private var diagnostics: String? {
    guard results.values.contains(where: { $0.outcome == .failed }) else { return nil }
    let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "unknown"
    let report = Report(testHostVersion: version, systemVersion: UIDevice.current.systemVersion, results: results)
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    guard let data = try? encoder.encode(report) else { return nil }
    return String(decoding: data, as: UTF8.self)
  }
}
