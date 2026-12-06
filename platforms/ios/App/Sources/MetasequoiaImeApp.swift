import SwiftUI

@main
struct MetasequoiaImeApp: App {
  @StateObject private var onboardingNavigation = AppNavigation()
  @StateObject private var tabNavigation = AppNavigation()
  @StateObject private var router = SettingsRouter()
  @Environment(\.scenePhase) private var scenePhase
  /// 这里只记录用户是否离开过首次引导，不代表系统键盘已经配置完成。
  @AppStorage(OnboardingState.hasSeenKey) private var hasSeenOnboarding = false
  /// 作为内容的 key，使季节或所选应用主题变化时所有动态颜色都重新解析。
  @State private var paletteVersion = AppThemePalette.version

  init() {
    CrashDiagnostics.shared.start()
    #if DEBUG
    let arguments = ProcessInfo.processInfo.arguments
    if arguments.contains("--reset-onboarding-for-ui-tests") {
      UserDefaults.standard.removeObject(forKey: OnboardingState.hasSeenKey)
      UserDefaults.standard.removeObject(forKey: OnboardingState.legacyCompletedKey)
    }
    if arguments.contains("--reset-onboarding-for-ui-tests") || arguments.contains("--reset-input-schemes-for-ui-tests") {
      UserDefaults(suiteName: InputSchemePreference.appGroupIdentifier)?
        .removeObject(forKey: InputSchemePreference.enabledSchemesKey)
      _ = MetasequoiaInputSessionBridge.updateSharedPreferences { $0.removeValue(forKey: "touch_keyboard_schemes") }
    }
    if arguments.contains("--reset-custom-skins-for-ui-tests") {
      CustomSkinLibrary.removeAll()
    }
    #endif
    OnboardingState.migrateLegacyValue()
    _hasSeenOnboarding = AppStorage(wrappedValue: false, OnboardingState.hasSeenKey)
    Self.applyChrome()
  }

  var body: some Scene {
    WindowGroup {
      #if DEBUG && targetEnvironment(simulator)
      if ProcessInfo.processInfo.arguments.contains("-launchScreenPreview") {
        LaunchScreenPreview().ignoresSafeArea()
      } else {
        applicationContent
      }
      #else
      applicationContent
      #endif
    }
    .onChange(of: scenePhase) { _, phase in
      guard phase == .active else { return }
      OnboardingChoices.shared.sync()
      AppThemePalette.refresh()
      applyAppearance()
    }
  }

  private func applyAppearance() {
    // 遵循 Apple Dark Mode HIG：宿主 App 始终自动跟随系统深浅外观，仅同步品牌强调色；键盘本体外观由皮肤页单独控制。
    for case let scene as UIWindowScene in UIApplication.shared.connectedScenes {
      for window in scene.windows {
        window.overrideUserInterfaceStyle = .unspecified
        window.tintColor = MetasequoiaTheme.accentUIColor
      }
    }
  }

  private static func applyChrome() {
    guard #unavailable(iOS 26) else { return }
    let titleAttributes: [NSAttributedString.Key: Any] = [
      .font: UIFont.systemFont(ofSize: 17, weight: .semibold),
      .foregroundColor: UIColor.label,
    ]
    let bar = UINavigationBarAppearance()
    bar.configureWithDefaultBackground()
    bar.backgroundEffect = UIBlurEffect(style: .systemThinMaterial)
    bar.backgroundColor = UIColor { MetasequoiaTheme.canvasUIColor.resolvedColor(with: $0).withAlphaComponent(0.82) }
    bar.shadowColor = MetasequoiaTheme.hairUIColor
    bar.titleTextAttributes = titleAttributes
    let edge = UINavigationBarAppearance()
    edge.configureWithTransparentBackground()
    edge.titleTextAttributes = titleAttributes
    let navigationBar = UINavigationBar.appearance()
    navigationBar.standardAppearance = bar
    navigationBar.compactAppearance = bar
    navigationBar.scrollEdgeAppearance = edge
    navigationBar.compactScrollEdgeAppearance = edge
  }

  private var applicationContent: some View {
    FirstRunContainer(hasSeenOnboarding: $hasSeenOnboarding, navigation: tabNavigation, router: router)
      .environmentObject(onboardingNavigation)
      .toggleStyle(GreenSwitchToggleStyle())
      .id(paletteVersion)
      .overlay(alignment: .bottom) { ToastOverlay() }
      .onAppear(perform: applyAppearance)
      .onReceive(NotificationCenter.default.publisher(for: AppAppearancePreference.didChange)) { _ in applyAppearance() }
      .onReceive(NotificationCenter.default.publisher(for: AppThemePalette.didChange)) { _ in
        Self.applyChrome()
        applyAppearance()
        paletteVersion = AppThemePalette.version
      }
  }
}

private enum OnboardingState {
  static let hasSeenKey = "hasSeenOnboarding"
  static let legacyCompletedKey = "hasCompletedOnboarding"

  static func migrateLegacyValue() {
    let defaults = UserDefaults.standard
    guard defaults.object(forKey: hasSeenKey) == nil,
          defaults.object(forKey: legacyCompletedKey) != nil else { return }
    defaults.set(defaults.bool(forKey: legacyCompletedKey), forKey: hasSeenKey)
  }
}

private struct FirstRunContainer: View {
  @Binding var hasSeenOnboarding: Bool
  let navigation: AppNavigation
  let router: SettingsRouter
  @Environment(\.horizontalSizeClass) private var widthClass

  /// 按 `horizontalSizeClass` 判断宽屏（覆盖 iPad 与 iPhone Duo 展开内屏），不硬编码设备类型。
  private var isRegularWidth: Bool { widthClass == .regular }

  var body: some View {
    // 移除人为 2.8 秒开屏动画延迟，启动后直接进入首次引导或主页。
    if hasSeenOnboarding || isRegularWidth {
      MainRootView(navigation: navigation, router: router)
        .accessibilityHidden(!hasSeenOnboarding)
        .overlay {
          if !hasSeenOnboarding { OnboardingModalCard { hasSeenOnboarding = true } }
        }
    } else {
      WelcomeFlowView(onFinish: { hasSeenOnboarding = true })
    }
  }
}

/// 单根设置容器：移除原社区、统计、账号底栏标签页，直接进入纯净本地设置界面；宽屏（iPad 与 iPhone Duo 内屏）自动切入分栏。
private struct MainRootView: View {
  @ObservedObject var navigation: AppNavigation
  @ObservedObject var router: SettingsRouter
  @Environment(\.horizontalSizeClass) private var widthClass

  var body: some View {
    rootContent
      .environmentObject(navigation)
      .environmentObject(router)
      .tint(MetasequoiaTheme.accent)
      .onOpenURL { url in
        guard url.scheme == MSIMEAppEdition.urlScheme else { return }
        if SettingsRouter.settingsPage(in: url) != nil || url.host == "about" {
          navigation.settingsRoot = UUID()
          navigation.settingsChat = false
        }
        _ = router.handle(url)
      }
  }

  @ViewBuilder private var rootContent: some View {
    if widthClass == .regular {
      TabletSettingsView().id(navigation.settingsRoot).id(navigation.settingsReselection)
    } else {
      NavigationStack {
        SettingsView()
          .navigationDestination(isPresented: $navigation.settingsChat) {
            KeyboardSandboxView(focusRequest: navigation.chatFocusRequest)
          }
      }
    }
  }
}

#if DEBUG && targetEnvironment(simulator)
private struct LaunchScreenPreview: UIViewControllerRepresentable {
  func makeUIViewController(context: Context) -> UIViewController {
    UIStoryboard(name: "LaunchScreen", bundle: .main).instantiateInitialViewController()!
  }
  func updateUIViewController(_ controller: UIViewController, context: Context) {}
}
#endif
