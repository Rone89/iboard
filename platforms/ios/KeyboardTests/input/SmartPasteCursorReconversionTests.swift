import CoreGraphics
import Foundation
import XCTest

final class SmartPasteCursorReconversionTests: XCTestCase {
  // MARK: - 剪贴板智能实体提取

  func testSmartExtractorExtractsChineseAndEnglishOTP() {
    let cn = QuickPasteSmartExtractor.extract(from: "【水杉】您的登录验证码为 482916，5分钟内有效，请勿泄露。")
    XCTAssertEqual(cn?.kind, .otp)
    XCTAssertEqual(cn?.pasteText, "482916")
    XCTAssertEqual(cn?.displayLabel, "验证码 482916")
    XCTAssertEqual(cn?.iconSystemName, "key.fill")

    let en = QuickPasteSmartExtractor.extract(from: "Your security code is 904321. Do not share.")
    XCTAssertEqual(en?.kind, .otp)
    XCTAssertEqual(en?.pasteText, "904321")

    let pickup = QuickPasteSmartExtractor.extract(from: "菜鸟驿站取件码：7382，请尽快领取")
    XCTAssertEqual(pickup?.kind, .otp)
    XCTAssertEqual(pickup?.pasteText, "7382")
    XCTAssertEqual(pickup?.displayLabel, "取件码 7382")
  }

  func testSmartExtractorRejectsYearAndMoneyAsOTP() {
    let falsePositive = QuickPasteSmartExtractor.extract(from: "2026年账单通知：消费¥1280元，请勿泄露验证码。")
    XCTAssertNil(falsePositive)
  }

  func testSmartExtractorExtractsURLWithStrippedTrailingPunctuation() {
    let item = QuickPasteSmartExtractor.extract(from: "看这个仓库 https://www.github.com/apple/swift，文档很清楚！")
    XCTAssertEqual(item?.kind, .url)
    XCTAssertEqual(item?.pasteText, "https://www.github.com/apple/swift")
    XCTAssertEqual(item?.displayLabel, "github.com")
    XCTAssertEqual(item?.iconSystemName, "link")
  }

  func testSmartExtractorExtractsEmailAndPhoneAndSkipsPlainProse() {
    let email = QuickPasteSmartExtractor.extract(from: "联系邮箱：alice.dev@example.com 即可")
    XCTAssertEqual(email?.kind, .email)
    XCTAssertEqual(email?.pasteText, "alice.dev@example.com")

    let phone = QuickPasteSmartExtractor.extract(from: "快递员电话 138-0013-8000")
    XCTAssertEqual(phone?.kind, .phone)
    XCTAssertEqual(phone?.pasteText, "13800138000")

    XCTAssertNil(QuickPasteSmartExtractor.extract(from: "今晚一起吃火锅吗"))
  }

  // MARK: - 2D 光标与文本编辑偏移算法

  func testLineStartAndLineEndOffsets() {
    XCTAssertEqual(TextCursorEditingPolicy.lineStartOffset(beforeCursor: "第一行\n你好世"), -3)
    XCTAssertEqual(TextCursorEditingPolicy.lineStartOffset(beforeCursor: "第一行\n"), 0)
    XCTAssertEqual(TextCursorEditingPolicy.lineStartOffset(beforeCursor: "单行文本"), -4)

    XCTAssertEqual(TextCursorEditingPolicy.lineEndOffset(afterCursor: "界再见\n下一行"), 3)
    XCTAssertEqual(TextCursorEditingPolicy.lineEndOffset(afterCursor: "\n下一行"), 0)
    XCTAssertEqual(TextCursorEditingPolicy.lineEndOffset(afterCursor: "末尾"), 2)
  }

  func testMoveUpAndDownPreserveColumnAcrossNewlinesAndClampShortLines() {
    // 第一行 "abcdef" (6), 第二行 "123|45" (col = 3) -> 上移到第一行 col=3 ("abc|def")，偏移 = -(3 + 1 + 3) = -7
    XCTAssertEqual(TextCursorEditingPolicy.moveUpOffset(beforeCursor: "abcdef\n123"), -7)
    // 第一行较短 "ab" (2), 第二行 "1234|5" (col = 4) -> 上移夹紧到第一行末尾 ("ab|")，偏移 = -(4 + 1 + 0) = -5
    XCTAssertEqual(TextCursorEditingPolicy.moveUpOffset(beforeCursor: "ab\n1234"), -5)
    // 无换行长段退回视觉行宽
    XCTAssertEqual(TextCursorEditingPolicy.moveUpOffset(beforeCursor: String(repeating: "字", count: 30), fallbackLineWidth: 20), -20)

    // 当前在第一行 col = 3 ("abc|def")，下一行 "123456" -> 下移到 "123|456"，偏移 = 3 + 1 + 3 = +7
    XCTAssertEqual(TextCursorEditingPolicy.moveDownOffset(beforeCursor: "abc", afterCursor: "def\n123456"), 7)
    // 下一行较短 "12" (2) -> 下移夹紧到 "12|"，偏移 = 3 + 1 + 2 = +6
    XCTAssertEqual(TextCursorEditingPolicy.moveDownOffset(beforeCursor: "abc", afterCursor: "def\n12\nzzz"), 6)
  }

  func testVerticalCursorStepperRequiresThresholdBeforeStepping() {
    var stepper = SpaceCursorVerticalStepper()
    let doc = UUID()
    stepper.begin(at: 0, document: doc, sensitivity: 1.0)
    // 小于 28pt 的水平拖动伴随抖动绝不误触发换行
    XCTAssertEqual(stepper.advance(to: -10, document: doc), 0)
    XCTAssertEqual(stepper.advance(to: 14, document: doc), 0)
    // 明确上滑跨越门限（-30pt）触发向上 1 行
    XCTAssertEqual(stepper.advance(to: -30, document: doc), -1)
    // 继续上滑一个步距（26pt）再触发向上 1 行
    XCTAssertEqual(stepper.advance(to: -58, document: doc), -1)
    // 换文档自动取消
    XCTAssertEqual(stepper.advance(to: -90, document: UUID()), 0)
    XCTAssertFalse(stepper.isActive)
  }

  // MARK: - 已上屏词回点同音重选

  func testReconversionDistinguishesUmlautFromPlainU() {
    for (hanzi, reading) in [
      ("女", "nv"), ("努", "nu"), ("吕", "lv"), ("路", "lu"), ("绿", "lv"),
      ("旅行", "lvxing"), ("效率", "xiaolv"), ("略", "lve"), ("虐", "nve"),
      ("居", "ju"), ("区", "qu"), ("需", "xu"), ("鱼", "yu"),
    ] {
      XCTAssertEqual(ReconversionPolicy.mandarinPinyin(for: hanzi), reading, hanzi)
    }
  }

  func testReconversionPolicyValidatesSelectionAndConvertsMandarinPinyin() {
    XCTAssertEqual(ReconversionPolicy.selectedHanziToReconvert("以经"), "以经")
    XCTAssertNil(ReconversionPolicy.selectedHanziToReconvert(""))
    XCTAssertNil(ReconversionPolicy.selectedHanziToReconvert("hello"))
    XCTAssertNil(ReconversionPolicy.selectedHanziToReconvert("你好！"))
    XCTAssertNil(ReconversionPolicy.selectedHanziToReconvert("五个汉字超长"))

    XCTAssertEqual(ReconversionPolicy.mandarinPinyin(for: "以经"), "yijing")
    XCTAssertEqual(ReconversionPolicy.mandarinPinyin(for: "你好"), "nihao")

    let filtered = ReconversionPolicy.filterHomophones(
      candidates: ["以经", "已经", "一经", "已", "意境", "已经", "yijing"],
      original: "以经"
    )
    XCTAssertEqual(filtered, ["已经", "一经", "意境"])
  }
}
