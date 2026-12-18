import XCTest

final class KeyboardKitParityEnhancementTests: XCTestCase {
  func testQuickPunctuationOptionsDeduplicatesPreservingOrder() {
    XCTAssertEqual(
      KeyHoldCalloutPolicy.quickPunctuationOptions(symbols: ["，", "。", "，", "？", "", "！"]),
      ["，", "。", "？", "！"]
    )
  }

  func testPeriodOptionsByKeyboardType() {
    XCTAssertEqual(
      KeyHoldCalloutPolicy.periodOptions(keyboardType: .URL, handwriting: false),
      [".com", ".cn", ".net", ".org", ".edu"]
    )
    XCTAssertEqual(
      KeyHoldCalloutPolicy.periodOptions(keyboardType: .emailAddress, handwriting: false),
      [".com", ".cn", ".net", ".org", "@"]
    )
    XCTAssertTrue(KeyHoldCalloutPolicy.periodOptions(keyboardType: .URL, handwriting: true).isEmpty)
    XCTAssertTrue(KeyHoldCalloutPolicy.periodOptions(keyboardType: .default, handwriting: false).isEmpty)
    XCTAssertTrue(KeyHoldCalloutPolicy.commitsDirectText(".com"))
    XCTAssertFalse(KeyHoldCalloutPolicy.commitsDirectText("。"))
  }

  func testSymbolLayerOptionsCoverNumericCurrencyAndDashVariants() {
    XCTAssertEqual(KeyHoldCalloutPolicy.symbolLayerOptions(for: "0", chinese: true), ["0", "°"])
    XCTAssertEqual(KeyHoldCalloutPolicy.symbolLayerOptions(for: "-", chinese: true), ["-", "—", "–", "•"])
    XCTAssertEqual(KeyHoldCalloutPolicy.symbolLayerOptions(for: "/", chinese: false), ["/", "\\"])
    XCTAssertEqual(KeyHoldCalloutPolicy.symbolLayerOptions(for: "$", chinese: false), ["$", "￥", "€", "£", "¥"])
    XCTAssertTrue(KeyHoldCalloutPolicy.symbolLayerOptions(for: "#", chinese: false).isEmpty)
  }

  func testReturnKeyStylePolicyDistinguishesNativeDefaultFromActionOrConfirm() {
    XCTAssertFalse(ReturnKeyStylePolicy.usesActionAccent(isNativeSkin: true, confirmsComposition: false, returnKeyType: .default))
    XCTAssertTrue(ReturnKeyStylePolicy.usesActionAccent(isNativeSkin: true, confirmsComposition: true, returnKeyType: .default))
    XCTAssertTrue(ReturnKeyStylePolicy.usesActionAccent(isNativeSkin: true, confirmsComposition: false, returnKeyType: .search))
    XCTAssertTrue(ReturnKeyStylePolicy.usesActionAccent(isNativeSkin: true, confirmsComposition: false, returnKeyType: .send))
    XCTAssertTrue(ReturnKeyStylePolicy.usesActionAccent(isNativeSkin: false, confirmsComposition: false, returnKeyType: .default))
  }

  func testUrlAndEmailBottomPolicy() {
    XCTAssertEqual(KeyboardContextBottomPolicy.quickPunctuationFace(keyboardType: .URL, customQuickPunctuation: false), "/")
    XCTAssertEqual(KeyboardContextBottomPolicy.quickPunctuationFace(keyboardType: .emailAddress, customQuickPunctuation: false), "@")
    XCTAssertNil(KeyboardContextBottomPolicy.quickPunctuationFace(keyboardType: .URL, customQuickPunctuation: true))
    XCTAssertNil(KeyboardContextBottomPolicy.quickPunctuationFace(keyboardType: .default, customQuickPunctuation: false))
    XCTAssertTrue(KeyboardContextBottomPolicy.showsIndependentPeriodKey(keyboardType: .URL))
    XCTAssertTrue(KeyboardContextBottomPolicy.showsIndependentPeriodKey(keyboardType: .emailAddress))
    XCTAssertFalse(KeyboardContextBottomPolicy.showsIndependentPeriodKey(keyboardType: .default))
  }

  func testBackspaceRepeatPolicyAccelerationAndWordDeletion() {
    let step1 = BackspaceRepeatPolicy.interval(forStep: 1)
    let step8 = BackspaceRepeatPolicy.interval(forStep: 8)
    let step16 = BackspaceRepeatPolicy.interval(forStep: 16)
    let step24 = BackspaceRepeatPolicy.interval(forStep: 24)
    XCTAssertEqual(step1, BackspaceRepeatPolicy.startInterval, accuracy: 0.0001)
    XCTAssertGreaterThan(step1, step8)
    XCTAssertGreaterThan(step8, step16)
    XCTAssertGreaterThan(step16, step24)
    XCTAssertGreaterThanOrEqual(step24, BackspaceRepeatPolicy.floorInterval)

    // 切入按词删除后主动放慢到 wordDeleteInterval（0.14s），防止误删整段。
    XCTAssertEqual(BackspaceRepeatPolicy.interval(forStep: 18, deletesWord: true), BackspaceRepeatPolicy.wordDeleteInterval, accuracy: 0.0001)
    XCTAssertGreaterThan(BackspaceRepeatPolicy.interval(forStep: 18, deletesWord: true), step16)

    // 宿主 IPC 耗时漂移补偿：正常扣减耗时、超时保底 1ms、非有限值安全兜底。
    XCTAssertEqual(BackspaceRepeatPolicy.compensatedDelay(targetInterval: 0.075, hostElapsed: 0.025), 0.050, accuracy: 0.0001)
    XCTAssertEqual(BackspaceRepeatPolicy.compensatedDelay(targetInterval: 0.060, hostElapsed: 0.120), BackspaceRepeatPolicy.minimumScheduledDelay, accuracy: 0.0001)
    XCTAssertEqual(BackspaceRepeatPolicy.compensatedDelay(targetInterval: 0.060, hostElapsed: -0.02), 0.060, accuracy: 0.0001)
    XCTAssertEqual(BackspaceRepeatPolicy.compensatedDelay(targetInterval: 0.060, hostElapsed: .nan), 0.060, accuracy: 0.0001)

    XCTAssertFalse(BackspaceRepeatPolicy.deletesWord(step: 20, hasComposition: true, composesInPlace: false, isChineseMode: false, hasInk: false))
    XCTAssertFalse(BackspaceRepeatPolicy.deletesWord(step: 20, hasComposition: false, composesInPlace: false, isChineseMode: true, hasInk: false))
    XCTAssertFalse(BackspaceRepeatPolicy.deletesWord(step: 10, hasComposition: false, composesInPlace: false, isChineseMode: false, hasInk: false))
    XCTAssertTrue(BackspaceRepeatPolicy.deletesWord(step: 18, hasComposition: false, composesInPlace: false, isChineseMode: false, hasInk: false))

    XCTAssertEqual(BackspaceRepeatPolicy.wordDeleteCount(beforeCursor: nil), 1)
    XCTAssertEqual(BackspaceRepeatPolicy.wordDeleteCount(beforeCursor: ""), 1)
    XCTAssertEqual(BackspaceRepeatPolicy.wordDeleteCount(beforeCursor: "hello world"), 5)
    XCTAssertEqual(BackspaceRepeatPolicy.wordDeleteCount(beforeCursor: "hello world  "), 7)
    XCTAssertEqual(BackspaceRepeatPolicy.wordDeleteCount(beforeCursor: "don't"), 5)
    XCTAssertEqual(BackspaceRepeatPolicy.wordDeleteCount(beforeCursor: "hello\n"), 1)
  }

  @MainActor
  func testUrlContextExposesSlashAndPeriodOnPhoneBottomRow() throws {
    let controller = KeyboardViewController()
    controller.loadViewIfNeeded()
    controller.view.frame = CGRect(x: 0, y: 0, width: 390, height: KeyboardViewController.defaultKeyboardHeight)
    controller.view.layoutIfNeeded()

    controller.applyInputContext(keyboardType: .URL, documentIdentifier: UUID())
    controller.view.layoutIfNeeded()

    let descendants = allSubviews(in: controller.view)
    let toggle = try XCTUnwrap(descendants.first { $0.accessibilityIdentifier == "layoutToggleButton" } as? UIButton)
    let space = try XCTUnwrap(descendants.first { $0.accessibilityIdentifier == "spaceKey" } as? UIButton)
    let quick = try XCTUnwrap(descendants.first { $0.accessibilityIdentifier == "quickPunctuationKey" } as? UIButton)
    let period = try XCTUnwrap(descendants.first { $0.accessibilityIdentifier == "bottomPeriodKey" } as? UIButton)
    let enter = try XCTUnwrap(descendants.first { $0.accessibilityIdentifier == "returnKey" } as? UIButton)
    XCTAssertFalse(quick.isHidden)
    XCTAssertEqual(quick.configuration?.title, "/")
    XCTAssertNil(quick.menu)
    XCTAssertFalse(period.isHidden)
    XCTAssertEqual(period.configuration?.title, ".")
    assertOrderedNonOverlapping([toggle, space, quick, period, enter], in: controller.view)
    controller.viewDidDisappear(false)
  }

  @MainActor
  func testEmailContextLaysOutBottomRowWithoutCollapseOrOverlap() throws {
    let originalHideLanguageKey = KeyboardLayoutPreference.hideLanguageKey
    defer { KeyboardLayoutPreference.hideLanguageKey = originalHideLanguageKey }
    KeyboardLayoutPreference.hideLanguageKey = true

    let controller = KeyboardViewController()
    controller.loadViewIfNeeded()
    controller.view.frame = CGRect(x: 0, y: 0, width: 390, height: KeyboardViewController.defaultKeyboardHeight)
    controller.view.layoutIfNeeded()

    controller.applyInputContext(keyboardType: .emailAddress, documentIdentifier: UUID())
    controller.view.layoutIfNeeded()

    let descendants = allSubviews(in: controller.view)
    let toggle = try XCTUnwrap(descendants.first { $0.accessibilityIdentifier == "layoutToggleButton" } as? UIButton)
    let space = try XCTUnwrap(descendants.first { $0.accessibilityIdentifier == "spaceKey" } as? UIButton)
    let quick = try XCTUnwrap(descendants.first { $0.accessibilityIdentifier == "quickPunctuationKey" } as? UIButton)
    let period = try XCTUnwrap(descendants.first { $0.accessibilityIdentifier == "bottomPeriodKey" } as? UIButton)
    let enter = try XCTUnwrap(descendants.first { $0.accessibilityIdentifier == "returnKey" } as? UIButton)

    XCTAssertFalse(quick.isHidden)
    XCTAssertEqual(quick.configuration?.title, "@")
    XCTAssertFalse(period.isHidden)
    XCTAssertEqual(period.configuration?.title, ".")
    assertOrderedNonOverlapping([toggle, space, quick, period, enter], in: controller.view)
    XCTAssertGreaterThan(space.bounds.width, 100)

    // 切到 123 层时，独立 `.` 键必须隐藏且底行各键正常排布不重叠。
    toggle.sendActions(for: .touchUpInside)
    controller.view.layoutIfNeeded()
    XCTAssertTrue(period.isHidden)
    assertOrderedNonOverlapping([toggle, space, enter], in: controller.view)
    controller.viewDidDisappear(false)
  }

  func testTouchBottomRowLayoutUrlOrEmailContextPreservesTotalWeightAndLanguageOrder() {
    let english = TouchBottomRowLayout.englishTwentySixKey(globe: false, language: false)
    let adjustedEnglish = TouchBottomRowLayout.withUrlOrEmailContext(english, includeContextPunctuation: true)
    XCTAssertEqual(adjustedEnglish.map(\.slot), [.layer, .space, .comma, .period, .returnKey])
    XCTAssertEqual(adjustedEnglish.reduce(0) { $0 + $1.weight }, 10.0, accuracy: 0.001)

    for style in TouchTwentySixKeyStyle.allCases {
      let base = TouchBottomRowLayout.twentySixKey(style, globe: false, language: true)
      let adjusted = TouchBottomRowLayout.withUrlOrEmailContext(base, includeContextPunctuation: true)
      XCTAssertTrue(adjusted.contains(where: { $0.slot == .comma }), "\(style)")
      XCTAssertTrue(adjusted.contains(where: { $0.slot == .period }), "\(style)")
      XCTAssertEqual(adjusted.reduce(0) { $0 + $1.weight }, 10.0, accuracy: 0.001, "\(style)")
      let leftLang = TouchBottomRowLayout.languageBeforeSpace(adjusted)
      let languageIndex = leftLang.firstIndex(where: { $0.slot == .language })
      let spaceIndex = leftLang.firstIndex(where: { $0.slot == .space })
      XCTAssertNotNil(spaceIndex, "\(style)")
      XCTAssertNotNil(languageIndex, "\(style)")
      if let languageIndex, let spaceIndex {
        XCTAssertLessThan(languageIndex, spaceIndex, "\(style)")
      }
      XCTAssertEqual(leftLang.reduce(0) { $0 + $1.weight }, 10.0, accuracy: 0.001, "\(style)")
    }
  }

  @MainActor
  private func assertOrderedNonOverlapping(_ buttons: [UIButton], in root: UIView,
                                           file: StaticString = #filePath, line: UInt = #line) {
    var previousMaxX: CGFloat = -1
    for button in buttons {
      XCTAssertFalse(button.isHidden, "\(button.accessibilityIdentifier ?? "") 不应隐藏", file: file, line: line)
      let frame = button.convert(button.bounds, to: root)
      XCTAssertGreaterThan(frame.width, 20, "\(button.accessibilityIdentifier ?? "") 宽度异常: \(frame)", file: file, line: line)
      XCTAssertGreaterThan(frame.height, 20, "\(button.accessibilityIdentifier ?? "") 高度异常: \(frame)", file: file, line: line)
      if previousMaxX >= 0 {
        XCTAssertGreaterThanOrEqual(frame.minX, previousMaxX - 0.5,
                                    "\(button.accessibilityIdentifier ?? "") 与左侧按键重叠: \(frame) vs \(previousMaxX)",
                                    file: file, line: line)
      }
      previousMaxX = frame.maxX
    }
  }

  @MainActor
  func testToolbarButtonUsesCapsulePillOnNativeLiquidGlass() {
    let button = KeyboardToolbarButton(icon: .toolbarEmoji, accessibilityLabel: "表情")
    button.frame = CGRect(x: 0, y: 0, width: 42, height: 42)
    button.apply(skin: .resolvedForTests(id: GlobalThemeCatalog.nativeId))
    button.isActive = true
    button.setNeedsLayout()
    button.layoutIfNeeded()
    XCTAssertEqual(button.activePadCornerRadius, KeyboardToolbarButton.nativeGlassPadSide / 2)
    XCTAssertEqual(button.activePadBorderWidth, 0.5)
  }

  @MainActor
  func testToolbarLanguageShortcutTogglesChineseAndEnglish() throws {
    let previous = TouchToolbarLocalPreference.language
    defer { TouchToolbarLocalPreference.language = previous }
    TouchToolbarLocalPreference.language = true

    let controller = KeyboardViewController()
    controller.loadViewIfNeeded()
    controller.view.frame = CGRect(x: 0, y: 0, width: 390, height: KeyboardViewController.defaultKeyboardHeight)
    controller.view.layoutIfNeeded()

    let button = try XCTUnwrap(allSubviews(in: controller.view).first { $0.accessibilityIdentifier == "languageShortcut" } as? UIButton)
    XCTAssertFalse(button.isHidden)
    XCTAssertEqual(
      button.configuration?.baseForegroundColor?.resolvedColor(with: controller.traitCollection),
      KeyboardTheme.current.secondary.resolvedColor(with: controller.traitCollection)
    )
    let initialValue = button.accessibilityValue
    let initialImage = try XCTUnwrap(button.configuration?.image)
    XCTAssertNil(button.configuration?.title)
    button.sendActions(for: .primaryActionTriggered)
    controller.view.layoutIfNeeded()
    let toggledValue = button.accessibilityValue
    let toggledImage = try XCTUnwrap(button.configuration?.image)
    XCTAssertNotEqual(initialValue, toggledValue)
    XCTAssertTrue(toggledValue == "英文输入" || initialValue == "英文输入")
    XCTAssertNotEqual(initialImage.pngData(), toggledImage.pngData())
    controller.viewDidDisappear(false)
  }

  /// 在中/英文数字键盘布局下点击候选栏的中英文切换按钮，应直接切到目标语言的默认键盘布局，而非停留在数字键盘层。
  @MainActor
  func testToolbarLanguageShortcutExitsNumericLayerToDefaultLanguageLayout() throws {
    let previousLang = TouchToolbarLocalPreference.language
    let previousScheme = InputSchemePreference.scheme
    defer {
      TouchToolbarLocalPreference.language = previousLang
      InputSchemePreference.scheme = previousScheme
    }
    TouchToolbarLocalPreference.language = true
    InputSchemePreference.scheme = .nineKey

    let controller = KeyboardViewController()
    controller.loadViewIfNeeded()
    controller.view.frame = CGRect(x: 0, y: 0, width: 390, height: KeyboardViewController.defaultKeyboardHeight)
    controller.view.layoutIfNeeded()

    let languageShortcut = try XCTUnwrap(
      allSubviews(in: controller.view).first { $0.accessibilityIdentifier == "languageShortcut" } as? UIButton
    )
    if !controller.isChineseMode {
      languageShortcut.sendActions(for: .primaryActionTriggered)
      controller.view.layoutIfNeeded()
    }
    XCTAssertTrue(controller.isChineseMode)

    // 进入中文数字键盘层，再点候选栏中英文切换按钮：应切到英文默认字母布局，而不是英文 123 数字键盘。
    controller.toggleLayout()
    controller.view.layoutIfNeeded()
    XCTAssertTrue(controller.showsSymbols)
    languageShortcut.sendActions(for: .primaryActionTriggered)
    controller.view.layoutIfNeeded()
    XCTAssertFalse(controller.isChineseMode)
    XCTAssertFalse(controller.showsSymbols, "从中文数字键盘切英文后应直接进入英文默认布局")

    // 进入英文数字/符号层，再点候选栏中英文切换按钮：应切回中文默认键盘布局，而不是中文数字键盘。
    controller.toggleLayout()
    controller.view.layoutIfNeeded()
    XCTAssertTrue(controller.showsSymbols)
    languageShortcut.sendActions(for: .primaryActionTriggered)
    controller.view.layoutIfNeeded()
    XCTAssertTrue(controller.isChineseMode)
    XCTAssertFalse(controller.showsSymbols, "从英文数字键盘切中文后应直接进入中文默认布局")

    controller.viewDidDisappear(false)
  }

  func testQuickPasteToolbarPolicyHidesAfterHandledAndShowsOnNewCopy() throws {
    let suiteName = "QuickPasteToolbarPolicyTests.\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
    defer { defaults.removePersistentDomain(forName: suiteName) }

    XCTAssertFalse(QuickPasteToolbarPolicy.shouldShow(changeCount: 0, hasStrings: true, hasImages: true, defaults: defaults))
    XCTAssertFalse(QuickPasteToolbarPolicy.shouldShow(changeCount: 3, hasStrings: false, hasImages: false, defaults: defaults))
    XCTAssertTrue(QuickPasteToolbarPolicy.shouldShow(changeCount: 3, hasStrings: true, hasImages: false, defaults: defaults))
    // 剪贴板含图片（无论是否附带文件名/链接字符串）一律不在键盘上提示一键粘贴。
    XCTAssertFalse(QuickPasteToolbarPolicy.shouldShow(changeCount: 3, hasStrings: false, hasImages: true, defaults: defaults))
    XCTAssertFalse(QuickPasteToolbarPolicy.shouldShow(changeCount: 3, hasStrings: true, hasImages: true, defaults: defaults))

    XCTAssertFalse(QuickPasteToolbarPolicy.isUnhandled(changeCount: 0, defaults: defaults))
    XCTAssertTrue(QuickPasteToolbarPolicy.isUnhandled(changeCount: 3, defaults: defaults))
    QuickPasteToolbarPolicy.markHandled(changeCount: 3, defaults: defaults)
    XCTAssertFalse(QuickPasteToolbarPolicy.isUnhandled(changeCount: 3, defaults: defaults))
    XCTAssertFalse(QuickPasteToolbarPolicy.shouldShow(changeCount: 3, hasStrings: true, hasImages: false, defaults: defaults))

    XCTAssertTrue(QuickPasteToolbarPolicy.shouldShow(changeCount: 4, hasStrings: true, hasImages: false, defaults: defaults))
    XCTAssertFalse(QuickPasteToolbarPolicy.shouldShow(changeCount: 4, hasStrings: false, hasImages: true, defaults: defaults))
    XCTAssertEqual(QuickPasteToolbarPolicy.truncatedTextPreview("你好世界"), "你好世界")
    XCTAssertEqual(QuickPasteToolbarPolicy.truncatedTextPreview("你好世界啊再"), "你好世界啊再")
    XCTAssertEqual(QuickPasteToolbarPolicy.truncatedTextPreview("你好世界啊再见"), "你好世界啊再…")
    XCTAssertEqual(QuickPasteToolbarPolicy.truncatedTextPreview("  第一行\n第二行内容 "), "第一行 第二…")
  }

  @MainActor
  func testQuickPasteToolbarButtonHasCompactIntrinsicSize() {
    let button = QuickPasteToolbarButton()
    button.apply(skin: .resolvedForTests(id: "native"))
    let baseSize = button.intrinsicContentSize
    XCTAssertGreaterThan(baseSize.width, 40)
    XCTAssertLessThan(baseSize.width, 70)
    XCTAssertEqual(baseSize.height, KeyboardToolbarButton.padSide)
    // 仅展示粘贴图标、内容预览与右侧关闭按钮，不再显示多余的「粘贴」文字标签。
    XCTAssertFalse(allSubviews(in: button).compactMap { $0 as? UILabel }.contains { $0.text == "粘贴" })

    var pastedCount = 0
    var dismissedCount = 0
    button.addAction(UIAction { _ in pastedCount += 1 }, for: .primaryActionTriggered)
    button.onDismiss = { dismissedCount += 1 }
    button.dismissButton.sendActions(for: .primaryActionTriggered)
    XCTAssertEqual(dismissedCount, 1)
    XCTAssertEqual(pastedCount, 0, "点击关闭按钮不能顺带触发粘贴")

    button.configure(preview: .text(preview: "你好世界啊再…", fullText: "你好世界啊再见"))
    XCTAssertGreaterThan(button.intrinsicContentSize.width, baseSize.width)

    let image = UIGraphicsImageRenderer(size: CGSize(width: 10, height: 10)).image { ctx in
      UIColor.systemBlue.setFill()
      ctx.fill(CGRect(x: 0, y: 0, width: 10, height: 10))
    }
    button.configure(preview: .image(image))
    XCTAssertGreaterThan(button.intrinsicContentSize.width, baseSize.width)
  }

  @MainActor
  func testSystemLexiconStoreMatchesInputAndPreedit() {
    let store = SystemLexiconStore()
    store.setEntriesForTests([
      .init(userInput: "omw", documentText: "On my way!"),
      .init(userInput: "yx", documentText: "ray@example.com"),
      .init(userInput: "YX", documentText: "ray@example.com"),
    ])

    XCTAssertEqual(store.matches(forInput: "omw"), ["On my way!"])
    XCTAssertEqual(store.matches(forInput: "OMW"), ["On my way!"])
    XCTAssertEqual(store.matches(forInput: "yx", preedit: "y'x"), ["ray@example.com"])
    XCTAssertEqual(store.matches(forInput: "", preedit: "y'x"), ["ray@example.com"])
    XCTAssertEqual(store.matches(forInput: "abc"), [])
  }

  @MainActor
  func testCoreHapticsEngineProfilesAndCooldown() {
    // 跟随系统不走 CoreHaptics 脉冲表，交由原生 UIImpactFeedbackGenerator。
    XCTAssertTrue(KeyboardHapticsEngine.pulses(for: .system, event: .key(.standard)).isEmpty)

    // 轻/中/强三档普通键强度递增，强档使用双脉冲模拟机械段落。
    let lightStd = KeyboardHapticsEngine.pulses(for: .light, event: .key(.standard))
    let medStd = KeyboardHapticsEngine.pulses(for: .medium, event: .key(.standard))
    let strongStd = KeyboardHapticsEngine.pulses(for: .strong, event: .key(.standard))
    XCTAssertEqual(lightStd.count, 1)
    XCTAssertEqual(medStd.count, 1)
    XCTAssertEqual(strongStd.count, 2)
    XCTAssertLessThan(lightStd[0].intensity, medStd[0].intensity)
    XCTAssertLessThan(medStd[0].intensity, strongStd[0].intensity)

    // 空格/回车比字母键更沉稳（更低 sharpness、更高 intensity）。
    let medSpace = KeyboardHapticsEngine.pulses(for: .medium, event: .key(.space))
    XCTAssertGreaterThan(medSpace[0].intensity, medStd[0].intensity)
    XCTAssertLessThan(medSpace[0].sharpness, medStd[0].sharpness)

    // 12ms 防抖冷却门控。
    XCTAssertFalse(KeyboardHapticsEngine.allowsTrigger(now: 1.005, last: 1.000))
    XCTAssertTrue(KeyboardHapticsEngine.allowsTrigger(now: 1.015, last: 1.000))

    // 硬件不支持 CoreHaptics 时安全返回 false，预热也安全为空操作，交由调用方回退 UIImpactFeedbackGenerator。
    let unsupported = KeyboardHapticsEngine(supportsCoreHaptics: false)
    unsupported.warmUp(strength: .medium)
    XCTAssertFalse(unsupported.play(strength: .medium, event: .key(.standard), now: 10.0))
  }

  @MainActor
  func testCustomHapticsProfileQuantizationRoleOffsetAndDualPulse() {
    // 5% 量化与边界钳制、非有限值兜底。
    XCTAssertEqual(KeyboardHapticProfile.quantize(0.61, min: 0.05, max: 1.0), 0.60, accuracy: 0.0001)
    XCTAssertEqual(KeyboardHapticProfile.quantize(0.63, min: 0.05, max: 1.0), 0.65, accuracy: 0.0001)
    XCTAssertEqual(KeyboardHapticProfile.quantize(0.01, min: 0.05, max: 1.0), 0.05, accuracy: 0.0001)
    XCTAssertEqual(KeyboardHapticProfile.quantize(1.40, min: 0.05, max: 1.0), 1.00, accuracy: 0.0001)
    XCTAssertEqual(KeyboardHapticProfile.quantize(.nan, min: 0.05, max: 1.0), 0.05, accuracy: 0.0001)
    XCTAssertEqual(KeyboardHapticProfile.quantizedBucket(0.61), 12)
    XCTAssertEqual(KeyboardHapticProfile.quantizedBucket(0.59), 12)

    // 自定义 + 分键层次开启：空格比字母更强且更低沉，退格更利落，光标高锐度棘轮感。
    let richCustom = KeyboardHapticProfile(
      strength: .medium,
      customEnabled: true,
      customIntensity: 0.61,
      customSharpness: 0.72,
      richHaptics: true,
      dualPulse: false
    )
    XCTAssertTrue(richCustom.usesCoreHaptics)
    XCTAssertEqual(richCustom.displayTitle, "自定义")
    let std = KeyboardHapticsEngine.pulses(for: richCustom, event: .key(.standard))
    let space = KeyboardHapticsEngine.pulses(for: richCustom, event: .key(.space))
    let backspace = KeyboardHapticsEngine.pulses(for: richCustom, event: .key(.backspace))
    let cursor = KeyboardHapticsEngine.pulses(for: richCustom, event: .cursorTick)
    XCTAssertEqual(std.count, 1)
    XCTAssertEqual(std[0].intensity, 0.60, accuracy: 0.001)
    XCTAssertEqual(std[0].sharpness, 0.70, accuracy: 0.001)
    XCTAssertGreaterThan(space[0].intensity, std[0].intensity)
    XCTAssertLessThan(space[0].sharpness, std[0].sharpness)
    XCTAssertGreaterThan(backspace[0].sharpness, std[0].sharpness)
    XCTAssertGreaterThan(cursor[0].sharpness, 0.80)

    // 关闭分键层次：所有物理按键（字母/空格/回车/退格）保持完全一致的强度与锐度。
    let flatCustom = KeyboardHapticProfile(
      strength: .medium,
      customEnabled: true,
      customIntensity: 0.55,
      customSharpness: 0.40,
      richHaptics: false,
      dualPulse: false
    )
    XCTAssertEqual(
      KeyboardHapticsEngine.pulses(for: flatCustom, event: .key(.standard)),
      KeyboardHapticsEngine.pulses(for: flatCustom, event: .key(.space))
    )
    XCTAssertEqual(
      KeyboardHapticsEngine.pulses(for: flatCustom, event: .key(.standard)),
      KeyboardHapticsEngine.pulses(for: flatCustom, event: .key(.backspace))
    )

    // 开启机械段落双脉冲：普通键在 0ms 与 12ms 输出两记脉冲，第二记更低沉柔和。
    let dualCustom = KeyboardHapticProfile(
      strength: .medium,
      customEnabled: true,
      customIntensity: 0.75,
      customSharpness: 0.85,
      richHaptics: true,
      dualPulse: true
    )
    let dualStd = KeyboardHapticsEngine.pulses(for: dualCustom, event: .key(.standard))
    XCTAssertEqual(dualStd.count, 2)
    XCTAssertEqual(dualStd[0].relativeTime, 0, accuracy: 0.0001)
    XCTAssertEqual(dualStd[1].relativeTime, KeyboardHapticsEngine.dualPulseOffset, accuracy: 0.0001)
    XCTAssertLessThan(dualStd[1].intensity, dualStd[0].intensity)
    XCTAssertLessThan(dualStd[1].sharpness, dualStd[0].sharpness)

    // App Group 读写往返，并在结束时恢复原值。
    let defaults = KeyboardFeedbackPreference.defaults
    let keys = KeyboardFeedbackPreference.allHapticLocalKeys
    let saved = keys.map { defaults.object(forKey: $0) }
    defer {
      for (key, value) in zip(keys, saved) {
        if let value { defaults.set(value, forKey: key) } else { defaults.removeObject(forKey: key) }
      }
    }
    defaults.set(KeyboardHapticStrength.light.rawValue, forKey: KeyboardFeedbackPreference.strengthKey)
    defaults.set(true, forKey: KeyboardFeedbackPreference.customHapticsKey)
    defaults.set(0.73, forKey: KeyboardFeedbackPreference.customIntensityKey)
    defaults.set(0.32, forKey: KeyboardFeedbackPreference.customSharpnessKey)
    defaults.set(false, forKey: KeyboardFeedbackPreference.richHapticsKey)
    defaults.set(true, forKey: KeyboardFeedbackPreference.dualPulseKey)
    let loaded = KeyboardFeedbackPreference.hapticProfile(in: defaults)
    XCTAssertEqual(loaded.strength, .light)
    XCTAssertTrue(loaded.customEnabled)
    XCTAssertEqual(loaded.customIntensity, 0.75, accuracy: 0.0001)
    XCTAssertEqual(loaded.customSharpness, 0.30, accuracy: 0.0001)
    XCTAssertFalse(loaded.richHaptics)
    XCTAssertTrue(loaded.dualPulse)
  }

  func testHapticsEngineQuantizedLRUCacheAndStaleDropPolicy() {
    // 相近连续浮点量化后命中同一 PlayerCacheKey，防止拖动调参导致缓存爆炸。
    let k1 = KeyboardHapticsEngine.PlayerCacheKey(
      pulses: KeyboardHapticsEngine.quantize([.init(relativeTime: 0, intensity: 0.61, sharpness: 0.79)])
    )
    let k2 = KeyboardHapticsEngine.PlayerCacheKey(
      pulses: KeyboardHapticsEngine.quantize([.init(relativeTime: 0, intensity: 0.59, sharpness: 0.81)])
    )
    XCTAssertEqual(k1, k2)

    // 32 槽 LRU 淘汰：淘汰最久未使用的槽位，保留最近使用的槽位。
    var cache: [KeyboardHapticsEngine.PlayerCacheKey: (value: Int, lastUse: TimeInterval)] = [:]
    var oldestKey: KeyboardHapticsEngine.PlayerCacheKey?
    for i in 0..<KeyboardHapticsEngine.maxCachedPlayers {
      let bucket = Float(i % 21) / 20.0
      let timeOffset = TimeInterval(i / 21) * 0.01
      let key = KeyboardHapticsEngine.PlayerCacheKey(
        pulses: KeyboardHapticsEngine.quantize([.init(relativeTime: timeOffset, intensity: bucket, sharpness: 0.5)])
      )
      if i == 0 { oldestKey = key }
      cache[key] = (value: i, lastUse: Double(i))
    }
    XCTAssertEqual(cache.count, KeyboardHapticsEngine.maxCachedPlayers)
    KeyboardHapticsEngine.evictLeastRecentlyUsed(in: &cache, capacity: KeyboardHapticsEngine.maxCachedPlayers)
    XCTAssertEqual(cache.count, KeyboardHapticsEngine.maxCachedPlayers - 1)
    if let oldestKey { XCTAssertNil(cache[oldestKey]) }

    // 30ms 过期丢弃与序号覆盖策略。
    XCTAssertFalse(KeyboardHapticsEngine.isStale(enqueuedAt: 10.000, now: 10.025))
    XCTAssertTrue(KeyboardHapticsEngine.isStale(enqueuedAt: 10.000, now: 10.035))
    XCTAssertTrue(KeyboardHapticsEngine.shouldDropQueuedRequest(sequence: 4, latestSequence: 5, enqueuedAt: 10.000, now: 10.005, isPreview: false))
    XCTAssertFalse(KeyboardHapticsEngine.shouldDropQueuedRequest(sequence: 4, latestSequence: 5, enqueuedAt: 10.000, now: 10.005, isPreview: true))
    XCTAssertTrue(KeyboardHapticsEngine.shouldDropQueuedRequest(sequence: 5, latestSequence: 5, enqueuedAt: 10.000, now: 10.040, isPreview: true))
  }

  func testHapticPadCoordinateMappingAndPreviewThrottle() {
    let size = CGSize(width: 300, height: 180)
    // 右上角为最高强度 + 最高锐度，左下角为最低强度（5%）+ 最低锐度（0%）。
    let topRight = KeyboardHapticPadView.feel(at: CGPoint(x: size.width, y: 0), in: size)
    XCTAssertEqual(topRight.intensity, 1.0, accuracy: 0.0001)
    XCTAssertEqual(topRight.sharpness, 1.0, accuracy: 0.0001)

    let bottomLeft = KeyboardHapticPadView.feel(at: CGPoint(x: 0, y: size.height), in: size)
    XCTAssertEqual(bottomLeft.intensity, KeyboardHapticProfile.minCustomIntensity, accuracy: 0.0001)
    XCTAssertEqual(bottomLeft.sharpness, 0.0, accuracy: 0.0001)

    // 坐标往返映射一致。
    let projected = KeyboardHapticPadView.point(intensity: 0.65, sharpness: 0.35, in: size)
    let roundTrip = KeyboardHapticPadView.feel(at: projected, in: size)
    XCTAssertEqual(roundTrip.intensity, 0.65, accuracy: 0.0001)
    XCTAssertEqual(roundTrip.sharpness, 0.35, accuracy: 0.0001)

    // 80ms 拖动预览节流：同桶不重复震，满 80ms 跨桶才触发。
    XCTAssertTrue(KeyboardHapticPadView.shouldTriggerLivePreview(bucket: (12, 16), lastBucket: nil, now: 1.0, lastTime: -.infinity, isInitialTouch: true))
    XCTAssertFalse(KeyboardHapticPadView.shouldTriggerLivePreview(bucket: (12, 16), lastBucket: (12, 16), now: 1.2, lastTime: 1.0, isInitialTouch: false))
    XCTAssertFalse(KeyboardHapticPadView.shouldTriggerLivePreview(bucket: (13, 16), lastBucket: (12, 16), now: 1.05, lastTime: 1.0, isInitialTouch: false))
    XCTAssertTrue(KeyboardHapticPadView.shouldTriggerLivePreview(bucket: (13, 16), lastBucket: (12, 16), now: 1.09, lastTime: 1.0, isInitialTouch: false))
  }

  @MainActor
  func testBrandMarkButtonRendersAdaptiveCommandIconForLightDarkAndActive() throws {
    XCTAssertEqual(KeyboardBrandMarkButton.symbolName, "command")
    let button = KeyboardBrandMarkButton(frame: CGRect(x: 0, y: 0, width: 42, height: 42))
    button.traitOverrides.userInterfaceStyle = .light
    button.updateTraitsIfNeeded()
    button.apply(skin: .resolvedForTests(id: GlobalThemeCatalog.nativeId))
    button.layoutIfNeeded()
    let lightImage = try XCTUnwrap(button.image(for: .normal))
    XCTAssertEqual(lightImage.size, CGSize(width: 42, height: 42))
    XCTAssertEqual(button.imageView?.accessibilityIdentifier, "keyboardBrandIcon")

    button.traitOverrides.userInterfaceStyle = .dark
    button.updateTraitsIfNeeded()
    button.apply(skin: .resolvedForTests(id: GlobalThemeCatalog.nativeId))
    let darkImage = try XCTUnwrap(button.image(for: .normal))
    XCTAssertNotEqual(lightImage.pngData(), darkImage.pngData(), "亮暗色 command 图标应随外观自适应着色")

    button.isActive = true
    let activeImage = try XCTUnwrap(button.image(for: .normal))
    XCTAssertNotEqual(darkImage.pngData(), activeImage.pngData(), "展开功能菜单激活态应绘制强调色与底托")
  }

  @MainActor
  func testNativeFirstCandidateChipUsesLiquidGlassCapsuleStroke() throws {
    let previousDoc = MetasequoiaInputSessionBridge.loadSharedPreferences()
    let previousFollows = CandidatePalette.defaults.object(forKey: CandidatePalette.followsDesktopKey)
    defer {
      if let previousDoc {
        _ = MetasequoiaInputSessionBridge.updateSharedPreferences { $0 = previousDoc }
      }
      CandidatePalette.defaults.set(previousFollows, forKey: CandidatePalette.followsDesktopKey)
      KeyboardTheme.reload(previousDoc)
    }
    XCTAssertTrue(GlobalThemePreference.save(GlobalThemeCatalog.nativeId))
    KeyboardTheme.reload(MetasequoiaInputSessionBridge.loadSharedPreferences())
    CandidatePalette.defaults.set(false, forKey: CandidatePalette.followsDesktopKey)

    let controller = KeyboardViewController()
    controller.loadViewIfNeeded()
    controller.view.frame = CGRect(x: 0, y: 0, width: 390, height: KeyboardViewController.defaultKeyboardHeight)
    controller.viewWillAppear(false)
    controller.render(MetasequoiaInputSnapshot(
      isHandled: true, preedit: "nihao", candidates: ["你好", "你号"],
      candidateGlosses: ["", ""], candidateAnnotations: ["", ""],
      candidateSources: [0, 0], candidatePageCount: 1, editingText: "nihao", caretPosition: 5))
    controller.view.layoutIfNeeded()

    let first = try XCTUnwrap(allSubviews(in: controller.view).first {
      $0.accessibilityIdentifier == "candidate-1" && !$0.isHidden
    } as? UIButton)
    let second = try XCTUnwrap(allSubviews(in: controller.view).first {
      $0.accessibilityIdentifier == "candidate-2" && !$0.isHidden
    } as? UIButton)
    XCTAssertEqual(first.configuration?.background.cornerRadius, CandidateSelectionConfiguration.defaultCornerRadius)
    XCTAssertEqual(first.configuration?.background.strokeWidth, 0, "选中框视觉已迁至独立 CandidateSelectionPillView 层")
    XCTAssertEqual(second.configuration?.background.strokeWidth, 0)
    let pill = try XCTUnwrap(allSubviews(in: controller.view).first { $0 is CandidateSelectionPillView } as? CandidateSelectionPillView)
    XCTAssertEqual(pill.layer.cornerRadius, CandidateSelectionConfiguration.defaultCornerRadius, accuracy: 0.1)
    XCTAssertEqual(pill.layer.borderWidth, 0, accuracy: 0.01)
    XCTAssertEqual(pill.frame.height, 29, accuracy: 0.5)
    controller.viewDidDisappear(false)
  }

  @MainActor
  private func allSubviews(in view: UIView) -> [UIView] {
    [view] + view.subviews.flatMap { allSubviews(in: $0) }
  }
}

private extension KeyboardTheme {
  static func resolvedForTests(id: String) -> KeyboardTheme {
    resolve(id, document: nil)
  }
}
