import SwiftUI
import UIKit

/// 宿主 app 里的每个开关都使用 `MetasequoiaTheme.switchOn`，也就是季节强调色，让开关、按钮、链接和选中态共用一种颜色。这个名字早于季节配色，那时开关还是 iOS 系统绿；保留它是因为 app 根视图按名字应用它。在每个根视图应用一次，推入的页面和弹窗都会继承。
struct GreenSwitchToggleStyle: ToggleStyle {
  func makeBody(configuration: Configuration) -> some View {
    Toggle(configuration).toggleStyle(.switch).tint(MetasequoiaTheme.switchOn)
  }
}

/// The settings pages the 设置 tab opens, in the order and grouping of the mobile design. Phone and iPad read the same list, so a page added here shows up on both.
enum SettingsPage: String, CaseIterable, Identifiable {
  case skin, candidate, toolbar, input, ai, phrases, dictionary, plugins, layout, voice, handwriting, developer, about

  var id: Self { self }

  /// 根页面的各分组：仅保留核心输入、皮肤、词库、开发者与关于入口，移除插件、语音与手写。
  static let groups: [[SettingsPage]] = [
    [.skin, .layout],
    [.input, .ai, .dictionary],
    [.developer, .about],
  ]

  /// 与 `groups` 对应的分组标题，用于原生分组列表传达清晰的信息层级。
  static let groupTitles: [String] = [
    "外观与手感",
    "输入与词库",
    "系统",
  ]

  var title: String {
    switch self {
    case .skin: return "皮肤"
    case .candidate: return "候选栏"
    case .toolbar: return "键盘工具栏"
    case .input: return "输入"
    case .ai: return "表达"
    case .phrases: return "常用语"
    case .dictionary: return "词库"
    case .plugins: return "插件"
    case .layout: return "键盘"
    case .voice: return "语音输入"
    case .handwriting: return "手写输入"
    case .developer: return "开发者选项"
    case .about: return "关于"
    }
  }

  var symbol: String {
    switch self {
    case .skin: return "paintpalette.fill"
    case .candidate: return "list.bullet.rectangle.fill"
    case .toolbar: return "menubar.rectangle"
    case .input: return "character.textbox"
    case .ai: return "character.bubble.fill"
    case .phrases: return "text.bubble.fill"
    case .dictionary: return "book.closed.fill"
    case .plugins: return "puzzlepiece.extension.fill"
    case .layout: return "keyboard.fill"
    case .voice: return "mic.fill"
    case .handwriting: return "pencil"
    case .developer: return "wrench.and.screwdriver.fill"
    case .about: return "info.circle.fill"
    }
  }

  /// 除标题外搜索还会匹配的词，这样搜某个设置项就能找到包含它的页面。
  var keywords: [String] {
    switch self {
    case .skin: return ["主题", "配色", "外观", "原生"]
    case .candidate: return ["候选", "字号", "候选栏大小", "候选混输", "中英混输", "首页英文候选数", "动效", "候选动效", "首位候选标识", "选中效果", "下划线", "绞绳", "圆角底色", "描边", "隔断"]
    case .toolbar: return ["工具栏", "按钮"]
    case .input: return ["方案", "拼音", "九键", "模糊音", "简繁", "剪贴板"]
    case .ai: return ["标点", "联想", "整句联想", "语法", "语法模型", "万象", "八股文", "英文", "空格", "中英文自动空格", "盘古空格"]
    case .phrases: return ["短语", "快捷回复"]
    case .dictionary: return ["词库", "自造词", "学习", "语法", "语法模型", "万象", "八股文"]
    case .plugins: return []
    case .layout: return ["键盘", "高度", "键盘调整", "底部高度", "键盘宽度", "间距", "按键布局", "数字行", "长空格", "表情键", "中/英键放在空格左边", NineKeySidebar.letterTitle, NineKeySidebar.digitTitle, "按键音", "音效", "音效包", "旋律", "按键预览", "按键动效", "按压动效", "动效", "果冻", "玻璃微光", "邻键微推", "振动", "触控", "命中容差", "触点学习", "手势", "滑行", "中英混合滑行", "光标灵敏度", "下滑收起"]
    case .voice: return []
    case .handwriting: return []
    case .developer: return ["日志", "诊断", "重置", "九键滑行轨迹", "轨迹", "滑行起滑", "起滑曲线", "A/B"]
    case .about: return ["版本", "许可", "开源", "应用主题", "图标"]
    }
  }

  /// 手机上的各行沿用旧卡片面板的标识符，UI 测试和其他按 id 查找页面的地方仍能找到它。
  var linkIdentifier: String {
    switch self {
    case .skin: return "skinSettingsLink"
    case .candidate: return "candidateOptionsSettingsLink"
    case .toolbar: return "keyboardToolbarSettingsLink"
    case .input: return "inputSettingsLink"
    case .ai: return "expressionSettingsLink"
    case .phrases: return "commonPhrasesSettingsLink"
    case .dictionary: return "dictionarySettingsLink"
    case .plugins: return "pluginsSettingsLink"
    case .layout: return "keyboardLayoutLink"
    case .voice: return "voiceSettingsLink"
    case .handwriting: return "handwritingSettingsLink"
    case .developer: return "developerOptionsLink"
    case .about: return "aboutSettingsLink"
    }
  }

  /// 搜索 `query` 时这一页结果要带给页面的目标：查询命中页面标题时为 nil，否则是第一个命中的关键词（`SettingsSearchAnchor.target`）。
  func searchAnchor(for query: String) -> String? {
    SettingsSearchAnchor.target(title: title, keywords: keywords, query: query)
  }

  /// 这一页的视图。
  @ViewBuilder func destination(searchAnchor: String? = nil) -> some View {
    switch self {
    case .skin: SkinSettingsView()
    case .candidate: CandidateOptionsSettingsView()
    case .toolbar: KeyboardToolbarSettingsView()
    case .input: InputSettingsView()
    case .ai: ExpressionSettingsView()
    case .phrases: CommonPhrasesSettingsView()
    case .dictionary: DictionarySettingsView()
    case .plugins: EmptyView()
    case .layout: KeyboardLayoutSettingsView()
    case .voice: EmptyView()
    case .handwriting: HandwritingSettingsView()
    case .developer: DeveloperOptionsView()
    case .about: AboutView()
    }
  }

  /// 某个查询要显示的分组：查询为空时显示全部分组，否则每个标题或关键词包含它的页面各占一组；已精简移除的 `.voice` 与 `.plugins` 不参与展示与搜索。
  static func matching(_ query: String) -> [[SettingsPage]] {
    let query = query.trimmingCharacters(in: .whitespaces)
    guard !query.isEmpty else { return groups }
    let rootPages = Array(groups.joined())
    let ordered = (rootPages + allCases.filter { !rootPages.contains($0) })
      .filter { $0 != .voice && $0 != .plugins }
    let found = ordered.filter { page in
      page.title.localizedCaseInsensitiveContains(query) || page.keywords.contains { $0.localizedCaseInsensitiveContains(query) }
    }
    return found.isEmpty ? [] : [found]
  }
}

/// 设置行标签：克制的键帽图标井（Keycap Icon Well）、支持动态字体的 `.body` 标题与行尾当前值；辅助特大字号（AX1+）自动切换垂直堆叠。
struct SettingsNavLabel: View {
  let title: String
  let symbol: String
  var value: String? = nil
  var iconColor: Color = .primary
  @ScaledMetric(relativeTo: .body) private var iconBoxSize: CGFloat = 30
  @Environment(\.dynamicTypeSize) private var dynamicTypeSize

  var body: some View {
    HStack(spacing: 12) {
      Image(systemName: symbol)
        .font(.subheadline.weight(.medium))
        .foregroundStyle(iconColor)
        .frame(width: iconBoxSize, height: iconBoxSize)
        .background(MetasequoiaTheme.keyWell, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .accessibilityHidden(true)
      if dynamicTypeSize.isAccessibilitySize {
        VStack(alignment: .leading, spacing: 2) {
          Text(title).font(.body).foregroundStyle(.primary)
          if let value {
            Text(value).font(.callout).foregroundStyle(MetasequoiaTheme.sub)
          }
        }
      } else {
        Text(title).font(.body).foregroundStyle(.primary)
        Spacer(minLength: 8)
        if let value {
          Text(value).font(.callout).foregroundStyle(MetasequoiaTheme.sub).lineLimit(1)
        }
      }
    }
    .contentShape(Rectangle())
  }
}

/// 手机上 设置 分组卡片中的一行：键帽图标井、动态标题、当前值与箭头。
struct SettingsCardRow: View {
  let page: SettingsPage
  let value: String?
  let isLast: Bool
  /// 所在标签页的导航状态（见 `SettingsView`）。状态保存在视图树之外，应用主题变化重建时页面可恢复。
  @Binding var selection: SettingsPage?
  @Environment(\.displayScale) private var displayScale
  @ScaledMetric(relativeTo: .body) private var iconBoxSize: CGFloat = 30
  @Environment(\.dynamicTypeSize) private var dynamicTypeSize

  var body: some View {
    Button { selection = page } label: {
      HStack(spacing: 12) {
        Image(systemName: page.symbol)
          .font(.subheadline.weight(.medium))
          .foregroundStyle(.primary)
          .frame(width: iconBoxSize, height: iconBoxSize)
          .background(MetasequoiaTheme.keyWell, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
          .accessibilityHidden(true)
        HStack(spacing: 8) {
          if dynamicTypeSize.isAccessibilitySize {
            VStack(alignment: .leading, spacing: 2) {
              Text(page.title).font(.body).foregroundStyle(.primary)
              if let value {
                Text(value).font(.callout).foregroundStyle(MetasequoiaTheme.sub)
              }
            }
            Spacer(minLength: 8)
          } else {
            Text(page.title).font(.body).foregroundStyle(.primary)
            Spacer(minLength: 8)
            if let value {
              Text(value).font(.callout).foregroundStyle(MetasequoiaTheme.sub).lineLimit(1)
            }
          }
          DesignChevron().padding(.trailing, 2)
        }
        .padding(.vertical, 8)
        .frame(minHeight: 52)
        .overlay(alignment: .bottom) {
          if !isLast {
            Rectangle().fill(MetasequoiaTheme.hair).frame(height: 1 / displayScale).accessibilityHidden(true)
          }
        }
      }
      .padding(.horizontal, 16)
    }
    .buttonStyle(PressFillButtonStyle())
    .accessibilityIdentifier(page.linkIdentifier)
    .accessibilityValue(value ?? "")
  }
}

/// 搜索框兼容封装（保留供历史引用调用；首页与侧栏已迁移至原生 `.searchable`）。
struct SettingsSearchPill: View {
  @Binding var query: String

  init(query: Binding<String>) {
    _query = query
  }

  var body: some View {
    HStack(spacing: 8) {
      Image(systemName: "magnifyingglass").font(.callout).foregroundStyle(MetasequoiaTheme.sub)
        .accessibilityHidden(true)
      TextField("搜索", text: $query, prompt: Text("搜索").foregroundStyle(MetasequoiaTheme.sub))
        .font(.body)
        .textInputAutocapitalization(.never)
        .autocorrectionDisabled()
        .submitLabel(.search)
        .accessibilityIdentifier("settingsSearchField")
        .accessibilityAddTraits(.isSearchField)
      if !query.isEmpty {
        Button { query = "" } label: {
          Image(systemName: "xmark.circle.fill").font(.callout).foregroundStyle(MetasequoiaTheme.sub)
            .frame(minWidth: 44, minHeight: 44)
        }
        .padding(-10)
        .buttonStyle(.plain)
        .accessibilityLabel("清除搜索")
      }
    }
    .designSearchFieldBackground()
  }
}

/// 侧栏与兼容调用使用的状态卡：提供紧凑的「立即试用键盘」入口与可折叠的系统键盘启用指引，取代旧版重复 Logo 与永久展开的免责墙。
struct KeyboardStatusCard: View {
  let scheme: ChineseInputScheme
  let tryout: () -> Void

  init(scheme: ChineseInputScheme, tryout: @escaping () -> Void) {
    self.scheme = scheme
    self.tryout = tryout
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      VStack(alignment: .leading, spacing: 10) {
        HStack(spacing: 8) {
          Text(scheme.shortLabel)
            .font(.headline)
            .foregroundStyle(.primary)
            .accessibilityIdentifier("keyboardStatusScheme")
          Spacer(minLength: 8)
          OfflineStatusBadge()
        }
        Button(action: tryout) {
          HStack(spacing: 6) {
            Image(systemName: "keyboard").font(.subheadline.weight(.semibold)).accessibilityHidden(true)
            Text("立即试用键盘").font(.subheadline.weight(.semibold))
          }
          .foregroundStyle(MetasequoiaTheme.onAccent)
          .frame(maxWidth: .infinity, minHeight: 44)
          .background(MetasequoiaTheme.accent, in: Capsule())
          .contentShape(Capsule())
        }
        .buttonStyle(DimOnPressButtonStyle())
        .accessibilityIdentifier("keyboardTryoutLink")
      }
      .padding(14)
      .background(MetasequoiaTheme.surface, in: RoundedRectangle(cornerRadius: MetasequoiaTheme.cardRadius, style: .continuous))
      .overlay {
        RoundedRectangle(cornerRadius: MetasequoiaTheme.cardRadius, style: .continuous)
          .strokeBorder(MetasequoiaTheme.cardStroke, lineWidth: 1)
      }

      KeyboardSetupGuideCard()
    }
  }
}

/// 填充胶囊按钮按下时淡到 70%，与设计稿的按钮一致。
private struct DimOnPressButtonStyle: ButtonStyle {
  func makeBody(configuration: Configuration) -> some View {
    configuration.label.opacity(configuration.isPressed ? 0.7 : 1)
  }
}
