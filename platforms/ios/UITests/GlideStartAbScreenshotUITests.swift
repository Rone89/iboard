import XCTest

/// 把「设置 → 开发者选项 → 滑行起滑 A/B」页和开发者选项页各截一张图留档，仅截图、不写数据。
@MainActor
final class GlideStartAbScreenshotUITests: XCTestCase {
  override func setUp() {
    super.setUp()
    continueAfterFailure = false
  }

  func testOpenGlideStartAbPage() throws {
    let app = XCUIApplication()
    app.launchArguments = ["-hasCompletedOnboarding", "YES"]
    app.launch()

    // 从首页进开发者选项页。
    app.tabBars.buttons["首页"].waitForExistence(timeout: 15)
    for _ in 0..<8 where !app.buttons["developerOptionsLink"].isHittable { app.swipeUp() }
    XCTAssertTrue(app.buttons["developerOptionsLink"].isHittable)
    app.buttons["developerOptionsLink"].tap()

    // 开发者选项页：新的两项条目在。
    let recorder = app.switches["developerGlideStartTouchToggle"].firstMatch
    XCTAssertTrue(recorder.waitForExistence(timeout: 5))
    let link = app.buttons["glideStartAbLink"].firstMatch
    XCTAssertTrue(link.waitForExistence(timeout: 5))
    saveScreenshot(app.screenshot(), name: "glide-start-ab-developer")

    // 详情页：曲线 Picker 和导出、清空行都在。
    link.tap()
    XCTAssertTrue(app.navigationBars["滑行起滑 A/B"].waitForExistence(timeout: 5))
    XCTAssertTrue(app.buttons["glideStartCurve"].firstMatch.waitForExistence(timeout: 3) || app.otherElements["glideStartCurve"].firstMatch.waitForExistence(timeout: 3))
    saveScreenshot(app.screenshot(), name: "glide-start-ab-page")
  }

  private func saveScreenshot(_ screenshot: XCUIScreenshot, name: String) {
    let attachment = XCTAttachment(screenshot: screenshot)
    attachment.name = name
    attachment.lifetime = .keepAlways
    add(attachment)
    let path = "/tmp/\(name).png"
    try? screenshot.pngRepresentation.write(to: URL(fileURLWithPath: path))
  }
}
