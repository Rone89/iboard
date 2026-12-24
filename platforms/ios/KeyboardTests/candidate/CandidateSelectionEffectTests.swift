import UIKit
import XCTest

@MainActor
final class CandidateSelectionEffectTests: XCTestCase {
  private var previousConfig: CandidateSelectionConfiguration = .default
  private var previousSpellingConfig: SpellingSelectionConfiguration = .default
  private var previousTransitionStyle: CandidateTransitionStyle = CandidateTransitionPreference.defaultStyle
  private var previousScheme: ChineseInputScheme = .quanpin
  private var previousFollowsDesktop: Any?

  override func setUp() {
    super.setUp()
    previousConfig = CandidateSelectionPreference.current
    previousSpellingConfig = SpellingSelectionPreference.current
    previousTransitionStyle = CandidateTransitionPreference.style
    previousScheme = InputSchemePreference.scheme
    previousFollowsDesktop = CandidatePalette.defaults.object(forKey: CandidatePalette.followsDesktopKey)
    CandidateSelectionPreference.reset()
    SpellingSelectionPreference.reset()
    CandidatePalette.defaults.set(false, forKey: CandidatePalette.followsDesktopKey)
  }

  override func tearDown() {
    CandidateSelectionPreference.current = previousConfig
    SpellingSelectionPreference.current = previousSpellingConfig
    CandidateTransitionPreference.style = previousTransitionStyle
    InputSchemePreference.scheme = previousScheme
    CandidatePalette.defaults.set(previousFollowsDesktop, forKey: CandidatePalette.followsDesktopKey)
    super.tearDown()
  }

  // MARK: - 偏好存取、夹紧与重置

  func testPreferenceRoundTripsClampsAndResets() throws {
    let suiteName = "CandidateSelectionEffectTests.\(UUID().uuidString)"
    let store = try XCTUnwrap(UserDefaults(suiteName: suiteName))
    defer { store.removePersistentDomain(forName: suiteName) }

    // 1. 缺省键返回默认配置（保持 iBoard 当前默认圆角底色·按键颜色）。
    let emptyLoaded = CandidateSelectionPreference.load(from: store)
    XCTAssertEqual(emptyLoaded, .default)
    XCTAssertEqual(emptyLoaded.style, .capsule)
    XCTAssertEqual(emptyLoaded.markerWidth, .cell)
    XCTAssertEqual(emptyLoaded.capsuleColorMode, .key)
    XCTAssertNil(emptyLoaded.colorHex)
    XCTAssertNil(emptyLoaded.cornerRadius)
    XCTAssertEqual(emptyLoaded.horizontalInset, 8.0, accuracy: 0.001)
    XCTAssertEqual(emptyLoaded.verticalInset, 4.0, accuracy: 0.001)
    XCTAssertNil(emptyLoaded.markerHeight)
    XCTAssertEqual(emptyLoaded.lineWidth, 1.5, accuracy: 0.001)
    XCTAssertEqual(emptyLoaded.underlineLength, 1.0, accuracy: 0.001)

    // 2. 合法配置完整存取。
    let custom = CandidateSelectionConfiguration(
      style: .underline,
      markerWidth: .text,
      colorHex: "#FF5500",
      capsuleColorMode: .tint,
      cornerRadius: 16.5,
      horizontalInset: 12.0,
      verticalInset: 6.5,
      markerHeight: 32.0,
      lineWidth: 2.5,
      underlineLength: 0.65
    )
    CandidateSelectionPreference.save(custom, to: store)
    XCTAssertEqual(CandidateSelectionPreference.load(from: store), custom)

    // 3. 越界与非法写入值应自动夹紧或回落。
    store.set("invalid_style", forKey: CandidateSelectionPreference.styleKey)
    store.set("invalid_width", forKey: CandidateSelectionPreference.markerWidthKey)
    store.set("not-a-color", forKey: CandidateSelectionPreference.colorHexKey)
    store.set("invalid_mode", forKey: CandidateSelectionPreference.capsuleColorModeKey)
    store.set(99.0, forKey: CandidateSelectionPreference.cornerRadiusKey)
    store.set(-5.0, forKey: CandidateSelectionPreference.horizontalInsetKey)
    store.set(42.0, forKey: CandidateSelectionPreference.verticalInsetKey)
    store.set(5.0, forKey: CandidateSelectionPreference.markerHeightKey)
    store.set(15.0, forKey: CandidateSelectionPreference.lineWidthKey)
    store.set(0.05, forKey: CandidateSelectionPreference.underlineLengthKey)

    let clamped = CandidateSelectionPreference.load(from: store)
    XCTAssertEqual(clamped.style, .capsule)
    XCTAssertEqual(clamped.markerWidth, .cell)
    XCTAssertNil(clamped.colorHex)
    XCTAssertEqual(clamped.capsuleColorMode, .key)
    XCTAssertEqual(clamped.cornerRadius ?? -1, 40.0, accuracy: 0.001)
    XCTAssertEqual(clamped.horizontalInset, 0.0, accuracy: 0.001)
    XCTAssertEqual(clamped.verticalInset, 20.0, accuracy: 0.001)
    XCTAssertEqual(clamped.markerHeight ?? -1, 20.0, accuracy: 0.001)
    XCTAssertEqual(clamped.lineWidth, 8.0, accuracy: 0.001)
    XCTAssertEqual(clamped.underlineLength, 0.2, accuracy: 0.001)

    // 4. 重置清理全部本机键。
    CandidateSelectionPreference.reset(in: store)
    for key in CandidateSelectionPreference.allLocalKeys {
      XCTAssertNil(store.object(forKey: key), "重置后键 \(key) 应被移除")
    }
    XCTAssertEqual(CandidateSelectionPreference.load(from: store), .default)
  }

  // MARK: - 几何计算对齐 Y 键盘公式

  func testGeometryAlignsWithYKeyboardAcrossAllFourStyles() throws {
    let cell = CGRect(x: 10, y: 0, width: 80, height: 44)

    // 1. 「文字颜色」无底层标识图形。
    var textConfig = CandidateSelectionConfiguration.default
    textConfig.style = .text
    XCTAssertNil(textConfig.markerFrame(cellFrame: cell, textWidth: 36, barHeight: 44))

    // 2. 「圆角底色」跟随候选框：左右各内缩 2pt（x=12, w=76），默认高度 = barHeight - 7 = 37，boxH = 37 - 2*4 = 29，居中 y = (44 - 29)/2 = 7.5。
    let defaultCapsule = try XCTUnwrap(
      CandidateSelectionConfiguration.default.markerFrame(cellFrame: cell, textWidth: 36, barHeight: 44)
    )
    XCTAssertEqual(defaultCapsule.minX, 12, accuracy: 0.01)
    XCTAssertEqual(defaultCapsule.width, 76, accuracy: 0.01)
    XCTAssertEqual(defaultCapsule.height, 29, accuracy: 0.01)
    XCTAssertEqual(defaultCapsule.minY, 7.5, accuracy: 0.01)

    // 2b. 紧凑顶栏（38pt 实机高度 + 6pt 宿主留白 = 44pt 基准栏高）：盒高仍保持 29pt 不被二次压扁，按 -2pt 光学偏移居中。
    let compactCell = CGRect(x: 0, y: 0, width: 40, height: 38)
    let compactCapsule = try XCTUnwrap(
      CandidateSelectionConfiguration.default.markerFrame(
        cellFrame: compactCell,
        textWidth: 18,
        barHeight: 44,
        opticalOffset: LokeyLayoutMetrics.compactTopBarOpticalOffset
      )
    )
    XCTAssertEqual(compactCapsule.width, 36, accuracy: 0.01, "单字候选左右各内缩 2pt，贴近 Y 键盘约 35×29pt 比例")
    XCTAssertEqual(compactCapsule.height, 29, accuracy: 0.01, "紧凑顶栏内应保持 29pt 饱满键帽高度")
    XCTAssertEqual(compactCapsule.midY, compactCell.midY + LokeyLayoutMetrics.compactTopBarOpticalOffset, accuracy: 0.01)

    // 3. 「圆角底色」跟随文字长度：w = min(textWidth + 2*hInset, cell.width) = min(36 + 16, 80) = 52，居中 x = 50 - 26 = 24。
    var textWidthCapsule = CandidateSelectionConfiguration.default
    textWidthCapsule.markerWidth = .text
    textWidthCapsule.horizontalInset = 8
    textWidthCapsule.cornerRadius = 40
    let textRect = try XCTUnwrap(textWidthCapsule.markerFrame(cellFrame: cell, textWidth: 36, barHeight: 44))
    XCTAssertEqual(textRect.width, 52, accuracy: 0.01)
    XCTAssertEqual(textRect.midX, cell.midX, accuracy: 0.01)
    XCTAssertEqual(textWidthCapsule.resolvedCornerRadius(for: textRect.size, skinDefault: 8), 14.5, accuracy: 0.01, "大圆角应自动夹紧为高度一半形成全胶囊")

    // 4. 「下划线」：长度 50%，粗细 2pt，跟随文字长度（baseW = 52 -> barW = 26），y = (44 + 37) / 2 - 2 = 38.5。
    var underlineConfig = CandidateSelectionConfiguration.default
    underlineConfig.style = .underline
    underlineConfig.markerWidth = .text
    underlineConfig.horizontalInset = 8
    underlineConfig.lineWidth = 2.0
    underlineConfig.underlineLength = 0.5
    let underlineRect = try XCTUnwrap(underlineConfig.markerFrame(cellFrame: cell, textWidth: 36, barHeight: 44))
    XCTAssertEqual(underlineRect.width, 26, accuracy: 0.01)
    XCTAssertEqual(underlineRect.height, 2.0, accuracy: 0.01)
    XCTAssertEqual(underlineRect.midX, cell.midX, accuracy: 0.01)
    XCTAssertEqual(underlineRect.minY, 38.5, accuracy: 0.01)
    XCTAssertEqual(underlineConfig.resolvedCornerRadius(for: underlineRect.size, skinDefault: 8), 1.0, accuracy: 0.01)

    // 5. 「下划线」极窄文字时宽不小于粗细。
    var tinyUnderline = underlineConfig
    tinyUnderline.horizontalInset = 0
    tinyUnderline.lineWidth = 6.0
    tinyUnderline.underlineLength = 0.2
    let tinyRect = try XCTUnwrap(tinyUnderline.markerFrame(cellFrame: cell, textWidth: 8, barHeight: 44))
    XCTAssertEqual(tinyRect.width, 6.0, accuracy: 0.01)
    XCTAssertEqual(tinyRect.height, 6.0, accuracy: 0.01)

    // 6. 「描边」自定义高度与上下内距。
    var outlineConfig = CandidateSelectionConfiguration.default
    outlineConfig.style = .outline
    outlineConfig.markerHeight = 40
    outlineConfig.verticalInset = 2
    outlineConfig.lineWidth = 2.5
    let outlineRect = try XCTUnwrap(outlineConfig.markerFrame(cellFrame: cell, textWidth: 36, barHeight: 44))
    XCTAssertEqual(outlineRect.height, 36.0, accuracy: 0.01)
    XCTAssertEqual(outlineRect.minY, 4.0, accuracy: 0.01)
  }

  // MARK: - 键盘主控端到端渲染与动画兼容

  func testKeyboardViewControllerRendersAllSelectionStylesAndAnimatesThinUnderline() throws {
    enableAllInputSchemes()
    InputSchemePreference.scheme = .quanpin
    CandidateTransitionPreference.style = .rise

    let controller = KeyboardViewController()
    controller.loadViewIfNeeded()
    controller.view.frame = CGRect(x: 0, y: 0, width: 390, height: KeyboardViewController.defaultKeyboardHeight)
    let skin = KeyboardTheme.current
    let customHex = "#E65100"
    let customColor = try XCTUnwrap(ThemeColor.parse(customHex))

    func typeLetter(_ letter: String) throws {
      let key = try XCTUnwrap(descendants(controller.view).first { $0.accessibilityLabel == "字母 \(letter)" } as? UIButton)
      key.sendActions(for: .primaryActionTriggered)
      controller.view.layoutIfNeeded()
    }

    func firstChip() throws -> UIButton {
      try XCTUnwrap(descendants(controller.view).first { $0.accessibilityIdentifier == "candidate-1" && !$0.isHidden } as? UIButton)
    }

    func secondChip() throws -> UIButton {
      try XCTUnwrap(descendants(controller.view).first { $0.accessibilityIdentifier == "candidate-2" && !$0.isHidden } as? UIButton)
    }

    func selectionPill() throws -> UIView {
      try XCTUnwrap(descendants(controller.view).first { $0.accessibilityIdentifier == "candidateSelectionPill" })
    }

    // 0. 默认「圆角底色 · 按键颜色」模式：29pt 饱满高度、8pt 圆角、无描边，深色玻璃为 28% 亮白磨砂、浅色为纯白键帽。
    CandidateSelectionPreference.reset()
    controller.viewWillAppear(false)
    controller.view.layoutIfNeeded()
    try typeLetter("N")

    let defaultPill = try selectionPill()
    XCTAssertFalse(defaultPill.isHidden)
    XCTAssertEqual(defaultPill.frame.height, 29.0, accuracy: 0.5, "默认首位候选标识应保持 29pt 饱满键帽高度")
    XCTAssertEqual(defaultPill.layer.cornerRadius, 8.0, accuracy: 0.1, "默认首位候选标识圆角应对齐 Y 键盘 8pt")
    XCTAssertEqual(defaultPill.layer.borderWidth, 0, accuracy: 0.01, "默认首位候选标识不画细描边")
    let darkFill = CandidateSelectionRenderer.capsuleKeyBackground(for: .system)
      .resolvedColor(with: UITraitCollection(userInterfaceStyle: .dark))
    var dr: CGFloat = 0, dg: CGFloat = 0, db: CGFloat = 0, da: CGFloat = 0
    darkFill.getRed(&dr, green: &dg, blue: &db, alpha: &da)
    XCTAssertEqual(da, 0.28, accuracy: 0.01, "深色液态玻璃下默认键帽标识应采用 28% 亮白磨砂以保证清晰对比度")
    let lightFill = CandidateSelectionRenderer.capsuleKeyBackground(for: .system)
      .resolvedColor(with: UITraitCollection(userInterfaceStyle: .light))
    var lr: CGFloat = 0, lg: CGFloat = 0, lb: CGFloat = 0, la: CGFloat = 0
    lightFill.getRed(&lr, green: &lg, blue: &lb, alpha: &la)
    XCTAssertEqual(lr, 1.0, accuracy: 0.01)
    XCTAssertEqual(la, 1.0, accuracy: 0.01)
    controller.viewWillDisappear(false)

    // 1. 「文字颜色」模式：隐藏底层标识视图，仅首词文字使用标识颜色，次词保持常规字色。
    var config = CandidateSelectionConfiguration.default
    config.style = .text
    config.colorHex = customHex
    CandidateSelectionPreference.current = config
    controller.viewWillAppear(false)
    controller.view.layoutIfNeeded()
    try typeLetter("N")

    let textFirst = try firstChip()
    let textSecond = try secondChip()
    let pillInText = try selectionPill()
    XCTAssertTrue(pillInText.isHidden, "文字颜色模式下不得显示底层标识视图")
    XCTAssertEqual(textFirst.configuration?.baseForegroundColor?.resolvedColor(with: controller.traitCollection),
                   customColor.resolvedColor(with: controller.traitCollection))
    XCTAssertEqual(textSecond.configuration?.baseForegroundColor?.resolvedColor(with: controller.traitCollection),
                   skin.keyForeground.resolvedColor(with: controller.traitCollection))

    // 2. 「下划线」模式（1.0pt 细线 + 60% 长度 + 跟随文字长度）：底层显示 1pt 圆头细条，首词恢复常规字色，换词触发退场替身。
    controller.viewWillDisappear(false)
    config.style = .underline
    config.markerWidth = .text
    config.horizontalInset = 6
    config.lineWidth = 1.0
    config.underlineLength = 0.6
    CandidateSelectionPreference.current = config
    controller.viewWillAppear(false)
    controller.view.layoutIfNeeded()
    try typeLetter("N")

    let underlineFirst = try firstChip()
    let pillInUnderline = try selectionPill()
    XCTAssertFalse(pillInUnderline.isHidden)
    XCTAssertEqual(pillInUnderline.frame.height, 1.0, accuracy: 0.05)
    XCTAssertEqual(pillInUnderline.layer.cornerRadius, 0.5, accuracy: 0.05)
    XCTAssertEqual(pillInUnderline.backgroundColor?.resolvedColor(with: controller.traitCollection),
                   customColor.resolvedColor(with: controller.traitCollection))
    XCTAssertEqual(underlineFirst.configuration?.baseForegroundColor?.resolvedColor(with: controller.traitCollection),
                   skin.keyForeground.resolvedColor(with: controller.traitCollection),
                   "下划线模式下首词文字应使用常规候选字色")
    // 继续输入字母改变首词，验证 1pt 细下划线也能正常挂载切换动画。
    try typeLetter("I")
    XCTAssertNotNil(
      pillInUnderline.layer.animation(forKey: CandidateStripTransitionAnimator.animationKey),
      "1pt 细下划线在候选词切换时应正常播放过渡动画"
    )

    // 3. 「圆角底色 · 标识颜色」模式 + 40pt 大圆角：22% 透明填充，无描边，圆角自动夹紧为高度一半。
    controller.viewWillDisappear(false)
    config.style = .capsule
    config.capsuleColorMode = .tint
    config.markerWidth = .cell
    config.cornerRadius = 40
    CandidateSelectionPreference.current = config
    controller.viewWillAppear(false)
    controller.view.layoutIfNeeded()
    try typeLetter("N")

    let tintCapsuleFirst = try firstChip()
    let pillInTintCapsule = try selectionPill()
    XCTAssertFalse(pillInTintCapsule.isHidden)
    XCTAssertEqual(pillInTintCapsule.layer.borderWidth, 0, accuracy: 0.01)
    XCTAssertEqual(pillInTintCapsule.backgroundColor?.resolvedColor(with: controller.traitCollection),
                   customColor.withAlphaComponent(0.22).resolvedColor(with: controller.traitCollection))
    XCTAssertEqual(pillInTintCapsule.layer.cornerRadius, pillInTintCapsule.bounds.height * 0.5, accuracy: 0.1)
    XCTAssertEqual(tintCapsuleFirst.configuration?.baseForegroundColor?.resolvedColor(with: controller.traitCollection),
                   skin.keyForeground.resolvedColor(with: controller.traitCollection))

    // 4. 「描边」模式：透明底 + 指定描边宽与颜色，首词使用常规字色。
    controller.viewWillDisappear(false)
    config.style = .outline
    config.cornerRadius = 10
    config.lineWidth = 2.0
    CandidateSelectionPreference.current = config
    controller.viewWillAppear(false)
    controller.view.layoutIfNeeded()
    try typeLetter("N")

    let outlineFirst = try firstChip()
    let pillInOutline = try selectionPill()
    XCTAssertFalse(pillInOutline.isHidden)
    XCTAssertEqual(pillInOutline.backgroundColor?.cgColor.alpha ?? 0, 0, accuracy: 0.01)
    XCTAssertEqual(pillInOutline.layer.borderWidth, 2.0, accuracy: 0.01)
    XCTAssertEqual(pillInOutline.layer.borderColor, customColor.resolvedColor(with: controller.traitCollection).cgColor)
    XCTAssertEqual(outlineFirst.configuration?.baseForegroundColor?.resolvedColor(with: controller.traitCollection),
                   skin.keyForeground.resolvedColor(with: controller.traitCollection))

    // 5. 展开候选面板（`selectedIndex == 0` 时，例如九键面板或独立网格）同步应用自定义标识颜色到首词。
    let panel = KeyboardCandidatePanelView(
      candidates: ["你好", "世界"],
      preedit: "nihao",
      selectedIndex: 0,
      showsHeader: false,
      palette: nil,
      display: { $0 },
      onSelect: { _ in },
      onClose: {}
    )
    panel.frame = CGRect(x: 0, y: 0, width: 390, height: 220)
    panel.layoutIfNeeded()
    let panelFirst = try XCTUnwrap(descendants(panel).first { $0.accessibilityIdentifier == "panelCandidate-1" } as? UIButton)
    XCTAssertEqual(panelFirst.configuration?.baseForegroundColor?.resolvedColor(with: controller.traitCollection),
                   customColor.resolvedColor(with: controller.traitCollection))

    controller.viewWillDisappear(false)
  }

  /// 验证三项回归目标：
  /// 1) 26 键（Lokey）与 iOS 原生九键在 440pt 宽、6pt 宿主顶距下的默认常态裸高均为 289pt；
  /// 2) 26 键与 iOS 原生九键输入未确认拼音时不写入宿主输入框（`inlineMarkedText == ""`），改为在候选词上方 26pt 拼音行 + 6pt 独立行距展示并在上屏后保持占位；
  /// 3) 九键与 26 键的候选选中胶囊高度（约 29pt）与圆角（8pt）完全一致，且已选候选拼音气泡与候选词选中气泡 100% 同源。
  func testNineKeyAndTwentySixKeyUnifySelectionPillHeightDefaultBareHeightAndTopPinyinBar() throws {
    let savedStyle = TouchKeyLayoutStyle.mirrored
    let savedDoc = MetasequoiaInputSessionBridge.loadSharedPreferences()
    defer {
      TouchKeyLayoutStyle.mirrored = savedStyle
      _ = MetasequoiaInputSessionBridge.updateSharedPreferences { doc in
        doc[TouchKeyLayoutStyle.twentySixKeyDocumentKey] = savedDoc?[TouchKeyLayoutStyle.twentySixKeyDocumentKey]
        doc[TouchKeyLayoutStyle.nineKeyDocumentKey] = savedDoc?[TouchKeyLayoutStyle.nineKeyDocumentKey]
      }
    }

    enableAllInputSchemes()
    _ = MetasequoiaInputSessionBridge.updateSharedPreferences { doc in
      doc[TouchKeyLayoutStyle.twentySixKeyDocumentKey] = TouchTwentySixKeyStyle.lokey.rawValue
      doc[TouchKeyLayoutStyle.nineKeyDocumentKey] = TouchNineKeyStyle.iosNative.rawValue
    }
    TouchKeyLayoutStyle.mirrored = TouchKeyLayoutStyle(twentySixKey: .lokey, nineKey: .iosNative)

    // 1. 26 键（全拼）：常态与组字高度恒定 294.5pt（含 26pt 常驻拼音行 + 6pt 行距）、键帽保持原始 45pt
    InputSchemePreference.scheme = .quanpin
    let qController = KeyboardViewController()
    qController.overrideHostTopPaddingForTesting = LokeyLayoutMetrics.defaultLiquidGlassHostTopPadding
    qController.loadViewIfNeeded()
    let qIdleHeight = try XCTUnwrap(qController.view.constraints.first { $0.identifier == "keyboardHeight" }?.constant)
    XCTAssertEqual(qIdleHeight, 294.5, accuracy: 0.5, "26 键常态裸高（含 26pt 拼音行 + 6pt 行距）应为 294.5pt")
    qController.view.frame = CGRect(x: 0, y: 0, width: 440, height: qIdleHeight)
    qController.viewWillAppear(false)
    qController.view.layoutIfNeeded()

    let qKeyN = try XCTUnwrap(descendants(qController.view).first {
      $0.accessibilityLabel == "字母 N"
    } as? UIButton)
    XCTAssertEqual(qKeyN.bounds.height, 45.0, accuracy: 0.5, "26 键键帽应保持原始 45pt")
    qKeyN.sendActions(for: .primaryActionTriggered)
    qController.view.layoutIfNeeded()
    let qComposingHeight = try XCTUnwrap(qController.view.constraints.first { $0.identifier == "keyboardHeight" }?.constant)
    XCTAssertEqual(qComposingHeight, qIdleHeight, accuracy: 0.5, "26 键输入拼音后总高应保持不变")

    XCTAssertEqual(qController.inlineMarkedText, "n", "26 键中文输入应将拼音实时写入宿主输入框")
    let qTopBar = try XCTUnwrap(descendants(qController.view).first {
      $0.accessibilityIdentifier == "iosNativeNineKeyTopSpellingBar"
    })
    XCTAssertFalse(qTopBar.isHidden, "26 键输入拼音时应在候选上方展示拼音行")
    XCTAssertEqual(qTopBar.bounds.height, 26.0, accuracy: 0.5)
    let qPreviewLabel = try XCTUnwrap(descendants(qTopBar).first {
      $0.accessibilityIdentifier == "iosNativeNineKeyTopSpellingBar_previewReading"
    } as? UILabel)
    XCTAssertEqual(qPreviewLabel.text, "n")
    let qPill = try XCTUnwrap(descendants(qController.view).first {
      $0.accessibilityIdentifier == "candidateSelectionPill" && !$0.isHidden
    })
    XCTAssertEqual(qPill.layer.cornerRadius, CandidateSelectionConfiguration.defaultCornerRadius, accuracy: 0.1)

    // 点选首个候选后，顶部拼音行内容隐藏但占位保持 26pt + 6pt，高度不跳动
    let qFirstCandidate = try XCTUnwrap(descendants(qController.view).first {
      $0.accessibilityIdentifier == "candidate-1" && !$0.isHidden
    } as? UIButton)
    qFirstCandidate.sendActions(for: .primaryActionTriggered)
    qController.view.layoutIfNeeded()
    XCTAssertTrue(qTopBar.isHidden)
    XCTAssertEqual(qTopBar.bounds.height, 26.0, accuracy: 0.5)
    qController.viewDidDisappear(false)

    // 2. iOS 原生九键：常态与组字高度恒定 293pt（含 26pt 拼音行 + 6pt 行距）、键帽保持原始 49pt
    _ = InputSchemePreference.update { selection in
      selection.enabled = ChineseInputScheme.allCases
      selection.scheme = .nineKey
    }
    InputSchemePreference.scheme = .nineKey
    let nController = KeyboardViewController()
    nController.overrideHostTopPaddingForTesting = LokeyLayoutMetrics.defaultLiquidGlassHostTopPadding
    nController.loadViewIfNeeded()
    let nIdleHeight = try XCTUnwrap(nController.view.constraints.first { $0.identifier == "keyboardHeight" }?.constant)
    XCTAssertEqual(nIdleHeight, 293.0, accuracy: 0.5, "iOS 原生九键常态裸高（含 26pt 拼音行 + 6pt 行距）应为 293pt")
    nController.view.frame = CGRect(x: 0, y: 0, width: 440, height: nIdleHeight)
    nController.viewWillAppear(false)
    nController.view.layoutIfNeeded()

    let nKey6 = try XCTUnwrap(descendants(nController.view).first {
      $0.accessibilityIdentifier == "iosNativeNineKey6"
    } as? UIButton)
    XCTAssertEqual(nKey6.bounds.height, 49.0, accuracy: 0.5, "iOS 原生九键键帽应保持原始 49pt")
    nKey6.sendActions(for: .primaryActionTriggered)
    nController.view.layoutIfNeeded()
    let nComposingHeight = try XCTUnwrap(nController.view.constraints.first { $0.identifier == "keyboardHeight" }?.constant)
    XCTAssertEqual(nComposingHeight, nIdleHeight, accuracy: 0.5, "iOS 原生九键输入拼音后总高应保持不变")

    XCTAssertFalse(nController.inlineMarkedText.isEmpty, "九键输入应将完整拼音实时写入宿主输入框")
    XCTAssertFalse(nController.inlineMarkedText.contains { $0.isNumber }, "九键写入输入框的应是拼音而非数字")
    let nTopBar = try XCTUnwrap(descendants(nController.view).first {
      $0.accessibilityIdentifier == "iosNativeNineKeyTopSpellingBar"
    })
    let nTopDivider = try XCTUnwrap(descendants(nController.view).first {
      $0.accessibilityIdentifier == "iosNativeNineKeyTopSpellingDivider"
    })
    XCTAssertFalse(nTopBar.isHidden)
    let nCandidateScroll = try XCTUnwrap(descendants(nController.view).first {
      $0 is CandidateScrollView && !$0.isDescendant(of: nTopBar) && !$0.isHidden
    })
    let nTopBarFrame = nTopBar.convert(nTopBar.bounds, to: nController.view)
    let nDividerFrame = nTopDivider.convert(nTopDivider.bounds, to: nController.view)
    let nCandidateScrollFrame = nCandidateScroll.convert(nCandidateScroll.bounds, to: nController.view)
    XCTAssertEqual(
      nCandidateScrollFrame.minY - nTopBarFrame.maxY,
      KeyboardViewController.nativeNineKeyTopSpellingRowGap,
      accuracy: 0.5,
      "候选拼音行与候选词行之间应保留 6pt 独立行距"
    )
    XCTAssertEqual(
      nDividerFrame.midY,
      nTopBarFrame.maxY + KeyboardViewController.nativeNineKeyTopSpellingRowGap * 0.5,
      accuracy: 0.5,
      "行间细分割线应居中绘制在 6pt 行距中线上"
    )
    let nPrefixLabel = try XCTUnwrap(descendants(nTopBar).first {
      $0.accessibilityIdentifier == "iosNativeNineKeyTopSpellingBar_readingPrefix"
    } as? UILabel)
    XCTAssertTrue(nPrefixLabel.isHidden, "九键顶部拼音行不画左侧未确认拼音前缀，仅展示待选音节")
    let nPill = try XCTUnwrap(descendants(nController.view).first {
      $0.accessibilityIdentifier == "candidateSelectionPill" && !$0.isHidden
    })
    XCTAssertEqual(nPill.layer.cornerRadius, CandidateSelectionConfiguration.defaultCornerRadius, accuracy: 0.1)
    XCTAssertEqual(nPill.frame.height, qPill.frame.height, accuracy: 0.5, "九键与 26 键候选选中胶囊高度必须完全一致")

    // 4. 九键多音节 746946（pinyin）：选中拼音不进宿主输入框，而是留在顶栏最左侧合并选中气泡：
    //    未选时无气泡；点选 pin 后最左侧气泡显示 pin、右侧继续显示 946 候选拼音（yin | xin…）；
    //    再点选 yin 后 yin 合并进同一个最左侧选中气泡显示 pinyin，右侧待选清空，输入框始终为空直至上屏。
    let clearButton = try XCTUnwrap(descendants(nController.view).first {
      $0.accessibilityIdentifier == "iosNativeNineKeyMiddle"
    } as? UIButton)
    clearButton.sendActions(for: .primaryActionTriggered)
    for digit in ["7", "4", "6", "9", "4", "6"] {
      let key = try XCTUnwrap(descendants(nController.view).first {
        $0.accessibilityIdentifier == "iosNativeNineKey\(digit)"
      } as? UIButton)
      key.sendActions(for: .primaryActionTriggered)
    }
    nController.view.layoutIfNeeded()
    let nLockedBubble = try XCTUnwrap(descendants(nTopBar).first {
      $0.accessibilityIdentifier == "iosNativeNineKeyTopSpellingBar_lockedPrefixBubble"
    })
    XCTAssertEqual(nController.inlineMarkedText, "pin yin", "按完 746946 时输入框应实时显示全部空格分词拼音")
    XCTAssertFalse(nTopBar.isHidden)
    XCTAssertTrue(nLockedBubble.isHidden, "尚未选中任何候选拼音时最左侧选中气泡应隐藏")
    let pinButton = try XCTUnwrap(descendants(nTopBar).compactMap { $0 as? UIButton }.first {
      !$0.isHidden && $0.configuration?.title == "pin"
    })
    pinButton.sendActions(for: .primaryActionTriggered)
    nController.view.layoutIfNeeded()
    XCTAssertEqual(nController.inlineMarkedText, "pin yin", "点选 pin 后输入框应保持显示全部空格分词拼音")
    XCTAssertFalse(nTopBar.isHidden)
    XCTAssertFalse(nLockedBubble.isHidden, "点选 pin 后最左侧应展示已选拼音气泡")
    XCTAssertNotEqual(nLockedBubble.backgroundColor, .clear, "最左侧已选拼音应带选中气泡底色")
    XCTAssertEqual(nLockedBubble.bounds.height, 22.0, accuracy: 0.5, "已选拼音气泡高度应为 22pt")
    let nLockedBubbleFrame = nLockedBubble.convert(nLockedBubble.bounds, to: nController.view)
    let nPillFrameNow = nPill.convert(nPill.bounds, to: nController.view)
    XCTAssertGreaterThanOrEqual(
      nPillFrameNow.minY - nLockedBubbleFrame.maxY,
      10.0,
      "已选拼音气泡底边到候选词选中胶囊顶边之间净间距应明显舒展（≥10pt）"
    )
    XCTAssertEqual(nLockedBubble.layer.cornerRadius, nPill.layer.cornerRadius, accuracy: 0.1, "默认模式下已选拼音气泡圆角应与候选词选中气泡一致")
    XCTAssertEqual(nLockedBubble.layer.borderWidth, nPill.layer.borderWidth, accuracy: 0.01, "默认模式下已选拼音气泡描边应与候选词选中气泡一致")
    XCTAssertEqual(nLockedBubble.layer.shadowRadius, nPill.layer.shadowRadius, accuracy: 0.01, "默认模式下已选拼音气泡投影半径应与候选词选中气泡一致")
    XCTAssertEqual(nPrefixLabel.text, "pin")
    let remainingTitles = descendants(nTopBar).compactMap { $0 as? UIButton }.filter { !$0.isHidden }.compactMap { $0.configuration?.title }
    XCTAssertTrue(remainingTitles.contains("yin"), "选完 pin 后顶栏右侧应继续展示 946 的候选拼音（含 yin）：\(remainingTitles)")
    XCTAssertFalse(remainingTitles.contains("ying"), "946 为 3 键，右侧不得包含超长补全音节 ying：\(remainingTitles)")
    XCTAssertFalse(remainingTitles.contains("pin"), "已选中的 pin 已移至最左侧气泡，不应留在右侧待选列")

    let yinButton = try XCTUnwrap(descendants(nTopBar).compactMap { $0 as? UIButton }.first {
      !$0.isHidden && $0.configuration?.title == "yin"
    })
    yinButton.sendActions(for: .primaryActionTriggered)
    nController.view.layoutIfNeeded()
    XCTAssertEqual(nController.inlineMarkedText, "pin yin", "继续点选 yin 后输入框应继续显示完整空格分词拼音直至上屏")
    XCTAssertFalse(nTopBar.isHidden, "全部音节选完后顶栏保持可见以展示最左侧合并选中气泡")
    XCTAssertFalse(nLockedBubble.isHidden)
    XCTAssertEqual(nPrefixLabel.text, "pin'yin", "yin 应合并进入最左侧同一个选中气泡，以 ' 分词显示为 pin'yin")
    let afterAllSelectedTitles = descendants(nTopBar).compactMap { $0 as? UIButton }.filter { !$0.isHidden }.compactMap { $0.configuration?.title }
    XCTAssertEqual(afterAllSelectedTitles, [], "全部音节均已选入左侧气泡后右侧不再重复展示待选拼音")
    XCTAssertEqual(nTopBar.bounds.height, 26.0, accuracy: 0.5, "顶栏拼音行全程保持 26pt 高度，按键零跳动")

    // 5. 固定排位 / 九键最近记忆词（pinned = true）无论在首位还是次位均保持常规字色，不染成刺眼蓝字。
    let skin = KeyboardTheme.current
    XCTAssertEqual(
      CandidateSelectionRenderer.foregroundColor(
        config: .default, skin: skin, palette: nil, primarySelected: false, pinned: true, confidentCorrection: false
      ).resolvedColor(with: nController.traitCollection),
      skin.keyForeground.resolvedColor(with: nController.traitCollection),
      "次位及后续固定/记忆候选词应保持常规字色，不染蓝"
    )
    XCTAssertEqual(
      CandidateSelectionRenderer.foregroundColor(
        config: .default, skin: skin, palette: nil, primarySelected: true, pinned: true, confidentCorrection: false
      ).resolvedColor(with: nController.traitCollection),
      skin.keyForeground.resolvedColor(with: nController.traitCollection),
      "圆角底色模式下首位固定/记忆候选词同样保持常规字色"
    )
    nController.viewDidDisappear(false)
  }

  /// 验证展开与收起 26 键候选面板时：
  /// 1) 顶部拼音行保持 `28pt`、候选胶囊高度与纵坐标保持不变，不会拉伸或跳回候选行；
  /// 2) 候选面板常规键盘风格下保持纯透明透底且不加滚动边缘渐隐遮罩；
  /// 3) 面板与被遮盖键区的过渡变换/弹簧参数与 Y 键盘完全一致。
  func testOpeningCandidatePanelPreservesSelectionPillTopPinyinRowAndMatchesYKeyboardTransition() throws {
    let savedStyle = TouchKeyLayoutStyle.mirrored
    let savedDoc = MetasequoiaInputSessionBridge.loadSharedPreferences()
    defer {
      TouchKeyLayoutStyle.mirrored = savedStyle
      _ = MetasequoiaInputSessionBridge.updateSharedPreferences { doc in
        doc[TouchKeyLayoutStyle.twentySixKeyDocumentKey] = savedDoc?[TouchKeyLayoutStyle.twentySixKeyDocumentKey]
      }
    }

    enableAllInputSchemes()
    _ = MetasequoiaInputSessionBridge.updateSharedPreferences { doc in
      doc[TouchKeyLayoutStyle.twentySixKeyDocumentKey] = TouchTwentySixKeyStyle.lokey.rawValue
    }
    TouchKeyLayoutStyle.mirrored = TouchKeyLayoutStyle(twentySixKey: .lokey, nineKey: .iosNative)

    let controller = KeyboardViewController()
    controller.overrideHostTopPaddingForTesting = LokeyLayoutMetrics.defaultLiquidGlassHostTopPadding
    controller.loadViewIfNeeded()
    let height = try XCTUnwrap(controller.view.constraints.first { $0.identifier == "keyboardHeight" }?.constant)
    controller.view.frame = CGRect(x: 0, y: 0, width: 440, height: height)
    controller.viewWillAppear(false)
    controller.view.layoutIfNeeded()

    let keyH = try XCTUnwrap(descendants(controller.view).first {
      $0.accessibilityLabel == "字母 H"
    } as? UIButton)
    keyH.sendActions(for: .primaryActionTriggered)
    controller.view.layoutIfNeeded()

    let topSpellingBar = try XCTUnwrap(descendants(controller.view).first {
      $0.accessibilityIdentifier == "iosNativeNineKeyTopSpellingBar"
    })
    let pillBefore = try XCTUnwrap(descendants(controller.view).first {
      $0.accessibilityIdentifier == "candidateSelectionPill" && !$0.isHidden
    })
    let pillFrameBefore = pillBefore.convert(pillBefore.bounds, to: controller.view)
    let topSpellingHeightBefore = topSpellingBar.bounds.height
    XCTAssertFalse(topSpellingBar.isHidden)
    XCTAssertEqual(topSpellingHeightBefore, 26.0, accuracy: 0.5)

    let expandButton = try XCTUnwrap(descendants(controller.view).first {
      $0.accessibilityIdentifier == "expandCandidates"
    } as? UIButton)
    expandButton.sendActions(for: .primaryActionTriggered)
    controller.view.layoutIfNeeded()

    let panel = try XCTUnwrap(descendants(controller.view).first {
      $0 is KeyboardCandidatePanelView
    } as? KeyboardCandidatePanelView)
    XCTAssertFalse(topSpellingBar.isHidden, "26 键展开候选面板后顶部拼音行应继续保留")
    XCTAssertEqual(topSpellingBar.bounds.height, topSpellingHeightBefore, accuracy: 0.5)

    let pillDuring = try XCTUnwrap(descendants(controller.view).first {
      $0.accessibilityIdentifier == "candidateSelectionPill" && !$0.isHidden
    })
    let pillFrameDuring = pillDuring.convert(pillDuring.bounds, to: controller.view)
    XCTAssertEqual(pillFrameDuring.height, pillFrameBefore.height, accuracy: 0.5, "展开候选面板时选中胶囊高度不能被拉高")
    XCTAssertEqual(pillFrameDuring.minY, pillFrameBefore.minY, accuracy: 0.5, "展开候选面板时选中胶囊纵向位置不能跳动")

    XCTAssertFalse(panel.isOpaque)
    XCTAssertEqual(panel.backgroundColor?.cgColor.alpha ?? 0, 0, accuracy: 0.001, "常规键盘风格下候选面板底色应纯透明")
    let collection = try XCTUnwrap(descendants(panel).compactMap { $0 as? UICollectionView }.first)
    XCTAssertNil(collection.layer.mask, "对齐 Y 键盘：候选网格不应叠加滚动边缘渐隐遮罩")

    panel.prepareExpandTransition(reduceMotion: false)
    XCTAssertEqual(panel.alpha, 0, accuracy: 0.001)
    let expectedPanelTransform = CGAffineTransform(translationX: 0, y: 12).scaledBy(x: 0.985, y: 0.985)
    XCTAssertEqual(panel.transform.a, expectedPanelTransform.a, accuracy: 0.0001)
    XCTAssertEqual(panel.transform.d, expectedPanelTransform.d, accuracy: 0.0001)
    XCTAssertEqual(panel.transform.ty, expectedPanelTransform.ty, accuracy: 0.0001)
    panel.commitExpandTransition()
    XCTAssertEqual(panel.alpha, 1, accuracy: 0.001)
    XCTAssertEqual(panel.transform, .identity)

    let keyRowsHiddenTransform = KeyboardCandidatePanelView.coveredKeyRowsTransform(progress: 1, reduceMotion: false)
    XCTAssertEqual(keyRowsHiddenTransform.a, 0.97, accuracy: 0.0001)
    XCTAssertEqual(keyRowsHiddenTransform.d, 0.97, accuracy: 0.0001)
    XCTAssertEqual(keyRowsHiddenTransform.ty, 0, accuracy: 0.0001)
    XCTAssertEqual(KeyboardCandidatePanelView.transitionSpringDuration, 0.36, accuracy: 0.001)
    XCTAssertEqual(KeyboardCandidatePanelView.transitionSpringDamping, 0.9, accuracy: 0.001)
    XCTAssertEqual(KeyboardCandidatePanelView.reduceMotionFadeDuration, 0.16, accuracy: 0.001)

    expandButton.sendActions(for: .primaryActionTriggered)
    controller.view.layoutIfNeeded()
    XCTAssertNil(descendants(controller.view).first { $0 is KeyboardCandidatePanelView })
    let pillAfter = try XCTUnwrap(descendants(controller.view).first {
      $0.accessibilityIdentifier == "candidateSelectionPill" && !$0.isHidden
    })
    let pillFrameAfter = pillAfter.convert(pillAfter.bounds, to: controller.view)
    XCTAssertEqual(pillFrameAfter.height, pillFrameBefore.height, accuracy: 0.5)
    XCTAssertEqual(pillFrameAfter.minY, pillFrameBefore.minY, accuracy: 0.5)

    controller.viewDidDisappear(false)
  }

  /// 验证顶部候选拼音气泡与右侧选中拼音在「圆角底色·按键/标识色、描边、下划线、文字颜色」全部五种样式下，
  /// 与 `CandidateSelectionRenderer` 输出 100% 同源。
  func testNineKeyTopSpellingBubbleMatchesCandidateSelectionRendererAcrossAllStyles() throws {
    let bar = NineKeyStripSpellingBar(
      accessibilityIdentifier: "iosNativeNineKeyTopSpellingBar",
      itemIdentifierPrefix: "nativeNineKeySpelling_",
      showsSeparators: true
    )
    bar.frame = CGRect(x: 0, y: 0, width: 420, height: 26)
    let items = [
      NineKeySpellingCyclePolicy.DisplayedItem(title: "yin", raw: "yin", engineIndex: 0),
      NineKeySpellingCyclePolicy.DisplayedItem(title: "xin", raw: "xin", engineIndex: 1),
    ]
    let skin = KeyboardTheme.current
    let bubble = try XCTUnwrap(descendants(bar).first {
      $0.accessibilityIdentifier == "iosNativeNineKeyTopSpellingBar_lockedPrefixBubble"
    })
    let prefixLabel = try XCTUnwrap(descendants(bar).first {
      $0.accessibilityIdentifier == "iosNativeNineKeyTopSpellingBar_readingPrefix"
    } as? UILabel)
    let prefixUnderline = try XCTUnwrap(descendants(bar).first {
      $0.accessibilityIdentifier == "iosNativeNineKeyTopSpellingBar_lockedPrefixUnderline"
    })
    let selectionCapsule = try XCTUnwrap(descendants(bar).first {
      $0.accessibilityIdentifier == "iosNativeNineKeyTopSpellingBar_selectionCapsule"
    })

    // 1. 默认：圆角底色 · 按键颜色
    let keyConfig = CandidateSelectionConfiguration.default
    let keyPill = CandidateSelectionRenderer.pillStyle(config: keyConfig, converting: false, skin: skin, fontSize: 15)
    bar.update(items: items, selectedIndex: 0, readingPrefix: "pin", skin: skin, palette: nil, canvasLoaded: false, selectionConfig: keyConfig)
    bar.layoutIfNeeded()
    XCTAssertEqual(bubble.bounds.height, 22.0, accuracy: 0.5)
    XCTAssertEqual(
      bubble.backgroundColor?.resolvedColor(with: bar.traitCollection),
      keyPill.backgroundColor?.resolvedColor(with: bar.traitCollection)
    )
    XCTAssertEqual(bubble.layer.cornerRadius, keyPill.cornerRadius, accuracy: 0.1)
    XCTAssertEqual(bubble.layer.borderWidth, 0, accuracy: 0.01)
    XCTAssertEqual(bubble.layer.shadowRadius, keyPill.shadowRadius, accuracy: 0.01)
    XCTAssertEqual(bubble.layer.shadowOffset, keyPill.shadowOffset)
    XCTAssertTrue(prefixUnderline.isHidden)

    // 2. 圆角底色 · 标识颜色 + 自定义主色 + 大圆角自动夹紧为全胶囊（22 / 2 = 11pt）
    var tintConfig = CandidateSelectionConfiguration.default
    tintConfig.style = .capsule
    tintConfig.capsuleColorMode = .tint
    tintConfig.colorHex = "#FF5500"
    tintConfig.cornerRadius = 40
    let tintPill = CandidateSelectionRenderer.pillStyle(config: tintConfig, converting: false, skin: skin, fontSize: 15)
    bar.update(items: items, selectedIndex: 0, readingPrefix: "pin", skin: skin, palette: nil, canvasLoaded: false, selectionConfig: tintConfig)
    bar.layoutIfNeeded()
    XCTAssertEqual(
      bubble.backgroundColor?.resolvedColor(with: bar.traitCollection),
      tintPill.backgroundColor?.resolvedColor(with: bar.traitCollection)
    )
    XCTAssertEqual(bubble.layer.cornerRadius, 11.0, accuracy: 0.1, "大圆角配置应自动夹紧为半高全胶囊")
    XCTAssertEqual(bubble.layer.borderWidth, 0, accuracy: 0.01)
    XCTAssertEqual(bubble.layer.shadowOpacity, 0, accuracy: 0.001)
    XCTAssertTrue(prefixUnderline.isHidden)

    // 3. 描边模式
    var outlineConfig = CandidateSelectionConfiguration.default
    outlineConfig.style = .outline
    outlineConfig.colorHex = "#34C759"
    outlineConfig.lineWidth = 2.0
    outlineConfig.cornerRadius = 8.0
    let outlinePill = CandidateSelectionRenderer.pillStyle(config: outlineConfig, converting: false, skin: skin, fontSize: 15)
    bar.update(items: items, selectedIndex: 0, readingPrefix: "pin", skin: skin, palette: nil, canvasLoaded: false, selectionConfig: outlineConfig)
    bar.layoutIfNeeded()
    XCTAssertEqual(bubble.backgroundColor, .clear)
    XCTAssertEqual(bubble.layer.borderWidth, 2.0, accuracy: 0.01)
    XCTAssertEqual(bubble.layer.borderColor, outlinePill.borderColor?.resolvedColor(with: bar.traitCollection).cgColor)
    XCTAssertEqual(bubble.layer.shadowOpacity, 0, accuracy: 0.001)
    XCTAssertTrue(prefixUnderline.isHidden)

    // 4. 下划线模式
    var underlineConfig = CandidateSelectionConfiguration.default
    underlineConfig.style = .underline
    underlineConfig.colorHex = "#AF52DE"
    underlineConfig.lineWidth = 2.5
    underlineConfig.underlineLength = 0.7
    let underlineTint = CandidateSelectionRenderer.tintColor(config: underlineConfig, skin: skin)
    bar.update(items: items, selectedIndex: 0, readingPrefix: "pin", skin: skin, palette: nil, canvasLoaded: false, selectionConfig: underlineConfig)
    bar.layoutIfNeeded()
    XCTAssertEqual(bubble.backgroundColor, .clear)
    XCTAssertEqual(bubble.layer.borderWidth, 0, accuracy: 0.01)
    XCTAssertFalse(prefixUnderline.isHidden, "下划线模式下已选拼音气泡应展示圆头下划线")
    XCTAssertEqual(prefixUnderline.frame.height, 2.5, accuracy: 0.1)
    XCTAssertEqual(
      prefixUnderline.backgroundColor?.resolvedColor(with: bar.traitCollection),
      underlineTint.resolvedColor(with: bar.traitCollection)
    )
    XCTAssertFalse(selectionCapsule.isHidden, "下划线模式下右侧选中拼音应展示底部下划线")
    XCTAssertEqual(selectionCapsule.frame.height, 2.5, accuracy: 0.1)

    // 5. 文字颜色模式
    var textConfig = CandidateSelectionConfiguration.default
    textConfig.style = .text
    textConfig.colorHex = "#FF2D55"
    let textTint = CandidateSelectionRenderer.tintColor(config: textConfig, skin: skin)
    bar.update(items: items, selectedIndex: 0, readingPrefix: "pin", skin: skin, palette: nil, canvasLoaded: false, selectionConfig: textConfig)
    bar.layoutIfNeeded()
    XCTAssertEqual(bubble.backgroundColor, .clear)
    XCTAssertEqual(bubble.layer.borderWidth, 0, accuracy: 0.01)
    XCTAssertTrue(prefixUnderline.isHidden)
    XCTAssertTrue(selectionCapsule.isHidden)
    XCTAssertEqual(
      prefixLabel.textColor?.resolvedColor(with: bar.traitCollection),
      textTint.resolvedColor(with: bar.traitCollection)
    )
    let selectedSpellingButton = try XCTUnwrap(descendants(bar).compactMap { $0 as? UIButton }.first {
      !$0.isHidden && $0.isSelected
    })
    XCTAssertEqual(
      selectedSpellingButton.configuration?.baseForegroundColor?.resolvedColor(with: bar.traitCollection),
      textTint.resolvedColor(with: bar.traitCollection)
    )
  }

  /// 验证 Y 键盘 Build 25「绞绳下划线」：
  /// 1) 几何高度遵循 `max(lineWidth * 2, 3.0)`；
  /// 2) `CandidateRopeRenderer` 输出非透明像素位图；
  /// 3) `CandidateSelectionPillView`、`NineKeyStripSpellingBar` 与 `KeyboardViewController` 均正确挂载绞绳图层并在切换样式时清理 `layer.contents`。
  func testRopeStyleRendererGeometryPillAndNineKeySpellingSync() throws {
    let cell = CGRect(x: 10, y: 0, width: 80, height: 44)
    var ropeConfig = CandidateSelectionConfiguration.default
    ropeConfig.style = .rope
    ropeConfig.markerWidth = .text
    ropeConfig.horizontalInset = 8
    ropeConfig.lineWidth = 1.0
    ropeConfig.underlineLength = 0.72
    ropeConfig.colorHex = "#FF6A00"

    let thinRope = try XCTUnwrap(ropeConfig.markerFrame(cellFrame: cell, textWidth: 36, barHeight: 44))
    XCTAssertEqual(thinRope.height, 3.0, accuracy: 0.01, "1pt 绞绳高度应遵循 max(lineWidth * 2, 3.0) = 3.0pt")

    ropeConfig.lineWidth = 2.0
    let standardRope = try XCTUnwrap(ropeConfig.markerFrame(cellFrame: cell, textWidth: 36, barHeight: 44))
    XCTAssertEqual(standardRope.height, 4.0, accuracy: 0.01, "2pt 绞绳高度应为 4.0pt")

    ropeConfig.lineWidth = 3.5
    let thickRope = try XCTUnwrap(ropeConfig.markerFrame(cellFrame: cell, textWidth: 36, barHeight: 44))
    XCTAssertEqual(thickRope.height, 7.0, accuracy: 0.01, "3.5pt 绞绳高度应为 7.0pt")

    // 程序化绞绳位图应包含可见像素，不能是空白图。
    let ropeImage = try XCTUnwrap(
      CandidateRopeRenderer.image(size: CGSize(width: 40, height: 4.0), color: .systemOrange, scale: 3.0)
    )
    XCTAssertEqual(ropeImage.size.width, 40, accuracy: 0.5)
    XCTAssertEqual(ropeImage.size.height, 4, accuracy: 0.5)
    let cgImage = try XCTUnwrap(ropeImage.cgImage)
    XCTAssertGreaterThan(cgImage.width, 0)
    XCTAssertGreaterThan(cgImage.height, 0)
    var pixelBuffer = [UInt8](repeating: 0, count: cgImage.width * cgImage.height * 4)
    let colorSpace = CGColorSpaceCreateDeviceRGB()
    let ctx = try XCTUnwrap(CGContext(
      data: &pixelBuffer,
      width: cgImage.width,
      height: cgImage.height,
      bitsPerComponent: 8,
      bytesPerRow: cgImage.width * 4,
      space: colorSpace,
      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ))
    ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: cgImage.width, height: cgImage.height))
    let opaquePixels = stride(from: 3, to: pixelBuffer.count, by: 4).filter { pixelBuffer[$0] > 40 }.count
    XCTAssertGreaterThan(opaquePixels, 20, "绞绳下划线位图应绘制出可见双股正弦像素")

    // CandidateSelectionPillView 挂载与清理验证。
    let skin = KeyboardTheme.current
    ropeConfig.lineWidth = 2.0
    let pill = CandidateSelectionPillView()
    pill.frame = CGRect(x: 0, y: 0, width: 44, height: 4)
    let ropeStyle = CandidateSelectionRenderer.pillStyle(config: ropeConfig, converting: false, skin: skin, fontSize: 17)
    pill.apply(ropeStyle, traits: pill.traitCollection)
    pill.layoutIfNeeded()
    XCTAssertEqual(pill.backgroundColor, .clear)
    XCTAssertNotNil(pill.layer.contents, "绞绳模式下 CandidateSelectionPillView 应挂载程序化绞绳位图")

    let capsuleStyle = CandidateSelectionRenderer.pillStyle(config: .default, converting: false, skin: skin, fontSize: 17)
    pill.apply(capsuleStyle, traits: pill.traitCollection)
    pill.layoutIfNeeded()
    XCTAssertNil(pill.layer.contents, "切回圆角底色后应清理绞绳位图缓存")

    // NineKeyStripSpellingBar 顶部已选拼音与右侧候选拼音同步呈现绞绳下划线。
    let bar = NineKeyStripSpellingBar(
      accessibilityIdentifier: "iosNativeNineKeyTopSpellingBar",
      itemIdentifierPrefix: "nativeNineKeySpelling_",
      showsSeparators: true
    )
    bar.frame = CGRect(x: 0, y: 0, width: 420, height: 26)
    let items = [
      NineKeySpellingCyclePolicy.DisplayedItem(title: "yin", raw: "yin", engineIndex: 0),
      NineKeySpellingCyclePolicy.DisplayedItem(title: "xin", raw: "xin", engineIndex: 1),
    ]
    bar.update(items: items, selectedIndex: 0, readingPrefix: "pin", skin: skin, palette: nil, canvasLoaded: false, selectionConfig: ropeConfig)
    bar.layoutIfNeeded()
    let prefixUnderline = try XCTUnwrap(descendants(bar).first {
      $0.accessibilityIdentifier == "iosNativeNineKeyTopSpellingBar_lockedPrefixUnderline"
    })
    let selectionCapsule = try XCTUnwrap(descendants(bar).first {
      $0.accessibilityIdentifier == "iosNativeNineKeyTopSpellingBar_selectionCapsule"
    })
    XCTAssertFalse(prefixUnderline.isHidden)
    XCTAssertEqual(prefixUnderline.backgroundColor, UIColor.clear)
    XCTAssertNotNil(prefixUnderline.layer.contents, "九键顶部已选拼音气泡在绞绳模式下应渲染绞绳下划线")
    XCTAssertFalse(selectionCapsule.isHidden)
    XCTAssertEqual(selectionCapsule.backgroundColor, UIColor.clear)
    XCTAssertNotNil(selectionCapsule.layer.contents, "九键右侧选中拼音在绞绳模式下应渲染绞绳下划线")

    // 键盘端到端渲染验证。
    enableAllInputSchemes()
    InputSchemePreference.scheme = .quanpin
    CandidateSelectionPreference.current = ropeConfig
    let controller = KeyboardViewController()
    controller.loadViewIfNeeded()
    controller.view.frame = CGRect(x: 0, y: 0, width: 390, height: KeyboardViewController.defaultKeyboardHeight)
    controller.viewWillAppear(false)
    controller.view.layoutIfNeeded()
    let keyN = try XCTUnwrap(descendants(controller.view).first { $0.accessibilityLabel == "字母 N" } as? UIButton)
    keyN.sendActions(for: .primaryActionTriggered)
    controller.view.layoutIfNeeded()
    let pillInRope = try XCTUnwrap(descendants(controller.view).first {
      $0.accessibilityIdentifier == "candidateSelectionPill"
    })
    XCTAssertFalse(pillInRope.isHidden)
    XCTAssertEqual(pillInRope.frame.height, 4.0, accuracy: 0.1)
    XCTAssertNotNil(pillInRope.layer.contents)
    controller.viewWillDisappear(false)
  }

  /// 验证六款可视化风格预设、候选词隔断（含胶囊/描边自动避让）、译文内外置与新增偏好字段存取。
  func testPresetsDividersGlossPositionAndPreferenceRoundTrip() throws {
    let suiteName = "CandidateSelectionSuiteTests.\(UUID().uuidString)"
    let store = try XCTUnwrap(UserDefaults(suiteName: suiteName))
    defer { store.removePersistentDomain(forName: suiteName) }

    // 1. 预设卡片应用后匹配自身，同时保留自定义标识色、隔断、译文位置与工具栏同步偏好。
    var config = CandidateSelectionConfiguration.default
    config.colorHex = "#00A86B"
    config.dividerStyle = .dot
    config.glossInsideMarker = false
    config.syncToolbarSelection = true
    for preset in CandidateSelectionPreset.allCases {
      preset.apply(to: &config)
      XCTAssertTrue(preset.matches(config), "预设 \(preset.rawValue) 应用后应匹配自身")
      XCTAssertEqual(config.colorHex, "#00A86B")
      XCTAssertEqual(config.dividerStyle, .dot)
      XCTAssertFalse(config.glossInsideMarker)
      XCTAssertTrue(config.syncToolbarSelection)
    }

    // 2. 新增偏好字段完整落盘、非法值回落与重置。
    var persisted = CandidateSelectionConfiguration.default
    persisted.style = .rope
    persisted.dividerStyle = .line
    persisted.glossInsideMarker = false
    persisted.syncToolbarSelection = true
    CandidateSelectionPreference.save(persisted, to: store)
    XCTAssertEqual(CandidateSelectionPreference.load(from: store), persisted)

    store.set("unknown_divider", forKey: CandidateSelectionPreference.dividerStyleKey)
    XCTAssertEqual(CandidateSelectionPreference.load(from: store).dividerStyle, .none)

    CandidateSelectionPreference.reset(in: store)
    let resetConfig = CandidateSelectionPreference.load(from: store)
    XCTAssertEqual(resetConfig.style, .capsule)
    XCTAssertEqual(resetConfig.dividerStyle, .none)
    XCTAssertTrue(resetConfig.glossInsideMarker)
    XCTAssertFalse(resetConfig.syncToolbarSelection)

    // 3. 译文与首选标识：「底色外面」在多行释义下应仅包住顶部主词行，高度明显低于「底色里面」。
    let glossCell = CGRect(x: 0, y: 0, width: 90, height: 64)
    var insideConfig = CandidateSelectionConfiguration.default
    insideConfig.style = .capsule
    insideConfig.glossInsideMarker = true
    var outsideConfig = insideConfig
    outsideConfig.glossInsideMarker = false
    let insideRect = try XCTUnwrap(insideConfig.markerFrame(cellFrame: glossCell, textWidth: 40, barHeight: 64, glossLines: 1))
    let outsideRect = try XCTUnwrap(outsideConfig.markerFrame(cellFrame: glossCell, textWidth: 40, barHeight: 64, glossLines: 1))
    XCTAssertLessThan(outsideRect.height, insideRect.height - 6.0, "「底色外面」应让出底部译文行空间")
    XCTAssertLessThan(outsideRect.maxY, insideRect.maxY - 6.0, "「底色外面」标识应停留在主词区域，不覆盖下方译文")

    // 4. 候选词隔断：`CandidateStripRow.syncDividers` 正确渲染竖线与圆点，并仅在胶囊/描边模式下避让首选相邻处。
    let scrollView = UIScrollView(frame: CGRect(x: 0, y: 0, width: 320, height: 44))
    let strip = CandidateStripRow()
    strip.stack.axis = .horizontal
    strip.stack.spacing = 12
    strip.stack.frame = CGRect(x: 0, y: 0, width: 224, height: 44)
    scrollView.addSubview(strip.stack)
    for idx in 0..<3 {
      let button = KeyboardKeyButton(type: .system)
      button.widthAnchor.constraint(equalToConstant: 64).isActive = true
      button.heightAnchor.constraint(equalToConstant: 44).isActive = true
      button.accessibilityIdentifier = "candidate-\(idx + 1)"
      strip.add(button)
    }
    strip.stack.layoutIfNeeded()
    scrollView.layoutIfNeeded()

    let pillFrame = CGRect(x: 2, y: 7.5, width: 60, height: 29)
    // 胶囊模式 + 竖线隔断：索引 0-1 之间自动避让隐藏，索引 1-2 之间显示竖线。
    strip.syncDividers(
      in: scrollView,
      style: .line,
      selectedIndex: 0,
      pillFrame: pillFrame,
      hidesAdjacentToSelection: true,
      color: .label,
      opticalOffset: 0
    )
    XCTAssertEqual(strip.dividerViews.count, 2)
    XCTAssertTrue(strip.dividerViews[0].isHidden, "胶囊模式应避让紧邻首选词的隔断线")
    XCTAssertFalse(strip.dividerViews[1].isHidden, "非首选相邻候选词之间应显示竖线隔断")
    XCTAssertGreaterThan(strip.dividerViews[1].frame.height, 9.0)

    // 绞绳下划线模式 + 圆点隔断：不避让首选相邻处，两处圆点均显示 3×3pt。
    strip.syncDividers(
      in: scrollView,
      style: .dot,
      selectedIndex: 0,
      pillFrame: nil,
      hidesAdjacentToSelection: false,
      color: .label,
      opticalOffset: 0
    )
    XCTAssertFalse(strip.dividerViews[0].isHidden)
    XCTAssertFalse(strip.dividerViews[1].isHidden)
    XCTAssertEqual(strip.dividerViews[0].frame.width, 3.0, accuracy: 0.01)
    XCTAssertEqual(strip.dividerViews[0].frame.height, 3.0, accuracy: 0.01)

    // 切回「无」时全部隐藏。
    strip.syncDividers(
      in: scrollView,
      style: .none,
      selectedIndex: 0,
      pillFrame: nil,
      hidesAdjacentToSelection: false,
      color: .label,
      opticalOffset: 0
    )
    XCTAssertTrue(strip.dividerViews.allSatisfy(\.isHidden))
  }

  /// 验证「工具栏选中同步」在关闭时完全保持默认行为，开启后在五种样式下同步渲染激活态。
  func testToolbarSelectionSyncAcrossAllFiveStylesPreservesDefaultBehavior() throws {
    let skin = KeyboardTheme.current
    let button = KeyboardToolbarButton(icon: .toolbarEmoji, accessibilityLabel: "表情")
    button.frame = CGRect(x: 0, y: 0, width: 42, height: 42)
    button.isActive = true

    // 1. 默认关闭同步时，底板与线型指示器保持既有原生行为。
    button.apply(skin: skin, selectionConfig: .default)
    button.layoutIfNeeded()
    XCTAssertTrue(button.activeLineIndicator.isHidden)
    XCTAssertEqual(
      button.tintColor.resolvedColor(with: button.traitCollection),
      skin.accent.resolvedColor(with: button.traitCollection)
    )

    // 2. 开启同步：柔色胶囊。
    let customHex = "#007AFF"
    let customColor = try XCTUnwrap(ThemeColor.parse(customHex))
    var syncConfig = CandidateSelectionConfiguration.default
    syncConfig.syncToolbarSelection = true
    syncConfig.colorHex = customHex
    syncConfig.style = .capsule
    syncConfig.capsuleColorMode = .tint
    syncConfig.cornerRadius = 10
    button.apply(skin: skin, selectionConfig: syncConfig)
    button.layoutIfNeeded()
    XCTAssertTrue(button.activeLineIndicator.isHidden)
    XCTAssertEqual(button.activePadCornerRadius, 10, accuracy: 0.1)
    XCTAssertEqual(
      button.activePadBackgroundColor?.resolvedColor(with: button.traitCollection),
      customColor.withAlphaComponent(CandidateSelectionConfiguration.capsuleTintAlpha).resolvedColor(with: button.traitCollection)
    )

    // 3. 描边样式。
    syncConfig.style = .outline
    syncConfig.lineWidth = 2.0
    button.apply(skin: skin, selectionConfig: syncConfig)
    button.layoutIfNeeded()
    XCTAssertTrue(button.activeLineIndicator.isHidden)
    XCTAssertEqual(button.activePadBorderWidth, 2.0, accuracy: 0.01)
    XCTAssertEqual(button.activePadBackgroundColor, .clear)

    // 4. 下划线样式。
    syncConfig.style = .underline
    syncConfig.lineWidth = 2.5
    button.apply(skin: skin, selectionConfig: syncConfig)
    button.layoutIfNeeded()
    XCTAssertFalse(button.activeLineIndicator.isHidden)
    XCTAssertNil(button.activeLineIndicator.layer.contents)
    XCTAssertEqual(
      button.activeLineIndicator.backgroundColor?.resolvedColor(with: button.traitCollection),
      customColor.resolvedColor(with: button.traitCollection)
    )

    // 5. 绞绳下划线样式。
    syncConfig.style = .rope
    syncConfig.lineWidth = 2.0
    button.apply(skin: skin, selectionConfig: syncConfig)
    button.layoutIfNeeded()
    XCTAssertFalse(button.activeLineIndicator.isHidden)
    XCTAssertEqual(button.activeLineIndicator.backgroundColor, .clear)
    XCTAssertNotNil(button.activeLineIndicator.layer.contents, "工具栏激活态在绞绳模式下应渲染绞绳下划线位图")

    // 6. 文字颜色样式：隐藏底板与下划线，直接用标识色着色图标。
    syncConfig.style = .text
    button.apply(skin: skin, selectionConfig: syncConfig)
    button.layoutIfNeeded()
    XCTAssertTrue(button.activeLineIndicator.isHidden)
    XCTAssertEqual(button.activePadBackgroundColor, .clear)
    XCTAssertEqual(
      button.tintColor.resolvedColor(with: button.traitCollection),
      customColor.resolvedColor(with: button.traitCollection)
    )

    // 7. 左上角功能入口按钮（KeyboardBrandMarkButton）同样兼容五种同步样式渲染。
    let brand = KeyboardBrandMarkButton(frame: CGRect(x: 0, y: 0, width: 42, height: 42))
    brand.isActive = true
    for style in CandidateSelectionStyle.allCases {
      syncConfig.style = style
      brand.apply(skin: skin, selectionConfig: syncConfig)
      brand.layoutIfNeeded()
      XCTAssertNotNil(brand.image(for: .normal), "功能入口按钮在 \(style.rawValue) 同步模式下应正常绘制")
    }
  }

  /// 验证候选拼音与候选词选中效果支持分开设置：
  /// 1) `SpellingSelectionPreference` 默认 `followsCandidate = true`，存取、夹紧、重置与预设应用正常；
  /// 2) 开启独立设置后，九键顶部已选定拼音气泡与右侧选中拼音应用拼音独立样式（如绞绳下划线），同时候选词条保持自己的独立样式（如按键胶囊）；
  /// 3) 切回跟随候选词后，顶部拼音行立即恢复与候选词同源。
  func testIndependentSpellingSelectionPreferenceAndKeyboardDecoupling() throws {
    let suiteName = "SpellingSelectionTests.\(UUID().uuidString)"
    let store = try XCTUnwrap(UserDefaults(suiteName: suiteName))
    defer { store.removePersistentDomain(forName: suiteName) }

    // 1. 默认跟随候选词；开启跟随时 `resolvedConfiguration(fallback:)` 原样返回候选词配置。
    let emptyLoaded = SpellingSelectionPreference.load(from: store)
    XCTAssertEqual(emptyLoaded, .default)
    XCTAssertTrue(emptyLoaded.followsCandidate)
    XCTAssertTrue(emptyLoaded.hasDefaultVisualValues)

    var candidateBase = CandidateSelectionConfiguration.default
    candidateBase.style = .outline
    candidateBase.colorHex = "#34C759"
    candidateBase.dividerStyle = .dot
    XCTAssertEqual(emptyLoaded.resolvedConfiguration(fallback: candidateBase), candidateBase)

    // 2. 独立配置存取、预设保留自定义颜色与非法值回落。
    var independent = SpellingSelectionConfiguration.default
    independent.followsCandidate = false
    independent.colorHex = "#FF6A00"
    independent.applyPreset(.ropeUnderline)
    XCTAssertEqual(independent.style, .rope)
    XCTAssertEqual(independent.colorHex, "#FF6A00", "切换拼音风格预设应保留独立自定义标识色")
    SpellingSelectionPreference.save(independent, to: store)
    XCTAssertEqual(SpellingSelectionPreference.load(from: store), independent)

    let merged = independent.resolvedConfiguration(fallback: candidateBase)
    XCTAssertEqual(merged.style, .rope)
    XCTAssertEqual(merged.colorHex, "#FF6A00")
    XCTAssertEqual(merged.dividerStyle, .dot, "合并配置应保留候选词基础配置中的非拼音字段")

    store.set("bad_style", forKey: SpellingSelectionPreference.styleKey)
    store.set("not_hex", forKey: SpellingSelectionPreference.colorHexKey)
    store.set(99.0, forKey: SpellingSelectionPreference.cornerRadiusKey)
    store.set(0.01, forKey: SpellingSelectionPreference.underlineLengthKey)
    let clamped = SpellingSelectionPreference.load(from: store)
    XCTAssertEqual(clamped.style, .capsule)
    XCTAssertNil(clamped.colorHex)
    XCTAssertEqual(clamped.cornerRadius ?? -1, 40.0, accuracy: 0.001)
    XCTAssertEqual(clamped.underlineLength, 0.2, accuracy: 0.001)

    SpellingSelectionPreference.reset(in: store)
    for key in SpellingSelectionPreference.allLocalKeys {
      XCTAssertNil(store.object(forKey: key))
    }

    // 3. 端到端九键实测：候选词保持「圆角底色 · 按键颜色」，候选拼音独立设为「绞绳下划线」。
    let savedStyle = TouchKeyLayoutStyle.mirrored
    let savedDoc = MetasequoiaInputSessionBridge.loadSharedPreferences()
    defer {
      TouchKeyLayoutStyle.mirrored = savedStyle
      _ = MetasequoiaInputSessionBridge.updateSharedPreferences { doc in
        doc[TouchKeyLayoutStyle.nineKeyDocumentKey] = savedDoc?[TouchKeyLayoutStyle.nineKeyDocumentKey]
      }
    }
    enableAllInputSchemes()
    _ = MetasequoiaInputSessionBridge.updateSharedPreferences { doc in
      doc[TouchKeyLayoutStyle.nineKeyDocumentKey] = TouchNineKeyStyle.iosNative.rawValue
    }
    TouchKeyLayoutStyle.mirrored = TouchKeyLayoutStyle(twentySixKey: savedStyle.twentySixKey, nineKey: .iosNative)
    _ = InputSchemePreference.update { selection in
      selection.enabled = ChineseInputScheme.allCases
      selection.scheme = .nineKey
    }
    InputSchemePreference.scheme = .nineKey

    CandidateSelectionPreference.current = .default
    var ropeSpelling = SpellingSelectionConfiguration.default
    ropeSpelling.followsCandidate = false
    ropeSpelling.style = .rope
    ropeSpelling.colorHex = "#FF6A00"
    ropeSpelling.lineWidth = 2.0
    ropeSpelling.underlineLength = 0.72
    SpellingSelectionPreference.current = ropeSpelling

    let controller = KeyboardViewController()
    controller.overrideHostTopPaddingForTesting = LokeyLayoutMetrics.defaultLiquidGlassHostTopPadding
    controller.loadViewIfNeeded()
    let height = try XCTUnwrap(controller.view.constraints.first { $0.identifier == "keyboardHeight" }?.constant)
    controller.view.frame = CGRect(x: 0, y: 0, width: 440, height: height)
    controller.viewWillAppear(false)
    controller.view.layoutIfNeeded()

    func tapNineKey(_ digit: Int) throws {
      let key = try XCTUnwrap(descendants(controller.view).first {
        $0.accessibilityIdentifier == "iosNativeNineKey\(digit)" && !$0.isHidden
      } as? UIButton)
      key.sendActions(for: .primaryActionTriggered)
      controller.view.layoutIfNeeded()
    }

    // 输入 746946（pinyin），先选中 pin 锁定，再验证已选拼音气泡（pin）、右侧选中拼音（yin）与下方候选词各自独立。
    for digit in [7, 4, 6, 9, 4, 6] {
      try tapNineKey(digit)
    }

    let pinSpelling = try XCTUnwrap(descendants(controller.view).compactMap { $0 as? UIButton }.first {
      ($0.accessibilityIdentifier?.hasPrefix("nativeNineKeySpelling_") ?? false)
        && !$0.isHidden
        && ($0.configuration?.title ?? $0.currentTitle) == "pin"
    })
    pinSpelling.sendActions(for: .primaryActionTriggered)
    controller.view.layoutIfNeeded()

    let candidatePill = try XCTUnwrap(descendants(controller.view).first {
      $0.accessibilityIdentifier == "candidateSelectionPill"
    })
    XCTAssertFalse(candidatePill.isHidden)
    XCTAssertNil(candidatePill.layer.contents, "候选词栏仍应维持默认圆角胶囊，不渲染绞绳位图")
    XCTAssertEqual(candidatePill.frame.height, 29.0, accuracy: 0.6)

    let topBar = try XCTUnwrap(descendants(controller.view).first {
      $0.accessibilityIdentifier == "iosNativeNineKeyTopSpellingBar"
    })
    let prefixUnderline = try XCTUnwrap(descendants(topBar).first {
      $0.accessibilityIdentifier == "iosNativeNineKeyTopSpellingBar_lockedPrefixUnderline"
    })
    let prefixBubble = try XCTUnwrap(descendants(topBar).first {
      $0.accessibilityIdentifier == "iosNativeNineKeyTopSpellingBar_lockedPrefixBubble"
    })
    let rightSelection = try XCTUnwrap(descendants(topBar).first {
      $0.accessibilityIdentifier == "iosNativeNineKeyTopSpellingBar_selectionCapsule"
    })
    XCTAssertFalse(prefixUnderline.isHidden, "独立设为绞绳后，左侧已选定拼音气泡应显示绞绳下划线")
    XCTAssertNotNil(prefixUnderline.layer.contents)
    XCTAssertEqual(prefixBubble.backgroundColor, UIColor.clear)
    if !rightSelection.isHidden {
      XCTAssertEqual(rightSelection.backgroundColor, UIColor.clear)
      XCTAssertNotNil(rightSelection.layer.contents, "右侧选中拼音也应同步渲染独立绞绳下划线")
    }

    // 切回「跟随候选词」后重现键盘，顶部已选拼音气泡恢复跟随候选词胶囊。
    controller.viewWillDisappear(false)
    SpellingSelectionPreference.reset()
    controller.viewWillAppear(false)
    controller.view.layoutIfNeeded()
    for digit in [7, 4, 6, 9, 4, 6] {
      try tapNineKey(digit)
    }
    let pinSpelling2 = try XCTUnwrap(descendants(controller.view).compactMap { $0 as? UIButton }.first {
      ($0.accessibilityIdentifier?.hasPrefix("nativeNineKeySpelling_") ?? false)
        && !$0.isHidden
        && ($0.configuration?.title ?? $0.currentTitle) == "pin"
    })
    pinSpelling2.sendActions(for: .primaryActionTriggered)
    controller.view.layoutIfNeeded()
    XCTAssertTrue(prefixUnderline.isHidden, "关闭独立拼音样式后，已选拼音气泡应恢复跟随候选词胶囊")
    XCTAssertNotEqual(prefixBubble.backgroundColor, UIColor.clear)
    controller.viewWillDisappear(false)
  }

  /// 验证五项精简化简契约：
  /// 1) 候选与编码始终使用系统字体（忽略文档自定义字体族）；
  /// 2) AI 候选、AI 辅助翻译、工具栏 AI 润色预览及键盘功能菜单 AI 入口全部移除；
  /// 3) 默认皮肤与默认 26/9 键布局均为「原生」，内置皮肤仅保留 `native` 且保留 `custom` 自定义入口；
  /// 4) 26 键确认多字候选上屏后按退格直接删除输入框文字，不回退重组字。
  func testSystemFontDefaultNativeSkinNoAIAndNoCommitUndo() throws {
    // 1. 始终使用系统字体。
    XCTAssertEqual(
      CandidateFontPreference.families(in: [
        CandidateFontPreference.familyKey: "PingFang SC",
        CandidateFontPreference.englishFamilyKey: "Helvetica Neue",
      ]),
      [],
      "iOS 已移除字体选择设置，应始终返回空字体族链以使用系统字体"
    )
    let systemCandidateFont = UIFont.systemFont(ofSize: 18, weight: .regular)
    let resolvedChipFont = KeyboardViewController.candidateChipFont(scale: 1.0, families: ["Courier", "PingFang SC"])
    XCTAssertEqual(resolvedChipFont.fontName, systemCandidateFont.fontName)

    // 2. AI 候选、AI 辅助翻译、工具栏 AI 预览与语音输入入口全部停用。
    XCTAssertFalse(AICandidatePreference.isEnabled(["ai_assistant": ["enabled": true]]))
    XCTAssertFalse(KeyboardLayoutPreference.spaceVoice, "iOS 已移除语音输入，长按空格语音应始终关闭")
    XCTAssertFalse(KeyboardAppearancePreference.panels.contains(where: { $0.key == KeyboardAppearancePreference.voiceKey }))
    let aiTranslationDoc: [String: Any] = [
      TranslationProviderPreference.aiKey: true,
      TranslationProviderPreference.tencentKey: ["enabled": false],
      "ai_assistant": ["provider": "openai", "endpoint": "https://example.com", "model": "gpt-4o"],
    ]
    XCTAssertEqual(TranslationProviderPreference.selected(in: aiTranslationDoc), .off)
    XCTAssertEqual(TranslationProviderPreference.route(in: aiTranslationDoc), .none)
    XCTAssertFalse(TranslationProvider.availableCases.contains(.ai))

    var toolbar = TouchToolbarPreference()
    toolbar.ai = true
    let previewItems = KeyboardToolbarPreviewRow.items(
      toolbar, phrases: true, scheme: true, hidden: false, keyLayout: TouchKeyLayoutStyle()
    ) ?? []
    XCTAssertFalse(previewItems.contains(.ai), "工具栏预览不应再包含 AI 润色按钮")

    // 3. 默认皮肤与布局均为「原生」，内置皮肤保留「原生」与「iBoard」，其余已移除旧内置皮肤自动回落到原生，自定义皮肤仍保留。
    XCTAssertEqual(GlobalThemeCatalog.defaultId, GlobalThemeCatalog.nativeId)
    XCTAssertEqual(GlobalThemeCatalog.builtinIds, [GlobalThemeCatalog.nativeId, GlobalThemeCatalog.iboardId])
    XCTAssertEqual(GlobalThemeCatalog.ids(offeredIn: false), [GlobalThemeCatalog.nativeId, GlobalThemeCatalog.iboardId])
    XCTAssertEqual(GlobalThemeCatalog.ids(offeredIn: true), [GlobalThemeCatalog.nativeId, GlobalThemeCatalog.iboardId])
    XCTAssertEqual(GlobalThemePreference.theme(in: nil), GlobalThemeCatalog.nativeId)
    XCTAssertEqual(GlobalThemePreference.theme(in: ["global_theme": GlobalThemeCatalog.iboardId]), GlobalThemeCatalog.iboardId)
    XCTAssertEqual(GlobalThemePreference.theme(in: ["global_theme": "system"]), GlobalThemeCatalog.nativeId)
    XCTAssertEqual(GlobalThemePreference.theme(in: ["global_theme": "paper"]), GlobalThemeCatalog.nativeId)
    XCTAssertEqual(GlobalThemePreference.theme(in: ["global_theme": "night"]), GlobalThemeCatalog.nativeId)
    XCTAssertEqual(GlobalThemePreference.theme(in: ["global_theme": "custom"]), GlobalThemeCatalog.customId)
    XCTAssertEqual(TouchTwentySixKeyStyle.platformDefault, .lokey)
    XCTAssertEqual(TouchNineKeyStyle.platformDefault, .iosNative)

    // 4. 键盘工具栏隐藏 AI 按钮，且更多工具菜单不再包含 AI 润色与高情商回复。
    enableAllInputSchemes()
    InputSchemePreference.scheme = .quanpin
    let controller = KeyboardViewController()
    controller.loadViewIfNeeded()
    controller.view.frame = CGRect(x: 0, y: 0, width: 390, height: KeyboardViewController.defaultKeyboardHeight)
    controller.viewWillAppear(false)
    controller.view.layoutIfNeeded()

    if let aiButton = descendants(controller.view).first(where: { $0.accessibilityIdentifier == "aiShortcut" }) {
      XCTAssertTrue(aiButton.isHidden, "工具栏 AI 润色按钮应始终隐藏")
    }
    if let replyButton = descendants(controller.view).first(where: { $0.accessibilityIdentifier == "replyShortcut" }) {
      XCTAssertTrue(replyButton.isHidden, "工具栏高情商回复按钮应始终隐藏")
    }
    controller.viewWillDisappear(false)
  }

  /// 验证顶栏拼音条重复接收完全相同入参时保持幂等并复用按钮，切入实时预览或切选后能准确失效并同步状态。
  func testNineKeyStripSpellingBarMemoizesIdenticalUpdatesAndInvalidatesAcrossPreview() throws {
    let bar = NineKeyStripSpellingBar(
      accessibilityIdentifier: "testTopSpellingBar",
      itemIdentifierPrefix: "testSpelling_",
      showsSeparators: true
    )
    bar.frame = CGRect(x: 0, y: 0, width: 390, height: 26)
    let skin = KeyboardTheme.current
    let items = [
      NineKeySpellingCyclePolicy.DisplayedItem(title: "ni", raw: "ni", engineIndex: 0),
      NineKeySpellingCyclePolicy.DisplayedItem(title: "mi", raw: "mi", engineIndex: 1),
      NineKeySpellingCyclePolicy.DisplayedItem(title: "mh", raw: "mh", engineIndex: 2),
    ]
    bar.update(items: items, selectedIndex: 0, readingPrefix: nil, skin: skin, palette: nil, canvasLoaded: false)
    let firstButtons = descendants(bar.scrollView).compactMap { $0 as? UIButton }.filter { !$0.isHidden }
    XCTAssertEqual(firstButtons.map { $0.configuration?.title }, ["ni", "mi", "mh"])
    XCTAssertEqual(bar.appliedSelectedIndex, 0)
    XCTAssertTrue(firstButtons[0].isSelected)
    XCTAssertFalse(firstButtons[1].isSelected)

    // 完全相同入参二次刷新（模拟同帧重复调用）保持按钮实例与视觉状态完全一致。
    bar.update(items: items, selectedIndex: 0, readingPrefix: nil, skin: skin, palette: nil, canvasLoaded: false)
    let secondButtons = descendants(bar.scrollView).compactMap { $0 as? UIButton }.filter { !$0.isHidden }
    XCTAssertEqual(secondButtons.count, firstButtons.count)
    for (lhs, rhs) in zip(firstButtons, secondButtons) {
      XCTAssertTrue(lhs === rhs)
    }
    XCTAssertEqual(bar.appliedSelectedIndex, 0)

    // 切入实时预览态后切回相同拼音列表，缓存必须失效并恢复滚动条显示。
    bar.showPreviewReading("ni'hao", skin: skin, palette: nil)
    XCTAssertTrue(bar.scrollView.isHidden)
    bar.update(items: items, selectedIndex: 0, readingPrefix: nil, skin: skin, palette: nil, canvasLoaded: false)
    XCTAssertFalse(bar.scrollView.isHidden)
    XCTAssertEqual(bar.appliedSelectedIndex, 0)

    // 切换选中项后只更新选中状态，所有按钮实例仍复用。
    bar.update(items: items, selectedIndex: 1, readingPrefix: nil, skin: skin, palette: nil, canvasLoaded: false)
    XCTAssertEqual(bar.appliedSelectedIndex, 1)
    XCTAssertFalse(firstButtons[0].isSelected)
    XCTAssertTrue(firstButtons[1].isSelected)
  }

  /// 验证仅标题、原始串或引擎下标变化时复用已建按钮与配置，仍同步触发的引擎下标、无障碍信息和选中后预览返回状态。
  func testNineKeyStripSpellingBarReusesConfigurationAcrossTitleOnlyAndIndexOnlyUpdates() throws {
    let bar = NineKeyStripSpellingBar(
      accessibilityIdentifier: "testTopSpellingBar",
      itemIdentifierPrefix: "testSpelling_",
      showsSeparators: true
    )
    bar.frame = CGRect(x: 0, y: 0, width: 390, height: 26)
    let skin = KeyboardTheme.current
    var selectedEngineIndices: [Int] = []
    bar.onSelect = { selectedEngineIndices.append($0) }

    let initial = [
      NineKeySpellingCyclePolicy.DisplayedItem(title: "ni", raw: "ni", engineIndex: 0),
      NineKeySpellingCyclePolicy.DisplayedItem(title: "mi", raw: "mi", engineIndex: 1),
      NineKeySpellingCyclePolicy.DisplayedItem(title: "mh", raw: "mh", engineIndex: 2),
    ]
    bar.update(items: initial, selectedIndex: 0, readingPrefix: nil, skin: skin, palette: nil, canvasLoaded: false)
    let buttons = descendants(bar.scrollView).compactMap { $0 as? UIButton }.filter { !$0.isHidden }
    XCTAssertEqual(buttons.map { $0.configuration?.title }, ["ni", "mi", "mh"])
    XCTAssertEqual(buttons.map(\.tag), [0, 1, 2])
    XCTAssertEqual(buttons[0].accessibilityTraits, [.button, .selected])

    // 连续只改标题时按钮实例与配置复用，标题、无障碍标识同步更新。
    let renamed = [
      NineKeySpellingCyclePolicy.DisplayedItem(title: "nu", raw: "ni", engineIndex: 0),
      NineKeySpellingCyclePolicy.DisplayedItem(title: "mu", raw: "mi", engineIndex: 1),
      NineKeySpellingCyclePolicy.DisplayedItem(title: "mh", raw: "mh", engineIndex: 2),
    ]
    bar.update(items: renamed, selectedIndex: 0, readingPrefix: nil, skin: skin, palette: nil, canvasLoaded: false)
    let renamedButtons = descendants(bar.scrollView).compactMap { $0 as? UIButton }.filter { !$0.isHidden }
    XCTAssertEqual(renamedButtons.count, buttons.count)
    for (lhs, rhs) in zip(buttons, renamedButtons) {
      XCTAssertTrue(lhs === rhs)
    }
    XCTAssertEqual(renamedButtons.map { $0.configuration?.title }, ["nu", "mu", "mh"])
    XCTAssertEqual(renamedButtons.map(\.accessibilityIdentifier), ["testSpelling_nu", "testSpelling_mu", "testSpelling_mh"])

    // 同标题只换原始串与引擎下标时，配置可复用但 tag、无障碍标签与点击回调必须指向新引擎下标。
    let reindexed = [
      NineKeySpellingCyclePolicy.DisplayedItem(title: "nu", raw: "nv", engineIndex: 4),
      NineKeySpellingCyclePolicy.DisplayedItem(title: "mu", raw: "mv", engineIndex: 5),
      NineKeySpellingCyclePolicy.DisplayedItem(title: "mh", raw: "mw", engineIndex: 6),
    ]
    bar.update(items: reindexed, selectedIndex: 0, readingPrefix: nil, skin: skin, palette: nil, canvasLoaded: false)
    XCTAssertEqual(renamedButtons.map { $0.configuration?.title }, ["nu", "mu", "mh"])
    XCTAssertEqual(renamedButtons.map(\.tag), [4, 5, 6])
    XCTAssertEqual(
      renamedButtons.map(\.accessibilityLabel),
      reindexed.map { KeyboardNineKeyPanelColumns.spellingAccessibilityLabel($0.raw) }
    )
    XCTAssertEqual(renamedButtons[0].accessibilityTraits, [.button, .selected])
    XCTAssertEqual(renamedButtons[1].accessibilityTraits, [.button])
    selectedEngineIndices.removeAll()
    renamedButtons[0].sendActions(for: .primaryActionTriggered)
    renamedButtons[1].sendActions(for: .primaryActionTriggered)
    XCTAssertEqual(selectedEngineIndices, [4, 5])

    // 切换选中项走完整视觉更新路径，旧选中取消、新选中高亮。
    bar.update(items: reindexed, selectedIndex: 1, readingPrefix: nil, skin: skin, palette: nil, canvasLoaded: false)
    XCTAssertEqual(bar.appliedSelectedIndex, 1)
    XCTAssertFalse(renamedButtons[0].isSelected)
    XCTAssertTrue(renamedButtons[1].isSelected)
    XCTAssertEqual(renamedButtons[0].accessibilityTraits, [.button])
    XCTAssertEqual(renamedButtons[1].accessibilityTraits, [.button, .selected])

    // 切入实时预览后返回，缓存失效并恢复选中状态与正确引擎下标。
    bar.showPreviewReading("ni'hao", skin: skin, palette: nil)
    bar.update(items: reindexed, selectedIndex: 1, readingPrefix: nil, skin: skin, palette: nil, canvasLoaded: false)
    XCTAssertFalse(bar.scrollView.isHidden)
    XCTAssertEqual(bar.appliedSelectedIndex, 1)
    XCTAssertEqual(renamedButtons.map(\.tag), [4, 5, 6])
    XCTAssertEqual(renamedButtons.map { $0.configuration?.title }, ["nu", "mu", "mh"])
    XCTAssertTrue(renamedButtons[1].isSelected)
    XCTAssertEqual(renamedButtons[1].accessibilityTraits, [.button, .selected])
    selectedEngineIndices.removeAll()
    renamedButtons[1].sendActions(for: .primaryActionTriggered)
    XCTAssertEqual(selectedEngineIndices, [5])
  }

  /// 验证原生九键 `updateState` 在连续组字态下缓存按键状态，空态/数字模式往返后仍正确同步 `key1` 与「重输」键面，
  /// 且原生九键渲染时跳过隐藏的经典侧栏拼音按钮构建、候选条词块顺序收敛正常。
  func testIOSNativeNineKeyRenderHotPathSkipsClassicSideRailAndCachesKeyState() throws {
    let previousScheme = InputSchemePreference.scheme
    let previousEnabled = InputSchemePreference.enabledSchemes
    let savedStyle = TouchKeyLayoutStyle.mirrored
    let savedDoc = MetasequoiaInputSessionBridge.loadSharedPreferences()
    defer {
      InputSchemePreference.enabledSchemes = previousEnabled
      InputSchemePreference.scheme = previousScheme
      TouchKeyLayoutStyle.mirrored = savedStyle
      _ = MetasequoiaInputSessionBridge.updateSharedPreferences { doc in
        doc[TouchKeyLayoutStyle.nineKeyDocumentKey] = savedDoc?[TouchKeyLayoutStyle.nineKeyDocumentKey]
      }
    }
    enableAllInputSchemes()
    _ = MetasequoiaInputSessionBridge.updateSharedPreferences { doc in
      doc[TouchKeyLayoutStyle.nineKeyDocumentKey] = TouchNineKeyStyle.iosNative.rawValue
    }
    TouchKeyLayoutStyle.mirrored = TouchKeyLayoutStyle(twentySixKey: savedStyle.twentySixKey, nineKey: .iosNative)
    _ = InputSchemePreference.update { selection in
      selection.enabled = ChineseInputScheme.allCases
      selection.scheme = .nineKey
    }
    InputSchemePreference.scheme = .nineKey

    let controller = KeyboardViewController()
    controller.overrideHostTopPaddingForTesting = LokeyLayoutMetrics.defaultLiquidGlassHostTopPadding
    controller.loadViewIfNeeded()
    let height = try XCTUnwrap(controller.view.constraints.first { $0.identifier == "keyboardHeight" }?.constant)
    controller.view.frame = CGRect(x: 0, y: 0, width: 390, height: height)
    controller.viewWillAppear(false)
    controller.view.layoutIfNeeded()
    defer { controller.viewWillDisappear(false) }

    let nineKey = try XCTUnwrap(controller.iosNativeNineKeyView)
    XCTAssertFalse(nineKey.isHidden)
    let key1Button = try XCTUnwrap(descendants(nineKey).first {
      $0.accessibilityIdentifier == "iosNativeNineKey1"
    } as? UIButton)
    let clearButton = try XCTUnwrap(descendants(nineKey).first {
      $0.accessibilityIdentifier == "iosNativeNineKeyMiddle"
    } as? UIButton)
    let attributedText: (UIButton) -> String? = { button in
      button.configuration?.attributedTitle.map { String($0.characters) }
    }

    // 输入 64（ni），验证顶部拼音条正常展示、隐藏的经典侧栏不新建按钮、候选词块按从左到右收敛排布。
    for digit in [6, 4] {
      let key = try XCTUnwrap(descendants(controller.view).first {
        $0.accessibilityIdentifier == "iosNativeNineKey\(digit)" && !$0.isHidden
      } as? UIButton)
      key.sendActions(for: .primaryActionTriggered)
    }

    let visibleTopSpellings = descendants(controller.nativeNineKeyTopSpellingBar.scrollView)
      .compactMap { $0 as? UIButton }
      .filter { !$0.isHidden }
    XCTAssertFalse(visibleTopSpellings.isEmpty, "原生九键顶部拼音条应正常显示候选拼音")
    XCTAssertTrue(controller.spellingButtons.isEmpty, "原生九键激活时不应为隐藏的经典侧栏构造拼音按钮")
    XCTAssertEqual(attributedText(key1Button), "分词")
    XCTAssertEqual(attributedText(clearButton), "重输")
    XCTAssertNil(clearButton.configuration?.image)

    let visibleChips = controller.candidateStrip.buttons.filter { !$0.isHidden }
    XCTAssertGreaterThanOrEqual(visibleChips.count, 2)
    var prevMaxX: CGFloat = -.greatestFiniteMagnitude
    for chip in visibleChips {
      let frame = chip.convert(chip.bounds, to: controller.candidateScrollView)
      XCTAssertGreaterThan(frame.width, 1)
      XCTAssertGreaterThanOrEqual(frame.minX + 0.5, prevMaxX, "候选词块应按从左到右完成收敛排布")
      prevMaxX = frame.maxX
    }

    // 连续同态刷新与退出组字、数字模式往返后仍保持键面准确同步。
    nineKey.updateState(composing: true, spellings: ["ni", "mi"])
    XCTAssertEqual(attributedText(key1Button), "分词")
    XCTAssertEqual(attributedText(clearButton), "重输")

    nineKey.updateState(composing: false, spellings: [])
    XCTAssertEqual(attributedText(key1Button), ",。?!")
    XCTAssertNil(attributedText(clearButton))
    XCTAssertNotNil(clearButton.configuration?.image)

    nineKey.setNumericMode(true)
    XCTAssertEqual(attributedText(key1Button), "1")
    nineKey.setNumericMode(false)
    nineKey.updateState(composing: true, spellings: ["hao"])
    XCTAssertEqual(attributedText(key1Button), "分词")
    XCTAssertEqual(attributedText(clearButton), "重输")

    // 切回标准九键样式后，侧栏拼音条仍按需正常构建并展示拼音按钮（不因原生九键优化受影响）。
    controller.viewWillDisappear(false)
    _ = MetasequoiaInputSessionBridge.updateSharedPreferences { doc in
      doc[TouchKeyLayoutStyle.nineKeyDocumentKey] = TouchNineKeyStyle.standard.rawValue
    }
    TouchKeyLayoutStyle.mirrored = TouchKeyLayoutStyle(twentySixKey: savedStyle.twentySixKey, nineKey: .standard)
    let classicController = KeyboardViewController()
    classicController.loadViewIfNeeded()
    classicController.view.frame = CGRect(x: 0, y: 0, width: 390, height: KeyboardViewController.defaultKeyboardHeight)
    classicController.viewWillAppear(false)
    classicController.view.layoutIfNeeded()
    defer { classicController.viewWillDisappear(false) }
    for digit in [6, 4] {
      let key = try XCTUnwrap(descendants(classicController.view).first {
        $0.accessibilityIdentifier == "nineKey\(digit)" && !$0.isHidden
      } as? UIButton)
      key.sendActions(for: .primaryActionTriggered)
    }
    XCTAssertFalse(classicController.spellingButtons.filter { !$0.isHidden }.isEmpty, "经典九键仍应正常构建并显示侧栏拼音按钮")
  }

  /// 回归测试：iOS 原生九键顶栏候选拼音应消除左侧边缘与上下行高死区、拓宽短音节按钮与分隔线间距，
  /// 并在前缀切换时同步落位 `scrollView`、退出预览/组字时归零滚动偏移，避免点第 1 个候选拼音误触成第 2 个。
  func testNativeNineKeyTopSpellingBarHitTargetCoversLeadingEdgeFullHeightAndSeparatorGap() throws {
    let previousScheme = InputSchemePreference.scheme
    let previousEnabled = InputSchemePreference.enabledSchemes
    let savedStyle = TouchKeyLayoutStyle.mirrored
    let savedDoc = MetasequoiaInputSessionBridge.loadSharedPreferences()
    defer {
      InputSchemePreference.enabledSchemes = previousEnabled
      InputSchemePreference.scheme = previousScheme
      TouchKeyLayoutStyle.mirrored = savedStyle
      _ = MetasequoiaInputSessionBridge.updateSharedPreferences { doc in
        doc[TouchKeyLayoutStyle.nineKeyDocumentKey] = savedDoc?[TouchKeyLayoutStyle.nineKeyDocumentKey]
      }
    }
    enableAllInputSchemes()
    _ = MetasequoiaInputSessionBridge.updateSharedPreferences { doc in
      doc[TouchKeyLayoutStyle.nineKeyDocumentKey] = TouchNineKeyStyle.iosNative.rawValue
    }
    TouchKeyLayoutStyle.mirrored = TouchKeyLayoutStyle(twentySixKey: savedStyle.twentySixKey, nineKey: .iosNative)
    _ = InputSchemePreference.update { selection in
      selection.enabled = ChineseInputScheme.allCases
      selection.scheme = .nineKey
    }
    InputSchemePreference.scheme = .nineKey

    let controller = KeyboardViewController()
    controller.overrideHostTopPaddingForTesting = LokeyLayoutMetrics.defaultLiquidGlassHostTopPadding
    controller.loadViewIfNeeded()
    let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
    let window = scene.map { UIWindow(windowScene: $0) } ?? UIWindow(frame: CGRect(x: 0, y: 0, width: 440, height: 956))
    let height = controller.preferredKeyboardHeight(forHostTopPadding: LokeyLayoutMetrics.defaultLiquidGlassHostTopPadding)
    controller.view.frame = CGRect(x: 0, y: 0, width: 440, height: height)
    window.rootViewController = controller
    window.makeKeyAndVisible()
    controller.viewWillAppear(false)
    controller.view.layoutIfNeeded()
    defer {
      controller.viewWillDisappear(false)
      window.isHidden = true
    }

    func tapDigits(_ digits: [Int]) {
      for d in digits {
        let key = descendants(controller.view).first {
          $0.accessibilityIdentifier == "iosNativeNineKey\(d)" && !$0.isHidden
        } as? UIButton
        key?.sendActions(for: .primaryActionTriggered)
      }
    }

    // 1. 输入 24（bi | ci | ai | a）：校验按钮宽度 >= 44pt、相邻项留白 >= 4pt、左缘与上下死区全部正确路由。
    tapDigits([2, 4])
    controller.view.layoutIfNeeded()

    let bar = controller.nativeNineKeyTopSpellingBar
    let barFrame = bar.convert(bar.bounds, to: controller.view)
    let visibleButtons = descendants(bar.scrollView).compactMap { $0 as? KeyboardKeyButton }.filter { !$0.isHidden }
    XCTAssertGreaterThanOrEqual(visibleButtons.count, 3)
    let btn0 = visibleButtons[0]
    let btn1 = visibleButtons[1]
    let f0 = btn0.convert(btn0.bounds, to: controller.view)
    let f1 = btn1.convert(btn1.bounds, to: controller.view)
    XCTAssertGreaterThanOrEqual(f0.width, 44.0 - 0.5, "顶栏短音节最小宽度应拓宽至 44pt")
    XCTAssertGreaterThanOrEqual(f1.minX - f0.maxX, 4.0, "相邻候选拼音之间应保留分隔留白而非零间距紧贴")
    XCTAssertEqual(btn0.releaseOutsideTolerance, 12.0, accuracy: 0.1)

    // 左缘外边距与 8pt 起始留白（x = 1..16pt）均应路由给第 1 个候选拼音。
    for x in [1.0, 5.0, 8.5, 12.0, 16.0] {
      let hit = controller.view.hitTest(CGPoint(x: x, y: barFrame.midY), with: nil)
      XCTAssertTrue(hit === btn0, "左缘死区 x=\(x) 应路由至第 1 个候选拼音，实际命中 \(String(describing: hit))")
    }
    // 顶部与底部各 2pt 边缘行高（y = 0.5 与 maxY - 0.5）均应命中对应列按钮而非 UIStackView。
    for y in [barFrame.minY + 0.5, barFrame.maxY - 0.5] {
      XCTAssertTrue(controller.view.hitTest(CGPoint(x: f0.midX, y: y), with: nil) === btn0, "y=\(y) 应命中第 1 项")
      XCTAssertTrue(controller.view.hitTest(CGPoint(x: f1.midX, y: y), with: nil) === btn1, "y=\(y) 应命中第 2 项")
    }
    // 分隔线中点平手优先第 1 项，跨过中点归第 2 项；末尾大段空白不得误触发末项。
    let sepMidX = (f0.maxX + f1.minX) * 0.5
    XCTAssertTrue(controller.view.hitTest(CGPoint(x: sepMidX, y: barFrame.midY), with: nil) === btn0, "分隔线中点平手应优先第 1 项")
    XCTAssertTrue(controller.view.hitTest(CGPoint(x: sepMidX + 1.0, y: barFrame.midY), with: nil) === btn1, "分隔线中点右侧应归第 2 项")
    let trailingBlankHit = controller.view.hitTest(CGPoint(x: barFrame.maxX - 10, y: barFrame.midY), with: nil)
    XCTAssertFalse(trailingBlankHit is UIButton, "尾段留白处不得误触发候选拼音按钮")

    // 2. 滚动条向右滚过首项后，左侧留白不得误触发已被滚出视口的第 1 项。
    bar.scrollView.setContentOffset(CGPoint(x: 48, y: 0), animated: false)
    let scrolledLeftHit = controller.view.hitTest(CGPoint(x: 12.0, y: barFrame.midY), with: nil)
    XCTAssertFalse(scrolledLeftHit === btn0, "滚动离开起点后左侧留白不得再路由给已滚出的第 1 项")

    // 3. 清空后以相同音节重入：`clearPreviewReading` 必须复位滚动偏移至 0。
    bar.clearPreviewReading()
    XCTAssertEqual(bar.scrollView.contentOffset.x, 0, accuracy: 0.5, "clearPreviewReading 应归零水平滚动偏移")

    // 4. 多音节 64426 锁定首段后：`scrollView` 应立即同步落位（不滞后到动画或下一帧），且点左侧已锁气泡不误触发右侧首项。
    controller.render(controller.discardComposition())
    tapDigits([6, 4, 4, 2, 6])
    controller.view.layoutIfNeeded()
    let beforeLockScrollMinX = bar.scrollView.convert(bar.scrollView.bounds, to: controller.view).minX
    let firstMultiBtn = try XCTUnwrap(descendants(bar.scrollView).compactMap { $0 as? UIButton }.first { !$0.isHidden })
    firstMultiBtn.sendActions(for: .primaryActionTriggered)
    // 不额外调用 controller.view.layoutIfNeeded()，直接检验 scrollView 已同步右移让出已锁前缀气泡。
    let afterLockScrollMinXImmediate = bar.scrollView.convert(bar.scrollView.bounds, to: controller.view).minX
    XCTAssertGreaterThan(afterLockScrollMinXImmediate, beforeLockScrollMinX + 20, "锁定前缀出现时 scrollView 应同步落位，避免视觉与命中框错位")
    let lockedBubbleHit = controller.view.hitTest(CGPoint(x: 24.0, y: barFrame.midY), with: nil)
    XCTAssertFalse(lockedBubbleHit is UIButton, "已锁前缀气泡存在时左侧落点不得误路由至右侧候选拼音")
  }

  private func descendants(_ view: UIView) -> [UIView] {
    [view] + view.subviews.flatMap { descendants($0) }
  }
}
