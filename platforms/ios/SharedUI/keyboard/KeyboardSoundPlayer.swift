import AVFoundation
import Foundation

/// 键盘扩展与设置页试听共用的低延迟按键音效引擎（`AVAudioEngine`）。
///
/// 音频拓扑：
/// - 4 路独立复音槽 `AVAudioPlayerNode → AVAudioUnitVarispeed`，每声独立变调，旋律包连弹或普通包快打互不拉扯音高；
/// - 汇入零频段 `AVAudioUnitEQ` 作为无损软件增益级（`globalGain: 0...6.02 dB`），支持 0%–200% 音量放大；
/// - 再进入 `engine.mainMixerNode`，会话采用 `.ambient`（与音乐混音、跟随静音键）。
///
/// 工程保障：
/// - 解码、引擎启停、调度播放全部运行在独立串行队列 `app.msime.ios.key-sound`，主线程按键零阻塞；
/// - 空闲 `idlePauseInterval` 秒后自动暂停引擎省电；在设置 App 中自动尊重正在进行的语音录音会话（`VoiceSessionService`）；
/// - 遭遇宿主音频打断或独占会话时按指数退避恢复，避免每次击键反复撞击 `AVAudioSession`。
@MainActor
final class KeyboardSoundPlayer {
  /// 并发复音槽数量：4 路独立 Varispeed 通道，保证快速连打与旋律包延音叠响互不掐断、互不变调。
  static let voicePoolSize = 4
  /// 默认空闲休眠时长（秒）：停打后自动暂停 `AVAudioEngine` 释放音频硬件功耗。
  static let defaultIdlePauseInterval: TimeInterval = 8.0
  /// 单个样本解码时长上限（秒），严控键盘扩展进程内存红线。
  static let maxDecodedSampleSeconds: TimeInterval = 2.0

  /// 已经加载好的样本；没有时为 nil。
  private(set) var loaded: KeySoundPackPolicy.Samples?
  private var availableFiles: Set<URL> = []
  private var melodyCursor = KeySoundPackPolicy.MelodyCursor()
  private var zks1Cursor = ZKS1SoundBank.SlotCursor()
  /// 正在加载或已经加载的包；nil 表示什么也不要。
  private var target: String?
  /// 区分同一 `pack` 下的子变体（例如钢琴的真琴/合成、柔音/正常）。
  private var targetVariantKey: String?
  private var lastPianoSource: YKeySoundPianoSource = .recorded
  private var lastPianoTone: YKeySoundPianoTone = .mellow
  /// 每次换目标都前进，被新的选择赶超的那次加载回来后直接丢弃。
  private var generation: UInt64 = 0
  private let loadQueue = DispatchQueue(label: "app.msime.ios.key-sound-load", qos: .userInitiated)
  private let worker: AudioEngineWorker
  private let resolve: @Sendable (String) -> Result<Any, MetasequoiaInputSessionBridge.PluginFailure>
  private var observers: [NSObjectProtocol] = []

  /// - Parameters:
  ///   - respectHostRecordingSession: 设置 App 试听时传 `true`，若宿主正在录音（`.playAndRecord`/`.record`）绝不抢占会话，并在空闲休眠时释放借用的会话。
  ///   - idlePauseInterval: 停打后自动暂停引擎的等待秒数。
  ///   - resolve: 样本目录解析闭包（测试可注入替身）。
  init(
    respectHostRecordingSession: Bool = false,
    idlePauseInterval: TimeInterval = KeyboardSoundPlayer.defaultIdlePauseInterval,
    resolve: @escaping @Sendable (String) -> Result<Any, MetasequoiaInputSessionBridge.PluginFailure> = {
      MetasequoiaInputSessionBridge.keySoundPack($0)
    }
  ) {
    self.resolve = resolve
    self.worker = AudioEngineWorker(
      voiceCount: Self.voicePoolSize,
      respectHostRecordingSession: respectHostRecordingSession,
      idlePauseInterval: idlePauseInterval
    )
    let center = NotificationCenter.default
    observers.append(center.addObserver(
      forName: AVAudioSession.mediaServicesWereResetNotification,
      object: nil,
      queue: .main
    ) { [weak self] _ in
      MainActor.assumeIsolated {
        guard let self else { return }
        self.worker.handleMediaServicesReset()
        guard let pack = self.target else { return }
        let source = self.lastPianoSource
        let tone = self.lastPianoTone
        self.release()
        self.want(pack, pianoSource: source, pianoTone: tone)
      }
    })
    observers.append(center.addObserver(
      forName: AVAudioSession.interruptionNotification,
      object: nil,
      queue: .main
    ) { [weak self] notification in
      let rawType = (notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? NSNumber)?.uintValue
      MainActor.assumeIsolated {
        guard let self else { return }
        if rawType == AVAudioSession.InterruptionType.began.rawValue {
          self.worker.handleInterruptionBegan()
        } else if rawType == AVAudioSession.InterruptionType.ended.rawValue {
          self.worker.handleInterruptionEnded()
        }
      }
    })
    observers.append(center.addObserver(
      forName: AVAudioSession.routeChangeNotification,
      object: nil,
      queue: .main
    ) { [weak self] _ in
      MainActor.assumeIsolated {
        self?.worker.handleRouteOrConfigChange()
      }
    })
  }

  deinit {
    for observer in observers {
      NotificationCenter.default.removeObserver(observer)
    }
    worker.shutdown()
  }

  /// 要 `pack` 的样本，nil 时放掉已加载的。同一个包（含相同钢琴音源/音色）已经加载或正在加载时什么也不做。`completion` 只给测试或设置页等加载结束，在主线程调用。
  func want(_ pack: String?, completion: (@MainActor () -> Void)? = nil) {
    want(
      pack,
      pianoSource: KeyboardFeedbackPreference.soundPianoSource,
      pianoTone: KeyboardFeedbackPreference.soundPianoTone,
      completion: completion
    )
  }

  /// 带钢琴子选项的加载入口：切换真琴/合成或柔音/正常时触发重加载。
  func want(
    _ pack: String?,
    pianoSource: YKeySoundPianoSource,
    pianoTone: YKeySoundPianoTone,
    completion: (@MainActor () -> Void)? = nil
  ) {
    guard let pack else {
      release()
      completion?()
      return
    }
    if pack == YKeySoundCatalog.systemPackID {
      if target == pack {
        completion?()
        return
      }
      release()
      target = pack
      targetVariantKey = pack
      completion?()
      return
    }
    let variantKey = Self.variantKey(for: pack, pianoSource: pianoSource, pianoTone: pianoTone)
    guard variantKey != targetVariantKey else { completion?(); return }
    target = pack
    targetVariantKey = variantKey
    lastPianoSource = pianoSource
    lastPianoTone = pianoTone
    generation &+= 1
    let generation = generation
    let resolve = resolve
    loadQueue.async { [weak self] in
      let prepared = Prepared.load(
        pack,
        pianoSource: pianoSource,
        pianoTone: pianoTone,
        resolve: resolve
      )
      DispatchQueue.main.async {
        MainActor.assumeIsolated {
          defer { completion?() }
          guard let self, self.generation == generation else { return }
          self.install(prepared, pack: pack, variantKey: variantKey)
        }
      }
    }
  }

  private static func variantKey(
    for pack: String,
    pianoSource: YKeySoundPianoSource,
    pianoTone: YKeySoundPianoTone
  ) -> String {
    guard let builtIn = YKeySoundCatalog.builtIn(forPackID: pack), builtIn.isPiano else {
      return pack
    }
    return "\(pack)|\(pianoSource.rawValue)|\(pianoTone.rawValue)"
  }

  /// 按键类别播放当前已加载的音效包（支持插件包、`sequence` 旋律包与 Y 键盘 `ZKS1` 音效包）。
  @discardableResult
  func play(
    keyClass: KeySoundClass,
    keyText: String? = nil,
    secure: Bool,
    tuning: KeyboardSoundTuning = .default,
    now: TimeInterval = ProcessInfo.processInfo.systemUptime
  ) -> Bool {
    guard let loaded else { return false }
    let file: URL
    if let zks1 = loaded.zks1 {
      let slot = zks1Cursor.nextSlot(spec: zks1, keyClass: keyClass, keyText: keyText, now: now, secure: secure)
      file = ZKS1SoundBank.clipURL(packID: loaded.pack, slot: slot)
    } else {
      file = loaded.sample(for: keyClass, secure: secure)
    }
    guard let resolvedFile = availableFiles.contains(file)
      ? file
      : (availableFiles.contains(loaded.standard) ? loaded.standard : nil) else {
      return false
    }
    let noteSemitones: Double
    if let sequence = loaded.sequence {
      noteSemitones = melodyCursor.nextSemitones(for: sequence, now: now, secure: secure)
    } else {
      noteSemitones = 0
    }
    guard tuning.volumePercent > 0 else { return true }
    let fixedPitch = loaded.isFixedPitch
    let randomUnit = fixedPitch ? 0.0 : Double.random(in: -1.0...1.0)
    let rate = tuning.varispeedRate(noteSemitones: noteSemitones, randomUnit: randomUnit, isMelody: fixedPitch)
    let gain = tuning.gainComponents
    worker.play(file: resolvedFile, playerVolume: gain.playerVolume, boostDecibels: gain.boostDecibels, rate: rate)
    return true
  }

  /// 兼容旧调用签名：直接按指定文件与 `0...1` 线性音量播放（无变调）。
  @discardableResult
  func play(_ file: URL, gain: Float) -> Bool {
    guard let loaded else { return false }
    guard let resolvedFile = availableFiles.contains(file)
      ? file
      : (availableFiles.contains(loaded.standard) ? loaded.standard : nil) else {
      return false
    }
    let clampedVolume = Swift.min(Swift.max(gain, 0), 1)
    guard clampedVolume > 0 else { return true }
    worker.play(file: resolvedFile, playerVolume: clampedVolume, boostDecibels: 0, rate: 1.0)
    return true
  }

  /// 重置旋律与槽位游标（例如手动切换包或键盘重置时回到第一个音）。
  func resetMelodyCursor() {
    melodyCursor.reset()
    zks1Cursor.reset()
  }

  /// 键盘收起或页面离开时立即暂停引擎并释放硬件占用（保留已解码的轻量 PCM 缓冲，下次按键瞬间恢复）。
  func pauseImmediately() {
    worker.pauseImmediately()
  }

  /// 键盘重新唤出时清除退避并恢复完整复音槽，避免后台挂起或中断后长久卡在单声道或退避窗口内。
  func prepareForPresentation() {
    worker.prepareForPresentation()
  }

  /// 内存警告时暂停引擎并将并发声部收缩为单路，既释放音频缓冲开销又不让自定义按键音退回系统音。
  func trimVoicesForMemoryPressure() {
    worker.trimForMemoryPressure()
  }

  /// 仅用于测试：等待异步音频串行队列把此前派发的播放任务全部执行完毕，返回已连接的有效声部数量。
  func flushAudioQueueForTests() -> Int {
    worker.flushForTests()
  }

  /// 放掉缓冲与引擎，还在路上的加载回来后也丢掉；下一次 `want` 重新加载。
  func release() {
    target = nil
    targetVariantKey = nil
    generation &+= 1
    loaded = nil
    availableFiles = []
    melodyCursor.reset()
    zks1Cursor.reset()
    worker.clearBuffersAndPause()
  }

  private func install(_ prepared: Prepared, pack: String, variantKey: String) {
    switch prepared {
    case .ready(let samples, let buffers):
      loaded = samples
      availableFiles = Set(buffers.storage.keys)
      melodyCursor.reset()
      zks1Cursor.reset()
      worker.install(buffers: buffers.storage)
      let modeDesc = samples.zks1 != nil ? "zks1(\(buffers.storage.count))" : (samples.isMelody ? "sequence" : "keys")
      DiagnosticLog.shared.write("key_sound_loaded pack=\(pack) mode=\(modeDesc) samples=\(buffers.storage.count)")
    case .failed(let reason):
      // 留着上一个包的样本也播不出来（`playback` 只认选中的包），一起放掉；清掉目标，下一次 `want` 再试。
      loaded = nil
      availableFiles = []
      melodyCursor.reset()
      zks1Cursor.reset()
      target = nil
      targetVariantKey = nil
      worker.clearBuffersAndPause()
      DiagnosticLog.shared.write("key_sound_unavailable pack=\(pack) reason=\(reason)")
    }
  }

  // MARK: - 后台样本解码

  private final class DecodedBuffers: @unchecked Sendable {
    let storage: [URL: AVAudioPCMBuffer]
    init(_ storage: [URL: AVAudioPCMBuffer]) { self.storage = storage }
  }

  private enum Prepared: @unchecked Sendable {
    case ready(KeySoundPackPolicy.Samples, DecodedBuffers)
    case failed(String)

    static let canonicalFormat = AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 2)!

    /// 读包并把每个样本解码/重采样为统一 44.1kHz Float32 立体声 `AVAudioPCMBuffer`，只在后台加载队列执行。
    static func load(
      _ pack: String,
      pianoSource: YKeySoundPianoSource,
      pianoTone: YKeySoundPianoTone,
      resolve: (String) -> Result<Any, MetasequoiaInputSessionBridge.PluginFailure>
    ) -> Prepared {
      if let builtIn = YKeySoundCatalog.builtIn(forPackID: pack) {
        return loadZKS1(pack: pack, builtIn: builtIn, pianoSource: pianoSource, pianoTone: pianoTone)
      }
      let value: Any
      switch resolve(pack) {
      case .success(let resolved): value = resolved
      case .failure(let failure): return .failed(failure.code.isEmpty ? "unavailable" : failure.code)
      }
      guard let samples = KeySoundPackPolicy.Samples(pack: pack, value: value) else {
        return .failed("invalid_pack")
      }
      var decoded: [URL: AVAudioPCMBuffer] = [:]
      for file in samples.files {
        if let buffer = decodePCMBuffer(from: file, targetFormat: canonicalFormat) {
          decoded[file] = buffer
        }
      }
      guard decoded[samples.standard] != nil else { return .failed("sample") }
      return .ready(samples, DecodedBuffers(decoded))
    }

    private static func loadZKS1(
      pack: String,
      builtIn: YKeySoundBuiltIn,
      pianoSource: YKeySoundPianoSource,
      pianoTone: YKeySoundPianoTone
    ) -> Prepared {
      guard let dir = YKeySoundCatalog.bundledDirectory() else {
        return .failed("missing_key_sounds_dir")
      }
      let fileName = YKeySoundCatalog.binaryFileName(for: builtIn, pianoSource: pianoSource, pianoTone: pianoTone)
      let fileURL = dir.appendingPathComponent(fileName)
      guard let decoded = ZKS1SoundBank.decode(from: fileURL, packID: pack, targetFormat: canonicalFormat) else {
        return .failed("zks1_decode")
      }
      let spec = ZKS1SoundBank.SlotSpec(
        clipCount: decoded.clipCount,
        fixedPitch: builtIn.fixedPitch,
        isPiano: builtIn.isPiano
      )
      let standardURL = ZKS1SoundBank.clipURL(packID: pack, slot: 0)
      let samples = KeySoundPackPolicy.Samples(pack: pack, standard: standardURL, zks1: spec)
      return .ready(samples, DecodedBuffers(decoded.buffers))
    }

    private static func decodePCMBuffer(from url: URL, targetFormat: AVAudioFormat) -> AVAudioPCMBuffer? {
      guard let audioFile = try? AVAudioFile(forReading: url) else { return nil }
      let sourceFormat = audioFile.processingFormat
      let maxSourceFrames = AVAudioFramePosition(sourceFormat.sampleRate * KeyboardSoundPlayer.maxDecodedSampleSeconds)
      let framesToRead = AVAudioFrameCount(Swift.min(audioFile.length, maxSourceFrames))
      guard framesToRead > 0,
            let sourceBuffer = AVAudioPCMBuffer(pcmFormat: sourceFormat, frameCapacity: framesToRead) else {
        return nil
      }
      do {
        try audioFile.read(into: sourceBuffer, frameCount: framesToRead)
      } catch {
        return nil
      }
      if sourceFormat.sampleRate == targetFormat.sampleRate,
         sourceFormat.channelCount == targetFormat.channelCount,
         sourceFormat.commonFormat == targetFormat.commonFormat,
         sourceFormat.isInterleaved == targetFormat.isInterleaved {
        return sourceBuffer
      }
      guard let converter = AVAudioConverter(from: sourceFormat, to: targetFormat) else { return nil }
      let ratio = targetFormat.sampleRate / max(sourceFormat.sampleRate, 1)
      let outputCapacity = AVAudioFrameCount(ceil(Double(sourceBuffer.frameLength) * ratio)) + 64
      guard let outputBuffer = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: outputCapacity) else {
        return nil
      }
      var providedInput = false
      var conversionError: NSError?
      let status = converter.convert(to: outputBuffer, error: &conversionError) { _, outStatus in
        if providedInput {
          outStatus.pointee = .endOfStream
          return nil
        }
        providedInput = true
        outStatus.pointee = .haveData
        return sourceBuffer
      }
      guard conversionError == nil, status != .error, outputBuffer.frameLength > 0 else { return nil }
      return outputBuffer
    }
  }

  // MARK: - 独立串行队列 AVAudioEngine 工作者

  private final class AudioEngineWorker: @unchecked Sendable {
    private struct Voice {
      let player: AVAudioPlayerNode
      let varispeed: AVAudioUnitVarispeed
    }

    private let queue = DispatchQueue(label: "app.msime.ios.key-sound", qos: .userInteractive)
    private let voiceCount: Int
    private let respectHostRecordingSession: Bool
    private let idlePauseInterval: TimeInterval

    private var engine: AVAudioEngine?
    private var voiceMixer: AVAudioMixerNode?
    private var booster: AVAudioUnitEQ?
    private var voices: [Voice] = []
    private var buffers: [URL: AVAudioPCMBuffer] = [:]
    private var nextVoiceIndex = 0
    private var trimmedForMemoryPressure = false
    private var engineNeedsRebuild = false
    private var sessionActive = false
    private var borrowedSessionCategory: AVAudioSession.Category?
    private var retryAfter: TimeInterval = 0
    private var nextBackoff: TimeInterval = 0.25
    private var idlePauseWork: DispatchWorkItem?
    private var configObserver: NSObjectProtocol?

    init(voiceCount: Int, respectHostRecordingSession: Bool, idlePauseInterval: TimeInterval) {
      self.voiceCount = max(1, voiceCount)
      self.respectHostRecordingSession = respectHostRecordingSession
      self.idlePauseInterval = max(0.5, idlePauseInterval)
    }

    func install(buffers newBuffers: [URL: AVAudioPCMBuffer]) {
      queue.async { [weak self] in
        guard let self else { return }
        self.buffers = newBuffers
        self.trimmedForMemoryPressure = false
      }
    }

    func play(file: URL, playerVolume: Float, boostDecibels: Float, rate: Float) {
      queue.async { [weak self] in
        self?.playOnQueue(file: file, playerVolume: playerVolume, boostDecibels: boostDecibels, rate: rate)
      }
    }

    func pauseImmediately() {
      queue.async { [weak self] in
        self?.pauseOnQueue()
      }
    }

    func clearBackoff() {
      queue.async { [weak self] in
        guard let self else { return }
        self.retryAfter = 0
        self.nextBackoff = 0.25
      }
    }

    func prepareForPresentation() {
      queue.async { [weak self] in
        guard let self else { return }
        self.trimmedForMemoryPressure = false
        self.retryAfter = 0
        self.nextBackoff = 0.25
        // 扩展从后台恢复时系统可能已经停用音频会话，下次发声前重新确认并激活。
        if self.engine?.isRunning != true {
          self.sessionActive = false
        }
      }
    }

    func handleInterruptionBegan() {
      queue.async { [weak self] in
        guard let self else { return }
        self.pauseOnQueue()
        self.sessionActive = false
      }
    }

    func handleInterruptionEnded() {
      queue.async { [weak self] in
        guard let self else { return }
        // 音频中断结束后必须重新激活 `AVAudioSession` 并按需重建引擎，不能沿用中断前的 `sessionActive`。
        self.sessionActive = false
        self.engineNeedsRebuild = true
        self.retryAfter = 0
        self.nextBackoff = 0.25
      }
    }

    func handleRouteOrConfigChange() {
      queue.async { [weak self] in
        guard let self else { return }
        self.sessionActive = false
        self.engineNeedsRebuild = true
        self.retryAfter = 0
        self.nextBackoff = 0.25
      }
    }

    func handleMediaServicesReset() {
      queue.async { [weak self] in
        guard let self else { return }
        self.teardownEngineOnQueue()
        self.sessionActive = false
        self.borrowedSessionCategory = nil
        self.retryAfter = 0
        self.nextBackoff = 0.25
      }
    }

    func trimForMemoryPressure() {
      queue.async { [weak self] in
        guard let self else { return }
        self.trimmedForMemoryPressure = true
        self.pauseOnQueue()
      }
    }

    func clearBuffersAndPause() {
      queue.async { [weak self] in
        guard let self else { return }
        self.buffers = [:]
        self.pauseOnQueue()
      }
    }

    func shutdown() {
      queue.async { [weak self] in
        guard let self else { return }
        self.buffers = [:]
        self.teardownEngineOnQueue()
        self.releaseBorrowedSessionIfNeeded()
      }
    }

    func flushForTests() -> Int {
      queue.sync {
        guard let engine else { return 0 }
        return voices.filter { voice in
          !engine.outputConnectionPoints(for: voice.player, outputBus: 0).isEmpty
            && !engine.outputConnectionPoints(for: voice.varispeed, outputBus: 0).isEmpty
        }.count
      }
    }

    private func playOnQueue(file: URL, playerVolume: Float, boostDecibels: Float, rate: Float) {
      guard let buffer = buffers[file] else { return }
      let now = ProcessInfo.processInfo.systemUptime
      guard now >= retryAfter else { return }
      guard ensureEngineRunningOnQueue(now: now), let engine, !voices.isEmpty else { return }

      booster?.globalGain = boostDecibels
      let activePool = trimmedForMemoryPressure ? 1 : voices.count
      let index = nextVoiceIndex % activePool
      nextVoiceIndex &+= 1
      var voice = voices[index]
      // 防止路由变化或系统重置期间节点意外断连时调用 `player.play()` 触发 ObjC `NSException`；
      // 遇到断连时当场重置会话并重建一次引擎重试，不把本次按键直接吞掉。
      if voice.player.engine !== engine
        || !engine.isRunning
        || engine.outputConnectionPoints(for: voice.player, outputBus: 0).isEmpty
        || engine.outputConnectionPoints(for: voice.varispeed, outputBus: 0).isEmpty {
        sessionActive = false
        engineNeedsRebuild = true
        guard ensureEngineRunningOnQueue(now: now),
              let recoveredEngine = self.engine,
              !voices.isEmpty else {
          return
        }
        booster?.globalGain = boostDecibels
        voice = voices[index % voices.count]
        guard voice.player.engine === recoveredEngine,
              recoveredEngine.isRunning,
              !recoveredEngine.outputConnectionPoints(for: voice.player, outputBus: 0).isEmpty,
              !recoveredEngine.outputConnectionPoints(for: voice.varispeed, outputBus: 0).isEmpty else {
          engineNeedsRebuild = true
          return
        }
      }
      voice.varispeed.rate = rate
      voice.player.volume = playerVolume
      voice.player.scheduleBuffer(buffer, at: nil, options: .interrupts, completionHandler: nil)
      if !voice.player.isPlaying {
        voice.player.play()
      }
      scheduleIdlePauseOnQueue()
    }

    private func activateAudioSessionOnQueue(_ session: AVAudioSession) throws {
      if respectHostRecordingSession && borrowedSessionCategory == nil {
        borrowedSessionCategory = session.category
      }
      if session.category != .ambient || !session.categoryOptions.contains(.mixWithOthers) {
        try session.setCategory(.ambient, options: .mixWithOthers)
      }
      try session.setActive(true)
      sessionActive = true
    }

    private func ensureEngineRunningOnQueue(now: TimeInterval) -> Bool {
      let session = AVAudioSession.sharedInstance()
      if respectHostRecordingSession {
        let currentCategory = session.category
        if currentCategory == .playAndRecord || currentCategory == .record {
          return false
        }
      }
      if !sessionActive {
        do {
          try activateAudioSessionOnQueue(session)
        } catch {
          sessionActive = false
          applyBackoff(now: now)
          return false
        }
      }
      if engine == nil || engineNeedsRebuild {
        rebuildEngineOnQueue()
      }
      guard let engine else {
        applyBackoff(now: now)
        return false
      }
      if !engine.isRunning {
        do {
          engine.prepare()
          try engine.start()
          nextBackoff = 0.25
          retryAfter = 0
        } catch {
          // 扩展从后台恢复或被其他 App 打断后，系统常在不知会的情况下停用会话或重置音频单元：
          // 当场强制重新激活 `AVAudioSession` 并重建引擎自愈重试一次，避免从此永久哑火。
          sessionActive = false
          engineNeedsRebuild = true
          do {
            try activateAudioSessionOnQueue(session)
            rebuildEngineOnQueue()
            guard let rebuilt = self.engine else {
              applyBackoff(now: now)
              return false
            }
            rebuilt.prepare()
            try rebuilt.start()
            nextBackoff = 0.25
            retryAfter = 0
          } catch {
            sessionActive = false
            engineNeedsRebuild = true
            applyBackoff(now: now)
            return false
          }
        }
      }
      return true
    }

    private func rebuildEngineOnQueue() {
      teardownEngineOnQueue()
      let newEngine = AVAudioEngine()
      let newMixer = AVAudioMixerNode()
      let newBooster = AVAudioUnitEQ(numberOfBands: 0)
      newBooster.globalGain = 0
      newEngine.attach(newMixer)
      newEngine.attach(newBooster)
      let format = Prepared.canonicalFormat
      // 多路 `AVAudioUnitVarispeed` 必须先经 `AVAudioMixerNode` 汇流，再进入单输入效果器 `AVAudioUnitEQ`；
      // 若直接把多路节点接到单输入 `AVAudioUnitEQ`，后接的声部会断开前序声部，导致 `player.play()` 抛未捕获异常。
      newEngine.connect(newMixer, to: newBooster, format: format)
      newEngine.connect(newBooster, to: newEngine.mainMixerNode, format: format)

      var builtVoices: [Voice] = []
      builtVoices.reserveCapacity(voiceCount)
      for _ in 0..<voiceCount {
        let player = AVAudioPlayerNode()
        let varispeed = AVAudioUnitVarispeed()
        newEngine.attach(player)
        newEngine.attach(varispeed)
        newEngine.connect(player, to: varispeed, format: format)
        newEngine.connect(varispeed, to: newMixer, format: format)
        builtVoices.append(Voice(player: player, varispeed: varispeed))
      }

      configObserver = NotificationCenter.default.addObserver(
        forName: .AVAudioEngineConfigurationChange,
        object: newEngine,
        queue: nil
      ) { [weak self] _ in
        self?.handleRouteOrConfigChange()
      }

      engine = newEngine
      voiceMixer = newMixer
      booster = newBooster
      voices = builtVoices
      nextVoiceIndex = 0
      engineNeedsRebuild = false
    }

    private func teardownEngineOnQueue() {
      idlePauseWork?.cancel()
      idlePauseWork = nil
      if let configObserver {
        NotificationCenter.default.removeObserver(configObserver)
        self.configObserver = nil
      }
      for voice in voices {
        voice.player.stop()
      }
      engine?.stop()
      engine = nil
      voiceMixer = nil
      booster = nil
      voices = []
    }

    private func scheduleIdlePauseOnQueue() {
      idlePauseWork?.cancel()
      let work = DispatchWorkItem { [weak self] in
        self?.pauseOnQueue()
      }
      idlePauseWork = work
      queue.asyncAfter(deadline: .now() + idlePauseInterval, execute: work)
    }

    private func pauseOnQueue() {
      idlePauseWork?.cancel()
      idlePauseWork = nil
      for voice in voices where voice.player.isPlaying {
        voice.player.stop()
      }
      if let engine, engine.isRunning {
        engine.pause()
      }
      if respectHostRecordingSession {
        releaseBorrowedSessionIfNeeded()
      } else {
        // 键盘收起或空闲休眠后进程随时可能被挂起，下次发声前重新确认音频会话活性。
        sessionActive = false
      }
    }

    private func releaseBorrowedSessionIfNeeded() {
      guard sessionActive else { return }
      let session = AVAudioSession.sharedInstance()
      if session.category == .ambient {
        try? session.setActive(false, options: .notifyOthersOnDeactivation)
        if let previous = borrowedSessionCategory, previous != .ambient {
          try? session.setCategory(previous)
        }
      }
      borrowedSessionCategory = nil
      sessionActive = false
    }

    private func applyBackoff(now: TimeInterval) {
      retryAfter = now + nextBackoff
      nextBackoff = Swift.min(nextBackoff * 2.0, 1.0)
    }
  }
}
