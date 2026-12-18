import AVFoundation
import XCTest

final class YKeySoundTests: XCTestCase {
  func testCatalogContainsAll123UniqueEntriesAcross11Groups() {
    XCTAssertEqual(YKeySoundCatalog.all.count, 123)
    XCTAssertEqual(YKeySoundGroup.allCases.count, 11)

    let uniqueIDs = Set(YKeySoundCatalog.all.map(\.id))
    XCTAssertEqual(uniqueIDs.count, 123)

    var groupedCount = 0
    for group in YKeySoundGroup.allCases {
      let items = YKeySoundCatalog.items(in: group)
      XCTAssertFalse(items.isEmpty, "分组 \(group.title) 不应为空")
      groupedCount += items.count
    }
    XCTAssertEqual(groupedCount, 123)
    XCTAssertEqual(YKeySoundCatalog.displayName(forPackID: "system"), "系统按键音")
    XCTAssertEqual(YKeySoundCatalog.displayName(forPackID: "y-blue"), "青轴")
  }

  func testAllBundledZKS1FilesExistAndDecodeCleanly() throws {
    let dir = try XCTUnwrap(YKeySoundCatalog.bundledDirectory(), "未找到随包的 KeySounds 目录")
    let pianoVariants: [(YKeySoundPianoSource, YKeySoundPianoTone)] = [
      (.recorded, .mellow),
      (.recorded, .normal),
      (.synthesized, .mellow),
      (.synthesized, .normal),
    ]

    for item in YKeySoundCatalog.all {
      if item.isPiano {
        for (source, tone) in pianoVariants {
          let name = YKeySoundCatalog.binaryFileName(for: item, pianoSource: source, pianoTone: tone)
          let url = dir.appendingPathComponent(name)
          let decoded = ZKS1SoundBank.decode(from: url, packID: item.packID)
          XCTAssertNotNil(decoded, "钢琴变体解码失败：\(name)")
          XCTAssertEqual(decoded?.clipCount, 45, "钢琴变体槽位数应为 45：\(name)")
          let first = try XCTUnwrap(decoded?.buffers[ZKS1SoundBank.clipURL(packID: item.packID, slot: 0)])
          XCTAssertGreaterThan(first.frameLength, 0)
          XCTAssertEqual(first.format.sampleRate, 44_100)
          XCTAssertEqual(first.format.channelCount, 2)
        }
      } else {
        let name = YKeySoundCatalog.binaryFileName(for: item)
        let url = dir.appendingPathComponent(name)
        let decoded = ZKS1SoundBank.decode(from: url, packID: item.packID)
        XCTAssertNotNil(decoded, "ZKS1 解码失败：\(name)")
        XCTAssertTrue([4, 8, 10].contains(decoded?.clipCount ?? 0), "未知槽位数：\(name)")
      }
    }
  }

  func testSlotCursorMappingsAndSecureLockdown() {
    // 8 槽常规音效
    var cursor = ZKS1SoundBank.SlotCursor()
    let regular = ZKS1SoundBank.SlotSpec(clipCount: 8, fixedPitch: false, isPiano: false)
    XCTAssertEqual(cursor.nextSlot(spec: regular, keyClass: .standard, keyText: "a", now: 1.0, secure: false), 0)
    XCTAssertEqual(cursor.nextSlot(spec: regular, keyClass: .standard, keyText: "b", now: 1.1, secure: false), 1)
    XCTAssertEqual(cursor.nextSlot(spec: regular, keyClass: .standard, keyText: "c", now: 1.2, secure: false), 2)
    XCTAssertEqual(cursor.nextSlot(spec: regular, keyClass: .standard, keyText: "d", now: 1.3, secure: false), 3)
    XCTAssertEqual(cursor.nextSlot(spec: regular, keyClass: .standard, keyText: "e", now: 1.4, secure: false), 0)
    XCTAssertEqual(cursor.nextSlot(spec: regular, keyClass: .space, keyText: " ", now: 1.5, secure: false), 4)
    XCTAssertEqual(cursor.nextSlot(spec: regular, keyClass: .backspace, keyText: nil, now: 1.6, secure: false), 5)
    XCTAssertEqual(cursor.nextSlot(spec: regular, keyClass: .enter, keyText: nil, now: 1.7, secure: false), 6)
    XCTAssertEqual(cursor.nextSlot(spec: regular, keyClass: .function, keyText: "123", now: 1.8, secure: false), 7)

    // 10 槽旋律短句（停顿超过 3 秒归零）
    cursor.reset()
    let melody = ZKS1SoundBank.SlotSpec(clipCount: 10, fixedPitch: true, isPiano: false)
    XCTAssertEqual(cursor.nextSlot(spec: melody, keyClass: .standard, keyText: "a", now: 10.0, secure: false), 0)
    XCTAssertEqual(cursor.nextSlot(spec: melody, keyClass: .standard, keyText: "b", now: 10.2, secure: false), 1)
    XCTAssertEqual(cursor.nextSlot(spec: melody, keyClass: .standard, keyText: "c", now: 13.5, secure: false), 0)
    XCTAssertEqual(cursor.nextSlot(spec: melody, keyClass: .space, keyText: nil, now: 13.6, secure: false), 6)
    XCTAssertEqual(cursor.nextSlot(spec: melody, keyClass: .backspace, keyText: nil, now: 13.7, secure: false), 7)
    XCTAssertEqual(cursor.nextSlot(spec: melody, keyClass: .enter, keyText: nil, now: 13.8, secure: false), 8)
    XCTAssertEqual(cursor.nextSlot(spec: melody, keyClass: .function, keyText: nil, now: 13.9, secure: false), 9)

    // 4 槽透光
    cursor.reset()
    let lamp = ZKS1SoundBank.SlotSpec(clipCount: 4, fixedPitch: true, isPiano: false)
    XCTAssertEqual(cursor.nextSlot(spec: lamp, keyClass: .standard, keyText: "a", now: 1.0, secure: false), 0)
    XCTAssertEqual(cursor.nextSlot(spec: lamp, keyClass: .standard, keyText: "b", now: 1.1, secure: false), 1)
    XCTAssertEqual(cursor.nextSlot(spec: lamp, keyClass: .standard, keyText: "c", now: 1.2, secure: false), 2)
    XCTAssertEqual(cursor.nextSlot(spec: lamp, keyClass: .standard, keyText: "d", now: 1.3, secure: false), 0)
    XCTAssertEqual(cursor.nextSlot(spec: lamp, keyClass: .space, keyText: nil, now: 1.4, secure: false), 3)
    XCTAssertEqual(cursor.nextSlot(spec: lamp, keyClass: .function, keyText: nil, now: 1.5, secure: false), 3)

    // 45 槽钢琴
    cursor.reset()
    let piano = ZKS1SoundBank.SlotSpec(clipCount: 45, fixedPitch: true, isPiano: true)
    XCTAssertEqual(cursor.nextSlot(spec: piano, keyClass: .standard, keyText: "i", now: 1.0, secure: false), 0)
    XCTAssertEqual(cursor.nextSlot(spec: piano, keyClass: .standard, keyText: "a", now: 1.1, secure: false), 2)
    XCTAssertEqual(cursor.nextSlot(spec: piano, keyClass: .standard, keyText: "1", now: 1.2, secure: false), 2)
    XCTAssertEqual(cursor.nextSlot(spec: piano, keyClass: .standard, keyText: "7", now: 1.3, secure: false), 12)
    XCTAssertEqual(cursor.nextSlot(spec: piano, keyClass: .space, keyText: nil, now: 1.4, secure: false), 26)
    XCTAssertEqual(cursor.nextSlot(spec: piano, keyClass: .backspace, keyText: nil, now: 1.5, secure: false), 27)
    XCTAssertEqual(cursor.nextSlot(spec: piano, keyClass: .enter, keyText: nil, now: 1.6, secure: false), 28)
    XCTAssertEqual(cursor.nextSlot(spec: piano, keyClass: .function, keyText: "123", now: 1.7, secure: false), 32)
    let punctSlot = cursor.nextSlot(spec: piano, keyClass: .standard, keyText: "，", now: 1.8, secure: false)
    XCTAssertTrue((34...44).contains(punctSlot))

    // 密码框锁定：所有键恒定返回 0
    XCTAssertEqual(cursor.nextSlot(spec: piano, keyClass: .space, keyText: nil, now: 2.0, secure: true), 0)
    XCTAssertEqual(cursor.nextSlot(spec: piano, keyClass: .standard, keyText: "a", now: 2.1, secure: true), 0)
    XCTAssertEqual(cursor.nextSlot(spec: melody, keyClass: .enter, keyText: nil, now: 2.2, secure: true), 0)
  }

  func testSystemPackPlaybackPolicy() {
    XCTAssertEqual(
      KeySoundPackPolicy.playback(
        soundEnabled: true,
        wanted: YKeySoundCatalog.systemPackID,
        loaded: nil,
        keyClass: .standard,
        secure: false
      ),
      .system
    )
    XCTAssertEqual(
      KeySoundPackPolicy.playback(
        soundEnabled: false,
        wanted: YKeySoundCatalog.systemPackID,
        loaded: nil,
        keyClass: .standard,
        secure: false
      ),
      .silent
    )
  }

  @MainActor
  func testKeyboardSoundPlayerLoadsAndPlaysYKeySounds() {
    let player = KeyboardSoundPlayer(respectHostRecordingSession: false, idlePauseInterval: 2.0)
    let packsToTest: [(String, YKeySoundPianoSource, YKeySoundPianoTone)] = [
      ("y-blue", .recorded, .mellow),
      ("y-guzheng", .recorded, .mellow),
      ("y-lamp", .recorded, .mellow),
      ("y-piano", .recorded, .mellow),
      ("y-piano", .synthesized, .normal),
    ]

    for (pack, source, tone) in packsToTest {
      let exp = expectation(description: "load \(pack) \(source.rawValue)-\(tone.rawValue)")
      player.want(pack, pianoSource: source, pianoTone: tone) {
        exp.fulfill()
      }
      wait(for: [exp], timeout: 5.0)
      XCTAssertEqual(player.loaded?.pack, pack)
      XCTAssertTrue(player.play(keyClass: .standard, keyText: "a", secure: false))
      XCTAssertTrue(player.play(keyClass: .function, keyText: "123", secure: false))
    }

    let sysExp = expectation(description: "switch to system")
    player.want(YKeySoundCatalog.systemPackID) {
      sysExp.fulfill()
    }
    wait(for: [sysExp], timeout: 2.0)
    XCTAssertNil(player.loaded)
    _ = player.flushAudioQueueForTests()
    player.release()
  }

  func testAllYKeySoundPackIDsPassSharedPreferencesPersistence() throws {
    let stateRoot = FileManager.default.temporaryDirectory
      .appendingPathComponent("y-sound-prefs-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: stateRoot, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: stateRoot) }

    let candidates = [YKeySoundCatalog.systemPackID] + YKeySoundCatalog.all.map(\.packID)
    for packID in candidates {
      let saved = MetasequoiaInputSessionBridge.updateSharedPreferences(stateRoot: stateRoot) {
        KeySoundPackPolicy.choose(packID, document: &$0)
      }
      XCTAssertTrue(saved, "共享偏好应允许保存 packID=\(packID)")
    }

    for spotCheck in ["system", "y-blue", "y-piano", "y-guzheng", "y-lamp", "y-dream"] {
      let saved = MetasequoiaInputSessionBridge.updateSharedPreferences(stateRoot: stateRoot) {
        KeySoundPackPolicy.choose(spotCheck, document: &$0)
      }
      XCTAssertTrue(saved)
      let loaded = MetasequoiaInputSessionBridge.loadSharedPreferences(stateRoot: stateRoot)
      XCTAssertEqual(KeySoundPackPolicy.selectedPack(in: loaded), spotCheck)
    }
  }
}
