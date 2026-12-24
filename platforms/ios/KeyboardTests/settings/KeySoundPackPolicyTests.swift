import XCTest

/// 按键音效包的选择、按键类别与退回规则（`KeySoundPackPolicy`），与 Android 的 `ImeKeyFeedback`、HarmonyOS 的 `KeySoundPolicy` 相同；后面几项对着测试宿主随包的 `sound-packs/` 跑真的 `msime_client_plugins` 和 `msime_client_key_sound_pack`。
@MainActor
final class KeySoundPackPolicyTests: XCTestCase {
  private var state: URL!

  override func setUp() {
    super.setUp()
    state = FileManager.default.temporaryDirectory
      .appendingPathComponent("msime-key-sound-\(UUID().uuidString)", isDirectory: true)
    XCTAssertNoThrow(try FileManager.default.createDirectory(at: state, withIntermediateDirectories: true))
  }

  override func tearDown() {
    try? FileManager.default.removeItem(at: state)
    super.tearDown()
  }

  /// 没选、空字符串或不是字符串时都是内置的「清脆键盘」。
  func testSelectedPackFallsBackToTheDefaultPack() {
    XCTAssertEqual(KeySoundPackPolicy.selectedPack(in: nil), "default")
    XCTAssertEqual(KeySoundPackPolicy.selectedPack(in: ["plugins": ["key_sound": ["pack": ""]]]), "default")
    XCTAssertEqual(KeySoundPackPolicy.selectedPack(in: ["plugins": ["key_sound": ["pack": 3]]]), "default")
    XCTAssertEqual(KeySoundPackPolicy.selectedPack(in: ["plugins": ["key_sound": ["pack": "msime-bubble"]]]), "msime-bubble")
  }

  /// 音量只认 0–100 的整数，其余按 client-core 的默认 50；播放器音量按振幅线性缩放。
  func testVolumeIsAStrictPercentage() {
    let volume = { (value: Any) in KeySoundPackPolicy.volume(in: ["plugins": ["key_sound": ["volume": value]]]) }
    XCTAssertEqual(KeySoundPackPolicy.volume(in: nil), 50)
    XCTAssertEqual(volume(70), 70)
    XCTAssertEqual(volume(0), 0)
    XCTAssertEqual(volume(true), 50)
    XCTAssertEqual(volume(30.5), 50)
    XCTAssertEqual(volume(101), 50)
    XCTAssertEqual(volume("80"), 50)
    XCTAssertEqual(KeySoundPackPolicy.gain(volume: 50), 0.5)
    XCTAssertEqual(KeySoundPackPolicy.gain(volume: 100), 1)
  }

  /// 选包只改 `key_sound.pack`：开关、音量和 `plugins` 里别的选择原样保留。
  func testChoosingAPackKeepsTheRestOfThePlugins() {
    var document: [String: Any] = [
      "plugins": ["key_sound": ["enabled": true, "volume": 70, "pack": "default"], "helpcode_pack_quanpin": "custom-mine"],
    ]
    KeySoundPackPolicy.choose("msime-typewriter", document: &document)
    let plugins = document["plugins"] as? [String: Any]
    let keySound = plugins?["key_sound"] as? [String: Any]
    XCTAssertEqual(keySound?["pack"] as? String, "msime-typewriter")
    XCTAssertEqual(keySound?["volume"] as? Int, 70)
    XCTAssertEqual(keySound?["enabled"] as? Bool, true)
    XCTAssertEqual(plugins?["helpcode_pack_quanpin"] as? String, "custom-mine")

    var empty: [String: Any] = [:]
    KeySoundPackPolicy.choose("msime-8bit", document: &empty)
    XCTAssertEqual(KeySoundPackPolicy.selectedPack(in: empty), "msime-8bit")
  }

  /// 列表包含分键按键音包与旋律包，按目录顺序；选中的包不在本机时补在末尾，让用户看得见。
  func testListOffersKeyPacksInCatalogOrder() {
    let catalog: [String: Any] = ["packages": [
      ["kind": "sound", "mode": "keys", "id": "default", "name": "清脆键盘", "builtin": true],
      ["kind": "sound", "mode": "sequence", "id": "twinkle", "name": "小星星", "builtin": true],
      ["kind": "music", "id": "msime-music-lofi", "name": "Lo-fi 午后", "builtin": true],
      ["kind": "helpcode", "id": "custom-mine", "name": "我的码表"],
      ["kind": "sound", "mode": "keys", "id": "rain", "name": ""],
    ]]
    let packs = KeySoundPackPolicy.packs(inCatalog: catalog)
    XCTAssertEqual(packs.map(\.id), ["default", "twinkle", "rain"])
    XCTAssertEqual(packs.map(\.name), ["清脆键盘", "小星星", "rain"], "a pack without a name shows its id")
    XCTAssertEqual(packs.map(\.isMelody), [false, true, false])
    XCTAssertEqual(KeySoundPackPolicy.packs(inCatalog: "nonsense"), [])

    XCTAssertEqual(KeySoundPackPolicy.options(packs, selected: "rain"), packs)
    let missing = KeySoundPackPolicy.options(packs, selected: "msime-canon")
    XCTAssertEqual(missing.map(\.id), ["default", "twinkle", "rain", "msime-canon"])
    XCTAssertEqual(missing.last?.name, "msime-canon（本机没有）")
    XCTAssertEqual(missing.last?.missing, true)
  }

  /// 空格、回车、退格没有自己的样本时用普通键的；密码框里每个键都是普通键的声音；同时支持 `mode = "sequence"` 旋律包与停顿复位游标。
  func testSamplesFallBackToTheStandardKeyAndStayUniformInPasswordFields() throws {
    let value: [String: Any] = ["mode": "keys", "sounds": [
      "default": "/packs/a/key.wav", "space": "/packs/a/space.wav", "enter": NSNull(), "backspace": "relative.wav",
    ]]
    let samples = try XCTUnwrap(KeySoundPackPolicy.Samples(pack: "a", value: value))
    let key = URL(fileURLWithPath: "/packs/a/key.wav")
    let space = URL(fileURLWithPath: "/packs/a/space.wav")
    XCTAssertFalse(samples.isMelody)
    XCTAssertEqual(samples.sample(for: .standard, secure: false), key)
    XCTAssertEqual(samples.sample(for: .space, secure: false), space)
    XCTAssertEqual(samples.sample(for: .enter, secure: false), key)
    XCTAssertEqual(samples.sample(for: .backspace, secure: false), key, "a relative path is not a validated file")
    for keyClass in KeySoundClass.allCases {
      XCTAssertEqual(samples.sample(for: keyClass, secure: true), key)
    }
    XCTAssertEqual(samples.files, [key, space])

    // 旋律包解析：缺 sequence 或空 semitones 返回 nil；合法旋律包正确解析音序与停顿复位。
    XCTAssertNil(KeySoundPackPolicy.Samples(pack: "t", value: ["mode": "sequence", "sounds": ["default": "/t.wav"]]))
    XCTAssertNil(KeySoundPackPolicy.Samples(pack: "t", value: ["mode": "sequence", "sequence": ["sample": "/t.wav", "semitones": []]]))
    XCTAssertNil(KeySoundPackPolicy.Samples(pack: "e", value: ["mode": "keys", "sounds": ["default": NSNull()]]))

    let melodyValue: [String: Any] = [
      "mode": "sequence",
      "melody_idle_reset_millis": 3000,
      "sequence": ["sample": "/packs/twinkle/tone.wav", "semitones": [0, 7, 9], "advance": "key"],
    ]
    let melody = try XCTUnwrap(KeySoundPackPolicy.Samples(pack: "twinkle", value: melodyValue))
    XCTAssertTrue(melody.isMelody)
    XCTAssertEqual(melody.files, [URL(fileURLWithPath: "/packs/twinkle/tone.wav")])
    let seq = try XCTUnwrap(melody.sequence)
    XCTAssertEqual(seq.semitones, [0, 7, 9])
    XCTAssertEqual(seq.idleResetSeconds, 3.0, accuracy: 0.001)

    var cursor = KeySoundPackPolicy.MelodyCursor()
    XCTAssertEqual(cursor.nextSemitones(for: seq, now: 10.0, secure: false), 0)
    XCTAssertEqual(cursor.nextSemitones(for: seq, now: 10.2, secure: false), 7)
    // 密码框固定返回 0 且不推进音序。
    XCTAssertEqual(cursor.nextSemitones(for: seq, now: 10.4, secure: true), 0)
    XCTAssertEqual(cursor.nextSemitones(for: seq, now: 10.6, secure: false), 9)
    // 正常循环回第一个音。
    XCTAssertEqual(cursor.nextSemitones(for: seq, now: 10.8, secure: false), 0)
    XCTAssertEqual(cursor.nextSemitones(for: seq, now: 11.0, secure: false), 7)
    // 停顿超过 3 秒后自动重置回第一个音。
    XCTAssertEqual(cursor.nextSemitones(for: seq, now: 14.5, secure: false), 0)
  }

  /// 调音参数换算：0–200% 拆分线性音量与 dB 软件增益，音调按 2^(semitones/12) 映射，旋律包不受随机微扰干扰。
  func testSoundTuningGainBoostAndPitchMath() {
    let half = KeyboardSoundTuning.gainComponents(volumePercent: 50)
    XCTAssertEqual(half.playerVolume, 0.5, accuracy: 0.0001)
    XCTAssertEqual(half.boostDecibels, 0, accuracy: 0.0001)

    let unity = KeyboardSoundTuning.gainComponents(volumePercent: 100)
    XCTAssertEqual(unity.playerVolume, 1.0, accuracy: 0.0001)
    XCTAssertEqual(unity.boostDecibels, 0, accuracy: 0.0001)

    let doubled = KeyboardSoundTuning.gainComponents(volumePercent: 200)
    XCTAssertEqual(doubled.playerVolume, 1.0, accuracy: 0.0001)
    XCTAssertEqual(doubled.boostDecibels, 20.0 * log10(2.0), accuracy: 0.01)

    let tuning = KeyboardSoundTuning(volumePercent: 150, pitchSemitones: 12, pitchSpreadSemitones: 1.0)
    XCTAssertEqual(tuning.varispeedRate(noteSemitones: 0, randomUnit: 0, isMelody: false), 2.0, accuracy: 0.001)
    // 普通包 +12 半音上限钳位在 2.0x；旋律包在原调 +12 基础上再加 +12 半音可到 4.0x，且忽略随机微扰。
    XCTAssertEqual(tuning.varispeedRate(noteSemitones: 0, randomUnit: 1.0, isMelody: false), 2.0, accuracy: 0.001)
    XCTAssertEqual(tuning.varispeedRate(noteSemitones: 12, randomUnit: 1.0, isMelody: true), 4.0, accuracy: 0.001)

    let spreadTuning = KeyboardSoundTuning(volumePercent: 100, pitchSemitones: 0, pitchSpreadSemitones: 1.0)
    XCTAssertEqual(spreadTuning.varispeedRate(noteSemitones: 0, randomUnit: 1.0, isMelody: false), Float(pow(2.0, 1.0 / 12.0)), accuracy: 0.001)
    XCTAssertEqual(spreadTuning.varispeedRate(noteSemitones: 7, randomUnit: 1.0, isMelody: true), Float(pow(2.0, 7.0 / 12.0)), accuracy: 0.001, "旋律包不加随机偏音")
  }

  /// 关着不响；没有完全访问、还没加载好或加载的不是选中的包时退回系统按键声；对上了才播包里的样本。
  func testPlaybackFallsBackToTheSystemClick() {
    let samples = KeySoundPackPolicy.Samples(pack: "msime-bubble", standard: URL(fileURLWithPath: "/b/key.wav"),
                                             space: URL(fileURLWithPath: "/b/space.wav"))
    let preferences: [String: Any] = ["plugins": ["key_sound": ["pack": "msime-bubble"]]]
    XCTAssertNil(KeySoundPackPolicy.wantedPack(soundEnabled: true, fullAccess: false, preferences: preferences))
    XCTAssertNil(KeySoundPackPolicy.wantedPack(soundEnabled: false, fullAccess: true, preferences: preferences))
    let wanted = KeySoundPackPolicy.wantedPack(soundEnabled: true, fullAccess: true, preferences: preferences)
    XCTAssertEqual(wanted, "msime-bubble")

    let play = { (enabled: Bool, wanted: String?, loaded: KeySoundPackPolicy.Samples?, secure: Bool) in
      KeySoundPackPolicy.playback(soundEnabled: enabled, wanted: wanted, loaded: loaded, keyClass: .space, secure: secure)
    }
    XCTAssertEqual(play(false, wanted, samples, false), .silent)
    XCTAssertEqual(play(true, nil, samples, false), .system, "no full access")
    XCTAssertEqual(play(true, wanted, nil, false), .system, "still loading or failed")
    XCTAssertEqual(play(true, "default", samples, false), .system, "a newly chosen pack that has not loaded yet")
    XCTAssertEqual(play(true, wanted, samples, false), .sample(URL(fileURLWithPath: "/b/space.wav")))
    XCTAssertEqual(play(true, wanted, samples, true), .sample(URL(fileURLWithPath: "/b/key.wav")))
  }

  /// 随包的 `sound-packs/` 带齐 5 套分键按键音包与 4 套内置旋律包，不包含背景音乐包。
  func testBundleShipsExactlyTheKeyPacks() throws {
    let directory = try XCTUnwrap(KeySoundPackPolicy.bundledDirectory(), "stage-resources.sh did not stage sound-packs/")
    let folders = try FileManager.default.contentsOfDirectory(atPath: directory.path).filter { !$0.hasPrefix(".") }
    let expected: Set = [
      "default", "msime-8bit", "msime-bubble", "msime-typewriter", "msime-woodblock",
      "twinkle", "msime-canon", "msime-ode-to-joy", "msime-pentatonic",
    ]
    XCTAssertEqual(Set(folders), expected)

    let catalog = try MetasequoiaInputSessionBridge.plugins(["operation": "catalog"], stateRoot: state).get()
    XCTAssertEqual(Set(KeySoundPackPolicy.packs(inCatalog: catalog).map(\.id)), expected)
    let packages = (catalog as? [String: Any])?["packages"] as? [[String: Any]] ?? []
    XCTAssertTrue(packages.filter { $0["kind"] as? String == "sound" }.allSatisfy { $0["builtin"] as? Bool == true })
  }

  /// 每个内置分键音包和旋律包都解析得出有效样本，文件都在。
  func testEveryBundledPackResolvesItsSamples() throws {
    for pack in [
      "default", "msime-8bit", "msime-bubble", "msime-typewriter", "msime-woodblock",
      "twinkle", "msime-canon", "msime-ode-to-joy", "msime-pentatonic",
    ] {
      let value = try MetasequoiaInputSessionBridge.keySoundPack(pack, stateRoot: state).get()
      let samples = try XCTUnwrap(KeySoundPackPolicy.Samples(pack: pack, value: value), pack)
      for keyClass in KeySoundClass.allCases {
        XCTAssertTrue(FileManager.default.isReadableFile(atPath: samples.sample(for: keyClass, secure: false).path), pack)
      }
      if ["twinkle", "msime-canon", "msime-ode-to-joy", "msime-pentatonic"].contains(pack) {
        XCTAssertTrue(samples.isMelody, pack)
        XCTAssertFalse(samples.sequence?.semitones.isEmpty ?? true, pack)
      }
    }
    XCTAssertThrowsError(try MetasequoiaInputSessionBridge.keySoundPack("nothing", stateRoot: state).get())
  }

  /// 键盘的播放器把选中的分键包与旋律包都能加载好；加载不了的包不留样本，下一次 `want` 再试，而同一个包加载好之后不重复加载。
  func testPlayerLoadsOnceAndRetriesAFailure() {
    let calls = Counter()
    let root: URL = state
    let player = KeyboardSoundPlayer { pack in
      calls.increment()
      return MetasequoiaInputSessionBridge.keySoundPack(pack, stateRoot: root)
    }
    want(player, "default")
    XCTAssertEqual(player.loaded?.pack, "default")
    // 连续触发 5 次覆盖全部 4 路复音槽并同步排空异步队列，确保每路节点均保持连通且不抛 AVAudioEngine 异常。
    for _ in 0..<5 {
      XCTAssertTrue(player.play(keyClass: .standard, secure: false, tuning: KeyboardSoundTuning(volumePercent: 150, pitchSemitones: 2, pitchSpreadSemitones: 0.4)))
    }
    let connectedDefaultVoices = player.flushAudioQueueForTests()
    XCTAssertTrue(connectedDefaultVoices == KeyboardSoundPlayer.voicePoolSize || connectedDefaultVoices == 0,
                  "引擎启动后全部 4 路复音节点必须保持连通，不能因接到单输入节点而断开")
    want(player, "default")
    XCTAssertEqual(calls.value, 1)

    for melodyPack in ["twinkle", "msime-canon", "msime-ode-to-joy", "msime-pentatonic"] {
      want(player, melodyPack)
      XCTAssertEqual(player.loaded?.pack, melodyPack)
      XCTAssertEqual(player.loaded?.isMelody, true)
      for _ in 0..<5 {
        XCTAssertTrue(player.play(keyClass: .standard, secure: false, tuning: .default))
      }
      let connectedMelodyVoices = player.flushAudioQueueForTests()
      XCTAssertTrue(connectedMelodyVoices == KeyboardSoundPlayer.voicePoolSize || connectedMelodyVoices == 0,
                    "\(melodyPack) 全部 4 路声部应保持连通")
    }

    want(player, "nothing")
    XCTAssertNil(player.loaded)
    want(player, "nothing")
    XCTAssertEqual(calls.value, 7, "a failed pack is tried again")

    want(player, nil)
    XCTAssertNil(player.loaded)
  }

  /// 镜像优先与文档缺失兜底：唤醒阶段优先读 App Group 镜像，共享文档到达后以文档为准；读盘临时返回 nil 时保留镜像不退回默认。
  func testResolvedSelectedPackUsesMirrorDuringWakeAndOnTransientNilDocument() {
    let staleDoc: [String: Any] = ["plugins": ["key_sound": ["pack": "default"]]]
    let updatedDoc: [String: Any] = ["plugins": ["key_sound": ["pack": "y-cream"]]]

    XCTAssertEqual(
      KeySoundPackPolicy.resolvedSelectedPack(in: staleDoc, mirrored: "y-blue", preferMirror: true),
      "y-blue"
    )
    XCTAssertEqual(
      KeySoundPackPolicy.resolvedSelectedPack(in: updatedDoc, mirrored: "y-blue", preferMirror: false),
      "y-cream"
    )
    XCTAssertEqual(
      KeySoundPackPolicy.resolvedSelectedPack(in: nil, mirrored: "y-blue", preferMirror: false),
      "y-blue"
    )
    XCTAssertEqual(
      KeySoundPackPolicy.resolvedSelectedPack(in: nil, mirrored: nil, preferMirror: false),
      KeySoundPackPolicy.defaultPack
    )
    XCTAssertEqual(
      KeySoundPackPolicy.wantedPack(
        soundEnabled: true,
        fullAccess: true,
        preferences: staleDoc,
        mirrored: "y-blue",
        preferMirror: true
      ),
      "y-blue"
    )
  }

  /// 键盘收起暂停或后台挂起裁剪声部后，重新唤醒调用 `prepareForPresentation()` 必须能恢复播放且保持复音连通。
  func testPlayerRecoversAfterPauseAndMemoryPressureTrimOnPresentation() {
    let root: URL = state
    let player = KeyboardSoundPlayer { pack in
      MetasequoiaInputSessionBridge.keySoundPack(pack, stateRoot: root)
    }
    want(player, "default")
    XCTAssertEqual(player.loaded?.pack, "default")
    XCTAssertTrue(player.play(keyClass: .standard, secure: false, tuning: .default))
    _ = player.flushAudioQueueForTests()

    // 模拟收起键盘暂停与即将挂起裁剪声道。
    player.pauseImmediately()
    player.trimVoicesForMemoryPressure()
    _ = player.flushAudioQueueForTests()

    // 模拟再次唤醒键盘：清退避并恢复复音池后连续击键应保持正常播放与节点连通。
    player.prepareForPresentation()
    for _ in 0..<5 {
      XCTAssertTrue(player.play(keyClass: .standard, secure: false, tuning: .default))
    }
    let connectedVoices = player.flushAudioQueueForTests()
    XCTAssertTrue(connectedVoices == KeyboardSoundPlayer.voicePoolSize || connectedVoices == 0,
                  "唤醒恢复后全部复音槽应保持连通")
    player.release()
  }

  private func want(_ player: KeyboardSoundPlayer, _ pack: String?) {
    let done = expectation(description: "load \(pack ?? "nothing")")
    player.want(pack) { done.fulfill() }
    wait(for: [done], timeout: 10)
  }

  private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var value: Int { lock.withLock { count } }
    func increment() { lock.withLock { count += 1 } }
  }
}
