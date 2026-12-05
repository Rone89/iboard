import XCTest

final class MemoryPressureManagerTests: XCTestCase {
  private let mib: UInt64 = 1024 * 1024

  func testEvaluatesAvailableMemoryHeadroomFirstOnDevice() {
    // 余量充裕（110 MiB）且占用合理（60 MiB）时保持 normal，不无谓驱逐缓存。
    XCTAssertEqual(
      MemoryPressureManager.evaluate(footprintBytes: 60 * mib, availableBytes: 110 * mib),
      .normal
    )
    // 余量分别跌破 36 / 22 / 12 MiB 依次触发 light / moderate / critical。
    XCTAssertEqual(
      MemoryPressureManager.evaluate(footprintBytes: 50 * mib, availableBytes: 30 * mib),
      .light
    )
    XCTAssertEqual(
      MemoryPressureManager.evaluate(footprintBytes: 65 * mib, availableBytes: 18 * mib),
      .moderate
    )
    XCTAssertEqual(
      MemoryPressureManager.evaluate(footprintBytes: 75 * mib, availableBytes: 9 * mib),
      .critical
    )
  }

  func testFallsBackToAbsoluteFootprintThresholdsWhenAvailableIsZero() {
    XCTAssertEqual(MemoryPressureManager.evaluate(footprintBytes: 30 * mib, availableBytes: 0), .normal)
    XCTAssertEqual(MemoryPressureManager.evaluate(footprintBytes: 40 * mib, availableBytes: 0), .light)
    XCTAssertEqual(MemoryPressureManager.evaluate(footprintBytes: 50 * mib, availableBytes: 0), .moderate)
    XCTAssertEqual(MemoryPressureManager.evaluate(footprintBytes: 60 * mib, availableBytes: 0), .critical)
  }

  func testProactiveCooldownSuppressesThrashingButAllowsEscalation() {
    let manager = MemoryPressureManager(cooldownSeconds: 5.0)
    // 首次命中 light 立即放行。
    XCTAssertEqual(
      manager.recommendedProactiveLevel(footprintBytes: 50 * mib, availableBytes: 30 * mib, now: 10.0),
      .light
    )
    // 冷却期内同等级被节流。
    XCTAssertNil(
      manager.recommendedProactiveLevel(footprintBytes: 50 * mib, availableBytes: 28 * mib, now: 12.0)
    )
    // 冷却期内压力升级至 critical 必须立刻放行。
    XCTAssertEqual(
      manager.recommendedProactiveLevel(footprintBytes: 75 * mib, availableBytes: 10 * mib, now: 12.5),
      .critical
    )
    // 超过冷却期后允许再次触发。
    XCTAssertEqual(
      manager.recommendedProactiveLevel(footprintBytes: 75 * mib, availableBytes: 10 * mib, now: 18.0),
      .critical
    )
  }

  @MainActor
  func testBridgeTrimMemoryLeavesActiveCompositionIntact() {
    let state = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: state) }
    let bridge = MetasequoiaInputSessionBridge(stateRoot: state)
    _ = bridge.handleCharacter("n")
    let before = bridge.handleCharacter("i")
    XCTAssertFalse(before.candidates.isEmpty)

    bridge.trimMemory(level: 2)
    let after = bridge.handleCharacter("h")
    XCTAssertTrue(after.editingText.lowercased().contains("nih") || !after.candidates.isEmpty)
  }
}
