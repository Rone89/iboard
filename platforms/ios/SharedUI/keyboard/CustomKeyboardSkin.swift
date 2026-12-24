import UIKit
import ImageIO
import Darwin

enum SkinKeyShape: String, Codable, CaseIterable, Sendable {
  case rounded, capsule, ticket, pebble
  var title: String { switch self { case .rounded: return "圆角"; case .capsule: return "胶囊"; case .ticket: return "票券"; case .pebble: return "卵石" } }
}
enum SkinKeyMaterial: String, Codable, CaseIterable, Sendable {
  case flat, raised, glass, paper
  var title: String { switch self { case .flat: return "哑光"; case .raised: return "立体"; case .glass: return "玻璃"; case .paper: return "纸张" } }
}

/// 单个键盘布局（26 键或 9 键）专属的皮肤外观、几何与候选栏覆盖参数。
/// 任意字段为 `nil` 时自动继承所属 `CustomKeyboardSkin` 的主参数。
struct SkinLayoutOverrides: Codable, Equatable, Hashable, Sendable {
  var keyOpacity: Double? = nil
  var cornerRadius: Double? = nil
  var borderWidth: Double? = nil
  var shadow: Double? = nil
  var rowSpacing: Double? = nil
  var keySpacing: Double? = nil
  var heightAdjustment: Double? = nil
  var candidateSelectionStyle: String? = nil
  var candidateCapsuleColorMode: String? = nil
  var candidateSelectionColor: UInt32? = nil
  var candidateDividerStyle: String? = nil
  var candidateBarScale: Double? = nil
  var candidateBarOpacity: Double? = nil

  var isEmpty: Bool {
    self == Self()
  }

  /// 从一套完整的皮肤主参数抓取一份初始布局覆盖，供首次开启「26 键 / 9 键分别设置」或互相复制时使用。
  static func capturing(from skin: CustomKeyboardSkin) -> SkinLayoutOverrides {
    let base = skin.normalized
    return SkinLayoutOverrides(
      keyOpacity: base.keyOpacity ?? (base.usesDynamicNativePalette ? 0.75 : 1.0),
      cornerRadius: base.cornerRadius,
      borderWidth: base.borderWidth,
      shadow: base.shadow,
      rowSpacing: base.rowSpacing,
      keySpacing: base.keySpacing,
      heightAdjustment: base.heightAdjustment,
      candidateSelectionStyle: base.candidateSelectionStyle,
      candidateCapsuleColorMode: base.candidateCapsuleColorMode,
      candidateSelectionColor: base.candidateSelectionColor,
      candidateDividerStyle: base.candidateDividerStyle,
      candidateBarScale: base.candidateBarScale,
      candidateBarOpacity: base.candidateBarOpacity
    )
  }

  var normalized: SkinLayoutOverrides? {
    var result = self
    result.keyOpacity = keyOpacity.map { $0.isFinite ? SharedNumber.clamped($0, to: 0.25...1) : 1 }
    result.cornerRadius = cornerRadius.map { $0.isFinite ? SharedNumber.clamped($0, to: 0...25) : 8 }
    result.borderWidth = borderWidth.map { $0.isFinite ? SharedNumber.clamped($0, to: 0...2) : 0 }
    result.shadow = shadow.map { $0.isFinite ? SharedNumber.clamped($0, to: 0...0.4) : 0 }
    result.rowSpacing = rowSpacing.map { $0.isFinite ? SharedNumber.clamped($0, to: 4...14) : 10 }
    result.keySpacing = keySpacing.map { $0.isFinite ? SharedNumber.clamped($0, to: 2...10) : 6 }
    result.heightAdjustment = heightAdjustment.map { $0.isFinite ? SharedNumber.clamped($0, to: -12...48) : 0 }
    result.candidateSelectionStyle = candidateSelectionStyle.flatMap { CandidateSelectionStyle(rawValue: $0)?.rawValue }
    result.candidateCapsuleColorMode = candidateCapsuleColorMode.flatMap { CandidateCapsuleColorMode(rawValue: $0)?.rawValue }
    result.candidateSelectionColor = candidateSelectionColor.map { $0 & 0xFFFFFF }
    result.candidateDividerStyle = candidateDividerStyle.flatMap { CandidateDividerStyle(rawValue: $0)?.rawValue }
    result.candidateBarScale = candidateBarScale.map { $0.isFinite ? SharedNumber.clamped($0, to: 0.85...1.25) : 1.0 }
    result.candidateBarOpacity = candidateBarOpacity.map { $0.isFinite ? SharedNumber.clamped($0, to: 0...1) : 0 }
    return result.isEmpty ? nil : result
  }
}

struct CustomKeyboardSkin: Codable, Equatable, Hashable, Sendable {
  var background: UInt32 = 0xE8F0EB
  var keyBackground: UInt32 = 0xFFFFFF
  var keyForeground: UInt32 = 0x17251D
  var accent: UInt32 = 0x185C47
  var actionBackground: UInt32 = 0x185C47
  var cornerRadius: Double = 8
  var borderWidth: Double = 0
  var shadow: Double = 0
  var pattern: Int = 0
  var monospaced = false
  // Optional fields preserve decoding of existing v1 designs.
  var keyShape: SkinKeyShape?
  var keyMaterial: SkinKeyMaterial?
  var keyOpacity: Double?
  var gradientEnd: UInt32?
  var gradientHorizontal: Bool?
  var patternOpacity: Double?
  var customBorderColor: UInt32?
  var photo: Data?
  var photoShade: Double?
  var photoPosition: Double?
  /// 为 `true` 时保留键帽与前景色，将键盘底板与候选栏背景交给系统 Liquid Glass 透出。
  var usesSystemBackdrop: Bool? = nil
  /// 为 `true` 时跟随系统浅/深色原生键盘配色与液态玻璃材质，并叠加透明度、圆角、行距、高度与候选栏等定制参数。
  var followsNativePalette: Bool? = nil
  /// 皮肤覆盖的行距（`4.0...14.0` pt）；为 `nil` 时跟随全局布局设置。
  var rowSpacing: Double? = nil
  /// 皮肤覆盖的键距（`2.0...10.0` pt）；为 `nil` 时跟随全局布局设置。
  var keySpacing: Double? = nil
  /// 皮肤覆盖的键盘高度增减（`-12.0...48.0` pt）；为 `nil` 时跟随全局布局设置。
  var heightAdjustment: Double? = nil
  /// 皮肤覆盖的首选候选词标识样式（`CandidateSelectionStyle.rawValue`）。
  var candidateSelectionStyle: String? = nil
  /// 皮肤覆盖的圆角底色候选胶囊配色模式（`CandidateCapsuleColorMode.rawValue`）。
  var candidateCapsuleColorMode: String? = nil
  /// 皮肤覆盖的首选候选词高亮色（24 位 RGB）；为 `nil` 时跟随当前皮肤强调色或全局设置。
  var candidateSelectionColor: UInt32? = nil
  /// 皮肤覆盖的候选词隔断样式（`CandidateDividerStyle.rawValue`）。
  var candidateDividerStyle: String? = nil
  /// 皮肤覆盖的候选栏缩放比例（`0.85...1.25`）。
  var candidateBarScale: Double? = nil
  /// 皮肤覆盖的候选栏底板不透明度（`0.0...1.0`，`0` 或 `nil` 保持原生通透底板）。
  var candidateBarOpacity: Double? = nil
  /// 26 键布局专属的外观、几何与候选栏覆盖参数；为 `nil` 时沿用皮肤主参数。
  var twentySixKey: SkinLayoutOverrides? = nil
  /// 9 键布局专属的外观、几何与候选栏覆盖参数；为 `nil` 时沿用皮肤主参数。
  var nineKey: SkinLayoutOverrides? = nil

  /// 是否启用了 26 键与 9 键独立的外观/几何参数。
  var hasPerLayoutOverrides: Bool {
    twentySixKey != nil || nineKey != nil
  }

  /// 按当前键盘布局（26 键或 9 键）解析最终生效的一套扁平皮肤参数。
  func resolved(forNineKey isNineKey: Bool) -> CustomKeyboardSkin {
    guard let overrides = (isNineKey ? nineKey : twentySixKey) else { return self }
    var merged = self
    if let v = overrides.keyOpacity { merged.keyOpacity = v }
    if let v = overrides.cornerRadius { merged.cornerRadius = v }
    if let v = overrides.borderWidth { merged.borderWidth = v }
    if let v = overrides.shadow { merged.shadow = v }
    if let v = overrides.rowSpacing { merged.rowSpacing = v }
    if let v = overrides.keySpacing { merged.keySpacing = v }
    if let v = overrides.heightAdjustment { merged.heightAdjustment = v }
    if let v = overrides.candidateSelectionStyle { merged.candidateSelectionStyle = v }
    if let v = overrides.candidateCapsuleColorMode { merged.candidateCapsuleColorMode = v }
    if let v = overrides.candidateSelectionColor { merged.candidateSelectionColor = v }
    if let v = overrides.candidateDividerStyle { merged.candidateDividerStyle = v }
    if let v = overrides.candidateBarScale { merged.candidateBarScale = v }
    if let v = overrides.candidateBarOpacity { merged.candidateBarOpacity = v }
    merged.twentySixKey = nil
    merged.nineKey = nil
    return merged.normalized
  }

  /// 是否动态跟随系统浅/深色原生配色。
  var usesDynamicNativePalette: Bool {
    followsNativePalette == true
  }

  /// 判断是否启用系统透底背板；同时兼容早先未带该字段的旧版 `"iOS 原生"` 与 `"iOS 原生（深色）"` 模板数据。
  var usesNativeSystemBackdrop: Bool {
    if let usesSystemBackdrop { return usesSystemBackdrop }
    if followsNativePalette == true { return true }
    guard photo == nil, gradientEnd == nil, pattern == 0 else { return false }
    let isLegacyLight = background == 0xE1E4E8 && keyBackground == 0xFDFEFF && accent == 0x0A5DC8
    let isLegacyDark = background == 0x1C1C1E && keyBackground == 0x434344 && accent == 0x8CC2FF
    return isLegacyLight || isLegacyDark
  }

  /// 基于 iOS 原生 Liquid Glass 皮肤创建默认起始配置，供原生皮肤工坊进一步调节并生成新皮肤。
  static func nativeBase() -> CustomKeyboardSkin {
    var skin = CustomKeyboardSkin()
    skin.background = 0xE1E4E8
    skin.keyBackground = 0xFDFEFF
    skin.keyForeground = 0x1A1A1A
    skin.accent = 0x0A5DC8
    skin.actionBackground = 0x0088FF
    skin.cornerRadius = Double(SystemKeyboardTokens.cornerRadius)
    skin.borderWidth = 0
    skin.shadow = 0
    skin.keyShape = .rounded
    skin.keyMaterial = .flat
    skin.keyOpacity = 0.75
    skin.usesSystemBackdrop = true
    skin.followsNativePalette = true
    return skin.normalized
  }

  /// 将皮肤自带的候选栏样式、胶囊底色、高亮色与隔断覆盖叠加到全局配置上；未设置的项保持全局设置不变。
  func applyingCandidateOverrides(to base: CandidateSelectionConfiguration) -> CandidateSelectionConfiguration {
    var result = base
    if let raw = candidateSelectionStyle, let style = CandidateSelectionStyle(rawValue: raw) {
      result.style = style
    }
    if let raw = candidateCapsuleColorMode, let mode = CandidateCapsuleColorMode(rawValue: raw) {
      result.capsuleColorMode = mode
    }
    if let rgb = candidateSelectionColor {
      result.colorHex = String(format: "#%06X", rgb & 0xFFFFFF)
    }
    if let raw = candidateDividerStyle, let divider = CandidateDividerStyle(rawValue: raw) {
      result.dividerStyle = divider
    }
    return result
  }

  var normalized: Self {
    var result = self
    result.background &= 0xFFFFFF
    result.keyBackground &= 0xFFFFFF
    result.keyForeground &= 0xFFFFFF
    result.accent &= 0xFFFFFF
    result.actionBackground &= 0xFFFFFF
    result.cornerRadius = cornerRadius.isFinite ? SharedNumber.clamped(cornerRadius, to: 0...25) : 8
    result.borderWidth = borderWidth.isFinite ? SharedNumber.clamped(borderWidth, to: 0...2) : 0
    result.shadow = shadow.isFinite ? SharedNumber.clamped(shadow, to: 0...0.4) : 0
    result.keyOpacity = keyOpacity.map { $0.isFinite ? SharedNumber.clamped($0, to: 0.25...1) : 1 }
    result.gradientEnd = gradientEnd.map { $0 & 0xFFFFFF }
    result.customBorderColor = customBorderColor.map { $0 & 0xFFFFFF }
    result.patternOpacity = patternOpacity.map { $0.isFinite ? SharedNumber.clamped($0, to: 0...0.5) : 0.15 }
    result.photoShade = photoShade.map { $0.isFinite ? SharedNumber.clamped($0, to: 0...0.8) : 0.25 }
    result.photoPosition = photoPosition.map { $0.isFinite ? SharedNumber.clamped($0, to: 0...1) : 0.5 }
    result.rowSpacing = rowSpacing.map { $0.isFinite ? SharedNumber.clamped($0, to: 4...14) : 10 }
    result.keySpacing = keySpacing.map { $0.isFinite ? SharedNumber.clamped($0, to: 2...10) : 6 }
    result.heightAdjustment = heightAdjustment.map { $0.isFinite ? SharedNumber.clamped($0, to: -12...48) : 0 }
    result.candidateSelectionStyle = candidateSelectionStyle.flatMap { CandidateSelectionStyle(rawValue: $0)?.rawValue }
    result.candidateCapsuleColorMode = candidateCapsuleColorMode.flatMap { CandidateCapsuleColorMode(rawValue: $0)?.rawValue }
    result.candidateSelectionColor = candidateSelectionColor.map { $0 & 0xFFFFFF }
    result.candidateDividerStyle = candidateDividerStyle.flatMap { CandidateDividerStyle(rawValue: $0)?.rawValue }
    result.candidateBarScale = candidateBarScale.map { $0.isFinite ? SharedNumber.clamped($0, to: 0.85...1.25) : 1.0 }
    result.candidateBarOpacity = candidateBarOpacity.map { $0.isFinite ? SharedNumber.clamped($0, to: 0...1) : 0 }
    result.twentySixKey = twentySixKey?.normalized
    result.nineKey = nineKey?.normalized
    if let photo, photo.count > 512_000 { result.photo = nil }
    result.pattern = (0...3).contains(pattern) ? pattern : 0
    return result
  }

  static func color(_ rgb: UInt32) -> UIColor {
    UIColor(red: CGFloat((rgb >> 16) & 255) / 255, green: CGFloat((rgb >> 8) & 255) / 255,
            blue: CGFloat(rgb & 255) / 255, alpha: 1)
  }

  static func rgb(_ color: UIColor) -> UInt32 {
    var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
    guard color.getRed(&r, green: &g, blue: &b, alpha: &a) else { return 0 }
    return UInt32((SharedNumber.clamped(r, to: 0...1) * 255).rounded()) << 16
      | UInt32((SharedNumber.clamped(g, to: 0...1) * 255).rounded()) << 8
      | UInt32((SharedNumber.clamped(b, to: 0...1) * 255).rounded())
  }

  static func luminance(_ rgb: UInt32) -> Double {
    func channel(_ value: UInt32) -> Double {
      let c = Double(value & 255) / 255
      return c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
    }
    return 0.2126 * channel(rgb >> 16) + 0.7152 * channel(rgb >> 8) + 0.0722 * channel(rgb)
  }

  static func readableText(on rgb: UInt32) -> UInt32 {
    luminance(rgb) > 0.179 ? 0x000000 : 0xFFFFFF
  }

  static func contrast(_ first: UInt32, _ second: UInt32) -> Double {
    let a = luminance(first), b = luminance(second)
    return (max(a, b) + 0.05) / (min(a, b) + 0.05)
  }

  var hasReadableText: Bool {
    Self.contrast(keyForeground, keyBackground) >= 4.5
      && Self.contrast(accent, background) >= 4.5
      && Self.contrast(accent, keyBackground) >= 4.5
      && (gradientEnd.map { Self.contrast(accent, $0) >= 4.5 } ?? true)
  }
}

enum CustomKeyboardSkinStore {
  static let key = "customKeyboardSkin.v1"
  private static let maximumEncodedBytes = 1_000_000
  private static let cache = Cache()
  static var current: CustomKeyboardSkin { cache.load() }
  /// The saved design, or nil when there is none: `current` falls back to the editor's starting design, which is not one the user applied.
  static var stored: CustomKeyboardSkin? {
    KeyboardFeedbackPreference.defaults.data(forKey: key) == nil ? nil : cache.load()
  }
  /// 保存当前设计；内容变了时记一次设置改动，云同步下一轮上传。把共享文档里的设计抄过来（`GlobalThemePreference.mirror`）不是用户的改动，它在 `CloudSyncState.suppressingMarks` 里调用。
  static func save(_ skin: CustomKeyboardSkin) {
    let skin = skin.normalized
    guard let data = try? JSONEncoder().encode(skin) else { return }
    // Compared as designs, not bytes: the encoding of the same design is not byte-stable.
    let changed = stored != skin
    KeyboardFeedbackPreference.defaults.set(data, forKey: key)
    if changed { CloudSyncState.shared.markDirty(.settings) }
  }

  private final class Cache: @unchecked Sendable {
    private let lock = NSLock()
    private var previousData: Data?
    private var value = CustomKeyboardSkin()
    func load() -> CustomKeyboardSkin {
      let data = KeyboardFeedbackPreference.defaults.data(forKey: key)
      lock.lock()
      defer { lock.unlock() }
      if data != previousData {
        previousData = data
        value = data.flatMap { data -> CustomKeyboardSkin? in
          guard data.count <= CustomKeyboardSkinStore.maximumEncodedBytes else { return nil }
          return try? JSONDecoder().decode(CustomKeyboardSkin.self, from: data)
        }?.normalized
          ?? CustomKeyboardSkin()
      }
      return value
    }
  }
}

struct SavedKeyboardSkin: Codable, Identifiable, Equatable, Hashable {
  var id = UUID()
  var name: String
  var design: CustomKeyboardSkin
}

enum CustomSkinLibrary {
  // Keep the multi-photo library out of preferences, which the keyboard reads on each key.
  private static func file(in directory: URL? = nil) -> URL {
    let root = directory ?? IOSSharedPaths.sharedContainerOrApplicationSupport(
      for: InputSchemePreference.appGroupIdentifier)
    return root.appendingPathComponent("CustomSkins", isDirectory: true).appendingPathComponent("library.json")
  }
  private static func rejectsSymlinkAncestors(_ path: URL) -> Bool {
    SafePath.hasRefusedSymbolicLink(path)
  }
  static var designs: [SavedKeyboardSkin] { designs(in: nil) }
  static func designs(in directory: URL?) -> [SavedKeyboardSkin] {
    let file = file(in: directory)
    guard !rejectsSymlinkAncestors(file),
          let size = try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize,
          size <= 9_000_000,
          let data = try? BoundedFileReader.read(from: file, maximumBytes: 9_000_000),
          let items = try? JSONDecoder().decode([SavedKeyboardSkin].self, from: data) else { return [] }
    guard items.count <= 12 else { return [] }
    return Array(items.prefix(12)).map { item in
      var item = item
      item.design = item.design.normalized
      return item
    }
  }
  #if DEBUG
  /// Empties the library. Only the UI suite's reset argument calls this: the library lives in the
  /// app group, which survives uninstalling the app, so a test that leaks a skin has no other way
  /// of getting back to a known state.
  static func removeAll() { try? FileManager.default.removeItem(at: file()) }
  #endif
  @discardableResult
  static func save(_ items: [SavedKeyboardSkin], in directory: URL? = nil) -> Bool {
    let file = file(in: directory)
    guard !rejectsSymlinkAncestors(file) else { return false }
    let items = items.prefix(12).map { item in
      var item = item
      item.name = String(item.name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(32))
      item.design = item.design.normalized
      return item
    }
    do {
      let data = try JSONEncoder().encode(items)
      try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
      try data.write(to: file, options: IOSSharedPaths.protectedAtomicWriteOptions)
      return true
    } catch { return false }
  }
}

extension CustomKeyboardSkin {
  static var templates: [(String, CustomKeyboardSkin)] {
    var paper = Self()
    paper.background = 0xE3D6BD; paper.keyBackground = 0xFFF5DF; paper.keyForeground = 0x382A1C
    paper.accent = 0x53391F; paper.actionBackground = 0x53391F
    paper.cornerRadius = 4; paper.borderWidth = 1; paper.shadow = 0.3; paper.monospaced = true; paper.pattern = 1
    paper.keyShape = .ticket; paper.keyMaterial = .paper
    var night = Self()
    night.background = 0x151022; night.gradientEnd = 0x30224A; night.keyBackground = 0x291E40
    night.keyForeground = 0xFFFFFF; night.accent = 0xD4BBFF; night.actionBackground = 0x69469B
    night.borderWidth = 1; night.customBorderColor = 0xA987E8; night.pattern = 1
    night.keyShape = .rounded; night.keyMaterial = .glass
    var peach = Self()
    peach.background = 0xFFE0D0; peach.gradientEnd = 0xF9D6E5; peach.keyBackground = 0xFFF8EE
    peach.keyForeground = 0x51283A; peach.accent = 0x84334F; peach.actionBackground = 0x84334F
    peach.cornerRadius = 18; peach.shadow = 0.15; peach.pattern = 3
    peach.keyShape = .pebble; peach.keyMaterial = .raised
    var blue = Self()
    blue.background = 0xDCEAF8; blue.gradientEnd = 0xDDEFE9; blue.gradientHorizontal = true
    blue.accent = 0x224E75; blue.actionBackground = 0x224E75; blue.borderWidth = 0.5
    var grid = night
    grid.background = 0x102438; grid.gradientEnd = nil; grid.keyBackground = 0x17354F
    grid.accent = 0xA2D8FA; grid.actionBackground = 0x285D84; grid.cornerRadius = 2
    grid.monospaced = true; grid.pattern = 2; grid.customBorderColor = 0x548CAA
    return [("iBoard 留白", Self()), ("复古纸感", paper), ("紫夜星光", night), ("奶油桃桃", peach), ("海盐渐变", blue), ("工程蓝图", grid)] + curatedTemplates
  }
}

// Decode only a bounded thumbnail, even when the chosen original is a large panorama.
enum SkinPhotoData {
  static let maximumSourceBytes = 16 * 1024 * 1024

  static func sourceData(at url: URL) -> Data? {
    try? BoundedFileReader.read(from: url, maximumBytes: maximumSourceBytes)
  }

  static func thumbnail(at url: URL) -> Data? {
    guard let data = sourceData(at: url),
          let source = CGImageSourceCreateWithData(data as CFData, nil),
          let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 1024,
            kCGImageSourceShouldCacheImmediately: true
          ] as CFDictionary) else { return nil }
    let image = UIImage(cgImage: cg)
    for quality in [0.8, 0.6, 0.4, 0.2] {
      if let data = image.jpegData(compressionQuality: quality), data.count <= 512_000 { return data }
    }
    return nil
  }

  // Synced or downloaded photos skip `thumbnail`; never decode them at full size in the extension.
  static func image(from data: Data, maxPixelSize: Int = 1536) -> UIImage? {
    guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
          let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
            kCGImageSourceShouldCacheImmediately: true
          ] as CFDictionary) else { return nil }
    return UIImage(cgImage: cg)
  }
}
