import SwiftUI
import UIKit

// iOS 设计稿共用的构件：卡片、行、底部选项面板、toast 和分段控件。这里只读取 `MetasequoiaTheme`、`AppThemePalette` 和 `MSIMELogo`，因为键盘单元测试会把这个文件和候选设置页放在一起编译，不带应用的其余部分。

private func dynamicColor(light: UIColor, dark: UIColor) -> Color {
  Color(uiColor: UIColor { $0.userInterfaceStyle == .dark ? dark : light })
}

private extension View {
  /// 只在有 id 时才设置无障碍标识符，这样没有 id 的行能保留调用方可能给它加上的标识符。
  @ViewBuilder func designIdentifier(_ identifier: String?) -> some View {
    if let identifier { accessibilityIdentifier(identifier) } else { self }
  }
}

extension View {
  /// Applies the app canvas colour through the safe-area edges.
  func designCanvasBackground() -> some View {
    background(MetasequoiaTheme.canvas.ignoresSafeArea())
  }

  /// 为设计组件副文本统一应用支持动态字体的 `.footnote` 样式。
  func designSubtext() -> some View {
    font(.footnote).foregroundStyle(MetasequoiaTheme.sub)
  }
}

// MARK: - 页头标志

/// 页头的应用标志（「设置」「关于」和首次引导）：使用 iBoard 图标资源并按连续圆角裁切。
struct AppMark: View {
  var box: CGFloat = 52

  var body: some View {
    let side = box * 5 / 6
    Image("MSIMELogo")
      .resizable()
      .scaledToFit()
      .clipShape(RoundedRectangle(cornerRadius: side * 0.225, style: .continuous))
      .frame(width: side, height: side)
      .frame(width: box, height: box)
      .accessibilityHidden(true)
  }
}

/// Accent-colored initial tile shared by compact list rows and community cards.
struct DesignInitialTile: View {
  enum TileShape { case rounded, circle }
  let text: String
  var size: CGFloat = 40
  var fontSize: CGFloat = 16
  var fontWeight: Font.Weight = .bold
  var cornerRadius: CGFloat = MetasequoiaTheme.tabCardRadius
  var shape: TileShape = .rounded

  var body: some View {
    Text(text)
      .font(.system(size: fontSize, weight: fontWeight))
      .foregroundStyle(MetasequoiaTheme.accent)
      .frame(width: size, height: size)
      .background(MetasequoiaTheme.accentSoft, in: tileShape)
      .accessibilityHidden(true)
  }

  private var tileShape: AnyShape {
    switch shape {
    case .rounded: AnyShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
    case .circle: AnyShape(Circle())
    }
  }
}

// MARK: - 说明「?」

/// 设置项旁的「?」：解释性说明不常驻页面，点按「?」在气泡里显示，点别处收起。与 Android、HarmonyOS 手机端同一套规则：解释进「?」，状态、校验、错误反馈、当前值和紧贴按钮讲后果的一句话留在原处（行的 `subtitle`、分组的 `footer`）。
///
/// 读屏名称与 Android `InfoTipView` 同一种写法：「<subject>的说明：<正文>」，没有 `subject` 时是「说明：<正文>」，先说出这是哪一项的说明，正文照样读出；放进开关、选择行这类合并读出的标签里时，跟在标题后面读出。`subject` 是它解释的那一项的标题，分组、行和分区标题里由容器自动带上。
struct DesignInfoTip: View {
  let text: String
  var subject: String? = nil
  @State private var presented = false

  /// 「?」的读屏名称，与 Android `InfoTipView.describe()` 逐字相同。
  static func accessibilityName(subject: String?, text: String) -> String {
    (subject.map { $0.isEmpty ? "说明：" : $0 + "的说明：" } ?? "说明：") + text
  }

  var body: some View {
    // 无边框按钮：放在 List 行或整行可点的导航行里时只响应「?」本身，不会让整行一起触发。视觉保持紧凑，透明命中热区扩展到 44×44 pt 以满足 Apple HIG 触控下限。
    Button { presented = true } label: {
      Image(systemName: "questionmark.circle")
        .font(.subheadline)
        .foregroundStyle(MetasequoiaTheme.sub)
        .frame(minWidth: 44, minHeight: 44)
        .contentShape(Rectangle())
    }
    .padding(.vertical, -10)
    .padding(.horizontal, -8)
    .buttonStyle(.borderless)
    .accessibilityLabel(Self.accessibilityName(subject: subject, text: text))
    .accessibilityIdentifier("designInfoTip")
    .popover(isPresented: $presented) {
      DesignInfoBubble(text: text)
        // 手机上 popover 默认会变成整页弹窗；固定成气泡，和桌面、鸿蒙的说明气泡一致。
        .presentationCompactAdaptation(.popover)
    }
  }
}

/// 「?」弹出的气泡内容。
///
/// popover 按内容不给宽度时的理想尺寸定气泡大小。先按文字量出宽度并固定下来，Text 在这个宽度下自己算高度；同时经 `@ScaledMetric` 响应系统动态字体缩放。
struct DesignInfoBubble: View {
  let text: String
  @ScaledMetric(relativeTo: .subheadline) private var scaledFontSize: CGFloat = DesignInfoBubble.fontSize

  static let fontSize: CGFloat = 14
  /// 气泡里文字的最大宽度。
  static let maxTextWidth: CGFloat = 280

  /// 气泡里文字的宽度：一行放得下的短说明按它自己的宽度（多留 1pt，免得 SwiftUI 排版比这里量的宽一点就把最后一个字挤到下一行），放不下的固定为最大宽度、折行显示。
  static func textWidth(for text: String, fontSize: CGFloat = Self.fontSize) -> CGFloat {
    let limit = fontSize > Self.fontSize ? min(320, maxTextWidth * (fontSize / Self.fontSize)) : maxTextWidth
    let measured = (text as NSString).boundingRect(
      with: CGSize(width: limit, height: .greatestFiniteMagnitude),
      options: [.usesLineFragmentOrigin, .usesFontLeading],
      attributes: [.font: UIFont.systemFont(ofSize: fontSize)],
      context: nil
    ).width
    return min(limit, ceil(measured) + 1)
  }

  var body: some View {
    Text(text)
      .font(.system(size: scaledFontSize))
      .foregroundStyle(.primary)
      .multilineTextAlignment(.leading)
      .fixedSize(horizontal: false, vertical: true)
      .frame(width: Self.textWidth(for: text, fontSize: scaledFontSize), alignment: .leading)
      .padding(.horizontal, 14)
      .padding(.vertical, 12)
  }
}

/// 标题和它后面的「?」排在一行；没有说明时只有标题。默认使用支持动态字体的 `.body`。
struct DesignInfoTitle: View {
  let title: String
  var info: String?
  var font: Font = .body

  var body: some View {
    HStack(spacing: 4) {
      Text(title).font(font).foregroundStyle(.primary)
      if let info { DesignInfoTip(text: info, subject: title) }
    }
  }
}

/// List 分区标题：组名和收起分区说明的「?」，只给有组名的分区用。组名照旧由调用方画（`Text` 或 `SettingsGroupHeader`），样式不变，它的文字传给 `subject`，读屏才能说出这是哪一组的说明；`info` 为空时只有组名。没有组名的分区不画「?」，说明照旧写在分区的 `footer` 里，和 Android、Windows 的规则一致（见 docs/ARCHITECTURE.md「设置项说明收进「?」」）。
struct DesignSectionHeader<Title: View>: View {
  let info: String?
  let subject: String
  private let title: Title

  init(subject: String, info: String?, @ViewBuilder title: () -> Title) {
    self.info = info
    self.subject = subject
    self.title = title()
  }

  var body: some View {
    HStack(spacing: 4) {
      title
      if let info { DesignInfoTip(text: info, subject: subject).textCase(nil) }
    }
  }
}

extension DesignSectionHeader where Title == Text {
  init(title: String, info: String?) {
    self.init(subject: title, info: info) { Text(title) }
  }
}

// MARK: - 卡片与分组

/// 设置列表与卡片共用的分组标题，使用支持动态字体的 `.footnote`。
struct SettingsGroupHeader: View {
  let title: String
  var body: some View {
    Text(title).font(.footnote).foregroundStyle(MetasequoiaTheme.groupTitle).textCase(nil)
      .accessibilityAddTraits(.isHeader)
  }
}

/// 分组卡片：连续圆角矩形，高对比度模式下自动叠加清晰细描边。卡片里的行之间没有间距，行与行之间放一个 `DesignDivider`。
struct DesignCard<Content: View>: View {
  var radius: CGFloat
  private let content: Content

  init(radius: CGFloat = MetasequoiaTheme.cardRadius, @ViewBuilder content: () -> Content) {
    self.radius = radius
    self.content = content()
  }

  var body: some View {
    let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
    VStack(spacing: 0) { content }
      .frame(maxWidth: .infinity)
      .background(MetasequoiaTheme.surface, in: shape)
      .overlay { shape.strokeBorder(MetasequoiaTheme.cardStroke, lineWidth: 1) }
      .clipShape(shape)
      .accessibilityElement(children: .contain)
  }
}

/// 带标题的分组：`.footnote` 动态分组标题，其下 7pt 是卡片，另有可选脚注。页面上的分组之间相隔 28pt。
struct DesignGroup<Content: View>: View {
  var title: String?
  var info: String?
  var footer: String?
  var radius: CGFloat
  private let content: Content

  init(title: String? = nil, info: String? = nil, footer: String? = nil, radius: CGFloat = MetasequoiaTheme.cardRadius,
       @ViewBuilder content: () -> Content) {
    self.title = title
    self.info = info
    self.footer = footer
    self.radius = radius
    self.content = content()
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 7) {
      if let title {
        HStack(spacing: 4) {
          Text(title).font(.footnote).foregroundStyle(MetasequoiaTheme.groupTitle)
            .accessibilityAddTraits(.isHeader)
          if let info { DesignInfoTip(text: info, subject: title) }
        }
        .padding(.horizontal, 16)
      }
      DesignCard(radius: radius) { content }
      if title == nil, let info { footerText(info) }
      if let footer { footerText(footer) }
    }
  }

  private func footerText(_ text: String) -> some View {
    Text(text).designSubtext()
      .fixedSize(horizontal: false, vertical: true)
      .padding(.horizontal, 16)
  }
}

/// 季节分隔线色的一像素细线，默认从前缘缩进 16。
struct DesignDivider: View {
  var leading: CGFloat = 16
  var trailing: CGFloat = 0
  @Environment(\.displayScale) private var displayScale

  var body: some View {
    Rectangle().fill(MetasequoiaTheme.hair)
      .frame(height: 1 / displayScale)
      .padding(.leading, leading)
      .padding(.trailing, trailing)
      .accessibilityHidden(true)
  }
}

// MARK: - 行

/// 紧凑状态与操作胶囊标签，全部字号遵循 iOS 11 pt 最小下限并支持动态字体。
struct DesignPillLabel: View {
  enum Style { case filled, tonal, neutral }
  enum Size { case micro, compact, regular, page }

  let title: String
  var style: Style = .tonal
  var size: Size = .compact

  private var labelFont: Font {
    switch size {
    case .micro: .caption2.weight(.medium)
    case .compact: .caption.weight(.semibold)
    case .regular, .page: .footnote.weight(.semibold)
    }
  }

  var body: some View {
    Text(title)
      .font(labelFont)
      .foregroundStyle(foreground)
      .lineLimit(1)
      .fixedSize()
      .padding(.vertical, size == .micro ? 2 : size == .compact ? 4 : size == .regular ? 5 : 6)
      .padding(.horizontal, size == .micro ? 7 : size == .compact ? 12 : 14)
      .background(background, in: Capsule())
      .contentShape(Capsule())
  }

  private var foreground: Color {
    switch style {
    case .filled: MetasequoiaTheme.onAccent
    case .tonal: MetasequoiaTheme.accent
    case .neutral: MetasequoiaTheme.sub
    }
  }

  private var background: Color {
    switch style {
    case .filled: MetasequoiaTheme.accent
    case .tonal: MetasequoiaTheme.accentSoft
    case .neutral: MetasequoiaTheme.segBg
    }
  }
}

/// 所有行共用的布局：最小高度 52pt，动态字体放大到辅助特大尺寸（AX1+）时自动切换为垂直堆叠，防止标题与行尾值相互挤压裁切。
private struct DesignRowLayout<Leading: View, Trailing: View>: View {
  let title: String
  let subtitle: String?
  var info: String?
  private let leading: Leading
  private let trailing: Trailing
  @Environment(\.dynamicTypeSize) private var dynamicTypeSize

  init(title: String, subtitle: String?, info: String? = nil, @ViewBuilder leading: () -> Leading,
       @ViewBuilder trailing: () -> Trailing) {
    self.title = title
    self.subtitle = subtitle
    self.info = info
    self.leading = leading()
    self.trailing = trailing()
  }

  var body: some View {
    Group {
      if dynamicTypeSize.isAccessibilitySize {
        VStack(alignment: .leading, spacing: 8) {
          HStack(spacing: 12) {
            leading
            DesignRowLabel(title: title, subtitle: subtitle, info: info)
              .multilineTextAlignment(.leading)
          }
          trailing
            .frame(maxWidth: .infinity, alignment: .leading)
        }
      } else {
        HStack(spacing: 12) {
          leading
          DesignRowLabel(title: title, subtitle: subtitle, info: info)
            .multilineTextAlignment(.leading)
          Spacer(minLength: 8)
          trailing
        }
      }
    }
    .padding(.vertical, 8)
    .padding(.horizontal, 16)
    .frame(maxWidth: .infinity, minHeight: 52, alignment: .leading)
    .contentShape(Rectangle())
  }
}

private extension DesignRowLayout where Leading == EmptyView {
  init(title: String, subtitle: String?, info: String? = nil, @ViewBuilder trailing: () -> Trailing) {
    self.init(title: title, subtitle: subtitle, info: info, leading: { EmptyView() }, trailing: trailing)
  }
}

/// 导航行和选择行行尾的箭头，按高对比语义次要色绘制。
struct DesignChevron: View {
  var fontSize: CGFloat = 13
  var opacity: Double = 0.85

  var body: some View {
    Image(systemName: "chevron.right")
      .font(fontSize == 13 ? .footnote.weight(.semibold) : .system(size: fontSize, weight: .semibold))
      .foregroundStyle(MetasequoiaTheme.sub.opacity(opacity))
      .accessibilityHidden(true)
  }
}

/// 跳转外部页面的行尾图标。
struct DesignExternalLinkIcon: View {
  var body: some View {
    Image(systemName: "arrow.up.right")
      .font(.footnote.weight(.semibold))
      .foregroundStyle(MetasequoiaTheme.sub.opacity(0.85))
      .accessibilityHidden(true)
  }
}

/// 推入新页面的行的标签：可选的键帽图标井、动态标题和副标题、可选值及箭头。
struct DesignNavRowLabel: View {
  let title: String
  var subtitle: String? = nil
  var info: String? = nil
  var value: String? = nil
  var symbol: String? = nil
  @ScaledMetric(relativeTo: .body) private var iconBoxSize: CGFloat = 30

  var body: some View {
    DesignRowLayout(title: title, subtitle: subtitle, info: info) {
      if let symbol {
        Image(systemName: symbol)
          .font(.subheadline.weight(.medium))
          .foregroundStyle(.primary)
          .frame(width: iconBoxSize, height: iconBoxSize)
          .background(MetasequoiaTheme.keyWell, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
          .accessibilityHidden(true)
      }
    } trailing: {
      HStack(spacing: 8) {
        if let value {
          Text(value).font(.callout).foregroundStyle(MetasequoiaTheme.sub).lineLimit(1)
        }
        DesignChevron()
      }
    }
  }
}

/// 开关行；开关打开时的颜色是季节强调色。
///
/// `enabled` 为 false 时整行半透明、开关不能拨，但标题旁的「?」照样能点开说明：说明往往正是在讲这一项为什么现在不能用。不要对整行用 `.disabled`，那会连「?」一起禁用（#10708 在 iPhone XR 上「自动添加标点」的「?」点不开）。与 Android `GroupCard.Row.setEnabled` 一样只禁用开关本身。
struct DesignToggleRow: View {
  let title: String
  var subtitle: String? = nil
  var info: String? = nil
  var enabled = true
  @Binding var isOn: Bool

  init(title: String, subtitle: String? = nil, info: String? = nil, enabled: Bool = true, isOn: Binding<Bool>) {
    self.title = title
    self.subtitle = subtitle
    self.info = info
    self.enabled = enabled
    _isOn = isOn
  }

  /// 不可用时整行的不透明度。
  static let disabledOpacity = 0.5

  var body: some View {
    if enabled {
      Toggle(isOn: $isOn) {
        DesignRowLabel(title: title, subtitle: subtitle, info: info)
      }
      .toggleStyle(.switch)
      .tint(MetasequoiaTheme.switchOn)
      .padding(.vertical, 8)
      .padding(.horizontal, 20)
      .frame(maxWidth: .infinity, minHeight: 52, alignment: .leading)
    } else {
      // 标题和「?」不放进被禁用的 Toggle 里：Toggle 的标签随它一起禁用。开关单独禁用，读屏仍以标题称呼它。
      HStack(spacing: 12) {
        DesignRowLabel(title: title, subtitle: subtitle, info: info)
        Spacer(minLength: 8)
        Toggle(title, isOn: $isOn)
          .labelsHidden()
          .toggleStyle(.switch)
          .tint(MetasequoiaTheme.switchOn)
          .disabled(true)
      }
      .opacity(Self.disabledOpacity)
      .padding(.vertical, 8)
      .padding(.horizontal, 20)
      .frame(maxWidth: .infinity, minHeight: 52, alignment: .leading)
      .accessibilityElement(children: .contain)
    }
  }
}

/// Shared title and optional subtitle layout for settings rows. `info` 是解释性说明，收进标题旁的「?」；`subtitle` 只用于状态、当前值这类要一眼看到的内容，照旧画在标题下面。
private struct DesignRowLabel: View {
  let title: String
  let subtitle: String?
  var info: String? = nil

  var body: some View {
    VStack(alignment: .leading, spacing: 2) {
      DesignInfoTitle(title: title, info: info)
      if let subtitle {
        Text(subtitle).designSubtext()
          .fixedSize(horizontal: false, vertical: true)
      }
    }
  }
}

/// 只读行：标题，右侧是动态 `.callout` 的值。
struct DesignValueRow: View {
  let title: String
  let value: String

  var body: some View {
    DesignRowLayout(title: title, subtitle: nil) {
      Text(value).font(.callout).foregroundStyle(MetasequoiaTheme.sub).lineLimit(1)
    }
    .accessibilityElement(children: .combine)
  }
}

/// 右侧带强调色操作按钮的行，例如「试一下振动」。按钮命中区保证 ≥ 44pt。给了 `doneTitle` 时，点按后按钮会显示它 1.6 秒。
struct DesignInlineButtonRow: View {
  let title: String
  var subtitle: String? = nil
  var info: String? = nil
  let buttonTitle: String
  var doneTitle: String? = nil
  var identifier: String? = nil
  let action: () -> Void
  @State private var showsDone = false
  @State private var resetTask: Task<Void, Never>?

  init(title: String, subtitle: String? = nil, info: String? = nil, buttonTitle: String, doneTitle: String? = nil,
       identifier: String? = nil, action: @escaping () -> Void) {
    self.title = title
    self.subtitle = subtitle
    self.info = info
    self.buttonTitle = buttonTitle
    self.doneTitle = doneTitle
    self.identifier = identifier
    self.action = action
  }

  var body: some View {
    DesignRowLayout(title: title, subtitle: subtitle, info: info) {
      Button {
        action()
        guard doneTitle != nil else { return }
        showsDone = true
        ViewRequestTask.cancel(task: $resetTask)
        resetTask = Task { @MainActor in
          try? await Task.sleep(nanoseconds: 1_600_000_000)
          guard !Task.isCancelled else { return }
          showsDone = false
        }
      } label: {
        Text(showsDone ? doneTitle ?? buttonTitle : buttonTitle)
          .font(.subheadline.weight(.medium)).foregroundStyle(MetasequoiaTheme.accent)
          .padding(.horizontal, 4)
          .frame(minHeight: 44)
          .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      .accessibilityLabel(showsDone ? doneTitle ?? buttonTitle : buttonTitle)
      .designIdentifier(identifier)
    }
    .onDisappear { ViewRequestTask.cancel(task: $resetTask) }
  }
}

/// 右侧带短滑块的行（紧凑宽度下 110pt，常规宽度下 160pt），格式化后的值放在 46pt 宽的一列里。`enabled` 为 false 时仅禁用滑块本体并降低整行不透明度，保留标题旁「?」可点。
struct DesignSliderRow: View {
  let title: String
  /// 标题下的状态行；缺省不画。解释性说明用 `info`。
  var subtitle: String? = nil
  var info: String? = nil
  var enabled = true
  @Binding var value: Double
  let range: ClosedRange<Double>
  let step: Double
  let format: (Double) -> String
  var identifier: String? = nil
  @Environment(\.horizontalSizeClass) private var widthClass

  init(title: String, subtitle: String? = nil, info: String? = nil, enabled: Bool = true, value: Binding<Double>,
       range: ClosedRange<Double>, step: Double, identifier: String? = nil, format: @escaping (Double) -> String) {
    self.title = title
    self.subtitle = subtitle
    self.info = info
    self.enabled = enabled
    _value = value
    self.range = range
    self.step = step
    self.identifier = identifier
    self.format = format
  }

  var body: some View {
    DesignRowLayout(title: title, subtitle: subtitle, info: info) {
      HStack(spacing: 8) {
        Slider(value: $value, in: range, step: step) { Text(title) }
          .tint(MetasequoiaTheme.accent)
          .frame(width: widthClass == .regular ? 160 : 110)
          .disabled(!enabled)
          .accessibilityValue(enabled ? format(value) : "\(format(value))，不可用")
          .designIdentifier(identifier)
        // 数值列按最大值的读数撑开、至少 46pt：拖动时轨道不会移动，「1500 毫秒」这类长读数也不会截成「1500…」。fixedSize 必须在 frame 之后：放在前面时外层的 minWidth 框没有上限、可以被行压窄到 46pt，里面固定宽度的读数就从框的左边溢出，盖到滑条上（iPhone XR 上「1500 毫秒」压住了轨道末端）。
        ZStack(alignment: .trailing) {
          Text(format(range.upperBound)).hidden()
          Text(format(value))
        }
        .designSubtext()
        .monospacedDigit().lineLimit(1)
        .frame(minWidth: 46, alignment: .trailing)
        .fixedSize()
        .accessibilityHidden(true)
      }
    }
    .opacity(enabled ? 1 : DesignToggleRow.disabledOpacity)
  }
}

/// 从底部选项面板中选一个值的行：右侧是 16pt 的当前值和箭头。带子项的选项会打开第二层面板。
///
/// `enabled` 为 false 时整行半透明、点了不弹选项面板，标题旁的「?」照样能点开说明。不要对整行用 `.disabled`：整行是一个按钮，禁用会传到标签里的「?」。与 `DesignToggleRow` 的 `enabled` 同一规则。
struct DesignSelectRow<Value: Hashable>: View {
  let title: String
  var subtitle: String? = nil
  var info: String? = nil
  var enabled = true
  let options: [DesignOption<Value>]
  @Binding var selection: Value
  var sheetTitle: String? = nil
  var sheetMessage: String? = nil
  var identifier: String? = nil
  var onSelect: ((Value) -> Void)? = nil
  @State private var presented = false

  init(title: String, subtitle: String? = nil, info: String? = nil, enabled: Bool = true, options: [DesignOption<Value>],
       selection: Binding<Value>, sheetTitle: String? = nil, sheetMessage: String? = nil, identifier: String? = nil,
       onSelect: ((Value) -> Void)? = nil) {
    self.title = title
    self.subtitle = subtitle
    self.info = info
    self.enabled = enabled
    self.options = options
    _selection = selection
    self.sheetTitle = sheetTitle
    self.sheetMessage = sheetMessage
    self.identifier = identifier
    self.onSelect = onSelect
  }

  private var valueTitle: String { DesignOption.title(of: selection, in: options) ?? "" }

  private var rowLabel: some View {
    DesignRowLayout(title: title, subtitle: subtitle, info: info) {
      HStack(spacing: 8) {
        Text(valueTitle).font(.callout).foregroundStyle(MetasequoiaTheme.sub).lineLimit(1)
          // 不可用时整行不再是被禁用的按钮，读屏不会自己报出「不可用」，补在当前值上；不给整行加禁用特征，免得「?」也被当成不可用。
          .accessibilityLabel(enabled ? valueTitle : "\(valueTitle)，不可用")
        DesignChevron()
      }
    }
  }

  var body: some View {
    Group {
      if enabled {
        Button { presented = true } label: { rowLabel }
          .buttonStyle(PressFillButtonStyle())
          .accessibilityValue(valueTitle)
      } else {
        // 不可用时不包按钮，「?」就不在被禁用的按钮里；标题、当前值和「?」各自可被读屏找到。
        rowLabel
          .opacity(DesignToggleRow.disabledOpacity)
          .accessibilityElement(children: .contain)
      }
    }
    .designIdentifier(identifier)
    .designOptionSheet(isPresented: $presented, title: sheetTitle, message: sheetMessage, options: options,
                       selected: selection) { value in
      selection = value
      onSelect?(value)
    }
  }
}

/// 行在整行宽度上绘制按下填充（指针悬停时绘制悬停填充），与设计稿的列表行一致。
struct PressFillButtonStyle: ButtonStyle {
  func makeBody(configuration: Configuration) -> some View {
    PressFillBody(configuration: configuration)
  }

  private struct PressFillBody: View {
    let configuration: ButtonStyleConfiguration
    @State private var hovered = false

    var body: some View {
      configuration.label
        .background(configuration.isPressed ? MetasequoiaTheme.pressFill : hovered ? MetasequoiaTheme.hoverFill : Color.clear)
        .contentShape(Rectangle())
        .onHover { hovered = $0 }
    }
  }
}

// MARK: - 选项面板

/// 选项面板中的一个选项。带 `children` 的选项在标题后显示 ›，点开后用这些子项打开第二层面板（双拼 ›、五笔 ›）；它自己的 `value` 永远不会被选中。
struct DesignOption<Value: Hashable>: Identifiable {
  var title: String
  var value: Value
  var isDestructive = false
  var identifier: String? = nil
  var children: [DesignOption]? = nil

  var id: String { identifier ?? title }

  /// `selected` 是否就是这个选项；对父选项来说，也包括它的某个后代。
  func contains(_ selected: Value?) -> Bool {
    guard let selected else { return false }
    if let children { return children.contains { $0.contains(selected) } }
    return value == selected
  }

  /// 值为 `value` 的叶子选项的标题，子项也会搜索。
  static func title(of value: Value, in options: [DesignOption]) -> String? {
    for option in options {
      if let children = option.children {
        if let title = title(of: value, in: children) { return title }
      } else if option.value == value {
        return option.title
      }
    }
    return nil
  }
}

extension View {
  /// 弹出设计稿的底部选项面板：一层遮罩、一张居中排列选项并在选中项上打勾的卡片，以及单独的「取消」卡片。常规宽度下改为弹出式列表。`onSelect` 在面板消失后才运行；不做选择就关闭时不会调用它。
  func designOptionSheet<Value: Hashable>(isPresented: Binding<Bool>, title: String? = nil, message: String? = nil,
                                          options: [DesignOption<Value>], selected: Value?,
                                          onSelect: @escaping (Value) -> Void) -> some View {
    modifier(DesignOptionSheetModifier(isPresented: isPresented, title: title, message: message, options: options,
                                       selected: selected, onSelect: onSelect))
  }
}

private struct DesignOptionSheetModifier<Value: Hashable>: ViewModifier {
  @Binding var isPresented: Bool
  let title: String?
  let message: String?
  let options: [DesignOption<Value>]
  let selected: Value?
  let onSelect: (Value) -> Void
  @Environment(\.horizontalSizeClass) private var widthClass

  private var isRegular: Bool { widthClass == .regular }

  func body(content: Content) -> some View {
    content
      .popover(isPresented: Binding(get: { isPresented && isRegular }, set: { if !$0 { isPresented = false } })) {
        DesignOptionPopover(title: title, message: message, options: options, selected: selected) { value in
          isPresented = false
          onSelect(value)
        }
      }
      // 紧凑宽度下使用原生 `.sheet`（含系统拖柄、自适应 detent、动态字体与 iPhone Duo 折叠区自动避让），取代旧版固定行高的 `.fullScreenCover`。
      .sheet(isPresented: Binding(get: { isPresented && !isRegular }, set: { if !$0 { isPresented = false } })) {
        DesignOptionNativeSheet(title: title, message: message, options: options, selected: selected,
                                onDismiss: { isPresented = false }) { value in
          isPresented = false
          onSelect(value)
        }
      }
  }
}

/// 紧凑宽度下的原生选项弹窗：使用 `NavigationStack` + `List(.insetGrouped)` 承载动态字体选项，并带系统拖柄与「取消」按钮。
private struct DesignOptionNativeSheet<Value: Hashable>: View {
  let title: String?
  let message: String?
  let options: [DesignOption<Value>]
  let selected: Value?
  let onDismiss: () -> Void
  let pick: (Value) -> Void

  var body: some View {
    NavigationStack {
      DesignOptionPopoverList(title: title == nil ? nil : nil, message: message, options: options, selected: selected,
                              pick: pick, fit: { _ in })
        .navigationTitle(title ?? "")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
          ToolbarItem(placement: .cancellationAction) {
            Button("取消", action: onDismiss)
              .accessibilityIdentifier("designOptionSheetCancel")
          }
        }
    }
    .tint(MetasequoiaTheme.accent)
    .presentationDetents(options.count <= 6 ? [.medium, .large] : [.large])
    .presentationDragIndicator(.visible)
  }
}

/// 紧凑宽度下选项面板的尺寸。选项行的字号固定（不随动态字体变化）、只排一行，行高因此是定值，列表高度可以直接按行数算出来，不用量。
enum DesignOptionSheetMetrics {
  static let rowHeight: CGFloat = 56
  static let hairline: CGFloat = 0.5

  /// `rows` 行选项连同行间分隔线的高度，不超过 `limit`；超过时列表在这个高度里滚动。向上取整到整点，免得 3x 屏把 0.5pt 的分隔线对齐到像素后内容比框高出零点几、可以拖动一下。
  static func listHeight(rows: Int, limit: CGFloat) -> CGFloat {
    guard rows > 0 else { return 0 }
    let content = CGFloat(rows) * rowHeight + CGFloat(rows - 1) * hairline
    return min(content.rounded(.up), max(limit, 0))
  }
}

/// 常规宽度下的选项面板：弹出式列表，选中项行尾打勾。
private struct DesignOptionPopover<Value: Hashable>: View {
  let title: String?
  let message: String?
  let options: [DesignOption<Value>]
  let selected: Value?
  let pick: (Value) -> Void
  /// 正在显示的那一层列表量出的高度（含推入第二层后的导航栏）。量到之前，以及 iOS 17 量不到时，按行数估一个。
  @State private var fitted: CGFloat?

  private var estimated: CGFloat { CGFloat(options.count) * 52 + (title == nil ? 40 : 96) }

  var body: some View {
    NavigationStack {
      DesignOptionPopoverList(title: title, message: message, options: options, selected: selected, pick: pick) { fitted = $0 }
        .toolbar(.hidden, for: .navigationBar)
    }
    .frame(width: 340, height: min(fitted ?? estimated, 480))
    .accessibilityAddTraits(.isModal)
  }
}

private struct DesignOptionPopoverList<Value: Hashable>: View {
  let title: String?
  let message: String?
  let options: [DesignOption<Value>]
  let selected: Value?
  let pick: (Value) -> Void
  /// 报告这一层需要的高度。弹出框按正在显示的那一层定高：第二层（双拼 ›、五笔 ›）的选项数和第一层不同，还多一条导航栏，沿用第一层的高度会空一截或要滚动。
  let fit: (CGFloat) -> Void
  @State private var measured: CGFloat?

  var body: some View {
    measuring(list)
      // 从第二层退回来时第一层的内容没变，量高度的回调不会再来，用上次量到的值。
      .onAppear { if let measured { fit(measured) } }
  }

  @ViewBuilder private func measuring(_ list: some View) -> some View {
    if #available(iOS 18, *) {
      list.onScrollGeometryChange(for: CGFloat.self) { geometry in
        geometry.contentSize.height + geometry.contentInsets.top + geometry.contentInsets.bottom
      } action: { _, height in
        let height = height.rounded(.up)
        guard height > 0 else { return }
        measured = height
        fit(height)
      }
    } else {
      list
    }
  }

  private var list: some View {
    List {
      Section {
        ForEach(options.indices, id: \.self) { index in row(options[index]) }
      } header: {
        if title != nil || message != nil {
          VStack(alignment: .leading, spacing: 2) {
            if let title { Text(title).font(.footnote.weight(.semibold)) }
            if let message { Text(message).font(.footnote) }
          }
          .foregroundStyle(MetasequoiaTheme.sub)
          .textCase(nil)
        }
      }
    }
    .listStyle(.insetGrouped)
  }

  @ViewBuilder private func row(_ option: DesignOption<Value>) -> some View {
    let isSelected = option.contains(selected)
    if let children = option.children {
      NavigationLink {
        DesignOptionPopoverList(title: nil, message: nil, options: children, selected: selected, pick: pick, fit: fit)
          .navigationTitle(option.title)
          .navigationBarTitleDisplayMode(.inline)
          .toolbar(.visible, for: .navigationBar)
      } label: {
        Text(option.title).fontWeight(isSelected ? .semibold : .regular)
      }
      .accessibilityAddTraits(isSelected ? .isSelected : [])
      .designIdentifier(option.identifier)
    } else {
      Button { pick(option.value) } label: {
        HStack {
          Text(option.title)
            .foregroundStyle(option.isDestructive ? MetasequoiaTheme.danger : Color.primary)
            .fontWeight(isSelected ? .semibold : .regular)
          Spacer(minLength: 8)
          if isSelected {
            Image(systemName: "checkmark").font(.system(size: 15, weight: .semibold))
              .foregroundStyle(MetasequoiaTheme.accent)
              .accessibilityHidden(true)
          }
        }
        .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      .accessibilityAddTraits(isSelected ? .isSelected : [])
      .designIdentifier(option.identifier)
    }
  }
}

// MARK: - Toast 提示

/// 全应用共用的 toast，用于轻量反馈（已添加、已复制、已使用…）。需要用户确认的错误仍用 alert。新消息会替换屏幕上的旧消息；每条停留 1.6 秒，并由 VoiceOver 播报。
final class ToastCenter: ObservableObject {
  static let shared = ToastCenter()
  @Published var message: String?
  private var hideWork: DispatchWorkItem?

  func show(_ text: String) {
    guard Thread.isMainThread else {
      DispatchQueue.main.async { self.show(text) }
      return
    }
    hideWork?.cancel()
    withAnimation(.easeInOut(duration: 0.2)) { message = text }
    AccessibilityNotification.Announcement(text).post()
    let work = DispatchWorkItem { [weak self] in
      withAnimation(.easeInOut(duration: 0.2)) { self?.message = nil }
    }
    hideWork = work
    DispatchQueue.main.asyncAfter(deadline: .now() + 1.6, execute: work)
  }
}

/// 在距屏幕底部 110pt 处绘制 `ToastCenter.shared`；用 `.overlay(alignment: .bottom)` 在根视图上挂一次即可。
struct ToastOverlay: View {
  @ObservedObject private var center = ToastCenter.shared

  private static let fill = dynamicColor(light: UIColor(red: 28 / 255, green: 28 / 255, blue: 30 / 255, alpha: 1),
                                         dark: UIColor(red: 242 / 255, green: 242 / 255, blue: 242 / 255, alpha: 1))
  private static let text = dynamicColor(light: .white,
                                         dark: UIColor(red: 17 / 255, green: 17 / 255, blue: 17 / 255, alpha: 1))

  var body: some View {
    GeometryReader { proxy in
      VStack {
        Spacer(minLength: 0)
        if let message = center.message {
          Text(message)
            .font(.subheadline)
            .foregroundStyle(Self.text)
            .multilineTextAlignment(.center)
            .lineLimit(3)
            .padding(.vertical, 10)
            .padding(.horizontal, 18)
            .background(Self.fill, in: Capsule())
            .shadow(color: .black.opacity(0.18), radius: 10, y: 6)
            .frame(maxWidth: proxy.size.width * 0.8)
            .padding(.bottom, 110)
            .transition(.opacity)
            .accessibilityIdentifier("toastMessage")
        }
      }
      .frame(maxWidth: .infinity)
    }
    .ignoresSafeArea()
    .allowsHitTesting(false)
  }
}

// MARK: - 分段控件

/// 设计稿的分段控件。`.capsule` 是剪贴板和 AI 设计皮肤的切换器（选中的滑块上是强调色文字）；`.rounded` 是统计页、皮肤页和社区页的切换器（主文字色，着色轨道）。每一项都是一个按钮，id 为 "<identifierPrefix>-<index>"；给了 `itemIdentifier` 时按项的值取 id，列出的项随版本增减时 id 不跟着挪位。
///
/// iOS 26 起两种样式都画成系统分段控件的液态玻璃外形：胶囊轨道是 `glassEffect`，选中的滑块是一枚浮起的胶囊，切换时滑过去，与标签栏、导航栏同一种材质。更早的系统沿用设计稿的平面轨道。
struct DesignSegmentedControl<Value: Hashable>: View {
  enum Style { case capsule, rounded }

  let items: [(title: String, value: Value)]
  @Binding var selection: Value
  var style: Style = .capsule
  let identifierPrefix: String
  let itemIdentifier: ((Value) -> String)?
  @Namespace private var thumbSpace
  @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  init(items: [(title: String, value: Value)], selection: Binding<Value>, style: Style = .capsule, identifierPrefix: String,
       itemIdentifier: ((Value) -> String)? = nil) {
    self.items = items
    _selection = selection
    self.style = style
    self.identifierPrefix = identifierPrefix
    self.itemIdentifier = itemIdentifier
  }

  private func identifier(_ index: Int) -> String {
    itemIdentifier?(items[index].value) ?? "\(identifierPrefix)-\(index)"
  }

  private static var thumbFill: Color {
    dynamicColor(light: .white, dark: UIColor(red: 99 / 255, green: 99 / 255, blue: 102 / 255, alpha: 1))
  }

  private static var roundedTrack: Color {
    Color(uiColor: UIColor { traits in
      traits.userInterfaceStyle == .dark
        ? UIColor(white: 1, alpha: 0.08)
        : MetasequoiaTheme.mixUIColor(9).resolvedColor(with: traits)
    })
  }

  var body: some View {
    if #available(iOS 26, *), !reduceTransparency {
      HStack(spacing: 0) {
        ForEach(items.indices, id: \.self) { index in glassItem(index) }
      }
      .padding(4)
      .glassEffect(.regular.interactive(), in: Capsule())
      .animation(reduceMotion ? nil : .spring(response: 0.32, dampingFraction: 0.82), value: selection)
    } else {
      HStack(spacing: 2) {
        ForEach(items.indices, id: \.self) { index in item(index) }
      }
      .padding(2)
      .background {
        switch style {
        case .capsule:
          Capsule().fill(reduceTransparency ? MetasequoiaTheme.surface : MetasequoiaTheme.segBg)
            .overlay { Capsule().strokeBorder(MetasequoiaTheme.cardStroke, lineWidth: 1) }
        case .rounded:
          RoundedRectangle(cornerRadius: 9, style: .continuous)
            .fill(reduceTransparency ? MetasequoiaTheme.surface : Self.roundedTrack)
            .overlay { RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(MetasequoiaTheme.cardStroke, lineWidth: 1) }
        }
      }
      .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: selection)
    }
  }

  private func item(_ index: Int) -> some View {
    let item = items[index]
    let isSelected = item.value == selection
    return Button { selection = item.value } label: {
      Text(item.title)
        .font(style == .capsule ? .footnote : .subheadline.weight(isSelected ? .semibold : .regular))
        .foregroundStyle(foreground(isSelected))
        .lineLimit(1).minimumScaleFactor(0.8)
        .padding(.vertical, style == .capsule ? 6 : 0)
        .frame(maxWidth: .infinity)
        .frame(minHeight: style == .rounded ? 32 : 28)
        .background { if isSelected { thumb } }
        .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .accessibilityIdentifier(identifier(index))
    .accessibilityAddTraits(isSelected ? .isSelected : [])
  }

  /// iOS 26 的一项：选中的滑块用 `matchedGeometryEffect` 在各项之间滑动，开启减弱动态效果时直接切换。
  @available(iOS 26, *)
  private func glassItem(_ index: Int) -> some View {
    let item = items[index]
    let isSelected = item.value == selection
    return Button { selection = item.value } label: {
      Text(item.title)
        .font(style == .capsule ? .footnote.weight(isSelected ? .semibold : .medium) : .subheadline.weight(isSelected ? .semibold : .medium))
        .foregroundStyle(foreground(isSelected))
        .lineLimit(1).minimumScaleFactor(0.8)
        .frame(maxWidth: .infinity)
        .frame(minHeight: style == .capsule ? 28 : 34)
        .background {
          if isSelected {
            Capsule().fill(Self.thumbFill)
              .shadow(color: .black.opacity(0.12), radius: 6, y: 2)
              .matchedGeometryEffect(id: "thumb", in: thumbSpace)
          }
        }
        .contentShape(Capsule())
    }
    .buttonStyle(.plain)
    .accessibilityIdentifier(identifier(index))
    .accessibilityAddTraits(isSelected ? .isSelected : [])
  }

  @ViewBuilder private var thumb: some View {
    switch style {
    case .capsule:
      Capsule().fill(Self.thumbFill).shadow(color: .black.opacity(0.12), radius: 1.5, y: 1)
    case .rounded:
      RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Self.thumbFill).shadow(color: .black.opacity(0.12), radius: 1.5, y: 1)
    }
  }

  private func foreground(_ isSelected: Bool) -> Color {
    switch style {
    case .capsule: return isSelected ? MetasequoiaTheme.accent : MetasequoiaTheme.sub
    case .rounded: return .primary
    }
  }
}

// MARK: - 固定在页面顶部的分段

extension View {
  /// 皮肤页和社区页标题下固定的一排分段。iOS 26 起放进 `safeAreaBar`：分段浮在内容上，滚到它下面的内容与导航栏一样按滚动边缘效果渐隐，不再垫一条实色底把玻璃导航栏和内容切开。更早的系统仍放在安全区内边距里，垫页面色；背景限制在自己的 frame 内，颜色默认会延伸进安全区盖住大标题。两种方式里列表都仍是页面的滚动视图，大标题照样随滚动收进导航栏。
  @ViewBuilder func designPinnedSegments<Bar: View>(@ViewBuilder _ bar: () -> Bar) -> some View {
    if #available(iOS 26, *) {
      safeAreaBar(edge: .top, spacing: 0) { bar() }
    } else {
      safeAreaInset(edge: .top, spacing: 0) { bar().background(MetasequoiaTheme.canvas, ignoresSafeAreaEdges: []) }
    }
  }
}

extension View {
  /// 页面底部固定的操作栏（AI 设计皮肤的「生成皮肤」等）。iOS 26 起放进 `safeAreaBar`，按钮浮在内容上，滚到下面的内容按滚动边缘效果渐隐；更早的系统放在安全区内边距里，由操作栏自己画分隔线和底色。
  @ViewBuilder func designActionBar<Bar: View>(@ViewBuilder _ bar: () -> Bar) -> some View {
    if #available(iOS 26, *) {
      safeAreaBar(edge: .bottom, spacing: 0) { bar() }
    } else {
      safeAreaInset(edge: .bottom, spacing: 0) { bar() }
    }
  }

  /// 搜索框的外形：44pt 高胶囊。iOS 26 起且未开启降低透明度时使用可交互玻璃胶囊；开启降低透明度或更早系统使用高对比不透明胶囊。
  func designSearchFieldBackground() -> some View {
    modifier(DesignSearchFieldBackgroundModifier())
  }
}

private struct DesignSearchFieldBackgroundModifier: ViewModifier {
  @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

  func body(content: Content) -> some View {
    if #available(iOS 26, *), !reduceTransparency {
      content.padding(.horizontal, 14).frame(minHeight: 44).glassEffect(.regular.interactive(), in: Capsule())
    } else {
      content.padding(.horizontal, 14).frame(minHeight: 44)
        .background(reduceTransparency ? MetasequoiaTheme.surface : MetasequoiaTheme.segBg, in: Capsule())
        .overlay { Capsule().strokeBorder(MetasequoiaTheme.cardStroke, lineWidth: 1) }
    }
  }
}

// MARK: - List 与 Form 页面

extension View {
  /// 供仍用 `List` 或 `Form` 的页面使用：行后面是季节页面色，分区之间相隔 28pt，行最小高度 52pt。
  func designPage() -> some View {
    scrollContentBackground(.hidden)
      .background(MetasequoiaTheme.canvas.ignoresSafeArea())
      .listSectionSpacing(28)
      .environment(\.defaultMinListRowHeight, 52)
  }

  /// 季节卡片色背景、带季节分隔线的 `List` 或 `Form` 行。
  func designRow() -> some View {
    listRowBackground(MetasequoiaTheme.surface)
      .listRowSeparatorTint(MetasequoiaTheme.hair)
  }
}
