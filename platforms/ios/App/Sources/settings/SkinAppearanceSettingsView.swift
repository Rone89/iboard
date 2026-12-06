import SwiftUI

/// 键盘外观与候选颜色：遵循 Apple Dark Mode HIG，宿主设置应用始终自动跟随 iOS 系统深浅外观，本页仅提供键盘本体及功能面板的深浅外观选项与自定义候选栏颜色。
struct SkinAppearanceSettingsView: View {
  @Environment(\.horizontalSizeClass) private var sizeClass
  @State private var themes: [String: String] = [:]
  @State private var themeSaveFailed = false

  var body: some View {
    Form {
      appearanceSection.designRow()
      CustomThemeCandidateSection().designRow()
    }
    .designPage()
    .navigationTitle("键盘外观与候选颜色")
    .navigationBarTitleDisplayMode(.inline)
    .reloadOnAppearAndActive(reloadThemes)
  }

  private var appearanceSection: some View {
    Section {
      Picker("键盘外观", selection: theme(KeyboardAppearancePreference.keyboardKey)) {
        ForEach(KeyboardAppearancePreference.options, id: \.id) { Text($0.title).tag($0.id) }
      }.accessibilityIdentifier("keyboardTheme")
      if sizeClass == .regular {
        panelPickers
      } else {
        DisclosureGroup("面板明暗") { panelPickers }.accessibilityIdentifier("keyboardPanelThemes")
      }
    } header: {
      DesignSectionHeader(
        subject: "键盘外观",
        info: "键盘选「跟随系统」时自动与当前 App 外观一致；也可在此单独固定键盘浅色或深色。面板选「跟随键盘」时与键盘一致，下次打开 iBoard 键盘时生效。"
      ) { SettingsGroupHeader(title: "键盘外观") }
    } footer: {
      if themeSaveFailed {
        Text(SettingsSaveFailure.message)
      } else {
        Text("应用设置界面自动跟随 iOS 系统深浅外观。")
      }
    }
  }

  private var panelPickers: some View {
    ForEach(KeyboardAppearancePreference.panels, id: \.key) { panel in
      Picker(panel.title, selection: theme(panel.key)) {
        ForEach(KeyboardAppearancePreference.panelOptions, id: \.id) { Text($0.title).tag($0.id) }
      }.accessibilityIdentifier(panel.key)
    }
  }

  private func theme(_ key: String, fallback: String = "follow") -> Binding<String> {
    let state = Binding(get: { themes[key] ?? fallback }, set: { themes[key] = $0 })
    return SharedPreferenceBinding.topLevel(key, state: state) { saved in
      themeSaveFailed = !saved
      if !saved { reloadThemes() }
    }
  }

  private func reloadThemes() {
    guard let preferences = MetasequoiaInputSessionBridge.loadSharedPreferences() else { return }
    let keys = [KeyboardAppearancePreference.keyboardKey] + KeyboardAppearancePreference.panels.map(\.key)
    themes = keys.reduce(into: [:]) { themes, key in themes[key] = preferences[key] as? String ?? "follow" }
  }
}
