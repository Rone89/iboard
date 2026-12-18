import Foundation
import XCTest

/// 集中管理 iOS 单元测试的引擎状态目录，避免每个用例重复触发 `76.5 MB` 词库代次拷贝及 `tmp/` 残留泄漏。
///
/// - 只读场景（仅读随包 `EngineResources` 或不写共享状态）：调用 `readOnlyBridge`，直接走 `sharedStateWritable: false` 零拷贝布局。
/// - 需要独立可写偏好/词库隔离的场景：调用 `makeSeededState`，全测试进程仅准备 1 份母版代次目录，后续用例通过 APFS `copyItem`（底层 `clonefile`）毫秒级克隆出隔离目录，并由 `addTeardownBlock` 与 `XCTestObservation` 双重兜底清理。
@MainActor
enum MSIMETestState {
  private static var templateRoot: URL?
  private static var trackedPaths: [URL] = []
  private static var observerRegistered = false

  /// 创建只读零拷贝桥接：不往 `stateRoot` 写任何文件，也不复制随包词库，仅在 `privateRoot` 中存放极小的校验标记与缓存。
  static func readOnlyBridge(
    in testCase: XCTestCase? = nil,
    prefix: String = "msime-ro",
    startsSuspended: Bool = true
  ) -> MetasequoiaInputSessionBridge {
    ensureObserverRegistered()
    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
    trackForCleanup(root, in: testCase)
    let state = root.appendingPathComponent("state", isDirectory: true)
    let privateRoot = root.appendingPathComponent("private", isDirectory: true)
    return MetasequoiaInputSessionBridge(
      stateRoot: state,
      startsSuspended: startsSuspended,
      sharedStateWritable: false,
      privateRoot: privateRoot)
  }

  /// 基于进程级单次预热的母版代次目录，以 APFS 写时复制克隆出一份完全隔离的可写 `stateRoot`。
  /// 克隆得到的目录已带有就绪的 `.ready` 代次，随后初始化 `MetasequoiaInputSessionBridge(stateRoot:)` 会直接命中复用快路径，跳过全库复制与索引重建。
  static func makeSeededState(
    in testCase: XCTestCase? = nil,
    prefix: String = "msime-state"
  ) throws -> URL {
    ensureObserverRegistered()
    let template = try preparedTemplateRoot()
    let destination = FileManager.default.temporaryDirectory
      .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
    // 先登记清理再执行克隆，防止中途失败留下半截目录。
    trackForCleanup(destination, in: testCase)
    try FileManager.default.copyItem(at: template, to: destination)
    return destination
  }

  /// 全进程只准备一次母版状态目录；准备完成即释放挂起的桥接，不在进程里长期持有任何词库文件锁。
  private static func preparedTemplateRoot() throws -> URL {
    if let existing = templateRoot, FileManager.default.fileExists(atPath: existing.path) {
      return existing
    }
    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("msime-seeded-template-\(ProcessInfo.processInfo.processIdentifier)-\(UUID().uuidString)", isDirectory: true)
    trackedPaths.append(root)
    let bridge = MetasequoiaInputSessionBridge(stateRoot: root, startsSuspended: true)
    guard !bridge.initializationFailed else {
      try? FileManager.default.removeItem(at: root)
      throw NSError(
        domain: "MSIMETestState",
        code: 1,
        userInfo: [NSLocalizedDescriptionKey: "测试母版状态目录准备失败"])
    }
    templateRoot = root
    return root
  }

  private static func trackForCleanup(_ url: URL, in testCase: XCTestCase?) {
    trackedPaths.append(url)
    testCase?.addTeardownBlock {
      try? FileManager.default.removeItem(at: url)
    }
  }

  private static func ensureObserverRegistered() {
    guard !observerRegistered else { return }
    observerRegistered = true
    XCTestObservationCenter.shared.addTestObserver(TestBundleCleanupObserver.shared)
  }

  fileprivate static func sweepTrackedPaths() {
    let paths = trackedPaths
    trackedPaths.removeAll()
    templateRoot = nil
    for path in paths {
      try? FileManager.default.removeItem(at: path)
    }
  }
}

/// 测试包结束时统一回收母版目录与可能残留的临时目录，防止异常退出后在模拟器 `tmp/` 堆积。
private final class TestBundleCleanupObserver: NSObject, XCTestObservation {
  static let shared = TestBundleCleanupObserver()

  func testBundleDidFinish(_ testBundle: Bundle) {
    if Thread.isMainThread {
      MainActor.assumeIsolated { MSIMETestState.sweepTrackedPaths() }
    } else {
      DispatchQueue.main.sync {
        MainActor.assumeIsolated { MSIMETestState.sweepTrackedPaths() }
      }
    }
  }
}

@MainActor
final class IsolatedTestStateSupportTests: XCTestCase {
  func testReadOnlyBridgeAvoidsWritingSharedState() throws {
    let bridge = MSIMETestState.readOnlyBridge(in: self, prefix: "msime-ro-verify")
    XCTAssertFalse(bridge.initializationFailed)
    XCTAssertTrue(bridge.sharedStateIsReadOnly)
    XCTAssertNotNil(bridge.candidateGlossResources())
  }

  func testSeededStatesAreIsolatedBetweenClones() throws {
    let first = try MSIMETestState.makeSeededState(in: self, prefix: "msime-seed-a")
    let second = try MSIMETestState.makeSeededState(in: self, prefix: "msime-seed-b")
    XCTAssertNotEqual(first, second)
    XCTAssertTrue(MetasequoiaInputSessionBridge.updateSharedPreferences(stateRoot: first) {
      $0["learning"] = false
    })
    XCTAssertTrue(MetasequoiaInputSessionBridge.updateSharedPreferences(stateRoot: second) {
      $0["learning"] = true
    })
    XCTAssertEqual(
      MetasequoiaInputSessionBridge.loadSharedPreferences(stateRoot: first)?["learning"] as? Bool,
      false)
    XCTAssertEqual(
      MetasequoiaInputSessionBridge.loadSharedPreferences(stateRoot: second)?["learning"] as? Bool,
      true)
  }
}
