import XCTest

/// 「输入」页的语言行（`InputLanguage`）：每门语言列出的触屏方案与 Android `TypingPage.Language` 相同。
final class InputLanguageTests: XCTestCase {
  /// 全拼一行列 26、14、18、9 键，与 Android 的 `Language.QUANPIN` 同序。#9653 按方案拆分输入设置时漏了 #9643 加的 18 键，键盘在 18 键时全拼一行既不标默认、面板里也没有它。
  func testQuanpinOffersEveryPinyinLayoutInAndroidOrder() {
    XCTAssertEqual(InputLanguage.quanpin.schemes, [.quanpin, .fourteenKey, .eighteenKey, .nineKey])
    XCTAssertEqual(InputLanguage.of(.eighteenKey), .quanpin)
    XCTAssertEqual(InputLanguage.of(.fourteenKey), .quanpin)
  }

  /// 每个启用的触屏方案恰好属于一门语言，且 iOS 端不提供任何双拼方案。
  func testEveryOfferedSchemeBelongsToExactlyOneLanguage() {
    XCTAssertEqual(ChineseInputScheme.allCases.filter(\.isOfferedByEdition), [.quanpin, .nineKey, .handwriting])
    for scheme in ChineseInputScheme.allCases where scheme.isOfferedByEdition {
      let owners = InputLanguage.allCases.filter { $0.schemes.contains(scheme) }
      XCTAssertEqual(owners.count, 1, "\(scheme) belongs to \(owners)")
    }
    let shuangpinSchemes: [ChineseInputScheme] = [.shuangpin, .ziranma, .microsoft, .shoudao, .nineKeyShuangpin, .cantoneseShuangpin]
    for scheme in shuangpinSchemes {
      XCTAssertFalse(scheme.isOfferedByEdition, "\(scheme) 不应在 iOS 端提供")
      XCTAssertTrue(InputLanguage.allCases.allSatisfy { !$0.schemes.contains(scheme) }, "\(scheme) 不应出现在 InputLanguage 中")
    }
  }

  /// 键盘在全拼 18 键时，全拼一行代表的就是 18 键，面板里打勾的是它，而不是第一个启用的 26 键。
  func testTheQuanpinRowRepresentsTheEighteenKeys() {
    XCTAssertEqual(ChineseInputScheme.represented(among: InputLanguage.quanpin.schemes,
                                                  enabled: [.quanpin, .eighteenKey, .wubi], current: .eighteenKey),
                   .eighteenKey)
  }
}
