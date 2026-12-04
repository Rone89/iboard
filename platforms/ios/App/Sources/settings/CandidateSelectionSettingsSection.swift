import SwiftUI
import UIKit

/// 候选栏设置页中的「首位候选标识」与「候选拼音选中效果」参数控件组，与 Y 键盘 Build 25 的五种样式、隔断与工具栏同步逐项对齐。
///
/// 顶部提供六款一键可视化风格卡片供快速切换，下方保留完整精细参数；
/// 开启「独立设置候选拼音样式」后，九键顶部已选定拼音气泡与当前选中拼音可单独配置样式、颜色、圆角与粗细，并提供双行实时对比预览。
struct CandidateSelectionSettingsSection: View {
  @Binding var config: CandidateSelectionConfiguration
  @Binding var spellingConfig: SpellingSelectionConfiguration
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
    Self.defaultCornerRadius(for: config.style)
  }

  private var defaultSpellingCornerRadiusForDisplay: Double {
    Self.defaultCornerRadius(for: spellingConfig.style)
  }

  private var resolvedSpellingSelectionConfig: CandidateSelectionConfiguration {
    spellingConfig.resolvedConfiguration(fallback: config)
  }

  var body: some View {
    presetGrid(
      title: "精选选中风格",
      info: "点选卡片快速切换候选栏首选效果，未开启独立拼音样式时九键顶部已选拼音气泡也会同步生效；下方可继续微调圆角、粗细、隔断等细节。",
      sampleText: "你好",
      matchingConfig: config,
      customColor: config.resolvedCustomColor,
      identifierPrefix: "candidateSelectionPreset-"
    ) { preset in
      update { preset.apply(to: &$0) }
    }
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
      selectionColorRow(
        title: "标识颜色",
        info: "未设置时跟随当前皮肤的主题强调色。",
        hasCustomColor: config.colorHex != nil,
        pickerBinding: colorPickerBinding,
        resetIdentifier: "candidateSelectionColorReset",
        pickerIdentifier: "candidateSelectionColor"
      ) {
        update { $0.colorHex = nil }
      }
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

    DesignDivider()
    DesignToggleRow(
      title: "独立设置候选拼音样式",
      info: "开启后可为九键顶部的已选定拼音气泡与当前选中候选拼音单独选择选中样式、颜色、圆角与粗细；关闭时自动跟随首位候选标识。",
      isOn: independentSpellingBinding
    )
    .accessibilityIdentifier("spellingSelectionIndependent")

    if !spellingConfig.followsCandidate {
      DesignDivider()
      SpellingAndCandidateDualPreviewRow(
        spellingConfig: resolvedSpellingSelectionConfig,
        candidateConfig: config
      )
      DesignDivider()
      presetGrid(
        title: "候选拼音风格",
        info: "点选卡片快速切换候选拼音的选中样式，作用于九键顶部已选定拼音气泡与当前选中拼音；下方可继续微调颜色、圆角与粗细。",
        sampleText: "pin",
        matchingConfig: spellingConfig.asSelectionConfiguration,
        customColor: spellingConfig.resolvedCustomColor,
        identifierPrefix: "spellingSelectionPreset-"
      ) { preset in
        updateSpelling { $0.applyPreset(preset) }
      }
      DesignDivider()
      DesignSelectRow(
        title: "候选拼音标识",
        info: "设置九键已选定拼音与当前待选拼音的高亮方式。",
        options: CandidateSelectionStyle.allCases.map {
          DesignOption(title: $0.title, value: $0, identifier: "spellingSelectionStyle-\($0.rawValue)")
        },
        selection: spellingStyleBinding,
        sheetTitle: "候选拼音标识",
        identifier: "spellingSelectionStyle"
      )

      if spellingConfig.style.showsCapsuleColorMode {
        DesignDivider()
        DesignSelectRow(
          title: "拼音底色的颜色",
          info: CandidateCapsuleColorMode.infoText,
          options: CandidateCapsuleColorMode.allCases.map {
            DesignOption(title: $0.title, value: $0, identifier: "spellingCapsuleColorMode-\($0.rawValue)")
          },
          selection: spellingCapsuleColorModeBinding,
          sheetTitle: "拼音底色的颜色",
          identifier: "spellingCapsuleColorMode"
        )
      }

      if spellingConfig.usesSelectionColor {
        DesignDivider()
        selectionColorRow(
          title: "拼音标识颜色",
          info: "未设置时跟随当前皮肤的主题强调色。",
          hasCustomColor: spellingConfig.colorHex != nil,
          pickerBinding: spellingColorPickerBinding,
          resetIdentifier: "spellingSelectionColorReset",
          pickerIdentifier: "spellingSelectionColor"
        ) {
          updateSpelling { $0.colorHex = nil }
        }
      }

      if spellingConfig.style.showsCornerRadius {
        DesignDivider()
        DesignSliderRow(
          title: "拼音标识圆角",
          value: spellingCornerRadiusBinding,
          range: Double(CandidateSelectionConfiguration.cornerRadiusRange.lowerBound)...Double(CandidateSelectionConfiguration.cornerRadiusRange.upperBound),
          step: 0.5,
          identifier: "spellingSelectionCornerRadius",
          format: Self.formatPoints
        )
      }

      if spellingConfig.style.showsUnderlineLength {
        DesignDivider()
        DesignSliderRow(
          title: "拼音下划线长度",
          value: spellingUnderlineLengthBinding,
          range: Double(CandidateSelectionConfiguration.underlineLengthRange.lowerBound)...Double(CandidateSelectionConfiguration.underlineLengthRange.upperBound),
          step: 0.01,
          identifier: "spellingUnderlineLength"
        ) { "\(Int(($0 * 100).rounded()))%" }
      }

      if spellingConfig.style.showsLineWidth {
        DesignDivider()
        DesignSliderRow(
          title: "拼音\(spellingConfig.style.lineWidthTitle)",
          value: spellingLineWidthBinding,
          range: spellingConfig.style.lineWidthRange,
          step: 0.5,
          identifier: "spellingSelectionLineWidth",
          format: Self.formatPoints
        )
      }
    }

    if config != .default || !spellingConfig.followsCandidate {
      DesignDivider()
      DesignInlineButtonRow(
        title: "候选栏选中效果参数",
        buttonTitle: "恢复默认",
        doneTitle: "已恢复",
        identifier: "candidateSelectionReset"
      ) {
        update { $0 = .default }
        updateSpelling { $0 = .default }
      }
    }
  }

  /// 一键可视化风格卡片网格：支持候选词与候选拼音复用同一套六款风格卡片。
  private func presetGrid(
    title: String,
    info: String,
    sampleText: String,
    matchingConfig: CandidateSelectionConfiguration,
    customColor: UIColor?,
    identifierPrefix: String,
    onSelect: @escaping (CandidateSelectionPreset) -> Void
  ) -> some View {
    let columns = Array(repeating: GridItem(.flexible(), spacing: 8), count: 3)
    return VStack(alignment: .leading, spacing: 10) {
      DesignInfoTitle(title: title, info: info)
      LazyVGrid(columns: columns, spacing: 8) {
        ForEach(CandidateSelectionPreset.allCases) { preset in
          presetCard(
            for: preset,
            sampleText: sampleText,
            selected: preset.matches(matchingConfig),
            customColor: customColor,
            identifierPrefix: identifierPrefix,
            onSelect: onSelect
          )
        }
      }
    }
    .padding(.vertical, 12)
    .padding(.horizontal, 20)
  }

  private func presetCard(
    for preset: CandidateSelectionPreset,
    sampleText: String,
    selected: Bool,
    customColor: UIColor?,
    identifierPrefix: String,
    onSelect: @escaping (CandidateSelectionPreset) -> Void
  ) -> some View {
    let tint: Color = customColor.map(Color.init(uiColor:)) ?? MetasequoiaTheme.accent
    let traits = UITraitCollection(userInterfaceStyle: colorScheme == .dark ? .dark : .light)
    let tintUIColor = (customColor ?? UIColor(MetasequoiaTheme.accent)).resolvedColor(with: traits)
    let keyFill = Color(uiColor: colorScheme == .dark ? UIColor(white: 1.0, alpha: 0.24) : .white)

    return Button {
      onSelect(preset)
    } label: {
      VStack(spacing: 6) {
        ZStack {
          RoundedRectangle(cornerRadius: 8, style: .continuous)
            .fill(MetasequoiaTheme.segBg)
          presetSample(
            preset: preset,
            sampleText: sampleText,
            tint: tint,
            tintUIColor: tintUIColor,
            keyFill: keyFill
          )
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
    .accessibilityIdentifier("\(identifierPrefix)\(preset.rawValue)")
    .accessibilityAddTraits(selected ? [.isSelected] : [])
  }

  @ViewBuilder
  private func presetSample(
    preset: CandidateSelectionPreset,
    sampleText: String,
    tint: Color,
    tintUIColor: UIColor,
    keyFill: Color
  ) -> some View {
    let label = Text(sampleText)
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

  private func selectionColorRow(
    title: String,
    info: String,
    hasCustomColor: Bool,
    pickerBinding: Binding<Color>,
    resetIdentifier: String,
    pickerIdentifier: String,
    onReset: @escaping () -> Void
  ) -> some View {
    HStack(spacing: 12) {
      DesignInfoTitle(title: title, info: info)
      Spacer(minLength: 8)
      if hasCustomColor {
        Button(action: onReset) {
          Text("跟随主题")
            .font(.system(size: 13))
            .foregroundStyle(MetasequoiaTheme.accent)
            .padding(.vertical, 6)
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(resetIdentifier)
      }
      ColorPicker(title, selection: pickerBinding, supportsOpacity: false)
        .labelsHidden()
        .accessibilityIdentifier(pickerIdentifier)
    }
    .padding(.vertical, 8)
    .padding(.horizontal, 20)
    .frame(maxWidth: .infinity, minHeight: 52, alignment: .leading)
  }

  // MARK: - 候选词绑定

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
      get: { Double(config.cornerRadius ?? CGFloat(defaultCornerRadiusForDisplay)) },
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

  // MARK: - 候选拼音独立绑定

  private var independentSpellingBinding: Binding<Bool> {
    Binding(
      get: { !spellingConfig.followsCandidate },
      set: { independent in
        updateSpelling { draft in
          if independent && draft.followsCandidate && draft.hasDefaultVisualValues {
            draft.seed(from: config)
          }
          draft.followsCandidate = !independent
        }
      }
    )
  }

  private var spellingStyleBinding: Binding<CandidateSelectionStyle> {
    Binding(
      get: { spellingConfig.style },
      set: { next in
        updateSpelling { draft in
          draft.style = next
          if next.isLineStyle && draft.lineWidth < 1.0 {
            draft.lineWidth = 1.0
          }
        }
      }
    )
  }

  private var spellingCapsuleColorModeBinding: Binding<CandidateCapsuleColorMode> {
    Binding(
      get: { spellingConfig.capsuleColorMode },
      set: { next in updateSpelling { $0.capsuleColorMode = next } }
    )
  }

  private var spellingColorPickerBinding: Binding<Color> {
    Binding(
      get: {
        if let custom = spellingConfig.resolvedCustomColor {
          return Color(uiColor: custom)
        }
        return MetasequoiaTheme.accent
      },
      set: { picked in
        let hex = ThemeColor.hex(UIColor(picked))
        updateSpelling { $0.colorHex = hex }
      }
    )
  }

  private var spellingCornerRadiusBinding: Binding<Double> {
    Binding(
      get: { Double(spellingConfig.cornerRadius ?? CGFloat(defaultSpellingCornerRadiusForDisplay)) },
      set: { next in
        let rounded = Self.roundHalf(next)
        updateSpelling { $0.cornerRadius = CGFloat(rounded) }
      }
    )
  }

  private var spellingUnderlineLengthBinding: Binding<Double> {
    Binding(
      get: { Double(spellingConfig.clampedUnderlineLength) },
      set: { next in
        let rounded = (next * 100.0).rounded() / 100.0
        updateSpelling { $0.underlineLength = CGFloat(rounded) }
      }
    )
  }

  private var spellingLineWidthBinding: Binding<Double> {
    Binding(
      get: { Double(spellingConfig.clampedLineWidth()) },
      set: { next in
        let rounded = Self.roundHalf(next)
        updateSpelling { $0.lineWidth = CGFloat(rounded) }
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

  private func updateSpelling(_ mutate: (inout SpellingSelectionConfiguration) -> Void) {
    var next = spellingConfig
    mutate(&next)
    guard next != spellingConfig else { return }
    spellingConfig = next
    SpellingSelectionPreference.current = next
  }

  private static func defaultCornerRadius(for style: CandidateSelectionStyle) -> Double {
    switch style {
    case .capsule, .outline:
      return Double(CandidateSelectionConfiguration.defaultCornerRadius)
    case .text, .underline, .rope:
      return 0
    }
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

/// 候选拼音行实时预览（还原九键顶部「左侧已选定拼音气泡 + 右侧待选拼音列表」的真实效果）。
struct SpellingSelectionPreviewStrip: View {
  let config: CandidateSelectionConfiguration
  @Environment(\.colorScheme) private var colorScheme
  @Environment(\.displayScale) private var displayScale

  private var tintColor: Color {
    if let custom = config.resolvedCustomColor {
      return Color(uiColor: custom)
    }
    return MetasequoiaTheme.accent
  }

  private var tintUIColor: UIColor {
    let traits = UITraitCollection(userInterfaceStyle: colorScheme == .dark ? .dark : .light)
    return (config.resolvedCustomColor ?? UIColor(MetasequoiaTheme.accent)).resolvedColor(with: traits)
  }

  private var keyFillColor: Color {
    Color(uiColor: colorScheme == .dark ? UIColor(white: 1.0, alpha: 0.24) : .white)
  }

  private var showsContainerBox: Bool {
    config.style == .capsule || config.style == .outline
  }

  var body: some View {
    HStack(spacing: 8) {
      selectedChip("pin", minWidth: 36)
      separatorLine
      HStack(spacing: 8) {
        selectedChip("yin", minWidth: 34)
        if !showsContainerBox {
          separatorLine
        }
        Text("xin")
          .font(.system(size: 14, weight: .regular))
          .foregroundStyle(.secondary)
          .lineLimit(1)
        separatorLine
        Text("qin")
          .font(.system(size: 14, weight: .regular))
          .foregroundStyle(.secondary)
          .lineLimit(1)
      }
      Spacer(minLength: 0)
    }
    .frame(height: 26)
  }

  private var separatorLine: some View {
    Rectangle()
      .fill(Color.primary.opacity(0.20))
      .frame(width: 1.0 / max(displayScale, 2.0), height: 11)
  }

  @ViewBuilder
  private func selectedChip(_ text: String, minWidth: CGFloat) -> some View {
    let radius = min(
      config.nominalCornerRadius(skinDefault: CandidateSelectionConfiguration.defaultCornerRadius),
      11.0
    )
    let textView = Text(text)
      .font(.system(size: 14, weight: .semibold))
      .foregroundStyle(config.style == .text ? tintColor : .primary)
      .lineLimit(1)

    switch config.style {
    case .text:
      textView
        .padding(.horizontal, 4)
        .frame(minWidth: minWidth, minHeight: 22, maxHeight: 22)
    case .capsule:
      let fill = config.capsuleColorMode == .key
        ? keyFillColor
        : tintColor.opacity(CandidateSelectionConfiguration.capsuleTintAlpha)
      textView
        .padding(.horizontal, 8)
        .frame(minWidth: minWidth, minHeight: 22, maxHeight: 22)
        .background(
          RoundedRectangle(cornerRadius: radius, style: .continuous)
            .fill(fill)
            .shadow(
              color: config.capsuleColorMode == .key ? .black.opacity(0.10) : .clear,
              radius: 1.5,
              x: 0,
              y: 1
            )
        )
    case .outline:
      textView
        .padding(.horizontal, 8)
        .frame(minWidth: minWidth, minHeight: 22, maxHeight: 22)
        .overlay(
          RoundedRectangle(cornerRadius: radius, style: .continuous)
            .strokeBorder(tintColor, lineWidth: config.clampedLineWidth(for: .outline))
        )
    case .underline:
      let barH = min(config.resolvedLineMarkerHeight(for: .underline), 4.0)
      let barW = max(28.0 * config.clampedUnderlineLength, barH)
      VStack(spacing: 1.5) {
        textView
        Capsule(style: .continuous)
          .fill(tintColor)
          .frame(width: barW, height: barH)
      }
      .padding(.horizontal, 4)
      .frame(minWidth: minWidth, minHeight: 24, maxHeight: 24)
    case .rope:
      let barH = min(config.resolvedLineMarkerHeight(for: .rope), 5.0)
      let barW = max(30.0 * config.clampedUnderlineLength, barH)
      VStack(spacing: 1.0) {
        textView
        if let rope = CandidateRopeRenderer.image(
          size: CGSize(width: barW, height: barH),
          color: tintUIColor,
          scale: max(displayScale, 2.0)
        ) {
          Image(uiImage: rope)
            .resizable()
            .interpolation(.high)
            .frame(width: barW, height: barH)
        } else {
          Capsule(style: .continuous)
            .fill(tintColor)
            .frame(width: barW, height: barH)
        }
      }
      .padding(.horizontal, 4)
      .frame(minWidth: minWidth, minHeight: 24, maxHeight: 24)
    }
  }
}

/// 独立拼音样式区域内的双行实时对比预览（上方候选拼音行 + 6pt 间距 + 下方候选词行）。
private struct SpellingAndCandidateDualPreviewRow: View {
  let spellingConfig: CandidateSelectionConfiguration
  let candidateConfig: CandidateSelectionConfiguration
  @Environment(\.colorScheme) private var colorScheme
  @Environment(\.displayScale) private var displayScale

  private let sampleCandidates = ["拼音", "拼", "品", "亲"]

  private var candidateTintColor: Color {
    if let custom = candidateConfig.resolvedCustomColor {
      return Color(uiColor: custom)
    }
    return MetasequoiaTheme.accent
  }

  private var candidateTintUIColor: UIColor {
    let traits = UITraitCollection(userInterfaceStyle: colorScheme == .dark ? .dark : .light)
    return (candidateConfig.resolvedCustomColor ?? UIColor(MetasequoiaTheme.accent)).resolvedColor(with: traits)
  }

  private var keyFillColor: Color {
    Color(uiColor: colorScheme == .dark ? UIColor(white: 1.0, alpha: 0.24) : .white)
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      SpellingSelectionPreviewStrip(config: spellingConfig)
        .padding(.top, 6)
        .padding(.bottom, 3)

      Rectangle()
        .fill(Color.primary.opacity(0.08))
        .frame(height: 1.0 / max(displayScale, 2.0))
        .padding(.bottom, 3)

      HStack(spacing: 12) {
        ForEach(Array(sampleCandidates.enumerated()), id: \.offset) { index, word in
          candidateItem(word: word, isFirst: index == 0)
            .overlay(alignment: .trailing) {
              if shouldShowDivider(after: index) {
                dividerView
                  .offset(x: 6)
              }
            }
        }
        Spacer(minLength: 0)
      }
      .frame(height: 36)
      .padding(.bottom, 4)
    }
    .padding(.horizontal, 12)
    .background(
      RoundedRectangle(cornerRadius: 10, style: .continuous)
        .fill(MetasequoiaTheme.segBg)
    )
    .padding(.vertical, 10)
    .padding(.horizontal, 20)
    .accessibilityElement(children: .ignore)
    .accessibilityLabel("候选拼音与候选词双行实时预览")
    .accessibilityValue("拼音：\(spellingConfig.style.title)，候选词：\(candidateConfig.style.title)")
    .accessibilityIdentifier("spellingAndCandidateDualPreview")
  }

  private func shouldShowDivider(after index: Int) -> Bool {
    guard candidateConfig.dividerStyle != .none, index + 1 < sampleCandidates.count else { return false }
    if index == 0 && (candidateConfig.style == .capsule || candidateConfig.style == .outline) {
      return false
    }
    return true
  }

  @ViewBuilder
  private var dividerView: some View {
    switch candidateConfig.dividerStyle {
    case .none:
      EmptyView()
    case .line:
      Capsule(style: .continuous)
        .fill(Color.primary.opacity(0.22))
        .frame(width: 1.0 / max(displayScale, 2.0), height: 13)
    case .dot:
      Circle()
        .fill(Color.primary.opacity(0.34))
        .frame(width: 3, height: 3)
    }
  }

  @ViewBuilder
  private func candidateItem(word: String, isFirst: Bool) -> some View {
    let text = Text(word)
      .font(.system(size: 16, weight: isFirst ? .semibold : .regular))
      .foregroundStyle(isFirst && candidateConfig.style == .text ? candidateTintColor : .primary)
      .lineLimit(1)

    if !isFirst {
      text
    } else {
      let radius = min(
        candidateConfig.nominalCornerRadius(skinDefault: CandidateSelectionConfiguration.defaultCornerRadius),
        14.0
      )
      switch candidateConfig.style {
      case .text:
        text
      case .capsule:
        let fill = candidateConfig.capsuleColorMode == .key
          ? keyFillColor
          : candidateTintColor.opacity(CandidateSelectionConfiguration.capsuleTintAlpha)
        text
          .padding(.horizontal, 9)
          .frame(height: 28)
          .background(
            RoundedRectangle(cornerRadius: radius, style: .continuous)
              .fill(fill)
              .shadow(
                color: candidateConfig.capsuleColorMode == .key ? .black.opacity(0.10) : .clear,
                radius: 1.5,
                x: 0,
                y: 1
              )
          )
      case .outline:
        text
          .padding(.horizontal, 9)
          .frame(height: 28)
          .overlay(
            RoundedRectangle(cornerRadius: radius, style: .continuous)
              .strokeBorder(candidateTintColor, lineWidth: candidateConfig.clampedLineWidth(for: .outline))
          )
      case .underline:
        let barH = min(candidateConfig.resolvedLineMarkerHeight(for: .underline), 4.5)
        let barW = max(34.0 * candidateConfig.clampedUnderlineLength, barH)
        VStack(spacing: 2) {
          text
          Capsule(style: .continuous)
            .fill(candidateTintColor)
            .frame(width: barW, height: barH)
        }
      case .rope:
        let barH = min(candidateConfig.resolvedLineMarkerHeight(for: .rope), 6.0)
        let barW = max(36.0 * candidateConfig.clampedUnderlineLength, barH)
        VStack(spacing: 1.5) {
          text
          if let rope = CandidateRopeRenderer.image(
            size: CGSize(width: barW, height: barH),
            color: candidateTintUIColor,
            scale: max(displayScale, 2.0)
          ) {
            Image(uiImage: rope)
              .resizable()
              .interpolation(.high)
              .frame(width: barW, height: barH)
          } else {
            Capsule(style: .continuous)
              .fill(candidateTintColor)
              .frame(width: barW, height: barH)
          }
        }
      }
    }
  }
}
