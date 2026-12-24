import ObjectiveC.runtime
import UIKit
import XCTest

@MainActor
final class NativeSkinStudioTests: XCTestCase {
  private var savedTheme: String!
  private var savedCustomThemeDoc: Any?
  private var savedGlobalThemeDoc: Any?
  private var savedLayoutGeometry: KeyboardGeometry!
  private var savedHeightAdjustment: Double = 0

  override func setUp() {
    super.setUp()
    enableAllInputSchemes()
    savedTheme = GlobalThemePreference.selected
    let doc = MetasequoiaInputSessionBridge.loadSharedPreferences()
    savedGlobalThemeDoc = doc?["global_theme"]
    savedCustomThemeDoc = doc?["custom_theme"]
    savedLayoutGeometry = KeyboardLayoutPreference.geometry
    savedHeightAdjustment = KeyboardLayoutPreference.heightAdjustment
  }

  override func tearDown() {
    let globalTheme = savedGlobalThemeDoc
    let customTheme = savedCustomThemeDoc
    _ = MetasequoiaInputSessionBridge.updateSharedPreferences { doc in
      doc["global_theme"] = globalTheme
      doc["custom_theme"] = customTheme
    }
    if let doc = MetasequoiaInputSessionBridge.loadSharedPreferences() {
      GlobalThemePreference.mirror(doc)
      KeyboardTheme.reload(doc)
    }
    KeyboardLayoutPreference.keySpacing = savedLayoutGeometry.keySpacing
    KeyboardLayoutPreference.rowSpacing = savedLayoutGeometry.rowSpacing
    KeyboardLayoutPreference.heightAdjustment = savedHeightAdjustment
    super.tearDown()
  }

  func testNativeBaseDefaultsAndNormalizationBounds() {
    let base = CustomKeyboardSkin.nativeBase()
    XCTAssertEqual(base.usesSystemBackdrop, true)
    XCTAssertEqual(base.followsNativePalette, true)
    XCTAssertTrue(base.usesDynamicNativePalette)
    XCTAssertTrue(base.usesNativeSystemBackdrop)
    XCTAssertEqual(base.keyOpacity ?? 0, 0.75, accuracy: 0.001)
    XCTAssertEqual(base.cornerRadius, Double(SystemKeyboardTokens.cornerRadius), accuracy: 0.001)

    var dirty = base
    dirty.keyOpacity = 0.05
    dirty.cornerRadius = 99
    dirty.rowSpacing = 1
    dirty.keySpacing = 50
    dirty.heightAdjustment = 200
    dirty.candidateSelectionStyle = "invalid-style"
    dirty.candidateCapsuleColorMode = "unknown"
    dirty.candidateDividerStyle = "dash"
    dirty.candidateBarScale = 2.5
    dirty.candidateBarOpacity = -0.3
    dirty.candidateSelectionColor = 0xFF123456

    let normalized = dirty.normalized
    XCTAssertEqual(normalized.keyOpacity ?? 0, 0.25, accuracy: 0.001)
    XCTAssertEqual(normalized.cornerRadius, 25.0, accuracy: 0.001)
    XCTAssertEqual(normalized.rowSpacing ?? 0, 4.0, accuracy: 0.001)
    XCTAssertEqual(normalized.keySpacing ?? 0, 10.0, accuracy: 0.001)
    XCTAssertEqual(normalized.heightAdjustment ?? 0, 48.0, accuracy: 0.001)
    XCTAssertNil(normalized.candidateSelectionStyle)
    XCTAssertNil(normalized.candidateCapsuleColorMode)
    XCTAssertNil(normalized.candidateDividerStyle)
    XCTAssertEqual(normalized.candidateBarScale ?? 0, 1.25, accuracy: 0.001)
    XCTAssertEqual(normalized.candidateBarOpacity ?? -1, 0.0, accuracy: 0.001)
    XCTAssertEqual(normalized.candidateSelectionColor, 0x123456)
  }

  func testDynamicNativePaletteAdaptsLightAndDarkAndRespectsKeyOpacity() {
    var design = CustomKeyboardSkin.nativeBase()
    design.keyOpacity = 0.45
    design.candidateSelectionColor = 0xE63946
    let theme = KeyboardTheme.designed(design)

    XCTAssertTrue(theme.drawsNativeBackground)
    XCTAssertTrue(theme.followsNativePalette)

    let lightTraits = UITraitCollection(userInterfaceStyle: .light)
    let darkTraits = UITraitCollection(userInterfaceStyle: .dark)
    let lightKey = theme.keyBackground.resolvedColor(with: lightTraits)
    let darkKey = theme.keyBackground.resolvedColor(with: darkTraits)

    var lr: CGFloat = 0, lg: CGFloat = 0, lb: CGFloat = 0, la: CGFloat = 0
    var dr: CGFloat = 0, dg: CGFloat = 0, db: CGFloat = 0, da: CGFloat = 0
    XCTAssertTrue(lightKey.getRed(&lr, green: &lg, blue: &lb, alpha: &la))
    XCTAssertTrue(darkKey.getRed(&dr, green: &dg, blue: &db, alpha: &da))
    XCTAssertEqual(la, 0.45, accuracy: 0.01, "浅色键帽应按 keyOpacity 绘制")
    XCTAssertEqual(da, 0.45, accuracy: 0.01, "深色键帽应按 keyOpacity 绘制")
    XCTAssertGreaterThan(lr, 0.95, "浅色原生键帽应偏白")
    XCTAssertLessThan(dr, 0.40, "深色原生键帽应为深灰")

    XCTAssertEqual(CustomKeyboardSkin.rgb(theme.candidateAccent), 0xE63946, "自定义首选高亮色应覆盖 candidateAccent")
  }

  func testCandidateOverridesAndStripBackgroundOpacity() {
    var design = CustomKeyboardSkin.nativeBase()
    design.candidateSelectionStyle = CandidateSelectionStyle.rope.rawValue
    design.candidateCapsuleColorMode = CandidateCapsuleColorMode.tint.rawValue
    design.candidateSelectionColor = 0x2A9D8F
    design.candidateDividerStyle = CandidateDividerStyle.dot.rawValue

    let merged = design.applyingCandidateOverrides(to: CandidateSelectionConfiguration.default)
    XCTAssertEqual(merged.style, .rope)
    XCTAssertEqual(merged.capsuleColorMode, .tint)
    XCTAssertEqual(merged.colorHex, "#2A9D8F")
    XCTAssertEqual(merged.dividerStyle, .dot)

    // 候选栏底板透明度：0 保持原生通透（nativeBackgroundFill），0.6 绘制半透明底板
    design.candidateBarOpacity = 0.0
    let clearFill = KeyboardViewController.stripBackground(.designed(design), palette: nil)
    XCTAssertEqual(clearFill.cgColor.alpha, KeyboardTheme.nativeBackgroundFillAlpha, accuracy: 0.01)

    design.candidateBarOpacity = 0.6
    let frostedFill = KeyboardViewController.stripBackground(.designed(design), palette: nil)
    let resolvedFrosted = frostedFill.resolvedColor(with: UITraitCollection(userInterfaceStyle: .light))
    XCTAssertEqual(resolvedFrosted.cgColor.alpha, 0.6, accuracy: 0.02)
  }

  func testSharedPreferencesRoundTripPreservesAllNativeStudioFields() throws {
    var design = CustomKeyboardSkin.nativeBase()
    design.keyOpacity = 0.55
    design.cornerRadius = 15.0
    design.borderWidth = 1.0
    design.shadow = 0.15
    design.rowSpacing = 7.5
    design.keySpacing = 4.5
    design.heightAdjustment = 24.0
    design.candidateSelectionStyle = CandidateSelectionStyle.outline.rawValue
    design.candidateCapsuleColorMode = CandidateCapsuleColorMode.tint.rawValue
    design.candidateSelectionColor = 0x3A86FF
    design.candidateDividerStyle = CandidateDividerStyle.line.rawValue
    design.candidateBarScale = 1.15
    design.candidateBarOpacity = 0.50

    XCTAssertTrue(GlobalThemePreference.apply(design), "Rust 共享偏好文档应接受全部原生皮肤定制字段")
    let reloaded = KeyboardTheme.reload(MetasequoiaInputSessionBridge.loadSharedPreferences())
    let roundTripped = try XCTUnwrap(reloaded.design)

    XCTAssertEqual(roundTripped.usesSystemBackdrop, true)
    XCTAssertEqual(roundTripped.followsNativePalette, true)
    XCTAssertEqual(roundTripped.keyOpacity ?? 0, 0.55, accuracy: 0.001)
    XCTAssertEqual(roundTripped.cornerRadius, 15.0, accuracy: 0.001)
    XCTAssertEqual(roundTripped.borderWidth, 1.0, accuracy: 0.001)
    XCTAssertEqual(roundTripped.shadow, 0.15, accuracy: 0.001)
    XCTAssertEqual(roundTripped.rowSpacing ?? 0, 7.5, accuracy: 0.001)
    XCTAssertEqual(roundTripped.keySpacing ?? 0, 4.5, accuracy: 0.001)
    XCTAssertEqual(roundTripped.heightAdjustment ?? 0, 24.0, accuracy: 0.001)
    XCTAssertEqual(roundTripped.candidateSelectionStyle, CandidateSelectionStyle.outline.rawValue)
    XCTAssertEqual(roundTripped.candidateCapsuleColorMode, CandidateCapsuleColorMode.tint.rawValue)
    XCTAssertEqual(roundTripped.candidateSelectionColor, 0x3A86FF)
    XCTAssertEqual(roundTripped.candidateDividerStyle, CandidateDividerStyle.line.rawValue)
    XCTAssertEqual(roundTripped.candidateBarScale ?? 0, 1.15, accuracy: 0.001)
    XCTAssertEqual(roundTripped.candidateBarOpacity ?? 0, 0.50, accuracy: 0.001)
  }

  func testKeyboardControllerAppliesCustomHeightAndRestoresGlobalHeightOnNativeSwitch() throws {
    KeyboardLayoutPreference.heightAdjustment = 0
    XCTAssertTrue(GlobalThemePreference.save(GlobalThemeCatalog.nativeId))

    let controller = KeyboardViewController()
    controller.loadViewIfNeeded()
    controller.view.frame = CGRect(x: 0, y: 0, width: 390, height: KeyboardViewController.defaultKeyboardHeight)
    controller.viewWillAppear(false)
    controller.view.layoutIfNeeded()
    defer { controller.viewDidDisappear(false) }

    let baselineHeight = controller.preferredContentSize.height

    var tallDesign = CustomKeyboardSkin.nativeBase()
    tallDesign.heightAdjustment = 26.0
    tallDesign.keySpacing = 4.0
    tallDesign.cornerRadius = 16.0
    tallDesign.candidateBarOpacity = 0.55
    XCTAssertTrue(GlobalThemePreference.apply(tallDesign))
    controller.viewWillAppear(false)
    controller.view.layoutIfNeeded()

    let heightOnlyDelta = controller.preferredContentSize.height - baselineHeight
    XCTAssertEqual(heightOnlyDelta, 26.0, accuracy: 1.0, "切换到仅高度覆盖的定制皮肤后键盘高度应同步增加 26pt")

    // 再叠加行距覆盖 12pt：行距增量应进一步反映在键盘总高度上
    tallDesign.rowSpacing = 12.0
    XCTAssertTrue(GlobalThemePreference.apply(tallDesign))
    controller.viewWillAppear(false)
    controller.view.layoutIfNeeded()
    XCTAssertGreaterThan(controller.preferredContentSize.height, baselineHeight + 26.0, "叠加更大行距后总高度应继续增加")

    // 切回内置原生皮肤后，高度自动回退至全局基准高度，不污染全局高度设置
    XCTAssertTrue(GlobalThemePreference.save(GlobalThemeCatalog.nativeId))
    controller.viewWillAppear(false)
    controller.view.layoutIfNeeded()
    XCTAssertEqual(controller.preferredContentSize.height, baselineHeight, accuracy: 1.0, "切回原生皮肤后应恢复全局高度")
    XCTAssertEqual(KeyboardLayoutPreference.heightAdjustment, 0, accuracy: 0.01, "全局高度偏好不得被皮肤覆盖污染")
  }

  func testNativeNineKeyButtonsRenderSingleLayerWithoutSkinKeySurfaceGhosting() throws {
    let savedScheme = InputSchemePreference.scheme
    let savedStyle = TouchKeyLayoutStyle.mirrored
    let savedNineDoc = MetasequoiaInputSessionBridge.loadSharedPreferences()?[TouchKeyLayoutStyle.nineKeyDocumentKey]
    defer {
      InputSchemePreference.scheme = savedScheme
      TouchKeyLayoutStyle.mirrored = savedStyle
      _ = MetasequoiaInputSessionBridge.updateSharedPreferences { doc in
        doc[TouchKeyLayoutStyle.nineKeyDocumentKey] = savedNineDoc
      }
    }

    InputSchemePreference.scheme = .nineKey
    TouchKeyLayoutStyle.mirrored = TouchKeyLayoutStyle(nineKey: .iosNative)
    XCTAssertTrue(MetasequoiaInputSessionBridge.updateSharedPreferences { doc in
      doc[TouchKeyLayoutStyle.nineKeyDocumentKey] = TouchNineKeyStyle.iosNative.rawValue
    })

    var design = CustomKeyboardSkin.nativeBase()
    design.keyOpacity = 0.25
    design.cornerRadius = 25.0
    XCTAssertTrue(GlobalThemePreference.apply(design))

    let controller = KeyboardViewController()
    controller.loadViewIfNeeded()
    controller.view.frame = CGRect(x: 0, y: 0, width: 390, height: KeyboardViewController.defaultKeyboardHeight)
    controller.viewWillAppear(false)
    controller.view.layoutIfNeeded()
    defer { controller.viewDidDisappear(false) }

    func allViews(_ root: UIView) -> [UIView] { [root] + root.subviews.flatMap(allViews) }
    let nativeView = try XCTUnwrap(allViews(controller.view).first { $0 is IOSNativeNineKeyView } as? IOSNativeNineKeyView)
    let buttons = allViews(nativeView).compactMap { $0 as? UIButton }.filter { !$0.isHidden }
    XCTAssertGreaterThanOrEqual(buttons.count, 16)

    for btn in buttons {
      XCTAssertNil(
        btn.configuration?.background.customView,
        "原生九键按钮 \(btn.accessibilityIdentifier ?? "") 不得叠加 SkinKeySurfaceView，否则低透明度大圆角会产生双层边缘重影"
      )
      XCTAssertEqual(btn.configuration?.background.cornerRadius ?? 0, 25.0, accuracy: 0.1)
      if btn !== nativeView.returnButton {
        let resolved = btn.configuration?.background.backgroundColor?.resolvedColor(
          with: UITraitCollection(userInterfaceStyle: .dark))
        XCTAssertEqual(resolved?.cgColor.alpha ?? 0, 0.25, accuracy: 0.02, "原生九键非回车键应严格保持单层 25% 不透明度")
      }
    }
  }

  func testSingleSkinSupportsIndependentTwentySixKeyAndNineKeyAppearance() throws {
    let savedScheme = InputSchemePreference.scheme
    let savedStyle = TouchKeyLayoutStyle.mirrored
    let savedNineDoc = MetasequoiaInputSessionBridge.loadSharedPreferences()?[TouchKeyLayoutStyle.nineKeyDocumentKey]
    defer {
      InputSchemePreference.scheme = savedScheme
      TouchKeyLayoutStyle.mirrored = savedStyle
      _ = MetasequoiaInputSessionBridge.updateSharedPreferences { doc in
        doc[TouchKeyLayoutStyle.nineKeyDocumentKey] = savedNineDoc
      }
    }

    TouchKeyLayoutStyle.mirrored = TouchKeyLayoutStyle(nineKey: .iosNative)
    XCTAssertTrue(MetasequoiaInputSessionBridge.updateSharedPreferences { doc in
      doc[TouchKeyLayoutStyle.nineKeyDocumentKey] = TouchNineKeyStyle.iosNative.rawValue
    })

    var splitSkin = CustomKeyboardSkin.nativeBase()
    splitSkin.twentySixKey = SkinLayoutOverrides(
      keyOpacity: 0.85,
      cornerRadius: 8.0,
      rowSpacing: 11.0,
      heightAdjustment: 22.0,
      candidateSelectionStyle: CandidateSelectionStyle.underline.rawValue
    )
    splitSkin.nineKey = SkinLayoutOverrides(
      keyOpacity: 0.30,
      cornerRadius: 19.0,
      rowSpacing: 6.5,
      heightAdjustment: 4.0,
      candidateSelectionStyle: CandidateSelectionStyle.outline.rawValue
    )

    // 1. 验证 Rust 共享偏好无损保存两套布局独立覆盖
    XCTAssertTrue(GlobalThemePreference.apply(splitSkin))
    let reloaded = KeyboardTheme.reload(MetasequoiaInputSessionBridge.loadSharedPreferences())
    let theme26 = reloaded.resolved(forNineKey: false)
    let theme9 = reloaded.resolved(forNineKey: true)
    XCTAssertEqual(theme26.cornerRadius, 8.0, accuracy: 0.01)
    XCTAssertEqual(theme9.cornerRadius, 19.0, accuracy: 0.01)
    XCTAssertEqual(theme26.design?.keyOpacity ?? 0, 0.85, accuracy: 0.01)
    XCTAssertEqual(theme9.design?.keyOpacity ?? 0, 0.30, accuracy: 0.01)
    XCTAssertEqual(theme26.design?.candidateSelectionStyle, CandidateSelectionStyle.underline.rawValue)
    XCTAssertEqual(theme9.design?.candidateSelectionStyle, CandidateSelectionStyle.outline.rawValue)

    // 2. 在控制器中切到 9 键时，原生九键应应用 9 键专属圆角（19pt）与不透明度（30%）且无重影
    InputSchemePreference.scheme = .nineKey
    let nineController = KeyboardViewController()
    nineController.loadViewIfNeeded()
    nineController.view.frame = CGRect(x: 0, y: 0, width: 390, height: KeyboardViewController.defaultKeyboardHeight)
    nineController.viewWillAppear(false)
    nineController.view.layoutIfNeeded()
    defer { nineController.viewDidDisappear(false) }

    func allViews(_ root: UIView) -> [UIView] { [root] + root.subviews.flatMap(allViews) }
    let nativeView = try XCTUnwrap(allViews(nineController.view).first { $0 is IOSNativeNineKeyView } as? IOSNativeNineKeyView)
    let key2 = try XCTUnwrap(nativeView.digitButtons[2])
    XCTAssertNil(key2.configuration?.background.customView)
    XCTAssertEqual(key2.configuration?.background.cornerRadius ?? 0, 19.0, accuracy: 0.1)
    let nineAlpha = key2.configuration?.background.backgroundColor?.resolvedColor(
      with: UITraitCollection(userInterfaceStyle: .light)).cgColor.alpha ?? 0
    XCTAssertEqual(nineAlpha, 0.30, accuracy: 0.02)

    // 3. 切到 26 键时，键盘高度和键帽外观应按 26 键专属参数（8pt 圆角、85% 不透明度）渲染
    InputSchemePreference.scheme = .quanpin
    let fullController = KeyboardViewController()
    fullController.loadViewIfNeeded()
    fullController.view.frame = CGRect(x: 0, y: 0, width: 390, height: KeyboardViewController.defaultKeyboardHeight)
    fullController.viewWillAppear(false)
    fullController.view.layoutIfNeeded()
    defer { fullController.viewDidDisappear(false) }

    let letterQ = try XCTUnwrap(allViews(fullController.view).first {
      ($0 as? UIButton)?.accessibilityLabel == "字母 Q"
    } as? UIButton)
    let surface26 = try XCTUnwrap(letterQ.configuration?.background.customView as? SkinKeySurfaceView)
    XCTAssertEqual(surface26.design.cornerRadius, 8.0, accuracy: 0.1)
    XCTAssertEqual(surface26.design.keyOpacity ?? 0, 0.85, accuracy: 0.02)
  }

  func testShiftAndDeleteIconsLockOfficialMediumSymbolScaleForTwentySixAndNineKey() throws {
    let savedScheme = InputSchemePreference.scheme
    let savedStyle = TouchKeyLayoutStyle.mirrored
    let savedNineDoc = MetasequoiaInputSessionBridge.loadSharedPreferences()?[TouchKeyLayoutStyle.nineKeyDocumentKey]
    defer {
      InputSchemePreference.scheme = savedScheme
      TouchKeyLayoutStyle.mirrored = savedStyle
      _ = MetasequoiaInputSessionBridge.updateSharedPreferences { doc in
        doc[TouchKeyLayoutStyle.nineKeyDocumentKey] = savedNineDoc
      }
    }

    func allViews(_ root: UIView) -> [UIView] { [root] + root.subviews.flatMap(allViews) }

    // 1. 26 键：大写键与删除键均显式锁定 19pt .regular .medium，不再被 UIButton.Configuration 放大为 .large
    InputSchemePreference.scheme = .quanpin
    let fullController = KeyboardViewController()
    fullController.loadViewIfNeeded()
    fullController.view.frame = CGRect(x: 0, y: 0, width: 390, height: KeyboardViewController.defaultKeyboardHeight)
    fullController.viewWillAppear(false)
    fullController.view.layoutIfNeeded()
    defer { fullController.viewDidDisappear(false) }

    let shiftBtn = try XCTUnwrap(allViews(fullController.view).first { $0.accessibilityIdentifier == "shiftButton" } as? UIButton)
    let delete26Btn = try XCTUnwrap(allViews(fullController.view).first { $0.accessibilityIdentifier == "letterDeleteKey" } as? UIButton)
    XCTAssertEqual(shiftBtn.configuration?.preferredSymbolConfigurationForImage, KeyboardViewController.functionSymbolConfig)
    XCTAssertEqual(delete26Btn.configuration?.preferredSymbolConfigurationForImage, KeyboardViewController.functionSymbolConfig)

    // 2. 原生九键：删除键显式锁定 21.5pt .regular .medium（贴合官方九键实测 23.4×19.6pt）
    InputSchemePreference.scheme = .nineKey
    TouchKeyLayoutStyle.mirrored = TouchKeyLayoutStyle(nineKey: .iosNative)
    XCTAssertTrue(MetasequoiaInputSessionBridge.updateSharedPreferences { doc in
      doc[TouchKeyLayoutStyle.nineKeyDocumentKey] = TouchNineKeyStyle.iosNative.rawValue
    })
    let nineController = KeyboardViewController()
    nineController.loadViewIfNeeded()
    nineController.view.frame = CGRect(x: 0, y: 0, width: 390, height: KeyboardViewController.defaultKeyboardHeight)
    nineController.viewWillAppear(false)
    nineController.view.layoutIfNeeded()
    defer { nineController.viewDidDisappear(false) }

    let delete9Btn = try XCTUnwrap(allViews(nineController.view).first { $0.accessibilityIdentifier == "iosNativeNineKeyDelete" } as? UIButton)
    XCTAssertEqual(delete9Btn.configuration?.preferredSymbolConfigurationForImage, KeyboardViewController.nineKeyDeleteSymbolConfig)
    XCTAssertNotEqual(KeyboardViewController.nineKeyDeleteSymbolConfig, KeyboardViewController.functionSymbolConfig)
  }

  func testQuanpinTypoCorrectionHidesRedundantRawLettersAfterCandidates() throws {
    let savedScheme = InputSchemePreference.scheme
    defer { InputSchemePreference.scheme = savedScheme }

    InputSchemePreference.scheme = .quanpin
    let controller = KeyboardViewController()
    controller.loadViewIfNeeded()
    controller.view.frame = CGRect(x: 0, y: 0, width: 390, height: KeyboardViewController.defaultKeyboardHeight)
    controller.viewWillAppear(false)
    controller.view.layoutIfNeeded()
    defer { controller.viewDidDisappear(false) }

    func allViews(_ root: UIView) -> [UIView] { [root] + root.subviews.flatMap(allViews) }
    func tapLetter(_ ch: String) throws {
      let btn = try XCTUnwrap(allViews(controller.view).first {
        guard let b = $0 as? UIButton, !b.isHidden else { return false }
        return b.accessibilityLabel == "字母 \(ch.uppercased())"
      } as? UIButton)
      btn.sendActions(for: .primaryActionTriggered)
    }

    try tapLetter("a")
    try tapLetter("d")
    try tapLetter("n")
    controller.view.layoutIfNeeded()

    let chips = allViews(controller.view).compactMap { view -> UIButton? in
      guard let btn = view as? UIButton, !btn.isHidden,
            let id = btn.accessibilityIdentifier, id.hasPrefix("candidate-") else { return nil }
      return btn
    }
    XCTAssertFalse(chips.isEmpty, "输入 adn 应产生纠错候选词")
    for chip in chips {
      let attrTitle = chip.configuration?.attributedTitle.map { String($0.characters) }
        ?? chip.configuration?.title ?? ""
      XCTAssertFalse(attrTitle.lowercased().contains("adn"), "纠错候选不应再附带原始字母后缀 adn：\(attrTitle)")
      XCTAssertFalse((chip.accessibilityLabel ?? "").contains("编码提示 adn"), "无障碍标签也不应播报冗余纠错字母 adn")
    }
  }

  func testLiveSwitchingBetweenNumericPadTwentySixKeyEnglishAndNineKeyAppliesNineKeyCustomSkin() throws {
    let savedScheme = InputSchemePreference.scheme
    let savedStyle = TouchKeyLayoutStyle.mirrored
    let savedNineDoc = MetasequoiaInputSessionBridge.loadSharedPreferences()?[TouchKeyLayoutStyle.nineKeyDocumentKey]
    defer {
      InputSchemePreference.scheme = savedScheme
      TouchKeyLayoutStyle.mirrored = savedStyle
      _ = MetasequoiaInputSessionBridge.updateSharedPreferences { doc in
        doc[TouchKeyLayoutStyle.nineKeyDocumentKey] = savedNineDoc
      }
    }

    TouchKeyLayoutStyle.mirrored = TouchKeyLayoutStyle(nineKey: .iosNative)
    XCTAssertTrue(MetasequoiaInputSessionBridge.updateSharedPreferences { doc in
      doc[TouchKeyLayoutStyle.nineKeyDocumentKey] = TouchNineKeyStyle.iosNative.rawValue
    })

    var splitSkin = CustomKeyboardSkin.nativeBase()
    splitSkin.twentySixKey = SkinLayoutOverrides(
      keyOpacity: 0.85,
      cornerRadius: 6.0,
      borderWidth: 0.5,
      rowSpacing: 11.0,
      keySpacing: 4.0,
      heightAdjustment: 24.0,
      candidateSelectionStyle: CandidateSelectionStyle.underline.rawValue,
      candidateBarOpacity: 0.20
    )
    splitSkin.nineKey = SkinLayoutOverrides(
      keyOpacity: 0.30,
      cornerRadius: 19.0,
      borderWidth: 1.5,
      rowSpacing: 12.0,
      keySpacing: 8.5,
      heightAdjustment: 6.0,
      candidateSelectionStyle: CandidateSelectionStyle.outline.rawValue,
      candidateBarOpacity: 0.65
    )
    XCTAssertTrue(GlobalThemePreference.apply(splitSkin))

    InputSchemePreference.scheme = .quanpin
    let controller = KeyboardViewController()
    controller.loadViewIfNeeded()
    let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
    window.overrideUserInterfaceStyle = .dark
    window.rootViewController = controller
    window.makeKeyAndVisible()
    controller.view.frame = CGRect(x: 0, y: 0, width: 390, height: KeyboardViewController.defaultKeyboardHeight)
    controller.viewWillAppear(false)
    controller.viewIsAppearing(false)
    controller.view.layoutIfNeeded()
    defer {
      controller.viewDidDisappear(false)
      window.isHidden = true
      window.rootViewController = nil
    }

    func allViews(_ root: UIView) -> [UIView] { [root] + root.subviews.flatMap(allViews) }
    func tap(_ id: String) throws {
      let control = try XCTUnwrap(allViews(controller.view).first {
        guard let c = $0 as? UIControl, !c.isHidden else { return false }
        return c.accessibilityIdentifier == id
      } as? UIControl, "应能找到可见控件 \(id)")
      control.sendActions(for: .primaryActionTriggered)
      controller.view.layoutIfNeeded()
    }
    func stripAlpha() throws -> CGFloat {
      let strip = try XCTUnwrap(allViews(controller.view).first { $0.accessibilityIdentifier == "candidateStrip" })
      let color = try XCTUnwrap(strip.backgroundColor?.resolvedColor(with: controller.traitCollection))
      return color.cgColor.alpha
    }
    func assertNineKeySkinActive(_ context: String) throws {
      let nativeView = try XCTUnwrap(
        allViews(controller.view).first { ($0 as? IOSNativeNineKeyView)?.isHidden == false } as? IOSNativeNineKeyView,
        "\(context)：应显示 IOSNativeNineKeyView"
      )
      let key2 = try XCTUnwrap(nativeView.digitButtons[2])
      let key3 = try XCTUnwrap(nativeView.digitButtons[3])
      let key5 = try XCTUnwrap(nativeView.digitButtons[5])
      XCTAssertNil(key2.configuration?.background.customView, "\(context)：圆角扁平自定义皮肤不应叠加 SkinKeySurfaceView")
      XCTAssertEqual(key2.configuration?.background.cornerRadius ?? 0, 19.0, accuracy: 0.1, "\(context)：九键圆角应为 19pt")
      XCTAssertEqual(key2.configuration?.background.strokeWidth ?? 0, 1.5, accuracy: 0.05, "\(context)：九键边框应为 1.5pt")
      let alpha = key2.configuration?.background.backgroundColor?.resolvedColor(with: controller.traitCollection).cgColor.alpha ?? 0
      XCTAssertEqual(alpha, 0.30, accuracy: 0.02, "\(context)：九键不透明度应为 30%")
      let key2Frame = key2.convert(key2.bounds, to: nativeView)
      let key3Frame = key3.convert(key3.bounds, to: nativeView)
      let key5Frame = key5.convert(key5.bounds, to: nativeView)
      XCTAssertEqual(key3Frame.minX - key2Frame.maxX, 8.5, accuracy: 0.6, "\(context)：九键水平键距应为 8.5pt")
      XCTAssertEqual(key5Frame.minY - key2Frame.maxY, 12.0, accuracy: 0.6, "\(context)：九键垂直行距应为 12pt")
      XCTAssertEqual(try stripAlpha(), 0.65, accuracy: 0.03, "\(context)：九键候选栏底板透明度应为 65%")
    }
    func assertTwentySixKeySkinActive(_ context: String) throws {
      let letterQ = try XCTUnwrap(allViews(controller.view).first {
        ($0 as? UIButton)?.accessibilityLabel == "字母 Q" && !$0.isHidden
      } as? UIButton, "\(context)：应显示 26 键字母 Q")
      let surface = try XCTUnwrap(letterQ.configuration?.background.customView as? SkinKeySurfaceView)
      XCTAssertEqual(surface.design.cornerRadius, 6.0, accuracy: 0.1, "\(context)：26 键圆角应为 6pt")
      XCTAssertEqual(surface.design.keyOpacity ?? 0, 0.85, accuracy: 0.02, "\(context)：26 键不透明度应为 85%")
      XCTAssertEqual(try stripAlpha(), 0.20, accuracy: 0.03, "\(context)：26 键候选栏底板透明度应为 20%")
    }

    // 1. 进入纯数字输入框（4×3 数字盘），此时当前方案为 26 键；通过工具栏方案面板切到拼音九键
    controller.applyInputContext(keyboardType: .numberPad, documentIdentifier: UUID())
    controller.view.layoutIfNeeded()
    try tap("schemeButton")
    try tap("schemeCard-nineKey")
    try assertNineKeySkinActive("从纯数字盘切到拼音九键")
    let nineKeyHeightWithPlus6 = controller.preferredContentSize.height

    // 验证九键独立高度覆盖确实生效：把九键高度微调从 +6pt 改为 +26pt，总高应精确增加 20pt
    var tallerNineSkin = splitSkin
    tallerNineSkin.nineKey?.heightAdjustment = 26.0
    XCTAssertTrue(GlobalThemePreference.apply(tallerNineSkin))
    controller.viewWillAppear(false)
    controller.view.layoutIfNeeded()
    XCTAssertEqual(
      controller.preferredContentSize.height - nineKeyHeightWithPlus6,
      20.0,
      accuracy: 1.0,
      "九键独立高度微调从 +6pt 调整到 +26pt 时，键盘总高应精确增加 20pt"
    )
    XCTAssertTrue(GlobalThemePreference.apply(splitSkin))
    controller.viewWillAppear(false)
    controller.view.layoutIfNeeded()

    // 2. 在同一控制器内切到 26 键，应立即生效 26 键外观与独立高度
    try tap("schemeButton")
    try tap("schemeCard-quanpin")
    try assertTwentySixKeySkinActive("从九键切到 26 键")
    let twentySixHeightWithPlus24 = controller.preferredContentSize.height
    var baseTwentySixSkin = splitSkin
    baseTwentySixSkin.twentySixKey?.heightAdjustment = 0.0
    XCTAssertTrue(GlobalThemePreference.apply(baseTwentySixSkin))
    controller.viewWillAppear(false)
    controller.view.layoutIfNeeded()
    XCTAssertEqual(
      twentySixHeightWithPlus24 - controller.preferredContentSize.height,
      24.0,
      accuracy: 1.0,
      "26 键独立高度微调 +24pt 应精确反映在键盘总高上"
    )
    XCTAssertTrue(GlobalThemePreference.apply(splitSkin))
    controller.viewWillAppear(false)
    controller.view.layoutIfNeeded()

    // 3. 在同一控制器内再次切回九键（复用已创建的 IOSNativeNineKeyView），必须立刻切回九键自定义外观
    try tap("schemeButton")
    try tap("schemeCard-nineKey")
    try assertNineKeySkinActive("复用已有九键视图再次切回九键")

    // 4. 点九键左侧 ABC 切入英文 26 键，再点底栏「中」切回九键，双方外观必须实时切换
    try tap("iosNativeNineKeyABC")
    try assertTwentySixKeySkinActive("九键点 ABC 切到英文 26 键")
    try tap("bottomLanguageKey")
    try assertNineKeySkinActive("英文 26 键点中切回九键")

    // 5. 在九键状态下进入新的纯数字框（4×3 数字盘），点底栏「九键」按钮与点方案面板「拼音九键」均应回到带九键外观的原生九键
    controller.applyInputContext(keyboardType: .numberPad, documentIdentifier: UUID())
    controller.view.layoutIfNeeded()
    try tap("layoutToggleButton")
    try assertNineKeySkinActive("纯数字盘点底栏九键切回原生九键")

    controller.applyInputContext(keyboardType: .numberPad, documentIdentifier: UUID())
    controller.view.layoutIfNeeded()
    try tap("schemeButton")
    try tap("schemeCard-nineKey")
    try assertNineKeySkinActive("纯数字盘点方案面板拼音九键切回原生九键")
  }

  func testIOSNativeNineKeyRenderedPixelsReflectCustomCornerRadiusAndOpacityWithoutGhosting() throws {
    let savedScheme = InputSchemePreference.scheme
    let savedStyle = TouchKeyLayoutStyle.mirrored
    let savedNineDoc = MetasequoiaInputSessionBridge.loadSharedPreferences()?[TouchKeyLayoutStyle.nineKeyDocumentKey]
    defer {
      InputSchemePreference.scheme = savedScheme
      TouchKeyLayoutStyle.mirrored = savedStyle
      _ = MetasequoiaInputSessionBridge.updateSharedPreferences { doc in
        doc[TouchKeyLayoutStyle.nineKeyDocumentKey] = savedNineDoc
      }
    }

    InputSchemePreference.scheme = .nineKey
    TouchKeyLayoutStyle.mirrored = TouchKeyLayoutStyle(nineKey: .iosNative)
    XCTAssertTrue(MetasequoiaInputSessionBridge.updateSharedPreferences { doc in
      doc[TouchKeyLayoutStyle.nineKeyDocumentKey] = TouchNineKeyStyle.iosNative.rawValue
    })

    var design = CustomKeyboardSkin.nativeBase()
    design.keyOpacity = 0.25
    design.cornerRadius = 25.0
    XCTAssertTrue(GlobalThemePreference.apply(design))

    let controller = KeyboardViewController()
    controller.loadViewIfNeeded()
    let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
    window.overrideUserInterfaceStyle = .dark
    window.rootViewController = controller
    window.makeKeyAndVisible()
    controller.view.frame = CGRect(x: 0, y: 0, width: 390, height: KeyboardViewController.defaultKeyboardHeight)
    controller.viewWillAppear(false)
    controller.viewIsAppearing(false)
    controller.view.layoutIfNeeded()
    defer {
      controller.viewDidDisappear(false)
      window.isHidden = true
      window.rootViewController = nil
    }

    func allViews(_ root: UIView) -> [UIView] { [root] + root.subviews.flatMap(allViews) }
    let nativeView = try XCTUnwrap(allViews(controller.view).first { $0 is IOSNativeNineKeyView } as? IOSNativeNineKeyView)
    let key2 = try XCTUnwrap(nativeView.digitButtons[2])
    XCTAssertGreaterThan(key2.bounds.width, 40)
    XCTAssertGreaterThan(key2.bounds.height, 40)

    let format = UIGraphicsImageRendererFormat()
    format.scale = 1
    format.opaque = false
    let rendered = UIGraphicsImageRenderer(size: key2.bounds.size, format: format).image { ctx in
      key2.layer.render(in: ctx.cgContext)
    }
    let cg = try XCTUnwrap(rendered.cgImage)
    let width = cg.width
    let height = cg.height
    var rgba = [UInt8](repeating: 0, count: width * height * 4)
    let colorSpace = CGColorSpaceCreateDeviceRGB()
    let bitmapContext = try XCTUnwrap(CGContext(
      data: &rgba,
      width: width,
      height: height,
      bitsPerComponent: 8,
      bytesPerRow: width * 4,
      space: colorSpace,
      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ))
    bitmapContext.draw(cg, in: CGRect(x: 0, y: 0, width: width, height: height))
    func alphaAt(_ x: Int, _ y: Int) -> Double {
      Double(rgba[(y * width + x) * 4 + 3]) / 255.0
    }

    // 25pt 满圆角：九键按键左上角顶点 (1, 1) 与 (6, 2) 必须被裁切透明；距顶部 6pt 水平居中（避开文字）应为单层 25% 透明而非不透明或双层叠加（~44%）
    XCTAssertLessThan(alphaAt(1, 1), 0.05, "25pt 大圆角按键左上角像素必须透明，不能画成直角")
    XCTAssertLessThan(alphaAt(6, 2), 0.05, "25pt 胶囊圆角按键左上肩部像素也应被裁切透明")
    let topEdgeFillAlpha = alphaAt(width / 2, 5)
    XCTAssertEqual(topEdgeFillAlpha, 0.25, accuracy: 0.06, "单层 25% 透明按键填充区应渲染真实约 25% alpha")

    // 验证 SkinKeySurfaceView 在 18pt（> 32% 短边）不会提前退化为 24.5pt 半高胶囊，而在 25pt 时完整达到半高胶囊
    let keyRect = CGRect(x: 0, y: 0, width: 80, height: 49)
    let path18 = SkinKeySurfaceView.path(in: keyRect, shape: .rounded, radius: 18)
    let path25 = SkinKeySurfaceView.path(in: keyRect, shape: .rounded, radius: 25)
    XCTAssertTrue(path18.contains(CGPoint(x: 2, y: 18)), "18pt 圆角在 y=18 应已贴近左直边，不应提前退化为 24.5pt 胶囊")
    XCTAssertFalse(path25.contains(CGPoint(x: 2, y: 14)), "25pt 胶囊圆角在 y=14 左肩部应在圆弧之外")

    // 切到胶囊键形 + 玻璃材质时，九键应切换为单层 SkinKeySurfaceView 且底层 backgroundColor 保持透明
    var glassCapsule = CustomKeyboardSkin.nativeBase()
    glassCapsule.keyOpacity = 0.40
    glassCapsule.keyShape = .capsule
    glassCapsule.keyMaterial = .glass
    XCTAssertTrue(GlobalThemePreference.apply(glassCapsule))
    controller.viewWillAppear(false)
    controller.view.layoutIfNeeded()
    XCTAssertTrue(key2.configuration?.background.customView is SkinKeySurfaceView, "特殊键形/材质应在九键上启用单层 SkinKeySurfaceView")
    XCTAssertEqual(key2.configuration?.background.backgroundColor?.cgColor.alpha ?? 0, 0, accuracy: 0.001, "启用 SkinKeySurfaceView 时底层 backgroundColor 必须为透明")
  }
}
