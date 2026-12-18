import AVFoundation
import Foundation

/// Y 键盘 `ZKS1` 二进制音效包解码与槽位路由（纯数据与逻辑，不依赖界面）。
///
/// 二进制格式（小端）：
/// - `0..<4`：魔数 `"ZKS1"`
/// - `4..<8`：`UInt32` 音色片段数量 `N`
/// - `8 ..< 8 + 4*N`：`N` 个 `UInt32` 样本长度（单位：采样点）
/// - `8 + 4*N ..< EOF`：`sum(lens)` 个 `Int16` 44,100 Hz 单声道 PCM 采样
enum ZKS1SoundBank {
  static let sampleRate: Double = 44_100
  static let maxClipCount = 128

  /// 解码完成的一组 `AVAudioPCMBuffer`（以合成 URL 为键供 `AudioEngineWorker` 统一管理）。
  struct Decoded: @unchecked Sendable {
    let packID: String
    let clipCount: Int
    let buffers: [URL: AVAudioPCMBuffer]
  }

  /// 运行期槽位调度规格。
  struct SlotSpec: Equatable, Sendable {
    let clipCount: Int
    let fixedPitch: Bool
    let isPiano: Bool

    /// 10 槽包中 `0..5` 为 6 音旋律短句，停顿超过阈值后归零。
    var isMelodicPhrase: Bool { clipCount == 10 }
  }

  /// 构造内部缓冲查找键，不对应真实磁盘路径。
  static func clipURL(packID: String, slot: Int) -> URL {
    URL(fileURLWithPath: "/msime-zks1/\(packID)/\(slot)")
  }

  /// 从 `.bin` 文件解码全部音频片段为 44.1kHz Float32 立体声缓冲。
  static func decode(
    from url: URL,
    packID: String,
    targetFormat: AVAudioFormat = AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 2)!,
    maxSampleSeconds: TimeInterval = KeyboardSoundPlayer.maxDecodedSampleSeconds
  ) -> Decoded? {
    guard let data = try? Data(contentsOf: url, options: .mappedIfSafe),
          data.count >= 8 else {
      return nil
    }
    return data.withUnsafeBytes { rawBuffer -> Decoded? in
      guard let base = rawBuffer.baseAddress?.assumingMemoryBound(to: UInt8.self) else {
        return nil
      }
      // 校验魔数 "ZKS1"
      guard base[0] == 0x5A, base[1] == 0x4B, base[2] == 0x53, base[3] == 0x31 else {
        return nil
      }
      let clipCount = Int(readUInt32LE(base, offset: 4))
      guard clipCount > 0, clipCount <= maxClipCount else { return nil }
      let headerBytes = 8 + clipCount * 4
      guard data.count >= headerBytes else { return nil }

      var lengths = [Int](repeating: 0, count: clipCount)
      var totalSamples = 0
      for i in 0..<clipCount {
        let len = Int(readUInt32LE(base, offset: 8 + i * 4))
        guard len >= 0 else { return nil }
        lengths[i] = len
        totalSamples += len
      }
      let requiredBytes = headerBytes + totalSamples * 2
      guard data.count >= requiredBytes else { return nil }

      let maxFrames = max(1, Int(sampleRate * maxSampleSeconds))
      var buffers: [URL: AVAudioPCMBuffer] = [:]
      buffers.reserveCapacity(clipCount)

      var sampleOffset = 0
      let pcmBase = base.advanced(by: headerBytes)
      for slot in 0..<clipCount {
        let sampleCount = lengths[slot]
        let frameCount = Swift.min(sampleCount, maxFrames)
        if frameCount > 0,
           let buffer = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: AVAudioFrameCount(frameCount)),
           let channelData = buffer.floatChannelData {
          buffer.frameLength = AVAudioFrameCount(frameCount)
          let left = channelData[0]
          let right = targetFormat.channelCount > 1 ? channelData[1] : channelData[0]
          let scale: Float = 1.0 / 32768.0
          for f in 0..<frameCount {
            let byteIndex = (sampleOffset + f) * 2
            let lo = UInt16(pcmBase[byteIndex])
            let hi = UInt16(pcmBase[byteIndex + 1]) << 8
            let signed = Int16(bitPattern: lo | hi)
            let normalized = Float(signed) * scale
            left[f] = normalized
            right[f] = normalized
          }
          buffers[clipURL(packID: packID, slot: slot)] = buffer
        }
        sampleOffset += sampleCount
      }

      guard buffers[clipURL(packID: packID, slot: 0)] != nil else { return nil }
      return Decoded(packID: packID, clipCount: clipCount, buffers: buffers)
    }
  }

  private static func readUInt32LE(_ base: UnsafePointer<UInt8>, offset: Int) -> UInt32 {
    UInt32(base[offset])
      | (UInt32(base[offset + 1]) << 8)
      | (UInt32(base[offset + 2]) << 16)
      | (UInt32(base[offset + 3]) << 24)
  }

  /// 按键槽位游标：管理轮播、旋律短句自动归零、以及 45 音钢琴白键/黑键/功能键映射。
  struct SlotCursor: Equatable, Sendable {
    static let melodyIdleResetSeconds: TimeInterval = 3.0

    /// 按拼音高频顺序排列的 26 个字母，对应钢琴 45 音库中 `0..25` 槽位。
    static let pianoLetterOrder: [Character] = Array("inaheugozsdyjxclbmwqtrfkpv")
    /// 数字 1–7 对应 C4–B4（do re mi fa sol la ti），8–0 对应 C5, D5, E5。
    static let pianoDigitSlots: [Character: Int] = [
      "1": 2,  // a (C4)
      "2": 9,  // s (D4)
      "3": 10, // d (E4)
      "4": 22, // f (F4)
      "5": 6,  // g (G4)
      "6": 3,  // h (A4)
      "7": 12, // j (B4)
      "8": 23, // k (C5)
      "9": 15, // l (D5)
      "0": 19, // q (E5)
    ]
    /// 试听或无特定键帽文字时沿 C 大调白键上行。
    static let pianoAuditionScaleSlots: [Int] = [2, 9, 10, 22, 6, 3, 12, 23]

    private(set) var standardStep = 0
    private(set) var lastPlayedAt: TimeInterval?

    mutating func reset() {
      standardStep = 0
      lastPlayedAt = nil
    }

    /// 返回本次击键应播放的片段索引。密码框内恒定返回 `0` 且不推进状态，防止旁听推测输入内容或长度。
    mutating func nextSlot(
      spec: SlotSpec,
      keyClass: KeySoundClass,
      keyText: String?,
      now: TimeInterval,
      secure: Bool
    ) -> Int {
      let count = max(1, spec.clipCount)
      if secure { return 0 }

      let rawSlot: Int
      if spec.isPiano && count >= 34 {
        rawSlot = nextPianoSlot(clipCount: count, keyClass: keyClass, keyText: keyText)
      } else if count == 4 {
        // 4 槽（如透光 `lamp`）：0..2 轮播普通按压/回弹，3 为特殊/功能键
        if keyClass == .standard {
          rawSlot = standardStep % 3
          standardStep = (standardStep + 1) % 3
        } else {
          rawSlot = 3
        }
      } else if count == 10 {
        // 10 槽（民乐/乐器旋律短句）：0..5 顺序演奏，停顿超 3 秒回零；6 空格、7 删除、8 回车、9 功能
        switch keyClass {
        case .standard:
          if let last = lastPlayedAt, now - last >= Self.melodyIdleResetSeconds {
            standardStep = 0
          }
          rawSlot = standardStep % 6
          standardStep = (standardStep + 1) % 6
          lastPlayedAt = now
        case .space:
          rawSlot = 6
        case .backspace:
          rawSlot = 7
        case .enter:
          rawSlot = 8
        case .function:
          rawSlot = 9
        }
      } else if count >= 8 {
        // 8 槽常规音效：0..3 普通轮播，4 空格，5 删除，6 回车，7 功能
        switch keyClass {
        case .standard:
          rawSlot = standardStep % 4
          standardStep = (standardStep + 1) % 4
        case .space:
          rawSlot = 4
        case .backspace:
          rawSlot = 5
        case .enter:
          rawSlot = 6
        case .function:
          rawSlot = 7
        }
      } else {
        rawSlot = standardStep % count
        standardStep = (standardStep + 1) % count
      }

      return Swift.min(count - 1, Swift.max(0, rawSlot))
    }

    private mutating func nextPianoSlot(clipCount: Int, keyClass: KeySoundClass, keyText: String?) -> Int {
      switch keyClass {
      case .space:
        return 26
      case .backspace:
        return 27
      case .enter:
        return 28
      case .function:
        if let mapped = Self.pianoFunctionSlot(for: keyText) {
          return mapped
        }
        let slot = 29 + (standardStep % 5)
        standardStep = (standardStep + 1) % 5
        return slot
      case .standard:
        if let mapped = Self.pianoStandardSlot(for: keyText, clipCount: clipCount) {
          return mapped
        }
        let slot = Self.pianoAuditionScaleSlots[standardStep % Self.pianoAuditionScaleSlots.count]
        standardStep = (standardStep + 1) % Self.pianoAuditionScaleSlots.count
        return slot
      }
    }

    private static func pianoFunctionSlot(for keyText: String?) -> Int? {
      guard let raw = keyText?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
            !raw.isEmpty else {
        return nil
      }
      if raw.contains("shift") || raw.contains("大写") || raw.contains("锁定") { return 29 }
      if raw.contains("globe") || raw.contains("地球") || raw.contains("语言") || raw == "中" || raw == "英" || raw.contains("中/英") {
        return 30
      }
      if raw == "abc" || raw.contains("拼音") || raw.contains("字母") { return 31 }
      if raw == "123" || raw.contains("数字") { return 32 }
      if raw.contains("#+=") || raw.contains("符号") { return 33 }
      return nil
    }

    private static func pianoStandardSlot(for keyText: String?, clipCount: Int) -> Int? {
      guard let raw = keyText?.trimmingCharacters(in: .whitespacesAndNewlines),
            !raw.isEmpty else {
        return nil
      }
      let lower = raw.lowercased()
      // 单字母直接查 26 字母频序表；九键分组标签（如 "2 ABC"）优先识别首数字
      if lower.count == 1, let ch = lower.first {
        if let letterIdx = pianoLetterOrder.firstIndex(of: ch) {
          return letterIdx
        }
        if let digitSlot = pianoDigitSlots[ch] {
          return digitSlot
        }
      }
      if let first = lower.first, let digitSlot = pianoDigitSlots[first] {
        return digitSlot
      }
      for scalar in lower.unicodeScalars {
        if scalar.value >= 97 && scalar.value <= 122,
           let letterIdx = pianoLetterOrder.firstIndex(of: Character(scalar)) {
          return letterIdx
        }
      }
      // 其余标点符号映射到 34..44 黑键槽
      if clipCount >= 45, let scalar = raw.unicodeScalars.first {
        return 34 + Int(scalar.value % 11)
      }
      return nil
    }
  }
}
