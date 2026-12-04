import SwiftUI
import UIKit

/// 候选栏设置页中的「首位候选标识」参数控件组，与 Y 键盘 Build 25 的五种样式、隔断与工具栏同步逐项对齐。
///
/// 顶部提供六款一键可视化风格卡片供快速切换，下方保留完整精细参数；
/// 所有修改直接落盘到 App Group（`CandidateSelectionPreference`），并经由绑定的 `config` 实时驱动同页预览条。
struct CandidateSelectionSettingsSection: View {
  @Binding var config: CandidateSelectionConfiguration
  /// 当前候选栏高度（随「候选栏大小」百分比变化），用于确定「标识高度」滑块上限与默认值。
  let estimatedBarHeight: CGFloat
  @Environment(\.colorScheme) private var colorScheme
  @Environment(\.displayScale) private var displayScale

  private var maximumMarkerHeight: Double {
    Double(CandidateSelectionConfiguration.maximumMarkerHeight(barHeight: estimatedBarHeight))
  }

  private var defaultMarkerHeight: Double {
    Double(CandidateSelectionConfiguration.defaultMarkerHeight(barHeight: estimatedBarHeight))
  }

  private var defaultCornerRadiusForDisplay: Double {
    switch config.style {
    case .capsule, .outline:
      return Double(CandidateSelectionConfiguration.defaultCornerRadius)
    case .text, .underline, .rope:
      return 0
    }
  }

  var body: some View {
    presetGrid
    DesignDivider()

    DesignSelectRow(
      title: "首位候选标识",
      info: "设置候选栏首选词的高亮方式。仅「文字颜色」模式为首词文字着色，其余模式保留常规字色。",
      options: CandidateSelectionStyle.allCases.map {
        DesignOption(title: $0.title, value: $0, identifier: "candidateSelectionStyle-\($0.rawValue)")
      },
      selection: styleBinding,
      sheetTitle: "首位候选标识",
      identifier: "candidateSelectionStyle"
    )

    if config.style.showsCapsuleColorMode {
      DesignDivider()
      DesignSelectRow(
        title: "圆角底色的颜色",
        info: CandidateCapsuleColorMode.infoText,
        options: CandidateCapsuleColorMode.allCases.map {
          DesignOption(title: $0.title, value: $0, identifier: "candidateCapsuleColorMode-\($0.rawValue)")
        },
        selection: capsuleColorModeBinding,
        sheetTitle: "圆角底色的颜色",
        identifier: "candidateCapsuleColorMode"
      )
    }

    if config.usesSelectionColor {
      DesignDivider()
      selectionColorRow
    }

    if config.style.showsMarker {
      DesignDivider()
      DesignSelectRow(
        title: "标识宽度",
        info: CandidateMarkerWidth.infoText,
        options: CandidateMarkerWidth.allCases.map {
          DesignOption(title: $0.title, value: $0, identifier: "candidateMarkerWidth-\($0.rawValue)")
        },
        selection: markerWidthBinding,
        sheetTitle: "标识宽度",
        identifier: "candidateMarkerWidth"
      )
    }

    if config.style.showsCornerRadius {
      DesignDivider()
      DesignSliderRow(
        title: "标识圆角",
        value: cornerRadiusBinding,
        range: Double(CandidateSelectionConfiguration.cornerRadiusRange.lowerBound)...Double(CandidateSelectionConfiguration.cornerRadiusRange.upperBound),
        step: 0.5,
        identifier: "candidateSelectionCornerRadius",
        format: Self.formatPoints
      )
    }

    if config.style.showsMarker && config.markerWidth == .text {
      DesignDivider()
      DesignSliderRow(
        title: "标识左右内距",
        value: horizontalInsetBinding,
        range: Double(CandidateSelectionConfiguration.horizontalInsetRange.lowerBound)...Double(CandidateSelectionConfiguration.horizontalInsetRange.upperBound),
        step: 0.5,
        identifier: "candidateSelectionHorizontalInset",
        format: Self.formatPoints
      )
    }

    if config.style.showsVerticalInset {
      DesignDivider()
      DesignSliderRow(
        title: "标识上下内距",
        value: verticalInsetBinding,
        range: Double(CandidateSelectionConfiguration.verticalInsetRange.lowerBound)...Double(CandidateSelectionConfiguration.verticalInsetRange.upperBound),
        step: 0.5,
        identifier: "candidateSelectionVerticalInset",
        format: Self.formatPoints
      )
    }

    if config.style.showsMarker {
      DesignDivider()
      DesignSliderRow(
        title: "标识高度",
        value: markerHeightBinding,
        range: Double(CandidateSelectionConfiguration.minimumMarkerHeight)...max(maximumMarkerHeight, Double(CandidateSelectionConfiguration.minimumMarkerHeight)),
        step: 0.5,
        identifier: "candidateSelectionHeight",
        format: Self.formatPoints
      )
    }

    if config.style.showsUnderlineLength {
      DesignDivider()
      DesignSliderRow(
        title: "下划线长度",
        value: underlineLengthBinding,
        range: Double(CandidateSelectionConfiguration.underlineLengthRange.lowerBound)...Double(CandidateSelectionConfiguration.underlineLengthRange.upperBound),
        step: 0.01,
        identifier: "candidateUnderlineLength"
      ) { "\(Int(($0 * 100).rounded()))%" }
    }

    if config.style.showsLineWidth {
      DesignDivider()
      DesignSliderRow(
        title: config.style.lineWidthTitle,
        value: lineWidthBinding,
        range: config.style.lineWidthRange,
        step: 0.5,
        identifier: "candidateSelectionLineWidth",
        format: Self.formatPoints
      )
    }

    DesignDivider()
    DesignSelectRow(
      title: "候选词隔断",
      info: CandidateDividerStyle.infoText,
      options: CandidateDividerStyle.allCases.map {
        DesignOption(title: $0.title, value: $0, identifier: "candidateDividerStyle-\($0.rawValue)")
      },
      selection: dividerStyleBinding,
      sheetTitle: "候选词隔断",
      identifier: "candidateDividerStyle"
    )

    if config.style.showsMarker {
      DesignDivider()
      DesignSelectRow(
        title: "译文与首选标识",
        info: "「底色里面」：首选标识包住候选词与译文；「底色外面」：标识仅包住候选词，译文显示在外侧。",
        options: [
          DesignOption(title: "底色里面", value: true, identifier: "candidateGlossInsideMarker-inside"),
          DesignOption(title: "底色外面", value: false, identifier: "candidateGlossInsideMarker-outside"),
        ],
        selection: glossInsideMarkerBinding,
        sheetTitle: "译文与首选标识",
        identifier: "candidateGlossInsideMarker"
      )
    }

    DesignDivider()
    DesignToggleRow(
      title: "工具栏选中同步",
      info: "选中的工具图标沿用首位候选标识样式：圆角底色与描边在图标后方，下划线与绞绳在图标下方，文字颜色将图标着为标识色。",
      isOn: syncToolbarSelectionBinding
    )
    .accessibilityIdentifier("candidateSyncToolbarSelection")

    if config != .default {
      DesignDivider()
      DesignInlineButtonRow(
        title: "首位候选标识参数",
        buttonTitle: "恢复默认",
        doneTitle: "已恢复",
        identifier: "candidateSelectionReset"
      ) {
        update { $0 = .default }
      }
    }
  }

  /// 一键可视化风格卡片网格：覆盖六款常用选中效果，点击后立即切换并保留自定义标识色与隔断偏好。
  private var presetGrid: some View {
    let columns = Array(repeating: GridItem(.flexible(), spacing: 8), count: 3)
    return VStack(alignment: .leading, spacing: 10) {
      DesignInfoTitle(
        title: "精选选中风格",
        info: "点选卡片快速切换候选栏首选效果，九键顶部已选拼音气泡也会同步生效；下方可继续微调圆角、粗细、隔断等细节。"
      )
      LazyVGrid(columns: columns, spacing: 8) {
        ForEach(CandidateSelectionPreset.allCases) { preset in
          presetCard(for: preset)
        }
      }
    }
    .padding(.vertical, 12)
    .padding(.horizontal, 20)
  }

  private func presetCard(for preset: CandidateSelectionPreset) -> some View {
    let selected = preset.matches(config)
    let tint = previewAccentColor
    let traits = UITraitCollection(userInterfaceStyle: colorScheme == .dark ? .dark : .light)
    let tintUIColor = (config.resolvedCustomColor ?? UIColor(MetasequoiaTheme.accent)).resolvedColor(with: traits)
    let keyFill = Color(uiColor: colorScheme == .dark ? UIColor(white: 1.0, alpha: 0.24) : .white)

    return Button {
      update { preset.apply(to: &$0) }
    } label: {
      VStack(spacing: 6) {
        ZStack {
          RoundedRectangle(cornerRadius: 8, style: .continuous)
            .fill(MetasequoiaTheme.segBg)
          presetSample(preset: preset, tint: tint, tintUIColor: tintUIColor, keyFill: keyFill)
        }
        .frame(height: 38)

        Text(preset.title)
          .font(.system(size: 12, weight: selected ? .semibold : .regular))
          .foregroundStyle(selected ? MetasequoiaTheme.accent : MetasequoiaTheme.ink)
          .lineLimit(1)
          .minimumScaleFactor(0.85)
      }
      .padding(6)
      .frame(maxWidth: .infinity)
      .background(
        RoundedRectangle(cornerRadius: 11, style: .continuous)
          .fill(selected ? MetasequoiaTheme.accent.opacity(0.08) : Color.clear)
      )
      .overlay(
        RoundedRectangle(cornerRadius: 11, style: .continuous)
          .strokeBorder(
            selected ? MetasequoiaTheme.accent : Color.primary.opacity(0.10),
            lineWidth: selected ? 1.5 : 0.5
          )
      )
    }
    .buttonStyle(.plain)
    .accessibilityIdentifier("candidateSelectionPreset-\(preset.rawValue)")
    .accessibilityAddTraits(selected ? [.isSelected] : [])
  }

  @ViewBuilder
  private func presetSample(
    preset: CandidateSelectionPreset,
    tint: Color,
    tintUIColor: UIColor,
    keyFill: Color
  ) -> some View {
    let label = Text("你好")
      .font(.system(size: 14, weight: .semibold))
      .foregroundStyle(preset == .textTint ? tint : .primary)
      .lineLimit(1)

    switch preset {
    case .keyCapsule:
      label
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
        .background(
          RoundedRectangle(cornerRadius: 7, style: .continuous)
            .fill(keyFill)
            .shadow(color: .black.opacity(0.10), radius: 1.5, x: 0, y: 1)
        )
    case .tintCapsule:
      label
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
        .background(
          RoundedRectangle(cornerRadius: 8, style: .continuous)
            .fill(tint.opacity(CandidateSelectionConfiguration.capsuleTintAlpha))
        )
    case .ropeUnderline:
      VStack(spacing: 3) {
        label
        if let rope = CandidateRopeRenderer.image(
          size: CGSize(width: 28, height: 4.5),
          color: tintUIColor,
          scale: max(displayScale, 2.0)
        ) {
          Image(uiImage: rope)
            .resizable()
            .interpolation(.high)
            .frame(width: 28, height: 4.5)
        } else {
          Capsule().fill(tint).frame(width: 28, height: 3)
        }
      }
    case .underline:
      VStack(spacing: 4) {
        label
        Capsule(style: .continuous)
          .fill(tint)
          .frame(width: 26, height: 2.5)
      }
    case .outline:
      label
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
        .overlay(
          RoundedRectangle(cornerRadius: 7, style: .continuous)
            .strokeBorder(tint, lineWidth: 1.5)
        )
    case .textTint:
      label
    }
  }

  private var previewAccentColor: Color {
    if let custom = config.resolvedCustomColor {
      return Color(uiColor: custom)
    }
    return MetasequoiaTheme.accent
  }

  private var selectionColorRow: some View {
    HStack(spacing: 12) {
      DesignInfoTitle(title: "标识颜色", info: "未设置时跟随当前皮肤的主题强调色。")
      Spacer(minLength: 8)
      if config.colorHex != nil {
        Button {
          update { $0.colorHex = nil }
        } label: {
          Text("跟随主题")
            .font(.system(size: 13))
            .foregroundStyle(MetasequoiaTheme.accent)
            .padding(.vertical, 6)
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("candidateSelectionColorReset")
      }
      ColorPicker("标识颜色", selection: colorPickerBinding, supportsOpacity: false)
        .labelsHidden()
        .accessibilityIdentifier("candidateSelectionColor")
    }
    .padding(.vertical, 8)
    .padding(.horizontal, 20)
    .frame(maxWidth: .infinity, minHeight: 52, alignment: .leading)
  }

  private var styleBinding: Binding<CandidateSelectionStyle> {
    Binding(
      get: { config.style },
      set: { next in
        update { draft in
          draft.style = next
          if next.isLineStyle && draft.lineWidth < 1.0 {
            draft.lineWidth = 1.0
          }
        }
      }
    )
  }

  private var dividerStyleBinding: Binding<CandidateDividerStyle> {
    Binding(
      get: { config.dividerStyle },
      set: { next in update { $0.dividerStyle = next } }
    )
  }

  private var glossInsideMarkerBinding: Binding<Bool> {
    Binding(
      get: { config.glossInsideMarker },
      set: { next in update { $0.glossInsideMarker = next } }
    )
  }

  private var syncToolbarSelectionBinding: Binding<Bool> {
    Binding(
      get: { config.syncToolbarSelection },
      set: { next in update { $0.syncToolbarSelection = next } }
    )
  }

  private var capsuleColorModeBinding: Binding<CandidateCapsuleColorMode> {
    Binding(
      get: { config.capsuleColorMode },
      set: { next in update { $0.capsuleColorMode = next } }
    )
  }

  private var markerWidthBinding: Binding<CandidateMarkerWidth> {
    Binding(
      get: { config.markerWidth },
      set: { next in update { $0.markerWidth = next } }
    )
  }

  private var colorPickerBinding: Binding<Color> {
    Binding(
      get: {
        if let custom = config.resolvedCustomColor {
          return Color(uiColor: custom)
        }
        return MetasequoiaTheme.accent
      },
      set: { picked in
        let hex = ThemeColor.hex(UIColor(picked))
        update { $0.colorHex = hex }
      }
    )
  }

  private var cornerRadiusBinding: Binding<Double> {
    Binding(
      get: {
        Double(config.cornerRadius ?? CGFloat(defaultCornerRadiusForDisplay))
      },
      set: { next in
        let rounded = Self.roundHalf(next)
        update { $0.cornerRadius = CGFloat(rounded) }
      }
    )
  }

  private var horizontalInsetBinding: Binding<Double> {
    Binding(
      get: { Double(config.horizontalInset) },
      set: { next in
        let rounded = Self.roundHalf(next)
        update { $0.horizontalInset = CGFloat(rounded) }
      }
    )
  }

  private var verticalInsetBinding: Binding<Double> {
    Binding(
      get: { Double(config.verticalInset) },
      set: { next in
        let rounded = Self.roundHalf(next)
        update { $0.verticalInset = CGFloat(rounded) }
      }
    )
  }

  private var markerHeightBinding: Binding<Double> {
    Binding(
      get: {
        let upper = max(maximumMarkerHeight, Double(CandidateSelectionConfiguration.minimumMarkerHeight))
        let current = Double(config.markerHeight ?? CGFloat(defaultMarkerHeight))
        return min(max(current, Double(CandidateSelectionConfiguration.minimumMarkerHeight)), upper)
      },
      set: { next in
        let rounded = Self.roundHalf(next)
        update { $0.markerHeight = CGFloat(rounded) }
      }
    )
  }

  private var underlineLengthBinding: Binding<Double> {
    Binding(
      get: { Double(config.clampedUnderlineLength) },
      set: { next in
        let rounded = (next * 100.0).rounded() / 100.0
        update { $0.underlineLength = CGFloat(rounded) }
      }
    )
  }

  private var lineWidthBinding: Binding<Double> {
    Binding(
      get: { Double(config.clampedLineWidth()) },
      set: { next in
        let rounded = Self.roundHalf(next)
        update { $0.lineWidth = CGFloat(rounded) }
      }
    )
  }

  private func update(_ mutate: (inout CandidateSelectionConfiguration) -> Void) {
    var next = config
    mutate(&next)
    guard next != config else { return }
    config = next
    CandidateSelectionPreference.current = next
  }

  private static func roundHalf(_ value: Double) -> Double {
    (value * 2.0).rounded() / 2.0
  }

  static func formatPoints(_ value: Double) -> String {
    let rounded = roundHalf(value)
    if abs(rounded.rounded() - rounded) < 0.01 {
      return "\(Int(rounded.rounded()))pt"
    }
    return String(format: "%.1fpt", rounded)
  }
}
