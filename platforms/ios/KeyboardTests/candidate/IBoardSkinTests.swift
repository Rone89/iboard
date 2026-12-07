import UIKit
import XCTest

/// 校验 `iBoard` 光学键帽内置皮肤与工坊精选模板的注册、WCAG 对比度、双布局几何、候选光学胶囊与控制器渲染。
final class IBoardSkinTests: XCTestCase {
  private func relativeLuminance(_ color: UIColor) -> Double {
    var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
    color.getRed(&r, green: &g, blue: &b, alpha: &a)
    func linear(_ c: CGFloat) -> Double {
      let v = Double(c)
      return v <= 0.03928 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4)
    }
    return 0.2126 * linear(r) + 0.7152 * linear(g) + 0.0722 * linear(b)
  }

  private func contrastRatio(_ fg: UIColor, over bg: UIColor) -> Double {
    let l1 = relativeLuminance(fg)
    let l2 = relativeLuminance(bg)
    return (max(l1, l2) + 0.05) / (min(l1, l2) + 0.05)
  }

  private func composited(_ fg: UIColor, over bg: UIColor) -> UIColor {
    var r1: CGFloat = 0, g1: CGFloat = 0, b1: CGFloat = 0, a1: CGFloat = 0
    fg.getRed(&r1, green: &g1, blue: &b1, alpha: &a1)
    guard a1 < 0.999 else { return fg }
    var r2: CGFloat = 0, g2: CGFloat = 0, b2: CGFloat = 0, a2: CGFloat = 0
    bg.getRed(&r2, green: &g2, blue: &b2, alpha: &a2)
    let inv = 1 - a1
    return UIColor(red: r1 * a1 + r2 * inv, green: g1 * a1 + g2 * inv, blue: b1 * a1 + b2 * inv, alpha: 1)
  }

  private func hexColor(_ hex: UInt32) -> UIColor {
    UIColor(
      red: CGFloat((hex >> 16) & 0xFF) / 255.0,
      green: CGFloat((hex >> 8) & 0xFF) / 255.0,
      blue: CGFloat(hex & 0xFF) / 255.0,
      alpha: 1
    )
  }

  private func traits(dark: Bool, highContrast: Bool = false) -> UITraitCollection {
    UITraitCollection(traitsFrom: [
      UITraitCollection(userInterfaceStyle: dark ? .dark : .light),
      UITraitCollection(accessibilityContrast: highContrast ? .high : .normal),
    ])
  }

  /// 目录注册校验：与 `native` 并列存在、默认仍保持 `native`、双模式自动跟随且不可作为自定义底色。
  func testCatalogRegistrationAndDefaults() {
    XCTAssertEqual(GlobalThemeCatalog.defaultId, GlobalThemeCatalog.nativeId)
    XCTAssertEqual(GlobalThemeCatalog.builtinIds, [GlobalThemeCatalog.nativeId, GlobalThemeCatalog.iboardId])
    XCTAssertTrue(GlobalThemeCatalog.contains(GlobalThemeCatalog.iboardId))
    XCTAssertEqual(GlobalThemeCatalog.title(GlobalThemeCatalog.iboardId), "iBoard")
    XCTAssertFalse(GlobalThemeCatalog.isBase(GlobalThemeCatalog.iboardId))
    XCTAssertTrue(GlobalThemeCatalog.fits(GlobalThemeCatalog.iboardId, dark: false))
    XCTAssertTrue(GlobalThemeCatalog.fits(GlobalThemeCatalog.iboardId, dark: true))

    let resolved = KeyboardTheme.resolve(GlobalThemeCatalog.iboardId, document: [:])
    XCTAssertEqual(resolved.id, GlobalThemeCatalog.iboardId)
    XCTAssertTrue(resolved.isIBoard)
    XCTAssertFalse(resolved.isNative)
    XCTAssertNil(resolved.palette)
    XCTAssertNil(resolved.appearance)
    XCTAssertTrue(resolved.drawsNativeBackground)
  }

  /// 全模式与最差透底 WCAG 2.1 对比度核验：主字 AAA（≥ 7.0）、次级/动作/首选 AA+（≥ 4.5）、字母与功能键明确分层。
  func testWCAGContrastAndSurfaceSeparationAcrossModes() {
    let skin = KeyboardTheme.resolve(GlobalThemeCatalog.iboardId, document: [:])

    let lightPlates: [(String, UInt32)] = [
      ("neutral", 0xE3E8F0),
      ("bright", 0xF7F9FC),
      ("midTint", 0xC9D2E0),
    ]
    let darkPlates: [(String, UInt32)] = [
      ("neutral", 0x1A1D24),
      ("pureDark", 0x0C0E12),
      ("midTint", 0x2A3140),
    ]

    for (dark, plates) in [(false, lightPlates), (true, darkPlates)] {
      for hc in [false, true] {
        let tr = traits(dark: dark, highContrast: hc)
        let keyBG = skin.keyBackground.resolvedColor(with: tr)
        let funcBG = skin.functionKeyBackground.resolvedColor(with: tr)
        let textFG = skin.keyForeground.resolvedColor(with: tr)
        let secFG = skin.secondary.resolvedColor(with: tr)
        let actionBG = skin.actionBackground.resolvedColor(with: tr)
        let actionFG = skin.actionForeground.resolvedColor(with: tr)
        let candAcc = skin.candidateAccent.resolvedColor(with: tr)
        let capBG = IBoardKeyboardTokens.candidateCapsuleBackground.resolvedColor(with: tr)
        let calloutBG = skin.calloutBackground.resolvedColor(with: tr)

        XCTAssertNotEqual(keyBG, funcBG, "字符键与功能键必须形成光学分层（dark=\(dark), hc=\(hc)）")
        XCTAssertGreaterThanOrEqual(
          contrastRatio(actionFG, over: actionBG),
          hc ? 6.5 : 4.5,
          "动作键对比度不达标（dark=\(dark), hc=\(hc)）"
        )
        XCTAssertGreaterThanOrEqual(
          contrastRatio(textFG, over: calloutBG),
          7.0,
          "弹出气泡对比度应达 AAA（dark=\(dark), hc=\(hc)）"
        )

        for (plateName, plateHex) in plates {
          let plate = hexColor(plateHex)
          let compKey = composited(keyBG, over: plate)
          let compFunc = composited(funcBG, over: plate)
          let compCap = composited(capBG, over: plate)

          XCTAssertGreaterThanOrEqual(
            contrastRatio(textFG, over: compKey), 7.0,
            "主字符/字符键应达 AAA（dark=\(dark), hc=\(hc), plate=\(plateName)）"
          )
          XCTAssertGreaterThanOrEqual(
            contrastRatio(textFG, over: compFunc), 7.0,
            "主字符/功能键应达 AAA（dark=\(dark), hc=\(hc), plate=\(plateName)）"
          )
          XCTAssertGreaterThanOrEqual(
            contrastRatio(secFG, over: compKey), 4.5,
            "次级字/字符键应达 AA（dark=\(dark), hc=\(hc), plate=\(plateName)）"
          )
          XCTAssertGreaterThanOrEqual(
            contrastRatio(secFG, over: compFunc), 4.5,
            "次级字/功能键应达 AA（dark=\(dark), hc=\(hc), plate=\(plateName)）"
          )
          XCTAssertGreaterThanOrEqual(
            contrastRatio(candAcc, over: compCap), 4.5,
            "首选候选字/光学胶囊应达 AA（dark=\(dark), hc=\(hc), plate=\(plateName)）"
          )
        }
      }
    }
  }

  /// 双布局几何与增强对比度描边校验：26 键 9.5pt / 9 键 11.5pt、标准 0.5pt / 高对比 1.0pt。
  func testLayoutGeometryAndBorderScaling() {
    let base = KeyboardTheme.resolve(GlobalThemeCatalog.iboardId, document: [:])
    let twentySix = base.resolved(forNineKey: false)
    let nineKey = base.resolved(forNineKey: true)

    XCTAssertEqual(twentySix.cornerRadius, IBoardKeyboardTokens.twentySixKeyCornerRadius, accuracy: 0.01)
    XCTAssertEqual(nineKey.cornerRadius, IBoardKeyboardTokens.nineKeyCornerRadius, accuracy: 0.01)
    XCTAssertEqual(base.resolvedBorderWidth(for: traits(dark: false, highContrast: false)), 0.5, accuracy: 0.01)
    XCTAssertEqual(base.resolvedBorderWidth(for: traits(dark: true, highContrast: true)), 1.0, accuracy: 0.01)
    XCTAssertTrue(base.hasShadow)
    XCTAssertEqual(base.shadowRadius, IBoardKeyboardTokens.keyShadowRadius, accuracy: 0.01)
  }

  /// 首选候选光学键帽胶囊与底部 2pt 聚焦指示条校验。
  @MainActor
  func testCandidateOpticalCapsuleStyle() {
    let skin = KeyboardTheme.resolve(GlobalThemeCatalog.iboardId, document: [:])
    let config = CandidateSelectionConfiguration()
    XCTAssertEqual(config.style, .capsule)
    XCTAssertEqual(config.capsuleColorMode, .key)

    let pill = CandidateSelectionRenderer.pillStyle(config: config, converting: false, skin: skin, fontSize: 18)
    XCTAssertEqual(pill.borderWidth, IBoardKeyboardTokens.standardBorderWidth, accuracy: 0.01)
    XCTAssertNotNil(pill.borderColor)
    XCTAssertNotNil(pill.focusBarColor)

    let fgLight = CandidateSelectionRenderer.foregroundColor(
      config: config, skin: skin, palette: nil, primarySelected: true, confidentCorrection: false
    ).resolvedColor(with: traits(dark: false))
    let expectedLight = skin.candidateAccent.resolvedColor(with: traits(dark: false))
    XCTAssertEqual(fgLight, expectedLight, "iBoard 光学胶囊模式首位候选字色应采用蓝宝石 candidateAccent")
  }

  /// 皮肤工坊内置「iBoard 浅色 / 深色」精选模板校验：全量通过可读性校验、透出系统底板并携带 26/9 键专调。
  func testCuratedStudioTemplates() throws {
    let templates = CustomKeyboardSkin.curatedTemplates
    let light = try XCTUnwrap(templates.first { $0.0 == "iBoard 浅色" }?.1)
    let dark = try XCTUnwrap(templates.first { $0.0 == "iBoard 深色" }?.1)

    for (name, skin) in [("iBoard 浅色", light), ("iBoard 深色", dark)] {
      XCTAssertTrue(skin.hasReadableText, "\(name) 必须通过 CustomKeyboardSkin 4.5:1 可读性门禁")
      XCTAssertEqual(skin.usesSystemBackdrop, true, name)
      XCTAssertEqual(skin.keyMaterial, .glass, name)
      XCTAssertEqual(skin.candidateSelectionStyle, CandidateSelectionStyle.capsule.rawValue, name)
      XCTAssertEqual(skin.candidateCapsuleColorMode, CandidateCapsuleColorMode.key.rawValue, name)
      XCTAssertTrue(skin.hasPerLayoutOverrides, "\(name) 应携带 26/9 键布局专调")
      XCTAssertEqual(skin.resolved(forNineKey: false).cornerRadius, 9.5, accuracy: 0.01, name)
      XCTAssertEqual(skin.resolved(forNineKey: true).cornerRadius, 11.5, accuracy: 0.01, name)
    }
  }

  /// 持久化往返与真实 `KeyboardViewController` 渲染集成校验。
  @MainActor
  func testPreferenceRoundTripAndKeyboardControllerRendering() throws {
    let originalTheme = GlobalThemePreference.selected
    let originalScheme = InputSchemePreference.scheme
    defer {
      _ = GlobalThemePreference.save(originalTheme)
      InputSchemePreference.scheme = originalScheme
    }

    InputSchemePreference.scheme = .quanpin
    XCTAssertTrue(GlobalThemePreference.save(GlobalThemeCatalog.iboardId), "Rust 共享文档应接受并持久化 global_theme=iboard")
    XCTAssertEqual(GlobalThemePreference.selected, GlobalThemeCatalog.iboardId)
    XCTAssertTrue(KeyboardTheme.current.isIBoard)

    let controller = KeyboardViewController()
    controller.loadViewIfNeeded()
    controller.view.frame = CGRect(x: 0, y: 0, width: 390, height: KeyboardViewController.defaultKeyboardHeight)
    controller.viewWillAppear(false)
    controller.view.layoutIfNeeded()

    func descendants(_ node: UIView) -> [UIView] { [node] + node.subviews.flatMap { descendants($0) } }
    let allViews = descendants(controller.view)
    let returnButton = try XCTUnwrap(allViews.first { $0.accessibilityIdentifier == "returnKey" } as? UIButton)
    let shiftButton = try XCTUnwrap(allViews.first { $0.accessibilityIdentifier == "shiftButton" } as? UIButton)

    let light = traits(dark: false)
    XCTAssertEqual(
      returnButton.configuration?.background.backgroundColor?.resolvedColor(with: light),
      IBoardKeyboardTokens.actionBackground.resolvedColor(with: light),
      "iBoard 回车/发送键应保持蓝宝石动作焦色"
    )
    XCTAssertEqual(
      shiftButton.configuration?.background.backgroundColor?.resolvedColor(with: light),
      IBoardKeyboardTokens.functionKey.resolvedColor(with: light),
      "iBoard Shift 键在未激活态应使用冷蓝灰功能键底色"
    )
    XCTAssertEqual(shiftButton.configuration?.background.cornerRadius ?? 0, IBoardKeyboardTokens.twentySixKeyCornerRadius, accuracy: 0.01)
    XCTAssertEqual(shiftButton.configuration?.background.strokeWidth ?? 0, IBoardKeyboardTokens.standardBorderWidth, accuracy: 0.01)

    // 可选实机渲染快照：仅当传入 `MSIME_CAPTURE_DIR` 时把真实 UIKit 26 键浅/深色键盘渲染写盘供视觉走查。
    if let dir = ProcessInfo.processInfo.environment["MSIME_CAPTURE_DIR"], !dir.isEmpty {
      for (name, style) in [("uikit-iboard-26key-light.png", UIUserInterfaceStyle.light), ("uikit-iboard-26key-dark.png", UIUserInterfaceStyle.dark)] {
        controller.overrideUserInterfaceStyle = style
        controller.applyKeyboardSkin(onlyIfChanged: false, recolorBuiltKeys: true)
        controller.view.layoutIfNeeded()
        let plate = IBoardKeyboardTokens.background.resolvedColor(with: traits(dark: style == .dark))
        let format = UIGraphicsImageRendererFormat()
        format.scale = 3.0
        let image = UIGraphicsImageRenderer(size: controller.view.bounds.size, format: format).image { ctx in
          plate.setFill()
          ctx.fill(controller.view.bounds)
          controller.view.drawHierarchy(in: controller.view.bounds, afterScreenUpdates: true)
        }
        try? image.pngData()?.write(to: URL(fileURLWithPath: dir).appendingPathComponent(name))
      }
    }
  }
}
