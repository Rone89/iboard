import UIKit
import XCTest

/// 键盘在内存上的几件事：诊断日志各行带上的内存读数，内存警告不能让候选条和引擎的候选列表对不上、又要在组字结束后补清引擎缓存（#6685），以及重新加载键盘时旧的那一套视图要释放。
@MainActor
final class KeyboardMemoryTests: XCTestCase {
  private var savedScheme: ChineseInputScheme?

  override func setUp() {
    super.setUp()
    savedScheme = InputSchemePreference.scheme
  }

  override func tearDown() {
    if let savedScheme { InputSchemePreference.scheme = savedScheme }
    super.tearDown()
  }

  private func descendants(_ view: UIView) -> [UIView] {
    [view] + view.subviews.flatMap { descendants($0) }
  }

  private func press(_ label: String, in controller: KeyboardViewController) throws {
    let key = try XCTUnwrap(
      descendants(controller.view).first { $0.accessibilityLabel == label } as? UIButton, "no key labelled \(label)")
    key.sendActions(for: .primaryActionTriggered)
  }

  private func preedit(_ controller: KeyboardViewController) throws -> String? {
    let button = try XCTUnwrap(
      descendants(controller.view).first { $0.accessibilityIdentifier == "preeditButton" } as? UIButton)
    // 拼写写进输入框，候选栏不画它；读屏值仍是完整的组字。
    return button.accessibilityValue
  }

  /// 打开共享的诊断日志跑 `body`，返回这期间写下的各行；结束后恢复原来的开关并删掉日志。
  private func withSharedLog(_ body: () throws -> Void) throws -> [String] {
    guard let log = DiagnosticLog.url(in: MetasequoiaInputSessionBridge.sharedStateDirectory) else {
      throw XCTSkip("the test host has no App Group state directory")
    }
    let stored = MetasequoiaInputSessionBridge.loadSharedPreferences()?["diagnostic_log"]
    XCTAssertTrue(MetasequoiaInputSessionBridge.updateSharedPreferences {
      var diagnostic = $0["diagnostic_log"] as? [String: Any] ?? [:]
      diagnostic["server"] = true
      $0["diagnostic_log"] = diagnostic
    })
    try? FileManager.default.removeItem(at: log)
    defer {
      _ = MetasequoiaInputSessionBridge.updateSharedPreferences { $0["diagnostic_log"] = stored }
      DiagnosticLog.shared.configure(directory: nil, enabled: false)
      try? FileManager.default.removeItem(at: log)
    }
    try body()
    return try String(contentsOf: log, encoding: .utf8).split(separator: "\n").map(String.init)
  }

  /// 日志里 `event` 最后一行的 `key=value` 字段。
  private func fields(_ event: String, in lines: [String]) throws -> [String: String] {
    let line = try XCTUnwrap(lines.last { $0.contains("] \(event) ") }, "no \(event) line in \(lines)")
    var values: [String: String] = [:]
    for pair in line.split(separator: " ") {
      let parts = pair.split(separator: "=", maxSplits: 1)
      if parts.count == 2 { values[String(parts[0])] = String(parts[1]) }
    }
    return values
  }

  /// 内存读数的两个字段都在：`mem` 是整数，`avail` 是整数或表示系统没给出余量的 `-`。
  private func assertMemoryFields(_ values: [String: String], _ event: String, file: StaticString = #filePath, line: UInt = #line) {
    XCTAssertNotNil(values["mem"].flatMap { UInt64($0) }, "\(event) has no mem", file: file, line: line)
    let avail = values["avail"]
    XCTAssertTrue(avail == "-" || avail.flatMap { UInt64($0) } != nil, "\(event) has avail=\(avail ?? "nil")", file: file, line: line)
  }

  private func composingKeyboard() -> KeyboardViewController {
    enableAllInputSchemes()
    InputSchemePreference.scheme = .quanpin
    let controller = KeyboardViewController()
    controller.loadViewIfNeeded()
    controller.view.frame = CGRect(x: 0, y: 0, width: 390, height: KeyboardViewController.defaultKeyboardHeight)
    controller.viewWillAppear(false)
    controller.view.layoutIfNeeded()
    return controller
  }

  /// 候选条上可见的词块，按序号排列。
  private func shownCandidates(_ controller: KeyboardViewController) -> [String] {
    descendants(controller.view)
      .compactMap { view -> (Int, String)? in
        guard let button = view as? UIButton, !button.isHidden,
              let identifier = button.accessibilityIdentifier, identifier.hasPrefix("candidate-"),
              let index = Int(identifier.dropFirst("candidate-".count)),
              let title = button.configuration?.title, !title.isEmpty else { return nil }
        return (index, title)
      }
      .sorted { $0.0 < $1.0 }
      .map(\.1)
  }

  // MARK: - 日志字段

  func testMemoryFieldsAreWholeMebibytes() {
    let sample = DiagnosticLog.MemorySample(footprint: 41 * 1024 * 1024 + 1023, available: 7 * 1024 * 1024)
    XCTAssertEqual(sample.fields, "mem=41 avail=7")
    // 系统没给出余量（模拟器、不算「App」的进程或已超限）写成 `-`；余量不足 1 MiB 仍是数字 0。
    XCTAssertEqual(DiagnosticLog.MemorySample(footprint: 0, available: 0).fields, "mem=0 avail=-")
    XCTAssertEqual(DiagnosticLog.MemorySample(footprint: 0, available: 1023).fields, "mem=0 avail=0")
    XCTAssertEqual(DiagnosticLog.MemorySample.mebibytes(1024 * 1024 - 1), 0)
  }

  func testCurrentSampleReadsTheFootprint() {
    // 模拟器上 `os_proc_available_memory` 是 0；键盘扩展在真机上能不能读到余量还没有实测，这里只查占用。
    XCTAssertGreaterThan(DiagnosticLog.MemorySample.current().footprint, 0)
  }

  /// 最长的那一行在数字最大时也不会被 192 字节截掉，并且仍是可打印 ASCII。
  func testTheLongestMemoryLineFitsTheRecord() {
    let huge = DiagnosticLog.MemorySample(footprint: .max, available: .max)
    let line = "keyboard_loaded full_access=1 idiom=phone base=\(DiagnosticLog.MemorySample.mebibytes(.max)) session=\(DiagnosticLog.MemorySample.mebibytes(.max)) \(huge.fields)"
    XCTAssertEqual(DiagnosticLog.sanitize(line), line)
    XCTAssertTrue(line.hasPrefix("keyboard_loaded full_access=1 idiom=phone "))
  }

  // MARK: - 内存警告与组字

  /// 点候选条上的第 `number` 个词块（从 1 数起）。
  private func tapCandidate(_ number: Int, in controller: KeyboardViewController) throws {
    let chip = try XCTUnwrap(
      descendants(controller.view).first { $0.accessibilityIdentifier == "candidate-\(number)" && !$0.isHidden } as? UIButton,
      "no candidate-\(number) on the strip")
    chip.sendActions(for: .primaryActionTriggered)
  }

  /// 组字中收到内存警告：引擎缓存不动，组字和候选条原样保留；选词上屏结束这次组字（推迟的清缓存在这时补上）后接着打字照常。这一条在组字中也清缓存的旧写法上同样通过，它守的是组字不被打断。
  func testAMemoryWarningMidCompositionKeepsTheComposition() throws {
    let controller = composingKeyboard()
    for letter in ["N", "I", "H", "A", "O"] { try press("字母 \(letter)", in: controller) }
    controller.view.layoutIfNeeded()
    let composing = try preedit(controller)
    let candidates = shownCandidates(controller)
    XCTAssertFalse(candidates.isEmpty)

    controller.didReceiveMemoryWarning()
    controller.view.layoutIfNeeded()
    XCTAssertEqual(try preedit(controller), composing)
    XCTAssertEqual(shownCandidates(controller), candidates)

    try tapCandidate(1, in: controller)
    controller.view.layoutIfNeeded()
    XCTAssertEqual(shownCandidates(controller), [], "selecting the whole word should end the composition")
    for letter in ["N", "I"] { try press("字母 \(letter)", in: controller) }
    controller.view.layoutIfNeeded()
    XCTAssertNotEqual(try preedit(controller), composing)
    XCTAssertFalse(shownCandidates(controller).isEmpty)
    controller.viewWillDisappear(false)
  }

  /// 没有组字时内存警告照常清引擎缓存，键盘随后正常组字。
  func testAMemoryWarningWhileIdleLeavesTheKeyboardUsable() throws {
    let controller = composingKeyboard()
    let idle = try preedit(controller)

    controller.didReceiveMemoryWarning()
    for letter in ["N", "I"] { try press("字母 \(letter)", in: controller) }
    controller.view.layoutIfNeeded()
    XCTAssertNotEqual(try preedit(controller), idle)
    XCTAssertFalse(shownCandidates(controller).isEmpty)
    controller.viewWillDisappear(false)
  }

  /// 日志写明每次警告引擎缓存是当场清了还是留到组字结束：空闲时 `engine_cache=reset`；组字中 `engine_cache=deferred`，上屏后补清并写 `engine_cache_reset`。前后几行都带内存读数。
  func testTheMemoryWarningLinesTellWhenTheEngineCacheWasReleased() throws {
    let lines = try withSharedLog {
      let controller = composingKeyboard()
      controller.didReceiveMemoryWarning()
      for letter in ["N", "I", "H", "A", "O"] { try press("字母 \(letter)", in: controller) }
      controller.view.layoutIfNeeded()
      XCTAssertFalse(shownCandidates(controller).isEmpty)
      controller.didReceiveMemoryWarning()
      try tapCandidate(1, in: controller)
      controller.view.layoutIfNeeded()
      XCTAssertEqual(shownCandidates(controller), [], "selecting the whole word should end the composition")
      controller.viewWillDisappear(false)
    }
    let released = lines.filter { $0.contains("] memory_released ") }
    XCTAssertEqual(released.count, 2, "\(lines)")
    XCTAssertTrue(released.first?.contains(" engine_cache=reset ") == true, "\(released)")
    XCTAssertTrue(released.last?.contains(" engine_cache=deferred ") == true, "\(released)")
    let resets = lines.filter { $0.contains("] engine_cache_reset ") }
    XCTAssertEqual(resets.count, 1, "the deferred reset runs once, when the composition ends: \(lines)")
    if let reset = resets.first, let deferred = released.last {
      XCTAssertGreaterThan(lines.firstIndex(of: reset) ?? -1, lines.firstIndex(of: deferred) ?? .max)
    }
    for event in ["memory_warning", "memory_released", "engine_cache_reset"] {
      let values = try fields(event, in: lines)
      assertMemoryFields(values, event)
    }
  }

  // MARK: - 启动占用

  /// 按键盘自己写进诊断日志的读数，量出启动各阶段的 `phys_footprint`：引擎会话（`base` → `session`）、其余存储属性（→ `keyboard_loaded` 的 `mem`）、建界面（→ `keyboard_built`）、按屏幕宽度画出第一帧（→ `keyboard_shown`）。
  ///
  /// 模拟器的数字不是真机的数字：模拟器不设上限、`avail` 写成 `-`，内存页的计法也与设备不同，只用来看各阶段的比例和防止哪一段突然变大。单独跑这一条（`-only-testing`）得到的是冷进程的数；整套里跑时前面的用例已经映射过词库，引擎那一段会偏小。
  func testKeyboardLaunchFootprintIsLoggedPerStage() throws {
    let width = UIScreen.main.bounds.width
    let lines = try withSharedLog {
      let controller = KeyboardViewController()
      controller.loadViewIfNeeded()
      let window = UIWindow(frame: CGRect(x: 0, y: 0, width: width, height: 420))
      window.rootViewController = controller
      window.isHidden = false
      defer { window.isHidden = true }
      controller.viewWillAppear(false)
      window.layoutIfNeeded()
      // 提交一次 Core Animation 事务，让各视图真的画出位图，与系统显示键盘时一样。
      CATransaction.flush()
      controller.viewDidAppear(false)
      controller.viewWillDisappear(false)
    }
    let loaded = try fields("keyboard_loaded", in: lines)
    let built = try fields("keyboard_built", in: lines)
    let shown = try fields("keyboard_shown", in: lines)
    let focus = try fields("focus_in", in: lines)
    for (event, values) in [("keyboard_loaded", loaded), ("keyboard_built", built), ("keyboard_shown", shown), ("focus_in", focus)] {
      assertMemoryFields(values, event)
    }
    let base = try XCTUnwrap(loaded["base"].flatMap { UInt64($0) })
    let session = try XCTUnwrap(loaded["session"].flatMap { UInt64($0) })
    let afterLoad = try XCTUnwrap(loaded["mem"].flatMap { UInt64($0) })
    let afterBuild = try XCTUnwrap(built["mem"].flatMap { UInt64($0) })
    let afterShow = try XCTUnwrap(shown["mem"].flatMap { UInt64($0) })
    print("keyboard launch footprint (MiB, idiom=\(UIDevice.current.userInterfaceIdiom == .pad ? "pad" : "phone"), width=\(width)): base=\(base) session=\(session) loaded=\(afterLoad) built=\(afterBuild) shown=\(afterShow); engine=\(Int(session) - Int(base)) stored=\(Int(afterLoad) - Int(session)) ui=\(Int(afterBuild) - Int(afterLoad)) render=\(Int(afterShow) - Int(afterBuild))")
    XCTAssertGreaterThan(base, 0)
    XCTAssertLessThanOrEqual(base, session)
    // 2026-10-10 在 iOS 27.0 的 13 英寸 iPad Pro 模拟器上冷进程实测从 `base` 到 `keyboard_shown` 约 20 MiB；上限取它的三倍，只拦突然翻倍的那种回归。
    XCTAssertLessThan(afterShow - min(afterShow, base), 60,
      "the keyboard's launch grew past the regression budget; see the per-stage numbers above")
  }

  /// 默认 26 键冷启动时不急切创建手写面板（避免触发 ML Kit 容器初始化）、数字行与符号补充行，切入手写时才按需构建。
  func testColdStartDefersHandwritingAndHiddenNumberRowsUntilNeeded() throws {
    enableAllInputSchemes()
    let previousNumberRow = KeyboardLayoutPreference.defaults.object(forKey: "touch_number_row")
    let previousTabletFullKeys = KeyboardLayoutPreference.tabletFullKeys
    defer {
      if let previousNumberRow { KeyboardLayoutPreference.defaults.set(previousNumberRow, forKey: "touch_number_row") }
      else { KeyboardLayoutPreference.defaults.removeObject(forKey: "touch_number_row") }
      KeyboardLayoutPreference.tabletFullKeys = previousTabletFullKeys
    }
    KeyboardLayoutPreference.tabletFullKeys = false
    InputSchemePreference.scheme = .quanpin

    let controller = KeyboardViewController()
    controller.loadViewIfNeeded()
    controller.view.frame = CGRect(x: 0, y: 0, width: 390, height: KeyboardViewController.defaultKeyboardHeight)
    controller.viewWillAppear(false)
    controller.view.layoutIfNeeded()

    let initialNodes = descendants(controller.view)
    XCTAssertFalse(initialNodes.contains { $0 is HandwritingInputView }, "26 键冷启动不应提前构造手写面板")
    XCTAssertFalse(initialNodes.contains { $0.accessibilityIdentifier == "symbolExtraRow" }, "未开启数字行时不应提前构造符号补充行")
    XCTAssertFalse(initialNodes.contains { $0.accessibilityIdentifier == "symbolLayerRow0" }, "冷启动不应提前构造 123 符号层")
    controller.viewWillDisappear(false)

    // 切到手写方案后，手写面板应按需构造并进入视图树。
    InputSchemePreference.scheme = .handwriting
    let handwritingController = KeyboardViewController()
    handwritingController.loadViewIfNeeded()
    handwritingController.view.frame = CGRect(x: 0, y: 0, width: 390, height: KeyboardViewController.defaultKeyboardHeight)
    handwritingController.viewWillAppear(false)
    handwritingController.view.layoutIfNeeded()
    XCTAssertTrue(descendants(handwritingController.view).contains { $0 is HandwritingInputView }, "切入手写方案时应按需构建手写面板")
    handwritingController.viewWillDisappear(false)
  }

  /// 内存告警时应清空按键放大预览复用池，避免空闲预览气泡常驻图层内存。
  func testMemoryWarningClearsKeyPressPreviewPool() throws {
    guard UIDevice.current.userInterfaceIdiom == .phone else {
      throw XCTSkip("按键放大预览仅在 iPhone 上启用")
    }
    let defaults = KeyboardFeedbackPreference.defaults
    let previousPreview = defaults.object(forKey: KeyboardFeedbackPreference.keyPreviewKey)
    defer {
      if let previousPreview { defaults.set(previousPreview, forKey: KeyboardFeedbackPreference.keyPreviewKey) }
      else { defaults.removeObject(forKey: KeyboardFeedbackPreference.keyPreviewKey) }
      KeyboardKeyButton.clearCachesForMemoryPressure()
    }
    defaults.set(true, forKey: KeyboardFeedbackPreference.keyPreviewKey)
    KeyboardKeyButton.clearCachesForMemoryPressure()

    let controller = composingKeyboard()
    let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 420))
    window.rootViewController = controller
    window.isHidden = false
    defer {
      controller.viewWillDisappear(false)
      window.isHidden = true
      window.rootViewController = nil
    }
    window.layoutIfNeeded()

    let letterKey = try XCTUnwrap(
      descendants(controller.view).first { $0.accessibilityLabel == "字母 A" } as? KeyboardKeyButton,
      "未找到字母 A 按键")
    letterKey.isHighlighted = true
    letterKey.isHighlighted = false
    XCTAssertGreaterThan(KeyboardKeyButton.previewPoolCount, 0, "松手后按键预览气泡应进入复用池")

    controller.didReceiveMemoryWarning()
    XCTAssertEqual(KeyboardKeyButton.previewPoolCount, 0, "内存告警后应清空按键预览复用池")
  }

  /// 内存告警时已隐藏的手写面板应从视图树卸载并释放，再次切回手写时按需重建。
  func testMemoryWarningReleasesHiddenHandwritingPanelAndRebuildsOnDemand() throws {
    enableAllInputSchemes()
    InputSchemePreference.scheme = .handwriting
    let controller = KeyboardViewController()
    weak var releasedPanel: UIView?
    autoreleasepool {
      controller.loadViewIfNeeded()
      controller.view.frame = CGRect(x: 0, y: 0, width: 390, height: KeyboardViewController.defaultKeyboardHeight)
      controller.viewWillAppear(false)
      controller.view.layoutIfNeeded()

      let panel = descendants(controller.view).first { $0 is HandwritingInputView }
      XCTAssertNotNil(panel, "手写方案激活时应存在手写面板")
      releasedPanel = panel

      // 切回拼音使手写面板隐藏，再触发内存告警卸载它。
      InputSchemePreference.scheme = .quanpin
      controller.viewWillAppear(false)
      controller.view.layoutIfNeeded()
      controller.didReceiveMemoryWarning()
      controller.view.layoutIfNeeded()
    }
    RunLoop.main.run(until: Date().addingTimeInterval(0.05))
    XCTAssertFalse(descendants(controller.view).contains { $0 is HandwritingInputView }, "内存告警应卸载已隐藏的手写面板")
    XCTAssertNil(releasedPanel, "卸载后的手写面板实例应被释放")

    // 再次切回手写方案时应按需重建手写面板且保持可用。
    InputSchemePreference.scheme = .handwriting
    controller.viewWillAppear(false)
    controller.view.layoutIfNeeded()
    let rebuiltPanel = descendants(controller.view).first { $0 is HandwritingInputView }
    XCTAssertNotNil(rebuiltPanel, "重新切入手写方案时应按需重建手写面板")
    XCTAssertFalse(rebuiltPanel?.isHidden ?? true, "重建后的手写面板应处于可见状态")
    controller.viewWillDisappear(false)
  }

  #if GLIDE_ENGINE_LINKED
  /// GlideBeam 句柄按需释放后应立即可见为未就绪、重复释放安全幂等，且后续按需重新加载可恢复可用。
  func testGlideBeamEngineReleasesAndReloadsCleanly() {
    defer { GlideBeamEngine.shared.releaseForMemoryPressureSync() }
    GlideBeamEngine.shared.prepareAndWait()
    let loadedInitially = GlideBeamEngine.shared.isReady

    GlideBeamEngine.shared.releaseForMemoryPressureSync()
    XCTAssertFalse(GlideBeamEngine.shared.isReady, "释放后 GlideBeam 应立即可见为未就绪")

    // 幂等性校验：已释放状态下重复释放不应崩溃。
    GlideBeamEngine.shared.releaseForMemoryPressureSync()
    XCTAssertFalse(GlideBeamEngine.shared.isReady)

    if loadedInitially {
      GlideBeamEngine.shared.prepareAndWait()
      XCTAssertTrue(GlideBeamEngine.shared.isReady, "释放后再次预热应能干净重载 GlideBeam 词典")
    }
  }
  #endif

  // MARK: - 重新加载

  /// 未进入窗口的键盘也会在布局偏好和方案切换后销毁，不能把整套约束迁移成非法的布局引擎。
  func testUnpresentedKeyboardsReleaseViewsAfterCompositionAndLayoutChanges() throws {
    enableAllInputSchemes()
    let previousSpacing = KeyboardLayoutPreference.keySpacing
    defer { KeyboardLayoutPreference.keySpacing = previousSpacing }
    for iteration in 0..<12 {
      for scheme in [ChineseInputScheme.quanpin, .nineKey] {
        InputSchemePreference.scheme = scheme
        weak var released: KeyboardViewController?
        var keyboardViews: [WeakView] = []
        try autoreleasepool {
          let controller = KeyboardViewController()
          released = controller
          controller.loadViewIfNeeded()
          if scheme == .quanpin {
            try press("字母 N", in: controller)
          } else {
            let key = try XCTUnwrap(descendants(controller.view).first {
              $0.accessibilityIdentifier == "nineKey6"
            } as? UIButton)
            key.sendActions(for: .primaryActionTriggered)
          }
          KeyboardLayoutPreference.keySpacing = iteration.isMultiple(of: 2) ? 4 : 7
          controller.viewWillAppear(false)
          keyboardViews = controller.view.subviews
            .filter { !String(describing: type(of: $0)).hasPrefix("_UIInputViewContent") }
            .flatMap { descendants($0) }
            .map(WeakView.init)
        }
        XCTAssertNil(released, "第 \(iteration) 轮的 \(scheme) 控制器未释放")
        XCTAssertFalse(keyboardViews.isEmpty)
        XCTAssertTrue(keyboardViews.allSatisfy { $0.view == nil }, "第 \(iteration) 轮的 \(scheme) 键盘视图未释放")
      }
    }
  }

  /// 系统每换一个宿主应用、每弹出一次键盘就新建一个 `KeyboardViewController`，旧的那个连同根视图和整套键盘视图要真的释放。`UIInputView` 自己释放不掉（iOS 18 和 27 都是），根视图若是它，挂在下面的视图跟着留下：2026-11-02 在 iPhone 17 上同一个键盘进程里每重新加载一次键盘，`keyboard_loaded` 的 `base=` 就涨 10 MB 左右，五六次后碰到 176 MB 的上限被系统结束。只摘子视图也不够，留下的根视图带着布局引擎的存储表，每个 400–500 KB，iPhone XR 上弹出、收起 50 次后被系统结束（#10944，见 `KeyboardInputView`）。
  func testADismissedKeyboardControllerReleasesItsViews() {
    weak var released: KeyboardViewController?
    weak var root: UIView?
    var keyboardViews: [WeakView] = []
    autoreleasepool {
      let controller = presentAndDismiss()
      released = controller
      root = controller.view
      keyboardViews = descendants(controller.view).map(WeakView.init)
    }
    // 主线程上排着的回调都是弱引用，跑一轮让它们结束。
    RunLoop.main.run(until: Date().addingTimeInterval(0.3))
    XCTAssertNil(released, "the keyboard controller outlived its dismissal")
    XCTAssertNil(root, "the keyboard's root view outlived its controller, and with it the layout engine that held every keyboard constraint")
    XCTAssertGreaterThan(keyboardViews.count, 1)
    let alive = keyboardViews.compactMap(\.view).map { String(describing: type(of: $0)) }
    XCTAssertEqual(alive, [], "keyboard views outlived their controller")
  }

  /// 在窗口里弹出、收起三十次，堆上的占用不随次数上涨（#10944）。根视图释放不掉时，每次留下一个布局引擎和它为整套键盘约束长出来的存储表，这里每次多 300 KB 上下；`footprint` 粒度太粗、又混着词库映射，量不出这一点，所以量 `malloc_zone_statistics` 的在用字节。前五次建进程级的缓存（词库、字体、皮肤、重排器），从第六次起比较。
  func testPresentingTheKeyboardInAWindowThirtyTimesKeepsTheHeapFlat() {
    assertPresentationHeapStaysFlat(intrinsicOnly: false)
  }

  func testIntrinsicOnlyHeightPresentationThirtyTimesKeepsTheHeapFlat() {
    assertPresentationHeapStaysFlat(intrinsicOnly: true)
  }

  private func assertPresentationHeapStaysFlat(intrinsicOnly: Bool) {
    func heapInUse() -> Int {
      var statistics = malloc_statistics_t()
      malloc_zone_statistics(nil, &statistics)
      return statistics.size_in_use
    }
    let width = UIScreen.main.bounds.width
    var samples: [Int] = []
    for _ in 0..<30 {
      autoreleasepool {
        let controller = KeyboardViewController()
        if intrinsicOnly {
          controller.configureTopBandCoordinator()
          controller.topBandCoordinator?.useSystemHeightNegotiation = true
          controller.topBandCoordinator?.useIntrinsicHeightOnly = true
        }
        controller.loadViewIfNeeded()
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: width, height: 420))
        window.rootViewController = controller
        window.isHidden = false
        controller.viewWillAppear(false)
        window.layoutIfNeeded()
        CATransaction.flush()
        controller.viewDidAppear(false)
        controller.viewWillDisappear(false)
        controller.viewDidDisappear(false)
        window.isHidden = true
        window.rootViewController = nil
      }
      RunLoop.main.run(until: Date().addingTimeInterval(0.1))
      samples.append(heapInUse())
    }
    // 单次读数会因为别的缓存来回跳 1–2 MiB，所以取第六次起的最小二乘斜率，不拿首尾两次相减。
    let points = samples.dropFirst(5).enumerated().map { (Double($0.offset), Double($0.element)) }
    let meanX = points.map(\.0).reduce(0, +) / Double(points.count)
    let meanY = points.map(\.1).reduce(0, +) / Double(points.count)
    let slope = points.map { ($0.0 - meanX) * ($0.1 - meanY) }.reduce(0, +) / points.map { ($0.0 - meanX) * ($0.0 - meanX) }.reduce(0, +)
    let perCycle = Int(slope) >> 10
    print("keyboard presentation heap in use KiB: \(samples.map { $0 >> 10 }), \(perCycle) KiB per presentation")
    XCTAssertLessThan(perCycle, 100, "each presentation left \(perCycle) KiB on the heap: \(samples.map { $0 >> 10 })")
  }

  /// 连续十次加载再收起键盘，占用不随次数上涨。修复前模拟器上每次涨 7 到 8 MiB（十次 38 → 109 MiB），修复后 26 → 28 MiB。第一次加载会建进程级的缓存（词库映射、字体、皮肤），从第二次起比较；阈值远小于泄漏一个控制器的量。
  func testReloadingTheKeyboardTenTimesDoesNotAccumulateMemory() {
    var samples: [UInt64] = []
    for _ in 0..<10 {
      autoreleasepool { _ = presentAndDismiss() }
      RunLoop.main.run(until: Date().addingTimeInterval(0.1))
      samples.append(DiagnosticLog.MemorySample.current().footprint)
    }
    let mebibytes = samples.map(DiagnosticLog.MemorySample.mebibytes)
    print("keyboard reload footprint MiB: \(mebibytes)")
    let growth = Int64(samples[9]) - Int64(samples[1])
    XCTAssertLessThan(growth, 8 << 20, "footprint grew \(growth >> 20) MiB over eight reloads: \(mebibytes)")
  }

  /// Isolates the system shell from all iBoard keys, layers, candidates and constraints.
  func testMeasureBareNativeInputViewRetention() {
    func heapBytes() -> Double {
      var stats = malloc_statistics_t()
      malloc_zone_statistics(nil, &stats)
      return Double(stats.size_in_use)
    }
    func sample(_ mode: Int) -> (Int, Int) {
      var views: [WeakView] = []
      var heaps: [Double] = []
      for _ in 0..<30 {
        autoreleasepool {
          let canvas = CGRect(x: 0, y: 0, width: 390, height: 284)
          let view: UIView
          if mode == 0 {
            view = UIView(frame: canvas)
          } else {
            let input = UIInputView(frame: canvas, inputViewStyle: .default)
            input.allowsSelfSizing = true
            view = input
          }
          views.append(WeakView(view))
          if mode != 1 {
            let window = UIWindow(frame: canvas)
            var detachableContent: UIView?
            if mode >= 3 {
              let content = UIView(frame: canvas)
              content.translatesAutoresizingMaskIntoConstraints = mode == 3
              let keys = UIStackView()
              keys.axis = .vertical
              keys.distribution = .fillEqually
              keys.translatesAutoresizingMaskIntoConstraints = false
              content.addSubview(keys)
              NSLayoutConstraint.activate([
                keys.leadingAnchor.constraint(equalTo: content.leadingAnchor),
                keys.trailingAnchor.constraint(equalTo: content.trailingAnchor),
                keys.topAnchor.constraint(equalTo: content.topAnchor),
                keys.bottomAnchor.constraint(equalTo: content.bottomAnchor),
              ])
              for _ in 0..<5 {
                let row = UIStackView()
                row.distribution = .fillEqually
                for i in 0..<10 {
                  let key = UIButton(type: .system)
                  key.setTitle(String(i), for: .normal)
                  row.addArrangedSubview(key)
                }
                keys.addArrangedSubview(row)
              }
              view.addSubview(content)
              detachableContent = content
            }
            if mode >= 2, let input = view as? UIInputView {
              let controller = UIInputViewController()
              controller.inputView = input
              window.rootViewController = controller
            } else {
              let controller = UIViewController()
              controller.view = view
              window.rootViewController = controller
            }
            window.isHidden = false
            window.layoutIfNeeded()
            CATransaction.flush()
            window.isHidden = true
            detachableContent?.removeFromSuperview()
            window.rootViewController = nil
          }
        }
        RunLoop.main.run(until: Date().addingTimeInterval(0.07))
        heaps.append(heapBytes())
      }
      let settled = Array(heaps.dropFirst(5))
      let xMean = Double(settled.count - 1) / 2
      let yMean = settled.reduce(0, +) / Double(settled.count)
      let a = settled.enumerated().reduce(0.0) { $0 + (Double($1.offset) - xMean) * ($1.element - yMean) }
      let b = settled.indices.reduce(0.0) { $0 + pow(Double($1) - xMean, 2) }
      return (Int(a / b / 1024), views.compactMap(\.view).count)
    }
    let baseline = sample(0)
    let unattached = sample(1)
    let attached = sample(2)
    let framed = sample(3)
    let noTranslation = sample(4)
    print("BARE_INPUT_VIEW probe plain KiB/retained=\(baseline) unattached native=\(unattached) presented native=\(attached) mounted keys with frame translation=\(framed) mounted keys without translation=\(noTranslation)")
    XCTAssertEqual(baseline.1, 0, "probe must release its plain-view control")
  }

  /// Diagnosis only: mount the real key tree on a bare native shell without changing the live controller.
  func testMeasureNativeShellWithRealKeyboardStages() {
    func heapBytes() -> Double {
      var stats = malloc_statistics_t()
      malloc_zone_statistics(nil, &stats)
      return Double(stats.size_in_use)
    }
    func sample(_ mode: Int) -> (Int, Int, Int) {
      var shells: [WeakView] = []
      var contents: [WeakView] = []
      var heaps: [Double] = []
      for _ in 0..<30 {
        autoreleasepool {
          let canvas = CGRect(x: 0, y: 0, width: 390, height: 284)
          let keyboard = KeyboardViewController()
          keyboard.loadViewIfNeeded()
          let content = keyboard.view!
          contents.append(WeakView(content))
          let shell = UIInputView(frame: canvas, inputViewStyle: .default)
          shell.allowsSelfSizing = true
          shells.append(WeakView(shell))
          let host: UIInputViewController = mode >= 5 ? keyboard : UIInputViewController()
          host.inputView = shell
          let window = UIWindow(frame: canvas)
          window.rootViewController = host
          if mode == 4 {
            // Pre-layout, even though we will subsequently reparent the real content view.
            content.frame = canvas
            content.layoutIfNeeded()
          }
          if mode > 0 {
            content.translatesAutoresizingMaskIntoConstraints = true
            content.frame = canvas
            shell.addSubview(content)
          }
          if mode > 1 {
            window.isHidden = false
            if mode >= 3 { keyboard.viewWillAppear(false) }
            window.layoutIfNeeded()
            CATransaction.flush()
            if mode >= 3 {
              keyboard.viewDidAppear(false)
              keyboard.viewWillDisappear(false)
              keyboard.viewDidDisappear(false)
            }
          }
          if mode != 6 { content.removeFromSuperview() }
          window.isHidden = true
          window.rootViewController = nil
          if mode == 6 { content.removeFromSuperview() }
        }
        RunLoop.main.run(until: Date().addingTimeInterval(0.10))
        heaps.append(heapBytes())
      }
      let settled = Array(heaps.dropFirst(5))
      let xMean = Double(settled.count - 1) / 2
      let yMean = settled.reduce(0, +) / Double(settled.count)
      let a = settled.enumerated().reduce(0.0) { $0 + (Double($1.offset) - xMean) * ($1.element - yMean) }
      let b = settled.indices.reduce(0.0) { $0 + pow(Double($1) - xMean, 2) }
      return (Int(a / b / 1024), shells.compactMap(\.view).count, contents.compactMap(\.view).count)
    }
    let stages = [(0, "separate"), (1, "mounted only"), (2, "laid out"), (3, "full lifecycle"), (4, "pre-layout then full lifecycle"), (5, "same controller early detach"), (6, "same controller late detach")]
    for (mode, name) in stages {
      let value = sample(mode)
      print("REAL_NATIVE_SHELL \(name) KiB/retainedShells/retainedContents=\(value)")
      XCTAssertEqual(value.2, 0, "the real content tree should not outlive its controller")
    }
  }

  /// 不挂窗口，手动成对驱动两轮出现和消失，不与系统自动回调叠加。
  func testNativeSizingReattachesAndAcceptsInputAfterDismissal() throws {
    let observing = KeyboardTopBand.shared.observesArbiter
    defer { KeyboardTopBand.shared.observesArbiter = observing }
    KeyboardTopBand.shared.observesArbiter = false
    enableAllInputSchemes()
    InputSchemePreference.scheme = .quanpin
    let controller = KeyboardViewController()
    controller.nativeSizingForTesting = true
    controller.configureTopBandCoordinator()
    controller.topBandCoordinator?.useSystemHeightNegotiation = true
    controller.topBandCoordinator?.useIntrinsicHeightOnly = true
    controller.loadViewIfNeeded()
    let shell = try XCTUnwrap(controller.view as? ValidationKeyboardSizingShell)
    let content = try XCTUnwrap(controller.keyboardLayoutSurface as? KeyboardInputView)
    XCTAssertTrue(controller.inputView === shell)
    XCTAssertTrue(shell.allowsSelfSizing)
    XCTAssertTrue(content.translatesAutoresizingMaskIntoConstraints)
    XCTAssertTrue(controller.keyboardFrameGuide.owningView === content)
    let root = try XCTUnwrap(controller.keyboardRoot)
    XCTAssertTrue(root.superview === content)
    XCTAssertEqual(content.constraints.filter { $0.identifier == "keyboardHeight" }.count, 1)
    for width: CGFloat in [390, 440] {
      XCTAssertTrue(content.superview === shell)
      let lastFrame = content.frame
      XCTAssertGreaterThan(lastFrame.height, 0)
      for placeholder: CGFloat in [UIScreen.main.bounds.height, 0] {
        shell.frame = CGRect(x: 0, y: 0, width: width, height: placeholder)
        shell.setNeedsLayout()
        shell.layoutIfNeeded()
        XCTAssertEqual(content.frame, lastFrame)
      }
      // 进场回调到达时外壳仍为零高；之后以真实高度恢复，不再调用任何进场方法。
      controller.beginAppearanceTransition(true, animated: false)
      controller.endAppearanceTransition()
      XCTAssertTrue(content.superview === shell)
      XCTAssertGreaterThan(content.bounds.height, 0)
      shell.frame = CGRect(x: 0, y: 0, width: width, height: shell.targetKeyboardHeight)
      shell.setNeedsLayout()
      shell.layoutIfNeeded()
      XCTAssertTrue(controller.isPresented)
      XCTAssertTrue(controller.keyboardRoot === root)
      XCTAssertTrue(controller.inputView === shell)
      XCTAssertTrue(content.superview === shell)
      let actualKey = try XCTUnwrap(descendants(root).first { $0.accessibilityLabel == "字母 N" } as? UIButton)
      XCTAssertGreaterThan(root.bounds.height, 0)
      XCTAssertGreaterThan(actualKey.bounds.width, 0)
      XCTAssertGreaterThan(actualKey.bounds.height, 0)
      XCTAssertTrue(content.bounds.intersects(actualKey.convert(actualKey.bounds, to: content)))
      // 目标高度可能包含半点，按物理像素核对内容外框。
      XCTAssertEqual(content.frame.origin, shell.bounds.origin)
      XCTAssertEqual(content.frame.width, shell.bounds.width)
      XCTAssertEqual(content.frame.height, shell.bounds.height, accuracy: 1 / max(1, shell.traitCollection.displayScale))
      let height = content.targetKeyboardHeight
      XCTAssertGreaterThan(height, 0)
      XCTAssertEqual(shell.intrinsicContentSize.height, height)
      XCTAssertEqual(shell.systemLayoutSizeFitting(.zero).height, height)
      XCTAssertEqual(shell.systemLayoutSizeFitting(
        CGSize(width: width + 8, height: 0), withHorizontalFittingPriority: .required,
        verticalFittingPriority: .fittingSizeLevel), CGSize(width: width + 8, height: height))
      XCTAssertEqual(controller.preferredContentSize.height, 0)
      controller.showSymbolPanel()
      XCTAssertTrue(controller.symbolPanel?.superview === content)
      controller.closeKeyboardPicker(animateCandidatePanel: false)
      let before = try preedit(controller)
      for letter in ["N", "I"] { try press("字母 \(letter)", in: controller) }
      shell.layoutIfNeeded()
      XCTAssertNotEqual(try preedit(controller), before)
      XCTAssertFalse(shownCandidates(controller).isEmpty)
      try tapCandidate(1, in: controller)
      controller.beginAppearanceTransition(false, animated: false)
      controller.endAppearanceTransition()
      XCTAssertFalse(controller.isPresented)
      // 真实宿主可能复用壳而省略下一次进场；这里不能靠 viewWillAppear 补救。
      XCTAssertTrue(controller.inputView === shell && content.superview === shell)
      XCTAssertTrue(root.superview === content && actualKey.isDescendant(of: root))
      XCTAssertEqual(shell.subviews.filter { $0 === content }.count, 1)
      XCTAssertEqual(shell.intrinsicContentSize.height, content.targetKeyboardHeight)
    }
  }

  /// 测试夹具不换根、不拆树。控制器存活时仍挂载，销毁后再验证整棵按键树已释放。
  func testPresentingTheNativeSizingKeyboardThirtyTimesKeepsTheHeapFlat() throws {
    try measureMatchedScene([.integrated], enforceGate: true)
  }

  /// 同一窗口场景、同一控制器、同一棵普通键盘视图。只改变加载后是否补上原生外壳。
  func testMatchedScenePresentationHeapPlainAndLateNativeShell() throws {
    try measureMatchedScene([.plain, .lateShell], enforceGate: true)
  }

  /// 只向系统返回已知高度，不把拟合请求传进按键树。
  private final class CachedSizingShell: UIInputView {
    private let cachedHeight: CGFloat = 284

    override var intrinsicContentSize: CGSize {
      CGSize(width: UIView.noIntrinsicMetric, height: cachedHeight)
    }

    override func systemLayoutSizeFitting(_ targetSize: CGSize) -> CGSize {
      CGSize(width: targetSize.width > 0 ? targetSize.width : bounds.width, height: cachedHeight)
    }

    override func systemLayoutSizeFitting(
      _ targetSize: CGSize, withHorizontalFittingPriority horizontal: UILayoutPriority,
      verticalFittingPriority vertical: UILayoutPriority
    ) -> CGSize {
      CGSize(width: horizontal == .required ? targetSize.width : bounds.width, height: cachedHeight)
    }
  }

  private enum MatchedRoot: String {
    case plain, lateShell, cachedFitting, flexibleFrame, integrated
  }

  /// 诊断时分别只加缓存测量或宽高跟随，不把探索组当成普通根的回归门槛。
  func testMeasureMatchedSceneLateShellFittingAndAutoresizing() throws {
    try measureMatchedScene([.lateShell, .cachedFitting, .flexibleFrame], enforceGate: false)
  }

  private func measureMatchedScene(_ modes: [MatchedRoot], enforceGate: Bool) throws {
    let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let previousWindow = scene.windows.first(where: \.isKeyWindow)
    let observing = KeyboardTopBand.shared.observesArbiter
    defer {
      KeyboardTopBand.shared.observesArbiter = observing
      previousWindow?.makeKey()
    }
    KeyboardTopBand.shared.observesArbiter = false
    let frame = CGRect(x: 0, y: 0, width: scene.screen.bounds.width, height: 420)
    func settle(until completed: () -> Bool) {
      let deadline = Date().addingTimeInterval(0.5)
      while !completed() && Date() < deadline {
        RunLoop.main.run(until: Date().addingTimeInterval(0.01))
      }
    }

    for variant in modes {
      let lateShell = variant != .plain && variant != .integrated
      let mode = variant.rawValue
      var heaps: [Double] = []
      var shells: [WeakView] = []
      var retainedControllers = 0, retainedContents = 0, retainedRoots = 0, retainedKeys = 0
      for cycle in 1...30 {
        weak var releasedController: KeyboardViewController?
        weak var releasedContent: KeyboardInputView?
        weak var releasedRoot: UIView?
        var keys: [WeakView] = []
        try autoreleasepool {
          let controller = KeyboardViewController()
          controller.nativeSizingForTesting = variant == .integrated
          controller.configureTopBandCoordinator()
          controller.topBandCoordinator?.useSystemHeightNegotiation = true
          controller.topBandCoordinator?.useIntrinsicHeightOnly = true
          controller.loadViewIfNeeded()
          let content = try XCTUnwrap(controller.keyboardLayoutSurface as? KeyboardInputView)
          releasedController = controller
          releasedContent = content
          if lateShell {
            let shell: UIInputView = variant == .cachedFitting
              ? CachedSizingShell(frame: frame, inputViewStyle: .default)
              : UIInputView(frame: frame, inputViewStyle: .default)
            shell.allowsSelfSizing = true
            controller.inputView = shell
            XCTAssertTrue(controller.view === shell)
            shells.append(WeakView(shell))
          }
          if variant == .integrated {
            let shell = try XCTUnwrap(controller.view as? ValidationKeyboardSizingShell)
            XCTAssertTrue(controller.inputView === shell && shell.allowsSelfSizing)
            XCTAssertTrue(controller.keyboardFrameGuide.owningView === content)
            XCTAssertTrue(content.superview === shell)
            shells.append(WeakView(shell))
          } else {
            content.translatesAutoresizingMaskIntoConstraints = true
            if variant == .flexibleFrame { content.autoresizingMask = [.flexibleWidth, .flexibleHeight] }
            content.frame = frame
            if lateShell { controller.view.addSubview(content) }
          }
          let window = UIWindow(frame: frame)
          window.windowScene = scene
          window.rootViewController = controller
          window.makeKeyAndVisible()
          window.layoutIfNeeded()
          CATransaction.flush()
          settle { controller.appearedInWindow }
          XCTAssertTrue(controller.appearedInWindow && controller.isPresented)
          XCTAssertTrue(content.window === window)
          XCTAssertTrue(variant == .plain ? content === controller.view : content.superview === controller.view)
          let root = try XCTUnwrap(controller.keyboardRoot)
          releasedRoot = root
          XCTAssertTrue(root.window === window && root.isDescendant(of: content))
          XCTAssertGreaterThan(root.bounds.height, 0)
          keys = descendants(root).filter { $0 is KeyboardKeyButton && $0.window === window }.map(WeakView.init)
          XCTAssertFalse(keys.isEmpty)
          if variant == .integrated {
            let shell = try XCTUnwrap(controller.view as? ValidationKeyboardSizingShell)
            let height = try XCTUnwrap(controller.keyboardHeightConstraint).constant
            XCTAssertGreaterThan(height, 0)
            XCTAssertEqual(content.targetKeyboardHeight, height, accuracy: 0.01)
            XCTAssertEqual(shell.intrinsicContentSize.height, height, accuracy: 0.01)
            XCTAssertEqual(shell.systemLayoutSizeFitting(.zero).height, height, accuracy: 0.01)
            XCTAssertTrue(root.window === window)
          }
          if variant == .cachedFitting {
            let shell = try XCTUnwrap(controller.view as? CachedSizingShell)
            XCTAssertTrue(controller.inputView === shell)
            XCTAssertGreaterThan(shell.bounds.width, 0)
            XCTAssertEqual(shell.intrinsicContentSize.height, 284)
            XCTAssertEqual(shell.systemLayoutSizeFitting(.zero), CGSize(width: shell.bounds.width, height: 284))
            let requestedWidth = shell.bounds.width + 8
            XCTAssertEqual(shell.systemLayoutSizeFitting(
              CGSize(width: requestedWidth, height: 0), withHorizontalFittingPriority: .required,
              verticalFittingPriority: .fittingSizeLevel), CGSize(width: requestedWidth, height: 284))
            XCTAssertTrue(root.window === window && content.superview === shell)
            XCTAssertGreaterThan(root.bounds.height, 0)
          }
          if lateShell {
            content.removeFromSuperview()
            XCTAssertNil(content.superview)
          }
          window.rootViewController = nil
          settle { !controller.isPresented && controller.view.window == nil }
          if variant == .integrated {
            XCTAssertTrue(content.superview === controller.view)
            XCTAssertTrue(root.isDescendant(of: content))
            XCTAssertNil(content.window)
          }
          XCTAssertFalse(controller.isPresented)
          XCTAssertNil(controller.view.window)
          window.isHidden = true
        }
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        if releasedController != nil { retainedControllers += 1 }
        if releasedContent != nil { retainedContents += 1 }
        if releasedRoot != nil { retainedRoots += 1 }
        retainedKeys += keys.filter { $0.view != nil }.count
        XCTAssertNil(releasedController, "\(mode) \(cycle): controller")
        XCTAssertNil(releasedContent, "\(mode) \(cycle): content")
        XCTAssertNil(releasedRoot, "\(mode) \(cycle): keyboard root")
        XCTAssertTrue(keys.allSatisfy { $0.view == nil }, "\(mode) \(cycle): keys")
        var stats = malloc_statistics_t()
        malloc_zone_statistics(nil, &stats)
        heaps.append(Double(stats.size_in_use))
      }
      // 与原门槛相同：前五轮预热，余下 25 轮对在用字节做最小二乘拟合。
      let settled = Array(heaps.dropFirst(5))
      let meanX = Double(settled.count - 1) / 2
      let meanY = settled.reduce(0, +) / Double(settled.count)
      let a = settled.enumerated().reduce(0.0) { $0 + (Double($1.offset) - meanX) * ($1.element - meanY) }
      let b = settled.indices.reduce(0.0) { $0 + pow(Double($1) - meanX, 2) }
      let perCycle = a / b / 1024
      print("MATCHED_SCENE \(mode) KiB/cycle=\(perCycle) retained controllers=\(retainedControllers) contents=\(retainedContents) roots=\(retainedRoots) keys=\(retainedKeys) shells=\(shells.compactMap(\.view).count)/\(shells.count) heapKiB=\(heaps.map { Int($0) >> 10 })")
      if enforceGate {
        XCTAssertLessThan(perCycle, 100, "\(mode): \(perCycle) KiB per presentation")
      } else {
        print("MATCHED_SCENE \(mode) diagnostic below100=\(perCycle < 100)")
      }
    }
  }

  private struct WeakView {
    weak var view: UIView?
    init(_ view: UIView) { self.view = view }
  }

  /// 照系统的顺序走一遍：建控制器、加载视图、出现、收起。
  private func presentAndDismiss() -> KeyboardViewController {
    let controller = KeyboardViewController()
    controller.loadViewIfNeeded()
    controller.view.frame = CGRect(x: 0, y: 0, width: 390, height: KeyboardViewController.defaultKeyboardHeight)
    controller.viewWillAppear(false)
    controller.view.layoutIfNeeded()
    controller.viewDidAppear(false)
    controller.viewWillDisappear(false)
    controller.viewDidDisappear(false)
    return controller
  }
}
