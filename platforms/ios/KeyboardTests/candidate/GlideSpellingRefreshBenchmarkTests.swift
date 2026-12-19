import QuartzCore
import UIKit
import XCTest

/// 隔离副本 A/B 验证用的滑行拼音条刷新基准，仅在设置 `MSIME_GLIDE_SPELL_BENCH=1` 时执行。
@MainActor
final class GlideSpellingRefreshBenchmarkTests: XCTestCase {
  /// 两组合成拼音，组内与组间所有标题和 `raw` 均互不相同。
  private let firstTitles = ["ni", "yi", "bi", "pi", "mi", "di", "ti", "li"]
  private let secondTitles = ["hao", "mao", "bao", "pao", "dao", "tao", "lao", "nao"]

  /// 顺序测量两种场景：两组同为 `selectedIndex=0` 的拼音列表轮流刷新，以及实时预览后切回变更词串。
  func testSequentialSpellingUpdates() throws {
    guard ProcessInfo.processInfo.environment["MSIME_GLIDE_SPELL_BENCH"] == "1" else {
      throw XCTSkip("未设置 MSIME_GLIDE_SPELL_BENCH=1，跳过滑行拼音条刷新基准")
    }

    let skin = KeyboardTheme.current
    let firstItems = makeItems(firstTitles)
    let secondItems = makeItems(secondTitles)

    // 场景一：轮流切换两组完整不同标题与 raw 的拼音列表，选中项均为 0。
    do {
      let bar = makeBar()
      var useSecondGroup = false
      let median = measure { _ in
        useSecondGroup.toggle()
        let items = useSecondGroup ? secondItems : firstItems
        bar.update(
          items: items,
          selectedIndex: 0,
          readingPrefix: nil,
          skin: skin,
          palette: nil,
          canvasLoaded: false
        )
      }
      log(scene: "sequential", median: median)
      assertFinalState(bar: bar, expectedItems: useSecondGroup ? secondItems : firstItems)
    }

    // 场景二：先显示实时预览拼音，再切回变更后的拼音列表。
    do {
      let bar = makeBar()
      var useSecondGroup = false
      let median = measure { _ in
        let reading = useSecondGroup ? "hao'mao" : "ni'hao"
        bar.showPreviewReading(reading, skin: skin, palette: nil)
        useSecondGroup.toggle()
        let items = useSecondGroup ? secondItems : firstItems
        bar.update(
          items: items,
          selectedIndex: 0,
          readingPrefix: nil,
          skin: skin,
          palette: nil,
          canvasLoaded: false
        )
      }
      log(scene: "preview-return", median: median)
      assertFinalState(bar: bar, expectedItems: useSecondGroup ? secondItems : firstItems)
    }
  }

  private func makeBar() -> NineKeyStripSpellingBar {
    let bar = NineKeyStripSpellingBar(
      accessibilityIdentifier: "benchGlideSpellingBar",
      itemIdentifierPrefix: "benchGlideSpelling_",
      showsSeparators: true
    )
    bar.frame = CGRect(x: 0, y: 0, width: 440, height: 28)
    return bar
  }

  private func makeItems(_ titles: [String]) -> [NineKeySpellingCyclePolicy.DisplayedItem] {
    titles.enumerated().map { index, title in
      NineKeySpellingCyclePolicy.DisplayedItem(title: title, raw: title, engineIndex: index)
    }
  }

  /// 先预热 20 次，再执行 20 批、每批 20 次刷新；每批外层包 `autoreleasepool`，
  /// 返回 20 个批次平均毫秒的中位数。
  private func measure(_ body: (Int) -> Void) -> Double {
    for index in 0..<20 {
      autoreleasepool {
        body(index)
      }
    }

    var batchAverages: [Double] = []
    for _ in 0..<20 {
      autoreleasepool {
        let start = CACurrentMediaTime()
        for index in 0..<20 {
          body(index)
        }
        let elapsedMilliseconds = (CACurrentMediaTime() - start) * 1000
        batchAverages.append(elapsedMilliseconds / 20)
      }
    }

    let sorted = batchAverages.sorted()
    let middle = sorted.count / 2
    return (sorted[middle - 1] + sorted[middle]) / 2
  }

  private func log(scene: String, median: Double) {
    let formatted = String(format: "%.4f", locale: Locale(identifier: "en_US_POSIX"), median)
    print("GLIDE_SPELL_BENCH scene=\(scene) median=\(formatted)")
  }

  /// 断言末次刷新后的选中索引、实际按钮数以及按钮标题与最后一组一致。
  private func assertFinalState(
    bar: NineKeyStripSpellingBar,
    expectedItems: [NineKeySpellingCyclePolicy.DisplayedItem]
  ) {
    let buttons = visibleButtons(in: bar.scrollView)
    XCTAssertEqual(bar.appliedSelectedIndex, 0)
    XCTAssertEqual(buttons.count, expectedItems.count)
    XCTAssertEqual(buttons.map { $0.configuration?.title }, expectedItems.map(\.title))
    XCTAssertEqual(buttons.first?.isSelected, true)
    XCTAssertFalse(bar.scrollView.isHidden)
  }

  private func visibleButtons(in root: UIView) -> [UIButton] {
    var buttons: [UIButton] = []
    func visit(_ view: UIView) {
      if let button = view as? UIButton, !button.isHidden {
        buttons.append(button)
      }
      for subview in view.subviews {
        visit(subview)
      }
    }
    visit(root)
    return buttons
  }
}
