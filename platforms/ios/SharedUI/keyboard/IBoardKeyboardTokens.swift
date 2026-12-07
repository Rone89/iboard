import UIKit

/// `iBoard` 光学键帽皮肤（`GlobalThemeCatalog.iboardId`）的自适应色彩与几何令牌。
///
/// 遵循 Apple HIG（Liquid Glass、Materials、Color、Dark Mode、Accessibility、Virtual Keyboards）：
/// - 保留 iOS 26/27 系统 Liquid Glass 键盘底板透出（`drawsNativeBackground = true`）；
/// - 字符键采用明亮光学瓷白/透烟玻，功能键采用低一阶冷蓝灰光学玻，解决原生全盘同色导致的盲打辨识短板；
/// - 全盘保持冷静中性，将同源 AppIcon 的蓝宝石品牌色聚焦于「主动作键」与「首选候选/激活态」两处焦点；
/// - 同步响应深浅外观、系统「增强对比度」与「降低透明度」，所有文字与背景组合均通过 WCAG AA（主字符 AAA）核验。
enum IBoardKeyboardTokens {
  // MARK: - 几何规格（26 键 / 9 键专调）

  /// 26 键连续曲率圆角（pt）。
  static let twentySixKeyCornerRadius: CGFloat = 9.5
  /// 9 键连续曲率圆角（pt）。
  static let nineKeyCornerRadius: CGFloat = 11.5
  /// 26 键水平键距（pt）。
  static let twentySixKeySpacing: CGFloat = 5.5
  /// 26 键排间距（pt）。
  static let twentySixRowSpacing: CGFloat = 10.5
  /// 9 键水平键距（pt）。
  static let nineKeySpacing: CGFloat = 6.5
  /// 9 键排间距（pt）。
  static let nineKeyRowSpacing: CGFloat = 8.5

  /// 标准光学细边宽度（pt）；系统开启「增强对比度」时加厚至 1.0pt。
  static let standardBorderWidth: CGFloat = 0.5
  static let highContrastBorderWidth: CGFloat = 1.0

  static func borderWidth(for traits: UITraitCollection) -> CGFloat {
    traits.accessibilityContrast == .high ? highContrastBorderWidth : standardBorderWidth
  }

  /// 极微落地触感投影参数，保留光学微凸层次同时避免拟物厚重阴影。
  static let keyShadowRadius: CGFloat = 0.75
  static let keyShadowOffset: CGFloat = 0.75

  /// 首选候选光学键帽胶囊圆角与底部焦点短杠尺寸。
  static let candidateCapsuleCornerRadius: CGFloat = 8.5
  static let candidateFocusBarSize = CGSize(width: 14, height: 2)

  static func cornerRadius(forNineKey isNineKey: Bool) -> CGFloat {
    isNineKey ? nineKeyCornerRadius : twentySixKeyCornerRadius
  }

  // MARK: - 色彩令牌

  /// 无系统底板时的预览底色及降低透明度模式下的不透明底板色。
  static let background = adaptiveSurface(
    light: 0xE3E8F0,
    dark: 0x1A1D24,
    lightHC: 0xD7DFEA,
    darkHC: 0x0E1117,
    lightOpaque: 0xE2E8F1,
    darkOpaque: 0x161920
  )

  /// 字符键与空格键底色：浅色光学瓷白透玻、深色冷烟熏透玻；开启增强对比度或降低透明度时自动收紧透底，确保极端背景可读性。
  static let key = adaptiveSurface(
    light: 0xFAFCFF,
    lightAlpha: 0.86,
    dark: 0xDCE8FF,
    darkAlpha: 0.17,
    lightHC: 0xFFFFFF,
    lightHCAlpha: 0.96,
    darkHC: 0x313947,
    darkHCAlpha: 0.92,
    lightOpaque: 0xFFFFFF,
    darkOpaque: 0x343B47,
    lightHCOpaque: 0xFFFFFF,
    darkHCOpaque: 0x313947
  )

  /// 功能键（`Shift`、`⌫`、`123`、`中/英`、九键两翼列）底色：低一阶冷蓝灰光学玻璃，清晰分隔操作区与输入区。
  static let functionKey = adaptiveSurface(
    light: 0xD7E0EC,
    lightAlpha: 0.78,
    dark: 0xAEC2E0,
    darkAlpha: 0.09,
    lightHC: 0xC5D2E3,
    lightHCAlpha: 0.94,
    darkHC: 0x1F2530,
    darkHCAlpha: 0.90,
    lightOpaque: 0xCFD9E7,
    darkOpaque: 0x232833,
    lightHCOpaque: 0xC5D2E3,
    darkHCOpaque: 0x1F2530
  )

  /// 主键文字色：蓝黑光学墨（浅色 17.19:1 AAA）与柔和冰白（深色 9.88:1 AAA）。
  static let text = adaptiveColor(
    light: 0x0E1624,
    dark: 0xF6F9FF,
    lightHC: 0x000000,
    darkHC: 0xFFFFFF
  )

  /// 次级文字色（角标、空格标签、拼音辅字、候选辅字）：浅色冷灰蓝（7.14:1）、深色冷银灰（6.40:1），全场景过 AA。
  static let secondary = adaptiveColor(
    light: 0x4A5568,
    dark: 0xC1CCD9,
    lightHC: 0x2B3442,
    darkHC: 0xC4D0E0
  )

  /// 品牌蓝宝石强调色（开关开启态、拼音高亮、工具激活图标）：与宿主 App 与 AppIcon 同源。
  static let accent = adaptiveColor(
    light: 0x0A5DC8,
    dark: 0x74B8FF,
    lightHC: 0x00449E,
    darkHC: 0x99CCFF
  )

  /// 候选栏首选词字色：针对半透底板与光学胶囊二次校准，保证高可读性。
  static let candidateAccent = adaptiveColor(
    light: 0x0850B2,
    dark: 0x9AD0FF,
    lightHC: 0x00449E,
    darkHC: 0xB3D9FF
  )

  /// 主动作键（发送 / 确认 / 搜索）蓝宝石底色：浅色 6.15:1 AA+，深色 5.55:1 AA+。
  static let actionBackground = adaptiveColor(
    light: 0x0A5DC8,
    dark: 0x1464D2,
    lightHC: 0x00449E,
    darkHC: 0x0F56BD
  )

  /// 主动作键文字色，固定纯白。
  static let actionForeground = UIColor.white

  /// 绘于 `accent` 填充上的前景色（如语音麦克风与高亮徽章）：浅色纯白、深色深海蓝墨（≥ 8.5:1）。
  static let onAccent = adaptiveColor(
    light: 0xFFFFFF,
    dark: 0x06182E,
    lightHC: 0xFFFFFF,
    darkHC: 0x000000
  )

  /// 激活工具按钮与开启态背板的柔光蓝宝石底片。
  static let accentSoft = adaptiveColor(
    light: 0x0A5DC8,
    lightAlpha: 0.14,
    dark: 0x74B8FF,
    darkAlpha: 0.24,
    lightHC: 0x00449E,
    lightHCAlpha: 0.18,
    darkHC: 0x99CCFF,
    darkHCAlpha: 0.28
  )

  /// 0.5pt 光学折射细边色，避免浅底宿主下键帽边界融化，高对比度模式下自动加深。
  static let borderColor = adaptiveColor(
    light: 0x0E2447,
    lightAlpha: 0.10,
    dark: 0xE6F0FF,
    darkAlpha: 0.14,
    lightHC: 0x0E2447,
    lightHCAlpha: 0.34,
    darkHC: 0xE6F0FF,
    darkHCAlpha: 0.34
  )

  /// 键帽顶缘微高光色（供 SwiftUI 预览与光学玻璃表面叠绘）。
  static let topSpecularColor = adaptiveColor(
    light: 0xFFFFFF,
    lightAlpha: 0.72,
    dark: 0xFFFFFF,
    darkAlpha: 0.14,
    lightHC: 0xFFFFFF,
    lightHCAlpha: 0.0,
    darkHC: 0xFFFFFF,
    darkHCAlpha: 0.0
  )

  /// 极微落地触感投影色（已内置透明度，供 `KeyboardTheme.keyShadowColor` 与图层 `shadowOpacity = 1` 配合）。
  static let keyShadowColor = adaptiveColor(
    light: 0x0E2447,
    lightAlpha: 0.08,
    dark: 0x000000,
    darkAlpha: 0.18,
    lightHC: 0x0E2447,
    lightHCAlpha: 0.18,
    darkHC: 0x000000,
    darkHCAlpha: 0.32
  )

  /// 按键弹出气泡不透明高对比光学底色（浅色 18.12:1，深色 10.04:1）。
  static let calloutBackground = adaptiveColor(
    light: 0xFFFFFF,
    dark: 0x373F4E,
    lightHC: 0xFFFFFF,
    darkHC: 0x2B3240
  )

  /// 按键弹出气泡细边描边色。
  static let calloutBorder = adaptiveColor(
    light: 0x0A5DC8,
    lightAlpha: 0.24,
    dark: 0xFFFFFF,
    darkAlpha: 0.20,
    lightHC: 0x00449E,
    lightHCAlpha: 0.55,
    darkHC: 0x99CCFF,
    darkHCAlpha: 0.55
  )

  /// 滑行输入蓝宝石光学笔迹色。
  static let glideTrailColor = adaptiveColor(
    light: 0x0A5DC8,
    lightAlpha: 0.34,
    dark: 0x74B8FF,
    darkAlpha: 0.42
  )

  /// 首选候选光学键帽胶囊填充色。
  static let candidateCapsuleBackground = adaptiveSurface(
    light: 0xFFFFFF,
    lightAlpha: 0.92,
    dark: 0xDCE8FF,
    darkAlpha: 0.18,
    lightHC: 0xFFFFFF,
    lightHCAlpha: 0.98,
    darkHC: 0x313947,
    darkHCAlpha: 0.94,
    lightOpaque: 0xFFFFFF,
    darkOpaque: 0x343B47,
    lightHCOpaque: 0xFFFFFF,
    darkHCOpaque: 0x313947
  )

  /// 首选候选光学键帽胶囊 0.5pt 蓝宝石折射边。
  static let candidateCapsuleBorderColor = adaptiveColor(
    light: 0x0A5DC8,
    lightAlpha: 0.28,
    dark: 0x74B8FF,
    darkAlpha: 0.32,
    lightHC: 0x00449E,
    lightHCAlpha: 0.50,
    darkHC: 0x99CCFF,
    darkHCAlpha: 0.52
  )

  /// 首选候选光学胶囊轻投影色。
  static let candidateCapsuleShadowColor = adaptiveColor(
    light: 0x0A2A5C,
    lightAlpha: 0.09,
    dark: 0x000000,
    darkAlpha: 0.18
  )

  /// 单次 Shift 激活态键帽底色与蓝宝石微描边，Caps Lock 复用 `actionBackground` + 纯白图标。
  static let shiftActiveBackground = adaptiveSurface(
    light: 0xFFFFFF,
    lightAlpha: 0.96,
    dark: 0xDCE8FF,
    darkAlpha: 0.32,
    lightOpaque: 0xFFFFFF,
    darkOpaque: 0x434E61
  )
  static let shiftActiveBorderColor = adaptiveColor(
    light: 0x0A5DC8,
    lightAlpha: 0.42,
    dark: 0x74B8FF,
    darkAlpha: 0.52,
    lightHC: 0x00449E,
    lightHCAlpha: 0.72,
    darkHC: 0x99CCFF,
    darkHCAlpha: 0.72
  )

  /// 工具栏品牌圆底与图标色（蓝宝石体系）。
  static let logoCircle = UIColor { traits in
    let dark = traits.userInterfaceStyle == .dark
    let card = rgb(dark ? 0x1A1D24 : 0xFFFFFF)
    return AppThemePalette.mix(accent.resolvedColor(with: traits), dark ? 22 : 14, card)
  }

  static let logoMark = UIColor { traits in
    AppThemePalette.mix(accent.resolvedColor(with: traits), traits.userInterfaceStyle == .dark ? 38 : 82, .black)
  }

  // MARK: - 内部色彩构造辅助

  private static func rgb(_ value: UInt32, alpha: CGFloat = 1) -> UIColor {
    UIColor(
      red: CGFloat((value >> 16) & 0xFF) / 255.0,
      green: CGFloat((value >> 8) & 0xFF) / 255.0,
      blue: CGFloat(value & 0xFF) / 255.0,
      alpha: alpha
    )
  }

  private static func adaptiveColor(
    light: UInt32,
    lightAlpha: CGFloat = 1,
    dark: UInt32,
    darkAlpha: CGFloat = 1,
    lightHC: UInt32? = nil,
    lightHCAlpha: CGFloat? = nil,
    darkHC: UInt32? = nil,
    darkHCAlpha: CGFloat? = nil
  ) -> UIColor {
    UIColor { traits in
      let isDark = traits.userInterfaceStyle == .dark
      let isHC = traits.accessibilityContrast == .high
      if isDark {
        let hex = isHC ? (darkHC ?? dark) : dark
        let alpha = isHC ? (darkHCAlpha ?? darkAlpha) : darkAlpha
        return rgb(hex, alpha: alpha)
      }
      let hex = isHC ? (lightHC ?? light) : light
      let alpha = isHC ? (lightHCAlpha ?? lightAlpha) : lightAlpha
      return rgb(hex, alpha: alpha)
    }
  }

  private static func adaptiveSurface(
    light: UInt32,
    lightAlpha: CGFloat = 1,
    dark: UInt32,
    darkAlpha: CGFloat = 1,
    lightHC: UInt32? = nil,
    lightHCAlpha: CGFloat? = nil,
    darkHC: UInt32? = nil,
    darkHCAlpha: CGFloat? = nil,
    lightOpaque: UInt32? = nil,
    darkOpaque: UInt32? = nil,
    lightHCOpaque: UInt32? = nil,
    darkHCOpaque: UInt32? = nil
  ) -> UIColor {
    UIColor { traits in
      let isDark = traits.userInterfaceStyle == .dark
      let isHC = traits.accessibilityContrast == .high
      let opaque = UIAccessibility.isReduceTransparencyEnabled
      if isDark {
        if opaque {
          let hex = isHC ? (darkHCOpaque ?? darkOpaque ?? darkHC ?? dark) : (darkOpaque ?? dark)
          return rgb(hex, alpha: 1)
        }
        let hex = isHC ? (darkHC ?? dark) : dark
        let alpha = isHC ? (darkHCAlpha ?? darkAlpha) : darkAlpha
        return rgb(hex, alpha: alpha)
      }
      if opaque {
        let hex = isHC ? (lightHCOpaque ?? lightOpaque ?? lightHC ?? light) : (lightOpaque ?? light)
        return rgb(hex, alpha: 1)
      }
      let hex = isHC ? (lightHC ?? light) : light
      let alpha = isHC ? (lightHCAlpha ?? lightAlpha) : lightAlpha
      return rgb(hex, alpha: alpha)
    }
  }
}
