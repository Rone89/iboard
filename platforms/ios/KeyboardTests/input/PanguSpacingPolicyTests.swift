import XCTest

final class PanguSpacingPolicyTests: XCTestCase {
  func testReadsContextAndFieldOnlyWhenSpacingCanApply() {
    var contextReads = 0
    var fieldReads = 0
    func readContext() -> String? { contextReads += 1; return "甲" }
    func protectedField(_ secure: Bool) -> Bool { fieldReads += 1; return secure }

    XCTAssertEqual(PanguSpacingPolicy.apply(inserting: "App", beforeCursor: readContext(),
                                            enabled: false, isSensitiveOrStructuredField: protectedField(false)), "App")
    XCTAssertEqual(PanguSpacingPolicy.apply(inserting: "。", beforeCursor: readContext(),
                                            enabled: true, isSensitiveOrStructuredField: protectedField(false)), "。")
    XCTAssertEqual(contextReads, 0)
    XCTAssertEqual(fieldReads, 0)

    XCTAssertEqual(PanguSpacingPolicy.apply(inserting: "App", beforeCursor: readContext(),
                                            enabled: true, isSensitiveOrStructuredField: protectedField(true)), "App")
    XCTAssertEqual(contextReads, 0)
    XCTAssertEqual(fieldReads, 1)

    XCTAssertEqual(PanguSpacingPolicy.apply(inserting: "App", beforeCursor: readContext(),
                                            enabled: true, isSensitiveOrStructuredField: protectedField(false)), " App")
    XCTAssertEqual(contextReads, 1)
    XCTAssertEqual(fieldReads, 2)
  }

  func testDisabledByDefaultDoesNotModifyText() {
    XCTAssertEqual(
      PanguSpacingPolicy.apply(inserting: "MacBook", beforeCursor: "我用", enabled: false),
      "MacBook"
    )
    XCTAssertEqual(
      PanguSpacingPolicy.apply(inserting: "电脑", beforeCursor: "MacBook", enabled: false),
      "电脑"
    )
  }

  func testInsertsSingleSpaceAcrossCjkLatinBoundariesInBothDirections() {
    XCTAssertEqual(
      PanguSpacingPolicy.apply(inserting: "MacBook", beforeCursor: "我用", enabled: true),
      " MacBook"
    )
    XCTAssertEqual(
      PanguSpacingPolicy.apply(inserting: "写代码", beforeCursor: "我用 MacBook", enabled: true),
      " 写代码"
    )
    // 已有空格、同语种边界或标点相邻时不重复加空格。
    XCTAssertEqual(
      PanguSpacingPolicy.apply(inserting: "MacBook", beforeCursor: "我用 ", enabled: true),
      "MacBook"
    )
    XCTAssertEqual(
      PanguSpacingPolicy.apply(inserting: "世界", beforeCursor: "你好", enabled: true),
      "世界"
    )
    XCTAssertEqual(
      PanguSpacingPolicy.apply(inserting: "world", beforeCursor: "hello", enabled: true),
      "world"
    )
    XCTAssertEqual(
      PanguSpacingPolicy.apply(inserting: "App", beforeCursor: "打开，", enabled: true),
      "App"
    )
  }

  func testStripsInlineMarkedTextBeforeCheckingBoundary() {
    // 光标前文本尾部包含行内预编辑拼音 `shou'ji`，实际已上屏前文为 `Apple`。
    XCTAssertEqual(
      PanguSpacingPolicy.apply(
        inserting: "手机",
        beforeCursor: "Apple" + "shou'ji",
        inlineMarkedText: "shou'ji",
        enabled: true
      ),
      " 手机"
    )
    // 若实际已上屏前文已经是汉字，则不会因预编辑里的英文字母误加空格。
    XCTAssertEqual(
      PanguSpacingPolicy.apply(
        inserting: "手机",
        beforeCursor: "苹果" + "shou'ji",
        inlineMarkedText: "shou'ji",
        enabled: true
      ),
      "手机"
    )
  }

  func testSkipsSensitiveFieldsUrlsEmailsPathsAndIdentifiers() {
    XCTAssertEqual(
      PanguSpacingPolicy.apply(
        inserting: "test",
        beforeCursor: "密码",
        enabled: true,
        isSensitiveOrStructuredField: true
      ),
      "test"
    )
    for structured in [
      "https://example.com",
      "www.apple.com",
      "user@example.com",
      "/Users/rayc/Desktop",
      "foo_bar",
    ] {
      XCTAssertEqual(
        PanguSpacingPolicy.apply(inserting: "说明", beforeCursor: structured, enabled: true),
        "说明",
        "结构化上下文 \(structured) 后不应插入中英文空格"
      )
    }
  }
}
