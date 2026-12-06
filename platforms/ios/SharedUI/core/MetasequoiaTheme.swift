import SwiftUI
import UIKit

enum MetasequoiaTheme {
  // Fixed brand green (#2C7A4B). Use it for fills that carry white labels in both appearances (5.3:1); for text, icons and adaptive fills use `accent`.
  static let forest = Color(red: 44 / 255, green: 122 / 255, blue: 75 / 255)

  // ---- 光学蓝玻与季节主题令牌 ----
  // 默认使用与 iBoard 图标、iOS 26/27 原生键盘一致的「原生蓝玻（optical）」光学令牌：画布与卡片直接采用系统分组语义色，自动支持深色模式下的 base/elevated 抬升；当用户在「关于 → 应用主题」主动切换为水杉四季时，回落到对应季节色板。所有令牌均响应系统「增强对比度（Increase Contrast）」。

  /// 文字、图标、选中态和开关用的强调色：原生蓝玻默认 `#0A5DC8` / `#6EB5FF`（高对比 `#00449E` / `#99CCFF`），切至四季时按当季解析。
  static let accentUIColor = UIColor { traits in
    let dark = traits.userInterfaceStyle == .dark
    let highContrast = traits.accessibilityContrast == .high
    if let palette = palette(traits) {
      if palette.id == AppThemePalette.opticalID {
        if highContrast {
          return dark
            ? UIColor(red: 153 / 255, green: 204 / 255, blue: 255 / 255, alpha: 1)
            : UIColor(red: 0, green: 68 / 255, blue: 158 / 255, alpha: 1)
        }
        return palette.accent
      }
      // 四季主题在浅色普通字号下优先使用已通过 AA 校验的 `candidateAccent`。
      if !dark { return palette.candidateAccent }
      return palette.accent
    }
    return dark
      ? UIColor(red: 110 / 255, green: 181 / 255, blue: 255 / 255, alpha: 1)
      : UIColor(red: 10 / 255, green: 93 / 255, blue: 200 / 255, alpha: 1)
  }
  static let accent = Color(uiColor: accentUIColor)

  /// 强调色图标与胶囊背后的着色软底：浅色 12% / 深色 20%，高对比度下适度增强区分度。
  static let accentSoft = Color(uiColor: UIColor { traits in
    let dark = traits.userInterfaceStyle == .dark
    let highContrast = traits.accessibilityContrast == .high
    if let palette = palette(traits), palette.id != AppThemePalette.opticalID {
      return palette.accentSoft
    }
    let alpha: CGFloat = dark ? (highContrast ? 0.28 : 0.20) : (highContrast ? 0.18 : 0.12)
    return accentUIColor.resolvedColor(with: traits).withAlphaComponent(alpha)
  })

  /// `accent` 填充上的前景色：保证与主强调色构成 ≥ 4.5:1 对比度。
  static let onAccent = Color(uiColor: UIColor { traits in
    if let palette = palette(traits) { return palette.onAccent }
    return traits.userInterfaceStyle == .dark
      ? UIColor(red: 6 / 255, green: 24 / 255, blue: 46 / 255, alpha: 1)
      : .white
  })

  /// 宿主应用里所有开关打开时的轨道色：强调色。
  static let switchOn = accent

  /// 分组标题（`.footnote`）与次要信息色：满足浅/深色与高对比度下的 WCAG AA/AAA 对比度要求。
  static let groupTitle = sub

  /// 页面画布背景：默认「原生蓝玻」采用系统动态 `systemGroupedBackground`（自动处理深色模式弹层抬升）；选择四季主题时沿用季节底色。
  static let canvasUIColor = UIColor { traits in
    if let palette = palette(traits), palette.id != AppThemePalette.opticalID {
      return palette.background
    }
    if traits.userInterfaceStyle != .dark && traits.accessibilityContrast == .high {
      return UIColor(red: 235 / 255, green: 235 / 255, blue: 240 / 255, alpha: 1)
    }
    return UIColor.systemGroupedBackground.resolvedColor(with: traits)
  }
  static let canvas = Color(uiColor: canvasUIColor)

  /// 卡片和行背景：默认「原生蓝玻」采用系统动态 `secondarySystemGroupedBackground`。
  static let surfaceUIColor = UIColor { traits in
    if let palette = palette(traits), palette.id != AppThemePalette.opticalID {
      return palette.card
    }
    return UIColor.secondarySystemGroupedBackground.resolvedColor(with: traits)
  }
  static let surface = Color(uiColor: surfaceUIColor)

  /// 图标键帽井与内嵌控件底色：`tertiarySystemGroupedBackground`。
  static let keyWell = Color(uiColor: UIColor { traits in
    if traits.userInterfaceStyle == .dark {
      return traits.accessibilityContrast == .high
        ? UIColor(red: 58 / 255, green: 58 / 255, blue: 60 / 255, alpha: 1)
        : UIColor(red: 44 / 255, green: 44 / 255, blue: 46 / 255, alpha: 1)
    }
    return traits.accessibilityContrast == .high
      ? UIColor(red: 220 / 255, green: 220 / 255, blue: 228 / 255, alpha: 1)
      : UIColor(red: 233 / 255, green: 236 / 255, blue: 242 / 255, alpha: 1)
  })

  /// 高对比度模式下的卡片细边框（普通模式下透明无边框）。
  static let cardStroke = Color(uiColor: UIColor { traits in
    guard traits.accessibilityContrast == .high else { return .clear }
    return traits.userInterfaceStyle == .dark
      ? UIColor(white: 1, alpha: 0.28)
      : UIColor(white: 0, alpha: 0.22)
  })

  /// 细线和分隔线：响应高对比度增强。
  static let hairUIColor = UIColor { traits in
    let dark = traits.userInterfaceStyle == .dark
    if traits.accessibilityContrast == .high {
      return dark ? UIColor(white: 1, alpha: 0.30) : UIColor(white: 0, alpha: 0.28)
    }
    if dark { return UIColor(red: 235 / 255, green: 235 / 255, blue: 245 / 255, alpha: 0.14) }
    if let palette = palette(traits), palette.id != AppThemePalette.opticalID {
      return palette.hair
    }
    return UIColor.separator.resolvedColor(with: traits)
  }
  static let hair = Color(uiColor: hairUIColor)

  // ---- 中性及状态令牌 ----

  /// 次要文字、数值与说明图标：浅 `#5E5E66`（白卡 6.42:1、灰底 5.76:1），深 `#A1A1A8`（深卡 6.63:1），高对比进一步加深/提亮。
  static let subUIColor = UIColor { traits in
    let dark = traits.userInterfaceStyle == .dark
    let highContrast = traits.accessibilityContrast == .high
    if dark {
      return highContrast
        ? UIColor(red: 208 / 255, green: 208 / 255, blue: 216 / 255, alpha: 1)
        : UIColor(red: 161 / 255, green: 161 / 255, blue: 168 / 255, alpha: 1)
    }
    return highContrast
      ? UIColor(red: 68 / 255, green: 68 / 255, blue: 76 / 255, alpha: 1)
      : UIColor(red: 94 / 255, green: 94 / 255, blue: 102 / 255, alpha: 1)
  }
  static let sub = Color(uiColor: subUIColor)

  /// 本机离线 / 就绪状态色：浅 `#147A4B`（5.36:1）/ 深 `#4CD98A`（9.40:1）。
  static let signalUIColor = UIColor { traits in
    let dark = traits.userInterfaceStyle == .dark
    let highContrast = traits.accessibilityContrast == .high
    if dark {
      return highContrast
        ? UIColor(red: 122 / 255, green: 235 / 255, blue: 169 / 255, alpha: 1)
        : UIColor(red: 76 / 255, green: 217 / 255, blue: 138 / 255, alpha: 1)
    }
    return highContrast
      ? UIColor(red: 13 / 255, green: 94 / 255, blue: 56 / 255, alpha: 1)
      : UIColor(red: 20 / 255, green: 122 / 255, blue: 75 / 255, alpha: 1)
  }
  static let signal = Color(uiColor: signalUIColor)
  static let signalSoft = Color(uiColor: UIColor { traits in
    let alpha: CGFloat = traits.userInterfaceStyle == .dark ? 0.16 : 0.12
    return signalUIColor.resolvedColor(with: traits).withAlphaComponent(alpha)
  })

  /// 破坏性操作色：浅 `#D70015`（5.38:1）/ 深 `#FF6961`（6.03:1），全字号通过 WCAG AA。
  static let danger = Color(uiColor: UIColor { traits in
    let dark = traits.userInterfaceStyle == .dark
    let highContrast = traits.accessibilityContrast == .high
    if dark {
      return highContrast
        ? UIColor(red: 1, green: 138 / 255, blue: 128 / 255, alpha: 1)
        : UIColor(red: 1, green: 105 / 255, blue: 97 / 255, alpha: 1)
    }
    return highContrast
      ? UIColor(red: 176 / 255, green: 0, blue: 16 / 255, alpha: 1)
      : UIColor(red: 215 / 255, green: 0, blue: 21 / 255, alpha: 1)
  })
  // 分段控件轨道，rgba(118,118,128,.12) / .24。
  static let segBg = Color(uiColor: .tertiarySystemFill)
  // 按下时的行背景：rgba(0,0,0,.07) / rgba(255,255,255,.10)。
  static let pressFill = Color(uiColor: UIColor { traits in
    traits.userInterfaceStyle == .dark ? UIColor(white: 1, alpha: 0.10) : UIColor(white: 0, alpha: 0.07)
  })
  // 指针悬停时的行背景：rgba(0,0,0,.05) / rgba(255,255,255,.08)。
  static let hoverFill = Color(uiColor: UIColor { traits in
    traits.userInterfaceStyle == .dark ? UIColor(white: 1, alpha: 0.08) : UIColor(white: 0, alpha: 0.05)
  })

  /// 全应用统一的连续圆角分组卡片半径（与 iOS 原生分组卡片视觉一致）。
  static let cardRadius: CGFloat = 16
  /// 子页面卡片圆角统一与主卡片对齐。
  static let tabCardRadius: CGFloat = 16

  /// 设计稿里的 `aM(p)`：按 trait 的明暗模式取 color-mix(accent p%, card)，深色模式下百分比用 `dark ?? light`。统计条、热度档位、标志圆片和着色轨道都由它绘制。
  static func accentMix(_ light: Double, _ dark: Double? = nil) -> Color {
    Color(uiColor: mixUIColor(light, dark))
  }

  /// `accentMix` 的 UIKit 版本。
  static func mixUIColor(_ light: Double, _ dark: Double? = nil) -> UIColor {
    UIColor { traits in
      let percent = traits.userInterfaceStyle == .dark ? dark ?? light : light
      return AppThemePalette.mix(accentUIColor.resolvedColor(with: traits), percent, surfaceUIColor.resolvedColor(with: traits))
    }
  }

  private static func palette(_ traits: UITraitCollection) -> AppThemePalette.Resolved? {
    AppThemePalette.resolved(dark: traits.userInterfaceStyle == .dark)
  }

  static let needle = Color(red: 77 / 255, green: 138 / 255, blue: 114 / 255)
  static let mist = Color(red: 243 / 255, green: 247 / 255, blue: 245 / 255)
  static let cone = Color(red: 167 / 255, green: 103 / 255, blue: 59 / 255)
  static let ink = Color(red: 20 / 255, green: 35 / 255, blue: 29 / 255)

  // Text and glyphs drawn on top of forestUIColor. The two shades sit on opposite sides of the contrast line, so a single foreground fails one of them: white reads 5.3:1 on the light shade but 2.3:1 on the dark one, which is below even the large-text floor.
  static let onForestUIColor = UIColor { traits in
    traits.userInterfaceStyle == .dark
      ? UIColor(red: 20 / 255, green: 35 / 255, blue: 29 / 255, alpha: 1)
      : .white
  }

  // 经典品牌强调色 #2C7A4B / #5FBF84：应用主题解析不出时作为 `accentUIColor` 的回退，也用在需要固定品牌绿的地方。
  static let forestUIColor = UIColor { traits in
    traits.userInterfaceStyle == .dark
      ? UIColor(red: 95 / 255, green: 191 / 255, blue: 132 / 255, alpha: 1)
      : UIColor(red: 44 / 255, green: 122 / 255, blue: 75 / 255, alpha: 1)
  }

  static let coneUIColor = UIColor { traits in
    traits.userInterfaceStyle == .dark
      ? UIColor(red: 214 / 255, green: 150 / 255, blue: 105 / 255, alpha: 1)
      : UIColor(red: 167 / 255, green: 103 / 255, blue: 59 / 255, alpha: 1)
  }

  static let keyboardBackground = UIColor { traits in
    traits.userInterfaceStyle == .dark
      ? UIColor(red: 24 / 255, green: 30 / 255, blue: 27 / 255, alpha: 1)
      : UIColor(red: 232 / 255, green: 239 / 255, blue: 235 / 255, alpha: 1)
  }

  static let keyBackground = UIColor { traits in
    traits.userInterfaceStyle == .dark
      ? UIColor(red: 48 / 255, green: 56 / 255, blue: 52 / 255, alpha: 1)
      : .white
  }

  /// `steps` 档明度梯度,给饼图和分布条用。
  ///
  /// 图表要的是相邻区块能分开,不是八种色相。一条梯度既做到这一点,又不会让统计页变成整个应用里唯一一处另有配色的地方。两端都从季节强调色推导：从 accent 走到 mix(accent 30%, card)。浅色下 accent 最深、卡片最浅，梯度由深到浅；深色下 accent 最亮、卡片最暗，同一个公式自然就反过来由亮到暗 —— 否则深色模式里最深的那一档和背景糊在一起。
  static func chartRamp(_ steps: Int) -> [Color] {
    (0..<steps).map { step in
      let t = steps > 1 ? Double(step) / Double(steps - 1) : 0
      return Color(uiColor: mixUIColor(100 - 70 * t))
    }
  }
}

struct MetasequoiaMark: Shape {
  func path(in rect: CGRect) -> Path {
    var path = Path()
    let centerX = rect.midX
    path.move(to: CGPoint(x: centerX, y: rect.minY + rect.height * 0.08))
    path.addLine(to: CGPoint(x: centerX, y: rect.maxY * 0.9))

    for level in 0..<4 {
      let y = rect.minY + rect.height * (0.25 + CGFloat(level) * 0.18)
      let reach = rect.width * (0.2 + CGFloat(level) * 0.08)
      path.move(to: CGPoint(x: centerX, y: y - rect.height * 0.11))
      path.addLine(to: CGPoint(x: centerX - reach, y: y))
      path.move(to: CGPoint(x: centerX, y: y - rect.height * 0.11))
      path.addLine(to: CGPoint(x: centerX + reach, y: y))
    }
    return path
  }
}
