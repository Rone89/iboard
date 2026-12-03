import SwiftUI
import UIKit

/// 候选栏设置页中的「首位候选标识」参数控件组，与 Y 键盘的样式及细项范围对齐。
///
/// 所有修改直接落盘到 App Group（`CandidateSelectionPreference`），并经由绑定的 `config` 实时驱动同页预览条。
struct CandidateSelectionSettingsSection: View {
  @Binding var config: CandidateSelectionConfiguration
  /// 当前候选栏高度（随「候选栏大小」百分比变化），用于确定「标识高度」滑块上限与默认值。
  let estimatedBarHeight: CGFloat
  @Environment(\.colorScheme) private var colorScheme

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
    case .text, .underline:
      return 0
    }
  }

  var body: some View {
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
          if next == .underline && draft.lineWidth < 1.0 {
            draft.lineWidth = 1.0
          }
        }
      }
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
