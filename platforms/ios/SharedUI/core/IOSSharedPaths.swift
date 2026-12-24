import Foundation

/// iOS 应用与键盘扩展共用的目录和文件写入策略。
enum IOSSharedPaths {
  /// 未签名的模拟器构建取不到 App Group 容器时，使用应用自己的 Application Support。
  static let applicationSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]

  /// 历史上直接放在 App Group 根目录、现统一收归 `Library/Application Support/` 下的 iBoard 持久化项。
  static let legacyRootEntries: [String] = [
    "MSIME",
    "CustomSkins",
    "PersonalDictionary",
    "DictionarySnapshots",
    "ClipboardHistory",
    "VoiceHandoff",
    "VoiceSession",
    "cloud-sync",
    "CloudSync",
    "CommunityLibrary.json",
    "KeyboardSkinTrial.json",
  ]

  private static let migrationLock = NSLock()
  private static var migratedContainers = Set<String>()

  /// 解析 App Group 持久化数据的规范根目录：`<container>/Library/Application Support`。
  ///
  /// Apple 容器访问策略及同组其他应用可能清扫 App Group 根目录下的非标准目录，
  /// 因此全部持久化数据均落盘到 `Library/Application Support/` 下；首次访问时自动将旧版根目录的同名项原子迁入（不覆盖目标已有数据）。
  /// 若当前进程只读（如无完全访问权限的键盘扩展）导致迁移失败、且旧目录 `MSIME/` 仍在根目录而新目录尚无 `MSIME/`，则回退返回旧根目录以维持只读读取，待可写进程完成迁移后自动切换。
  static func persistentRoot(in container: URL, fileManager: FileManager = .default) -> URL {
    let target = container
      .appendingPathComponent("Library", isDirectory: true)
      .appendingPathComponent("Application Support", isDirectory: true)
    let migrated = migrateLegacyRootEntriesIfNeeded(from: container, to: target, fileManager: fileManager)
    if !migrated {
      let legacyState = container.appendingPathComponent("MSIME", isDirectory: true)
      let targetState = target.appendingPathComponent("MSIME", isDirectory: true)
      if fileManager.fileExists(atPath: legacyState.path) && !fileManager.fileExists(atPath: targetState.path) {
        return container
      }
    }
    return target
  }

  /// App Group 持久化根目录（取不到 App Group 容器时返回 nil）。
  static func sharedDataRoot(for identifier: String, fileManager: FileManager = .default) -> URL? {
    guard let container = fileManager.containerURL(forSecurityApplicationGroupIdentifier: identifier) else {
      return nil
    }
    return persistentRoot(in: container, fileManager: fileManager)
  }

  /// 共享数据优先使用 App Group 容器的 `Library/Application Support`，无法获取时使用应用自己的目录。
  static func sharedContainerOrApplicationSupport(for identifier: String, fileManager: FileManager = .default) -> URL {
    sharedDataRoot(for: identifier, fileManager: fileManager) ?? applicationSupport
  }

  @discardableResult
  private static func migrateLegacyRootEntriesIfNeeded(
    from container: URL,
    to target: URL,
    fileManager: FileManager
  ) -> Bool {
    let key = container.standardizedFileURL.path
    migrationLock.lock()
    defer { migrationLock.unlock() }
    if migratedContainers.contains(key) { return true }

    var pending: [(source: URL, destination: URL)] = []
    for name in legacyRootEntries {
      let source = container.appendingPathComponent(name)
      guard fileManager.fileExists(atPath: source.path) else { continue }
      let destination = target.appendingPathComponent(name)
      if fileManager.fileExists(atPath: destination.path) { continue }
      if isSymbolicLink(source, fileManager: fileManager) { continue }
      pending.append((source, destination))
    }

    guard !pending.isEmpty else {
      migratedContainers.insert(key)
      return true
    }

    do {
      try fileManager.createDirectory(at: target, withIntermediateDirectories: true)
    } catch {
      return false
    }

    var allSucceeded = true
    for item in pending {
      if fileManager.fileExists(atPath: item.destination.path) { continue }
      do {
        try fileManager.moveItem(at: item.source, to: item.destination)
      } catch {
        // 多进程并发迁移时若另一进程刚完成导致目标已存在，视为成功。
        if !fileManager.fileExists(atPath: item.destination.path) {
          allSucceeded = false
        }
      }
    }
    if allSucceeded {
      migratedContainers.insert(key)
    }
    return allSucceeded
  }

  private static func isSymbolicLink(_ url: URL, fileManager: FileManager) -> Bool {
    guard let attrs = try? fileManager.attributesOfItem(atPath: url.path),
          let type = attrs[.type] as? FileAttributeType else { return false }
    return type == .typeSymbolicLink
  }

  static func resetMigrationCacheForTesting() {
    migrationLock.lock()
    migratedContainers.removeAll()
    migrationLock.unlock()
  }

  /// Shared protection policy for JSON state written to the shared container.
  static let protectedAtomicWriteOptions: Data.WritingOptions = [
    .atomic,
    .completeFileProtectionUntilFirstUserAuthentication,
  ]

  /// 将已存在的 iOS 数据目录排除在设备备份之外。
  static func excludeFromBackup(_ path: URL, fileManager: FileManager = .default) {
    guard fileManager.fileExists(atPath: path.path) else { return }
    var path = path
    var values = URLResourceValues()
    values.isExcludedFromBackup = true
    try? path.setResourceValues(values)
  }
}
