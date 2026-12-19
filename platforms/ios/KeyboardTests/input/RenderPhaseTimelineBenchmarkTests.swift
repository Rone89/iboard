import ObjectiveC
import UIKit
import XCTest

/// 九键与 26 键滑行抬手的渲染分阶段基准，走与真机相同的时间线打点。
///
/// 未设置 `MSIME_RENDER_PHASE_BENCHMARK_DIR` 时每组每档只跑 4 笔，保证常规套件里有覆盖且很快结束；
/// 设置后跑完整数量，并把按「布局 × 长度档」的汇总写到该目录下的 `render-phase-benchmark.md` 与 `.json`。
/// 全部轨迹是合成的，不包含任何真实输入；绝对值只在同一次运行内比较。
@MainActor
final class RenderPhaseTimelineBenchmarkTests: XCTestCase {
  private enum Layout: String, CaseIterable {
    case nativeNineKey = "原生九键"
    case standardNineKey = "标准九键"
    case quanpin = "26键全拼"

    var scheme: ChineseInputScheme { self == .quanpin ? .quanpin : .nineKey }
    var nineKeyStyle: TouchNineKeyStyle { self == .nativeNineKey ? .iosNative : .standard }
  }

  private enum Length: String, CaseIterable {
    case short = "短(2-3键)"
    case medium = "中(4-6键)"
    case long = "长(7键以上)"

    /// 九键轨迹依次经过的数字键。
    var digits: [Int] {
      switch self {
      case .short: return [9, 4, 3]
      case .medium: return [9, 4, 3, 6, 4]
      case .long: return [9, 4, 3, 6, 2, 6, 4, 7]
      }
    }

    /// 26 键轨迹依次经过的字母。
    var letters: String {
      switch self {
      case .short: return "ni"
      case .medium: return "nihao"
      case .long: return "zhongguo"
      }
    }
  }

  private static let phaseKeys: [(key: String, label: String)] = [
    ("render_phase_state_update_ms", "状态更新"),
    ("render_phase_candidate_merge_ms", "候选合并"),
    ("render_phase_candidate_strip_ms", "候选条"),
    ("render_phase_panel_annotations_ms", "面板注释"),
    ("render_phase_spelling_strip_ms", "拼音条"),
    ("render_phase_glosses_ms", "释义调度"),
    ("render_phase_online_candidates_ms", "在线候选"),
    ("render_phase_tail_ms", "收尾"),
    ("render_phase_other_ms", "其余"),
    ("render_phase_strip_chrome_ms", "候选条·控件"),
    ("render_phase_strip_chips_ms", "候选条·词块"),
    ("render_phase_strip_layout_ms", "候选条·布局"),
    ("render_phase_strip_pill_ms", "候选条·胶囊"),
    ("render_phase_strip_transition_ms", "候选条·过渡"),
    ("render_phase_strip_chrome_snapshot_ms", "控件·快照"),
    ("render_phase_strip_chrome_topbar_ms", "控件·顶栏"),
    ("render_phase_strip_chrome_layout_ms", "控件·布局"),
    ("render_phase_strip_chrome_decor_ms", "控件·装饰"),
  ]
  private static let layoutStyleDocumentKeys = [
    TouchKeyLayoutStyle.twentySixKeyDocumentKey, TouchKeyLayoutStyle.fourteenKeyDocumentKey,
    TouchKeyLayoutStyle.nineKeyDocumentKey, TouchKeyLayoutStyle.numberRowDocumentKey,
    TouchKeyLayoutStyle.symbolFirstDocumentKey, TouchKeyLayoutStyle.numberPadSpaceDocumentKey,
    TouchKeyLayoutStyle.nineKeySidebarDocumentKey, TouchKeyLayoutStyle.digitSidebarDocumentKey,
    TouchKeyLayoutStyle.languageKeySideDocumentKey,
  ]
  private static let schemesDocumentKey = "touch_keyboard_schemes"
  private static let fullStrokesPerCell = 40
  private static let lightStrokesPerCell = 4
  /// 预热曲线的分界：前几笔单独统计。
  private static let warmupStrokes = 5

  private final class MockProxy: NSObject, UITextDocumentProxy {
    var text = ""
    var documentIdentifier = UUID()
    var isSecureTextEntry = false
    var keyboardType: UIKeyboardType = .default

    var documentContextBeforeInput: String? { text }
    var documentContextAfterInput: String? { nil }
    var selectedText: String? { nil }
    var documentInputMode: UITextInputMode? { nil }
    var hasText: Bool { !text.isEmpty }

    func adjustTextPosition(byCharacterOffset offset: Int) {}
    func setMarkedText(_ markedText: String, selectedRange: NSRange) {}
    func unmarkText() {}
    func insertText(_ text: String) { self.text.append(text) }
    func deleteBackward() {
      if !text.isEmpty { text.removeLast() }
    }
  }

  private var savedEnabled: [ChineseInputScheme] = []
  private var savedScheme: ChineseInputScheme = .quanpin
  private var savedStyle = TouchKeyLayoutStyle()
  private var savedDocument: [String: Any]?
  private var savedGlide: Any?
  private var savedBilingual: Any?
  private var savedEngine = GlideEnginePreference.choice
  private var savedIncognito = KeyboardPrivacyPreference.incognito

  override func setUp() {
    super.setUp()
    savedEnabled = InputSchemePreference.enabledSchemes
    savedScheme = InputSchemePreference.scheme
    savedStyle = TouchKeyLayoutStyle.mirrored
    savedDocument = MetasequoiaInputSessionBridge.loadSharedPreferences()
    savedGlide = KeyboardLayoutPreference.defaults.object(forKey: KeyboardLayoutPreference.glideTypingKey)
    savedBilingual = KeyboardLayoutPreference.defaults.object(forKey: KeyboardLayoutPreference.bilingualGlideKey)
    savedEngine = GlideEnginePreference.choice
    savedIncognito = KeyboardPrivacyPreference.incognito
    GlidePerformanceTimelineRecorder.shared.configure(directory: nil, enabled: false)
  }

  override func tearDown() {
    GlidePerformanceTimelineRecorder.shared.configure(directory: nil, enabled: false)
    // 文档是权威来源：先把方案与布局样式写回原值，再恢复 App Group 镜像。
    let saved = savedDocument
    _ = MetasequoiaInputSessionBridge.updateSharedPreferences { document in
      document[Self.schemesDocumentKey] = saved?[Self.schemesDocumentKey]
      for key in Self.layoutStyleDocumentKeys { document[key] = saved?[key] }
    }
    InputSchemePreference.enabledSchemes = savedEnabled
    InputSchemePreference.scheme = savedScheme
    TouchKeyLayoutStyle.mirrored = savedStyle
    KeyboardPrivacyPreference.incognito = savedIncognito
    GlideEnginePreference.choice = savedEngine
    for (key, value) in [(KeyboardLayoutPreference.glideTypingKey, savedGlide),
                         (KeyboardLayoutPreference.bilingualGlideKey, savedBilingual)] {
      if let value {
        KeyboardLayoutPreference.defaults.set(value, forKey: key)
      } else {
        KeyboardLayoutPreference.defaults.removeObject(forKey: key)
      }
    }
    super.tearDown()
  }

  // MARK: - 夹具

  private static let proxySelector = #selector(getter: UIInputViewController.textDocumentProxy)

  /// 给 `KeyboardViewController` 换上带文档身份的合成代理，时间线只在有文档身份时落盘。
  private func installProxy(_ proxy: MockProxy) throws -> () -> Void {
    let inherited = try XCTUnwrap(class_getInstanceMethod(UIInputViewController.self, Self.proxySelector))
    let original = method_getImplementation(inherited)
    let block: @convention(block) (AnyObject) -> AnyObject = { _ in proxy }
    let replacement = imp_implementationWithBlock(block)
    if !class_addMethod(KeyboardViewController.self, Self.proxySelector, replacement, method_getTypeEncoding(inherited)) {
      let own = try XCTUnwrap(class_getInstanceMethod(KeyboardViewController.self, Self.proxySelector))
      method_setImplementation(own, replacement)
    }
    return {
      if let own = class_getInstanceMethod(KeyboardViewController.self, Self.proxySelector) {
        method_setImplementation(own, original)
      }
      imp_removeBlock(replacement)
    }
  }

  /// 文档与镜像一起选中 `scheme`，新建的键盘才会按它行事。
  private func select(_ scheme: ChineseInputScheme) {
    _ = InputSchemePreference.update { selection in
      selection.enabled = ChineseInputScheme.allCases
      selection.scheme = scheme
    }
    InputSchemePreference.scheme = scheme
  }

  private func write(_ style: TouchKeyLayoutStyle) -> Bool {
    let written = MetasequoiaInputSessionBridge.updateSharedPreferences { document in
      document[TouchKeyLayoutStyle.twentySixKeyDocumentKey] = style.twentySixKey.rawValue
      document[TouchKeyLayoutStyle.fourteenKeyDocumentKey] = style.fourteenKey.rawValue
      document[TouchKeyLayoutStyle.nineKeyDocumentKey] = style.nineKey.rawValue
      document[TouchKeyLayoutStyle.numberRowDocumentKey] = style.numberRow
      document[TouchKeyLayoutStyle.symbolFirstDocumentKey] = style.symbolFirst
      document[TouchKeyLayoutStyle.numberPadSpaceDocumentKey] = style.numberPadSpace.rawValue
      document[TouchKeyLayoutStyle.nineKeySidebarDocumentKey] = style.nineKeySidebar
      document[TouchKeyLayoutStyle.digitSidebarDocumentKey] = style.digitSidebar
      document[TouchKeyLayoutStyle.languageKeySideDocumentKey] = style.languageKeySide.rawValue
    }
    if written { TouchKeyLayoutStyle.mirrored = style }
    return written
  }

  private func descendants(_ root: UIView) -> [UIView] {
    root.subviews + root.subviews.flatMap(descendants)
  }

  /// 按真机 iPhone 18 Pro Max 的 440pt 宽度建一块键盘，走异步解码路径，关闭学习。
  private func makeController(_ layout: Layout) throws -> KeyboardViewController {
    select(layout.scheme)
    XCTAssertTrue(write(TouchKeyLayoutStyle(nineKey: layout.nineKeyStyle)), "布局样式没有写进文档")
    let controller = KeyboardViewController()
    controller.asynchronousInputEnabled = true
    controller.loadViewIfNeeded()
    controller.view.frame = CGRect(x: 0, y: 0, width: 440, height: KeyboardViewController.defaultKeyboardHeight)
    controller.viewWillAppear(false)
    controller.viewDidAppear(false)
    if let height = controller.view.constraints.first(where: { $0.identifier == "keyboardHeight" })?.constant {
      controller.view.frame.size.height = height
    }
    controller.view.layoutIfNeeded()
    if !controller.isChineseMode { controller.toggleInputMode(rememberChoice: false) }
    controller.glideTypingEnabled = true
    controller.bilingualGlideEnabled = false
    _ = controller.session.setLearningEnabled(false)
    _ = controller.session.setPrivateSession(true)
    controller.view.layoutIfNeeded()
    return controller
  }

  private struct LayoutFailure: Error {
    let message: String
  }

  /// 布局没生效就中止，不带着不对的布局往下测。
  /// 原生九键视图里也带着一批标了字母的按钮（滑行用），所以不能靠「有没有字母 Q」判断，要看各自的正面证据。
  /// `sharedState` 为 false 时只查控制器自身的证据：量完三组后共享偏好里是最后一组的方案与布局样式，
  /// 共享状态不再能代表前两组。
  private func assertLayout(_ layout: Layout, of controller: KeyboardViewController, sharedState: Bool = true) throws {
    let views = descendants(controller.view)
    func shown(_ identifier: String) -> Bool {
      views.contains { $0.accessibilityIdentifier == identifier && !$0.isHidden }
    }
    let letterQ = views.contains { $0.accessibilityLabel == "字母 Q" && !$0.isHidden }
    let nativeGrid = shown("iosNativeNineKeyView")
    let standardGrid = shown("nineKey5")
    let frames = controller.currentNineKeyGlideFrames()
    func scene() -> String {
      return "scheme=\(InputSchemePreference.scheme.rawValue) inputScheme=\(controller.inputScheme.rawValue) "
        + "chinese=\(controller.isChineseMode) local=\(controller.isInLocalMode) "
        + "nineKeyStyle=\(TouchKeyLayoutStyle.mirrored.nineKey.rawValue) width=\(controller.view.bounds.width) "
        + "字母Q=\(letterQ) 原生网格=\(nativeGrid) 标准网格=\(standardGrid)"
    }
    func fail(_ message: String) -> Error {
      XCTFail("\(layout.rawValue): \(message)；\(scene())")
      return LayoutFailure(message: message)
    }
    if sharedState, InputSchemePreference.scheme != layout.scheme {
      throw fail("共享方案没有生效")
    }
    guard controller.inputScheme == layout.scheme else {
      throw fail("方案没有生效")
    }
    switch layout {
    case .nativeNineKey:
      guard nativeGrid, !standardGrid, !sharedState || TouchKeyLayoutStyle.mirrored.nineKey == .iosNative,
            frames.count == 26, frames.allSatisfy({ $0.width > 0 && $0.height > 0 }) else {
        throw fail("原生九键布局没有生效")
      }
    case .standardNineKey:
      guard standardGrid, !nativeGrid, !sharedState || TouchKeyLayoutStyle.mirrored.nineKey == .standard,
            frames.count == 26, frames.allSatisfy({ $0.width > 0 && $0.height > 0 }) else {
        throw fail("标准九键布局没有生效")
      }
    case .quanpin:
      guard letterQ, !nativeGrid, !standardGrid else { throw fail("26 键布局没有生效") }
    }
  }

  /// 26 键的键框取键盘上真实滑行手势持有的那一组。
  private func letterFrames(_ controller: KeyboardViewController) throws -> [CGRect] {
    let area = try XCTUnwrap(descendants(controller.view).first { $0 is KeyAreaStackView } as? KeyAreaStackView,
                             "找不到键区")
    let gesture = try XCTUnwrap(
      area.gestureRecognizers?.first { $0 is GlideTypingGestureRecognizer } as? GlideTypingGestureRecognizer,
      "键区上没有滑行手势")
    let frames = gesture.keyFrames()
    XCTAssertEqual(frames.count, 26, "26 键键框应有 26 个")
    return frames
  }

  private static func digitStroke(_ digits: [Int], frames: [CGRect]) -> [GlideTyping.Sample] {
    let points = digits.compactMap { digit -> CGPoint? in
      guard let index = GlideTyping.nineKeyRepresentativeIndex(forDigit: digit) else { return nil }
      let frame = frames[index]
      return CGPoint(x: frame.midX, y: frame.midY)
    }
    var samples: [GlideTyping.Sample] = []
    for (from, to) in zip(points, points.dropFirst()) {
      for step in 0..<8 {
        let t = CGFloat(step) / 8.0
        samples.append(.init(x: from.x + (to.x - from.x) * t, y: from.y + (to.y - from.y) * t,
                             milliseconds: Double(samples.count) * 10))
      }
    }
    if let last = points.last {
      samples.append(.init(x: last.x, y: last.y, milliseconds: Double(samples.count) * 10))
    }
    return samples
  }

  private static func letterStroke(_ word: String, frames: [CGRect]) -> [GlideTyping.Sample] {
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

  private func parsedRows(_ url: URL) throws -> [[String: Any]] {
    guard FileManager.default.fileExists(atPath: url.path) else { return [] }
    let raw = try String(contentsOf: url, encoding: .utf8)
    return try raw.split(separator: "\n").map {
      try XCTUnwrap(JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any])
    }
  }

  /// 滑一笔并等它的时间线行落盘；行在 Core Animation 提交之后才写，所以要轮询文件。
  private func runStroke(_ controller: KeyboardViewController, samples: [GlideTyping.Sample], frames: [CGRect],
                         rowsBefore: Int, url: URL, label: String) async throws -> [String: Any] {
    controller.typeGlide(samples, frames: frames)
    let deadline = CACurrentMediaTime() + 5
    var rows = (try? parsedRows(url)) ?? []
    while rows.count <= rowsBefore && CACurrentMediaTime() < deadline {
      try await Task.sleep(nanoseconds: 2_000_000)
      rows = (try? parsedRows(url)) ?? []
    }
    XCTAssertFalse(controller.hasPendingAsynchronousInput, "\(label): 异步解码没有交付")
    return rows.count > rowsBefore ? rows[rowsBefore] : [:]
  }

  /// 模拟连续输入：用空格把当前组字上屏。
  private func commitComposition(_ controller: KeyboardViewController, label: String) async throws {
    guard controller.hasComposition else { return }
    let space = descendants(controller.view).first { $0.accessibilityIdentifier == "spaceKey" } as? UIButton
    space?.sendActions(for: .primaryActionTriggered)
    let deadline = CACurrentMediaTime() + 2
    while controller.hasComposition && CACurrentMediaTime() < deadline {
      try await Task.sleep(nanoseconds: 2_000_000)
    }
    XCTAssertFalse(controller.hasComposition, "\(label): 上屏后组字没有清空")
  }

  // MARK: - 用例

  func testRenderPhaseBenchmark() async throws {
    let full = ProcessInfo.processInfo.environment["MSIME_RENDER_PHASE_BENCHMARK_DIR"]
    let strokesPerCell = full == nil ? Self.lightStrokesPerCell : Self.fullStrokesPerCell

    KeyboardPrivacyPreference.incognito = false
    KeyboardLayoutPreference.glideTyping = true
    KeyboardLayoutPreference.bilingualGlide = false
    GlideEnginePreference.choice = .msime
    let proxy = MockProxy()
    let restoreProxy = try installProxy(proxy)
    defer { restoreProxy() }

    var controllers: [Layout: KeyboardViewController] = [:]
    defer {
      for controller in controllers.values {
        controller.viewWillDisappear(false)
        controller.viewDidDisappear(false)
      }
    }

    let directory = FileManager.default.temporaryDirectory
      .appendingPathComponent("render-phase-benchmark-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }

    let recorder = GlidePerformanceTimelineRecorder.shared
    defer { recorder.configure(directory: nil, enabled: false) }
    // 共享偏好里只有一份方案与布局样式，产品在每次落笔和每次出现时都会把控制器同步成共享值；
    // 三块键盘共存会互相覆盖（九键整段被全拼同步掉，空格上屏也会整轮失效），所以逐组顺序测量：
    // 建一块、断言布局、等异步重读、重新开录制、量完再收起，然后才建下一块。
    var cells: [Layout: [Length: [[String: Any]]]] = [:]
    for layout in Layout.allCases { cells[layout] = [:] }
    var rowCount = 0
    let url = try XCTUnwrap(GlidePerformanceTimelineRecorder.url(in: directory.path))
    for layout in Layout.allCases {
      let controller = try makeController(layout)
      controllers[layout] = controller
      try assertLayout(layout, of: controller)
      let keyFrames = layout.scheme == .nineKey ? controller.currentNineKeyGlideFrames() : try letterFrames(controller)
      // 键盘出现后会异步重读共享偏好，等它跑完再配置录制，避免被改回去。
      try await Task.sleep(nanoseconds: 800_000_000)
      recorder.configure(directory: directory.path, enabled: true)
      for index in 0..<strokesPerCell {
        for length in Length.allCases {
          // 落笔前把共享方案拨回本组；顺序测量下通常已经一致，这里只兜底。
          if InputSchemePreference.scheme != layout.scheme {
            InputSchemePreference.scheme = layout.scheme
          }
          let label = "\(layout.rawValue) × \(length.rawValue) 第 \(index + 1) 笔"
          let samples = layout.scheme == .nineKey
            ? Self.digitStroke(length.digits, frames: keyFrames)
            : Self.letterStroke(length.letters, frames: keyFrames)
          let row = try await runStroke(controller, samples: samples, frames: keyFrames,
                                        rowsBefore: rowCount, url: url, label: label)
          rowCount += 1
          cells[layout]?[length, default: []].append(row)
          if (index + 1) % 4 == 0 { try await commitComposition(controller, label: label) }
        }
      }
      controller.viewWillDisappear(false)
      controller.viewDidDisappear(false)
    }

    // 量完再确认三块键盘各自还是目标布局；收起后共享偏好不再能代表各组，只查控制器自身的证据。
    for (layout, controller) in controllers {
      try assertLayout(layout, of: controller, sharedState: false)
    }

    let report = Self.summarize(cells, strokesPerCell: strokesPerCell)
    print(report.markdown)
    if let full {
      try FileManager.default.createDirectory(atPath: full, withIntermediateDirectories: true)
      let json = try JSONSerialization.data(withJSONObject: report.json, options: [.prettyPrinted, .sortedKeys])
      try json.write(to: URL(fileURLWithPath: full).appendingPathComponent("render-phase-benchmark.json"))
      try report.markdown.write(
        to: URL(fileURLWithPath: full).appendingPathComponent("render-phase-benchmark.md"), atomically: true, encoding: .utf8)
    }

    // 每组至少一半的笔被引擎处理，否则这组数字没有意义。
    for (layout, lengths) in cells {
      for (length, rows) in lengths {
        let handled = rows.filter { ($0["handled"] as? Bool) == true }.count
        XCTAssertGreaterThanOrEqual(handled * 2, rows.count, "\(layout.rawValue) × \(length.rawValue): 被处理的笔太少")
      }
    }
  }

  // MARK: - 汇总

  private static func percentile(_ values: [Double], _ fraction: Double) -> Double? {
    guard !values.isEmpty else { return nil }
    let sorted = values.sorted()
    let rank = Int((fraction * Double(sorted.count)).rounded(.up))
    return sorted[max(0, min(sorted.count - 1, rank - 1))]
  }

  private static func median(_ values: [Double]) -> Double? { percentile(values, 0.5) }

  private static func numbers(_ rows: [[String: Any]], _ key: String) -> [Double] {
    rows.compactMap { row in
      guard let value = row[key] as? NSNumber else { return nil }
      return value.doubleValue
    }
  }

  private static func jsonValue(_ value: Double?) -> Any { value.map { $0 } ?? NSNull() }

  private static func stat(_ values: [Double]) -> [String: Any] {
    ["p50": jsonValue(percentile(values, 0.5)), "p95": jsonValue(percentile(values, 0.95)), "samples": values.count]
  }

  private static func text(_ value: Double?) -> String { value.map { String(format: "%.2f", $0) } ?? "-" }

  private static func pair(_ values: [Double]) -> String {
    "\(text(percentile(values, 0.5))) / \(text(percentile(values, 0.95)))"
  }

  private static func warmupCell(_ part: [[String: Any]]) -> String {
    guard !part.isEmpty else { return "- | 0" }
    return "\(text(median(numbers(part, "engine_ms")))) / \(text(median(numbers(part, "render_ms")))) | \(part.count)"
  }

  /// 引擎调用内部三段与缺页数；同步路径没有这些字段，列留空。
  private static let enginePhaseKeys: [(key: String, label: String)] = [
    ("engine_phase_ffi_ms", "FFI"),
    ("engine_phase_decode_ms", "解码"),
    ("engine_phase_snapshot_ms", "快照"),
    ("engine_page_faults", "缺页数"),
  ]

  private static func summarize(_ cells: [Layout: [Length: [[String: Any]]]], strokesPerCell: Int)
    -> (markdown: String, json: [String: Any]) {
    var overviewRows: [String] = []
    var phase50Rows: [String] = []
    var phase95Rows: [String] = []
    var engine50Rows: [String] = []
    var warmupRows: [String] = []
    var jsonCells: [[String: Any]] = []
    for layout in Layout.allCases {
      for length in Length.allCases {
        let rows = cells[layout]?[length] ?? []
        let handled = rows.filter { ($0["handled"] as? Bool) == true }.count
        let phaseRows = rows.filter { row in phaseKeys.contains { row[$0.key] is NSNumber } }
        let count = "\(rows.count) | \(handled)"
        overviewRows.append(
          "| \(layout.rawValue) | \(length.rawValue) | \(count) | \(pair(numbers(rows, "render_ms"))) | "
          + "\(pair(numbers(rows, "engine_ms"))) | \(pair(numbers(rows, "total_to_render_ms"))) |")
        var jsonPhases: [String: Any] = [:]
        var cells50: [String] = []
        var cells95: [String] = []
        for phase in phaseKeys {
          let values = numbers(phaseRows, phase.key)
          cells50.append(text(percentile(values, 0.5)))
          cells95.append(text(percentile(values, 0.95)))
          jsonPhases[phase.key] = stat(values)
        }
        phase50Rows.append("| \(layout.rawValue) | \(length.rawValue) | \(count) | " + cells50.joined(separator: " | ") + " |")
        phase95Rows.append("| \(layout.rawValue) | \(length.rawValue) | \(count) | " + cells95.joined(separator: " | ") + " |")
        var jsonEnginePhases: [String: Any] = [:]
        var engineCells: [String] = []
        for phase in enginePhaseKeys {
          let values = numbers(rows, phase.key)
          engineCells.append(text(percentile(values, 0.5)))
          jsonEnginePhases[phase.key] = stat(values)
        }
        engine50Rows.append("| \(layout.rawValue) | \(length.rawValue) | \(count) | " + engineCells.joined(separator: " | ") + " |")

        // 预热曲线：前几笔与之后分开看。
        let first = Array(rows.prefix(warmupStrokes))
        let rest = Array(rows.dropFirst(warmupStrokes))
        warmupRows.append("| \(layout.rawValue) | \(length.rawValue) | \(warmupCell(first)) | \(warmupCell(rest)) |")

        jsonCells.append([
          "layout": layout.rawValue, "length": length.rawValue, "strokes_per_cell": strokesPerCell,
          "samples": rows.count, "handled": handled,
          "render_ms": stat(numbers(rows, "render_ms")),
          "engine_ms": stat(numbers(rows, "engine_ms")),
          "total_to_render_ms": stat(numbers(rows, "total_to_render_ms")),
          "render_phases": jsonPhases,
          "engine_phases": jsonEnginePhases,
          "warmup_first": ["samples": first.count,
                           "engine_ms_median": jsonValue(median(numbers(first, "engine_ms"))),
                           "render_ms_median": jsonValue(median(numbers(first, "render_ms")))],
          "warmup_rest": ["samples": rest.count,
                          "engine_ms_median": jsonValue(median(numbers(rest, "engine_ms"))),
                          "render_ms_median": jsonValue(median(numbers(rest, "render_ms")))],
        ])
      }
    }

    let phaseHeader = "| 布局 | 长度档 | 样本 | 被处理 | " + phaseKeys.map(\.label).joined(separator: " | ") + " |"
    let phaseSeparator = "|---|---|---:|---:|" + String(repeating: "---:|", count: phaseKeys.count)
    let markdown = [
      "# 渲染分阶段基准（Mac 模拟器）", "",
      "每组每档 \(strokesPerCell) 笔，各组按顺序整段测量（测完收起再建下一组）；控制器宽 440pt；单位毫秒，P50 / P95。绝对值只在同一次运行内比较。", "",
      "## 总览", "",
      "| 布局 | 长度档 | 样本 | 被处理 | render_ms P50/P95 | engine_ms P50/P95 | total_to_render_ms P50/P95 |",
      "|---|---|---:|---:|---:|---:|---:|",
    ] + overviewRows + [
      "", "## 各阶段 P50", "", phaseHeader, phaseSeparator,
    ] + phase50Rows + [
      "", "## 各阶段 P95", "", phaseHeader, phaseSeparator,
    ] + phase95Rows + [
      "", "## 引擎三段 P50（异步路径才有；缺页数为引擎调用期间的进程缺页增量）", "",
      "| 布局 | 长度档 | 样本 | 被处理 | " + enginePhaseKeys.map(\.label).joined(separator: " | ") + " |",
      "|---|---|---:|---:|" + String(repeating: "---:|", count: enginePhaseKeys.count),
    ] + engine50Rows + [
      "", "## 预热曲线（engine_ms 中位数 / render_ms 中位数 | 样本）", "",
      "| 布局 | 长度档 | 前 \(warmupStrokes) 笔 | 第 \(warmupStrokes + 1) 笔起 |", "|---|---|---:|---:|",
    ] + warmupRows
    return (markdown.joined(separator: "\n") + "\n", ["strokes_per_cell": strokesPerCell, "cells": jsonCells])
  }
}
