import UIKit

/// 振动强度的唯一一份映射：键盘、App 的「试一下振动」都从这里取样式和力度。
///
/// 原先中、强两档的力度都是 1.0，只差在样式 `.medium` 和 `.heavy`，单次轻敲几乎分不出来；现在三档的样式和力度都拉开。
enum KeyboardHapticStrength: String, CaseIterable, Sendable {
  /// `system` 是「跟随系统」。iOS 没有接口读取系统设置里的「键盘反馈 → 触感」开关和强度，所以这一档的意思是用系统默认的冲击反馈：`.light` 样式、`impactOccurred()` 不带力度参数，不再套我们自己的力度。
  case system, light, medium, strong
  var title: String {
    switch self { case .system: "跟随系统"; case .light: "轻"; case .medium: "中"; case .strong: "强" }
  }
  var style: UIImpactFeedbackGenerator.FeedbackStyle {
    switch self { case .system, .light: .light; case .medium: .medium; case .strong: .heavy }
  }
  /// nil 表示不覆盖系统默认力度（`system`）。
  var intensity: CGFloat? {
    switch self { case .system: nil; case .light: 0.5; case .medium: 0.8; case .strong: 1.0 }
  }

  /// 二维手感板上各预设对应的标准 `(强度, 锐度)` 锚点（均已对齐到 5% 步长）。
  var canonicalFeel: (intensity: Double, sharpness: Double) {
    switch self {
    case .system: return (0.50, 0.50)
    case .light: return (0.40, 0.85)
    case .medium: return (0.60, 0.80)
    case .strong: return (0.80, 0.85)
    }
  }

  /// 预设档位默认是否带机械段落双脉冲。
  var defaultDualPulse: Bool { self == .strong }

  /// 按这一档振一下。所有触发振动的地方都走这里，`system` 才不会在某一处被套上力度。
  @MainActor
  func impact(_ generator: UIImpactFeedbackGenerator) {
    if let intensity { generator.impactOccurred(intensity: intensity) } else { generator.impactOccurred() }
  }
}

/// 键盘震动的完整运行时手感配置：兼容既有的四档预设，并支持二维自定义 `(强度, 锐度)`、分键层次与段落双脉冲。
struct KeyboardHapticProfile: Equatable, Hashable, Sendable {
  static let minCustomIntensity: Double = 0.05
  static let maxCustomIntensity: Double = 1.00
  static let minCustomSharpness: Double = 0.00
  static let maxCustomSharpness: Double = 1.00
  static let defaultCustomIntensity: Double = 0.60
  static let defaultCustomSharpness: Double = 0.80
  /// 5% 量化步长（20 档），既满足连续调节手感，又把 CoreHaptics Player 缓存空间约束在有限桶内。
  static let quantizationSteps: Double = 20.0

  let strength: KeyboardHapticStrength
  let customEnabled: Bool
  let customIntensity: Double
  let customSharpness: Double
  let richHaptics: Bool
  let dualPulse: Bool

  init(
    strength: KeyboardHapticStrength,
    customEnabled: Bool = false,
    customIntensity: Double = KeyboardHapticProfile.defaultCustomIntensity,
    customSharpness: Double = KeyboardHapticProfile.defaultCustomSharpness,
    richHaptics: Bool = true,
    dualPulse: Bool = false
  ) {
    self.strength = strength
    self.customEnabled = customEnabled
    self.customIntensity = Self.quantize(customIntensity, min: Self.minCustomIntensity, max: Self.maxCustomIntensity)
    self.customSharpness = Self.quantize(customSharpness, min: Self.minCustomSharpness, max: Self.maxCustomSharpness)
    self.richHaptics = richHaptics
    self.dualPulse = dualPulse
  }

  static func preset(_ strength: KeyboardHapticStrength, richHaptics: Bool = true) -> KeyboardHapticProfile {
    let feel = strength.canonicalFeel
    return KeyboardHapticProfile(
      strength: strength,
      customEnabled: false,
      customIntensity: feel.intensity,
      customSharpness: feel.sharpness,
      richHaptics: richHaptics,
      dualPulse: strength.defaultDualPulse
    )
  }

  /// 是否走 CoreHaptics 引擎；只有未启用自定义且选择「跟随系统」时交给系统默认冲击反馈。
  var usesCoreHaptics: Bool { customEnabled || strength != .system }

  /// 生效的展示与计算强度（已量化到 5% 步长）。
  var effectiveIntensity: Double { customEnabled ? customIntensity : strength.canonicalFeel.intensity }

  /// 生效的展示与计算锐度（已量化到 5% 步长）。
  var effectiveSharpness: Double { customEnabled ? customSharpness : strength.canonicalFeel.sharpness }

  /// 生效的普通键段落双脉冲状态。
  var effectiveDualPulse: Bool { customEnabled ? dualPulse : strength.defaultDualPulse }

  /// 键盘工具栏等处的简短标题。
  var displayTitle: String { customEnabled ? "自定义" : strength.title }

  /// 回退到原生 `UIImpactFeedbackGenerator` 时的最接近样式。
  var fallbackImpactStyle: UIImpactFeedbackGenerator.FeedbackStyle {
    guard customEnabled else { return strength.style }
    if effectiveSharpness >= 0.72 { return .rigid }
    if effectiveSharpness <= 0.30 { return .soft }
    if effectiveIntensity < 0.45 { return .light }
    if effectiveIntensity < 0.75 { return .medium }
    return .heavy
  }

  /// 回退原生 `UIImpactFeedbackGenerator` 时的力度；仅「跟随系统」不覆写。
  var fallbackImpactIntensity: CGFloat? {
    guard usesCoreHaptics else { return nil }
    return CGFloat(effectiveIntensity)
  }

  /// 将连续参数安全钳制并量化到 5% 步长（0.05 整数倍）。
  static func quantize(_ value: Double, min lower: Double = 0.0, max upper: Double = 1.0) -> Double {
    guard value.isFinite else { return lower }
    let clamped = Swift.min(upper, Swift.max(lower, value))
    let snapped = (clamped * quantizationSteps).rounded() / quantizationSteps
    return Swift.min(upper, Swift.max(lower, snapped))
  }

  /// 将 `[0, 1]` 浮点值量化为 `0...20` 整型桶号（与 `quantize` 同源）。
  static func quantizedBucket(_ value: Double) -> Int {
    guard value.isFinite else { return 0 }
    let clamped = Swift.min(1.0, Swift.max(0.0, value))
    return Int((clamped * quantizationSteps).rounded())
  }
}

/// 键盘按键音的实时调音配置：支持 0–200% 软件增益、±12 半音整体移调，以及 0–1.5 半音随机微扰（去机枪感）。
struct KeyboardSoundTuning: Equatable, Hashable, Sendable {
  static let minVolumePercent = 0
  static let maxVolumePercent = 200
  static let defaultVolumePercent = 100

  static let minPitchSemitones: Double = -12.0
  static let maxPitchSemitones: Double = 12.0
  static let defaultPitchSemitones: Double = 0.0

  static let minPitchSpreadSemitones: Double = 0.0
  static let maxPitchSpreadSemitones: Double = 1.5
  static let defaultPitchSpreadSemitones: Double = 0.35

  static let minVarispeedRate: Float = 0.25
  static let maxVarispeedRate: Float = 4.0

  let volumePercent: Int
  let pitchSemitones: Double
  let pitchSpreadSemitones: Double

  init(
    volumePercent: Int = KeyboardSoundTuning.defaultVolumePercent,
    pitchSemitones: Double = KeyboardSoundTuning.defaultPitchSemitones,
    pitchSpreadSemitones: Double = KeyboardSoundTuning.defaultPitchSpreadSemitones
  ) {
    self.volumePercent = Swift.min(Self.maxVolumePercent, Swift.max(Self.minVolumePercent, volumePercent))
    self.pitchSemitones = Self.clamp(
      pitchSemitones,
      min: Self.minPitchSemitones,
      max: Self.maxPitchSemitones,
      fallback: Self.defaultPitchSemitones
    )
    self.pitchSpreadSemitones = Self.clamp(
      pitchSpreadSemitones,
      min: Self.minPitchSpreadSemitones,
      max: Self.maxPitchSpreadSemitones,
      fallback: Self.defaultPitchSpreadSemitones
    )
  }

  static let `default` = KeyboardSoundTuning()

  /// 拆分为节点线性音量（`0...1`）与超出 100% 时的 dB 软件增益（`0...6.02 dB`）。
  var gainComponents: (playerVolume: Float, boostDecibels: Float) {
    Self.gainComponents(volumePercent: volumePercent)
  }

  /// 计算最终 `AVAudioUnitVarispeed.rate`（`2^(semitones / 12)`）。
  /// 旋律包不叠加随机微扰以保证音准；普通按键音包按 `randomUnit ∈ [-1, 1]` 施加细微随机偏音。
  func varispeedRate(noteSemitones: Double = 0, randomUnit: Double = 0, isMelody: Bool = false) -> Float {
    let clampedRandom = Self.clamp(randomUnit, min: -1.0, max: 1.0, fallback: 0.0)
    let spread = isMelody ? 0.0 : clampedRandom * pitchSpreadSemitones
    let limit = isMelody ? 24.0 : 12.0
    let totalSemitones = Self.clamp(pitchSemitones + noteSemitones + spread, min: -limit, max: limit, fallback: 0.0)
    let rawRate = Float(pow(2.0, totalSemitones / 12.0))
    return Swift.min(Self.maxVarispeedRate, Swift.max(Self.minVarispeedRate, rawRate))
  }

  static func gainComponents(volumePercent: Int) -> (playerVolume: Float, boostDecibels: Float) {
    let clamped = Swift.min(maxVolumePercent, Swift.max(minVolumePercent, volumePercent))
    let linear = Float(clamped) / 100.0
    let playerVolume = Swift.min(linear, 1.0)
    let boostDecibels: Float = linear > 1.0 ? (20.0 * log10(linear)) : 0.0
    return (playerVolume, boostDecibels)
  }

  private static func clamp(_ value: Double, min lower: Double, max upper: Double, fallback: Double) -> Double {
    guard value.isFinite else { return fallback }
    return Swift.min(upper, Swift.max(lower, value))
  }
}

/// 键盘按键按压动效风格（纯 CoreAnimation，零 Metal 常驻纹理开销）：
/// - `native`（原生利落，默认）：宽键按物理像素微缩，配合按键下沉、阴影收紧、空格偏心倾角与退格轻后坐力；
/// - `jelly`（果冻弹润）：参考体积守恒的横胀纵压形变，宽键自动按物理扩张上限收敛，松手带 Q 弹阻尼回弹；
/// - `glassGlow`（玻璃微光）：键帽保持稳定不缩放，按下点亮随触点微移的径向内高光与细边提亮，契合 Liquid Glass 与深色皮肤；
/// - `crisp`（极速无形变）：零缩放零位移，仅保留瞬时按压压暗/提亮与预览气泡。
enum KeyboardPressStyle: String, CaseIterable, Sendable {
  case native, jelly, glassGlow, crisp

  var title: String {
    switch self {
    case .native: return "原生利落"
    case .jelly: return "果冻弹润"
    case .glassGlow: return "玻璃微光"
    case .crisp: return "极速无形变"
    }
  }

  var summary: String {
    switch self {
    case .native: return "宽键物理内缩、按键下沉与阴影收紧，兼顾空格偏心倾角与退格微后坐力"
    case .jelly: return "按下横胀纵压并轻弹回位，宽键自动收敛防碰撞"
    case .glassGlow: return "键帽不缩放，以柔和径向内高光与细边提亮反馈，贴合液态玻璃皮肤"
    case .crisp: return "零缩放零位移，仅保留瞬时高亮，专注极速输入"
    }
  }

  var supportsNeighborNudge: Bool { self != .crisp }
}

/// 单次按键按压的几何、光影与回弹物理规格，由键盘扩展与主 App 设置页试按区共用。
struct KeyboardPressTransformSpec: Equatable, Sendable {
  let scaleX: CGFloat
  let scaleY: CGFloat
  let translateX: CGFloat
  let translateY: CGFloat
  /// 空格键偏心按压时绕 Y 轴的 3D 倾角（弧度）：正值让右侧压入屏幕，负值让左侧压入屏幕。
  let tiltYRadians: CGFloat
  let shadeOpacity: CGFloat
  let glowOpacity: CGFloat
  let rimOpacity: CGFloat
  /// 按下时阴影收紧系数（0 = 不变，1 = 最大幅度压贴底面）。
  let shadowCollapseFactor: CGFloat
  let releaseDuration: TimeInterval
  let releaseDamping: CGFloat
  let releaseVelocity: CGFloat

  static let defaultKeySize = CGSize(width: 36, height: 44)
  /// 空格偏心倾角中心死区（归一化横向偏移 `[-1, 1]` 内，中心 ±15% 视为居中按压不倾斜）。
  static let spaceLeanDeadzone: CGFloat = 0.15

  /// 计算指定动效风格、键帽尺寸、键型角色与归一化触点横向位置（`-1` 最左 ~ `+1` 最右）对应的按压规格。
  static func resolve(
    style: KeyboardPressStyle,
    keySize: CGSize,
    role: KeySoundClass,
    normalizedTouchX: CGFloat = 0,
    isRaisedMaterial: Bool = false
  ) -> KeyboardPressTransformSpec {
    let width = (keySize.width.isFinite && keySize.width > 1) ? keySize.width : defaultKeySize.width
    let height = (keySize.height.isFinite && keySize.height > 1) ? keySize.height : defaultKeySize.height
    let clampedTouchX = normalizedTouchX.isFinite ? Swift.min(1, Swift.max(-1, normalizedTouchX)) : 0

    func spaceTilt(maxRadians: CGFloat) -> CGFloat {
      guard role == .space else { return 0 }
      let absX = abs(clampedTouchX)
      guard absX > spaceLeanDeadzone else { return 0 }
      let ratio = (absX - spaceLeanDeadzone) / (1 - spaceLeanDeadzone)
      return (clampedTouchX >= 0 ? 1 : -1) * ratio * maxRadians
    }

    switch style {
    case .native:
      // 物理像素内缩：单边最多缩约 0.85pt（宽键不再按固定 4% 缩得左右“发飘”），纵向单边缩约 1.0pt。
      let scaleX = Swift.min(0.992, Swift.max(0.955, 1.0 - (2.0 * 0.85) / width))
      let scaleY = Swift.min(0.985, Swift.max(0.945, 1.0 - (2.0 * 1.0) / height))
      let translateX: CGFloat = role == .backspace ? -1.6 : 0
      let translateY: CGFloat = isRaisedMaterial ? 1.6 : (role == .enter ? 1.35 : 1.1)
      return KeyboardPressTransformSpec(
        scaleX: scaleX,
        scaleY: scaleY,
        translateX: translateX,
        translateY: translateY,
        tiltYRadians: spaceTilt(maxRadians: 0.052),
        shadeOpacity: role == .enter ? 0.16 : 0.14,
        glowOpacity: 0,
        rimOpacity: 0,
        shadowCollapseFactor: 0.68,
        releaseDuration: 0.15,
        releaseDamping: 0.86,
        releaseVelocity: 0.40
      )

    case .jelly:
      // 体积守恒果冻形变：普通字母键横胀 3.5% 纵压 10.5%，宽键按每边最多外扩 1.2pt 自动收敛防止撞上邻键。
      let scaleX = Swift.min(1.036, Swift.max(1.008, 1.0 + (2.0 * 1.2) / width))
      let scaleY: CGFloat = role == .space ? 0.905 : 0.895
      let translateX: CGFloat = role == .backspace ? -2.0 : 0
      let translateY: CGFloat = isRaisedMaterial ? 1.9 : 1.4
      return KeyboardPressTransformSpec(
        scaleX: scaleX,
        scaleY: scaleY,
        translateX: translateX,
        translateY: translateY,
        tiltYRadians: spaceTilt(maxRadians: 0.060),
        shadeOpacity: 0.11,
        glowOpacity: 0.18,
        rimOpacity: 0,
        shadowCollapseFactor: 0.75,
        releaseDuration: 0.23,
        releaseDamping: 0.68,
        releaseVelocity: 0.65
      )

    case .glassGlow:
      let translateX: CGFloat = role == .backspace ? -1.0 : 0
      let translateY: CGFloat = isRaisedMaterial ? 0.9 : 0.45
      return KeyboardPressTransformSpec(
        scaleX: 1.0,
        scaleY: 1.0,
        translateX: translateX,
        translateY: translateY,
        tiltYRadians: spaceTilt(maxRadians: 0.036),
        shadeOpacity: 0.06,
        glowOpacity: 0.42,
        rimOpacity: 0.36,
        shadowCollapseFactor: 0.35,
        releaseDuration: 0.18,
        releaseDamping: 0.92,
        releaseVelocity: 0.20
      )

    case .crisp:
      return KeyboardPressTransformSpec(
        scaleX: 1.0,
        scaleY: 1.0,
        translateX: 0,
        translateY: 0,
        tiltYRadians: 0,
        shadeOpacity: 0.14,
        glowOpacity: 0,
        rimOpacity: 0,
        shadowCollapseFactor: 0,
        releaseDuration: 0.06,
        releaseDamping: 1.0,
        releaseVelocity: 0
      )
    }
  }

  /// 空格键进入光标轨道板拖拽态时的锁定反馈规格：微缩贴合 + 柔和亮边，清晰提示已接管为轨道板。
  static func spaceCursorDragSpec(style: KeyboardPressStyle) -> KeyboardPressTransformSpec {
    if style == .crisp {
      return KeyboardPressTransformSpec(
        scaleX: 1.0,
        scaleY: 1.0,
        translateX: 0,
        translateY: 0,
        tiltYRadians: 0,
        shadeOpacity: 0.12,
        glowOpacity: 0,
        rimOpacity: 0.28,
        shadowCollapseFactor: 0,
        releaseDuration: 0.12,
        releaseDamping: 1.0,
        releaseVelocity: 0
      )
    }
    return KeyboardPressTransformSpec(
      scaleX: 0.986,
      scaleY: 0.945,
      translateX: 0,
      translateY: 0.9,
      tiltYRadians: 0,
      shadeOpacity: 0.10,
      glowOpacity: style == .glassGlow ? 0.46 : 0.22,
      rimOpacity: 0.34,
      shadowCollapseFactor: 0.65,
      releaseDuration: 0.16,
      releaseDamping: 0.86,
      releaseVelocity: 0.35
    )
  }

  /// 邻键微推横向位移（单位 pt）：`distance` 为与按下键的格距（1 为紧邻，2 为次邻），`direction` 为 `-1`（左侧）或 `+1`（右侧）。
  static func neighborNudgeOffset(style: KeyboardPressStyle, distance: Int, direction: CGFloat) -> CGFloat {
    guard direction != 0 else { return 0 }
    let sign: CGFloat = direction > 0 ? 1 : -1
    switch (style, distance) {
    case (.native, 1): return sign * 1.5
    case (.native, 2): return sign * 0.55
    case (.jelly, 1): return sign * 2.1
    case (.jelly, 2): return sign * 0.85
    case (.glassGlow, 1): return sign * 0.9
    case (.glassGlow, 2): return sign * 0.30
    default: return 0
    }
  }
}

enum KeyboardFeedbackPreference {
  static let soundKey = "keyboardSoundEnabled"
  static let soundVolumePercentKey = "keyboardSoundVolumePercent"
  static let soundPitchKey = "keyboardSoundPitchSemitones"
  static let soundPitchSpreadKey = "keyboardSoundPitchSpreadSemitones"
  /// 钢琴音效的音源与音色偏好。
  static let soundPianoSourceKey = "keyboardSoundPianoSource"
  static let soundPianoToneKey = "keyboardSoundPianoTone"
  /// 音效选择页展示样式（胶囊网格 / 详细列表）。
  static let soundPickerLayoutKey = "keyboardSoundPickerLayout"
  /// 所选按键音包（`plugins.key_sound.pack`）的 App Group 镜像：让键盘首帧和唤醒立即读到最新选择，不必等后台重载共享文档。
  static let soundPackMirrorKey = "keyboardSoundPack"
  static let hapticsKey = "keyboardHapticsEnabled"
  static let strengthKey = "keyboardHapticStrength"
  static let customHapticsKey = "keyboardCustomHapticsEnabled"
  static let customIntensityKey = "keyboardHapticIntensity"
  static let customSharpnessKey = "keyboardHapticSharpness"
  static let richHapticsKey = "keyboardRichHapticsEnabled"
  static let dualPulseKey = "keyboardHapticDualPulseEnabled"
  /// 「按键预览」开关（默认开启）：关闭后按下字母或符号键不再弹出放大预览气泡。
  static let keyPreviewKey = "keyboardKeyPreviewEnabled"
  /// 「按键动效」风格（默认 `native` 原生利落）。
  static let pressStyleKey = "keyboardPressStyle"
  /// 「邻键微推」轻量开关（默认关闭）：开启后按下按键时左右紧邻键帽产生轻微外推回弹。
  static let neighborNudgeKey = "keyboardPressNeighborNudgeEnabled"

  static let allHapticLocalKeys: [String] = [
    hapticsKey, strengthKey, customHapticsKey, customIntensityKey,
    customSharpnessKey, richHapticsKey, dualPulseKey,
  ]

  static let allSoundTuningLocalKeys: [String] = [
    soundVolumePercentKey, soundPitchKey, soundPitchSpreadKey,
    soundPianoSourceKey, soundPianoToneKey, soundPackMirrorKey,
  ]

  static let allPressAnimationLocalKeys: [String] = [
    pressStyleKey, neighborNudgeKey,
  ]

  static var defaults: UserDefaults {
    InputSchemePreference.appGroupDefaults
  }

  static var soundEnabled: Bool { soundEnabled(in: defaults) }
  static func soundEnabled(in defaults: UserDefaults) -> Bool {
    defaults.object(forKey: soundKey) as? Bool ?? true
  }

  static var soundVolumePercent: Int { soundVolumePercent(in: defaults) }
  static var soundPitchSemitones: Double { soundPitchSemitones(in: defaults) }
  static var soundPitchSpreadSemitones: Double { soundPitchSpreadSemitones(in: defaults) }
  static var soundTuning: KeyboardSoundTuning { soundTuning(in: defaults) }

  static func soundVolumePercent(in defaults: UserDefaults) -> Int {
    guard let raw = defaults.object(forKey: soundVolumePercentKey) as? NSNumber else {
      return KeyboardSoundTuning.defaultVolumePercent
    }
    return Swift.min(
      KeyboardSoundTuning.maxVolumePercent,
      Swift.max(KeyboardSoundTuning.minVolumePercent, raw.intValue)
    )
  }

  static func soundPitchSemitones(in defaults: UserDefaults) -> Double {
    guard let raw = defaults.object(forKey: soundPitchKey) as? NSNumber else {
      return KeyboardSoundTuning.defaultPitchSemitones
    }
    let value = raw.doubleValue
    guard value.isFinite else { return KeyboardSoundTuning.defaultPitchSemitones }
    return Swift.min(KeyboardSoundTuning.maxPitchSemitones, Swift.max(KeyboardSoundTuning.minPitchSemitones, value))
  }

  static func soundPitchSpreadSemitones(in defaults: UserDefaults) -> Double {
    guard let raw = defaults.object(forKey: soundPitchSpreadKey) as? NSNumber else {
      return KeyboardSoundTuning.defaultPitchSpreadSemitones
    }
    let value = raw.doubleValue
    guard value.isFinite else { return KeyboardSoundTuning.defaultPitchSpreadSemitones }
    return Swift.min(
      KeyboardSoundTuning.maxPitchSpreadSemitones,
      Swift.max(KeyboardSoundTuning.minPitchSpreadSemitones, value)
    )
  }

  static func soundTuning(in defaults: UserDefaults) -> KeyboardSoundTuning {
    KeyboardSoundTuning(
      volumePercent: soundVolumePercent(in: defaults),
      pitchSemitones: soundPitchSemitones(in: defaults),
      pitchSpreadSemitones: soundPitchSpreadSemitones(in: defaults)
    )
  }

  static var soundPianoSource: YKeySoundPianoSource { soundPianoSource(in: defaults) }
  static func soundPianoSource(in defaults: UserDefaults) -> YKeySoundPianoSource {
    YKeySoundPianoSource(rawValue: defaults.string(forKey: soundPianoSourceKey) ?? "") ?? .recorded
  }

  static var soundPianoTone: YKeySoundPianoTone { soundPianoTone(in: defaults) }
  static func soundPianoTone(in defaults: UserDefaults) -> YKeySoundPianoTone {
    YKeySoundPianoTone(rawValue: defaults.string(forKey: soundPianoToneKey) ?? "") ?? .mellow
  }

  static var soundPickerLayout: YKeySoundPickerLayout { soundPickerLayout(in: defaults) }
  static func soundPickerLayout(in defaults: UserDefaults) -> YKeySoundPickerLayout {
    YKeySoundPickerLayout(rawValue: defaults.string(forKey: soundPickerLayoutKey) ?? "") ?? .pills
  }

  static var mirroredSoundPack: String? { mirroredSoundPack(in: defaults) }
  static func mirroredSoundPack(in defaults: UserDefaults) -> String? {
    guard let raw = defaults.string(forKey: soundPackMirrorKey), !raw.isEmpty else { return nil }
    return raw
  }

  /// 更新 App Group 中的按键音包镜像；仅在值非空且变化时写入，避免无谓触发偏好同步。
  static func mirrorSoundPack(_ pack: String, in defaults: UserDefaults = KeyboardFeedbackPreference.defaults) {
    guard !pack.isEmpty else { return }
    if defaults.string(forKey: soundPackMirrorKey) != pack {
      defaults.set(pack, forKey: soundPackMirrorKey)
    }
  }

  /// 从共享偏好文档同步按键音包镜像；文档缺失（读盘失败）时保持现有镜像不变，不悄悄覆写成默认值。
  static func mirrorSoundPack(from preferences: [String: Any]?,
                              in defaults: UserDefaults = KeyboardFeedbackPreference.defaults) {
    guard let preferences else { return }
    mirrorSoundPack(KeySoundPackPolicy.selectedPack(in: preferences), in: defaults)
  }

  static var keyPreviewEnabled: Bool { keyPreviewEnabled(in: defaults) }
  static func keyPreviewEnabled(in defaults: UserDefaults) -> Bool {
    defaults.object(forKey: keyPreviewKey) as? Bool ?? true
  }

  static var pressStyle: KeyboardPressStyle { pressStyle(in: defaults) }
  static func pressStyle(in defaults: UserDefaults) -> KeyboardPressStyle {
    KeyboardPressStyle(rawValue: defaults.string(forKey: pressStyleKey) ?? "") ?? .native
  }

  static var neighborNudgeEnabled: Bool { neighborNudgeEnabled(in: defaults) }
  static func neighborNudgeEnabled(in defaults: UserDefaults) -> Bool {
    defaults.bool(forKey: neighborNudgeKey)
  }

  /// Only iPhones have the Taptic Engine keyboard feedback drives. Elsewhere the vibration controls are hidden, but the stored value is left alone: settings sync still carries it to the user's phone.
  static var hapticsAvailable: Bool { UIDevice.current.userInterfaceIdiom == .phone }

  static var hapticsEnabled: Bool { hapticsEnabled(in: defaults) }
  static var hapticStrength: KeyboardHapticStrength { hapticStrength(in: defaults) }
  static var customHapticsEnabled: Bool { customHapticsEnabled(in: defaults) }
  static var customHapticIntensity: Double { customHapticIntensity(in: defaults) }
  static var customHapticSharpness: Double { customHapticSharpness(in: defaults) }
  static var richHapticsEnabled: Bool { richHapticsEnabled(in: defaults) }
  static var hapticDualPulseEnabled: Bool { hapticDualPulseEnabled(in: defaults) }
  static var hapticProfile: KeyboardHapticProfile { hapticProfile(in: defaults) }

  /// 从调用方手上的 `UserDefaults` 读：上面属性每读一次都新建一个 App Group 实例，按键路径上用这些，拿键盘留着的那一个实例读。
  static func hapticsEnabled(in defaults: UserDefaults) -> Bool {
    defaults.bool(forKey: hapticsKey)
  }
  static func hapticStrength(in defaults: UserDefaults) -> KeyboardHapticStrength {
    KeyboardHapticStrength(rawValue: defaults.string(forKey: strengthKey) ?? "") ?? .medium
  }
  static func customHapticsEnabled(in defaults: UserDefaults) -> Bool {
    defaults.bool(forKey: customHapticsKey)
  }
  static func customHapticIntensity(in defaults: UserDefaults) -> Double {
    guard let raw = defaults.object(forKey: customIntensityKey) as? NSNumber else {
      return KeyboardHapticProfile.defaultCustomIntensity
    }
    return KeyboardHapticProfile.quantize(
      raw.doubleValue,
      min: KeyboardHapticProfile.minCustomIntensity,
      max: KeyboardHapticProfile.maxCustomIntensity
    )
  }
  static func customHapticSharpness(in defaults: UserDefaults) -> Double {
    guard let raw = defaults.object(forKey: customSharpnessKey) as? NSNumber else {
      return KeyboardHapticProfile.defaultCustomSharpness
    }
    return KeyboardHapticProfile.quantize(
      raw.doubleValue,
      min: KeyboardHapticProfile.minCustomSharpness,
      max: KeyboardHapticProfile.maxCustomSharpness
    )
  }
  static func richHapticsEnabled(in defaults: UserDefaults) -> Bool {
    defaults.object(forKey: richHapticsKey) as? Bool ?? true
  }
  static func hapticDualPulseEnabled(in defaults: UserDefaults) -> Bool {
    defaults.bool(forKey: dualPulseKey)
  }
  static func hapticProfile(in defaults: UserDefaults) -> KeyboardHapticProfile {
    KeyboardHapticProfile(
      strength: hapticStrength(in: defaults),
      customEnabled: customHapticsEnabled(in: defaults),
      customIntensity: customHapticIntensity(in: defaults),
      customSharpness: customHapticSharpness(in: defaults),
      richHaptics: richHapticsEnabled(in: defaults),
      dualPulse: hapticDualPulseEnabled(in: defaults)
    )
  }

  /// 键盘菜单改按键反馈时经这里写：值真的变了才记一次设置改动，云同步下一轮上传（`CloudSyncState`）。应用的设置页经 `markingSettingsChange` 绑定记。
  static func set(_ value: Any, forKey key: String) {
    let previous = defaults.object(forKey: key) as? NSObject
    defaults.set(value, forKey: key)
    if previous?.isEqual(value) != true { CloudSyncState.shared.markDirty(.settings) }
  }
}
