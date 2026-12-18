import ObjectiveC
import XCTest
import UIKit

/// 「按键布局」：三类键面的底行样式和顶部数字行。固定共享偏好的读法、底行表里每种样式的键序和份额、真键盘按表排出的底行、数字行的门槛与高度、样式在键盘开着时当场生效，以及统计热力图跟着样式画。三端同一套排法，见 .agents/notes/implemented/feature/2026-10-27-touch-key-layout-styles.md。
@MainActor
final class KeyLayoutStyleTests: XCTestCase {
  private typealias Slot = TouchBottomRowLayout.Slot
  private static let styleKeys = [
    TouchKeyLayoutStyle.twentySixKeyDocumentKey, TouchKeyLayoutStyle.fourteenKeyDocumentKey,
    TouchKeyLayoutStyle.nineKeyDocumentKey, TouchKeyLayoutStyle.numberRowDocumentKey,
    TouchKeyLayoutStyle.symbolFirstDocumentKey, TouchKeyLayoutStyle.numberPadSpaceDocumentKey,
    TouchKeyLayoutStyle.nineKeySidebarDocumentKey, TouchKeyLayoutStyle.digitSidebarDocumentKey,
    TouchKeyLayoutStyle.languageKeySideDocumentKey,
  ]

  override func setUp() {
    super.setUp()
    enableAllInputSchemes()
    // 用例改的是模拟器共用的那份文档和 App Group，结束后四项、方案和中/英键设置都放回原样。
    let document = MetasequoiaInputSessionBridge.loadSharedPreferences()
    let saved = Self.styleKeys.map { document?[$0] }
    let mirror = TouchKeyLayoutStyle.mirrored
    let scheme = InputSchemePreference.scheme
    let hidesLanguage = KeyboardLayoutPreference.hideLanguageKey
    let toolbarHidden = TouchToolbarLocalPreference.hidden
    addTeardownBlock {
      _ = MetasequoiaInputSessionBridge.updateSharedPreferences { document in
        for (key, value) in zip(Self.styleKeys, saved) { document[key] = value }
      }
      TouchKeyLayoutStyle.mirrored = mirror
      InputSchemePreference.scheme = scheme
      KeyboardLayoutPreference.hideLanguageKey = hidesLanguage
      TouchToolbarLocalPreference.hidden = toolbarHidden
    }
    KeyboardLayoutPreference.hideLanguageKey = false
    TouchToolbarLocalPreference.hidden = false
    XCTAssertTrue(write(TouchKeyLayoutStyle()))
  }

  // MARK: - 偏好

  /// 缺键、不认识的写法（较新版本加的样式）和不是字符串的值都按标准读；数字行不是布尔值时按关。
  func testDocumentParsingFallsBackToStandard() {
    XCTAssertEqual(TouchKeyLayoutStyle(in: nil), TouchKeyLayoutStyle())
    XCTAssertEqual(TouchKeyLayoutStyle(in: [:]), TouchKeyLayoutStyle())
    let unknown: [String: Any] = [
      "touch_twenty_six_key_style": "split_space", "touch_fourteen_key_style": 3,
      "touch_nine_key_style": ["emoji"], "touch_number_row": "true",
    ]
    XCTAssertEqual(TouchKeyLayoutStyle(in: unknown), TouchKeyLayoutStyle())
    let known: [String: Any] = [
      "touch_twenty_six_key_style": "comma_period", "touch_fourteen_key_style": "long_space",
      "touch_nine_key_style": "emoji", "touch_number_row": true,
    ]
    XCTAssertEqual(TouchKeyLayoutStyle(in: known),
                   TouchKeyLayoutStyle(twentySixKey: .commaPeriod, fourteenKey: .longSpace, nineKey: .emoji, numberRow: true))
    XCTAssertEqual(TouchKeyLayoutStyle(in: ["touch_twenty_six_key_style": "lokey"]), TouchKeyLayoutStyle(twentySixKey: .lokey))
    XCTAssertEqual(TouchKeyLayoutStyle(in: ["touch_nine_key_style": "tall_return"]), TouchKeyLayoutStyle(nineKey: .tallReturn))
    XCTAssertEqual(TouchKeyLayoutStyle(in: ["touch_nine_key_style": "ios_native"]), TouchKeyLayoutStyle(nineKey: .iosNative))
    // 线上写法与 client-core 的 `as_str` 一致。
    XCTAssertEqual(TouchTwentySixKeyStyle.allCases.map(\.rawValue), ["standard", "comma_period", "long_space", "emoji", "lokey"])
    XCTAssertEqual(TouchFourteenKeyStyle.allCases.map(\.rawValue), ["standard", "long_space", "emoji"])
    XCTAssertEqual(TouchNineKeyStyle.allCases.map(\.rawValue), ["standard", "comma_period", "emoji", "tall_return", "ios_native"])
    // 设置页上的名字。
    XCTAssertEqual(TouchTwentySixKeyStyle.allCases.map(\.title), ["标准", "逗号句号", "长空格", "表情键", "iOS 原生"])
    XCTAssertEqual(TouchFourteenKeyStyle.allCases.map(\.title), ["标准", "长空格", "表情键"])
    XCTAssertEqual(TouchNineKeyStyle.allCases.map(\.title), ["标准", "底栏带标点", "表情键", "右侧大回车", "iOS 原生"])
  }

  /// 保存只写刚改的那一项，文档接受了才更新镜像；标准样式和关着的数字行不留在文档里。iOS 以前没有对应的本机设置，没有旧值要迁移：没写过的文档读出来就是现在的键盘。
  func testSavingWritesOneFieldAndTheMirror() throws {
    let state = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: state, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: state) }
    _ = MetasequoiaInputSessionBridge(stateRoot: state)
    XCTAssertEqual(TouchKeyLayoutStyle(in: MetasequoiaInputSessionBridge.loadSharedPreferences(stateRoot: state)),
                   TouchKeyLayoutStyle(), "a document written before the styles existed reads as today's keyboard")
    XCTAssertTrue(TouchKeyLayoutStyle.save(twentySixKey: .longSpace, stateRoot: state))
    XCTAssertTrue(TouchKeyLayoutStyle.save(nineKey: .commaPeriod, stateRoot: state))
    XCTAssertTrue(TouchKeyLayoutStyle.save(numberRow: true, stateRoot: state))
    var document = try XCTUnwrap(MetasequoiaInputSessionBridge.loadSharedPreferences(stateRoot: state))
    XCTAssertEqual(document["touch_twenty_six_key_style"] as? String, "long_space")
    XCTAssertEqual(document["touch_nine_key_style"] as? String, "comma_period")
    XCTAssertEqual(document["touch_number_row"] as? Bool, true)
    XCTAssertNil(document["touch_fourteen_key_style"], "an untouched style stays out of the document")
    XCTAssertEqual(TouchKeyLayoutStyle.mirrored,
                   TouchKeyLayoutStyle(twentySixKey: .longSpace, nineKey: .commaPeriod, numberRow: true))
    XCTAssertTrue(TouchKeyLayoutStyle.save(fourteenKey: .emoji, stateRoot: state))
    XCTAssertTrue(TouchKeyLayoutStyle.save(twentySixKey: .standard, stateRoot: state))
    XCTAssertTrue(TouchKeyLayoutStyle.save(nineKey: .standard, stateRoot: state))
    XCTAssertTrue(TouchKeyLayoutStyle.save(numberRow: false, stateRoot: state))
    document = try XCTUnwrap(MetasequoiaInputSessionBridge.loadSharedPreferences(stateRoot: state))
    XCTAssertEqual(document["touch_twenty_six_key_style"] as? String, "standard", "explicit standard is preserved when platform default is lokey")
    XCTAssertEqual(document["touch_nine_key_style"] as? String, "standard", "explicit standard is preserved when platform default is ios_native")
    XCTAssertNil(document["touch_number_row"])
    XCTAssertEqual(TouchKeyLayoutStyle(in: document), TouchKeyLayoutStyle(twentySixKey: .standard, fourteenKey: .emoji, nineKey: .standard))
    // 镜像只认文档：读不到文档时不动，文档里是什么就抄成什么。
    TouchKeyLayoutStyle.mirror(nil)
    XCTAssertEqual(TouchKeyLayoutStyle.mirrored, TouchKeyLayoutStyle(twentySixKey: .standard, fourteenKey: .emoji, nineKey: .standard))
    TouchKeyLayoutStyle.mirror(["touch_number_row": true])
    XCTAssertEqual(TouchKeyLayoutStyle.mirrored, TouchKeyLayoutStyle(numberRow: true))
  }

  // MARK: - 底行表

  /// 每种样式的键序和份额，三端逐项一致；样式加的键从空格里让出份额，整行总份额不变。
  func testBottomRowTablesPinEveryStyle() {
    func row(_ keys: [TouchBottomRowLayout.Key]) -> [String] {
      keys.map { "\($0.slot.rawValue) \(String(format: "%.2f", Double($0.weight)))" }
    }
    XCTAssertEqual(row(TouchBottomRowLayout.twentySixKey(.standard, globe: false)),
                   ["layer 1.23", "space 4.32", "comma 0.95", "language 1.00", "returnKey 2.50"])
    XCTAssertEqual(row(TouchBottomRowLayout.twentySixKey(.commaPeriod, globe: false)),
                   ["layer 1.23", "symbols 1.00", "comma 0.95", "space 2.37", "period 0.95", "language 1.00", "returnKey 2.50"])
    XCTAssertEqual(row(TouchBottomRowLayout.twentySixKey(.longSpace, globe: false)),
                   ["layer 1.23", "comma 0.95", "space 4.32", "language 1.00", "returnKey 2.50"])
    XCTAssertEqual(row(TouchBottomRowLayout.twentySixKey(.emoji, globe: false)),
                   ["layer 1.23", "emoji 1.00", "space 3.32", "comma 0.95", "language 1.00", "returnKey 2.50"])
    XCTAssertEqual(row(TouchBottomRowLayout.twentySixKey(.lokey, globe: false)),
                   ["layer 1.17", "language 1.17", "space 5.15", "returnKey 2.51"])
    XCTAssertEqual(row(TouchBottomRowLayout.twentySixKey(.lokey, globe: false, language: false)),
                   ["layer 1.17", "space 6.32", "returnKey 2.51"])
    XCTAssertEqual(row(TouchBottomRowLayout.twentySixKey(.lokey, globe: true)),
                   ["layer 1.00", "globe 1.00", "language 1.00", "space 5.20", "returnKey 2.80"])
    XCTAssertEqual(row(TouchBottomRowLayout.twentySixKey(.lokey, globe: true, language: false)),
                   ["layer 1.00", "globe 1.00", "space 6.20", "returnKey 2.80"])
    XCTAssertEqual(row(TouchBottomRowLayout.letterGrid(.standard, globe: false)),
                   ["layer 1.15", "comma 0.95", "space 4.30", "period 0.95", "language 1.00", "returnKey 2.25"])
    XCTAssertEqual(row(TouchBottomRowLayout.letterGrid(.longSpace, globe: false)),
                   ["layer 1.15", "comma 0.95", "space 5.25", "language 1.00", "returnKey 2.25"])
    XCTAssertEqual(row(TouchBottomRowLayout.letterGrid(.emoji, globe: false)),
                   ["layer 1.15", "emoji 0.95", "space 4.30", "comma 0.95", "language 1.00", "returnKey 2.25"])
    XCTAssertEqual(row(TouchBottomRowLayout.nineKey(.standard, globe: false)),
                   ["symbols 1.05", "layer 1.25", "space 4.20", "language 1.05", "returnKey 1.60"])
    XCTAssertEqual(row(TouchBottomRowLayout.nineKey(.commaPeriod, globe: false)),
                   ["symbols 1.05", "layer 1.25", "comma 1.00", "space 2.20", "period 1.00", "language 1.05", "returnKey 1.60"])
    XCTAssertEqual(row(TouchBottomRowLayout.nineKey(.emoji, globe: false)),
                   ["symbols 1.05", "layer 1.25", "emoji 1.05", "space 3.15", "language 1.05", "returnKey 1.60"])
    // 地球键跟在 123 后面占 1 份；九键双拼的 0 跟在空格后面；隐藏中/英时它的份额并进空格。
    XCTAssertEqual(row(TouchBottomRowLayout.twentySixKey(.longSpace, globe: true, language: false)),
                   ["layer 1.23", "globe 1.00", "comma 0.95", "space 5.32", "returnKey 2.50"])
    XCTAssertEqual(row(TouchBottomRowLayout.nineKey(.commaPeriod, globe: true, zero: true)),
                   ["symbols 1.05", "layer 1.25", "globe 1.00", "comma 1.00", "space 2.20", "period 1.00", "zero 1.05",
                    "language 1.05", "returnKey 1.60"])
    // 右侧大回车：符 与回车各占一个侧列（整宽的 14%：不带地球键时整宽 9.15 份，带地球键时与标准九键底行一样是 10.15 份），中间几格合起来是九宫格宽，空格（数字层是 0）占剩下的；地球键和九键双拼的 0 都从空格里让出，隐藏中/英时它的份额给空格。
    XCTAssertEqual(TouchBottomRowLayout.nineKeyFrameWeight, 9.15, accuracy: 1e-9)
    XCTAssertEqual(TouchBottomRowLayout.nineKeyRowWeight(globe: false), 9.15, accuracy: 1e-9)
    XCTAssertEqual(TouchBottomRowLayout.nineKeyRowWeight(globe: true), 10.15, accuracy: 1e-9)
    XCTAssertEqual(TouchBottomRowLayout.nineKeySideWeight(globe: false), 9.15 * 0.14, accuracy: 1e-9)
    XCTAssertEqual(TouchBottomRowLayout.nineKeySideWeight(globe: true), 10.15 * 0.14, accuracy: 1e-9)
    XCTAssertEqual(row(TouchBottomRowLayout.nineKey(.tallReturn, globe: false)),
                   ["symbols 1.28", "layer 1.25", "space 4.29", "language 1.05", "returnKey 1.28"])
    XCTAssertEqual(TouchBottomRowLayout.nineKey(.tallReturn, globe: false), TouchBottomRowLayout.nineKeyTallReturn(globe: false))
    XCTAssertEqual(row(TouchBottomRowLayout.nineKeyTallReturn(globe: true, zero: true)),
                   ["symbols 1.42", "layer 1.25", "globe 1.00", "space 2.96", "zero 1.05", "language 1.05", "returnKey 1.42"])
    XCTAssertEqual(row(TouchBottomRowLayout.nineKeyTallReturn(globe: false, language: false)),
                   ["symbols 1.28", "layer 1.25", "space 5.34", "returnKey 1.28"])
    // 数字层照 iOS 原生数字键盘的底排：返回 |（🌐）| 0 | ⌫，三格（带地球键时四格）等宽。
    XCTAssertEqual(row(TouchBottomRowLayout.numberPadNative(globe: false)),
                   ["layer 1.00", "zero 1.00", "delete 1.00"])
    XCTAssertEqual(row(TouchBottomRowLayout.numberPadNative(globe: true)),
                   ["layer 1.00", "globe 1.00", "zero 1.00", "delete 1.00"])
    func total(_ keys: [TouchBottomRowLayout.Key]) -> Double { keys.reduce(0) { $0 + Double($1.weight) } }
    for style in TouchTwentySixKeyStyle.allCases {
      XCTAssertEqual(total(TouchBottomRowLayout.twentySixKey(style, globe: false)),
                     total(TouchBottomRowLayout.twentySixKey(.standard, globe: false)), accuracy: 1e-9, style.rawValue)
    }
    for style in TouchFourteenKeyStyle.allCases {
      XCTAssertEqual(total(TouchBottomRowLayout.letterGrid(style, globe: false)),
                     total(TouchBottomRowLayout.letterGrid(.standard, globe: false)), accuracy: 1e-9, style.rawValue)
    }
    for style in TouchNineKeyStyle.allCases {
      for globe in [false, true] {
        XCTAssertEqual(total(TouchBottomRowLayout.nineKey(style, globe: globe)),
                       total(TouchBottomRowLayout.nineKey(.standard, globe: globe)), accuracy: 1e-9, "\(style.rawValue) globe \(globe)")
      }
    }
  }

  /// 右侧大回车中列的 123、地球键、中/英在整行里的宽度与同一地球键状态下的标准九键底行（拼音九键和笔画的那一行，不带九键双拼另加的 0）相同。带地球键时标准底行是 10.15 份，所以这些键的绝对宽度比不带地球键时窄，不能按 9.15 份算。
  func testTallReturnMiddleKeysKeepTheStandardNineKeyWidths() {
    func share(_ keys: [TouchBottomRowLayout.Key], _ slot: Slot) -> Double? {
      guard let key = keys.first(where: { $0.slot == slot }) else { return nil }
      return Double(key.weight) / keys.reduce(0) { $0 + Double($1.weight) }
    }
    for globe in [false, true] {
      for zero in [false, true] {
        for language in [false, true] {
          let standard = TouchBottomRowLayout.nineKey(.standard, globe: globe, language: language)
          let tall = TouchBottomRowLayout.nineKeyTallReturn(globe: globe, zero: zero, language: language)
          let label = "globe \(globe) zero \(zero) language \(language)"
          for slot: Slot in [.layer, .globe, .language] {
            XCTAssertEqual(share(tall, slot) ?? -1, share(standard, slot) ?? -1, accuracy: 1e-9, "\(label) \(slot.rawValue)")
          }
          if zero {
            XCTAssertEqual(share(tall, .zero) ?? 0, 1.05 / (globe ? 10.15 : 9.15), accuracy: 1e-9, "\(label) zero")
          }
          // 符 与回车各是整宽的 14%。
          XCTAssertEqual(share(tall, .symbols) ?? 0, 0.14, accuracy: 1e-9, label)
          XCTAssertEqual(share(tall, .returnKey) ?? 0, 0.14, accuracy: 1e-9, label)
        }
      }
    }
    // 带地球键时 123 是整宽的 1.25 / 10.15，不是 1.25 / 9.15。
    XCTAssertEqual(share(TouchBottomRowLayout.nineKeyTallReturn(globe: true), .layer) ?? 0, 1.25 / 10.15, accuracy: 1e-9)
    // 键盘扣键距时数的是拼音九键标准底行的键：符、123、空格、回车，加上显示着的地球键和中/英。
    XCTAssertEqual(TouchBottomRowLayout.nineKeyStandardKeyCount(globe: false, language: true), 5)
    XCTAssertEqual(TouchBottomRowLayout.nineKeyStandardKeyCount(globe: true, language: true), 6)
    XCTAssertEqual(TouchBottomRowLayout.nineKeyStandardKeyCount(globe: false, language: false), 4)
    XCTAssertEqual(TouchBottomRowLayout.nineKeyStandardKeyCount(globe: true, language: false), 5)
  }

  /// 手机的数字行是整整一排：五排键加四个排间距；26 键使用 44pt 字母键帽和用户设置的排距。iPad 的第五排仍只看「数字行与 Tab 键」。
  func testPhoneNumberRowAddsAFullRow() {
    let phone = KeyboardFormFactor.phone
    XCTAssertEqual(phone.keyRows(numberRow: false, phoneNumberRow: true), 5)
    XCTAssertEqual(phone.keyRows(numberRow: true), 4)
    XCTAssertEqual(KeyboardFormFactor.tablet.keyRows(numberRow: false, phoneNumberRow: true), 4)
    // 2 + 50 + 4 + 5 × 52 + 4 × 7 + 4 = 348；26 键标准屏 43pt：2 + 50 + 4 + 5 × 43 + 4 × 11 + 4 = 319；大屏 46pt：334。
    XCTAssertEqual(phone.keyboardHeight(topRow: 50, rowSpacing: 7, landscape: false, handwriting: false, phoneNumberRow: true), 348)
    XCTAssertEqual(phone.keyboardHeight(topRow: 50, rowSpacing: 11, landscape: false, handwriting: false, letterKeys: true,
                                        phoneNumberRow: true), 319)
    XCTAssertEqual(phone.keyboardHeight(topRow: 50, rowSpacing: 11, landscape: false, handwriting: false, letterKeys: true,
                                        phoneNumberRow: true, largeScreen: true), 334)
    XCTAssertEqual(KeyboardHeightPercent.portraitKeyBlockHeight(tablet: false, numberRow: false, rowSpacing: 7, phoneNumberRow: true),
                   5 * 52 + 4 * 7)
  }

  // MARK: - 键盘

  /// 中文 26 键的每种样式：真键盘底行显示的键、顺序和宽度都照表；隐藏中/英时它的份额给空格。英文 26 键不受影响。
  func testTwentySixKeyStylesDrawTheTable() throws {
    select(.quanpin)
    for style in TouchTwentySixKeyStyle.allCases {
      for hidesLanguage in [false, true] {
        KeyboardLayoutPreference.hideLanguageKey = hidesLanguage
        XCTAssertTrue(write(TouchKeyLayoutStyle(twentySixKey: style)))
        let controller = keyboard()
        let label = "\(style.rawValue) hidesLanguage=\(hidesLanguage)"
        try assertBottomRow(controller, matches: TouchBottomRowLayout.twentySixKey(
          style, globe: controller.needsInputModeSwitchKey, language: !hidesLanguage), label)
        if !hidesLanguage { attach(controller, "26 键 \(style.title)") }
        controller.viewDidDisappear(false)
      }
    }
    KeyboardLayoutPreference.hideLanguageKey = false
    // 英文 26 键采用 iOS 原生极简底行：123 | 空格 | 英 | return。
    XCTAssertTrue(write(TouchKeyLayoutStyle(twentySixKey: .longSpace)))
    let controller = keyboard()
    try button("bottomLanguageKey", in: controller).sendActions(for: .primaryActionTriggered)
    controller.view.layoutIfNeeded()
    XCTAssertEqual(visibleBottomRow(controller).map(\.slot),
                   TouchBottomRowLayout.englishTwentySixKey(globe: controller.needsInputModeSwitchKey).map(\.slot))
    controller.viewDidDisappear(false)
  }

  /// 手机 26 键标准中文与英文底行按 KeyboardKit 对齐 123 / return 占比（竖屏 12.3% / 25%，横屏 9.5% / 19.5%），横屏时键盘底行视图同步切换。
  func testTwentySixKeyBottomRowMatchesKeyboardKitPortraitAndLandscapeProportions() throws {
    let portraitStandard = TouchBottomRowLayout.twentySixKey(.standard, globe: false)
    XCTAssertEqual(portraitStandard.reduce(0) { $0 + $1.weight }, 10.0, accuracy: 0.001)
    XCTAssertEqual(portraitStandard.first { $0.slot == .layer }?.weight, 1.23)
    XCTAssertEqual(portraitStandard.first { $0.slot == .returnKey }?.weight, 2.50)

    let landscapeStandard = TouchBottomRowLayout.twentySixKey(.standard, globe: false, landscape: true)
    XCTAssertEqual(landscapeStandard.reduce(0) { $0 + $1.weight }, 10.0, accuracy: 0.001)
    XCTAssertEqual(landscapeStandard.first { $0.slot == .layer }?.weight, 0.95)
    XCTAssertEqual(landscapeStandard.first { $0.slot == .returnKey }?.weight, 1.95)

    let portraitEnglish = TouchBottomRowLayout.englishTwentySixKey(globe: false)
    XCTAssertEqual(portraitEnglish.reduce(0) { $0 + $1.weight }, 10.0, accuracy: 0.001)
    XCTAssertEqual(portraitEnglish.first { $0.slot == .layer }?.weight, 1.23)
    XCTAssertEqual(portraitEnglish.first { $0.slot == .returnKey }?.weight, 2.50)

    let landscapeEnglish = TouchBottomRowLayout.englishTwentySixKey(globe: false, landscape: true)
    XCTAssertEqual(landscapeEnglish.reduce(0) { $0 + $1.weight }, 10.0, accuracy: 0.001)
    XCTAssertEqual(landscapeEnglish.first { $0.slot == .layer }?.weight, 0.95)
    XCTAssertEqual(landscapeEnglish.first { $0.slot == .returnKey }?.weight, 1.95)

    select(.quanpin)
    KeyboardLayoutPreference.hideLanguageKey = false
    XCTAssertTrue(write(TouchKeyLayoutStyle(twentySixKey: .standard)))
    let controller = KeyboardViewController()
    controller.traitOverrides.verticalSizeClass = .compact
    controller.loadViewIfNeeded()
    controller.view.frame = CGRect(x: 0, y: 0, width: 812, height: 220)
    controller.view.layoutIfNeeded()
    try assertBottomRow(
      controller,
      matches: TouchBottomRowLayout.twentySixKey(.standard, globe: controller.needsInputModeSwitchKey, landscape: true),
      "横屏中文 26 键标准底行")
    controller.viewDidDisappear(false)
  }

  /// 26 键各样式里逗号和句号的手势：标准和表情键的逗号长按出句号；逗号句号在空格两侧时逗号长按打开常用标点、句号是独立的键；长空格时逗号上滑、下滑或长按都出句号。
  func testTwentySixKeyCommaGesturesFollowTheStyle() throws {
    select(.quanpin)
    for style in TouchTwentySixKeyStyle.allCases {
      XCTAssertTrue(write(TouchKeyLayoutStyle(twentySixKey: style)))
      let controller = keyboard()
      let comma = try XCTUnwrap(try button("quickPunctuationKey", in: controller) as? KeyboardKeyButton)
      switch style {
      case .commaPeriod:
        XCTAssertNil(comma.cornerHint, style.rawValue)
        XCTAssertNil(comma.menu, "长按常用标点已迁移为 KeyActionCalloutView，不再挂载系统菜单")
        XCTAssertFalse(try button("bottomPeriodKey", in: controller).isHidden)
      case .longSpace:
        XCTAssertEqual(comma.cornerHint, "。")
        XCTAssertTrue(comma.swipesCornerHint, "a swipe types the full stop")
        XCTAssertTrue(comma.cornerHintSwipesEitherWay, "upward or downward")
        XCTAssertTrue(comma.holdsCornerHint, "so does a long press")
      case .standard, .emoji:
        XCTAssertEqual(comma.cornerHint, "。", style.rawValue)
        XCTAssertFalse(comma.swipesCornerHint, style.rawValue)
        XCTAssertNil(comma.menu, style.rawValue)
      case .lokey:
        XCTAssertTrue(comma.isHidden, style.rawValue)
      }
      controller.viewDidDisappear(false)
    }
  }

  /// 长空格：底行空格加长；26 键 123 打开横向 1…0 符号层，底行原来的表情或符号入口换成逗号（长按与滑动上屏句号）；工具栏上没有 符（长按 123 打开符号面板），空闲时只有品牌和收起。
  func testLongSpaceKeepsASpacedLetterLayerAndANativeNumberLayer() throws {
    select(.quanpin)
    XCTAssertTrue(write(TouchKeyLayoutStyle(twentySixKey: .longSpace)))
    var controller = keyboard()
    try button("layoutToggleButton", in: controller).sendActions(for: .primaryActionTriggered)
    try layoutAtRequestedHeight(controller)
    XCTAssertTrue(shown(try button("symbolLayerKey0_0", in: controller)), "123 opens the horizontal number layer")
    XCTAssertFalse(descendants(controller.view).contains { $0.accessibilityIdentifier == "nineKey1" && shown($0) })
    XCTAssertTrue(shown(try button("spaceKey", in: controller)), "the horizontal symbol layer keeps the space key")
    XCTAssertEqual(try button("layoutToggleButton", in: controller).configuration?.title, "拼音")
    let globe = controller.needsInputModeSwitchKey ? [TouchBottomRowLayout.Slot.globe] : []
    XCTAssertEqual(visibleBottomRow(controller).map(\.slot), [.layer] + globe + [.space, .returnKey],
                   "long-space number layer")
    XCTAssertTrue(shown(try button("layerCommaKey", in: controller)))
    XCTAssertFalse(shown(try button("layerEmojiKey", in: controller)))
    XCTAssertFalse(shown(try button("symbolPanelKey", in: controller)))
    try button("symbolLayerToggle", in: controller).sendActions(for: .primaryActionTriggered)
    try layoutAtRequestedHeight(controller)
    let layerComma = try XCTUnwrap(try button("layerCommaKey", in: controller) as? KeyboardKeyButton)
    XCTAssertTrue(shown(layerComma))
    XCTAssertEqual(layerComma.configuration?.title, "，")
    XCTAssertEqual(layerComma.cornerHint, "。")
    XCTAssertTrue(layerComma.swipesCornerHint)
    XCTAssertTrue(layerComma.cornerHintSwipesEitherWay, "the layer comma swipes up or down for the full stop")
    XCTAssertTrue(layerComma.holdsCornerHint, "and a long press types it too")
    XCTAssertFalse(shown(try button("layerEmojiKey", in: controller)))
    XCTAssertFalse(shown(try button("symbolPanelKey", in: controller)))
    let unit = try button("spaceKey", in: controller).bounds.width / SymbolLayerLayout.spaceWeight
    XCTAssertEqual(layerComma.bounds.width, unit * SymbolLayerLayout.panelWeight, accuracy: 0.5)
    attach(controller, "26 键 长空格 #+= 层")
    controller.viewDidDisappear(false)

    TouchToolbarLocalPreference.hidden = true
    controller = keyboard()
    let bar = try XCTUnwrap(descendants(controller.view).first { $0.accessibilityIdentifier == "keyboardShortcutBar" } as? UIStackView)
    XCTAssertTrue(bar.isHidden, "a hidden toolbar draws no content: the symbol entry is gone from the toolbar")
    controller.viewDidDisappear(false)

    // 表情键样式同理：工具栏上从来没有 符。
    TouchToolbarLocalPreference.hidden = false
    XCTAssertTrue(write(TouchKeyLayoutStyle(twentySixKey: .emoji)))
    controller = keyboard()
    XCTAssertFalse(descendants(controller.view).contains { $0.accessibilityIdentifier == "symbolsShortcut" })
    controller.viewDidDisappear(false)
  }

  /// 「键盘工具栏」设置页的预览（`KeyboardToolbarPreviewRow`）与真键盘空闲时的工具栏逐个按钮对得上：每种 26 键样式、显示方式为「输入时显示」和「隐藏」各量一遍。工具栏上没有 符（符号面板从长按 123 和功能菜单进）；隐藏时不画工具栏内容。
  func testToolbarPreviewMatchesTheKeyboardToolbarForEveryTwentySixKeyStyle() throws {
    select(.quanpin)
    let ids: [KeyboardPreviewToolbarItem: String] = [
      .emoji: "emojiShortcut", .phrases: "phrasesShortcut", .clipboard: "clipboardShortcut",
      .skin: "skinShortcut", .scheme: "schemeButton", .ai: "aiShortcut", .characterSet: "characterSetShortcut",
      .fullwidth: "fullwidthShortcut", .punctuation: "punctuationShortcut", .language: "languageShortcut",
    ]
    XCTAssertEqual(Set(ids.keys), Set(KeyboardPreviewToolbarItem.allCases))
    for hidden in [false, true] {
      TouchToolbarLocalPreference.hidden = hidden
      for style in TouchTwentySixKeyStyle.allCases {
        let layout = TouchKeyLayoutStyle(twentySixKey: style)
        XCTAssertTrue(write(layout))
        let controller = keyboard()
        let label = "\(style.rawValue), hidden \(hidden)"
        let bar = try XCTUnwrap(descendants(controller.view).first { $0.accessibilityIdentifier == "keyboardShortcutBar" } as? UIStackView)
        let preview = KeyboardToolbarPreviewRow.items(TouchToolbarPreference.load(), phrases: TouchToolbarLocalPreference.phrases,
                                                      scheme: TouchToolbarLocalPreference.scheme,
                                                      language: TouchToolbarLocalPreference.language, hidden: hidden, keyLayout: layout)
        XCTAssertEqual(bar.isHidden, preview == nil, label)
        if let preview {
          // 品牌键、收起键以及预览不画的回复和语音入口不比。
          let drawn = Set(ids.values)
          let visible = bar.arrangedSubviews.filter { !$0.isHidden }.compactMap(\.accessibilityIdentifier).filter(drawn.contains)
          XCTAssertEqual(visible, preview.compactMap { ids[$0] }, label)
          XCTAssertEqual(bar.arrangedSubviews.filter { !$0.isHidden }.first?.accessibilityIdentifier, "moreShortcut", label)
        }
        controller.viewDidDisappear(false)
      }
    }
  }

  /// 14 键与 18 键共用一套样式；隐藏中/英时它的份额给空格。
  func testLetterGridStylesDrawTheTable() throws {
    for scheme in [ChineseInputScheme.fourteenKey, .eighteenKey] {
      select(scheme)
      for style in TouchFourteenKeyStyle.allCases {
        for hidesLanguage in [false, true] {
          KeyboardLayoutPreference.hideLanguageKey = hidesLanguage
          XCTAssertTrue(write(TouchKeyLayoutStyle(fourteenKey: style)))
          let controller = keyboard()
          try assertBottomRow(controller, matches: TouchBottomRowLayout.letterGrid(
            style, globe: controller.needsInputModeSwitchKey, language: !hidesLanguage),
                              "\(scheme.rawValue) \(style.rawValue) hidesLanguage=\(hidesLanguage)")
          if scheme == .fourteenKey && !hidesLanguage { attach(controller, "14 键 \(style.title)") }
          controller.viewDidDisappear(false)
        }
      }
    }
  }

  /// 九键各样式，笔画沿用九键外框也跟着九键的样式；九键双拼字母层的 0 跟在空格后面；隐藏中/英时它的份额给空格。数字层不跟样式，按 `TouchBottomRowLayout.numberPadNative` 排 iOS 原生底排。右侧大回车换的是整个外框，见 `testTallReturnFrame`。
  func testNineKeyStylesDrawTheTable() throws {
    for scheme in [ChineseInputScheme.nineKey, .nineKeyShuangpin, .stroke] {
      select(scheme)
      // 笔画只在测试宿主带了 msime-stroke.db 时才能选上（CI 不带）；没带时选择落到别的方案，跳过。
      if scheme == .stroke && InputSchemePreference.scheme != .stroke { continue }
      for style in TouchNineKeyStyle.allCases where style != .tallReturn && style != .iosNative {
        for hidesLanguage in [false, true] {
          KeyboardLayoutPreference.hideLanguageKey = hidesLanguage
          XCTAssertTrue(write(TouchKeyLayoutStyle(nineKey: style)))
          let controller = keyboard()
          try assertBottomRow(controller, matches: TouchBottomRowLayout.nineKey(
            style, globe: controller.needsInputModeSwitchKey, zero: scheme == .nineKeyShuangpin, language: !hidesLanguage),
                              "\(scheme.rawValue) \(style.rawValue) hidesLanguage=\(hidesLanguage)")
          if scheme == .nineKey && !hidesLanguage { attach(controller, "9 键 \(style.title)") }
          if style == .commaPeriod {
            // ， 与手机底行一样跟随标点：中文标点时印 ，，长按仍是常用标点菜单。
            let comma = try button("quickPunctuationKey", in: controller)
            XCTAssertEqual(comma.configuration?.title, "，")
            XCTAssertNil(comma.menu, "长按常用标点已迁移为 KeyActionCalloutView，不再挂载系统菜单")
            XCTAssertTrue(comma.gestureRecognizers?.contains { $0 is UILongPressGestureRecognizer } == true)
          }
          // 数字层不跟样式：返回 |（🌐）| 0 | ⌫ 等宽（iOS 原生数字键盘的底排），左侧栏和右列隐藏。
          try button("layoutToggleButton", in: controller).sendActions(for: .primaryActionTriggered)
          controller.view.layoutIfNeeded()
          try assertBottomRow(controller, matches: TouchBottomRowLayout.numberPadNative(
            globe: controller.needsInputModeSwitchKey),
                              "\(scheme.rawValue) \(style.rawValue) digits hidesLanguage=\(hidesLanguage)")
          XCTAssertFalse(shown(try button("quickPunctuationKey", in: controller)), "\(scheme.rawValue) \(style.rawValue)")
          XCTAssertFalse(shown(try button("bottomPeriodKey", in: controller)))
          XCTAssertFalse(shown(try button("layerEmojiKey", in: controller)))
          XCTAssertFalse(shown(try button("spaceKey", in: controller)), "数字层没有空格")
          XCTAssertTrue(shown(try button("symbolDeleteKey", in: controller)), "数字层底排带 ⌫")
          controller.viewDidDisappear(false)
        }
      }
    }
  }

  /// 顶部数字行：26 键、14 键和 18 键的字母层上方一排 1 到 0，键盘整整高一排；数字页和符号页用补充行占住这一排，切层时高度不变；九键不画；手机横屏不画，存着的值不变。
  func testNumberRowAddsOneRowAndKeepsTheHeightAcrossLayers() throws {
    XCTAssertTrue(write(TouchKeyLayoutStyle(twentySixKey: .standard, numberRow: true)))
    let taller = KeyboardViewController.keyboardHeight(phoneNumberRow: true)
    XCTAssertEqual(taller - KeyboardViewController.defaultKeyboardHeight,
                   KeyboardHeightPercent.portraitKeyHeight(tablet: false) + CGFloat(KeyboardLayoutPreference.rowSpacing), accuracy: 0.01)
    for scheme in [ChineseInputScheme.quanpin, .fourteenKey, .eighteenKey] {
      select(scheme)
      // 14 键和 18 键的顶栏上面多一行读音（`separateReadingRow`），数字行照样只加一排。
      // 26 键及其切出的数字页、英文数字页统一保持 45pt 紧凑键高，切层时高度不变。
      let layerHeight = KeyboardViewController.keyboardHeight(
        separateReadingRow: scheme != .quanpin, letterKeys: scheme == .quanpin, phoneNumberRow: true)
      let controller = keyboard()
      let row = try XCTUnwrap(descendants(controller.view).first { $0.accessibilityIdentifier == "numberRow" } as? UIStackView)
      XCTAssertTrue(shown(row), scheme.rawValue)
      XCTAssertEqual(row.arrangedSubviews.filter { !$0.isHidden }.compactMap { ($0 as? UIButton)?.configuration?.title }.joined(),
                     "1234567890")
      XCTAssertEqual(height(of: controller), layerHeight, accuracy: 0.5, scheme.rawValue)
      if scheme == .quanpin {
        // 字母键保持当前手机屏幕分档的紧凑键高（标准屏 43pt / 大屏 46pt）。
        let letter = try XCTUnwrap(descendants(controller.view).first { $0.accessibilityLabel == "字母 Q" })
        XCTAssertEqual(letter.bounds.height, currentPhoneLetterKeyHeight, accuracy: 0.5)
        // 数字行离顶栏保持 `topRowGap`，数字行与 Q 之间是排间距。
        let strip = try XCTUnwrap(descendants(controller.view).first { $0.accessibilityIdentifier == "candidateStrip" })
        let digit = try button("numberRowKey1", in: controller)
        func frame(_ view: UIView) -> CGRect { view.convert(view.bounds, to: controller.view) }
        XCTAssertEqual(frame(digit).minY - frame(strip).maxY,
                       KeyboardFormFactor.phone.topRowGap
                         + KeyboardFormFactor.phoneLetterVerticalPadding(rows: 5), accuracy: 0.5)
        XCTAssertEqual(frame(letter).minY - frame(digit).maxY,
                       CGFloat(KeyboardLayoutPreference.rowSpacing), accuracy: 0.5)
        attach(controller, "26 键 数字行")
      }
      // 数字符号层（横向 1…0）上补充行占住这一排。
      try button("layoutToggleButton", in: controller).sendActions(for: .primaryActionTriggered)
      try layoutAtRequestedHeight(controller)
      XCTAssertFalse(shown(row))
      XCTAssertTrue(shown(try XCTUnwrap(descendants(controller.view).first { $0.accessibilityIdentifier == "symbolExtraRow" })))
      XCTAssertEqual(height(of: controller), layerHeight, accuracy: 0.5, "\(scheme.rawValue) number layer")
      try button("layoutToggleButton", in: controller).sendActions(for: .primaryActionTriggered)
      try layoutAtRequestedHeight(controller)
      XCTAssertTrue(shown(row))
      // 英文 26 键也有数字行，它的 123 打开横向 1…0 符号层，补充行补的是更多符号首排。
      if scheme == .quanpin {
        try button("bottomLanguageKey", in: controller).sendActions(for: .primaryActionTriggered)
        try layoutAtRequestedHeight(controller)
        XCTAssertTrue(shown(row))
        try button("layoutToggleButton", in: controller).sendActions(for: .primaryActionTriggered)
        try layoutAtRequestedHeight(controller)
        XCTAssertTrue(shown(try button("symbolLayerKey0_0", in: controller)))
        XCTAssertTrue(shown(try XCTUnwrap(descendants(controller.view).first { $0.accessibilityIdentifier == "symbolExtraRow" })))
        XCTAssertEqual(try button("symbolExtraKey0", in: controller).configuration?.title, "[")
        XCTAssertEqual(height(of: controller), layerHeight, accuracy: 0.5, "English number layer")
        try button("layoutToggleButton", in: controller).sendActions(for: .primaryActionTriggered)
        try button("bottomLanguageKey", in: controller).sendActions(for: .primaryActionTriggered)
      }
      controller.viewDidDisappear(false)
    }
    // 九键不画数字行，高度与关闭数字行一致，且切 `123` 数字层不跳高度。
    select(.nineKey)
    XCTAssertTrue(write(TouchKeyLayoutStyle(numberRow: false)))
    var controller = keyboard()
    let nineKeyBaselineHeight = height(of: controller)
    controller.viewDidDisappear(false)
    XCTAssertTrue(write(TouchKeyLayoutStyle(numberRow: true)))
    controller = keyboard()
    XCTAssertFalse(descendants(controller.view).contains { $0.accessibilityIdentifier == "numberRow" && shown($0) })
    XCTAssertEqual(height(of: controller), nineKeyBaselineHeight, accuracy: 0.5)
    try button("iosNativeNineKeyNumbers", in: controller).sendActions(for: .primaryActionTriggered)
    try layoutAtRequestedHeight(controller)
    XCTAssertEqual(height(of: controller), nineKeyBaselineHeight, accuracy: 0.5, "nine-key number layer keeps height")
    controller.viewDidDisappear(false)
    // 手机横屏不画。
    select(.quanpin)
    controller = KeyboardViewController()
    controller.traitOverrides.verticalSizeClass = .compact
    controller.loadViewIfNeeded()
    controller.view.frame = CGRect(x: 0, y: 0, width: 874, height: KeyboardViewController.keyboardHeight(landscape: true))
    controller.viewWillAppear(false)
    controller.view.layoutIfNeeded()
    XCTAssertFalse(descendants(controller.view).contains { $0.accessibilityIdentifier == "numberRow" && shown($0) },
                   "phone landscape has no room for a fifth row")
    XCTAssertEqual(TouchKeyLayoutStyle.mirrored.numberRow, true, "the stored choice stays")
    controller.viewDidDisappear(false)
  }

  /// 数字行的键记成 Digit1…Digit0，热力图里画在字母上方。
  func testNumberRowKeysCountAsDigits() throws {
    XCTAssertTrue(write(TouchKeyLayoutStyle(numberRow: true)))
    select(.quanpin)
    let controller = keyboard()
    let row = try XCTUnwrap(descendants(controller.view).first { $0.accessibilityIdentifier == "numberRow" } as? UIStackView)
    try assertRow(row, draws: TypingKeyHeatmap.letterRows(for: TouchKeyLayoutStyle(numberRow: true))[0])
    XCTAssertEqual(TypingKeyHeatmap.letterRows(for: TouchKeyLayoutStyle(numberRow: true)).count, 5)
    XCTAssertEqual(TypingKeyHeatmap.middleLetterRow(for: TouchKeyLayoutStyle(numberRow: true)), 2)
    controller.viewDidDisappear(false)
  }

  /// 手机一排十个键，每键约 33pt 宽：数字行和数字页补充行的键面要整个画得下，不能被按键的内边距挤得只剩半个字（数字行原先沿用 plain 按钮的默认左右内边距，3、5、0 只画出左半边）。
  func testNumberRowFacesAreNotClippedOnPhones() throws {
    XCTAssertTrue(write(TouchKeyLayoutStyle(numberRow: true)))
    select(.quanpin)
    let controller = keyboard()
    func assertWhole(_ prefix: String, _ label: String) throws {
      for column in 0..<10 {
        let identifier = prefix == "numberRowKey" ? "numberRowKey\((column + 1) % 10)" : "\(prefix)\(column)"
        let key = try button(identifier, in: controller)
        let title = try XCTUnwrap(key.titleLabel, identifier)
        XCTAssertGreaterThanOrEqual(title.bounds.width + 0.5, title.intrinsicContentSize.width,
                                    "\(label) \(identifier) \(key.configuration?.title ?? "")")
        XCTAssertGreaterThanOrEqual(title.bounds.height + 0.5, title.intrinsicContentSize.height,
                                    "\(label) \(identifier) \(key.configuration?.title ?? "")")
      }
    }
    try assertWhole("numberRowKey", "letter layer")
    attach(controller, "26 键 数字行 键面")
    try button("layoutToggleButton", in: controller).sendActions(for: .primaryActionTriggered)
    try layoutAtRequestedHeight(controller)
    try assertWhole("symbolExtraKey", "number layer")
    try button("symbolLayerToggle", in: controller).sendActions(for: .primaryActionTriggered)
    try layoutAtRequestedHeight(controller)
    try assertWhole("symbolExtraKey", "more symbols")
    controller.viewDidDisappear(false)
  }

  /// 键盘开着时在设置里改样式，下次重载文档当场换上，正在组的字不受影响。
  func testStyleChangesApplyLiveWithoutDroppingTheComposition() async throws {
    select(.quanpin)
    let controller = keyboard()
    for letter in "ni" {
      try XCTUnwrap(descendants(controller.view).first { $0.accessibilityLabel == "字母 \(letter.uppercased())" } as? UIButton)
        .sendActions(for: .primaryActionTriggered)
    }
    let preedit = try button("preeditButton", in: controller).accessibilityValue
    XCTAssertFalse((preedit ?? "").isEmpty, "typing ni opens a composition")
    XCTAssertTrue(write(TouchKeyLayoutStyle(twentySixKey: .commaPeriod, numberRow: true)))
    controller.viewWillAppear(false)
    let period = try button("bottomPeriodKey", in: controller)
    let deadline = Date().addingTimeInterval(15)
    while !shown(period) && Date() < deadline {
      // 让出主线程，后台读回的文档在主队列上应用。
      try await Task.sleep(for: .milliseconds(50))
    }
    try layoutAtRequestedHeight(controller)
    XCTAssertTrue(shown(period), "the new style is drawn without reopening the keyboard")
    let numberRow = try XCTUnwrap(descendants(controller.view).first { $0.accessibilityIdentifier == "numberRow" })
    XCTAssertTrue(shown(numberRow))
    try assertLetterKeysAre45(controller, "number row switched on live")
    XCTAssertEqual(try button("preeditButton", in: controller).accessibilityValue, preedit, "the composition survives")
    // 再当场关掉数字行：留白按四排重算，字母键仍是 45pt。
    XCTAssertTrue(write(TouchKeyLayoutStyle(twentySixKey: .commaPeriod)))
    controller.viewWillAppear(false)
    let offDeadline = Date().addingTimeInterval(15)
    while shown(numberRow) && Date() < offDeadline {
      try await Task.sleep(for: .milliseconds(50))
    }
    try layoutAtRequestedHeight(controller)
    XCTAssertFalse(shown(numberRow), "the number row goes away without reopening the keyboard")
    try assertLetterKeysAre45(controller, "number row switched off live")
    XCTAssertEqual(try button("preeditButton", in: controller).accessibilityValue, preedit, "the composition survives")
    controller.viewDidDisappear(false)
  }

  /// 数字行在同一趟排版里出现时（从九键换到全拼、横屏转回竖屏），26 键直接按 45pt 键帽算高度，键区面板的底边也停在同一处。
  func testLetterKeysStay44WhenTheNumberRowAppearsInOnePass() throws {
    XCTAssertTrue(write(TouchKeyLayoutStyle(twentySixKey: .standard, numberRow: true)))
    let taller = KeyboardViewController.keyboardHeight(letterKeys: true, phoneNumberRow: true)
    // 九键没有数字行，换成全拼时数字行和 26 键在同一趟里出现。
    select(.nineKey)
    var controller = keyboard()
    XCTAssertFalse(descendants(controller.view).contains { $0.accessibilityIdentifier == "numberRow" && shown($0) })
    select(.quanpin)
    controller.viewWillAppear(false)
    try layoutAtRequestedHeight(controller)
    var numberRow = try XCTUnwrap(descendants(controller.view).first { $0.accessibilityIdentifier == "numberRow" })
    XCTAssertTrue(shown(numberRow), "nine-key to quanpin")
    XCTAssertEqual(height(of: controller), taller, accuracy: 0.5)
    try assertLetterKeysAre45(controller, "nine-key to quanpin")
    controller.viewDidDisappear(false)

    // 横屏不画数字行，转回竖屏时它在同一趟里回来。
    controller = KeyboardViewController()
    controller.traitOverrides.verticalSizeClass = .compact
    controller.loadViewIfNeeded()
    controller.view.frame = CGRect(x: 0, y: 0, width: 874, height: KeyboardViewController.keyboardHeight(landscape: true))
    controller.viewWillAppear(false)
    controller.view.layoutIfNeeded()
    XCTAssertFalse(descendants(controller.view).contains { $0.accessibilityIdentifier == "numberRow" && shown($0) }, "landscape")
    controller.traitOverrides.verticalSizeClass = .regular
    controller.updateTraitsIfNeeded()
    controller.view.frame = CGRect(x: 0, y: 0, width: 402, height: KeyboardViewController.defaultKeyboardHeight)
    controller.view.layoutIfNeeded()
    try layoutAtRequestedHeight(controller)
    numberRow = try XCTUnwrap(descendants(controller.view).first { $0.accessibilityIdentifier == "numberRow" })
    XCTAssertTrue(shown(numberRow), "landscape to portrait")
    XCTAssertEqual(height(of: controller), taller, accuracy: 0.5)
    try assertLetterKeysAre45(controller, "landscape to portrait")
    // 键区面板（这里是「更多」）按此刻的留白停在按键底边，与新建的五排键盘停在同一处。
    let rotated = try morePanelGap(controller)
    controller.viewDidDisappear(false)
    controller = keyboard()
    XCTAssertEqual(rotated, try morePanelGap(controller), accuracy: 0.5, "the panel stops where the keys stop")
    controller.viewDidDisappear(false)
  }

  /// 右侧大回车的外框：符 与符号栏同列同宽，底行中间几格与九宫格（笔画是笔画键）左右对齐，123、中/英、地球键与 `standard`（拼音九键标准底行上量到的键宽，见 `standardNineKeyWidths`）逐个等宽，0（数字层是空格）与标准底行的 符 等宽，回车从右列第三格伸到底行；右列的 ！ 不画、不接触摸、不进无障碍。`digits` 为数字层：空格在 0 右边、与 中/英 同宽。
  private func assertTallReturnFrame(_ controller: KeyboardViewController, digits: Bool, standard: [String: CGFloat], _ label: String,
                                     file: StaticString = #filePath, line: UInt = #line) throws {
    func frame(_ view: UIView) -> CGRect { view.convert(view.bounds, to: controller.view) }
    let sidebar = try view("nineKeySidebar", in: controller)
    let delete = try button("nineKeyDelete", in: controller)
    let middle = try button("nineKeyMiddleKey", in: controller)
    let closing = try button("nineKeyClosingMark", in: controller)
    let tall = try button("tallReturnKey", in: controller)
    let slot = try view("tallReturnSlot", in: controller)
    let symbols = try button("symbolPanelKey", in: controller)
    let space = try button("spaceKey", in: controller)
    XCTAssertTrue(shown(tall), label, file: file, line: line)
    XCTAssertTrue(shown(slot), label, file: file, line: line)
    XCTAssertTrue(shown(symbols), label, file: file, line: line)
    XCTAssertFalse(shown(try button("returnKey", in: controller)), label, file: file, line: line)
    XCTAssertEqual(closing.alpha, 0, label, file: file, line: line)
    XCTAssertFalse(closing.isUserInteractionEnabled, label, file: file, line: line)
    XCTAssertFalse(closing.isAccessibilityElement, label, file: file, line: line)
    // 右列：⌫、中间键各占一格，回车从第三格的上边伸到底行的下边，与右列同宽。
    let rowGap = frame(middle).minY - frame(delete).maxY
    XCTAssertEqual(frame(tall).minX, frame(delete).minX, accuracy: 0.5, label, file: file, line: line)
    XCTAssertEqual(frame(tall).width, frame(delete).width, accuracy: 0.5, label, file: file, line: line)
    XCTAssertEqual(frame(tall).minY, frame(middle).maxY + rowGap, accuracy: 0.5, label, file: file, line: line)
    XCTAssertEqual(frame(tall).minY, frame(closing).minY, accuracy: 0.5, label, file: file, line: line)
    XCTAssertEqual(frame(tall).maxY, frame(space).maxY, accuracy: 0.5, label, file: file, line: line)
    XCTAssertEqual(frame(tall).height, frame(closing).height + (frame(space).minY - frame(closing).maxY) + frame(space).height,
                   accuracy: 0.5, label, file: file, line: line)
    XCTAssertEqual(frame(slot).minX, frame(tall).minX, accuracy: 0.5, label, file: file, line: line)
    XCTAssertEqual(frame(slot).width, frame(tall).width, accuracy: 0.5, label, file: file, line: line)
    // 左列：符 在符号栏正下方、同宽，与底行同一排。
    XCTAssertEqual(frame(symbols).minX, frame(sidebar).minX, accuracy: 0.5, label, file: file, line: line)
    XCTAssertEqual(frame(symbols).width, frame(sidebar).width, accuracy: 0.5, label, file: file, line: line)
    XCTAssertEqual(frame(symbols).minY, frame(space).minY, accuracy: 0.5, label, file: file, line: line)
    XCTAssertGreaterThan(frame(symbols).minY, frame(sidebar).maxY, label, file: file, line: line)
    // 中间几格的左右边就是九宫格（笔画键）的左右边。
    let grid: CGRect
    if let strokes = descendants(controller.view).first(where: { $0 is StrokeKeypadView && shown($0) }) {
      grid = frame(strokes)
    } else {
      grid = frame(try button("nineKey7", in: controller)).union(frame(try button("nineKey9", in: controller)))
    }
    let row = try XCTUnwrap(space.superview as? UIStackView)
    let middleKeys = row.arrangedSubviews.filter { !$0.isHidden && $0 !== symbols && $0 !== slot && $0.bounds.width > 0.5 }
    let first = try XCTUnwrap(middleKeys.first), last = try XCTUnwrap(middleKeys.last)
    XCTAssertEqual(frame(first).minX, grid.minX, accuracy: 0.5, label, file: file, line: line)
    XCTAssertEqual(frame(last).maxX, grid.maxX, accuracy: 0.5, label, file: file, line: line)
    // 123、中/英、地球键与标准底行上的同一个键等宽，0（数字层是空格）与标准底行的 符 等宽（都是 1.05 份）。标准底行先扣掉自己的键距再按份额分，不扣键距时这几个键会宽出几 pt。
    let references: [(String, String)] = [
      ("layoutToggleButton", "layoutToggleButton"), ("bottomLanguageKey", "bottomLanguageKey"),
      ("inputModeSwitchButton", "inputModeSwitchButton"), (digits ? "spaceKey" : "nineKeyZero", "symbolPanelKey"),
    ]
    for (identifier, reference) in references {
      let key = try view(identifier, in: controller)
      guard shown(key) else { continue }
      let expected = try XCTUnwrap(standard[reference], "\(label) the standard row has no \(reference)", file: file, line: line)
      // 容差是一个像素（3x 屏上 1/3pt）：两边都按像素取整，stack view 把舍入余量分给哪个键不一定相同。不扣键距时差出约 3pt，远在容差之外。
      XCTAssertEqual(key.bounds.width, expected, accuracy: 0.34, "\(label) \(identifier)", file: file, line: line)
    }
    // 空格（数字层是 0）占剩下的，是中间最宽的一格。
    let fill = try view(digits ? "nineKeyZero" : "spaceKey", in: controller)
    XCTAssertTrue(shown(fill), label, file: file, line: line)
    XCTAssertEqual(middleKeys.map(\.bounds.width).max() ?? 0, fill.bounds.width, accuracy: 0.01, label, file: file, line: line)
  }

  /// 标准九键底行上量到的键宽：123、地球键、中/英 和 符，按无障碍标识记，没显示的键不记。右侧大回车的中列拿它们比，而不是照公式重算一遍。
  private func standardNineKeyWidths(_ controller: KeyboardViewController, _ label: String,
                                     file: StaticString = #filePath, line: UInt = #line) throws -> [String: CGFloat] {
    XCTAssertTrue(shown(try button("returnKey", in: controller)), "\(label) draws the standard row", file: file, line: line)
    XCTAssertFalse(shown(try button("tallReturnKey", in: controller)), label, file: file, line: line)
    var widths: [String: CGFloat] = [:]
    for identifier in ["layoutToggleButton", "inputModeSwitchButton", "bottomLanguageKey", "symbolPanelKey"] {
      let key = try view(identifier, in: controller)
      if shown(key) && key.bounds.width > 0.5 { widths[identifier] = key.bounds.width }
    }
    return widths
  }

  /// 同一个键盘当场换成 `style`：写进文档后重新出现，后台读回的文档在主队列上应用，等到 `ready` 成立后按请求的高度排好。
  private func restyle(_ controller: KeyboardViewController, _ style: TouchKeyLayoutStyle, _ label: String,
                       until ready: () throws -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
    XCTAssertTrue(write(style), label, file: file, line: line)
    controller.viewWillAppear(false)
    let deadline = Date().addingTimeInterval(15)
    while try !ready() && Date() < deadline {
      try await Task.sleep(for: .milliseconds(50))
    }
    try layoutAtRequestedHeight(controller)
    XCTAssertTrue(try ready(), "\(label) the new style is drawn on the same keyboard", file: file, line: line)
  }

  private func view(_ identifier: String, in controller: KeyboardViewController) throws -> UIView {
    try XCTUnwrap(descendants(controller.view).first { $0.accessibilityIdentifier == identifier },
                  "No view with accessibility identifier \(identifier).")
  }

  /// iPad 竖屏宽度的全宽键盘，按它请求的高度排好。
  private func tablet() -> KeyboardViewController {
    let controller = KeyboardViewController()
    controller.traitOverrides.userInterfaceIdiom = .pad
    controller.traitOverrides.horizontalSizeClass = .regular
    controller.loadViewIfNeeded()
    controller.view.frame = CGRect(x: 0, y: 0, width: 1032, height: KeyboardViewController.keyboardHeight(.tablet))
    controller.viewWillAppear(false)
    try? layoutAtRequestedHeight(controller)
    return controller
  }

  /// 打开「更多」面板，返回回车键底边与面板底边的距离。
  private func morePanelGap(_ controller: KeyboardViewController) throws -> CGFloat {
    let returnKey = try button("returnKey", in: controller)
    let keysBottom = returnKey.convert(returnKey.bounds, to: controller.view).maxY
    try button("moreShortcut", in: controller).sendActions(for: .primaryActionTriggered)
    controller.view.layoutIfNeeded()
    let panel = try XCTUnwrap(descendants(controller.view).first { $0.accessibilityIdentifier == "keyboardMorePicker" })
    return panel.convert(panel.bounds, to: controller.view).maxY - keysBottom
  }

  // MARK: - 与 Android、HarmonyOS 对齐

  /// 设置页按版本列组，与 Android、鸿蒙同一规则：26 键一组只看中文 26 键（全拼、双拼、五笔、粤拼），日文罗马字、韩文、越南文和藏文的 26 键不算；14/18 键看全拼、双拼、五笔；9 键看全拼、双拼、笔画。既没有中文 26 键也没有 14/18 键时不列顶部数字行开关。
  func testSettingsOfferingFollowsTheEditionsSchemes() {
    func offering(_ engineSchemes: Set<String>) -> TouchKeyLayoutOffering {
      TouchKeyLayoutOffering { engineSchemes.contains($0.engineScheme) }
    }
    func groups(_ offering: TouchKeyLayoutOffering) -> [Bool] {
      [offering.twentySixKey, offering.letterGrid, offering.nineKey, offering.numberRow]
    }
    XCTAssertEqual(groups(offering(["quanpin"])), [true, true, true, true])
    XCTAssertEqual(groups(offering(["shuangpin"])), [true, true, false, true])
    XCTAssertEqual(groups(offering(["wubi"])), [true, true, false, true])
    XCTAssertEqual(groups(offering(["cantonese"])), [true, false, false, true])
    XCTAssertEqual(groups(offering(["stroke"])), [false, false, true, false])
    XCTAssertEqual(groups(offering(["zhuyin"])), [false, false, false, false])
    for scheme in ["japanese", "korean", "vietnamese", "tibetan"] {
      XCTAssertEqual(groups(offering([scheme])), [false, false, false, false], scheme)
    }
    XCTAssertEqual(groups(offering(["japanese", "korean", "vietnamese", "tibetan", "stroke"])), [false, false, true, false])
    // 键盘页的「按键布局」入口只在至少有一组时显示。
    XCTAssertTrue(offering(["stroke"]).offersAnyGroup)
    XCTAssertTrue(offering(["cantonese"]).offersAnyGroup)
    XCTAssertFalse(offering(["zhuyin"]).offersAnyGroup)
    XCTAssertFalse(offering(["japanese", "korean", "vietnamese", "tibetan"]).offersAnyGroup)
    XCTAssertFalse(offering([]).offersAnyGroup)
    // 列进 26 键一组的入口正是键盘按 26 键样式画的那些：写中文或粤拼、不是九键 / 14 / 18 键 / 注音 / 笔画 / 手写。
    let twentySixKey = ChineseInputScheme.allCases.filter {
      ($0.writesChinese || $0.isCantonese) && !$0.isMandarinNineKey && !$0.isStroke && !$0.isZhuyin
        && ![.handwriting, .fourteenKey, .eighteenKey].contains($0)
    }
    XCTAssertEqual(Set(TouchKeyLayoutOffering.twentySixKeySchemes), Set(twentySixKey))
  }

  /// 设置页的入口副标题、各样式的说明和数字行开关的说明三端逐字相同，Android 和鸿蒙的设置页用同样的文字。说明只给有副作用的四个样式，其余样式页面不画说明这一行。
  func testSettingsTextsMatchTheOtherPlatforms() {
    XCTAssertEqual(TouchKeyLayoutOffering.entrySubtitle, "各类键盘的底行样式、键位和顶部数字行")
    XCTAssertEqual(TouchKeyLayoutOffering.numberRowSubtitle, "在 26 键、14 键和 18 键上方加一行 1 到 0；横屏时不显示。")
    XCTAssertEqual(TouchTwentySixKeyStyle.allCases.map(TouchKeyLayoutOffering.note),
                   [nil, nil, "符号键移到工具栏。", "长按 123 打开符号。", TouchKeyLayoutOffering.lokeyNote])
    XCTAssertEqual(TouchFourteenKeyStyle.allCases.map(TouchKeyLayoutOffering.note), [nil, nil, "长按 123 打开符号。"])
    XCTAssertEqual(TouchNineKeyStyle.allCases.map(TouchKeyLayoutOffering.note),
                   [nil, nil, nil, "回车竖占两行，符号键在左下角。", "5 等宽列，左下 ABC 与右下回车各占两行。"])
    // 页面按分段取当前样式的说明：换了分段说的是那一类选中的样式。
    let style = TouchKeyLayoutStyle(twentySixKey: .longSpace, fourteenKey: .standard, nineKey: .tallReturn)
    XCTAssertEqual(TouchKeyLayoutKind.twentySixKey.note(style), "符号键移到工具栏。")
    XCTAssertNil(TouchKeyLayoutKind.letterGrid.note(style))
    XCTAssertEqual(TouchKeyLayoutKind.nineKey.note(style), "回车竖占两行，符号键在左下角。")
    XCTAssertEqual(TouchKeyLayoutKind.twentySixKey.note(TouchKeyLayoutStyle()), TouchKeyLayoutOffering.lokeyNote)
    XCTAssertNil(TouchKeyLayoutKind.twentySixKey.note(TouchKeyLayoutStyle(twentySixKey: .standard)))
    XCTAssertEqual(TouchKeyLayoutKind.letterGrid.note(TouchKeyLayoutStyle(fourteenKey: .emoji)), "长按 123 打开符号。")
  }

  /// 「按键布局」页顶部的分段：按 26 键、14/18 键、9 键的顺序只列本版本提供的类型，分段名和 identifier 三端一致；只有一类时页面不画分段控件，一类都没有时没有分段。
  func testSettingsPageKindsFollowTheOffering() {
    func offering(_ engineSchemes: Set<String>) -> TouchKeyLayoutOffering {
      TouchKeyLayoutOffering { engineSchemes.contains($0.engineScheme) }
    }
    XCTAssertEqual(TouchKeyLayoutKind.allCases.map(\.title), ["26 键", "14/18 键", "9 键"])
    XCTAssertEqual(TouchKeyLayoutKind.allCases.map(\.identifier), ["keyLayoutKind_26", "keyLayoutKind_14", "keyLayoutKind_9"])
    XCTAssertEqual(offering(["quanpin"]).kinds, [.twentySixKey, .letterGrid, .nineKey])
    XCTAssertEqual(offering(["shuangpin"]).kinds, [.twentySixKey, .letterGrid])
    XCTAssertEqual(offering(["cantonese"]).kinds, [.twentySixKey])
    XCTAssertEqual(offering(["stroke"]).kinds, [.nineKey])
    XCTAssertEqual(offering(["zhuyin"]).kinds, [])
    XCTAssertNil(offering(["zhuyin"]).initialKind(current: .twentySixKey))
  }

  /// 分段默认停在用户当前在用的中文键盘那一类：全拼、双拼、五笔、粤拼的 26 键停在 26 键；全拼 14 键、18 键和选了 14/18 键布局的双拼、五笔停在 14/18 键；九键、九键双拼和笔画停在 9 键。判断不了（手写、注音、非中文 26 键）或本版本不列那一类时停在第一个。
  func testSettingsPageStartsOnTheCurrentKeyboard() {
    func kind(_ scheme: ChineseInputScheme, shuangpin: TouchShuangpinLayoutPreference.Layout = .twentySixKey,
              wubi: TouchWubiLayoutPreference.Layout = .twentySixKey) -> TouchKeyLayoutKind? {
      TouchKeyLayoutKind.of(scheme, shuangpinLayout: shuangpin, wubiLayout: wubi)
    }
    for scheme in [ChineseInputScheme.quanpin, .shuangpin, .ziranma, .microsoft, .shoudao, .wubi, .cantonese, .cantoneseShuangpin] {
      XCTAssertEqual(kind(scheme), .twentySixKey, scheme.rawValue)
    }
    for scheme in [ChineseInputScheme.fourteenKey, .eighteenKey] {
      XCTAssertEqual(kind(scheme), .letterGrid, scheme.rawValue)
    }
    XCTAssertEqual(kind(.shuangpin, shuangpin: .fourteenKey), .letterGrid)
    XCTAssertEqual(kind(.ziranma, shuangpin: .eighteenKey), .letterGrid)
    XCTAssertEqual(kind(.wubi, wubi: .fourteenKey), .letterGrid)
    // 双拼、五笔的字母键布局只管它们自己：全拼 26 键不因为双拼选了 14 键就算 14/18 键。
    XCTAssertEqual(kind(.quanpin, shuangpin: .fourteenKey, wubi: .fourteenKey), .twentySixKey)
    for scheme in [ChineseInputScheme.nineKey, .nineKeyShuangpin, .stroke] {
      XCTAssertEqual(kind(scheme), .nineKey, scheme.rawValue)
    }
    for scheme in [ChineseInputScheme.handwriting, .zhuyin, .japanese, .japaneseNineKey, .korean, .vietnamese, .tibetan] {
      XCTAssertNil(kind(scheme), scheme.rawValue)
    }
    let everything = TouchKeyLayoutOffering { _ in true }
    XCTAssertEqual(everything.initialKind(current: .nineKey), .nineKey)
    XCTAssertEqual(everything.initialKind(current: .letterGrid), .letterGrid)
    XCTAssertEqual(everything.initialKind(current: nil), .twentySixKey, "a keyboard the page cannot place starts on the first kind")
    let strokeOnly = TouchKeyLayoutOffering { $0.engineScheme == "stroke" }
    XCTAssertEqual(strokeOnly.initialKind(current: .twentySixKey), .nineKey, "a kind the edition does not list falls back to the first one listed")
  }

  /// 预览里高亮的键按底行表的键位认：标准样式不高亮，其余样式高亮它与标准不同的那几个键，而且这些键都在这个样式的底行里。
  func testSettingsPreviewHighlightsWhatTheStyleChanges() {
    typealias Slots = Set<Slot>
    XCTAssertEqual(TouchTwentySixKeyStyle.allCases.map(TouchKeyLayoutOffering.highlightedSlots),
                   [[], [.comma, .period], [.space], [.emoji], [.space, .returnKey]] as [Slots])
    XCTAssertEqual(TouchFourteenKeyStyle.allCases.map(TouchKeyLayoutOffering.highlightedSlots), [[], [.space], [.emoji]] as [Slots])
    XCTAssertEqual(TouchNineKeyStyle.allCases.map(TouchKeyLayoutOffering.highlightedSlots),
                   [[], [.comma, .period], [.emoji], [.returnKey], [.returnKey]] as [Slots])
    let styles = TouchTwentySixKeyStyle.allCases.flatMap { twentySix in
      TouchFourteenKeyStyle.allCases.flatMap { fourteen in
        TouchNineKeyStyle.allCases.map { TouchKeyLayoutStyle(twentySixKey: twentySix, fourteenKey: fourteen, nineKey: $0) }
      }
    }
    for style in styles {
      for kind in TouchKeyLayoutKind.allCases {
        let label = "\(kind.rawValue) \(style)"
        let row = Set(kind.bottomRow(style).map(\.slot))
        XCTAssertTrue(kind.highlightedSlots(style).isSubset(of: row), label)
      }
    }
    // 预览的底行就是键盘用的那张表，隐藏中/英键时与键盘一样把它的份额并进空格。
    let style = TouchKeyLayoutStyle(twentySixKey: .emoji, fourteenKey: .longSpace, nineKey: .tallReturn)
    XCTAssertEqual(TouchKeyLayoutKind.twentySixKey.bottomRow(style), TouchBottomRowLayout.twentySixKey(.emoji, globe: false))
    XCTAssertEqual(TouchKeyLayoutKind.letterGrid.bottomRow(style), TouchBottomRowLayout.letterGrid(.longSpace, globe: false))
    XCTAssertEqual(TouchKeyLayoutKind.nineKey.bottomRow(style), TouchBottomRowLayout.nineKey(.tallReturn, globe: false))
    XCTAssertEqual(TouchKeyLayoutKind.twentySixKey.bottomRow(style, language: false),
                   TouchBottomRowLayout.twentySixKey(.emoji, globe: false, language: false))
  }

  /// 打开「符」与「123」互换后，26 键分段的预览底行照键盘把 符 排到 123 左边，并在样式高亮之外再高亮 符 和 123；长空格和表情键样式没有 符，底行和高亮都不变；14/18 键和 9 键不受这个开关影响。
  func testSettingsPreviewFollowsSymbolFirst() {
    for style in TouchTwentySixKeyStyle.allCases {
      let off = TouchKeyLayoutStyle(twentySixKey: style)
      let on = TouchKeyLayoutStyle(twentySixKey: style, symbolFirst: true)
      let label = style.rawValue
      let standardRow = TouchBottomRowLayout.twentySixKey(style, globe: false)
      XCTAssertEqual(TouchKeyLayoutKind.twentySixKey.bottomRow(off), standardRow, label)
      XCTAssertEqual(TouchKeyLayoutKind.twentySixKey.bottomRow(on), TouchBottomRowLayout.symbolFirst(standardRow), label)
      XCTAssertEqual(TouchKeyLayoutKind.twentySixKey.bottomRow(on, language: false),
                     TouchBottomRowLayout.symbolFirst(TouchBottomRowLayout.twentySixKey(style, globe: false, language: false)), label)
      XCTAssertEqual(TouchKeyLayoutKind.twentySixKey.highlightedSlots(off), TouchKeyLayoutOffering.highlightedSlots(style), label)
      let slots = TouchKeyLayoutKind.twentySixKey.bottomRow(on).map(\.slot)
      if standardRow.contains(where: { $0.slot == .symbols }) {
        XCTAssertEqual(Array(slots.prefix(2)), [.symbols, .layer], label)
        XCTAssertEqual(TouchKeyLayoutKind.twentySixKey.highlightedSlots(on),
                       TouchKeyLayoutOffering.highlightedSlots(style).union([.symbols, .layer]), label)
      } else {
        XCTAssertEqual(slots, standardRow.map(\.slot), label)
        XCTAssertEqual(TouchKeyLayoutKind.twentySixKey.highlightedSlots(on), TouchKeyLayoutOffering.highlightedSlots(style), label)
      }
      XCTAssertTrue(TouchKeyLayoutKind.twentySixKey.highlightedSlots(on).isSubset(of: Set(slots)), label)
    }
    XCTAssertEqual(TouchKeyLayoutKind.twentySixKey.bottomRow(TouchKeyLayoutStyle(twentySixKey: .standard, symbolFirst: true)).map(\.slot),
                   [.layer, .space, .comma, .language, .returnKey])
    XCTAssertEqual(TouchKeyLayoutKind.twentySixKey.bottomRow(TouchKeyLayoutStyle(symbolFirst: true)).map(\.slot),
                   [.layer, .language, .space, .returnKey])
    XCTAssertEqual(TouchKeyLayoutKind.twentySixKey.bottomRow(TouchKeyLayoutStyle(twentySixKey: .commaPeriod, symbolFirst: true)).map(\.slot),
                   [.symbols, .layer, .comma, .space, .period, .language, .returnKey])
    let swapped = TouchKeyLayoutStyle(fourteenKey: .emoji, nineKey: .commaPeriod, symbolFirst: true)
    let plain = TouchKeyLayoutStyle(fourteenKey: .emoji, nineKey: .commaPeriod)
    for kind in [TouchKeyLayoutKind.letterGrid, .nineKey] {
      XCTAssertEqual(kind.bottomRow(swapped), kind.bottomRow(plain), kind.rawValue)
      XCTAssertEqual(kind.highlightedSlots(swapped), kind.highlightedSlots(plain), kind.rawValue)
    }
  }

  /// 数字行开着时 26 键和 14/18 键的预览顶上画一排 1 到 0，9 键的预览不画；关着时三类都不画。
  func testSettingsPreviewDrawsTheNumberRowOnLetterKeyboardsOnly() {
    let on = TouchKeyLayoutStyle(numberRow: true)
    XCTAssertEqual(TouchKeyLayoutKind.allCases.map { $0.drawsNumberRow(on) }, [true, true, false])
    XCTAssertEqual(TouchKeyLayoutKind.allCases.map { $0.drawsNumberRow(TouchKeyLayoutStyle()) }, [false, false, false])
    XCTAssertEqual(TypingKeyHeatmap.numberRow.map(\.face), "1234567890".map(String.init))
    // 预览的 26 键字母行与热力图同一张表：数字行开着时热力图就是数字行加这三排再加底行。
    XCTAssertEqual(TypingKeyHeatmap.letterRows(for: on),
                   [TypingKeyHeatmap.numberRow] + TypingKeyHeatmap.twentySixKeyLetterRows + [TypingKeyHeatmap.letterRows(for: on).last!])
    XCTAssertEqual(TypingKeyHeatmap.twentySixKeyLetterRows.map { $0.map(\.face).joined() },
                   ["qwertyuiop", "asdfghjkl", "⇧zxcvbnm删除"])
  }

  // MARK: - 整块键盘预览（键盘页、皮肤页）

  /// 键盘页和皮肤各页的整块预览（`KeyboardSkinPreview`）按用户的样式画字母层底行，键序和份额与键盘同一张表。标准样式采用与原生一致的 `123 | 空格 | ， | 中 | 换行`（无 `符`）。
  func testSkinPreviewBottomRowFollowsEachStyle() {
    func slots(nineKey: Bool = false, letterGrid: Bool = false, _ style: TouchKeyLayoutStyle) -> [Slot] {
      KeyboardPreviewLetterLayer(nineKey: nineKey, letterGrid: letterGrid, style: style, language: true).bottomRow.map(\.slot)
    }
    let twentySix: [TouchTwentySixKeyStyle: [Slot]] = [
      .standard: [.layer, .space, .comma, .language, .returnKey],
      .commaPeriod: [.layer, .symbols, .comma, .space, .period, .language, .returnKey],
      .longSpace: [.layer, .comma, .space, .language, .returnKey],
      .emoji: [.layer, .emoji, .space, .comma, .language, .returnKey],
      .lokey: [.layer, .language, .space, .returnKey],
    ]
    for style in TouchTwentySixKeyStyle.allCases {
      let keyLayout = TouchKeyLayoutStyle(twentySixKey: style)
      let layer = KeyboardPreviewLetterLayer(nineKey: false, letterGrid: false, style: keyLayout, language: true)
      XCTAssertEqual(layer.kind, .twentySixKey, style.rawValue)
      XCTAssertEqual(layer.bottomRow.map(\.slot), twentySix[style], style.rawValue)
      XCTAssertEqual(layer.bottomRow, TouchBottomRowLayout.twentySixKey(style, globe: false), style.rawValue)
      XCTAssertFalse(layer.tallReturn, style.rawValue)
    }
    let letterGrid: [TouchFourteenKeyStyle: [Slot]] = [
      .standard: [.layer, .comma, .space, .period, .language, .returnKey],
      .longSpace: [.layer, .comma, .space, .language, .returnKey],
      .emoji: [.layer, .emoji, .space, .comma, .language, .returnKey],
    ]
    for style in TouchFourteenKeyStyle.allCases {
      let keyLayout = TouchKeyLayoutStyle(fourteenKey: style)
      let layer = KeyboardPreviewLetterLayer(nineKey: false, letterGrid: true, style: keyLayout, language: true)
      XCTAssertEqual(layer.kind, .letterGrid, style.rawValue)
      XCTAssertEqual(layer.bottomRow.map(\.slot), letterGrid[style], style.rawValue)
      XCTAssertEqual(layer.bottomRow, TouchBottomRowLayout.letterGrid(style, globe: false), style.rawValue)
    }
    let nine: [TouchNineKeyStyle: [Slot]] = [
      .standard: [.symbols, .layer, .space, .language, .returnKey],
      .commaPeriod: [.symbols, .layer, .comma, .space, .period, .language, .returnKey],
      .emoji: [.symbols, .layer, .emoji, .space, .language, .returnKey],
      .tallReturn: [.symbols, .layer, .space, .language, .returnKey],
      .iosNative: [.symbols, .layer, .space, .language, .returnKey],
    ]
    for style in TouchNineKeyStyle.allCases {
      let keyLayout = TouchKeyLayoutStyle(nineKey: style)
      // 九键优先于字母格：两个都传时画九键。
      let layer = KeyboardPreviewLetterLayer(nineKey: true, letterGrid: true, style: keyLayout, language: true)
      XCTAssertEqual(layer.kind, .nineKey, style.rawValue)
      XCTAssertEqual(layer.bottomRow.map(\.slot), nine[style], style.rawValue)
      XCTAssertEqual(layer.bottomRow, TouchBottomRowLayout.nineKey(style, globe: false), style.rawValue)
      XCTAssertEqual(layer.tallReturn, style == .tallReturn, style.rawValue)
      XCTAssertEqual(layer.nineKeySidebar, style == .tallReturn ? ["，", "。", "？", "！"] : ["，", "。", "？"], style.rawValue)
      XCTAssertEqual(layer.nineKeyControls, style == .tallReturn ? ["⌫", "分词"] : ["⌫", "分词", "！"], style.rawValue)
      // 换了字母层的表时，皮肤页这些预览与「按键布局」页一样画那张表的一屏，右侧大回车也不再接 ！。
      let custom = TouchKeyLayoutStyle(nineKey: style, nineKeySidebar: ["@", "#", "~", "%"])
      XCTAssertEqual(KeyboardPreviewLetterLayer(nineKey: true, letterGrid: false, style: custom, language: true).nineKeySidebar,
                     ["@", "#", "~"], style.rawValue)
    }
    // 每一类只读自己那一项样式：别的两类换了样式，底行不变。
    let mixed = TouchKeyLayoutStyle(twentySixKey: .emoji, fourteenKey: .longSpace, nineKey: .tallReturn)
    XCTAssertEqual(slots(mixed), twentySix[.emoji])
    XCTAssertEqual(slots(letterGrid: true, mixed), letterGrid[.longSpace])
    XCTAssertEqual(slots(nineKey: true, mixed), nine[.tallReturn])
    // 右侧大回车的中间几格合起来与九宫格同宽，两端 符 和回车各占一个侧列，与键盘的外框相同。
    let tall = KeyboardPreviewLetterLayer(nineKey: true, letterGrid: false, style: TouchKeyLayoutStyle(nineKey: .tallReturn), language: true)
    let side = TouchBottomRowLayout.nineKeySideWeight(globe: false)
    XCTAssertEqual(tall.bottomRow.first?.weight ?? 0, side, accuracy: 0.0001)
    XCTAssertEqual(tall.bottomRow.last?.weight ?? 0, side, accuracy: 0.0001)
    XCTAssertEqual(tall.bottomRow.reduce(0) { $0 + $1.weight }, TouchBottomRowLayout.nineKeyRowWeight(globe: false), accuracy: 0.0001)
  }

  /// 预览照键盘认「符」与「123」互换和「隐藏中/英键」：互换只动 26 键里带 符 的样式，隐藏中/英时它的份额并进空格；九键双拼的 0 跟在空格后面。
  func testSkinPreviewBottomRowFollowsSymbolFirstAndHiddenLanguage() {
    for style in TouchTwentySixKeyStyle.allCases {
      let on = KeyboardPreviewLetterLayer(nineKey: false, letterGrid: false,
                                          style: TouchKeyLayoutStyle(twentySixKey: style, symbolFirst: true), language: true)
      XCTAssertEqual(on.bottomRow, TouchBottomRowLayout.symbolFirst(TouchBottomRowLayout.twentySixKey(style, globe: false)), style.rawValue)
    }
    let standard = KeyboardPreviewLetterLayer(nineKey: false, letterGrid: false, style: TouchKeyLayoutStyle(twentySixKey: .standard, symbolFirst: true), language: true)
    XCTAssertEqual(standard.bottomRow.map(\.slot), [.layer, .space, .comma, .language, .returnKey])
    let lokey = KeyboardPreviewLetterLayer(nineKey: false, letterGrid: false, style: TouchKeyLayoutStyle(twentySixKey: .lokey, symbolFirst: true), language: true)
    XCTAssertEqual(lokey.bottomRow.map(\.slot), [.layer, .language, .space, .returnKey])
    let swapped = KeyboardPreviewLetterLayer(nineKey: false, letterGrid: false,
                                             style: TouchKeyLayoutStyle(twentySixKey: .commaPeriod, symbolFirst: true), language: true)
    XCTAssertEqual(swapped.bottomRow.map(\.slot), [.symbols, .layer, .comma, .space, .period, .language, .returnKey])
    let longSpace = KeyboardPreviewLetterLayer(nineKey: false, letterGrid: false,
                                               style: TouchKeyLayoutStyle(twentySixKey: .longSpace, symbolFirst: true), language: true)
    XCTAssertEqual(longSpace.bottomRow.map(\.slot), [.layer, .comma, .space, .language, .returnKey])
    for (nineKey, letterGrid) in [(false, true), (true, false)] {
      let plain = KeyboardPreviewLetterLayer(nineKey: nineKey, letterGrid: letterGrid, style: TouchKeyLayoutStyle(), language: true)
      let on = KeyboardPreviewLetterLayer(nineKey: nineKey, letterGrid: letterGrid, style: TouchKeyLayoutStyle(symbolFirst: true), language: true)
      XCTAssertEqual(on.bottomRow, plain.bottomRow, "\(plain.kind)")
    }

    for (nineKey, letterGrid) in [(false, false), (false, true), (true, false)] {
      let style = TouchKeyLayoutStyle(twentySixKey: .commaPeriod, fourteenKey: .emoji, nineKey: .tallReturn)
      let shown = KeyboardPreviewLetterLayer(nineKey: nineKey, letterGrid: letterGrid, style: style, language: true)
      let hidden = KeyboardPreviewLetterLayer(nineKey: nineKey, letterGrid: letterGrid, style: style, language: false)
      let label = "\(shown.kind)"
      XCTAssertEqual(hidden.bottomRow.map(\.slot), shown.bottomRow.map(\.slot).filter { $0 != .language }, label)
      XCTAssertEqual(hidden.bottomRow.reduce(0) { $0 + $1.weight }, shown.bottomRow.reduce(0) { $0 + $1.weight }, accuracy: 0.0001, label)
      let space = { (layer: KeyboardPreviewLetterLayer) in layer.bottomRow.first { $0.slot == .space }?.weight ?? 0 }
      let expectedDelta = nineKey ? TouchBottomRowLayout.nineKeyLanguageWeight : TouchBottomRowLayout.languageWeight
      XCTAssertEqual(space(hidden), space(shown) + expectedDelta, accuracy: 0.0001, label)
    }

    let zero = KeyboardPreviewLetterLayer(nineKey: true, letterGrid: false, style: TouchKeyLayoutStyle(nineKey: .standard), language: true, nineKeyZero: true)
    XCTAssertEqual(zero.bottomRow, TouchBottomRowLayout.nineKey(.standard, globe: false, zero: true))
    XCTAssertEqual(zero.bottomRow.map(\.slot), [.symbols, .layer, .space, .zero, .language, .returnKey])
    // 26 键和 14/18 键没有 0，传了也不画。
    let letters = KeyboardPreviewLetterLayer(nineKey: false, letterGrid: false, style: TouchKeyLayoutStyle(), language: true, nineKeyZero: true)
    XCTAssertFalse(letters.bottomRow.contains { $0.slot == .zero })
  }

  /// 「中/英键放在空格左边」（#10228）：键盘页和皮肤页的整块预览与键盘排同一行，三类都在最后一步把中/英挪到空格左边，九键双拼的 0 跟着空格一起右移；隐藏了中/英键时不变；换了左列的表时底行照样排。
  func testSkinPreviewBottomRowFollowsLanguageKeySide() {
    for (nineKey, letterGrid) in [(false, false), (false, true), (true, false)] {
      for style in [TouchKeyLayoutStyle(twentySixKey: .standard), TouchKeyLayoutStyle(twentySixKey: .commaPeriod, fourteenKey: .emoji, nineKey: .tallReturn)] {
        var left = style
        left.languageKeySide = .left
        let right = KeyboardPreviewLetterLayer(nineKey: nineKey, letterGrid: letterGrid, style: style, language: true)
        let moved = KeyboardPreviewLetterLayer(nineKey: nineKey, letterGrid: letterGrid, style: left, language: true)
        XCTAssertEqual(moved.bottomRow, TouchBottomRowLayout.languageBeforeSpace(right.bottomRow), "\(right.kind)")
        XCTAssertNotEqual(moved.bottomRow, right.bottomRow, "\(right.kind)")
        let hidden = KeyboardPreviewLetterLayer(nineKey: nineKey, letterGrid: letterGrid, style: left, language: false)
        XCTAssertEqual(hidden.bottomRow,
                       KeyboardPreviewLetterLayer(nineKey: nineKey, letterGrid: letterGrid, style: style, language: false).bottomRow,
                       "\(right.kind)")
      }
    }
    let left = TouchKeyLayoutStyle(twentySixKey: .standard, languageKeySide: .left)
    XCTAssertEqual(KeyboardPreviewLetterLayer(nineKey: false, letterGrid: false, style: left, language: true).bottomRow.map(\.slot),
                   [.layer, .language, .space, .comma, .returnKey])
    // iOS 原生（lokey）26 键默认已将中/英放在空格左边，languageKeySide 偏好保持原底行不变。
    let lokeyLeft = TouchKeyLayoutStyle(twentySixKey: .lokey, languageKeySide: .left)
    XCTAssertEqual(KeyboardPreviewLetterLayer(nineKey: false, letterGrid: false, style: lokeyLeft, language: true).bottomRow.map(\.slot),
                   [.layer, .language, .space, .returnKey])
    let zero = KeyboardPreviewLetterLayer(nineKey: true, letterGrid: false, style: left, language: true, nineKeyZero: true)
    XCTAssertEqual(zero.bottomRow.map(\.slot), [.symbols, .layer, .language, .space, .zero, .returnKey])
    let custom = TouchKeyLayoutStyle(nineKeySidebar: ["@", "#", "~"], languageKeySide: .left)
    let sidebar = KeyboardPreviewLetterLayer(nineKey: true, letterGrid: false, style: custom, language: true)
    XCTAssertEqual(sidebar.nineKeySidebar, ["@", "#", "~"])
    XCTAssertEqual(sidebar.bottomRow.map(\.slot), [.symbols, .layer, .language, .space, .returnKey])
  }

  /// 数字行开着时 26 键和 14/18 键的整块预览顶上画 1 到 0，九键不画；关着时都不画。
  func testSkinPreviewDrawsTheNumberRowOnLetterKeyboardsOnly() {
    for numberRow in [false, true] {
      let style = TouchKeyLayoutStyle(numberRow: numberRow)
      let drawn = [(false, false), (false, true), (true, false)].map { nineKey, letterGrid in
        KeyboardPreviewLetterLayer(nineKey: nineKey, letterGrid: letterGrid, style: style, language: true).numberRow
      }
      XCTAssertEqual(drawn, [numberRow, numberRow, false], "\(numberRow)")
    }
  }

  /// 「键盘」页和皮肤页的预览画用户正在用的那一类键盘（`KeyboardPreviewFace`），与 `TouchKeyLayoutKind.of`、Android `previewKind` 和鸿蒙相同：笔画和拼音九键、九键双拼一样画九宫格外框、读九键样式。以前 iOS 的「键盘」页给笔画画 26 键标准底行，皮肤页不论什么键盘都画 26 键。
  func testPreviewFaceFollowsTheCurrentKeyboardKind() {
    let layouts = TouchShuangpinLayoutPreference.Layout.allCases.flatMap { shuangpin in
      TouchWubiLayoutPreference.Layout.allCases.map { (shuangpin, $0) }
    }
    for scheme in ChineseInputScheme.allCases {
      for (shuangpin, wubi) in layouts {
        let face = KeyboardPreviewFace(scheme, shuangpinLayout: shuangpin, wubiLayout: wubi)
        let kind = TouchKeyLayoutKind.of(scheme, shuangpinLayout: shuangpin, wubiLayout: wubi)
        let label = "\(scheme) \(shuangpin) \(wubi)"
        let layer = KeyboardPreviewLetterLayer(nineKey: face.nineKey, letterGrid: face.letterGrid != nil,
                                               style: TouchKeyLayoutStyle(), language: true)
        // 不读样式的方案（手写、注音、日文、韩文等）画 26 键。
        XCTAssertEqual(layer.kind, kind ?? .twentySixKey, label)
        XCTAssertEqual(face.styled, kind != nil, label)
        XCTAssertEqual(face.letterGrid, LetterKeyGrid.of(scheme, shuangpinLayout: shuangpin, wubiLayout: wubi), label)
        XCTAssertEqual(face.nineKeyZero, scheme == .nineKeyShuangpin, label)
      }
    }

    // 九键一族都画九宫格外框；选了右侧大回车时笔画同样画竖跨两行的回车，与键盘的 `nineKeyFrame`、`tallReturn` 一致。
    for scheme in [ChineseInputScheme.nineKey, .nineKeyShuangpin, .stroke] {
      let face = KeyboardPreviewFace(scheme, shuangpinLayout: .twentySixKey, wubiLayout: .twentySixKey)
      XCTAssertTrue(face.nineKey, "\(scheme)")
      XCTAssertTrue(face.styled, "\(scheme)")
      let tall = KeyboardPreviewLetterLayer(nineKey: face.nineKey, letterGrid: face.letterGrid != nil,
                                            style: TouchKeyLayoutStyle(nineKey: .tallReturn), language: true, nineKeyZero: face.nineKeyZero)
      XCTAssertEqual(tall.kind, .nineKey, "\(scheme)")
      XCTAssertTrue(tall.tallReturn, "\(scheme)")
      XCTAssertEqual(tall.nineKeyControls, ["⌫", "分词"], "\(scheme)")
    }

    // 14/18 键画各自的字母格。第三排左端拼音和五笔一样画空闲时的「符」，`KeyboardPreviewFace` 因此不再区分两者。
    let quanpinEighteen = KeyboardPreviewFace(.eighteenKey, shuangpinLayout: .twentySixKey, wubiLayout: .twentySixKey)
    XCTAssertEqual(quanpinEighteen.letterGrid, .eighteenKey)
    XCTAssertEqual(KeyboardPreviewFace(.shuangpin, shuangpinLayout: .fourteenKey, wubiLayout: .twentySixKey).letterGrid, .fourteenKey)
    let wubiFourteen = KeyboardPreviewFace(.wubi, shuangpinLayout: .eighteenKey, wubiLayout: .fourteenKey)
    XCTAssertEqual(wubiFourteen.letterGrid, .fourteenKey)
    XCTAssertFalse(wubiFourteen.nineKey)
  }

  /// 皮肤页从共享文档读方案和双拼、五笔布局（`KeyboardPreviewFace(in:)`），文档里选的是笔画时缩略图画九宫格外框，选双拼 18 键时画 18 键字母格。
  func testPreviewFaceReadsTheSharedDocument() {
    let stroke: [String: Any] = ["touch_keyboard_schemes": ["selected": "stroke", "enabled": ["quanpin", "stroke"]]]
    XCTAssertEqual(KeyboardPreviewFace(in: stroke), KeyboardPreviewFace(.stroke, shuangpinLayout: .twentySixKey, wubiLayout: .twentySixKey))
    XCTAssertTrue(KeyboardPreviewFace(in: stroke).nineKey)
    let eighteen: [String: Any] = [
      "touch_keyboard_schemes": ["selected": "xiaohe", "enabled": ["quanpin", "xiaohe"]],
      TouchShuangpinLayoutPreference.documentKey: TouchShuangpinLayoutPreference.Layout.eighteenKey.rawValue,
    ]
    XCTAssertEqual(KeyboardPreviewFace(in: eighteen).letterGrid, .eighteenKey)
    XCTAssertFalse(KeyboardPreviewFace(in: eighteen).nineKey)
  }

  /// 26 键样式只作用于中文方案：日文罗马字、韩文、越南文和藏文的 26 键保留各自原有的带 符 底行，长空格也不把 符 挪到工具栏。测试宿主没带某种语言的资源、选不上时跳过它。
  func testTwentySixKeyStylesApplyToChineseSchemesOnly() throws {
    XCTAssertTrue(write(TouchKeyLayoutStyle(twentySixKey: .longSpace)))
    for scheme in [ChineseInputScheme.japanese, .korean, .vietnamese, .tibetan] {
      select(scheme)
      guard InputSchemePreference.scheme == scheme else { continue }
      let controller = keyboard()
      let globe: [Slot] = controller.needsInputModeSwitchKey ? [.globe] : []
      XCTAssertEqual(visibleBottomRow(controller).map(\.slot),
                     [.layer] + globe + [.symbols, .space, .comma, .language, .returnKey], scheme.rawValue)
      XCTAssertFalse(descendants(controller.view).contains { $0.accessibilityIdentifier == "symbolsShortcut" }, scheme.rawValue)
      controller.viewDidDisappear(false)
    }
    select(.quanpin)
    let controller = keyboard()
    XCTAssertEqual(visibleBottomRow(controller).map(\.slot),
                   TouchBottomRowLayout.twentySixKey(.longSpace, globe: controller.needsInputModeSwitchKey).map(\.slot))
    controller.viewDidDisappear(false)
  }

  /// 「长空格」的字母层底行没有句号键，逗号与 Android、HarmonyOS 一样上滑或下滑输入句号：14 键和 18 键的逗号长按仍打开常用标点；26 键自定义了常用标点时滑动照样输入句号，长按打开那份菜单。别的样式的逗号不接滑动。
  func testLongSpaceCommaSwipesEitherWayForTheFullStop() throws {
    for scheme in [ChineseInputScheme.fourteenKey, .eighteenKey] {
      select(scheme)
      for style in TouchFourteenKeyStyle.allCases {
        XCTAssertTrue(write(TouchKeyLayoutStyle(fourteenKey: style)))
        let controller = keyboard()
        let label = "\(scheme.rawValue) \(style.rawValue)"
        let comma = try XCTUnwrap(try button("quickPunctuationKey", in: controller) as? KeyboardKeyButton)
        XCTAssertNil(comma.menu, "long-press uses KeyActionCalloutView instead of UIMenu: \(label)")
        if style == .longSpace {
          XCTAssertEqual(comma.cornerHint, "。", label)
          XCTAssertNotNil(comma.onCornerHint, label)
          XCTAssertTrue(comma.swipesCornerHint, label)
          XCTAssertTrue(comma.cornerHintSwipesEitherWay, label)
          XCTAssertFalse(comma.holdsCornerHint, "a long press is left to the menu: \(label)")
        } else {
          XCTAssertNil(comma.cornerHint, label)
          XCTAssertFalse(comma.swipesCornerHint, label)
        }
        controller.viewDidDisappear(false)
      }
    }
    let previous = MetasequoiaInputSessionBridge.loadSharedPreferences()?["touch_quick_punctuation_symbols"]
    let storedSymbols = KeyboardLayoutPreference.defaults.object(forKey: KeyboardLayoutPreference.quickPunctuationSymbolsKey)
    defer {
      _ = MetasequoiaInputSessionBridge.updateSharedPreferences { $0["touch_quick_punctuation_symbols"] = previous }
      KeyboardLayoutPreference.defaults.set(storedSymbols, forKey: KeyboardLayoutPreference.quickPunctuationSymbolsKey)
    }
    XCTAssertTrue(KeyboardLayoutPreference.saveQuickPunctuationSymbols(["☆", "=", "！"]))
    select(.quanpin)
    XCTAssertTrue(write(TouchKeyLayoutStyle(twentySixKey: .longSpace)))
    let controller = keyboard()
    let comma = try XCTUnwrap(try button("quickPunctuationKey", in: controller) as? KeyboardKeyButton)
    XCTAssertEqual(comma.configuration?.title, "☆")
    XCTAssertNil(comma.menu, "长按常用标点已迁移为 KeyActionCalloutView，不再挂载系统菜单")
    XCTAssertEqual(KeyHoldCalloutPolicy.quickPunctuationOptions(symbols: KeyboardLayoutPreference.quickPunctuationSymbols), ["☆", "=", "！"])
    XCTAssertEqual(comma.cornerHint, "。")
    XCTAssertNotNil(comma.onCornerHint)
    XCTAssertTrue(comma.swipesCornerHint, "the custom list keeps the swipe for the full stop")
    XCTAssertTrue(comma.cornerHintSwipesEitherWay, "upward or downward")
    XCTAssertFalse(comma.holdsCornerHint, "a long press opens the custom menu")
    controller.viewDidDisappear(false)
  }

  /// 长空格逗号的滑动判定（`SwipeHintPolicy.swipedEitherWay`），与 Android #10087 的 `ImeBottomRow.bindCommaSwipe` 相同：上滑、下滑都算，门槛是字母键滑动输入符号的 14 pt（严格大于），纵向要大于横向；点按时手指带一下不到门槛不算；按满长按时长还没滑出去的触摸归长按，之后再挪手指不起滑动。
  func testLongSpaceCommaSwipePolicy() {
    let down = CGPoint(x: 40, y: 100)
    let hold = KeyboardKeyButton.cornerHintHoldDelay
    let threshold = SwipeHintPolicy.threshold
    func swiped(dx: CGFloat = 0, dy: CGFloat, after elapsed: TimeInterval = 0.1) -> Bool {
      SwipeHintPolicy.swipedEitherWay(down: down, current: CGPoint(x: down.x + dx, y: down.y + dy), elapsed: elapsed, holdDelay: hold)
    }
    XCTAssertEqual(threshold, 14, "the same threshold as the letter-key swipe symbols")
    XCTAssertTrue(swiped(dy: threshold + 0.5), "a downward swipe")
    XCTAssertTrue(swiped(dy: -(threshold + 0.5)), "an upward swipe, the letter keys' default direction")
    XCTAssertFalse(swiped(dy: threshold), "exactly on the threshold is still a tap")
    XCTAssertFalse(swiped(dy: -threshold), "upward too")
    XCTAssertFalse(swiped(dx: 2, dy: -8), "tap drift below the threshold does not type the full stop")
    XCTAssertFalse(swiped(dx: 30, dy: 20), "a mostly sideways move is not a swipe")
    XCTAssertFalse(swiped(dx: -30, dy: -20), "nor to the other side")
    XCTAssertTrue(swiped(dy: -20, after: hold - 0.01), "a swipe just before the long-press delay still counts")
    XCTAssertFalse(swiped(dy: -20, after: hold), "once the long-press delay has passed the touch belongs to the long press")
    XCTAssertFalse(swiped(dy: 20, after: hold + 1), "in either direction")
  }

  /// 只收数字的输入框（`numberPad` / `decimalPad` / `asciiCapableNumberPad` / `phonePad`）自动打开 `4×3` 数字键盘；
  /// 手动切回字母层时三类改排底行的样式仍退回标准底行，顶部数字行照画；回到普通输入框时原样式回来。
  func testPasswordAndDigitFieldsKeepTheStandardRows() throws {
    XCTAssertTrue(KeyboardViewController.keepsStandardBottomRows(keyboardType: .default, secure: true, contentType: nil))
    for type in [UIKeyboardType.numberPad, .decimalPad, .asciiCapableNumberPad, .phonePad] {
      XCTAssertTrue(KeyboardViewController.keepsStandardBottomRows(keyboardType: type, secure: nil, contentType: nil), "\(type.rawValue)")
    }
    for contentType in [UITextContentType.password, .newPassword] {
      XCTAssertTrue(KeyboardViewController.keepsStandardBottomRows(keyboardType: .default, secure: false, contentType: contentType))
    }
    for type in [UIKeyboardType.default, .numbersAndPunctuation, .emailAddress, .URL, .namePhonePad, .twitter, .webSearch] {
      XCTAssertFalse(KeyboardViewController.keepsStandardBottomRows(keyboardType: type, secure: false, contentType: nil), "\(type.rawValue)")
    }
    XCTAssertFalse(KeyboardViewController.keepsStandardBottomRows(keyboardType: .default, secure: nil, contentType: .username))

    XCTAssertTrue(write(TouchKeyLayoutStyle(twentySixKey: .longSpace, nineKey: .tallReturn, numberRow: true)))
    select(.quanpin)
    var controller = keyboard()
    controller.applyInputContext(keyboardType: .default, documentIdentifier: UUID())
    try layoutAtRequestedHeight(controller)
    let globe = controller.needsInputModeSwitchKey
    XCTAssertEqual(visibleBottomRow(controller).map(\.slot), TouchBottomRowLayout.twentySixKey(.longSpace, globe: globe).map(\.slot))
    let numberDoc = UUID()
    controller.applyInputContext(keyboardType: .numberPad, documentIdentifier: numberDoc)
    try layoutAtRequestedHeight(controller)
    XCTAssertEqual(visibleBottomRow(controller).map(\.slot), TouchBottomRowLayout.numberPadNative(globe: globe).map(\.slot),
                   "a digit-only field opens the 4x3 number pad automatically")
    XCTAssertTrue(shown(try button("nineKey1", in: controller)))
    // 手动返回字母层时，同框重复回调不打断用户选择，底行仍退回标准样式并保留补充/数字行。
    try button("layoutToggleButton", in: controller).sendActions(for: .primaryActionTriggered)
    controller.applyInputContext(keyboardType: .numberPad, documentIdentifier: numberDoc)
    try layoutAtRequestedHeight(controller)
    XCTAssertEqual(visibleBottomRow(controller).map(\.slot), TouchBottomRowLayout.twentySixKey(.standard, globe: globe).map(\.slot),
                   "returning to letters in a digit-only field keeps the standard row")
    XCTAssertFalse(descendants(controller.view).contains { $0.accessibilityIdentifier == "symbolsShortcut" })
    XCTAssertTrue(shown(try view("numberRow", in: controller)), "the number row is not a bottom-row style")
    controller.applyInputContext(keyboardType: .default, documentIdentifier: UUID())
    try layoutAtRequestedHeight(controller)
    XCTAssertEqual(visibleBottomRow(controller).map(\.slot), TouchBottomRowLayout.twentySixKey(.longSpace, globe: globe).map(\.slot),
                   "the style comes back in an ordinary field")
    controller.viewDidDisappear(false)

    select(.nineKey)
    controller = keyboard()
    controller.applyInputContext(keyboardType: .default, documentIdentifier: UUID())
    try layoutAtRequestedHeight(controller)
    XCTAssertTrue(shown(try button("tallReturnKey", in: controller)))
    controller.applyInputContext(keyboardType: .numberPad, documentIdentifier: UUID())
    try layoutAtRequestedHeight(controller)
    XCTAssertEqual(visibleBottomRow(controller).map(\.slot), TouchBottomRowLayout.numberPadNative(globe: controller.needsInputModeSwitchKey).map(\.slot))
    XCTAssertTrue(shown(try button("nineKey1", in: controller)))
    XCTAssertEqual(try button("nineKey2", in: controller).configuration?.subtitle, "ABC", "纯数字键盘 2–9 应对齐官方展示字母副标")
    XCTAssertEqual(try button("nineKey9", in: controller).configuration?.subtitle, "WXYZ")
    try button("layoutToggleButton", in: controller).sendActions(for: .primaryActionTriggered)
    try layoutAtRequestedHeight(controller)
    XCTAssertFalse(shown(try button("tallReturnKey", in: controller)))
    XCTAssertTrue(shown(try button("returnKey", in: controller)))
    XCTAssertTrue(shown(try button("nineKeyClosingMark", in: controller)))
    XCTAssertEqual(try button("nineKeyClosingMark", in: controller).alpha, 1)
    XCTAssertEqual(visibleBottomRow(controller).map(\.slot),
                   TouchBottomRowLayout.nineKey(.standard, globe: controller.needsInputModeSwitchKey).map(\.slot))
    controller.viewDidDisappear(false)
  }

  /// 「iOS 原生」九键（49 pt）与 26 键 Lokey 在只收数字输入框里自动打开 `4×3` 数字键盘，且维持紧凑总高不放大到「标准」52 pt 键高；
  /// 在同框内手动切回字母层时仍保留「iOS 原生」形态，离开数字框后回到原字母键盘。
  func testNumericFieldsKeepIOSNativeNineKeyAndLokeyHeightsWithoutEnlargingKeys() throws {
    XCTAssertTrue(write(TouchKeyLayoutStyle(twentySixKey: .lokey, nineKey: .iosNative)))
    select(.nineKey)
    let nineController = keyboard()
    nineController.applyInputContext(keyboardType: .default, documentIdentifier: UUID())
    try layoutAtRequestedHeight(nineController)
    let baselineNineHeight = height(of: nineController)
    let nativeKey1 = try button("iosNativeNineKey1", in: nineController)
    XCTAssertTrue(shown(nativeKey1))
    let baselineKeyHeight = nativeKey1.bounds.height

    for type in [UIKeyboardType.asciiCapableNumberPad, .numberPad, .decimalPad, .phonePad] {
      let digitDoc = UUID()
      nineController.applyInputContext(keyboardType: type, documentIdentifier: digitDoc)
      try layoutAtRequestedHeight(nineController)
      XCTAssertEqual(height(of: nineController), baselineNineHeight, accuracy: 0.5, "number pad keeps iosNative total height (\(type.rawValue))")
      XCTAssertTrue(shown(try button("nineKey1", in: nineController)), "\(type.rawValue)")
      XCTAssertEqual(try button("nineKey2", in: nineController).configuration?.subtitle, "ABC", "4×3 纯数字键盘 2 键应带官方 ABC 副标")
      XCTAssertEqual(try button("nineKey1", in: nineController).bounds.height,
                     try button("nineKeyZero", in: nineController).bounds.height, accuracy: 0.5, "\(type.rawValue)")
      XCTAssertLessThan(try button("nineKey1", in: nineController).bounds.height, 50.0, "\(type.rawValue)")
      let cornerButton = try button("layoutToggleButton", in: nineController)
      final class SimulatedLongPress: UILongPressGestureRecognizer {
        var forcedState: UIGestureRecognizer.State = .began
        override var state: UIGestureRecognizer.State {
          get { forcedState }
          set { forcedState = newValue }
        }
      }
      if type == .decimalPad {
        XCTAssertEqual(cornerButton.configuration?.title, ".", "小数键盘左下角应对齐官方显示小数点")
        XCTAssertEqual(cornerButton.accessibilityLabel, "小数点")
        // 长按左下角小数点可切回原生九键，且按钮不放大
        let hold = SimulatedLongPress()
        nineController.perform(NSSelectorFromString("handleLayoutToggleHold:"), with: hold)
      } else if type == .phonePad {
        XCTAssertEqual(cornerButton.configuration?.title, "+*#", "电话键盘左下角应对齐官方显示 +*#")
        XCTAssertEqual(try button("nineKeyZero", in: nineController).configuration?.subtitle, "+", "电话键盘 0 键应带 + 副标")
        let hold = SimulatedLongPress()
        nineController.perform(NSSelectorFromString("handleLayoutToggleHold:"), with: hold)
      } else {
        cornerButton.sendActions(for: .primaryActionTriggered)
      }
      try layoutAtRequestedHeight(nineController)
      XCTAssertTrue(shown(try button("iosNativeNineKey1", in: nineController)), "staying in iosNative does not inflate to standard (\(type.rawValue))")
      XCTAssertEqual(try button("iosNativeNineKey1", in: nineController).bounds.height, baselineKeyHeight, accuracy: 0.5)
      XCTAssertEqual(height(of: nineController), baselineNineHeight, accuracy: 0.5)
    }

    // `.numbersAndPunctuation` 焦点自动打开原生九键 5×4 数字标点盘，离开后恢复拼音九键
    nineController.applyInputContext(keyboardType: .numbersAndPunctuation, documentIdentifier: UUID())
    try layoutAtRequestedHeight(nineController)
    let nativeView = try XCTUnwrap(descendants(nineController.view).first { $0 is IOSNativeNineKeyView } as? IOSNativeNineKeyView)
    XCTAssertTrue(shown(nativeView))
    XCTAssertTrue(nativeView.isNumericMode, "numbersAndPunctuation 在原生九键下应自动进入 5×4 数字标点层")
    XCTAssertEqual(height(of: nineController), baselineNineHeight, accuracy: 0.5)

    nineController.applyInputContext(keyboardType: .default, documentIdentifier: UUID())
    try layoutAtRequestedHeight(nineController)
    XCTAssertTrue(shown(try button("iosNativeNineKey1", in: nineController)))
    XCTAssertFalse(nativeView.isNumericMode)
    XCTAssertEqual(height(of: nineController), baselineNineHeight, accuracy: 0.5)
    nineController.viewDidDisappear(false)

    select(.quanpin)
    let lokeyController = keyboard()
    lokeyController.applyInputContext(keyboardType: .default, documentIdentifier: UUID())
    try layoutAtRequestedHeight(lokeyController)
    let baselineLokeyHeight = height(of: lokeyController)
    let baselineQHeight = try XCTUnwrap(descendants(lokeyController.view).compactMap { $0 as? UIButton }.first {
      $0.configuration?.title == "q" || $0.configuration?.title == "Q"
    }).bounds.height

    lokeyController.applyInputContext(keyboardType: .asciiCapableNumberPad, documentIdentifier: UUID())
    try layoutAtRequestedHeight(lokeyController)
    XCTAssertTrue(shown(try button("nineKey1", in: lokeyController)))
    XCTAssertEqual(visibleBottomRow(lokeyController).map(\.slot),
                   TouchBottomRowLayout.numberPadNative(globe: lokeyController.needsInputModeSwitchKey).map(\.slot))
    XCTAssertEqual(height(of: lokeyController), baselineLokeyHeight, accuracy: 0.5, "lokey keeps compact height on numeric pad")
    XCTAssertEqual(try button("nineKey1", in: lokeyController).bounds.height,
                   try button("nineKeyZero", in: lokeyController).bounds.height, accuracy: 0.5)
    XCTAssertLessThanOrEqual(try button("nineKey1", in: lokeyController).bounds.height, baselineQHeight + 2.0)

    lokeyController.applyInputContext(keyboardType: .default, documentIdentifier: UUID())
    try layoutAtRequestedHeight(lokeyController)
    XCTAssertFalse(shown(try button("nineKey1", in: lokeyController)))
    XCTAssertEqual(visibleBottomRow(lokeyController).map(\.slot),
                   TouchBottomRowLayout.twentySixKey(.lokey, globe: lokeyController.needsInputModeSwitchKey).map(\.slot))
    lokeyController.viewDidDisappear(false)
  }

  /// iPad 没开「数字行与 Tab 键」时与手机一样按「顶部数字行」画：26 键（iPad 自己的字母排法）、14 键和 18 键的字母层上方多一排 1 到 0，键盘高一排；开着时 26 键照旧是 iPad 的数字行和 Tab，14 键和 18 键仍按「顶部数字行」画。14 键和九键的样式在 iPad 上同样生效。
  func testTabletDrawsTheNumberRowLikePhones() async throws {
    let storedFullKeys = KeyboardLayoutPreference.defaults.object(forKey: KeyboardLayoutPreference.tabletFullKeysKey)
    defer { KeyboardLayoutPreference.defaults.set(storedFullKeys, forKey: KeyboardLayoutPreference.tabletFullKeysKey) }
    let rowHeight = KeyboardFormFactor.tablet.keyHeight(
      landscape: false, handwriting: false,
      largeScreen: KeyboardFormFactor.isLargeScreen(idiom: .pad, screenSize: UIScreen.main.bounds.size))
      + CGFloat(KeyboardLayoutPreference.rowSpacing)
    for fullKeys in [false, true] {
      KeyboardLayoutPreference.tabletFullKeys = fullKeys
      for scheme in [ChineseInputScheme.quanpin, .fourteenKey, .eighteenKey] {
        select(scheme)
        let label = "\(scheme.rawValue) fullKeys=\(fullKeys)"
        XCTAssertTrue(write(TouchKeyLayoutStyle()))
        let without = tablet()
        let fullRow = fullKeys && scheme == .quanpin
        XCTAssertEqual(descendants(without.view).contains { $0.accessibilityIdentifier == "numberRow" && shown($0) }, fullRow, label)
        let shorter = height(of: without)
        without.viewDidDisappear(false)
        XCTAssertTrue(write(TouchKeyLayoutStyle(fourteenKey: .longSpace, numberRow: true)))
        let controller = tablet()
        let row = try view("numberRow", in: controller)
        XCTAssertTrue(shown(row), label)
        XCTAssertEqual(try button("numberRowKey1", in: controller).configuration?.title, "1")
        XCTAssertEqual(height(of: controller) - shorter, fullRow ? 0 : rowHeight, accuracy: 0.5, label)
        if scheme != .quanpin {
          XCTAssertEqual(visibleBottomRow(controller).map(\.slot),
                         TouchBottomRowLayout.letterGrid(.longSpace, globe: controller.needsInputModeSwitchKey).map(\.slot), label)
          // 数字页用补充行占住这一排，切层时高度不变。
          try button("layoutToggleButton", in: controller).sendActions(for: .primaryActionTriggered)
          try layoutAtRequestedHeight(controller)
          XCTAssertTrue(shown(try view("symbolExtraRow", in: controller)), label)
          XCTAssertEqual(height(of: controller) - shorter, rowHeight, accuracy: 0.5, "\(label) number layer")
        }
        controller.viewDidDisappear(false)
      }
    }
    KeyboardLayoutPreference.tabletFullKeys = false
    select(.nineKey)
    XCTAssertTrue(write(TouchKeyLayoutStyle(nineKey: .standard, numberRow: true)))
    let controller = tablet()
    let standard = try standardNineKeyWidths(controller, "iPad")
    let tall = try button("tallReturnKey", in: controller)
    try await restyle(controller, TouchKeyLayoutStyle(nineKey: .tallReturn, numberRow: true), "iPad") { self.shown(tall) }
    XCTAssertTrue(shown(tall), "the nine-key style applies on iPad")
    XCTAssertFalse(descendants(controller.view).contains { $0.accessibilityIdentifier == "numberRow" && shown($0) }, "nine-key has no number row")
    try assertTallReturnFrame(controller, digits: false, standard: standard, "iPad")
    controller.viewDidDisappear(false)
  }

  // MARK: - 右侧大回车

  /// 九键「右侧大回车」的外框：符 在符号栏正下方、与符号栏同宽；123 到 中/英 这几格正好在九宫格下方、与它左右对齐，空格占剩下的宽度；右列是 ⌫ 和中间键，回车从第三格伸到底行、两倍高中间无缝，底行原来回车的位置留给它；右列的 ！ 让出位置，接到符号栏末尾。九键双拼和笔画用同一个外框，九键双拼的 0 照旧跟在空格后面；隐藏中/英时空格变宽。
  func testTallReturnFrame() async throws {
    // 拼音九键标准底行上量到的键宽，按是否隐藏中/英记。九键双拼的标准底行多一个 0，右侧大回车仍按拼音九键那一行定宽，所以拿拼音九键量到的比。
    var pinyinStandard: [Bool: [String: CGFloat]] = [:]
    for scheme in [ChineseInputScheme.nineKey, .nineKeyShuangpin, .stroke] {
      select(scheme)
      if scheme == .stroke && InputSchemePreference.scheme != .stroke { continue }
      for hidesLanguage in [false, true] {
        KeyboardLayoutPreference.hideLanguageKey = hidesLanguage
        let label = "\(scheme.rawValue) hidesLanguage=\(hidesLanguage)"
        // 先按标准样式量底行，再让同一个键盘当场换成右侧大回车。
        XCTAssertTrue(write(TouchKeyLayoutStyle(nineKey: .standard)))
        let controller = keyboard()
        let measured = try standardNineKeyWidths(controller, label)
        if scheme == .nineKey { pinyinStandard[hidesLanguage] = measured }
        let standard = try XCTUnwrap(scheme == .nineKeyShuangpin ? pinyinStandard[hidesLanguage] : measured, label)
        let tall = try button("tallReturnKey", in: controller)
        try await restyle(controller, TouchKeyLayoutStyle(nineKey: .tallReturn), label) { self.shown(tall) }
        try assertTallReturnFrame(controller, digits: false, standard: standard, label)
        XCTAssertEqual(visibleBottomRow(controller).map(\.slot), TouchBottomRowLayout.nineKeyTallReturn(
          globe: controller.needsInputModeSwitchKey, zero: scheme == .nineKeyShuangpin, language: !hidesLanguage).map(\.slot), label)
        if scheme != .nineKeyShuangpin {
          XCTAssertFalse(shown(try button("nineKeyZero", in: controller)), label)
        }
        // ！ 接在符号栏默认标点的末尾。
        let sidebar = try view("nineKeySidebar", in: controller)
        let marks = descendants(sidebar).compactMap { $0 as? UIButton }.filter { shown($0) }
          .sorted { $0.convert($0.bounds, to: sidebar).minY < $1.convert($1.bounds, to: sidebar).minY }
          .compactMap { $0.configuration?.title }
        XCTAssertEqual(marks, ["，", "。", "？", "！"], label)
        if !hidesLanguage { attach(controller, "9 键 右侧大回车 \(scheme.rawValue)") }
        controller.viewDidDisappear(false)
      }
    }
    KeyboardLayoutPreference.hideLanguageKey = false
    // 其他样式照旧：右列第三格是 ！，符号栏只有 ，。？，没有伸下来的回车。
    select(.nineKey)
    XCTAssertTrue(write(TouchKeyLayoutStyle(nineKey: .commaPeriod)))
    let controller = keyboard()
    XCTAssertFalse(shown(try button("tallReturnKey", in: controller)))
    XCTAssertFalse(shown(try button("nineKeySidebarClosingMark", in: controller)))
    XCTAssertFalse(shown(try view("tallReturnSlot", in: controller)))
    let closing = try button("nineKeyClosingMark", in: controller)
    XCTAssertTrue(shown(closing))
    XCTAssertEqual(closing.alpha, 1)
    XCTAssertTrue(closing.isAccessibilityElement)
    controller.viewDidDisappear(false)
  }

  /// 右侧大回车与底行的回车是同一个键：键面跟着组字和输入框一起变，按下与底行的回车一样结束组字；符号栏末尾的 ！ 按下同样结束组字。中/英 与它不在同一行，回车不把左边让给中/英。
  func testTallReturnActsAsTheReturnKey() throws {
    select(.nineKey)
    XCTAssertTrue(write(TouchKeyLayoutStyle(nineKey: .tallReturn)))
    let controller = keyboard()
    let tall = try button("tallReturnKey", in: controller)
    let enter = try button("returnKey", in: controller)
    func sameFace(_ label: String) {
      XCTAssertEqual(tall.configuration?.title, enter.configuration?.title, label)
      XCTAssertEqual(tall.configuration?.image, enter.configuration?.image, label)
      XCTAssertEqual(tall.accessibilityLabel, enter.accessibilityLabel, label)
      XCTAssertEqual(tall.configuration?.background.backgroundColor, enter.configuration?.background.backgroundColor, label)
    }
    func compose() throws {
      try button("nineKey6", in: controller).sendActions(for: .primaryActionTriggered)
      try button("nineKey4", in: controller).sendActions(for: .primaryActionTriggered)
      XCTAssertFalse((try button("preeditButton", in: controller).accessibilityValue ?? "").isEmpty, "typing opens a composition")
    }
    sameFace("idle")
    let idleTitle = tall.configuration?.title
    let idlePreedit = try button("preeditButton", in: controller).accessibilityValue
    try compose()
    sameFace("composing")
    XCTAssertEqual(tall.configuration?.title, "确认")
    // 按下右侧大回车：组字结束，键面回到空闲时的样子，与按底行的回车相同。
    tall.sendActions(for: .primaryActionTriggered)
    controller.view.layoutIfNeeded()
    XCTAssertEqual(try button("preeditButton", in: controller).accessibilityValue, idlePreedit, "the tall return ends the composition")
    XCTAssertEqual(tall.configuration?.title, idleTitle)
    sameFace("after return")
    // 符号栏末尾的 ！ 是能按的标点键：组字时按下，组字随标点一起上屏。
    let sidebarMark = try button("nineKeySidebarClosingMark", in: controller)
    XCTAssertTrue(shown(sidebarMark))
    XCTAssertEqual(sidebarMark.accessibilityLabel, "符号 ！")
    try compose()
    sidebarMark.sendActions(for: .primaryActionTriggered)
    controller.view.layoutIfNeeded()
    XCTAssertEqual(try button("preeditButton", in: controller).accessibilityValue, idlePreedit, "the sidebar ！ ends the composition")
    XCTAssertEqual(tall.configuration?.title, idleTitle)
    // 回车格左边几 pt 不让给 中/英：中/英 在底行，回车从上一排伸下来，两者之间留着回车自己的位置。
    let root = try XCTUnwrap(descendants(controller.view).first { $0 is KeyAreaStackView })
    let slot = try view("tallReturnSlot", in: controller)
    let frame = slot.convert(slot.bounds, to: root)
    XCTAssertTrue(root.hitTest(CGPoint(x: frame.minX + 2, y: frame.midY), with: nil) === tall)
    XCTAssertTrue(root.hitTest(CGPoint(x: frame.midX, y: frame.minY - 10), with: nil) === tall)
    controller.viewDidDisappear(false)
  }

  /// 右侧大回车叠在按键列上、不在任何一行里，它与相邻键之间的键距照样两边各分一半：底行里它左边的 中/英（隐藏时是空格）、第三排里它左边的九宫格 9 键、右列里它上面的中间键。标准外框里回车和 ！ 各自分到这几段键距里靠自己的那一半，这里也一样。
  func testTallReturnTakesItsHalfOfTheNeighbouringGaps() throws {
    select(.nineKey)
    for hidesLanguage in [false, true] {
      KeyboardLayoutPreference.hideLanguageKey = hidesLanguage
      XCTAssertTrue(write(TouchKeyLayoutStyle(nineKey: .tallReturn)))
      let controller = keyboard()
      let label = "hidesLanguage=\(hidesLanguage)"
      let root = try XCTUnwrap(descendants(controller.view).first { $0 is KeyAreaStackView })
      func frame(_ view: UIView) -> CGRect { view.convert(view.bounds, to: root) }
      let tall = try button("tallReturnKey", in: controller)
      let slot = frame(try view("tallReturnSlot", in: controller))
      let tallFrame = frame(tall)
      let left = try button(hidesLanguage ? "spaceKey" : "bottomLanguageKey", in: controller)
      let middle = try button("nineKeyMiddleKey", in: controller)
      let nine = try button("nineKey9", in: controller)
      let closing = frame(try button("nineKeyClosingMark", in: controller))
      // 底行：回车格左边紧挨着的一点归回车，靠 中/英 的一点归 中/英。
      XCTAssertGreaterThan(slot.minX - frame(left).maxX, 2, label)
      XCTAssertTrue(root.hitTest(CGPoint(x: slot.minX - 1, y: slot.midY), with: nil) === tall, label)
      XCTAssertTrue(root.hitTest(CGPoint(x: frame(left).maxX + 1, y: slot.midY), with: nil) === left, label)
      // 第三排：九宫格 9 键与回车之间的键距。
      XCTAssertGreaterThan(tallFrame.minX - frame(nine).maxX, 2, label)
      XCTAssertTrue(root.hitTest(CGPoint(x: tallFrame.minX - 1, y: closing.midY), with: nil) === tall, label)
      XCTAssertTrue(root.hitTest(CGPoint(x: frame(nine).maxX + 1, y: closing.midY), with: nil) === nine, label)
      // 右列：中间键与回车之间的行距。
      XCTAssertGreaterThan(tallFrame.minY - frame(middle).maxY, 2, label)
      XCTAssertTrue(root.hitTest(CGPoint(x: tallFrame.midX, y: tallFrame.minY - 1), with: nil) === tall, label)
      XCTAssertTrue(root.hitTest(CGPoint(x: tallFrame.midX, y: frame(middle).maxY + 1), with: nil) === middle, label)
      controller.viewDidDisappear(false)
    }
    KeyboardLayoutPreference.hideLanguageKey = false
    // 标准外框：同样两处键距里靠右列第三格的一半归 ！。
    XCTAssertTrue(write(TouchKeyLayoutStyle(nineKey: .standard)))
    let controller = keyboard()
    let root = try XCTUnwrap(descendants(controller.view).first { $0 is KeyAreaStackView })
    let closing = try button("nineKeyClosingMark", in: controller)
    let frame = closing.convert(closing.bounds, to: root)
    XCTAssertTrue(root.hitTest(CGPoint(x: frame.minX - 1, y: frame.midY), with: nil) === closing)
    XCTAssertTrue(root.hitTest(CGPoint(x: frame.midX, y: frame.minY - 1), with: nil) === closing)
    XCTAssertFalse(shown(try button("tallReturnKey", in: controller)))
    controller.viewDidDisappear(false)
  }

  /// 右侧大回车中列的宽度约束按当时的键距扣键距，键距变了要重排底行。键盘里调完高度点「完成」、共享文档却没写成时，键盘按文档对齐 App Group，键距可能当场变了（这里从 6pt 变成文档里的 3pt），此后没有别的重排：123、地球键、中/英 仍按 6pt 扣键距，比标准底行窄约 1.6pt，直到下一次重排。用例让偏好文件不可改写来模拟写失败。
  func testTallReturnFollowsTheKeySpacingTheFailedGeometryCommitFallsBackTo() async throws {
    let groupKeySpacing = KeyboardLayoutPreference.defaults.object(forKey: KeyboardLayoutPreference.keySpacingKey)
    let groupHeight = KeyboardLayoutPreference.defaults.object(forKey: KeyboardLayoutPreference.heightAdjustmentKey)
    let documentKeySpacing = MetasequoiaInputSessionBridge.loadSharedPreferences()?["touch_key_spacing_tenths"]
    addTeardownBlock {
      _ = MetasequoiaInputSessionBridge.updateSharedPreferences { $0["touch_key_spacing_tenths"] = documentKeySpacing }
      KeyboardLayoutPreference.defaults.set(groupKeySpacing, forKey: KeyboardLayoutPreference.keySpacingKey)
      KeyboardLayoutPreference.defaults.set(groupHeight, forKey: KeyboardLayoutPreference.heightAdjustmentKey)
    }
    select(.nineKey)
    // 先量 3pt 键距下标准九键底行的键宽，再让同一个键盘当场换成 6pt 键距的右侧大回车。
    XCTAssertTrue(write(TouchKeyLayoutStyle(nineKey: .standard)))
    XCTAssertTrue(KeyboardLayoutPreference.saveGeometry(keySpacing: 3))
    let controller = keyboard()
    let standard = try standardNineKeyWidths(controller, "3pt")
    let tall = try button("tallReturnKey", in: controller)
    XCTAssertTrue(KeyboardLayoutPreference.saveGeometry(keySpacing: 6))
    try await restyle(controller, TouchKeyLayoutStyle(nineKey: .tallReturn), "6pt") { self.shown(tall) }
    XCTAssertEqual(KeyboardLayoutPreference.keySpacing, 6)
    let layer = try view("layoutToggleButton", in: controller)
    let standardLayer = try XCTUnwrap(standard["layoutToggleButton"])
    XCTAssertGreaterThan(abs(layer.bounds.width - standardLayer), 1, "at 6pt 123 is not as wide as at 3pt")

    // 文档里的键距改成 3pt，App Group 和键盘仍是 6pt；偏好文件设成不可改写，键盘调整的「确认」写文档失败，键盘按文档对齐成 3pt。
    XCTAssertTrue(MetasequoiaInputSessionBridge.updateSharedPreferences { $0["touch_key_spacing_tenths"] = 30 })
    XCTAssertEqual(KeyboardLayoutPreference.keySpacing, 6)
    let document = URL(fileURLWithPath: MetasequoiaInputSessionBridge.sharedStateDirectory)
      .appendingPathComponent("preferences.json").path
    XCTAssertEqual(chflags(document, UInt32(UF_IMMUTABLE)), 0, "the preferences file can be locked")
    defer { chflags(document, 0) }
    try button("moreShortcut", in: controller).sendActions(for: .primaryActionTriggered)
    controller.view.layoutIfNeeded()
    try XCTUnwrap(descendants(controller.view).first { $0.accessibilityIdentifier == "moreCard-键盘调整" } as? UIControl)
      .sendActions(for: .primaryActionTriggered)
    controller.view.layoutIfNeeded()
    try XCTUnwrap(descendants(controller.view).first { $0.accessibilityIdentifier == "keyboardAdjustConfirm" } as? UIControl)
      .sendActions(for: .primaryActionTriggered)
    XCTAssertEqual(KeyboardLayoutPreference.keySpacing, 3, "the failed commit falls back to the document's key spacing")
    try layoutAtRequestedHeight(controller)
    try assertTallReturnFrame(controller, digits: false, standard: standard, "after the failed commit")
    controller.viewDidDisappear(false)
  }

  /// 数字层一律照 iOS 原生 4×3 画：左栏和右列隐藏，底排是 返回 |（🌐）| 0 | ⌫，键盘总高不变；「右侧大回车」样式只作用于字母层，数字层不跟。
  func testTallReturnNumberLayer() async throws {
    for scheme in [ChineseInputScheme.nineKey, .nineKeyShuangpin, .stroke, .quanpin] {
      select(scheme)
      if scheme == .stroke && InputSchemePreference.scheme != .stroke { continue }
      let label = scheme.rawValue
      for nineStyle in [TouchNineKeyStyle.standard, .tallReturn] {
        XCTAssertTrue(write(TouchKeyLayoutStyle(nineKey: nineStyle)))
        let controller = keyboard()
        let isShown: (String) -> Bool = { id in
          self.descendants(controller.view).contains { $0.accessibilityIdentifier == id && self.shown($0) }
        }
        // 字母层（仅九键一族和笔画有外框）：右侧大回车样式在这里生效。
        if scheme != .quanpin && nineStyle == .tallReturn {
          XCTAssertTrue(isShown("tallReturnKey"), "\(label) letters tallReturn")
        } else {
          XCTAssertFalse(isShown("tallReturnKey"), "\(label) letters tallReturn")
        }
        // 数字层：九键一族与笔画照 iOS 原生 4×3（左栏、右列隐藏，底排是 返回 |（🌐）| 0 | ⌫）；全拼打开横向 1…0 符号层。
        try button("layoutToggleButton", in: controller).sendActions(for: .primaryActionTriggered)
        try layoutAtRequestedHeight(controller)
        XCTAssertFalse(isShown("tallReturnKey"), "\(label) digits tallReturn")
        XCTAssertFalse(isShown("nineKeySidebar"), "\(label) digits sidebar")
        XCTAssertFalse(isShown("nineKeyDelete"), "\(label) digits right column")
        XCTAssertFalse(isShown("numberPadSymbolPanelKey"), "\(label) digits sidebar 符")
        if scheme == .quanpin {
          XCTAssertTrue(shown(try button("bottomLanguageKey", in: controller)), "\(label) digits 中/英")
          XCTAssertEqual(try button("symbolLayerKey0_0", in: controller).configuration?.title, "1", label)
          XCTAssertTrue(shown(try button("spaceKey", in: controller)), "\(label) digits space")
          XCTAssertTrue(shown(try button("returnKey", in: controller)), "\(label) digits return")
          XCTAssertTrue(shown(try button("symbolLayerDeleteKey", in: controller)), "\(label) digits symbol ⌫")
          XCTAssertEqual(try button("layoutToggleButton", in: controller).configuration?.title, "拼音", label)
        } else {
          XCTAssertFalse(shown(try button("bottomLanguageKey", in: controller)), "\(label) digits 中/英")
          XCTAssertEqual(try button("nineKey7", in: controller).configuration?.title, "7", label)
          XCTAssertFalse(shown(try button("spaceKey", in: controller)), "\(label) digits space")
          XCTAssertFalse(shown(try button("returnKey", in: controller)), "\(label) digits return")
          XCTAssertTrue(shown(try button("symbolDeleteKey", in: controller)), "\(label) digits 底排 ⌫")
          try assertBottomRow(controller, matches: TouchBottomRowLayout.numberPadNative(
            globe: controller.needsInputModeSwitchKey), "\(label) \(nineStyle.rawValue) digits")
          XCTAssertEqual(try button("layoutToggleButton", in: controller).configuration?.title,
                         scheme == .stroke ? "笔" : "九键", label)
          attach(controller, "数字层 原生底排 \(label) \(nineStyle.rawValue)")
        }
        // 回到字母层，外框照旧（九键一族显示侧栏；全拼的字母层不画九键外框）。
        try button("layoutToggleButton", in: controller).sendActions(for: .primaryActionTriggered)
        try layoutAtRequestedHeight(controller)
        if scheme != .quanpin {
          XCTAssertTrue(shown(try view("nineKeySidebar", in: controller)), "\(label) letters sidebar")
        }
        controller.viewDidDisappear(false)
      }
    }
  }

  /// 热力图照右侧大回车的外框画：侧栏是 ，。？！，侧栏下方是 符，九宫格下方是 123 | 空格 | 中，右列是 ⌫、分词和跨两排的回车。侧栏是唯一记 `SoftPunctuation` 的键，于是印占比；九宫格下方几格与真键盘底行的键一一对应。
  func testTallReturnHeatmap() throws {
    let style = TouchKeyLayoutStyle(nineKey: .tallReturn)
    let cells = TypingKeyHeatmap.cells(nineKey: true, style: style)
    XCTAssertEqual(cells.map(\.face), ["，。？！"] + TypingKeyHeatmap.nineKeyGrid.joined().map(\.face)
      + ["删除", "分词", "符", "123", "空格", "中", "换行"])
    XCTAssertEqual(TypingKeyHeatmap.nineKeySidebar(for: .tallReturn).id, TypingKeyID.punctuation)
    XCTAssertEqual(TypingKeyHeatmap.sharedFaces(TypingKeyHeatmap.nineKeySidebar(for: .tallReturn), nineKey: true, style: style), [])
    XCTAssertEqual(cells.map(\.id).filter { !TypingKeyID.known.contains($0) }, [])
    // 其他样式的侧栏和右列不变。
    for nine in TouchNineKeyStyle.allCases where nine != .tallReturn {
      XCTAssertEqual(TypingKeyHeatmap.nineKeySidebar(for: nine), TypingKeyHeatmap.nineKeySidebar)
      XCTAssertEqual(TypingKeyHeatmap.nineKeyControls(for: nine), TypingKeyHeatmap.nineKeyControls)
    }
    select(.nineKey)
    XCTAssertTrue(write(style))
    let controller = keyboard()
    let bottom = try XCTUnwrap(try button("spaceKey", in: controller).superview as? UIStackView)
    let drawn = bottom.arrangedSubviews.filter {
      !$0.isHidden && $0.accessibilityIdentifier != "inputModeSwitchButton" && $0.accessibilityIdentifier != "tallReturnSlot"
    }
    let expected = TypingKeyHeatmap.nineKeyBottomCells(for: .tallReturn)
    XCTAssertEqual(drawn.compactMap { $0.accessibilityIdentifier.flatMap { Self.recordedID[$0] } }, expected.dropLast().map(\.id))
    // 最后一格画的是伸下来的回车，不在底行里，按 Return 计。
    XCTAssertEqual(expected.last?.id, TypingKeyID.enter)
    controller.viewDidDisappear(false)
  }

  // MARK: - 热力图

  /// 统计热力图的底行跟着用户的样式画，与真键盘一一对应；画在键盘上的键不再列进「其他键」。
  func testHeatmapsDrawTheUsersStyle() throws {
    select(.quanpin)
    for style in TouchTwentySixKeyStyle.allCases {
      XCTAssertTrue(write(TouchKeyLayoutStyle(twentySixKey: style)))
      let controller = keyboard()
      let bottom = try XCTUnwrap(try button("spaceKey", in: controller).superview as? UIStackView)
      try assertRow(bottom, draws: TypingKeyHeatmap.letterRows(for: TouchKeyLayoutStyle(twentySixKey: style)).last ?? [])
      controller.viewDidDisappear(false)
    }
    select(.nineKey)
    for style in TouchNineKeyStyle.allCases where style != .tallReturn {
      XCTAssertTrue(write(TouchKeyLayoutStyle(nineKey: style)))
      let controller = keyboard()
      let bottom = try XCTUnwrap(try button("spaceKey", in: controller).superview as? UIStackView)
      try assertRow(bottom, draws: TypingKeyHeatmap.nineKeyBottomCells(for: style))
      controller.viewDidDisappear(false)
    }
    // 默认（iOS 原生 / lokey）与标准样式底行均不带句号/符/表情键/数字行。
    XCTAssertEqual(TypingKeyHeatmap.letterRows(for: TouchKeyLayoutStyle()), TypingKeyHeatmap.keyboardRows)
    XCTAssertEqual(TypingKeyHeatmap.nineKeyBottomCells(for: .standard), TypingKeyHeatmap.nineKeyBottomRow)
    let counts = TypingKeyHeatmap(counts: ["Period": 4, TypingKeyID.symbol: 3, TypingKeyID.emoji: 2, "Digit1": 1])
    XCTAssertEqual(counts.others(nineKey: false).map(\.id), ["Period", TypingKeyID.symbol, TypingKeyID.emoji, "Digit1"])
    XCTAssertEqual(counts.others(nineKey: false, style: TouchKeyLayoutStyle(twentySixKey: .standard)).map(\.id),
                   ["Period", TypingKeyID.symbol, TypingKeyID.emoji, "Digit1"])
    XCTAssertEqual(counts.others(nineKey: false, style: TouchKeyLayoutStyle(twentySixKey: .commaPeriod)).map(\.id),
                   [TypingKeyID.emoji, "Digit1"])
    XCTAssertEqual(counts.others(nineKey: false, style: TouchKeyLayoutStyle(twentySixKey: .longSpace)).map(\.id),
                   ["Period", TypingKeyID.symbol, TypingKeyID.emoji, "Digit1"])
    XCTAssertEqual(counts.others(nineKey: false, style: TouchKeyLayoutStyle(twentySixKey: .emoji, numberRow: true)).map(\.id),
                   ["Period", TypingKeyID.symbol])
    XCTAssertEqual(counts.others(nineKey: true, style: TouchKeyLayoutStyle(nineKey: .emoji)).map(\.id),
                   ["Period", "Digit1"])
    let drawn = TouchTwentySixKeyStyle.allCases.flatMap { TypingKeyHeatmap.cells(nineKey: false, style: TouchKeyLayoutStyle(twentySixKey: $0, numberRow: true)) }
      + TouchNineKeyStyle.allCases.flatMap { TypingKeyHeatmap.cells(nineKey: true, style: TouchKeyLayoutStyle(nineKey: $0)) }
    XCTAssertEqual(drawn.map(\.id).filter { !TypingKeyID.known.contains($0) }, [], "only ids the store accepts")
  }

  // MARK: - 「符」与「123」互换、数字键盘空格位置（#10056）

  /// 两项的读法：互换不是布尔值时按关；空格位置缺键、写 `platform_default` 或不认识时按 iOS 原来的 `afterZero`。线上写法、选项名和设置页文字与 client-core、Android、鸿蒙逐字相同。
  func testSymbolFirstAndNumberPadSpaceParsing() {
    XCTAssertEqual(TouchKeyLayoutStyle(in: ["touch_twenty_six_symbol_first": true, "touch_number_pad_space": "before_zero"]),
                   TouchKeyLayoutStyle(symbolFirst: true, numberPadSpace: .beforeZero))
    XCTAssertEqual(TouchKeyLayoutStyle(in: ["touch_number_pad_space": "right_column"]).numberPadSpace, .rightColumn)
    for unknown: Any in ["platform_default", "space_in_grid", 3] {
      XCTAssertEqual(TouchKeyLayoutStyle(in: ["touch_number_pad_space": unknown]).numberPadSpace, .afterZero, "\(unknown)")
    }
    XCTAssertFalse(TouchKeyLayoutStyle(in: ["touch_twenty_six_symbol_first": "true"]).symbolFirst)
    XCTAssertEqual(TouchKeyLayoutStyle().numberPadSpace, .afterZero, "iOS keeps its own number pad by default")
    XCTAssertEqual(TouchNumberPadSpace.allCases.map(\.rawValue), ["right_column", "after_zero", "before_zero"])
    XCTAssertEqual(TouchNumberPadSpace.allCases.map(\.title), ["空格在右列", "空格在 0 右边", "空格在 0 左边"])
    XCTAssertEqual(TouchKeyLayoutOffering.symbolFirstTitle, "26 键「符」与「123」互换")
    XCTAssertEqual(TouchKeyLayoutOffering.symbolFirstSubtitle, "符 排在 123 左边；长空格和表情键样式没有 符，不受影响。")
    XCTAssertEqual(TouchKeyLayoutOffering.numberPadTitle, "数字键盘")
    XCTAssertEqual(TouchKeyLayoutOffering.numberPadFooter, "九宫格数字键盘里空格的位置；右侧大回车不受影响。")
  }

  /// 保存：互换开关关着时不留在文档里；数字键盘写用户点的那一种，包括与 iOS 出厂排法相同的 `after_zero`（明确选过，同步到别的设备也按它画）。
  func testSymbolFirstAndNumberPadSpaceSaving() throws {
    let state = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: state, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: state) }
    _ = MetasequoiaInputSessionBridge(stateRoot: state)
    XCTAssertTrue(TouchKeyLayoutStyle.save(symbolFirst: true, stateRoot: state))
    XCTAssertTrue(TouchKeyLayoutStyle.save(numberPadSpace: .afterZero, stateRoot: state))
    var document = try XCTUnwrap(MetasequoiaInputSessionBridge.loadSharedPreferences(stateRoot: state))
    XCTAssertEqual(document["touch_twenty_six_symbol_first"] as? Bool, true)
    XCTAssertEqual(document["touch_number_pad_space"] as? String, "after_zero")
    XCTAssertEqual(TouchKeyLayoutStyle.mirrored.numberPadSpace, .afterZero)
    XCTAssertTrue(TouchKeyLayoutStyle.mirrored.symbolFirst)
    XCTAssertTrue(TouchKeyLayoutStyle.save(symbolFirst: false, stateRoot: state))
    XCTAssertTrue(TouchKeyLayoutStyle.save(numberPadSpace: .rightColumn, stateRoot: state))
    document = try XCTUnwrap(MetasequoiaInputSessionBridge.loadSharedPreferences(stateRoot: state))
    XCTAssertNil(document["touch_twenty_six_symbol_first"], "the default is not written")
    XCTAssertEqual(TouchKeyLayoutStyle(in: document), TouchKeyLayoutStyle(numberPadSpace: .rightColumn))
  }

  /// 表：互换只把 符 挪到 123 左边、份额不变，没有 符 的样式不变；数字层三种空格位置的键序和份额，整行总份额不变。
  func testSymbolFirstAndNumberPadSpaceTables() {
    for style in TouchTwentySixKeyStyle.allCases {
      for globe in [false, true] {
        let row = TouchBottomRowLayout.twentySixKey(style, globe: globe)
        let swapped = TouchBottomRowLayout.symbolFirst(row)
        XCTAssertEqual(Set(swapped), Set(row), style.rawValue)
        XCTAssertEqual(swapped.first?.slot, style == .commaPeriod ? .symbols : .layer, style.rawValue)
        if style == .commaPeriod {
          XCTAssertEqual(swapped[1].slot, .layer, style.rawValue)
          if globe { XCTAssertEqual(swapped[2].slot, .globe, "the globe stays after 123") }
        } else {
          XCTAssertEqual(swapped, row, "\(style.rawValue) has no 符")
        }
      }
    }
    // 数字层一律照 iOS 原生底排（返回 |（🌐）| 0 | ⌫），不再有三种空格位置的表。
    for globe in [false, true] {
      XCTAssertEqual(TouchBottomRowLayout.numberPadNative(globe: globe).count, globe ? 4 : 3)
      XCTAssertEqual(TouchBottomRowLayout.numberPadNative(globe: globe).filter { $0.slot == .zero }.count, 1)
    }
  }

  /// 真键盘：互换后中文 26 键（逗号句号在空格两侧）与英文 26 键的底行以 符 打头，宽度与不互换时相同；标准/长空格/表情键样式没有 符 不动。
  func testSymbolFirstSwapsTheTwentySixKeyRowAndItsNumberPad() throws {
    select(.quanpin)
    do {
      let style = TouchTwentySixKeyStyle.commaPeriod
      XCTAssertTrue(write(TouchKeyLayoutStyle(twentySixKey: style)))
      var controller = keyboard()
      let plain = visibleBottomRow(controller)
      controller.viewDidDisappear(false)
      XCTAssertTrue(write(TouchKeyLayoutStyle(twentySixKey: style, symbolFirst: true)))
      controller = keyboard()
      let swapped = visibleBottomRow(controller)
      XCTAssertEqual(swapped.map(\.slot), TouchBottomRowLayout.symbolFirst(TouchBottomRowLayout.twentySixKey(
        style, globe: controller.needsInputModeSwitchKey)).map(\.slot), style.rawValue)
      for key in plain {
        let width = try XCTUnwrap(swapped.first { $0.slot == key.slot }).width
        XCTAssertEqual(width, key.width, accuracy: 0.5, "\(style.rawValue) \(key.slot.rawValue) keeps its width")
      }
      attach(controller, "26 键 \(style.title) 符与123互换")
      // 26 键 123 打开横向 1…0 符号层，底行保持 符 在 123/返回 前。
      try button("layoutToggleButton", in: controller).sendActions(for: .primaryActionTriggered)
      try layoutAtRequestedHeight(controller)
      XCTAssertEqual(try button("symbolLayerKey0_6", in: controller).configuration?.title, "7")
      XCTAssertEqual(visibleBottomRow(controller).map(\.slot),
                     [.symbols, .layer] + (controller.needsInputModeSwitchKey ? [.globe] : []) + [.space, .returnKey],
                     "\(style.rawValue) symbol layer")
      controller.viewDidDisappear(false)
    }
    // 标准、表情键与 Lokey 样式没有 符，互换不起作用，123 符号层底行仍以返回打头。
    for style in [TouchTwentySixKeyStyle.standard, .emoji, .lokey] {
      XCTAssertTrue(write(TouchKeyLayoutStyle(twentySixKey: style, symbolFirst: true)))
      let controller = keyboard()
      XCTAssertEqual(visibleBottomRow(controller).first?.slot, .layer, style.rawValue)
      try button("layoutToggleButton", in: controller).sendActions(for: .primaryActionTriggered)
      try layoutAtRequestedHeight(controller)
      XCTAssertEqual(visibleBottomRow(controller).first?.slot, .layer, style.rawValue)
      XCTAssertTrue(shown(try button("symbolLayerKey0_0", in: controller)), style.rawValue)
      controller.viewDidDisappear(false)
    }
    // 英文 26 键已去掉 符，互换不起作用，123 与 #+= 两层都保持返回键打头。
    XCTAssertTrue(write(TouchKeyLayoutStyle(twentySixKey: .standard, symbolFirst: true)))
    var controller = keyboard()
    try button("bottomLanguageKey", in: controller).sendActions(for: .primaryActionTriggered)
    controller.view.layoutIfNeeded()
    XCTAssertEqual(visibleBottomRow(controller).map(\.slot),
                   TouchBottomRowLayout.englishTwentySixKey(globe: controller.needsInputModeSwitchKey).map(\.slot))
    try button("layoutToggleButton", in: controller).sendActions(for: .primaryActionTriggered)
    try layoutAtRequestedHeight(controller)
    XCTAssertEqual(try button("symbolLayerKey0_6", in: controller).configuration?.title, "7")
    XCTAssertEqual(visibleBottomRow(controller).first?.slot, .layer, "English 123 layer keeps 返回 first")
    try button("symbolLayerToggle", in: controller).sendActions(for: .primaryActionTriggered)
    try layoutAtRequestedHeight(controller)
    XCTAssertEqual(visibleBottomRow(controller).first?.slot, .layer, "English #+= layer keeps 返回 first")
    try button("layoutToggleButton", in: controller).sendActions(for: .primaryActionTriggered)
    try button("bottomLanguageKey", in: controller).sendActions(for: .primaryActionTriggered)
    controller.viewDidDisappear(false)
    // 长空格样式没有 符，互换不起作用，它的横向符号层照旧以返回打头。
    XCTAssertTrue(write(TouchKeyLayoutStyle(twentySixKey: .longSpace, symbolFirst: true)))
    controller = keyboard()
    try button("layoutToggleButton", in: controller).sendActions(for: .primaryActionTriggered)
    try layoutAtRequestedHeight(controller)
    XCTAssertTrue(shown(try button("symbolLayerKey0_0", in: controller)), "long space opens the horizontal number layer")
    XCTAssertEqual(visibleBottomRow(controller).first?.slot, .layer, "long space number layer")
    controller.viewDidDisappear(false)
    // 九键底行本来以 符 打头，不受影响。
    select(.nineKey)
    controller = keyboard()
    XCTAssertEqual(visibleBottomRow(controller).map(\.slot),
                   TouchBottomRowLayout.nineKey(.standard, globe: controller.needsInputModeSwitchKey).map(\.slot))
    controller.viewDidDisappear(false)
  }

  /// 统计热力图跟着互换画：逗号句号在空格两侧样式下 符 在 123 左边；标准样式没有 符 不受影响。
  func testHeatmapFollowsSymbolFirst() {
    let swapped = TypingKeyHeatmap.letterRows(for: TouchKeyLayoutStyle(twentySixKey: .commaPeriod, symbolFirst: true))
    XCTAssertEqual(swapped.last?.prefix(2).map(\.id), [TypingKeyID.symbol, TypingKeyID.layer])
    XCTAssertEqual(TypingKeyHeatmap.letterRows(for: TouchKeyLayoutStyle(twentySixKey: .standard)).last?.prefix(2).map(\.id),
                   [TypingKeyID.layer, TypingKeyID.space])
    XCTAssertEqual(TypingKeyHeatmap.letterRows(for: TouchKeyLayoutStyle(twentySixKey: .standard, symbolFirst: true)).last?.prefix(2).map(\.id),
                   [TypingKeyID.layer, TypingKeyID.space])
    XCTAssertEqual(TypingKeyHeatmap.letterRows(for: TouchKeyLayoutStyle(symbolFirst: true)).last?.prefix(2).map(\.id),
                   [TypingKeyID.layer, TypingKeyID.language])
  }

  // MARK: - 左侧符号栏

  /// 两张符号表的读法：逐项丢坏值（不是字符串的、空串、带空白或控制字符的、超过四个码位的和重复的），不是数组时是出厂表；镜像与文档一致。
  func testSidebarTablesReadItemByItem() {
    let document: [String: Any] = [
      TouchKeyLayoutStyle.nineKeySidebarDocumentKey: ["、", 3, " ； ", "、", "", "a b", "👨‍👩‍👧", NSNull()] as [Any],
      TouchKeyLayoutStyle.digitSidebarDocumentKey: "= %",
    ]
    let style = TouchKeyLayoutStyle(in: document)
    XCTAssertEqual(style.nineKeySidebar, ["、", "；"])
    XCTAssertEqual(style.digitSidebar, [], "a value that is not an array reads as the factory table")
    XCTAssertEqual(style.sidebarSymbols(.letter), ["、", "；"])
    XCTAssertEqual(style.sidebarSymbols(.digit), ["+", "-", "*", "/"])
    XCTAssertEqual(TouchKeyLayoutStyle(in: [:]).sidebarSymbols(.letter), ["，", "。", "？"])
    TouchKeyLayoutStyle.mirror(document)
    XCTAssertEqual(TouchKeyLayoutStyle.mirrored.nineKeySidebar, ["、", "；"])
    XCTAssertEqual(TouchKeyLayoutStyle.mirrored.digitSidebar, [])
  }

  /// 编辑页保存只写这一张表，文档接受了才写镜像；与 iOS 出厂表逐项相同（包括「恢复默认」）时写空数组，client-core 从文档里省掉它。
  func testSavingASidebarTableWritesOneFieldAndTheMirror() throws {
    let state = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: state, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: state) }
    _ = MetasequoiaInputSessionBridge(stateRoot: state)
    XCTAssertTrue(TouchKeyLayoutStyle.save(sidebar: ["、", "……", "（）"], table: .letter, stateRoot: state))
    var document = try XCTUnwrap(MetasequoiaInputSessionBridge.loadSharedPreferences(stateRoot: state))
    XCTAssertEqual(document[TouchKeyLayoutStyle.nineKeySidebarDocumentKey] as? [String], ["、", "……", "（）"])
    XCTAssertNil(document[TouchKeyLayoutStyle.digitSidebarDocumentKey], "the other table stays out of the document")
    XCTAssertEqual(TouchKeyLayoutStyle.mirrored.nineKeySidebar, ["、", "……", "（）"])
    XCTAssertTrue(TouchKeyLayoutStyle.save(sidebar: ["=", "%"], table: .digit, stateRoot: state))
    XCTAssertTrue(TouchKeyLayoutStyle.save(sidebar: ["，", "。", "？"], table: .letter, stateRoot: state))
    document = try XCTUnwrap(MetasequoiaInputSessionBridge.loadSharedPreferences(stateRoot: state))
    XCTAssertTrue((document[TouchKeyLayoutStyle.nineKeySidebarDocumentKey] as? [Any])?.isEmpty ?? true,
                  "the factory table is written as an empty table")
    XCTAssertEqual(document[TouchKeyLayoutStyle.digitSidebarDocumentKey] as? [String], ["=", "%"])
    XCTAssertEqual(TouchKeyLayoutStyle(in: document), TouchKeyLayoutStyle(digitSidebar: ["=", "%"]))
    XCTAssertEqual(TouchKeyLayoutStyle.mirrored.nineKeySidebar, [])
    XCTAssertEqual(TouchKeyLayoutStyle.mirrored.digitSidebar, ["=", "%"])
    XCTAssertTrue(TouchKeyLayoutStyle.save(sidebar: ["+", "-", "*", "/"], table: .digit, stateRoot: state))
    XCTAssertEqual(TouchKeyLayoutStyle(in: MetasequoiaInputSessionBridge.loadSharedPreferences(stateRoot: state)),
                   TouchKeyLayoutStyle())
  }

  /// 9 键预览的符号栏：出厂表与键盘、热力图画的一样（右侧大回车接 ！），不描边；自定义表画一屏三项、每一格描边，右侧大回车也不接 ！。数字表不进 9 键预览，热力图始终画出厂的 ，。？。
  func testNineKeyPreviewDrawsTheLetterTable() {
    XCTAssertEqual(TouchKeyLayoutKind.previewSidebar(TouchKeyLayoutStyle()), ["，", "。", "？"])
    XCTAssertEqual(TouchKeyLayoutKind.previewSidebar(TouchKeyLayoutStyle()).joined(),
                   TypingKeyHeatmap.nineKeySidebar(for: .standard).face)
    XCTAssertEqual(TouchKeyLayoutKind.previewSidebar(TouchKeyLayoutStyle(nineKey: .tallReturn)).joined(),
                   TypingKeyHeatmap.nineKeySidebar(for: .tallReturn).face)
    let five = ["、", "；", "：", "……", ":-)"]
    XCTAssertEqual(TouchKeyLayoutKind.previewSidebar(TouchKeyLayoutStyle(nineKeySidebar: five)), ["、", "；", "："])
    XCTAssertEqual(TouchKeyLayoutKind.previewSidebar(TouchKeyLayoutStyle(nineKey: .tallReturn, nineKeySidebar: ["、"])), ["、"])
    XCTAssertFalse(TouchKeyLayoutKind.nineKey.highlightsSidebar(TouchKeyLayoutStyle()))
    XCTAssertFalse(TouchKeyLayoutKind.nineKey.highlightsSidebar(TouchKeyLayoutStyle(digitSidebar: ["="])))
    XCTAssertTrue(TouchKeyLayoutKind.nineKey.highlightsSidebar(TouchKeyLayoutStyle(nineKeySidebar: ["、"])))
    XCTAssertFalse(TouchKeyLayoutKind.twentySixKey.highlightsSidebar(TouchKeyLayoutStyle(nineKeySidebar: ["、"])))
    XCTAssertEqual(TouchKeyLayoutKind.nineKey.highlightedSlots(TouchKeyLayoutStyle(nineKey: .standard, nineKeySidebar: ["、"])), [])
    XCTAssertEqual(TypingKeyHeatmap.cells(nineKey: true, style: TouchKeyLayoutStyle(nineKeySidebar: five)).first?.face, "，。？")
  }

  /// 出厂表时左列仍是原来的 ，。？ 三格：贴满符号栏、等高平分，与改版前逐点相同，自定义表的滚动列藏着。当场换成自定义表再换回出厂表，三格的帧和原来一样。
  func testFactorySidebarKeepsItsFrames() async throws {
    select(.nineKey)
    XCTAssertTrue(write(TouchKeyLayoutStyle(nineKey: .standard)))
    let controller = keyboard()
    let sidebar = try view("nineKeySidebar", in: controller)
    let custom = try view("nineKeyCustomSidebar", in: controller)
    let factory = sidebarMarks(sidebar)
    XCTAssertEqual(factory.map(\.title), ["，", "。", "？"])
    for (index, mark) in factory.enumerated() {
      XCTAssertEqual(mark.frame.height, sidebar.bounds.height / 3, accuracy: 0.5, mark.title)
      XCTAssertEqual(mark.frame.minY, sidebar.bounds.height / 3 * CGFloat(index), accuracy: 0.5, mark.title)
      XCTAssertEqual(mark.frame.minX, 0, accuracy: 0.5, mark.title)
      XCTAssertEqual(mark.frame.width, sidebar.bounds.width, accuracy: 0.5, mark.title)
    }
    XCTAssertFalse(shown(custom))
    try await restyle(controller, TouchKeyLayoutStyle(nineKey: .standard, nineKeySidebar: ["、", "；"]), "custom") { self.shown(custom) }
    XCTAssertEqual(sidebarMarks(sidebar).map(\.title), ["、", "；"])
    try await restyle(controller, TouchKeyLayoutStyle(nineKey: .standard), "factory again") { !self.shown(custom) }
    let again = sidebarMarks(sidebar)
    XCTAssertEqual(again.map(\.title), factory.map(\.title))
    for (drawn, original) in zip(again, factory) {
      XCTAssertEqual(drawn.frame.minY, original.frame.minY, accuracy: 0.5, drawn.title)
      XCTAssertEqual(drawn.frame.height, original.frame.height, accuracy: 0.5, drawn.title)
      XCTAssertEqual(drawn.frame.width, original.frame.width, accuracy: 0.5, drawn.title)
    }
    controller.viewDidDisappear(false)
  }

  /// 自定义字母表：一屏最多三项、每项等高且不低于 28pt，多的上下滚动，从符号起滑交给滚动；少于三项时按项数均分左列。九宫格和右列不动。
  func testCustomLetterSidebarScrollsThreeAScreen() throws {
    select(.nineKey)
    let five = ["、", "；", "：", "……", ":-)"]
    XCTAssertTrue(write(TouchKeyLayoutStyle(nineKey: .standard, nineKeySidebar: five)))
    let controller = keyboard()
    let scroll = try XCTUnwrap(try view("nineKeyCustomSidebar", in: controller) as? NineKeySidebarScrollView)
    let sidebar = try view("nineKeySidebar", in: controller)
    XCTAssertTrue(shown(scroll))
    XCTAssertEqual(scroll.frame.size, sidebar.bounds.size)
    XCTAssertEqual(scroll.buttons.map { $0.configuration?.title }, five)
    XCTAssertEqual(scroll.visibleRows, 3)
    for (index, key) in scroll.buttons.enumerated() {
      XCTAssertEqual(key.frame.height, scroll.bounds.height / 3, accuracy: 0.5, five[index])
      XCTAssertGreaterThanOrEqual(key.frame.height, NineKeySidebar.minRowHeight, five[index])
      XCTAssertEqual(key.frame.width, scroll.bounds.width, accuracy: 0.5, five[index])
      XCTAssertEqual(key.accessibilityIdentifier, "nineKeySidebarSymbol\(index)")
      XCTAssertEqual(key.accessibilityLabel, "符号 \(five[index])")
      XCTAssertTrue(scroll.touchesShouldCancel(in: key), "a drag that starts on a symbol scrolls")
    }
    XCTAssertGreaterThan(scroll.contentSize.height, scroll.bounds.height)
    XCTAssertFalse(descendants(sidebar).contains { ($0 as? UIButton)?.configuration?.title == "，" && shown($0) })
    // 右列的 ⌫、分词、！ 仍与九宫格三行对齐。
    for (index, identifier) in ["nineKeyDelete", "nineKeyMiddleKey", "nineKeyClosingMark"].enumerated() {
      let key = try button(identifier, in: controller)
      let row = try button("nineKey\(index * 3 + 3)", in: controller)
      XCTAssertEqual(key.convert(key.bounds, to: controller.view).midY, row.convert(row.bounds, to: controller.view).midY,
                     accuracy: 0.5, identifier)
    }
    controller.viewDidDisappear(false)

    XCTAssertTrue(write(TouchKeyLayoutStyle(nineKey: .standard, nineKeySidebar: ["、", "；"])))
    let short = keyboard()
    let shortScroll = try XCTUnwrap(try view("nineKeyCustomSidebar", in: short) as? NineKeySidebarScrollView)
    XCTAssertEqual(shortScroll.visibleRows, 2)
    for key in shortScroll.buttons { XCTAssertEqual(key.frame.height, shortScroll.bounds.height / 2, accuracy: 0.5) }
    XCTAssertEqual(shortScroll.contentSize.height, shortScroll.bounds.height, accuracy: 0.5)
    short.viewDidDisappear(false)
  }

  /// 右侧大回车加自定义字母表：符号栏照用户的表画，末尾不接 ！；回车照样伸下来占右列第三格。
  func testTallReturnWithACustomTableAppendsNoExclamation() throws {
    select(.nineKey)
    XCTAssertTrue(write(TouchKeyLayoutStyle(nineKey: .tallReturn, nineKeySidebar: ["、", "；"])))
    let controller = keyboard()
    XCTAssertEqual(sidebarMarks(try view("nineKeySidebar", in: controller)).map(\.title), ["、", "；"])
    XCTAssertFalse(shown(try button("nineKeySidebarClosingMark", in: controller)))
    XCTAssertTrue(shown(try button("tallReturnKey", in: controller)))
    controller.viewDidDisappear(false)
  }

  /// 数字层改排原生 4×3 后左侧栏整体隐藏：自定义的数字层符号表不再画在键盘上（九键字母层的表见 testSidebarTables* 系列用例）。
  func testDigitSidebarIsHiddenOnTheNativeNumberLayer() async throws {
    for scheme in [ChineseInputScheme.nineKey, .quanpin] {
      let label = scheme.rawValue
      select(scheme)
      XCTAssertTrue(write(TouchKeyLayoutStyle(digitSidebar: ["=", "%", "(", ")", "（）"])), label)
      let controller = keyboard()
      try button("layoutToggleButton", in: controller).sendActions(for: .primaryActionTriggered)
      try layoutAtRequestedHeight(controller)
      let isShown: (String) -> Bool = { id in
        self.descendants(controller.view).contains { $0.accessibilityIdentifier == id && self.shown($0) }
      }
      XCTAssertFalse(isShown("nineKeySidebar"), label)
      XCTAssertFalse(isShown("numberPadOperatorScroll"), label)
      XCTAssertFalse(isShown("numberPadMoreSymbols"), label)
      XCTAssertFalse(isShown("numberPadSymbolPanelKey"), label)
      try await restyle(controller, TouchKeyLayoutStyle(), label) {
        !isShown("nineKeySidebar")
      }
      controller.viewDidDisappear(false)
    }
  }

  /// 非九宫格键面打开横向 1…0 数字符号层后，输入行为同样一致：英文按字面写出数字和小数点；韩文正在拼的音节原样上屏后接上数字；本地模式里 Engine 当拼写的数字交给会话，不写进文档，也不结束本地模式。
  func testNumberPadTypesInTheNewlyCoveredLayouts() throws {
    let document = SidebarDocument()
    try attach(document)
    XCTAssertTrue(write(TouchKeyLayoutStyle()))

    // 英文：从全拼切到英文后按 123，进入横向 1…0 层。
    select(.quanpin)
    var controller = keyboard()
    if try button("bottomLanguageKey", in: controller).accessibilityValue != "英文输入" {
      try button("bottomLanguageKey", in: controller).sendActions(for: .primaryActionTriggered)
    }
    try button("layoutToggleButton", in: controller).sendActions(for: .primaryActionTriggered)
    try layoutAtRequestedHeight(controller)
    for id in ["symbolLayerKey0_0", "symbolLayerKey0_4", "symbolLayerKey0_9"] {
      try button(id, in: controller).sendActions(for: .primaryActionTriggered)
    }
    XCTAssertEqual(document.text, "150")
    try XCTUnwrap(descendants(controller.view).first { $0.accessibilityLabel == "符号 ." && shown($0) } as? UIButton)
      .sendActions(for: .primaryActionTriggered)
    XCTAssertEqual(document.text, "150.", "the horizontal symbol layer period types '.'")
    try button("bottomLanguageKey", in: controller).sendActions(for: .primaryActionTriggered)
    controller.viewDidDisappear(false)

    // 韩文：ㅎ ㅏ 拼成「하」，在横向 1…0 层上按 1 先把它原样上屏再写 1；使用 ASCII 标点，返回键为 ABC。
    document.text = ""
    select(.korean)
    if InputSchemePreference.scheme == .korean {
      controller = keyboard()
      if try button("bottomLanguageKey", in: controller).accessibilityValue == "英文输入" {
        try button("bottomLanguageKey", in: controller).sendActions(for: .primaryActionTriggered)
      }
      for letter in ["G", "K"] {
        let label = "字母 \(DubeolsikKeyLayout.keycap(for: letter, shifted: false) ?? letter)"
        try XCTUnwrap(descendants(controller.view).first { $0.accessibilityLabel == label } as? UIButton, label)
          .sendActions(for: .primaryActionTriggered)
      }
      try button("layoutToggleButton", in: controller).sendActions(for: .primaryActionTriggered)
      try layoutAtRequestedHeight(controller)
      XCTAssertEqual(try button("layoutToggleButton", in: controller).configuration?.title, "ABC")
      try button("symbolLayerKey0_0", in: controller).sendActions(for: .primaryActionTriggered)
      XCTAssertEqual(document.text, "하1")
      XCTAssertNotNil(descendants(controller.view).first { $0.accessibilityLabel == "符号 !" && shown($0) })
      controller.viewDidDisappear(false)
    }

    // 本地模式：U 模式把数字当码点的拼写，交给会话，不写进文档，横向 1…0 层还在。
    document.text = ""
    select(.quanpin)
    controller = keyboard()
    if try button("bottomLanguageKey", in: controller).accessibilityValue == "英文输入" {
      try button("bottomLanguageKey", in: controller).sendActions(for: .primaryActionTriggered)
    }
    controller.openLocalInputMode("U")
    try button("layoutToggleButton", in: controller).sendActions(for: .primaryActionTriggered)
    try layoutAtRequestedHeight(controller)
    XCTAssertEqual(try button("layoutToggleButton", in: controller).configuration?.title, "ABC")
    for id in ["symbolLayerKey0_3", "symbolLayerKey0_9"] {
      try button(id, in: controller).sendActions(for: .primaryActionTriggered)
    }
    XCTAssertEqual(document.text, "", "the code point digits stay in the composition")
    let codePoint = try button("preeditButton", in: controller).accessibilityValue ?? ""
    XCTAssertTrue(codePoint.contains("40"), codePoint)
    XCTAssertFalse(try button("exitLocalModeButton", in: controller).isHidden)
    XCTAssertTrue(shown(try button("symbolLayerKey0_3", in: controller)))
    try button("exitLocalModeButton", in: controller).sendActions(for: .primaryActionTriggered)
    controller.viewDidDisappear(false)
  }

  /// 自定义表的项按字面上屏，不经 Engine 的标点路由：先结束组字，表项正好是一对成对符号时光标退到两者中间，其余的项不动光标。字母层和数字层都一样。
  func testCustomSidebarItemsTypeLiterally() throws {
    let document = SidebarDocument()
    try attach(document)
    select(.nineKey)
    XCTAssertTrue(write(TouchKeyLayoutStyle(nineKey: .standard, nineKeySidebar: ["（）", "、", ":-)"], digitSidebar: ["()", "="])))
    let controller = keyboard()
    try button("nineKeySidebarSymbol0", in: controller).sendActions(for: .primaryActionTriggered)
    XCTAssertEqual(document.text, "（）")
    XCTAssertEqual(document.caretMoves, [-1], "the caret sits between the pair")
    try button("nineKeySidebarSymbol2", in: controller).sendActions(for: .primaryActionTriggered)
    XCTAssertEqual(document.text, "（）:-)", "typed as it is, not as full-width marks")
    XCTAssertEqual(document.caretMoves, [-1])
    // 组字中点一项：组字按首选上屏，再接上这一项。
    let idlePreedit = try button("preeditButton", in: controller).accessibilityValue
    try button("nineKey6", in: controller).sendActions(for: .primaryActionTriggered)
    try button("nineKey4", in: controller).sendActions(for: .primaryActionTriggered)
    XCTAssertFalse((try button("preeditButton", in: controller).accessibilityValue ?? "").isEmpty, "typing opens a composition")
    try button("nineKeySidebarSymbol1", in: controller).sendActions(for: .primaryActionTriggered)
    controller.view.layoutIfNeeded()
    XCTAssertEqual(try button("preeditButton", in: controller).accessibilityValue, idlePreedit, "the composition ends")
    XCTAssertTrue(document.text.hasSuffix("、"))
    try button("layoutToggleButton", in: controller).sendActions(for: .primaryActionTriggered)
    try layoutAtRequestedHeight(controller)
    try button("numberPadSidebarSymbol0", in: controller).sendActions(for: .primaryActionTriggered)
    XCTAssertTrue(document.text.hasSuffix("、()"))
    XCTAssertEqual(document.caretMoves, [-1, -1])
    try button("numberPadSidebarSymbol1", in: controller).sendActions(for: .primaryActionTriggered)
    XCTAssertTrue(document.text.hasSuffix("、()="))
    XCTAssertEqual(document.caretMoves, [-1, -1])
    controller.viewDidDisappear(false)
  }

  /// 半角语境的数字九宫格左列：出厂表的四个运算符之后按 `@ : ; ( ) ' " $` 的顺序追加半角符号，表里已有的跳过、不挪位置；中文（和日文）不追加；用户自定义过数字层的表时原样用用户的表，什么语境都不追加。追加的项读作「符号 …」，按数字页的路径原样上屏，英文邮箱里的 `@` 由此在键盘层上。
  func testAsciiNumberPadSidebarAppendsHalfWidthSymbols() throws {
    let extras = ["@", ":", ";", "(", ")", "'", "\"", "$"]
    XCTAssertEqual(NineKeySidebar.asciiDigitExtras, extras)
    XCTAssertEqual(NineKeySidebar.appendingAsciiDigitExtras(to: ["+", "(", "@"]), ["+", "(", "@", ":", ";", ")", "'", "\"", "$"],
                   "items already in the table are skipped and keep their place")
    XCTAssertEqual(TouchKeyLayoutStyle().numberPadSidebarSymbols(ascii: true), ["+", "-", "*", "/"] + extras)
    XCTAssertEqual(TouchKeyLayoutStyle().numberPadSidebarSymbols(ascii: false), ["+", "-", "*", "/"])
    XCTAssertEqual(TouchKeyLayoutStyle(digitSidebar: ["=", "@"]).numberPadSidebarSymbols(ascii: true), ["=", "@"],
                   "a custom table is used as it is")

    let document = SidebarDocument()
    try attach(document)
    XCTAssertTrue(write(TouchKeyLayoutStyle()))
    select(.quanpin)
    func openSymbolLayer(english: Bool) throws -> KeyboardViewController {
      let controller = keyboard()
      if try (button("bottomLanguageKey", in: controller).accessibilityValue == "英文输入") != english {
        try button("bottomLanguageKey", in: controller).sendActions(for: .primaryActionTriggered)
      }
      try button("layoutToggleButton", in: controller).sendActions(for: .primaryActionTriggered)
      try layoutAtRequestedHeight(controller)
      return controller
    }

    // 英文横向 1…0 符号层与 #+= 页直接提供全部半角符号与运算符，按字面上屏。
    let controller = try openSymbolLayer(english: true)
    let firstPageMarks = ["@", ":", ";", "(", ")", "'", "\"", "$", "-", "/"]
    let secondPageMarks = ["+", "*"]
    let firstButton = try button("symbolLayerKey0_0", in: controller)
    func visibleMark(_ symbol: String) throws -> UIButton {
      try XCTUnwrap(descendants(controller.view).compactMap { $0 as? UIButton }.first {
        $0.accessibilityLabel == "符号 \(symbol)" && shown($0)
      }, symbol)
    }
    for symbol in firstPageMarks {
      let key = try visibleMark(symbol)
      XCTAssertEqual(key.bounds.height, firstButton.bounds.height, accuracy: 0.5, symbol)
      key.sendActions(for: .primaryActionTriggered)
    }
    try button("symbolLayerToggle", in: controller).sendActions(for: .primaryActionTriggered)
    try layoutAtRequestedHeight(controller)
    for symbol in secondPageMarks {
      try visibleMark(symbol).sendActions(for: .primaryActionTriggered)
    }
    XCTAssertEqual(document.text, (firstPageMarks + secondPageMarks).joined(), "typed as drawn, half-width")
    XCTAssertEqual(document.caretMoves, [], "typed one by one, the caret stays at the end")
    // 切回中文，切换到全角 #+= 与横向 1…0 符号层。
    try button("bottomLanguageKey", in: controller).sendActions(for: .primaryActionTriggered)
    try layoutAtRequestedHeight(controller)
    XCTAssertNotNil(try? visibleMark("《"))
    try button("symbolLayerToggle", in: controller).sendActions(for: .primaryActionTriggered)
    try layoutAtRequestedHeight(controller)
    XCTAssertTrue(shown(try button("symbolLayerKey0_0", in: controller)))
    XCTAssertEqual(try button("symbolLayerKey0_0", in: controller).configuration?.title, "1")
    XCTAssertNotNil(try? visibleMark("。"))
    controller.viewDidDisappear(false)
    XCTAssertTrue(write(TouchKeyLayoutStyle()))
  }

  /// 藏文的组字跨数字层存活：进数字层、回字母层，正在组的威利转写原样保留，空格照常上屏加音节点。
  /// 数字层改排原生 4×3 后，数字侧栏（连同左列的 `'`）不再出现；组字中收进 `'` 的入口由后续决定恢复。
  func testTibetanCompositionSurvivesTheNativeNumberLayer() throws {
    select(.tibetan)
    guard InputSchemePreference.scheme == .tibetan else { return }
    let document = SidebarDocument()
    try attach(document)
    XCTAssertTrue(write(TouchKeyLayoutStyle()))
    let controller = keyboard()
    if try button("bottomLanguageKey", in: controller).accessibilityValue == "英文输入" {
      try button("bottomLanguageKey", in: controller).sendActions(for: .primaryActionTriggered)
    }
    func letters(_ word: String) throws {
      for letter in word {
        try XCTUnwrap(descendants(controller.view).first { $0.accessibilityLabel == "字母 \(letter.uppercased())" } as? UIButton,
                      String(letter)).sendActions(for: .primaryActionTriggered)
      }
    }
    try letters("dga")
    XCTAssertFalse(controller.inlineMarkedText.isEmpty, "the composition goes on")
    try button("layoutToggleButton", in: controller).sendActions(for: .primaryActionTriggered)
    try layoutAtRequestedHeight(controller)
    XCTAssertFalse(controller.inlineMarkedText.isEmpty, "entering the native number layer keeps the composition")
    try button("layoutToggleButton", in: controller).sendActions(for: .primaryActionTriggered)
    try layoutAtRequestedHeight(controller)
    try button("spaceKey", in: controller).sendActions(for: .primaryActionTriggered)
    XCTAssertEqual(document.text, "\u{0F51}\u{0F42}\u{0F0B}", "dga committed with the tsheg after the round trip")
    controller.viewDidDisappear(false)
    select(.quanpin)
  }

  /// 大千注音的 123 直接打开每排十键的共享符号行（首排为横向 1…0）：键按键面直接写出，`1` 不当作注音键 ㄅ；底行的切换键印「注」、回到注音键盘。测试宿主没带注音词库时跳过。
  func testDachenMoreSymbolsAreTheSharedRowsAndReturnToTheNumberPad() throws {
    select(.zhuyin)
    guard InputSchemePreference.scheme == .zhuyin else { return }
    let document = SidebarDocument()
    try attach(document)
    XCTAssertTrue(write(TouchKeyLayoutStyle()))
    let controller = keyboard()
    if try button("bottomLanguageKey", in: controller).accessibilityValue == "英文输入" {
      try button("bottomLanguageKey", in: controller).sendActions(for: .primaryActionTriggered)
    }
    let toggle = try button("layoutToggleButton", in: controller)
    toggle.sendActions(for: .primaryActionTriggered)
    try layoutAtRequestedHeight(controller)
    XCTAssertFalse(descendants(controller.view).contains { $0.accessibilityIdentifier == "nineKey1" && shown($0) })
    XCTAssertFalse(descendants(controller.view).contains { $0.accessibilityIdentifier == "symbolLayerRow0" && shown($0) }, "not the design #+= layer")
    XCTAssertEqual(toggle.configuration?.title, "注")
    for symbol in ["1", "@", "-"] {
      try XCTUnwrap(descendants(controller.view).first { $0.accessibilityLabel == "符号 \(symbol)" && shown($0) } as? UIButton, symbol)
        .sendActions(for: .primaryActionTriggered)
    }
    XCTAssertEqual(document.text, "1@-", "the shared rows type what they show, not bopomofo")
    XCTAssertEqual(controller.inlineMarkedText, "")
    attach(controller, "大千 123 共享符号行")
    toggle.sendActions(for: .primaryActionTriggered)
    try layoutAtRequestedHeight(controller)
    XCTAssertEqual(toggle.configuration?.title, "123")
    XCTAssertTrue(shown(try view("zhuyinKeyq", in: controller)), "back on the Dachen keys")
    controller.viewDidDisappear(false)
    select(.quanpin)
  }

  /// 符号栏里显示着的键，自上而下，帧换算到符号栏里。
  private func sidebarMarks(_ sidebar: UIView) -> [(title: String, frame: CGRect)] {
    descendants(sidebar).compactMap { $0 as? UIButton }.filter { shown($0) }
      .map { ($0.configuration?.title ?? "", $0.convert($0.bounds, to: sidebar)) }
      .sorted { $0.frame.minY < $1.frame.minY }
  }

  /// 内存里的一份文档：测试宿主里的 `textDocumentProxy` 没有文档，上屏看不到（见 `EmailSuffixKeyboardTests`）。光标总在末尾，`adjustTextPosition` 只记下挪了几格。`text` 只放已上屏的文字，标记文本另记在 `marked`，取消标记时并进 `text`，插入时被替换掉，与系统文本框相同。
  @MainActor
  private final class SidebarDocument: NSObject, UITextDocumentProxy {
    var text = ""
    var marked = ""
    var caretMoves: [Int] = []
    var documentContextBeforeInput: String? { text }
    var documentContextAfterInput: String? { nil }
    var selectedText: String? { nil }
    var documentInputMode: UITextInputMode? { nil }
    var documentIdentifier = UUID()
    var hasText: Bool { !text.isEmpty }
    func insertText(_ inserted: String) { marked = ""; text += inserted }
    func deleteBackward() { if !text.isEmpty { text.removeLast() } }
    func adjustTextPosition(byCharacterOffset offset: Int) { caretMoves.append(offset) }
    func setMarkedText(_ markedText: String, selectedRange: NSRange) { marked = markedText }
    func unmarkText() {
      text += marked
      marked = ""
    }
  }

  private static let proxySelector = #selector(getter: UIInputViewController.textDocumentProxy)

  /// 让 `KeyboardViewController` 的 `textDocumentProxy` 返回 `document`，用例结束时换回父类的实现。
  private func attach(_ document: SidebarDocument) throws {
    let inherited = try XCTUnwrap(class_getInstanceMethod(UIInputViewController.self, Self.proxySelector))
    let original = method_getImplementation(inherited)
    let block: @convention(block) (AnyObject) -> AnyObject = { _ in document }
    let replacement = imp_implementationWithBlock(block)
    if !class_addMethod(KeyboardViewController.self, Self.proxySelector, replacement, method_getTypeEncoding(inherited)) {
      method_setImplementation(try XCTUnwrap(class_getInstanceMethod(KeyboardViewController.self, Self.proxySelector)), replacement)
    }
    addTeardownBlock {
      if let own = class_getInstanceMethod(KeyboardViewController.self, Self.proxySelector) {
        method_setImplementation(own, original)
      }
      imp_removeBlock(replacement)
    }
  }

  // MARK: - 中/英键放在空格左边（#10228）

  /// 读法：只有恰好写着字符串 `left` 时在空格左边，缺键、`right`、不认识的字符串和不是字符串的值都在右边，与 client-core 的宽松读取和 Android、鸿蒙的宿主读法相同。线上写法和设置页文字三端逐字相同。
  func testLanguageKeySideParsing() {
    XCTAssertEqual(TouchKeyLayoutStyle().languageKeySide, .right)
    XCTAssertEqual(TouchKeyLayoutStyle(in: ["touch_language_key_side": "left"]).languageKeySide, .left)
    for value: Any in ["right", "middle", "LEFT", 1, true, ["left"]] {
      XCTAssertEqual(TouchKeyLayoutStyle(in: ["touch_language_key_side": value]).languageKeySide, .right, "\(value)")
    }
    XCTAssertEqual(TouchKeyLayoutStyle(in: [:]).languageKeySide, .right)
    XCTAssertEqual(TouchKeyLayoutStyle.languageKeySideDocumentKey, "touch_language_key_side")
    XCTAssertEqual(TouchLanguageKeySide.allCases.map(\.rawValue), ["right", "left"])
    XCTAssertEqual(TouchKeyLayoutOffering.languageLeftTitle, "中/英键放在空格左边")
    XCTAssertEqual(TouchKeyLayoutOffering.languageLeftSubtitle, "中/英 排到空格左边，逗号、句号仍紧挨空格。")
  }

  /// 保存：打开写 `left`，关上写 `right`、由 client-core 从文档里省掉；文档接受了才更新镜像，其余各项不动。
  func testLanguageKeySideSaving() throws {
    let state = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: state, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: state) }
    _ = MetasequoiaInputSessionBridge(stateRoot: state)
    XCTAssertTrue(TouchKeyLayoutStyle.save(nineKey: .emoji, stateRoot: state))
    XCTAssertTrue(TouchKeyLayoutStyle.save(languageKeySide: .left, stateRoot: state))
    var document = try XCTUnwrap(MetasequoiaInputSessionBridge.loadSharedPreferences(stateRoot: state))
    XCTAssertEqual(document["touch_language_key_side"] as? String, "left")
    XCTAssertEqual(TouchKeyLayoutStyle(in: document), TouchKeyLayoutStyle(nineKey: .emoji, languageKeySide: .left))
    XCTAssertEqual(TouchKeyLayoutStyle.mirrored.languageKeySide, .left)
    XCTAssertTrue(TouchKeyLayoutStyle.save(languageKeySide: .right, stateRoot: state))
    document = try XCTUnwrap(MetasequoiaInputSessionBridge.loadSharedPreferences(stateRoot: state))
    XCTAssertNil(document["touch_language_key_side"], "the default is not written")
    XCTAssertEqual(TouchKeyLayoutStyle.mirrored.languageKeySide, .right)
    XCTAssertEqual(TouchKeyLayoutStyle(in: document), TouchKeyLayoutStyle(nineKey: .emoji))
    // 镜像跟着文档走。
    TouchKeyLayoutStyle.mirror(["touch_language_key_side": "left"])
    XCTAssertEqual(TouchKeyLayoutStyle.mirrored, TouchKeyLayoutStyle(languageKeySide: .left))
  }

  /// 规格第 2.4 节的每一行：中/英越过它左边紧挨着的那一串空格、0、逗号、句号，排到这一串的最左边；份额不变、只换次序；没有中/英（隐藏中/英键）时原样返回；再排一次不变。地球键照旧紧跟 123 或互换后的 123。
  func testLanguageBeforeSpaceTables() {
    let move: ([TouchBottomRowLayout.Key]) -> [TouchBottomRowLayout.Key] = TouchBottomRowLayout.languageBeforeSpace
    func slots(_ keys: [TouchBottomRowLayout.Key]) -> [Slot] { move(keys).map(\.slot) }
    // 中文 26 键四种样式，互换前后。
    XCTAssertEqual(slots(TouchBottomRowLayout.twentySixKey(.standard, globe: false)), [.layer, .language, .space, .comma, .returnKey])
    XCTAssertEqual(slots(TouchBottomRowLayout.twentySixKey(.commaPeriod, globe: false)),
                   [.layer, .symbols, .language, .comma, .space, .period, .returnKey])
    XCTAssertEqual(slots(TouchBottomRowLayout.twentySixKey(.longSpace, globe: false)), [.layer, .language, .comma, .space, .returnKey])
    XCTAssertEqual(slots(TouchBottomRowLayout.twentySixKey(.emoji, globe: false)), [.layer, .emoji, .language, .space, .comma, .returnKey])
    XCTAssertEqual(slots(TouchBottomRowLayout.symbolFirst(TouchBottomRowLayout.twentySixKey(.standard, globe: false))),
                   [.layer, .language, .space, .comma, .returnKey])
    XCTAssertEqual(slots(TouchBottomRowLayout.symbolFirst(TouchBottomRowLayout.twentySixKey(.commaPeriod, globe: true))),
                   [.symbols, .layer, .globe, .language, .comma, .space, .period, .returnKey])
    XCTAssertEqual(slots(TouchBottomRowLayout.twentySixKey(.standard, globe: true)),
                   [.layer, .globe, .language, .space, .comma, .returnKey])
    // 14 / 18 键。
    XCTAssertEqual(slots(TouchBottomRowLayout.letterGrid(.standard, globe: false)), [.layer, .language, .comma, .space, .period, .returnKey])
    XCTAssertEqual(slots(TouchBottomRowLayout.letterGrid(.longSpace, globe: false)), [.layer, .language, .comma, .space, .returnKey])
    XCTAssertEqual(slots(TouchBottomRowLayout.letterGrid(.emoji, globe: false)), [.layer, .emoji, .language, .space, .comma, .returnKey])
    // 九键外框：标准、九键双拼的 0、底栏带标点、表情键。
    XCTAssertEqual(slots(TouchBottomRowLayout.nineKey(.standard, globe: false)), [.symbols, .layer, .language, .space, .returnKey])
    XCTAssertEqual(slots(TouchBottomRowLayout.nineKey(.standard, globe: false, zero: true)),
                   [.symbols, .layer, .language, .space, .zero, .returnKey])
    XCTAssertEqual(slots(TouchBottomRowLayout.nineKey(.commaPeriod, globe: false)),
                   [.symbols, .layer, .language, .comma, .space, .period, .returnKey])
    XCTAssertEqual(slots(TouchBottomRowLayout.nineKey(.emoji, globe: false)), [.symbols, .layer, .emoji, .language, .space, .returnKey])
    // 右侧大回车：符 和回车不动，九宫格下方 123 | 中 | 空格。数字层不跟样式（原生底排，见 numberPadNative 的断言）。
    XCTAssertEqual(slots(TouchBottomRowLayout.nineKeyTallReturn(globe: false)), [.symbols, .layer, .language, .space, .returnKey])
    XCTAssertEqual(slots(TouchBottomRowLayout.nineKeyTallReturn(globe: true, zero: true)),
                   [.symbols, .layer, .globe, .language, .space, .zero, .returnKey])

    var rows: [[TouchBottomRowLayout.Key]] = []
    for globe in [false, true] {
      for language in [true, false] {
        rows += TouchTwentySixKeyStyle.allCases.map { TouchBottomRowLayout.twentySixKey($0, globe: globe, language: language) }
        rows += TouchFourteenKeyStyle.allCases.map { TouchBottomRowLayout.letterGrid($0, globe: globe, language: language) }
        rows += TouchNineKeyStyle.allCases.flatMap { style in
          [false, true].map { TouchBottomRowLayout.nineKey(style, globe: globe, zero: $0, language: language) }
        }
        rows += [TouchBottomRowLayout.nineKeyTallReturn(globe: globe, language: language)]
        rows += [TouchBottomRowLayout.numberPadNative(globe: globe)]
      }
    }
    for row in rows {
      let moved = move(row)
      let label = "\(row.map(\.slot.rawValue))"
      XCTAssertEqual(moved.count, row.count, label)
      XCTAssertEqual(Set(moved), Set(row), "\(label) keeps every key with its share")
      XCTAssertEqual(move(moved), moved, "\(label) is stable")
      guard let language = moved.firstIndex(where: { $0.slot == .language }) else {
        XCTAssertEqual(moved, row, "\(label) without 中/英 is unchanged")
        continue
      }
      // 中/英右边紧接着的是空格、0 或标点；左边的不是。
      XCTAssertTrue(TouchBottomRowLayout.languageRunSlots.contains(moved[language + 1].slot), label)
      XCTAssertFalse(language > 0 && TouchBottomRowLayout.languageRunSlots.contains(moved[language - 1].slot), label)
      // 除了中/英，其余键的相对次序不变。
      XCTAssertEqual(moved.filter { $0.slot != .language }, row.filter { $0.slot != .language }, label)
    }
    // 中/英左边紧挨的不是这四种键时原样返回。
    let notBesideSpace = [TouchBottomRowLayout.Key(.layer, 1.25), TouchBottomRowLayout.Key(.language, 1.05),
                          TouchBottomRowLayout.Key(.space, 4), TouchBottomRowLayout.Key(.returnKey, 1.9)]
    XCTAssertEqual(move(notBesideSpace), notBesideSpace)
  }

  /// 预览：中/英键放在空格左边时三类底行都照键盘重排，在样式高亮之外再高亮中/英；隐藏了中/英键时底行与右边时相同。
  func testSettingsPreviewFollowsTheLanguageKeySide() {
    let styles = TouchTwentySixKeyStyle.allCases.flatMap { twentySix in
      TouchNineKeyStyle.allCases.flatMap { nine in
        [false, true].map { TouchKeyLayoutStyle(twentySixKey: twentySix, fourteenKey: .emoji, nineKey: nine, symbolFirst: $0) }
      }
    }
    for right in styles {
      var left = right
      left.languageKeySide = .left
      for kind in TouchKeyLayoutKind.allCases {
        let label = "\(kind.rawValue) \(right)"
        XCTAssertEqual(kind.bottomRow(left), TouchBottomRowLayout.languageBeforeSpace(kind.bottomRow(right)), label)
        XCTAssertEqual(kind.bottomRow(left, language: false), kind.bottomRow(right, language: false), "\(label) hidden 中/英")
        let hasLanguage = kind.bottomRow(left).contains { $0.slot == .language }
        let expectedHighlighted = hasLanguage ? kind.highlightedSlots(right).union([.language]) : kind.highlightedSlots(right)
        XCTAssertEqual(kind.highlightedSlots(left), expectedHighlighted, label)
        XCTAssertTrue(kind.highlightedSlots(left).isSubset(of: Set(kind.bottomRow(left).map(\.slot))), label)
        XCTAssertFalse(kind.highlightedSlots(right).contains(.language), label)
      }
    }
    // 右侧大回车 + 左：高亮回车和中/英。
    let tall = TouchKeyLayoutStyle(nineKey: .tallReturn, languageKeySide: .left)
    XCTAssertEqual(TouchKeyLayoutKind.nineKey.highlightedSlots(tall), [.returnKey, .language])
    XCTAssertEqual(TouchKeyLayoutKind.nineKey.bottomRow(tall).map(\.slot), [.symbols, .layer, .language, .space, .returnKey])
  }

  /// 统计热力图跟着画：26 键和九键（含右侧大回车）的底行与键盘同一次序，键的 id 和宽度不变。
  func testHeatmapFollowsTheLanguageKeySide() {
    let left = TouchKeyLayoutStyle(twentySixKey: .standard, languageKeySide: .left)
    XCTAssertEqual(TypingKeyHeatmap.letterRows(for: left).last?.map(\.id),
                   [TypingKeyID.layer, TypingKeyID.language, TypingKeyID.space, TypingKeyID.quickPunctuation, TypingKeyID.enter])
    XCTAssertEqual(Set(TypingKeyHeatmap.letterRows(for: left).last!.map(\.width)),
                   Set(TypingKeyHeatmap.letterRows(for: TouchKeyLayoutStyle(twentySixKey: .standard)).last!.map(\.width)))
    let lokeyLeft = TouchKeyLayoutStyle(twentySixKey: .lokey, languageKeySide: .left)
    XCTAssertEqual(TypingKeyHeatmap.letterRows(for: lokeyLeft).last?.map(\.id),
                   [TypingKeyID.layer, TypingKeyID.language, TypingKeyID.space, TypingKeyID.enter])
    XCTAssertEqual(TypingKeyHeatmap.nineKeyBottomCells(for: .standard, languageLeft: true).map(\.id),
                   [TypingKeyID.symbol, TypingKeyID.layer, TypingKeyID.language, TypingKeyID.space, TypingKeyID.enter])
    XCTAssertEqual(TypingKeyHeatmap.nineKeyBottomCells(for: .tallReturn, languageLeft: true).map(\.id),
                   [TypingKeyID.symbol, TypingKeyID.layer, TypingKeyID.language, TypingKeyID.space, TypingKeyID.enter])
    XCTAssertEqual(TypingKeyHeatmap.cells(nineKey: true, style: TouchKeyLayoutStyle(languageKeySide: .left)).suffix(5).map(\.id),
                   TypingKeyHeatmap.nineKeyBottomCells(for: .standard, languageLeft: true).map(\.id))
    XCTAssertEqual(TypingKeyHeatmap.nineKeyBottomCells(for: .emoji), TypingKeyHeatmap.nineKeyBottomCells(for: .emoji, languageLeft: false))
  }

  /// 真键盘：中/英键放在空格左边时，中文 26 键四种样式（含互换）、英文 26 键、14 键、九键各样式、右侧大回车、九键自己的数字层、借来的数字九宫格三种空格位置和手写，底行的可见键序照规则，每个键的宽度与右边时相同；隐藏了中/英键时与右边时逐键相同；回车不再把左边让给中/英。
  func testLanguageLeftOnTheRealKeyboard() throws {
    /// 同一块键面在右、左两种偏好下的可见底行；`prepare` 把新建的键盘带到要比的那一层。
    func rows(_ style: TouchKeyLayoutStyle, _ label: String,
              prepare: (KeyboardViewController) throws -> Void = { _ in }) throws -> (right: [(slot: Slot, width: CGFloat)], left: [(slot: Slot, width: CGFloat)]) {
      var right = style
      right.languageKeySide = .right
      var left = style
      left.languageKeySide = .left
      XCTAssertTrue(write(right))
      var controller = keyboard()
      try prepare(controller)
      let before = visibleBottomRow(controller)
      controller.viewDidDisappear(false)
      XCTAssertTrue(write(left))
      controller = keyboard()
      try prepare(controller)
      let after = visibleBottomRow(controller)
      attach(controller, "中/英在空格左边 \(label)")
      controller.viewDidDisappear(false)
      return (before, after)
    }
    /// 左边时的可见键序是右边时的键序套上规则，键宽逐键相同。
    func assertMoved(_ row: (right: [(slot: Slot, width: CGFloat)], left: [(slot: Slot, width: CGFloat)]), _ label: String,
                     file: StaticString = #filePath, line: UInt = #line) {
      let expected = TouchBottomRowLayout.languageBeforeSpace(row.right) { $0.slot }
      XCTAssertEqual(row.left.map(\.slot), expected.map(\.slot), label, file: file, line: line)
      XCTAssertNotEqual(row.left.map(\.slot), row.right.map(\.slot), "\(label) moves 中/英", file: file, line: line)
      for key in row.right {
        guard let width = row.left.first(where: { $0.slot == key.slot })?.width else {
          XCTFail("\(label) lost \(key.slot.rawValue)", file: file, line: line)
          continue
        }
        XCTAssertEqual(width, key.width, accuracy: 1, "\(label) \(key.slot.rawValue) keeps its width", file: file, line: line)
      }
    }
    let toNumbers: (KeyboardViewController) throws -> Void = { controller in
      try self.button("layoutToggleButton", in: controller).sendActions(for: .primaryActionTriggered)
      try self.layoutAtRequestedHeight(controller)
    }

    select(.quanpin)
    for style in TouchTwentySixKeyStyle.allCases {
      for symbolFirst in [false, true] {
        let label = "26 键 \(style.rawValue) symbolFirst=\(symbolFirst)"
        let row = try rows(TouchKeyLayoutStyle(twentySixKey: style, symbolFirst: symbolFirst), label)
        if style == .lokey {
          // iOS 原生（lokey）样式默认已把中/英键排在空格左边，languageKeySide 偏好不改变底行顺序。
          XCTAssertEqual(row.left.map(\.slot), row.right.map(\.slot), label)
          XCTAssertTrue(row.left.contains { $0.slot == .language }, label)
        } else {
          assertMoved(row, label)
        }
        let globe = row.right.contains { $0.slot == .globe }
        let table = TouchBottomRowLayout.twentySixKey(style, globe: globe)
        XCTAssertEqual(row.left.map(\.slot),
                       TouchBottomRowLayout.languageBeforeSpace(symbolFirst ? TouchBottomRowLayout.symbolFirst(table) : table).map(\.slot), label)
      }
    }
    // 英文 26 键：中/英在 空格 左边。
    let english = try rows(TouchKeyLayoutStyle(twentySixKey: .standard), "英文 26 键") { controller in
      try self.button("bottomLanguageKey", in: controller).sendActions(for: .primaryActionTriggered)
      controller.view.layoutIfNeeded()
    }
    assertMoved(english, "英文 26 键")
    let globe = english.right.contains { $0.slot == .globe }
    XCTAssertEqual(english.left.map(\.slot), [.layer] + (globe ? [.globe] : []) + [.language, .space, .returnKey])
    // 全拼横向 1…0 数字符号层：底行没有中/英，languageKeySide 偏好不起作用（键序与 .right 相同）。
    let borrowedDigits = try rows(TouchKeyLayoutStyle(), "全拼横向数字符号层", prepare: toNumbers)
    XCTAssertEqual(borrowedDigits.left.map(\.slot), borrowedDigits.right.map(\.slot), "全拼横向数字符号层")
    // 隐藏中/英键：偏好不起作用。
    KeyboardLayoutPreference.hideLanguageKey = true
    for style in [TouchTwentySixKeyStyle.standard, .commaPeriod] {
      let row = try rows(TouchKeyLayoutStyle(twentySixKey: style), "隐藏中/英 \(style.rawValue)")
      XCTAssertEqual(row.left.map(\.slot), row.right.map(\.slot), style.rawValue)
      XCTAssertFalse(row.left.contains { $0.slot == .language })
    }
    KeyboardLayoutPreference.hideLanguageKey = false

    select(.fourteenKey)
    for style in TouchFourteenKeyStyle.allCases {
      let label = "14 键 \(style.rawValue)"
      let row = try rows(TouchKeyLayoutStyle(fourteenKey: style), label)
      assertMoved(row, label)
      XCTAssertEqual(row.left.map(\.slot), TouchBottomRowLayout.languageBeforeSpace(TouchBottomRowLayout.letterGrid(
        style, globe: row.right.contains { $0.slot == .globe })).map(\.slot), label)
    }

    select(.nineKey)
    for style in TouchNineKeyStyle.allCases where style != .iosNative {
      let label = "九键 \(style.rawValue)"
      let row = try rows(TouchKeyLayoutStyle(nineKey: style), label)
      assertMoved(row, label)
      XCTAssertEqual(row.left.map(\.slot), TouchBottomRowLayout.languageBeforeSpace(TouchBottomRowLayout.nineKey(
        style, globe: row.right.contains { $0.slot == .globe })).map(\.slot), label)
    }
    let nativeDigits = try rows(TouchKeyLayoutStyle(nineKey: .tallReturn), "数字层原生底排", prepare: toNumbers)
    XCTAssertEqual(nativeDigits.left.map(\.slot), TouchBottomRowLayout.numberPadNative(
      globe: nativeDigits.right.contains { $0.slot == .globe }).map(\.slot), "数字层原生底排")

    // 手写：中/英挪到 ， 左边，重写、⌫、回车不动（这两个键不在 `slotByIdentifier` 里，不列）。
    select(.handwriting)
    let handwriting = try rows(TouchKeyLayoutStyle(), "手写")
    assertMoved(handwriting, "手写")
    XCTAssertEqual(handwriting.left.map(\.slot).filter { $0 != .globe }, [.layer, .language, .comma, .space, .period, .returnKey])
  }

  /// 九键「iOS 原生」样式：作为 iOS 默认九键样式，拼音九键字母层展示 5 等宽列 × 4 等高行对称网格，左下 ABC 与右下回车各占两行、空格占两列；空态 1 键显示 `,。?!`、空格显示 `空格`、选拼音保持全不透明实体键帽；组字中 1 键切「分词」、右中键切「重输」、单音节时轻点「选拼音」不误锁；只有横滑才浏览。
  func testIOSNativeNineKeyFrame() throws {
    XCTAssertEqual(TouchKeyLayoutStyle().nineKey, .iosNative)
    select(.nineKey)
    XCTAssertTrue(write(TouchKeyLayoutStyle(nineKey: .iosNative)))
    let controller = keyboard()
    defer { controller.viewDidDisappear(false) }
    func frame(_ target: UIView) -> CGRect { target.convert(target.bounds, to: controller.view) }

    let native = try view("iosNativeNineKeyView", in: controller)
    XCTAssertTrue(shown(native))
    XCTAssertFalse(descendants(controller.view).contains { $0.accessibilityIdentifier == "nineKeySidebar" && shown($0) })

    let numbers = try button("iosNativeNineKeyNumbers", in: controller)
    let key1 = try button("iosNativeNineKey1", in: controller)
    let key2 = try button("iosNativeNineKey2", in: controller)
    let key3 = try button("iosNativeNineKey3", in: controller)
    let delete = try button("iosNativeNineKeyDelete", in: controller)
    let abc = try button("iosNativeNineKeyABC", in: controller)
    let enter = try button("iosNativeNineKeyReturn", in: controller)
    let middle = try button("iosNativeNineKeyMiddle", in: controller)
    let spelling = try button("iosNativeNineKeySpelling", in: controller)
    let space = try button("iosNativeNineKeySpace", in: controller)

    // 5 等宽列校验
    let colWidth = frame(numbers).width
    for other in [key1, key2, key3, delete, spelling] {
      XCTAssertEqual(frame(other).width, colWidth, accuracy: 1.5, other.accessibilityIdentifier ?? "")
    }
    // 左右双高键校验：高度 = 2 × 行高 + 行距
    let rowHeight = frame(numbers).height
    let rowGap = frame(middle).minY - frame(delete).maxY
    XCTAssertEqual(frame(abc).height, rowHeight * 2 + rowGap, accuracy: 1.5)
    XCTAssertEqual(frame(enter).height, rowHeight * 2 + rowGap, accuracy: 1.5)
    // 空格宽校验（无地球键时占满 2 列 + 1 道列距）
    let colGap = frame(key1).minX - frame(numbers).maxX
    if !controller.needsInputModeSwitchKey {
      XCTAssertEqual(frame(space).width, colWidth * 2 + colGap, accuracy: 2.0)
    }

    // 实测原生十键几何校验：10 pt 连续圆角、7 pt 行距、49 pt 单行键高、外边距 6.5–7.5 pt
    XCTAssertEqual(numbers.configuration?.background.cornerRadius ?? 0, IOSNativeNineKeyView.nativeCornerRadius, accuracy: 0.1)
    XCTAssertEqual(enter.configuration?.background.cornerRadius ?? 0, IOSNativeNineKeyView.nativeCornerRadius, accuracy: 0.1)
    XCTAssertEqual(rowGap, IOSNativeNineKeyView.nativeRowSpacing, accuracy: 0.5)
    XCTAssertEqual(rowHeight, IOSNativeNineKeyView.nativeRowHeight, accuracy: 1.5)
    XCTAssertGreaterThanOrEqual(frame(numbers).minX, 6.0)

    // 空态键面：1 键为紧凑 `,。?!`、空格显示「空格」、右中键展示双层堆叠颜文字图标、选拼音保持全不透明且点按空态无副作用
    XCTAssertEqual(key1.configuration?.title, ",。?!")
    XCTAssertEqual(space.configuration?.title, "空格")
    XCTAssertNil(middle.configuration?.title)
    XCTAssertNotNil(middle.configuration?.image)
    XCTAssertTrue(spelling.isEnabled)
    XCTAssertEqual(spelling.alpha, 1.0, accuracy: 0.01)

    // 校验真实 UIKit NSAttributedString.Key.kern 生效（避免 SwiftUIAttributes.kern 被 UIButton 静默忽略）且末字符不带尾部字距
    let key7 = try button("iosNativeNineKey7", in: controller)
    let key9 = try button("iosNativeNineKey9", in: controller)
    func uikitKern(_ btn: UIButton, at index: Int) -> CGFloat? {
      guard let text = btn.titleLabel?.attributedText, index < text.length else { return nil }
      return (text.attribute(.kern, at: index, effectiveRange: nil) as? NSNumber).map { CGFloat($0.doubleValue) }
    }
    XCTAssertEqual(uikitKern(key2, at: 0) ?? 0, IOSNativeNineKeyView.threeLetterKern, accuracy: 0.01)
    XCTAssertNil(uikitKern(key2, at: 2), "末字符不加尾部字距，保持水平居中")
    XCTAssertEqual(uikitKern(key7, at: 0) ?? 0, IOSNativeNineKeyView.pqrsKern, accuracy: 0.01)
    XCTAssertEqual(uikitKern(key9, at: 0) ?? 0, IOSNativeNineKeyView.wxyzKern, accuracy: 0.01)
    XCTAssertEqual(uikitKern(key1, at: 1) ?? 0, IOSNativeNineKeyView.punctuationPerCharKerns[1], accuracy: 0.01)
    XCTAssertEqual(uikitKern(spelling, at: 0) ?? 0, IOSNativeNineKeyView.chineseLabelKern, accuracy: 0.01)
    XCTAssertEqual(uikitKern(space, at: 0) ?? 0, IOSNativeNineKeyView.spaceLabelKern, accuracy: 0.01)
    spelling.sendActions(for: .primaryActionTriggered)
    XCTAssertNil(descendants(controller.view).first { $0.accessibilityIdentifier == "candidatePanel" })

    // 空闲态隐藏上方候选拼音条内容但常驻预留 26pt 拼音行 + 6pt 独立行距（总裸高保持 293pt，组字前后高度和按键完全不跳动）；
    // 按下 6（MNO）进入组字态：1 键切分词、右中切重输、候选词上方展示横向候选拼音条（下方九宫格键高保持 49pt 不变），单音节轻点「选拼音」不锁定、不展开面板
    let idleHeight = height(of: controller)
    let nativeTopSpellingBar = try view("iosNativeNineKeyTopSpellingBar", in: controller)
    XCTAssertFalse(shown(nativeTopSpellingBar), "空闲态不应展示上方候选拼音条内容")
    XCTAssertEqual(frame(nativeTopSpellingBar).height, KeyboardViewController.nativeNineKeyTopSpellingRowHeight, accuracy: 0.5, "空闲态应常驻预留 26pt 顶部拼音行高度使总高恒定不跳动")
    let key6 = try button("iosNativeNineKey6", in: controller)
    key6.sendActions(for: .primaryActionTriggered)
    try layoutAtRequestedHeight(controller)
    XCTAssertEqual(key1.configuration?.title, "分词")
    XCTAssertEqual(middle.configuration?.title, "重输")
    XCTAssertNil(middle.configuration?.image)
    XCTAssertTrue(spelling.isEnabled)
    let composingHeight = height(of: controller)
    XCTAssertEqual(
      composingHeight,
      idleHeight,
      accuracy: 0.5,
      "原生九键顶栏常驻预留拼音行高度，组字态与空闲态总高必须完全一致不跳动")
    XCTAssertEqual(frame(numbers).height, rowHeight, accuracy: 1.5, "下方九宫格按键行高保持不变")

    XCTAssertTrue(shown(nativeTopSpellingBar), "原生九键组字态候选词上方应展示横向候选拼音条")
    XCTAssertEqual(
      frame(nativeTopSpellingBar).height,
      KeyboardViewController.nativeNineKeyTopSpellingRowHeight,
      accuracy: 0.5)
    let candidateScroll = try XCTUnwrap(descendants(controller.view).first {
      $0 is CandidateScrollView && !$0.isDescendant(of: nativeTopSpellingBar) && shown($0)
    })
    XCTAssertEqual(
      frame(candidateScroll).minY - frame(nativeTopSpellingBar).maxY,
      KeyboardViewController.nativeNineKeyTopSpellingRowGap,
      accuracy: 0.5,
      "候选拼音条与候选词条之间应保留 6pt 独立行距")
    let collapsedSpellings = descendants(nativeTopSpellingBar).compactMap { $0 as? UIButton }.filter { !$0.isHidden }
    XCTAssertEqual(
      collapsedSpellings.compactMap { $0.configuration?.title },
      ["m", "n", "o"],
      "原生九键单按 6(MNO) 上方应只展示单字母 m | n | o，不应混入多字母补全音节")
    XCTAssertTrue(collapsedSpellings.allSatisfy { !$0.isSelected }, "未选拼音前上方候选拼音条不应提前高亮")

    // 单音节时轻点不应锁定或循环拼音，旧组字和候选代次都要保留。
    let collapsedBeforeTap = controller.session.currentSnapshot()
    for _ in 0..<2 { spelling.sendActions(for: .primaryActionTriggered) }
    controller.view.layoutIfNeeded()
    XCTAssertNil(descendants(controller.view).first { $0.accessibilityIdentifier == "candidatePanel" })
    XCTAssertEqual(controller.session.currentSnapshot(), collapsedBeforeTap)
    XCTAssertTrue(collapsedSpellings.allSatisfy { !$0.isSelected })

    let nativeBarBeforeExpand = frame(nativeTopSpellingBar)
    let candidateStripBeforeExpand = frame(candidateScroll)
    // 点按候选栏右侧展开箭头 ⌄ 打开完整候选面板：原生独立拼音条保持原位，候选词留在上排候选条，总高恒定
    try button("expandCandidates", in: controller).sendActions(for: .primaryActionTriggered)
    try layoutAtRequestedHeight(controller)
    let panel = try XCTUnwrap(descendants(controller.view).first { $0.accessibilityIdentifier == "candidatePanel" })
    XCTAssertTrue(shown(nativeTopSpellingBar), "展开候选面板时保留原生独立拼音条原位显示")
    XCTAssertEqual(height(of: controller), idleHeight, accuracy: 0.5, "展开候选面板时键盘总高度保持恒定")
    let spellingBar = try view("nineKeyStripSpellingBar", in: controller)
    XCTAssertFalse(shown(spellingBar), "原生九键展开态不切换到标准拼音条")
    XCTAssertTrue(shown(candidateScroll))
    XCTAssertEqual(frame(nativeTopSpellingBar), nativeBarBeforeExpand)
    XCTAssertEqual(frame(candidateScroll), candidateStripBeforeExpand)
    let leadingColumn = try view("candidatePanelSpellingColumn", in: controller)
    XCTAssertTrue(leadingColumn.isHidden, "拼音模式下隐藏面板左栏，把宽度让给候选网格")
    let topBarSpellings = descendants(nativeTopSpellingBar).compactMap { $0 as? UIButton }
      .filter { ($0.accessibilityIdentifier ?? "").hasPrefix("nativeNineKeySpelling_") && shown($0) }
    XCTAssertFalse(topBarSpellings.isEmpty, "原生独立拼音条展示可选拼音")
    let stripChips = descendants(candidateScroll).compactMap { $0 as? UIButton }.filter { shown($0) }
    XCTAssertFalse(stripChips.isEmpty, "首排候选词仍留在候选栏")
    let full = try XCTUnwrap(controller.candidatePanelFullSnapshot)
    let kept = try XCTUnwrap(controller.expandedStripKeptOffsets)
    let indices = controller.keptPanelGlobalIndices(for: full, keptOffsets: kept)
    XCTAssertEqual(controller.candidatePanelSnapshot?.entries.map(\.index),
                   full.entries.map(\.index).filter { !indices.contains($0) })

    // 展开态的单音节轻点也不应把任何拼音误画为已选或改动引擎。
    XCTAssertNil(descendants(controller.view).first { $0.accessibilityIdentifier == "candidatePanelBack" })
    let spellingInPanel = try button("candidatePanelSpellingCycle", in: controller)
    XCTAssertEqual(spellingInPanel.configuration?.title, "选拼音")
    let expandedBeforeTap = controller.session.currentSnapshot()
    for _ in 0..<2 { spellingInPanel.sendActions(for: .primaryActionTriggered) }
    controller.view.layoutIfNeeded()
    XCTAssertTrue(shown(panel))
    XCTAssertEqual(controller.session.currentSnapshot(), expandedBeforeTap)
    XCTAssertTrue(topBarSpellings.allSatisfy {
      !$0.isSelected && !$0.accessibilityTraits.contains(.selected)
    })

    // 点击顶栏收起箭头收起候选面板：仍在组字态，原生独立拼音条保持原位与组字高度；再点按重输清空组字、隐藏拼音条并折叠回空闲高度
    try button("expandCandidates", in: controller).sendActions(for: .primaryActionTriggered)
    try layoutAtRequestedHeight(controller)
    XCTAssertNil(descendants(controller.view).first { $0.accessibilityIdentifier == "candidatePanel" })
    XCTAssertFalse(shown(spellingBar))
    XCTAssertEqual(frame(nativeTopSpellingBar), nativeBarBeforeExpand)
    XCTAssertEqual(frame(candidateScroll), candidateStripBeforeExpand)
    XCTAssertTrue(shown(nativeTopSpellingBar), "收起候选面板后仍在组字态，原生独立拼音条保持显示")
    XCTAssertEqual(height(of: controller), composingHeight, accuracy: 0.5)
    middle.sendActions(for: .primaryActionTriggered)
    try layoutAtRequestedHeight(controller)
    XCTAssertFalse(shown(nativeTopSpellingBar), "清空组字后上方候选拼音条内容隐藏")
    XCTAssertEqual(frame(nativeTopSpellingBar).height, KeyboardViewController.nativeNineKeyTopSpellingRowHeight, accuracy: 0.5, "清空组字后顶部候选拼音行应继续保留 26pt 占位不跳动")
    XCTAssertEqual(height(of: controller), idleHeight, accuracy: 0.5, "清空组字后键盘总高度全程保持一致")
    XCTAssertEqual(key1.configuration?.title, ",。?!")
    XCTAssertNil(middle.configuration?.title)
    XCTAssertNotNil(middle.configuration?.image)

    // 单键 5(JKL) 只展示 j | k | l，单键 8(TUV) 只展示 t，不再把 ta/tong/ti/tian 等补全音节塞到单键顶栏
    try button("iosNativeNineKey5", in: controller).sendActions(for: .primaryActionTriggered)
    controller.view.layoutIfNeeded()
    let key5Titles = descendants(nativeTopSpellingBar).compactMap { $0 as? UIButton }
      .filter { !$0.isHidden }.compactMap { $0.configuration?.title }
    XCTAssertEqual(key5Titles, ["j", "k", "l"], "单按 5(JKL) 应与 iOS 原生一致只展示 j | k | l")
    middle.sendActions(for: .primaryActionTriggered)

    try button("iosNativeNineKey8", in: controller).sendActions(for: .primaryActionTriggered)
    controller.view.layoutIfNeeded()
    let key8Titles = descendants(nativeTopSpellingBar).compactMap { $0 as? UIButton }
      .filter { !$0.isHidden }.compactMap { $0.configuration?.title }
    XCTAssertEqual(key8Titles, ["t"], "单按 8(TUV) 应只展示起头单字母 t，而非 ta/tong/ti/tian")
    // 继续按第 2 键 2(ABC) 凑出 82，自动恢复 2 键音节候选（含 ta）
    try button("iosNativeNineKey2", in: controller).sendActions(for: .primaryActionTriggered)
    controller.view.layoutIfNeeded()
    let key82Titles = descendants(nativeTopSpellingBar).compactMap { $0 as? UIButton }
      .filter { !$0.isHidden }.compactMap { $0.configuration?.title }
    XCTAssertTrue(key82Titles.contains("ta"), "按第 2 键 82 后应恢复多字母音节候选：\(key82Titles)")
    middle.sendActions(for: .primaryActionTriggered)
    attach(controller, "9 键 iOS 原生")

    // 非「iOS 原生」九键（如标准样式，左侧已有竖排拼音栏）组字时不显示上方独立拼音条且不改变键盘高度
    XCTAssertTrue(write(TouchKeyLayoutStyle(nineKey: .standard)))
    let standardNineKey = keyboard()
    defer { standardNineKey.viewDidDisappear(false) }
    let standardIdleHeight = height(of: standardNineKey)
    let standardKey6 = try XCTUnwrap(
      descendants(standardNineKey.view).compactMap { $0 as? UIButton }
        .first { $0.tag == 6 && shown($0) })
    standardKey6.sendActions(for: .primaryActionTriggered)
    try layoutAtRequestedHeight(standardNineKey)
    let standardTopBar = try view("iosNativeNineKeyTopSpellingBar", in: standardNineKey)
    XCTAssertFalse(shown(standardTopBar), "标准九键已有左侧拼音栏，不应在候选词上方重复展示拼音条")
    XCTAssertEqual(height(of: standardNineKey), standardIdleHeight, accuracy: 0.5, "标准九键组字态高度不变")
  }

  /// 原生九键展开候选面板的几种方式都不挪动顶栏：横滑候选条后点箭头展开、收起，下拉到一半，取消下拉，
  /// 拼音行、候选条的滚动位置和完整可见的候选词都停在原位。
  func testNativeNineKeyPanelKeepsScrolledCandidatesInPlace() throws {
    select(.nineKey)
    XCTAssertTrue(write(TouchKeyLayoutStyle(nineKey: .iosNative)))
    for width: CGFloat in [320, 440] {
      let controller = keyboard()
      defer { controller.viewDidDisappear(false) }
      controller.view.frame.size.width = width
      try layoutAtRequestedHeight(controller)
      try button("iosNativeNineKey6", in: controller).sendActions(for: .primaryActionTriggered)
      try layoutAtRequestedHeight(controller)
      let scroll = controller.candidateScrollView
      let distance = min(80, scroll.contentSize.width - scroll.bounds.width)
      XCTAssertGreaterThan(distance, 0)
      scroll.setContentOffset(CGPoint(x: distance, y: 0), animated: false)
      let offsets = controller.visibleStripOffsetsForExpandedPanel()
      let chips = offsets.sorted().map { controller.candidateStrip.buttons[$0] }
      XCTAssertFalse(chips.isEmpty)
      let spelling = try view("iosNativeNineKeyTopSpellingBar", in: controller)
      let views: [UIView] = [spelling, scroll] + chips
      let frames = views.map { $0.convert($0.bounds, to: controller.view) }
      let toggle = try button("expandCandidates", in: controller)
      func assertRowsStay(panelOpen: Bool, scrollEnabled: Bool, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(controller.candidatePanel != nil, panelOpen, file: file, line: line)
        XCTAssertEqual(scroll.contentOffset.x, distance, accuracy: 1 / scroll.traitCollection.displayScale, file: file, line: line)
        XCTAssertEqual(scroll.isScrollEnabled, scrollEnabled, file: file, line: line)
        XCTAssertTrue(views.allSatisfy { shown($0) }, file: file, line: line)
        XCTAssertEqual(views.map { $0.convert($0.bounds, to: controller.view) }, frames, file: file, line: line)
      }
      for expanded in [true, false] {
        toggle.sendActions(for: .primaryActionTriggered)
        try layoutAtRequestedHeight(controller)
        assertRowsStay(panelOpen: expanded, scrollEnabled: !expanded)
      }

      controller.showCandidatePanel(interactive: true)
      let panel = try XCTUnwrap(controller.candidatePanel)
      panel.applyInteractiveExpandProgress(0.5)
      controller.setKeyRowsInteractiveExpandProgress(0.5)
      assertRowsStay(panelOpen: true, scrollEnabled: false)
      panel.applyInteractiveExpandProgress(0)
      controller.setKeyRowsExitState(hidden: false)
      controller.closeCandidatePanel(animated: false)
      controller.setKeyRowsCovered(false)
      try layoutAtRequestedHeight(controller)
      assertRowsStay(panelOpen: false, scrollEnabled: true)
    }
  }

  /// 九键展开面板：横滑只浏览当前音节且两端夹紧，多音节轻点则确认并推进到下一段。
  func testNineKeyExpandedPanelSwipesAndHighlightsOnlyBrowsedSpelling() throws {
    let document = SidebarDocument()
    try attach(document)
    select(.nineKey)
    XCTAssertTrue(write(TouchKeyLayoutStyle(nineKey: .iosNative)))
    let controller = keyboard()
    defer { controller.viewDidDisappear(false) }

    // 1. 纯规则校验：未锁定时（56/ko、64/ni、64426/ni'hao、7/qi）均返回 nil，不伪造高亮；
    //    仅真正浏览、锁定换选或限定首字母时才返回对应下标。
    let choices56 = ["lo", "kou", "lou", "kong", "long", "J", "K", "L", "5"]
    XCTAssertNil(
      NineKeySpellingCyclePolicy.selectedIndex(in: choices56, preedit: "56", reading: "ko"),
      "56 未锁定时 reading=ko 不得误高亮 lo")
    XCTAssertEqual(
      NineKeySpellingCyclePolicy.selectedIndex(in: choices56, preedit: "lo", reading: "lo"),
      0, "56 锁定 lo 后应高亮 lo")
    XCTAssertEqual(
      NineKeySpellingCyclePolicy.selectedIndex(in: choices56, preedit: "kou", reading: "kou"),
      1, "56 锁定 kou 后应高亮 kou")
    XCTAssertEqual(
      NineKeySpellingCyclePolicy.nextIndex(in: choices56, currentSelected: nil),
      0, "未选中时首次按选拼音应选中第 0 项 lo")

    let choices = ["ni", "mi", "o", "M", "N", "O", "6"]
    XCTAssertEqual(NineKeySpellingCyclePolicy.cyclableIndices(in: choices), [0, 1, 2, 3, 4, 5, 6])
    XCTAssertNil(NineKeySpellingCyclePolicy.selectedIndex(in: choices, preedit: "64", reading: "ni"))
    XCTAssertNil(NineKeySpellingCyclePolicy.selectedIndex(in: choices, preedit: "64426", reading: "ni'hao"))
    XCTAssertEqual(NineKeySpellingCyclePolicy.nextIndex(in: choices, currentSelected: nil), 0)
    XCTAssertEqual(NineKeySpellingCyclePolicy.nextIndex(in: choices, currentSelected: 0), 1)
    XCTAssertEqual(NineKeySpellingCyclePolicy.nextIndex(in: choices, currentSelected: 2), 3)
    XCTAssertEqual(NineKeySpellingCyclePolicy.nextIndex(in: choices, currentSelected: 6), 0)
    XCTAssertEqual(
      NineKeySpellingCyclePolicy.selectedIndex(
        in: choices, preedit: "mi'426", reading: "mi'hao", lastChosen: ("mi", choices, true)),
      1, "多音节原地浏览态应精确高亮正在浏览的拼音")
    XCTAssertEqual(
      NineKeySpellingCyclePolicy.selectedIndex(
        in: choices, preedit: "m4'426", reading: "mi'hao"),
      3, "带分词符的首字母限定态应精确高亮对应大写字母")
    XCTAssertEqual(
      NineKeySpellingCyclePolicy.selectedIndex(
        in: choices, preedit: "64426", reading: "", lastChosen: ("6", choices, true)),
      6, "浏览到末尾数字项时应精确高亮数字容器")
    let repeatChoices = ["ni", "mi", "o", "M", "N", "O"]
    XCTAssertNil(
      NineKeySpellingCyclePolicy.selectedIndex(
        in: repeatChoices, preedit: "ni'ni'64", reading: "ni'ni'ni", lastChosen: ("ni", repeatChoices, false)),
      "直点锁定推进到同名下一段且仍有未锁定数字时，不应误高亮下一段的同名项")
    let singleDigitChoices = ["P", "Q", "R", "S", "7"]
    XCTAssertEqual(NineKeySpellingCyclePolicy.cyclableIndices(in: singleDigitChoices), [0, 1, 2, 3, 4])
    XCTAssertNil(NineKeySpellingCyclePolicy.selectedIndex(in: singleDigitChoices, preedit: "7", reading: "qi"))
    XCTAssertEqual(NineKeySpellingCyclePolicy.selectedIndex(in: singleDigitChoices, preedit: "q", reading: "qi"), 1)
    XCTAssertEqual(NineKeySpellingCyclePolicy.nextIndex(in: singleDigitChoices, currentSelected: 1), 2)

    // 着手时不高亮任何候选拼音；在同一展开面板里浏览时不锁定首段。
    for digit in "64426" {
      try button("iosNativeNineKey\(digit)", in: controller).sendActions(for: .primaryActionTriggered)
    }
    try button("expandCandidates", in: controller).sendActions(for: .primaryActionTriggered)
    controller.view.layoutIfNeeded()
    let spellingBar = try view("iosNativeNineKeyTopSpellingBar", in: controller)
    let cycleButton = try button("candidatePanelSpellingCycle", in: controller)
    let panel = try view("candidatePanel", in: controller)
    XCTAssertTrue(shown(spellingBar), "展开态继续使用原生独立拼音条")

    func visibleSpellingButtons() -> [UIButton] {
      descendants(spellingBar).compactMap { $0 as? UIButton }.filter { !$0.isHidden }
    }

    let initialTitles = visibleSpellingButtons().compactMap { $0.configuration?.title }
    guard initialTitles.count >= 2 else { return XCTFail("64426 应有至少两个可浏览的拼音") }
    XCTAssertTrue(initialTitles.allSatisfy(NineKeySpellingCyclePolicy.isSyllable), "\(initialTitles)")
    XCTAssertTrue(visibleSpellingButtons().allSatisfy { !$0.isSelected })
    XCTAssertEqual(controller.session.currentSnapshot().preedit, "64426")

    final class SpellingPan: UIPanGestureRecognizer {
      var phase: UIGestureRecognizer.State = .possible
      var x: CGFloat = 0
      override var state: UIGestureRecognizer.State { get { phase } set { phase = newValue } }
      override func translation(in view: UIView?) -> CGPoint { CGPoint(x: x, y: 0) }
      override func velocity(in view: UIView?) -> CGPoint { CGPoint(x: 240, y: 0) }
    }
    let pan = SpellingPan()
    pan.name = "nineKeySpellingPan"
    cycleButton.addGestureRecognizer(pan)
    defer { cycleButton.removeGestureRecognizer(pan) }
    let step = controller.nineKeySpellingSwipe.resolvedStepDistance(forSensitivity: controller.spaceCursorSensitivity)
    pan.phase = .began
    controller.handleNineKeySpellingPan(pan)
    func browse(at stepIndex: Int, expected: String) {
      pan.phase = .changed
      pan.x = CGFloat(stepIndex) * (step + 0.01)
      controller.handleNineKeySpellingPan(pan)
      controller.view.layoutIfNeeded()
      let buttons = visibleSpellingButtons()
      XCTAssertEqual(buttons.compactMap { $0.configuration?.title }, initialTitles)
      XCTAssertEqual(buttons.filter(\.isSelected).compactMap { $0.configuration?.title }, [expected])
      XCTAssertEqual(buttons.filter { $0.accessibilityTraits.contains(.selected) }.compactMap { $0.configuration?.title }, [expected])
      for button in buttons {
        if button.isSelected {
          XCTAssertNotEqual(button.configuration?.background.backgroundColor, .clear)
        } else {
          XCTAssertEqual(button.configuration?.background.backgroundColor, .clear)
          XCTAssertEqual(button.configuration?.background.strokeWidth ?? 0, 0, accuracy: 0.01)
        }
      }
      XCTAssertTrue(controller.currentNativeNineKeyLockedBubbleText.isEmpty)
      XCTAssertEqual(controller.session.currentSnapshot().editingText, "64426")
      XCTAssertTrue(controller.lastChosenNineKeySpelling?.isBrowsing == true)
    }
    for (i, spelling) in initialTitles.enumerated() { browse(at: i + 1, expected: spelling) }
    let last = try XCTUnwrap(initialTitles.last)
    browse(at: initialTitles.count + 1, expected: last)
    // 越过右端不回绕；向左一步仍可退回前一项。
    let chosen = initialTitles[initialTitles.count - 2]
    browse(at: initialTitles.count, expected: chosen)
    pan.phase = .ended
    controller.handleNineKeySpellingPan(pan)
    let beforeConfirmation = controller.session.currentSnapshot()
    cycleButton.sendActions(for: .primaryActionTriggered)
    controller.view.layoutIfNeeded()
    let afterConfirmation = controller.session.currentSnapshot()
    XCTAssertNotEqual(afterConfirmation.generation, beforeConfirmation.generation)
    XCTAssertEqual(controller.currentNativeNineKeyLockedBubbleText, chosen)
    XCTAssertTrue(afterConfirmation.preedit.hasPrefix(chosen + "'"))
    XCTAssertTrue(afterConfirmation.preedit.utf8.contains { (48...57).contains($0) })
    XCTAssertTrue(shown(panel), "确认首段后面板应保持打开")
    XCTAssertTrue(visibleSpellingButtons().allSatisfy { !$0.isSelected })
    XCTAssertTrue(document.text.isEmpty, "浏览或锁定首段都不能提前上屏")
  }

  /// 回归：九键输入 56（默认首选「口」、读音 `ko`，顶栏首位是精确 2 键音节 `lo`）展开候选面板并切单字时，
  /// 未选拼音前绝不能把 `lo` 误画成已选中高亮；点击 `lo` 或按「选拼音」选中 `lo` 后，首候选必须切为 `lo` 读音的字（如「咯」）而非「口」；
  /// 再切到 `kou` 回到「口」，退格撤销后恢复未高亮态。
  func testNineKeyExpandedPanel56DoesNotFalselyHighlightLoBeforeSelection() throws {
    select(.nineKey)
    XCTAssertTrue(write(TouchKeyLayoutStyle(nineKey: .iosNative)))
    let controller = keyboard()
    defer { controller.viewDidDisappear(false) }

    for digit in ["5", "6"] {
      try button("iosNativeNineKey\(digit)", in: controller).sendActions(for: .primaryActionTriggered)
    }
    controller.view.layoutIfNeeded()

    // 收起态（候选词上方直接展示候选拼音条）：未选拼音前 lo 不得误高亮；单音节轻点「选拼音」不误锁，滑动「选拼音」选中 lo 后候选栏首位切为 lo 读音字而非「口」；点退格恢复未高亮。
    let topSpellingBar = try view("iosNativeNineKeyTopSpellingBar", in: controller)
    XCTAssertTrue(shown(topSpellingBar))
    let collapsedInitial = descendants(topSpellingBar).compactMap { $0 as? UIButton }.filter { !$0.isHidden }
    XCTAssertEqual(collapsedInitial.first?.configuration?.title, "lo")
    XCTAssertTrue(collapsedInitial.allSatisfy { !$0.isSelected }, "收起态未选拼音前 lo 不得误高亮")
    let spellingBtn = try button("iosNativeNineKeySpelling", in: controller)
    let spellingSelector = NSSelectorFromString("handleNineKeySpellingPan:")
    final class LocalSpellingPan: UIPanGestureRecognizer {
      var phase: UIGestureRecognizer.State = .possible
      var x: CGFloat = 0
      override var state: UIGestureRecognizer.State { get { phase } set { phase = newValue } }
      override func translation(in view: UIView?) -> CGPoint { CGPoint(x: x, y: 0) }
      override func velocity(in view: UIView?) -> CGPoint { CGPoint(x: 240, y: 0) }
    }
    let collapsedPan = LocalSpellingPan()
    collapsedPan.name = "nineKeySpellingPan"
    spellingBtn.addGestureRecognizer(collapsedPan)
    collapsedPan.phase = .began; collapsedPan.x = 0
    controller.perform(spellingSelector, with: collapsedPan)
    collapsedPan.phase = .changed; collapsedPan.x = 24
    controller.perform(spellingSelector, with: collapsedPan)
    collapsedPan.phase = .ended
    controller.perform(spellingSelector, with: collapsedPan)
    controller.view.layoutIfNeeded()
    let collapsedAfterLo = descendants(topSpellingBar).compactMap { $0 as? UIButton }.filter { !$0.isHidden }
    XCTAssertEqual(collapsedAfterLo.filter(\.isSelected).compactMap { $0.configuration?.title }, ["lo"])
    let firstStripChip = try button("candidate-1", in: controller)
    let firstStripTitle = firstStripChip.configuration?.attributedTitle.map { String($0.characters) }
      ?? firstStripChip.configuration?.title ?? ""
    XCTAssertFalse(["口", "空", "扣"].contains(firstStripTitle), "收起态选中 lo 后首候选不应再是 kou/kong：\(firstStripTitle)")
    try button("iosNativeNineKeyDelete", in: controller).sendActions(for: .touchUpInside)
    controller.view.layoutIfNeeded()
    XCTAssertTrue(
      descendants(topSpellingBar).compactMap { $0 as? UIButton }.filter { !$0.isHidden }.allSatisfy { !$0.isSelected },
      "收起态退格撤销选拼音后应恢复未高亮")

    // 再点展开箭头 ⌄ 进入展开候选面板并切单字，验证展开态逻辑完全一致
    try button("expandCandidates", in: controller).sendActions(for: .primaryActionTriggered)
    try button("candidatePanelSingleToggle", in: controller).sendActions(for: .primaryActionTriggered)
    controller.view.layoutIfNeeded()

    let spellingBar = try view("iosNativeNineKeyTopSpellingBar", in: controller)
    let cycleButton = try button("candidatePanelSpellingCycle", in: controller)
    let singleToggle = try button("candidatePanelSingleToggle", in: controller)
    XCTAssertTrue(shown(spellingBar), "展开态继续使用原生独立拼音条")
    XCTAssertEqual(singleToggle.configuration?.title, "全部")

    func visibleSpellingButtons() -> [UIButton] {
      descendants(spellingBar).compactMap { $0 as? UIButton }.filter { !$0.isHidden }
    }
    func firstVisibleCandidateTitle() throws -> String {
      let btn = try button("candidate-1", in: controller)
      XCTAssertTrue(shown(btn))
      return btn.configuration?.attributedTitle.map { String($0.characters) } ?? btn.configuration?.title ?? ""
    }

    let initialButtons = visibleSpellingButtons()
    let titles = initialButtons.compactMap { $0.configuration?.title }
    XCTAssertEqual(titles, ["lo"], "56 仅 2 键，顶栏应只展示精确 2 键音节 lo，不含超长补全 kou：\(titles)")
    XCTAssertTrue(["咯", "囖", "啰"].contains(try firstVisibleCandidateTitle()), "iOS 原生九键精确优先下 56 首选应匹配精确 2 键音节 lo，而非未按完的 口")
    XCTAssertTrue(
      initialButtons.allSatisfy { !$0.isSelected && $0.configuration?.background.backgroundColor == .clear },
      "未选中 lo 时不得把 lo 画成选中高亮容器")

    // 展开态横向滑动「选拼音」真正选中 lo：顶栏仅 lo 高亮，只出 lo 读音的单字（如 咯/囖/啰）
    let panelPan = LocalSpellingPan()
    panelPan.name = "nineKeySpellingPan"
    cycleButton.addGestureRecognizer(panelPan)
    panelPan.phase = .began; panelPan.x = 0
    controller.perform(spellingSelector, with: panelPan)
    panelPan.phase = .changed; panelPan.x = 24
    controller.perform(spellingSelector, with: panelPan)
    panelPan.phase = .ended
    controller.perform(spellingSelector, with: panelPan)
    controller.view.layoutIfNeeded()
    let afterLo = visibleSpellingButtons()
    XCTAssertEqual(afterLo.filter(\.isSelected).compactMap { $0.configuration?.title }, ["lo"])
    let loFirst = try firstVisibleCandidateTitle()
    XCTAssertFalse(["口", "空", "扣"].contains(loFirst), "选中 lo 后首选不得再是 kou/kong 读音：\(loFirst)")
    XCTAssertTrue(["咯", "囖", "啰"].contains(loFirst), "选中 lo 后首选应切为 lo 读音的字：\(loFirst)")

    // 按退格撤销原地浏览：恢复未限定状态，顶栏不再高亮任何容器
    try button("candidatePanelDelete", in: controller).sendActions(for: .primaryActionTriggered)
    controller.view.layoutIfNeeded()
    let afterUndo = visibleSpellingButtons()
    XCTAssertTrue(afterUndo.allSatisfy { !$0.isSelected }, "退格撤销选拼音后顶栏应恢复未高亮态")

    // 直接点选顶栏的 lo：正式锁定 lo 进入最左侧选中气泡，首候选仍为 lo 读音的字而非「口」
    try button("nativeNineKeySpelling_lo", in: controller).sendActions(for: .primaryActionTriggered)
    controller.view.layoutIfNeeded()
    let panelBubble = try XCTUnwrap(descendants(spellingBar).first { $0.accessibilityIdentifier == "iosNativeNineKeyTopSpellingBar_lockedPrefixBubble" })
    let panelBubbleLabel = try XCTUnwrap(descendants(spellingBar).first { $0.accessibilityIdentifier == "iosNativeNineKeyTopSpellingBar_readingPrefix" } as? UILabel)
    XCTAssertFalse(panelBubble.isHidden)
    XCTAssertEqual(panelBubbleLabel.text, "lo")
    let directLoFirst = try firstVisibleCandidateTitle()
    XCTAssertFalse(["口", "空", "扣"].contains(directLoFirst), "直点 lo 后首选不得再是 kou/kong 读音：\(directLoFirst)")
    XCTAssertTrue(["咯", "囖", "啰"].contains(directLoFirst), "直点 lo 后首选应切为 lo 读音的字：\(directLoFirst)")
  }

  /// 九键原生布局点击 1 键（`,。?!`）进入常用标点候选态后：
  /// 1) 候选条默认高亮第 1 项（`，`）；
  /// 2) 点按「选拼音」键可循环切换高亮候选符号（含末尾回绕）；
  /// 3) 点按「空格」键直接确认当前高亮符号上屏并清空候选条，不额外插入空格；
  /// 4) 点按退格键可取消常用标点候选条且不误删正文。
  func testIOSNativeNineKeyQuickSymbolsCycleWithSpellingKeyAndConfirmWithSpace() throws {
    let document = SidebarDocument()
    try attach(document)
    select(.nineKey)
    XCTAssertTrue(write(TouchKeyLayoutStyle(nineKey: .iosNative)))
    // 钉住胶囊样式、关闭过渡，检查视觉标记的位置而不是透明按钮的底色。
    let defaults = CandidateSelectionPreference.defaults
    let keys = [CandidateSelectionPreference.styleKey, CandidateTransitionPreference.key]
    let saved = keys.map { defaults.object(forKey: $0) }
    defer { for (key, value) in zip(keys, saved) { defaults.set(value, forKey: key) } }
    defaults.set(CandidateSelectionStyle.capsule.rawValue, forKey: CandidateSelectionPreference.styleKey)
    CandidateTransitionPreference.style = .none
    let controller = keyboard()
    defer { controller.viewDidDisappear(false) }

    let key1 = try button("iosNativeNineKey1", in: controller)
    let spelling = try button("iosNativeNineKeySpelling", in: controller)
    let space = try button("iosNativeNineKeySpace", in: controller)
    let delete = try button("iosNativeNineKeyDelete", in: controller)

    func visibleStripChips() -> [UIButton] {
      (1...12).compactMap { index in
        descendants(controller.view).first {
          $0.accessibilityIdentifier == "candidate-\(index)" && !$0.isHidden
        } as? UIButton
      }
    }
    func assertHighlightedChip(at expectedIndex: Int, in chips: [UIButton]) throws {
      let selected = try XCTUnwrap(chips.indices.contains(expectedIndex) ? chips[expectedIndex] : nil)
      let pill = controller.candidateSelectionPill
      XCTAssertFalse(pill.isHidden, "独立高亮胶囊应当可见")
      XCTAssertGreaterThan(pill.backgroundColor?.cgColor.alpha ?? 0, 0, "胶囊应有可见底色")
      let selectedFrame = selected.convert(selected.bounds, to: controller.candidateScrollView)
      XCTAssertEqual(pill.frame.midX, selectedFrame.midX, accuracy: 1, "胶囊应跟随当前选中的符号")
      for (idx, chip) in chips.enumerated() {
        XCTAssertEqual(chip.configuration?.background.backgroundColor, .clear, "符号按钮保持透明，由独立胶囊呈现选中底色")
        XCTAssertEqual(chip.accessibilityTraits.contains(.selected), idx == expectedIndex, "符号候选第 \(idx) 项无障碍选中态不符")
      }
    }

    // 1. 点击 1 键展示常用符号，默认高亮第 0 项「，」
    key1.sendActions(for: .primaryActionTriggered)
    controller.view.layoutIfNeeded()
    var chips = visibleStripChips()
    let expectedSymbols = ["，", "。", "？", "！", "、", "；", "："]
    XCTAssertEqual(chips.compactMap { $0.configuration?.title }, expectedSymbols)
    try assertHighlightedChip(at: 0, in: chips)

    // 2. 连按两下「选拼音」依次高亮「。」与「？」
    spelling.sendActions(for: .primaryActionTriggered)
    controller.view.layoutIfNeeded()
    chips = visibleStripChips()
    try assertHighlightedChip(at: 1, in: chips)

    spelling.sendActions(for: .primaryActionTriggered)
    controller.view.layoutIfNeeded()
    chips = visibleStripChips()
    try assertHighlightedChip(at: 2, in: chips)

    // 3. 按「空格」确认当前高亮的「？」上屏并清空常用符号栏（不插空格）
    space.sendActions(for: .primaryActionTriggered)
    controller.view.layoutIfNeeded()
    XCTAssertEqual(document.text, "？", "空格应确认当前高亮的候选符号上屏")
    XCTAssertTrue(visibleStripChips().isEmpty, "确认上屏后应清空常用符号候选条")

    // 4. 再按 1 键并连按「选拼音」走满一圈回绕到第 0 项「，」，按空格确认上屏
    key1.sendActions(for: .primaryActionTriggered)
    controller.view.layoutIfNeeded()
    for _ in 0..<expectedSymbols.count {
      spelling.sendActions(for: .primaryActionTriggered)
    }
    controller.view.layoutIfNeeded()
    try assertHighlightedChip(at: 0, in: visibleStripChips())
    space.sendActions(for: .primaryActionTriggered)
    controller.view.layoutIfNeeded()
    XCTAssertEqual(document.text, "？，", "循环回绕到首位后空格应确认「，」上屏")
    XCTAssertTrue(visibleStripChips().isEmpty)

    // 5. 再按 1 键后按退格：收起常用符号栏，不误删已有正文
    key1.sendActions(for: .primaryActionTriggered)
    controller.view.layoutIfNeeded()
    XCTAssertEqual(visibleStripChips().count, expectedSymbols.count)
    delete.sendActions(for: .touchUpInside)
    controller.view.layoutIfNeeded()
    XCTAssertTrue(visibleStripChips().isEmpty, "退格应取消常用符号候选条")
    XCTAssertEqual(document.text, "？，", "取消常用符号候选条时不应删掉已有正文")
  }

  /// 中/英不再紧挨回车时回车不让出左边：回车键帽左缘那一段归回车自己，中/英照常接自己的触摸；读屏顺序跟着排列次序走。
  func testReturnKeepsItsEdgeWhenTheLanguageKeyMovesLeft() throws {
    for scheme in [ChineseInputScheme.quanpin, .nineKey] {
      select(scheme)
      XCTAssertTrue(write(TouchKeyLayoutStyle(twentySixKey: .standard, nineKey: .standard, languageKeySide: .left)))
      let controller = keyboard()
      let language = try button("bottomLanguageKey", in: controller), enter = try button("returnKey", in: controller)
      let space = try button("spaceKey", in: controller)
      let languageFrame = language.convert(language.bounds, to: controller.view)
      let enterFrame = enter.convert(enter.bounds, to: controller.view)
      XCTAssertLessThan(languageFrame.maxX, space.convert(space.bounds, to: controller.view).minX, "\(scheme) 中/英 left of space")
      let y = enterFrame.midY
      XCTAssertTrue(controller.view.hitTest(CGPoint(x: enterFrame.minX + 1, y: y), with: nil) === enter, "\(scheme)")
      XCTAssertTrue(controller.view.hitTest(CGPoint(x: enterFrame.minX + KeyGapRouting.returnYield - 1, y: y), with: nil) === enter,
                    "\(scheme)")
      XCTAssertTrue(controller.view.hitTest(CGPoint(x: languageFrame.midX, y: y), with: nil) === language, "\(scheme)")
      let row = try XCTUnwrap(space.superview as? UIStackView)
      XCTAssertLessThan(try XCTUnwrap(row.arrangedSubviews.firstIndex(of: language)), try XCTUnwrap(row.arrangedSubviews.firstIndex(of: space)))
      controller.viewDidDisappear(false)
    }
  }

  /// 密码框和只收数字的框：样式退回标准，中/英的位置照用户选的，与「符」与「123」互换相同。iPad 全尺寸 26 键底行不受影响。
  func testLanguageLeftSurvivesPasswordFieldsAndSkipsTheTabletRow() throws {
    select(.quanpin)
    XCTAssertTrue(write(TouchKeyLayoutStyle(twentySixKey: .longSpace, languageKeySide: .left)))
    let controller = keyboard()
    let globe = controller.needsInputModeSwitchKey
    controller.applyInputContext(keyboardType: .numberPad, documentIdentifier: UUID())
    try layoutAtRequestedHeight(controller)
    try button("layoutToggleButton", in: controller).sendActions(for: .primaryActionTriggered)
    try layoutAtRequestedHeight(controller)
    XCTAssertEqual(visibleBottomRow(controller).map(\.slot),
                   TouchBottomRowLayout.languageBeforeSpace(TouchBottomRowLayout.twentySixKey(.standard, globe: globe)).map(\.slot),
                   "a digit-only field keeps the standard style with 中/英 on the left")
    controller.viewDidDisappear(false)

    XCTAssertTrue(write(TouchKeyLayoutStyle()))
    var tablet = self.tablet()
    let right = visibleBottomRow(tablet).map(\.slot)
    tablet.viewDidDisappear(false)
    XCTAssertTrue(write(TouchKeyLayoutStyle(languageKeySide: .left)))
    tablet = self.tablet()
    XCTAssertEqual(visibleBottomRow(tablet).map(\.slot), right, "the full-size iPad row has its own order")
    tablet.viewDidDisappear(false)
  }

  // MARK: - 辅助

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

  /// 文档和 App Group 都选中 `scheme`：新建的键盘先按文档里的方案行事。
  private func select(_ scheme: ChineseInputScheme) {
    _ = InputSchemePreference.update { selection in
      selection.enabled = ChineseInputScheme.allCases
      selection.scheme = scheme
    }
    InputSchemePreference.scheme = scheme
  }

  /// iPhone 17 竖屏宽度的键盘，按它请求的高度排好。
  private func keyboard() -> KeyboardViewController {
    let controller = KeyboardViewController()
    controller.loadViewIfNeeded()
    controller.view.frame = CGRect(x: 0, y: 0, width: 402, height: KeyboardViewController.defaultKeyboardHeight)
    controller.viewWillAppear(false)
    try? layoutAtRequestedHeight(controller)
    return controller
  }

  private var currentPhoneLetterKeyHeight: CGFloat {
    KeyboardFormFactor.phone.keyHeight(
      landscape: false, handwriting: false, letterKeys: true,
      largeScreen: KeyboardFormFactor.isLargeScreen(idiom: .phone, screenSize: UIScreen.main.bounds.size))
  }

  /// 26 键手机竖屏的字母键高对齐当前屏幕分档的紧凑高度（标准屏 43pt / 大屏 46pt），与有几排无关。
  private func assertLetterKeysAre45(_ controller: KeyboardViewController, _ label: String,
                                     file: StaticString = #filePath, line: UInt = #line) throws {
    let letter = try XCTUnwrap(descendants(controller.view).first { $0.accessibilityLabel == "字母 Q" }, file: file, line: line)
    XCTAssertEqual(letter.bounds.height, currentPhoneLetterKeyHeight, accuracy: 0.5, label, file: file, line: line)
  }

  private func height(of controller: KeyboardViewController) -> CGFloat {
    controller.view.constraints.first { $0.identifier == "keyboardHeight" }?.constant ?? 0
  }

  private func layoutAtRequestedHeight(_ controller: KeyboardViewController) throws {
    controller.view.frame.size.height = try XCTUnwrap(controller.view.constraints.first { $0.identifier == "keyboardHeight" }).constant
    controller.view.layoutIfNeeded()
  }

  private static let slotByIdentifier: [String: Slot] = [
    "symbolPanelKey": .symbols, "layoutToggleButton": .layer, "inputModeSwitchButton": .globe, "layerEmojiKey": .emoji,
    "quickPunctuationKey": .comma, "spaceKey": .space, "bottomPeriodKey": .period, "nineKeyZero": .zero,
    "symbolDeleteKey": .delete,
    "bottomLanguageKey": .language, "returnKey": .returnKey, "tallReturnSlot": .returnKey,
  ]

  /// 底行里显示着的键和它们的宽度。
  private func visibleBottomRow(_ controller: KeyboardViewController) -> [(slot: Slot, width: CGFloat)] {
    guard let row = (try? button("spaceKey", in: controller))?.superview as? UIStackView else { return [] }
    return row.arrangedSubviews.filter { !$0.isHidden && $0.bounds.width > 0.5 }.compactMap { view in
      view.accessibilityIdentifier.flatMap { Self.slotByIdentifier[$0] }.map { ($0, view.bounds.width) }
    }
  }

  /// 底行显示的键依次是表里的键，每个键占全行键宽之和的比例等于它的份额占比。
  private func assertBottomRow(_ controller: KeyboardViewController, matches keys: [TouchBottomRowLayout.Key], _ label: String,
                               file: StaticString = #filePath, line: UInt = #line) throws {
    let row = visibleBottomRow(controller)
    XCTAssertEqual(row.map(\.slot), keys.map(\.slot), label, file: file, line: line)
    guard row.count == keys.count else { return }
    let widths = row.reduce(0) { $0 + $1.width }
    let weights = keys.reduce(0) { $0 + $1.weight }
    for (drawn, key) in zip(row, keys) {
      XCTAssertEqual(drawn.width / widths, key.weight / weights, accuracy: 0.01, "\(label) \(key.slot.rawValue)", file: file, line: line)
    }
  }

  /// 键盘按下各键时记的 id，按无障碍标识对应；数字行的键按键面。地球键热力图不画，比对时滤掉。
  private static let recordedID: [String: String] = [
    "symbolPanelKey": TypingKeyID.symbol, "layoutToggleButton": TypingKeyID.layer, "layerEmojiKey": TypingKeyID.emoji,
    "spaceKey": TypingKeyID.space, "bottomLanguageKey": TypingKeyID.language, "returnKey": TypingKeyID.enter,
    "quickPunctuationKey": TypingKeyID.quickPunctuation, "bottomPeriodKey": "Period", "nineKeyZero": "Nine0",
  ]

  private func assertRow(_ row: UIStackView, draws cells: [TypingKeyHeatmap.Cell],
                         file: StaticString = #filePath, line: UInt = #line) throws {
    let keys = row.arrangedSubviews.filter { !$0.isHidden && $0.accessibilityIdentifier != "inputModeSwitchButton" }
    let ids = keys.map { key -> String in
      if let id = key.accessibilityIdentifier.flatMap({ Self.recordedID[$0] }) { return id }
      return "Digit\((key as? UIButton)?.configuration?.title ?? "?")"
    }
    XCTAssertEqual(ids, cells.map(\.id), file: file, line: line)
    guard ids.count == cells.count else { return }
    let total = keys.reduce(0) { $0 + $1.bounds.width }
    let weights = cells.reduce(0) { $0 + $1.width }
    for (key, cell) in zip(keys, cells) {
      XCTAssertEqual(Double(key.bounds.width / total), cell.width / weights, accuracy: 0.01, cell.id, file: file, line: line)
    }
  }

  /// 「iOS 原生」九键数字模式与九键拼音共用 5×4 布局：左列 `拼音 / #@¥ / 双高 ABC`，中间 `1–9` + 底行 `.,: / 0 / 空格`，右列 `⌫ / 更多 / 双高回车`。
  func testIOSNativeNineKeyNumericModeLayoutAndInteractions() throws {
    let document = SidebarDocument()
    try attach(document)
    select(.nineKey)
    XCTAssertTrue(write(TouchKeyLayoutStyle(nineKey: .iosNative)))
    let controller = keyboard()
    defer { controller.viewDidDisappear(false) }

    try layoutAtRequestedHeight(controller)
    let baselineHeight = height(of: controller)
    let nativeView = try view("iosNativeNineKeyView", in: controller)
    let numbers = try button("iosNativeNineKeyNumbers", in: controller)
    let symbols = try button("iosNativeNineKeySymbols", in: controller)
    let abc = try button("iosNativeNineKeyABC", in: controller)
    let key1 = try button("iosNativeNineKey1", in: controller)
    let key7 = try button("iosNativeNineKey7", in: controller)
    let key8 = try button("iosNativeNineKey8", in: controller)
    let key9 = try button("iosNativeNineKey9", in: controller)
    let punctuation = try button("iosNativeNineKeySpelling", in: controller)
    let zero = try button("iosNativeNineKey0", in: controller)
    let space = try button("iosNativeNineKeySpace", in: controller)
    let middle = try button("iosNativeNineKeyMiddle", in: controller)

    XCTAssertTrue(shown(nativeView))
    XCTAssertTrue(zero.isHidden)

    // 切换到数字模式：保持同一视图与总高度，仅切换键面与底行 0 键显隐
    numbers.sendActions(for: .primaryActionTriggered)
    try layoutAtRequestedHeight(controller)
    XCTAssertTrue(shown(nativeView))
    XCTAssertEqual(height(of: controller), baselineHeight, accuracy: 0.5)
    XCTAssertEqual(numbers.configuration?.title, "拼音")
    XCTAssertEqual(symbols.configuration?.title, "#@¥")
    XCTAssertEqual(abc.configuration?.title, "ABC")
    XCTAssertEqual(key1.configuration?.title, "1")
    for digit in 2...9 {
      XCTAssertEqual(try button("iosNativeNineKey\(digit)", in: controller).configuration?.title, "\(digit)")
    }
    XCTAssertEqual(punctuation.configuration?.title, ".,:")
    XCTAssertFalse(zero.isHidden)
    XCTAssertEqual(zero.configuration?.title, "0")
    XCTAssertEqual(space.configuration?.title, "空格")
    XCTAssertEqual(middle.configuration?.title, "更多")
    XCTAssertNil(middle.configuration?.image)

    // 底行 `.,:` / `0` / `空格` 与上排 `7` / `8` / `9` 等宽对齐
    XCTAssertEqual(punctuation.bounds.width, key7.bounds.width, accuracy: 1.0)
    XCTAssertEqual(zero.bounds.width, key8.bounds.width, accuracy: 1.0)
    XCTAssertEqual(space.bounds.width, key9.bounds.width, accuracy: 1.0)

    // 连续输入 `3` `.,:` `1` `4` 上屏 `3.14`
    try button("iosNativeNineKey3", in: controller).sendActions(for: .primaryActionTriggered)
    punctuation.sendActions(for: .primaryActionTriggered)
    key1.sendActions(for: .primaryActionTriggered)
    try button("iosNativeNineKey4", in: controller).sendActions(for: .primaryActionTriggered)
    XCTAssertEqual(document.text, "3.14")

    // 连续输入 `1` `2` `.,:` `.,:` `.,:` `3` `0` 上屏 `12:30`
    key1.sendActions(for: .primaryActionTriggered)
    try button("iosNativeNineKey2", in: controller).sendActions(for: .primaryActionTriggered)
    punctuation.sendActions(for: .primaryActionTriggered)
    punctuation.sendActions(for: .primaryActionTriggered)
    punctuation.sendActions(for: .primaryActionTriggered)
    try button("iosNativeNineKey3", in: controller).sendActions(for: .primaryActionTriggered)
    zero.sendActions(for: .primaryActionTriggered)
    XCTAssertEqual(document.text, "3.1412:30")

    // 点 `更多` 进入 `#+=` 符号层，再点底行返回键直接回到九键拼音模式
    middle.sendActions(for: .primaryActionTriggered)
    try layoutAtRequestedHeight(controller)
    XCTAssertFalse(shown(nativeView))
    try button("layoutToggleButton", in: controller).sendActions(for: .primaryActionTriggered)
    try layoutAtRequestedHeight(controller)
    XCTAssertTrue(shown(nativeView))
    XCTAssertTrue(zero.isHidden)
    XCTAssertEqual(numbers.configuration?.title, "123")
    XCTAssertEqual(punctuation.configuration?.title, "选拼音")
    XCTAssertEqual(key1.configuration?.title, ",。?!")
    XCTAssertEqual(try button("iosNativeNineKey2", in: controller).configuration?.title, "ABC")

    // 再次进入数字模式后点 `拼音` 返回九键拼音模式
    numbers.sendActions(for: .primaryActionTriggered)
    try layoutAtRequestedHeight(controller)
    XCTAssertEqual(numbers.configuration?.title, "拼音")
    numbers.sendActions(for: .primaryActionTriggered)
    try layoutAtRequestedHeight(controller)
    XCTAssertTrue(zero.isHidden)
    XCTAssertEqual(numbers.configuration?.title, "123")

    // 再次进入数字模式后点 `ABC` 直接进入英文 26 键字母层
    numbers.sendActions(for: .primaryActionTriggered)
    try layoutAtRequestedHeight(controller)
    abc.sendActions(for: .primaryActionTriggered)
    try layoutAtRequestedHeight(controller)
    XCTAssertFalse(shown(nativeView))
    XCTAssertTrue(descendants(controller.view).contains {
      ($0 as? UIButton)?.configuration?.title == "q" && shown($0)
    })
  }

  /// 验证 iOS 原生九键：
  /// 1) 多键仅展示当前已按按键能实际拼出的音节（如 `746` 仅展示 `pin/qin/qi/si/pi/ri`，不含超长补全 `shou/qing/ping/qiong` 与 `P/7`；`96` 仅展示 `wo/yo`）；
  /// 2) 纯声母多键（如 `99`）展示 `w/x/y/z` 并提供中文简拼与单字候选，点选 `w`、`x` 留在顶栏最左侧合并选中气泡（`w` → `wx`）而不提前进输入框；
  /// 3) `746946` 选中 `pin` → 最左侧气泡 `pin` + 右侧 `946` 候选，再选 `yin` → 合并进同一气泡 `pinyin`，退格依次取消 `yin` / 按音节删 `946` / 取消 `pin`。
  func testIOSNativeNineKeyMultiKeyFilteringDoubleNineAndBackspaceRules() throws {
    let previousSyllableBackspace = TouchBackspaceSyllablePreference.isEnabled
    let previousGlideOnly = TouchBackspaceSyllablePreference.glideOnly
    defer {
      TouchBackspaceSyllablePreference.isEnabled = previousSyllableBackspace
      TouchBackspaceSyllablePreference.glideOnly = previousGlideOnly
    }
    let document = SidebarDocument()
    try attach(document)
    select(.nineKey)
    XCTAssertTrue(write(TouchKeyLayoutStyle(nineKey: .iosNative)))
    let controller = keyboard()
    defer { controller.viewDidDisappear(false) }
    TouchBackspaceSyllablePreference.isEnabled = true
    TouchBackspaceSyllablePreference.glideOnly = false

    let topSpellingBar = try view("iosNativeNineKeyTopSpellingBar", in: controller)
    let lockedBubble = try XCTUnwrap(descendants(topSpellingBar).first {
      $0.accessibilityIdentifier == "iosNativeNineKeyTopSpellingBar_lockedPrefixBubble"
    })
    let lockedBubbleLabel = try XCTUnwrap(descendants(topSpellingBar).first {
      $0.accessibilityIdentifier == "iosNativeNineKeyTopSpellingBar_readingPrefix"
    } as? UILabel)
    let deleteBtn = try button("iosNativeNineKeyDelete", in: controller)

    func visibleTopSpellings() -> [UIButton] {
      guard shown(topSpellingBar) else { return [] }
      return descendants(topSpellingBar).compactMap { $0 as? UIButton }.filter { !$0.isHidden }
    }
    func lockedBubbleText() -> String? {
      guard shown(topSpellingBar), !lockedBubble.isHidden else { return nil }
      return lockedBubbleLabel.text
    }
    func visibleStripCandidates() -> [String] {
      descendants(controller.view)
        .compactMap { $0 as? UIButton }
        .filter { ($0.accessibilityIdentifier ?? "").hasPrefix("candidate-") && shown($0) }
        .compactMap { $0.configuration?.attributedTitle.map { String($0.characters) } ?? $0.configuration?.title }
    }

    // 1. 按 `746`：只显示 3 键内能拼出的音节（pin/qin/qi/si/pi/ri），且首选候选词匹配精确音节（亲/品/频/拼），不出现超长补全「手/起码/思念」
    for digit in ["7", "4", "6"] {
      try button("iosNativeNineKey\(digit)", in: controller).sendActions(for: .primaryActionTriggered)
    }
    controller.view.layoutIfNeeded()
    let spellings746 = visibleTopSpellings().compactMap { $0.configuration?.title }
    XCTAssertTrue(spellings746.contains("pin") && spellings746.contains("qin") && spellings746.contains("qi"), "\(spellings746)")
    XCTAssertFalse(
      spellings746.contains(where: { ["shou", "qing", "ping", "qiong", "P", "Q", "R", "S", "7"].contains($0) }),
      "746 顶栏不得出现超长补全音节或字母数字：\(spellings746)")
    XCTAssertTrue(spellings746.allSatisfy { $0.count <= 3 }, "746 所有顶栏音节长度不得超过 3：\(spellings746)")
    let candidates746 = visibleStripCandidates()
    XCTAssertTrue(["亲", "品", "频", "拼"].contains(candidates746.first ?? ""), "746 首选应匹配精确音节 qin/pin 而非超长补全 手：\(candidates746)")
    XCTAssertFalse(
      candidates746.prefix(6).contains(where: { ["手", "起码", "思念", "四年"].contains($0) }),
      "746 首屏候选不得被未按完的超长补全抢占：\(candidates746)")
    deleteBtn.sendActions(for: .touchUpInside)
    controller.view.layoutIfNeeded()
    XCTAssertEqual(visibleTopSpellings(), [], "按音节回删（非仅滑行）下，未确认 746 按一次退格应按音节整段清空")

    // 1b. 按 `96`：只显示 2 键能拼出的 wo/yo，不显示超长补全 you/zou/yong/zong 或 W/X/Y/Z/9
    for digit in ["9", "6"] {
      try button("iosNativeNineKey\(digit)", in: controller).sendActions(for: .primaryActionTriggered)
    }
    controller.view.layoutIfNeeded()
    let spellings96 = visibleTopSpellings().compactMap { $0.configuration?.title }
    XCTAssertTrue(spellings96.contains("wo"), "\(spellings96)")
    XCTAssertTrue(spellings96.allSatisfy { $0.count <= 2 && NineKeySpellingCyclePolicy.isSyllable($0) }, "\(spellings96)")
    deleteBtn.sendActions(for: .touchUpInside)
    controller.view.layoutIfNeeded()
    XCTAssertEqual(visibleTopSpellings(), [], "未确认 96 按一次退格应按音节整段清空")

    // 2. 按 `99`：顶栏提供 `w/x/y/z`，候选栏展示中文候选词，点选 `w` -> `x` 依次合并进最左侧气泡（不进输入框），退格取消 `x`
    for digit in ["9", "9"] {
      try button("iosNativeNineKey\(digit)", in: controller).sendActions(for: .primaryActionTriggered)
    }
    controller.view.layoutIfNeeded()
    XCTAssertEqual(visibleTopSpellings().compactMap { $0.configuration?.title }, ["w", "x", "y", "z"])
    XCTAssertNil(lockedBubbleText())
    XCTAssertFalse(visibleStripCandidates().isEmpty, "99 必须展示中文候选词")

    try XCTUnwrap(visibleTopSpellings().first { $0.configuration?.title == "w" }).sendActions(for: .primaryActionTriggered)
    controller.view.layoutIfNeeded()
    XCTAssertEqual(document.marked, "", "选中 w 不提前写入宿主输入框")
    XCTAssertEqual(lockedBubbleText(), "w")
    let secondNineButtons = visibleTopSpellings()
    XCTAssertEqual(secondNineButtons.compactMap { $0.configuration?.title }, ["w", "x", "y", "z"])
    XCTAssertTrue(secondNineButtons.allSatisfy { !$0.isSelected }, "第二个 9 待选前不应误高亮")
    XCTAssertFalse(visibleStripCandidates().isEmpty)

    try XCTUnwrap(secondNineButtons.first { $0.configuration?.title == "x" }).sendActions(for: .primaryActionTriggered)
    controller.view.layoutIfNeeded()
    XCTAssertEqual(document.marked, "")
    XCTAssertEqual(lockedBubbleText(), "w'x", "连续选中 w 与 x 后应合并进最左侧同一个气泡并以 ' 分词为 w'x")
    XCTAssertEqual(visibleTopSpellings(), [], "两段简拼均已选入左侧气泡后右侧待选清空")
    XCTAssertTrue(visibleStripCandidates().contains("微信"), "\(visibleStripCandidates())")

    deleteBtn.sendActions(for: .touchUpInside)
    controller.view.layoutIfNeeded()
    XCTAssertEqual(lockedBubbleText(), "w")
    XCTAssertEqual(visibleTopSpellings().compactMap { $0.configuration?.title }, ["w", "x", "y", "z"])

    try button("iosNativeNineKeyMiddle", in: controller).sendActions(for: .primaryActionTriggered)
    controller.view.layoutIfNeeded()
    XCTAssertNil(lockedBubbleText())

    // 3. `746946` 退格与最左侧合并气泡：未确认按音节删；选完 `pin` + `yin` 合并为左侧气泡 `pinyin`，按退格先取消 `yin` 供重选 `946`
    for digit in ["7", "4", "6", "9", "4", "6"] {
      try button("iosNativeNineKey\(digit)", in: controller).sendActions(for: .primaryActionTriggered)
    }
    controller.view.layoutIfNeeded()
    deleteBtn.sendActions(for: .touchUpInside)
    controller.view.layoutIfNeeded()
    XCTAssertTrue(visibleTopSpellings().compactMap { $0.configuration?.title }.contains("pin"), "未确认 746946 退一次应删掉 946 保留 746")
    deleteBtn.sendActions(for: .touchUpInside)
    controller.view.layoutIfNeeded()
    XCTAssertFalse(shown(topSpellingBar), "第二次退格应删掉剩余未确认音节 746")

    for digit in ["7", "4", "6", "9", "4", "6"] {
      try button("iosNativeNineKey\(digit)", in: controller).sendActions(for: .primaryActionTriggered)
    }
    controller.view.layoutIfNeeded()
    try XCTUnwrap(visibleTopSpellings().first { $0.configuration?.title == "pin" }).sendActions(for: .primaryActionTriggered)
    controller.view.layoutIfNeeded()
    XCTAssertEqual(document.marked, "")
    XCTAssertEqual(lockedBubbleText(), "pin")
    let afterPinTitles = visibleTopSpellings().compactMap { $0.configuration?.title }
    XCTAssertTrue(afterPinTitles.contains("yin") && afterPinTitles.contains("xin"), "\(afterPinTitles)")
    XCTAssertTrue(afterPinTitles.allSatisfy { $0.count <= 3 }, "946 为 3 键，右侧音节长度不得超过 3：\(afterPinTitles)")

    try XCTUnwrap(visibleTopSpellings().first { $0.configuration?.title == "yin" }).sendActions(for: .primaryActionTriggered)
    controller.view.layoutIfNeeded()
    XCTAssertEqual(document.marked, "")
    XCTAssertEqual(lockedBubbleText(), "pin'yin")
    XCTAssertEqual(visibleTopSpellings(), [])

    deleteBtn.sendActions(for: .touchUpInside)
    controller.view.layoutIfNeeded()
    XCTAssertEqual(lockedBubbleText(), "pin", "选完 pin'yin 后按一次退格应取消 yin，左侧气泡退回 pin")
    let reopened946 = visibleTopSpellings().compactMap { $0.configuration?.title }
    XCTAssertTrue(reopened946.contains("yin") && reopened946.contains("xin"), "应重新展开 946 的候选拼音供重选：\(reopened946)")

    deleteBtn.sendActions(for: .touchUpInside)
    controller.view.layoutIfNeeded()
    XCTAssertEqual(lockedBubbleText(), "pin", "未重选 946 继续按退格应按音节删掉未确认的 946")
    XCTAssertEqual(visibleTopSpellings(), [])

    deleteBtn.sendActions(for: .touchUpInside)
    controller.view.layoutIfNeeded()
    XCTAssertNil(lockedBubbleText(), "再次退格取消 pin 的锁定回到 746 待选态")
    XCTAssertTrue(visibleTopSpellings().compactMap { $0.configuration?.title }.contains("pin"))
    try button("iosNativeNineKeyMiddle", in: controller).sendActions(for: .primaryActionTriggered)
    controller.view.layoutIfNeeded()

    // 4. 开启「仅滑行输入生效」后：逐键点按 `746` 按一次退格只删 1 位（剩 `74`，仍展示 `qi/si/ri/pi` 而不是清空），
    //    但选完 `pin`+`yin` 后按退格仍优先取消 `yin` 供重选 `946`。
    TouchBackspaceSyllablePreference.isEnabled = true
    TouchBackspaceSyllablePreference.glideOnly = true
    for digit in ["7", "4", "6"] {
      try button("iosNativeNineKey\(digit)", in: controller).sendActions(for: .primaryActionTriggered)
    }
    controller.view.layoutIfNeeded()
    deleteBtn.sendActions(for: .touchUpInside)
    controller.view.layoutIfNeeded()
    let afterOneDigitDelete = visibleTopSpellings().compactMap { $0.configuration?.title }
    XCTAssertTrue(afterOneDigitDelete.contains("qi") && !afterOneDigitDelete.contains("pin"),
                  "开启仅滑行输入生效后，逐键点按 746 退一格应只删掉末尾 6 留 74：\(afterOneDigitDelete)")
    try button("iosNativeNineKeyMiddle", in: controller).sendActions(for: .primaryActionTriggered)
    controller.view.layoutIfNeeded()

    for digit in ["7", "4", "6", "9", "4", "6"] {
      try button("iosNativeNineKey\(digit)", in: controller).sendActions(for: .primaryActionTriggered)
    }
    controller.view.layoutIfNeeded()
    try XCTUnwrap(visibleTopSpellings().first { $0.configuration?.title == "pin" }).sendActions(for: .primaryActionTriggered)
    try XCTUnwrap(visibleTopSpellings().first { $0.configuration?.title == "yin" }).sendActions(for: .primaryActionTriggered)
    controller.view.layoutIfNeeded()
    XCTAssertEqual(lockedBubbleText(), "pin'yin")
    deleteBtn.sendActions(for: .touchUpInside)
    controller.view.layoutIfNeeded()
    XCTAssertEqual(lockedBubbleText(), "pin", "仅滑行输入生效开启时，已选完 pin'yin 按退格仍优先取消 yin 供重选 946")
    XCTAssertTrue(visibleTopSpellings().compactMap { $0.configuration?.title }.contains("yin"))

    // 5. 确认候选词上屏到输入框后，按删除键应直接删除输入框正文末尾字，不再回退重组字重选候选词。
    try XCTUnwrap(visibleTopSpellings().first { $0.configuration?.title == "yin" }).sendActions(for: .primaryActionTriggered)
    controller.view.layoutIfNeeded()
    let commitCandidate = try XCTUnwrap(descendants(controller.view).compactMap { $0 as? UIButton }.first {
      $0.accessibilityIdentifier == "candidate-1" && !$0.isHidden
    })
    let committedWord = commitCandidate.configuration?.title ?? commitCandidate.currentTitle ?? ""
    XCTAssertGreaterThanOrEqual(committedWord.count, 2)
    commitCandidate.sendActions(for: .primaryActionTriggered)
    controller.view.layoutIfNeeded()
    XCTAssertTrue(document.text.hasSuffix(committedWord), "候选词应已上屏到输入框")
    let beforeDelete = document.text
    deleteBtn.sendActions(for: .touchUpInside)
    controller.view.layoutIfNeeded()
    XCTAssertEqual(document.text, String(beforeDelete.dropLast()), "上屏后按删除键应直接删掉末尾一字")
    XCTAssertNil(lockedBubbleText(), "上屏后按删除键不得回退重新进入拼音组字态")

    // 6. 26 键全拼确认多字候选词上屏后，按删除键同样直接删掉输入框末尾一字，不回退重组字。
    controller.viewDidDisappear(false)
    select(.quanpin)
    let qController = keyboard()
    defer { qController.viewDidDisappear(false) }
    for letter in ["P", "I", "N", "Y", "I", "N"] {
      let key = try XCTUnwrap(descendants(qController.view).first {
        $0.accessibilityLabel == "字母 \(letter)"
      } as? UIButton)
      key.sendActions(for: .primaryActionTriggered)
    }
    qController.view.layoutIfNeeded()
    let qCommit = try XCTUnwrap(descendants(qController.view).compactMap { $0 as? UIButton }.first {
      $0.accessibilityIdentifier == "candidate-1" && !$0.isHidden
    })
    let qCommittedWord = qCommit.configuration?.title ?? qCommit.currentTitle ?? ""
    XCTAssertGreaterThanOrEqual(qCommittedWord.count, 2)
    qCommit.sendActions(for: .primaryActionTriggered)
    qController.view.layoutIfNeeded()
    XCTAssertTrue(document.text.hasSuffix(qCommittedWord))
    let qBeforeDelete = document.text
    let qDeleteBtn = try XCTUnwrap(descendants(qController.view).first {
      $0.accessibilityLabel == "删除"
    } as? UIButton)
    qDeleteBtn.sendActions(for: .touchUpInside)
    qController.view.layoutIfNeeded()
    XCTAssertEqual(document.text, String(qBeforeDelete.dropLast()), "26 键上屏后按删除键应直接删掉末尾一字")
    XCTAssertEqual(document.marked, "")
  }

  /// 验证 iOS 原生九键顶栏过滤策略：
  /// - 逐键点按（`allowGlideCollapsedAlternatives == false`）严格只留长度不超过未锁定按键数的音节；
  /// - 滑行来源（`allowGlideCollapsedAlternatives == true`）额外放行折叠轨迹与未锁定数字串同前缀的跨码重键音节（如 `24` 下的 `cai/bai/chi`、`26` 下的 `cao/bao/ban/can`、`74` 下的 `shi`、`9464` 下的 `zhong/xiong`），仍屏蔽需额外落键的前缀补全（如 `chao`、`bang`、`shou`、`qing`、`zhuang`）；
  /// - 前段锁定后未锁定尾段按各自来源独立判断，浏览态切换重键音节列表保持稳定。
  func testIOSNativeNineKeyTopBarShowsCollapsedGlideAlternativesWithoutLeakingCompletions() {
    XCTAssertEqual(NineKeySpellingCyclePolicy.collapsedNineKeyDigits(forSyllable: "cai"), "24")
    XCTAssertEqual(NineKeySpellingCyclePolicy.collapsedNineKeyDigits(forSyllable: "bai"), "24")
    XCTAssertEqual(NineKeySpellingCyclePolicy.collapsedNineKeyDigits(forSyllable: "chi"), "24")
    XCTAssertEqual(NineKeySpellingCyclePolicy.collapsedNineKeyDigits(forSyllable: "shi"), "74")
    XCTAssertEqual(NineKeySpellingCyclePolicy.collapsedNineKeyDigits(forSyllable: "zhong"), "9464")
    XCTAssertEqual(NineKeySpellingCyclePolicy.collapsedNineKeyDigits(forSyllable: "nong"), "64")
    XCTAssertNil(NineKeySpellingCyclePolicy.collapsedNineKeyDigits(forSyllable: "A"))

    let raw24 = ["ai", "bi", "ci", "chao", "A", "B", "C", "2", "cai", "bai", "chi"]
    let tapped24 = NineKeySpellingCyclePolicy.nativeDisplayedItems(
      from: raw24, preedit: "24", editingText: "24", allowGlideCollapsedAlternatives: false
    )
    XCTAssertEqual(tapped24.map(\.title), ["ai", "bi", "ci"])

    let glided24 = NineKeySpellingCyclePolicy.nativeDisplayedItems(
      from: raw24, preedit: "24", editingText: "24", allowGlideCollapsedAlternatives: true
    )
    XCTAssertEqual(glided24.map(\.title), ["ai", "bi", "ci", "cai", "bai", "chi"])
    XCTAssertEqual(glided24.map(\.engineIndex), [0, 1, 2, 8, 9, 10])

    let raw26 = ["an", "ao", "bo", "bang", "cong", "A", "2", "cao", "bao", "ban", "can"]
    let glided26 = NineKeySpellingCyclePolicy.nativeDisplayedItems(
      from: raw26, preedit: "26", editingText: "26", allowGlideCollapsedAlternatives: true
    )
    XCTAssertEqual(glided26.map(\.title), ["an", "ao", "bo", "cao", "bao", "ban", "can"])

    let raw74 = ["qi", "si", "pi", "ri", "shou", "qing", "P", "7", "shi"]
    let glided74 = NineKeySpellingCyclePolicy.nativeDisplayedItems(
      from: raw74, preedit: "74", editingText: "74", allowGlideCollapsedAlternatives: true
    )
    XCTAssertEqual(glided74.map(\.title), ["qi", "si", "pi", "ri", "shi"])

    let raw9464 = ["xing", "ying", "zhao", "zhong", "xiong", "zhuang"]
    let glided9464 = NineKeySpellingCyclePolicy.nativeDisplayedItems(
      from: raw9464, preedit: "9464", editingText: "9464", allowGlideCollapsedAlternatives: true
    )
    XCTAssertEqual(glided9464.map(\.title), ["xing", "ying", "zhao", "zhong", "xiong"])

    // 前段锁定 `ni` 后，未锁定尾段 `24` 随其来源决定是否放行滑行重键备选。
    let lockedGlideTail = NineKeySpellingCyclePolicy.nativeDisplayedItems(
      from: raw24, preedit: "ni'24", editingText: "6424", allowGlideCollapsedAlternatives: true
    )
    XCTAssertEqual(lockedGlideTail.map(\.title), ["ai", "bi", "ci", "cai", "bai", "chi"])
    let lockedTapTail = NineKeySpellingCyclePolicy.nativeDisplayedItems(
      from: raw24, preedit: "ni'24", editingText: "6424", allowGlideCollapsedAlternatives: false
    )
    XCTAssertEqual(lockedTapTail.map(\.title), ["ai", "bi", "ci"])

    // 原地浏览滑行备选 `cai`（数字临时展开为 `224`）时，同路径备选仍完整保留且不泄漏超长补全。
    let browsingCai = NineKeySpellingCyclePolicy.nativeDisplayedItems(
      from: raw24, preedit: "cai", editingText: "224", isBrowsing: true, allowGlideCollapsedAlternatives: true
    )
    XCTAssertEqual(browsingCai.map(\.title), ["ai", "bi", "ci", "cai", "bai", "chi"])
  }

  /// 端到端验证 iOS 原生九键下，真实滑行 `2→4` 顶栏露出跨码重键备选（如 `cai`/`bai`/`chi`）且可直接点选锁定，
  /// 切回逐键点按 `24` 后顶栏仍只显示 2 字母音节。
  func testIOSNativeNineKeyGlideDisplaysAndSelectsCollapsedAltSpellingsInTopBar() throws {
    let previousGlide = KeyboardLayoutPreference.glideTyping
    let previousSyllableBackspace = TouchBackspaceSyllablePreference.isEnabled
    let previousGlideOnly = TouchBackspaceSyllablePreference.glideOnly
    defer {
      KeyboardLayoutPreference.glideTyping = previousGlide
      TouchBackspaceSyllablePreference.isEnabled = previousSyllableBackspace
      TouchBackspaceSyllablePreference.glideOnly = previousGlideOnly
    }
    KeyboardLayoutPreference.glideTyping = true
    TouchBackspaceSyllablePreference.isEnabled = true
    TouchBackspaceSyllablePreference.glideOnly = false

    let document = SidebarDocument()
    try attach(document)
    select(.nineKey)
    XCTAssertTrue(write(TouchKeyLayoutStyle(nineKey: .iosNative)))
    let controller = keyboard()
    defer { controller.viewDidDisappear(false) }
    controller.asynchronousInputEnabled = false

    let topSpellingBar = try view("iosNativeNineKeyTopSpellingBar", in: controller)
    let lockedBubble = try XCTUnwrap(descendants(topSpellingBar).first {
      $0.accessibilityIdentifier == "iosNativeNineKeyTopSpellingBar_lockedPrefixBubble"
    })
    let lockedBubbleLabel = try XCTUnwrap(descendants(topSpellingBar).first {
      $0.accessibilityIdentifier == "iosNativeNineKeyTopSpellingBar_readingPrefix"
    } as? UILabel)

    func visibleTopSpellings() -> [UIButton] {
      guard shown(topSpellingBar) else { return [] }
      return descendants(topSpellingBar).compactMap { $0 as? UIButton }.filter { !$0.isHidden }
    }
    func lockedBubbleText() -> String? {
      guard shown(topSpellingBar), !lockedBubble.isHidden else { return nil }
      return lockedBubbleLabel.text
    }

    var digitRects: [Int: CGRect] = [:]
    for digit in 2...9 {
      let key = try button("iosNativeNineKey\(digit)", in: controller)
      digitRects[digit] = key.convert(key.bounds, to: controller.view)
    }
    let frames = GlideTyping.nineKeyFrames(from: digitRects)
    let r2 = try XCTUnwrap(digitRects[2])
    let r4 = try XCTUnwrap(digitRects[4])
    let samples: [GlideTyping.Sample] = (0...12).map { step in
      let t = CGFloat(step) / 12.0
      return GlideTyping.Sample(
        x: r2.midX + (r4.midX - r2.midX) * t,
        y: r2.midY + (r4.midY - r2.midY) * t,
        milliseconds: Double(step * 15)
      )
    }

    controller.fallbackGlideToSession(samples, frames: frames)
    controller.view.layoutIfNeeded()
    let glideTitles = visibleTopSpellings().compactMap { $0.configuration?.title }
    XCTAssertTrue(
      glideTitles.contains("cai") && glideTitles.contains("bai") && glideTitles.contains("chi"),
      "iOS 原生九键滑行 2→4 顶栏应露出跨码重键备选 cai/bai/chi：\(glideTitles)")
    XCTAssertFalse(
      glideTitles.contains(where: { ["chao", "bian", "A", "B", "C", "2"].contains($0) }),
      "iOS 原生九键滑行 2→4 顶栏不得泄漏超长前缀补全或字母数字：\(glideTitles)")

    // 点选顶栏 `cai` 后应正常锁定进左侧气泡并切到 `cai` 候选。
    try XCTUnwrap(visibleTopSpellings().first { $0.configuration?.title == "cai" })
      .sendActions(for: .primaryActionTriggered)
    controller.view.layoutIfNeeded()
    XCTAssertEqual(lockedBubbleText(), "cai", "点选滑行跨码备选 cai 后应锁定进左侧气泡")

    // 清空后改用逐键点按 `2`、`4`，顶栏必须保持原长度上限，不露出 `cai/bai/chi`。
    try button("iosNativeNineKeyMiddle", in: controller).sendActions(for: .primaryActionTriggered)
    controller.view.layoutIfNeeded()
    XCTAssertEqual(controller.currentNineKeyEditingText, "", "点重输应清空滑行组字")
    try button("iosNativeNineKey2", in: controller).sendActions(for: .primaryActionTriggered)
    try button("iosNativeNineKey4", in: controller).sendActions(for: .primaryActionTriggered)
    controller.view.layoutIfNeeded()
    let tapTitles = visibleTopSpellings().compactMap { $0.configuration?.title }
    XCTAssertTrue(
      tapTitles.contains("ai") && tapTitles.contains("bi") && tapTitles.contains("ci"),
      "tapTitles=\(tapTitles) preedit=\(controller.currentNineKeyPreedit) editing=\(controller.currentNineKeyEditingText) raw=\(controller.currentNineKeySpellings)")
    XCTAssertTrue(
      tapTitles.allSatisfy { $0.count <= 2 },
      "逐键点按 24 顶栏不得露出 3 字母重键备选：\(tapTitles)")
  }

  private func attach(_ controller: KeyboardViewController, _ name: String) {
    let attachment = XCTAttachment(image: UIGraphicsImageRenderer(bounds: controller.view.bounds).image { context in
      controller.view.layer.render(in: context.cgContext)
    })
    attachment.name = name
    attachment.lifetime = .keepAlways
    add(attachment)
  }

  private func descendants(_ view: UIView) -> [UIView] {
    [view] + view.subviews.flatMap { descendants($0) }
  }

  private func shown(_ view: UIView) -> Bool {
    sequence(first: view, next: \.superview).allSatisfy { !$0.isHidden }
  }

  private func button(_ identifier: String, in controller: KeyboardViewController) throws -> UIButton {
    try XCTUnwrap(descendants(controller.view).first { $0.accessibilityIdentifier == identifier } as? UIButton,
                  "No button with accessibility identifier \(identifier).")
  }
}
