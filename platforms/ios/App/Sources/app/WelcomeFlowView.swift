import SwiftUI

/// The four-step onboarding from the design: add the keyboard, pick a scheme, meet the translation line under candidates, and sign in for sync. Full screen on a phone; on an iPad `isCard` lays it out for the 480pt modal card (see OnboardingModalCard).
struct WelcomeFlowView: View {
  var onFinish: (() -> Void)? = nil
  var isCard = false

  @Environment(\.dismiss) private var dismiss
  @Environment(\.colorScheme) private var colorScheme
  @State private var page = 0
  @State private var scheme = InputSchemePreference.scheme
  @State private var wubiProfile = WubiProfilePreference.profile
  @State private var showsGloss = InputHabitPreference.mirrored.glossEnabled
  @State private var glossSaveFailed = false
  @State private var choicesPending = OnboardingChoices.shared.hasPending
  @State private var resourcesReady: Bool?
  @State private var preparingResources = false
  @State private var signedIn = false
  @State private var showsLogin = false

  private static let pageCount = 2

  private struct Step {
    let symbol: String
    let kicker: String
    let title: String
    let body: String
  }

  private let steps = [
    Step(symbol: "keyboard.fill", kicker: "第一步 · 约 30 秒", title: "把 iBoard 加进键盘",
         body: "在系统设置里添加 iBoard 键盘；开启「允许完全访问」后即可启用按键音效、振动与剪贴板历史，输入全程离线。"),
    Step(symbol: "textformat", kicker: "第二步 · 随时可以改", title: "选一套输入方案",
         body: WelcomeFlowView.schemeStepBody),
  ]

  var body: some View {
    NavigationStack {
      GeometryReader { proxy in
        VStack(spacing: 0) {
          topBar
          ScrollView {
            content.frame(maxWidth: 560, alignment: .leading).frame(maxWidth: .infinity)
              .padding(.horizontal, isCard ? 28 : 24).padding(.top, 28).padding(.bottom, 16)
          }
          .scrollBounceBehavior(.basedOnSize)
          // 设计稿里手机页脚距屏幕边缘 34pt，home indicator 的安全区已经覆盖了其中大部分乃至全部。
          footer(bottomPadding: isCard ? 24 : max(0, 34 - proxy.safeAreaInsets.bottom))
        }
      }
      // 两种呈现方式都用季节页面色；iPad 卡片就是画在 480pt 模态框里的同一个页面。
      .designCanvasBackground()
      .toolbar(.hidden, for: .navigationBar)
      .simultaneousGesture(swipe)
      .accessibilityAction(named: "上一步") { if page > 0 { page -= 1 } }
    }
    .tint(MetasequoiaTheme.accent)
    .task {
      prepareResources()
    }
  }

  private var topBar: some View {
    HStack {
      Text("\(page + 1) / \(Self.pageCount)")
        .font(.footnote.monospacedDigit().weight(.semibold))
        .foregroundStyle(MetasequoiaTheme.sub)
        .accessibilityIdentifier("onboardingProgress")
      Spacer()
      Button("跳过") { finish() }
        .font(.subheadline.weight(.medium))
        .foregroundStyle(MetasequoiaTheme.accent)
        .frame(minHeight: 44)
        .accessibilityIdentifier("skipOnboardingButton")
    }
    .frame(minHeight: 44)
    .padding(.horizontal, isCard ? 28 : 24).padding(.top, isCard ? 20 : 12)
  }

  private var content: some View {
    let step = steps[page]
    // 图标、眉标、标题、正文和步骤区之间统一间隔 14pt，全部文本支持 Dynamic Type。
    return VStack(alignment: .leading, spacing: 14) {
      if page == 0 {
        // 图标与下方眉标、标题和卡片保持精确左对齐，不叠加额外外框缩进。
        Image("MSIMELogo")
          .resizable()
          .scaledToFit()
          .frame(width: 64, height: 64)
          .clipShape(RoundedRectangle(cornerRadius: 14.5, style: .continuous))
          .shadow(color: MetasequoiaTheme.accent.opacity(0.22), radius: 12, y: 5)
          .accessibilityHidden(true)
      } else {
        Image(systemName: step.symbol).font(.title.weight(.semibold)).foregroundStyle(MetasequoiaTheme.accent)
          .frame(width: 64, height: 64)
          .background(MetasequoiaTheme.accentSoft, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
          .accessibilityHidden(true)
      }
      Text(step.kicker).font(.footnote.weight(.semibold)).tracking(0.4).foregroundStyle(MetasequoiaTheme.accent)
      Text(step.title).font(.largeTitle.weight(.bold)).lineSpacing(2)
        .accessibilityAddTraits(.isHeader).accessibilityIdentifier("onboardingTitle")
      Text(step.body).font(.subheadline).lineSpacing(5).foregroundStyle(MetasequoiaTheme.sub)
        .fixedSize(horizontal: false, vertical: true)
      Group {
        switch page {
        case 0: keyboardStep
        default: schemeStep
        }
      }.padding(.top, 6)
      if choicesPending {
        Text("引导选择尚未保存，已保留；离开后也可在首页重试。")
          .font(.footnote).foregroundStyle(MetasequoiaTheme.danger)
          .accessibilityIdentifier("onboardingPendingChoices")
        Button("重试保存") { retryChoices() }
          .frame(minHeight: 44)
          .accessibilityIdentifier("retryOnboardingChoices")
      }
    }
    .id(page)
  }

  private var keyboardStep: some View {
    VStack(alignment: .leading, spacing: 12) {
      if resourcesReady == false {
        Text("运行资源准备失败，可以重试；系统键盘配置与资源准备是独立步骤。")
          .font(.footnote).foregroundStyle(MetasequoiaTheme.danger)
        Button("重试准备资源") { prepareResources() }.disabled(preparingResources)
          .frame(minHeight: 44)
          .accessibilityIdentifier("retryOnboardingResources")
      } else if preparingResources {
        ProgressView("正在准备运行资源")
          .font(.footnote)
      }
      card {
        VStack(alignment: .leading, spacing: 12) {
          instruction(1, "打开「设置 → 通用 → 键盘 → 键盘」，选择「添加新键盘」里的 iBoard")
          instruction(2, "点进 iBoard，打开「允许完全访问」以启用本机音效与振动")
          instruction(3, "在输入框长按地球键，切换到 iBoard")
        }
      }
      Button {
        guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
        UIApplication.shared.open(url)
      } label: {
        Text("打开系统设置").font(.headline).foregroundStyle(MetasequoiaTheme.accent)
          .frame(maxWidth: .infinity, minHeight: 48)
          .background(MetasequoiaTheme.accentSoft, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
          .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      .accessibilityIdentifier("openKeyboardSettingsButton")
      .accessibilityHint("打开 iBoard 的系统设置页面")
    }
  }

  private var schemeStep: some View {
    VStack(alignment: .leading, spacing: 10) {
      ForEach(Self.schemeChoices, id: \.scheme) { choice in
        let isSelected = scheme == choice.scheme
        Button { select(choice.scheme) } label: {
          HStack(spacing: 12) {
            schemeGeometryBadge(for: choice.scheme, selected: isSelected)
            VStack(alignment: .leading, spacing: 2) {
              Text(choice.title).font(.headline).foregroundStyle(.primary)
              Text(choice.scheme == .wubi ? WubiProfilePreference.Version(known: wubiProfile).onboardingDetail : choice.detail)
                .designSubtext()
                .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            radio(selected: isSelected)
          }
          .padding(.vertical, 14).padding(.horizontal, 16)
          .background(MetasequoiaTheme.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
          .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous)
            .strokeBorder(isSelected ? MetasequoiaTheme.accent : MetasequoiaTheme.cardStroke, lineWidth: isSelected ? 2 : 1))
          .contentShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("welcomeScheme_\(choice.scheme.rawValue)")
        .accessibilityValue(isSelected ? "已选择" : "未选择")
        .accessibilityAddTraits(isSelected ? [.isSelected] : [])
      }
    }
    .onAppear {
      let document = MetasequoiaInputSessionBridge.loadSharedPreferences()
      InputSchemePreference.mirror(document)
      if let document { WubiProfilePreference.mirror(document) }
      wubiProfile = WubiProfilePreference.profile
      scheme = OnboardingChoices.shared.scheme ?? InputSchemePreference.scheme
    }
  }

  /// 触感键帽几何徽章：直观区分 26 键、9 键与手写方案。
  private func schemeGeometryBadge(for scheme: ChineseInputScheme, selected: Bool) -> some View {
    let badgeText: String = {
      if scheme.isMandarinNineKey { return "3×3" }
      if scheme == .handwriting { return "手写" }
      return "26键"
    }()
    return Text(badgeText)
      .font(.caption.weight(.bold))
      .foregroundStyle(selected ? MetasequoiaTheme.accent : MetasequoiaTheme.sub)
      .frame(width: 48, height: 38)
      .background(selected ? MetasequoiaTheme.accentSoft : MetasequoiaTheme.keyWell,
                  in: RoundedRectangle(cornerRadius: 10, style: .continuous))
      .accessibilityHidden(true)
  }

  private var translationStep: some View {
    VStack(alignment: .leading, spacing: 12) {
      // 按键盘的画法画候选条：季节键盘面板上左对齐排列的候选项。
      HStack(alignment: .top, spacing: 4) {
        ForEach(Array(Self.glossSample.enumerated()), id: \.offset) { index, item in
          VStack(spacing: 0) {
            Text(item.0).font(.system(size: 19, weight: index == 0 ? .semibold : .regular))
              .foregroundStyle(index == 0 ? MetasequoiaTheme.accent : Color.primary)
            if showsGloss {
              Text(item.1).font(.system(size: 11)).foregroundStyle(Self.glossColor).lineLimit(1)
            }
          }
          .padding(.horizontal, 10)
          .fixedSize()
        }
        Spacer(minLength: 0)
      }
      .padding(.vertical, 12).padding(.horizontal, 10)
      .frame(maxWidth: .infinity, alignment: .leading)
      .background(Self.stripBackground, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
      .accessibilityElement(children: .combine)
      .accessibilityLabel(showsGloss ? "候选示例：候选 candidate，后选 choice，侯选 option，候 wait" : "候选示例：候选，后选，侯选，候")
      card {
        Toggle("显示译文", isOn: Binding(get: { showsGloss }, set: saveGloss))
          .font(.system(size: 17))
          .accessibilityIdentifier("welcomeGlossToggle")
      }
      if glossSaveFailed {
        Text(SettingsSaveFailure.message).font(.footnote).foregroundStyle(.red)
      }
      NavigationLink(destination: KeyboardTryoutView()) {
        Text("先试试键盘").font(.system(size: 15))
      }.padding(.top, 4).accessibilityIdentifier("welcomeTryoutLink")
    }
    .onAppear { showsGloss = OnboardingChoices.shared.gloss ?? InputHabitPreference.settings(in: MetasequoiaInputSessionBridge.loadSharedPreferences()).glossEnabled }
  }

  private var syncStep: some View {
    VStack(spacing: 10) {
      perk("book.fill", "词库和自造词")
      perk("paintpalette.fill", "皮肤与主题")
      perk("doc.on.clipboard.fill", "云剪贴板")
    }
  }

  private func footer(bottomPadding: CGFloat) -> some View {
    VStack(spacing: 14) {
      HStack(spacing: 6) {
        ForEach(0..<Self.pageCount, id: \.self) { index in
          RoundedRectangle(cornerRadius: 3)
            .fill(index == page ? MetasequoiaTheme.accent : MetasequoiaTheme.hair)
            .frame(width: index == page ? 20 : 6, height: 6)
        }
      }
      .accessibilityElement(children: .ignore)
      .accessibilityLabel("第 \(page + 1) 步，共 \(Self.pageCount) 步")
      if page < Self.pageCount - 1 {
        primaryButton("下一步", identifier: "nextOnboardingButton") { page += 1 }
      } else {
        primaryButton("开始使用", identifier: "finishOnboardingButton") { finish() }
      }
    }
    .frame(maxWidth: 560)
    .padding(.horizontal, isCard ? 28 : 24).padding(.top, 16).padding(.bottom, bottomPadding)
  }

  private func primaryButton(_ title: String, identifier: String, action: @escaping () -> Void) -> some View {
    Button(action: action) {
      Text(title).font(.headline).foregroundStyle(MetasequoiaTheme.onAccent)
        .frame(maxWidth: .infinity, minHeight: 50)
        .background(MetasequoiaTheme.accent, in: Capsule())
        .contentShape(Capsule())
    }
    .buttonStyle(.plain)
    .accessibilityIdentifier(identifier)
  }

  private func card<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
    content().padding(16).frame(maxWidth: .infinity, alignment: .leading)
      .background(MetasequoiaTheme.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
      .overlay {
        RoundedRectangle(cornerRadius: 16, style: .continuous)
          .strokeBorder(MetasequoiaTheme.cardStroke, lineWidth: 1)
      }
  }

  /// 设计稿的单选圆点：选中时是 6pt 强调色圆环包着白色（浅色）或黑色（深色）圆心，未选中时是次要色的 1.5pt 圆环。
  private func radio(selected: Bool) -> some View {
    ZStack {
      Circle().fill(selected ? (colorScheme == .dark ? Color.black : Color.white) : Color.clear)
      Circle().strokeBorder(selected ? MetasequoiaTheme.accent : MetasequoiaTheme.sub, lineWidth: selected ? 6 : 1.5)
    }
    .frame(width: 22, height: 22)
  }

  private func instruction(_ number: Int, _ text: String) -> some View {
    HStack(alignment: .top, spacing: 10) {
      Text("\(number)").font(.caption.weight(.semibold)).foregroundStyle(MetasequoiaTheme.accent)
        .frame(width: 22, height: 22).background(MetasequoiaTheme.accentSoft, in: Circle())
      Text(text).font(.subheadline).fixedSize(horizontal: false, vertical: true)
    }
    .accessibilityElement(children: .combine)
  }

  private func perk(_ symbol: String, _ title: String) -> some View {
    HStack(spacing: 12) {
      Image(systemName: symbol).font(.system(size: 18)).foregroundStyle(MetasequoiaTheme.accent)
        .frame(width: 32, height: 32)
        .background(MetasequoiaTheme.accentSoft, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
        .accessibilityHidden(true)
      Text(title).font(.system(size: 15))
      Spacer(minLength: 0)
    }
    .padding(.vertical, 12).padding(.horizontal, 14)
    .background(MetasequoiaTheme.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
  }

  private var swipe: some Gesture {
    DragGesture(minimumDistance: 20).onEnded { value in
      let dx = value.translation.width
      // 只有足够长且明显水平的滑动才算翻页，这样滚动较高的步骤时不会误翻页。
      guard abs(dx) >= 50, abs(dx) >= 1.5 * abs(value.translation.height) else { return }
      if dx < 0, page < Self.pageCount - 1 { page += 1 }
      else if dx > 0, page > 0 { page -= 1 }
    }
  }

  /// 只列本精简版提供的输入方案入口。
  private static let schemeChoices: [(scheme: ChineseInputScheme, title: String, detail: String)] = [
    (.quanpin, "全拼 26 键", "最常用，完整拼音与长词滑行"),
    (.nineKey, "全拼 9 键", "单手更顺手"),
    (.handwriting, "手写", "直接在面板书写汉字"),
  ].filter { $0.scheme.isOfferedByEdition }

  /// 展示当前提供的方案共用同一套引擎与词库。
  private static var schemeStepBody: String {
    if schemeChoices.count > 1 {
      return schemeChoices.map(\.title).joined(separator: "、") + "共用同一套词库与个人自造词。"
    }
    return "之后可以在设置里调整方案的细项。"
  }

  private static let glossSample = [("候选", "candidate"), ("后选", "choice"), ("侯选", "option"), ("候", "wait")]

  /// 示例候选条背后的季节键盘面板：浅色为 mix(accent 12%, page)，深色为 mix(accent 10%, #161716)；应用主题无法解析时用经典键盘背景。
  private static let stripBackground = Color(uiColor: UIColor { traits in
    let dark = traits.userInterfaceStyle == .dark
    guard let season = AppThemePalette.resolved(dark: dark) else {
      return MetasequoiaTheme.keyboardBackground.resolvedColor(with: traits)
    }
    return dark
      ? AppThemePalette.mix(season.accent, 10, UIColor(red: 22 / 255, green: 23 / 255, blue: 22 / 255, alpha: 1))
      : AppThemePalette.mix(season.accent, 12, season.background)
  })

  /// 键盘候选下方提示文字的颜色：#5A6B5D / #93A596。
  private static let glossColor = Color(uiColor: UIColor { traits in
    traits.userInterfaceStyle == .dark
      ? UIColor(red: 147 / 255, green: 165 / 255, blue: 150 / 255, alpha: 1)
      : UIColor(red: 90 / 255, green: 107 / 255, blue: 93 / 255, alpha: 1)
  })

  private func select(_ choice: ChineseInputScheme) {
    OnboardingChoices.shared.remember(choice)
    retryChoices()
    scheme = choice
  }

  /// The same setting as 词库 → 显示英文释义, written through the shared document the keyboard reloads.
  private func saveGloss(_ enabled: Bool) {
    OnboardingChoices.shared.remember(gloss: enabled)
    showsGloss = enabled
    retryChoices()
  }

  private func retryChoices() {
    choicesPending = !OnboardingChoices.shared.sync()
    glossSaveFailed = OnboardingChoices.shared.gloss != nil
  }

  private func prepareResources() {
    guard !preparingResources else { return }
    preparingResources = true
    Task { @MainActor in
      resourcesReady = await Task.detached(priority: .userInitiated) {
        MetasequoiaInputSessionBridge.prepareOnboardingResources()
      }.value
      preparingResources = false
      retryChoices()
    }
  }

  private func refreshSignIn() async {
    signedIn = (try? await SkinCommunityAPI.shared.signedIn()) ?? false
  }

  private func finish() {
    OnboardingChoices.shared.sync()
    if let onFinish { onFinish() } else { dismiss() }
  }
}

/// The iPad presentation of the onboarding: a 480pt card, at most 600pt or 94% of the height, over a 38% scrim that skips the flow when tapped.
struct OnboardingModalCard: View {
  let onFinish: () -> Void

  var body: some View {
    GeometryReader { proxy in
      ZStack {
        Color.black.opacity(0.38).ignoresSafeArea()
          .onTapGesture(perform: onFinish)
          .accessibilityHidden(true)
        WelcomeFlowView(onFinish: onFinish, isCard: true)
          .frame(width: min(480, proxy.size.width - 32), height: min(600, proxy.size.height * 0.94))
          .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
          .shadow(color: .black.opacity(0.4), radius: 40, y: 30)
          // The tabs behind are hidden from accessibility while the card is up (FirstRunContainer), so VoiceOver stays in the card; the escape gesture closes it the way a tap on the scrim does.
          .accessibilityElement(children: .contain)
          .accessibilityAddTraits(.isModal)
          .accessibilityAction(.escape, onFinish)
      }
      .frame(width: proxy.size.width, height: proxy.size.height)
    }
  }
}
