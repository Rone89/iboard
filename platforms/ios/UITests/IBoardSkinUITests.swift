import XCTest

/// 端到端验收 `iBoard` 光学键帽内置皮肤在宿主皮肤页的展示、切换、持久化与浅/深色实时预览。
final class IBoardSkinUITests: XCTestCase {
  @MainActor
  func testSelectIBoardSkinAndToggleLightDarkPreview() throws {
    continueAfterFailure = false
    let app = XCUIApplication()
    app.launchArguments = ["-hasSeenOnboarding", "YES"]
    app.launch()

    XCTAssertTrue(app.navigationBars.firstMatch.waitForExistence(timeout: 8), "主页导航栏应正常呈现")
    capture("ui-home-native-light.png")

    // 先向上滑动将「皮肤」行抬离底部悬浮搜索栏再点击。
    app.swipeUp()
    let skinLink = app.buttons["skinSettingsLink"].firstMatch
    XCTAssertTrue(skinLink.waitForExistence(timeout: 5), "主页应展示皮肤入口 skinSettingsLink")
    skinLink.tap()

    XCTAssertTrue(app.navigationBars["皮肤"].waitForExistence(timeout: 6), "点击皮肤入口后应进入皮肤页")
    capture("ui-skin-gallery-default.png")

    let nativeTile = app.buttons["skin_native"].firstMatch
    let iboardTile = app.buttons["skin_iboard"].firstMatch
    XCTAssertTrue(nativeTile.waitForExistence(timeout: 6), "皮肤页内置区应展示「原生」皮肤卡片")
    XCTAssertTrue(iboardTile.waitForExistence(timeout: 6), "皮肤页内置区应展示「iBoard」皮肤卡片")

    // 点选 iBoard 皮肤并确认英雄舞台与选中态同步更新。
    iboardTile.tap()
    XCTAssertTrue(app.staticTexts["iBoard · 光学键帽"].waitForExistence(timeout: 4), "英雄舞台标题应切换为 iBoard · 光学键帽")
    XCTAssertEqual(iboardTile.value as? String, "已选择")
    capture("ui-skin-iboard-light.png")

    // 切换舞台与内置卡片的深色预览。
    let previewToggle = app.buttons["切换浅色与深色皮肤预览"]
    XCTAssertTrue(previewToggle.waitForExistence(timeout: 3))
    previewToggle.tap()
    sleep(1)
    capture("ui-skin-iboard-dark-preview.png")

    // 返回主页查看实时键帽舞台渲染 `iBoard` 效果（26 键与 9 键）。
    app.navigationBars.buttons.element(boundBy: 0).tap()
    XCTAssertTrue(app.staticTexts["iBoard · 实时键帽预览"].waitForExistence(timeout: 5), "首页键帽舞台副标题应实时同步为 iBoard")
    capture("ui-home-iboard-26key-light.png")
    let nineKeyBtn = app.buttons["9 键"].firstMatch
    if nineKeyBtn.waitForExistence(timeout: 3) {
      nineKeyBtn.tap()
      sleep(1)
      capture("ui-home-iboard-9key-light.png")
    }

    // 恢复为默认原生皮肤，避免污染后续 UI 测试。
    app.swipeUp()
    XCTAssertTrue(skinLink.waitForExistence(timeout: 5))
    skinLink.tap()
    XCTAssertTrue(nativeTile.waitForExistence(timeout: 6))
    nativeTile.tap()
    XCTAssertTrue(app.staticTexts["原生 · Liquid Glass"].waitForExistence(timeout: 4))
  }

  private func capture(_ filename: String) {
    guard let dir = ProcessInfo.processInfo.environment["MSIME_CAPTURE_DIR"], !dir.isEmpty else { return }
    let screenshot = XCUIScreen.main.screenshot()
    let url = URL(fileURLWithPath: dir).appendingPathComponent(filename)
    try? screenshot.pngRepresentation.write(to: url)
  }
}
