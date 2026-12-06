import SwiftUI
import UIKit

/// 顶部「全程离线」状态徽章：强调本机推理与零云端上传属性，对比度符合 WCAG AA/AAA。
/// 放进 iOS 26/27 原生导航栏 `ToolbarItem` 时，传入 `inToolbar: true` 复用系统液态玻璃底座，避免出现「胶囊套胶囊」。
struct OfflineStatusBadge: View {
  var inToolbar = false

  var body: some View {
    HStack(spacing: 5) {
      Circle()
        .fill(MetasequoiaTheme.signal)
        .frame(width: 6, height: 6)
        .accessibilityHidden(true)
      Text("全程离线")
        .font(.caption2.weight(.semibold))
        .foregroundStyle(MetasequoiaTheme.signal)
    }
    .padding(.horizontal, inToolbar ? 4 : 9)
    .padding(.vertical, inToolbar ? 2 : 4)
    .background {
      if !inToolbar {
        Capsule().fill(MetasequoiaTheme.signalSoft)
      }
    }
    .accessibilityElement(children: .combine)
    .accessibilityLabel("本地离线运行")
  }
}

/// 首页标志性组件「实时键帽舞台」：实时渲染用户当前激活皮肤与键面布局，支持 26 键 / 9 键快速切换预览，并以单枚高对比蓝玻主按钮直达离线试验台。
struct LiveKeycapStageCard: View {
  let scheme: ChineseInputScheme
  let skin: KeyboardTheme
  let skinName: String
  let tryout: () -> Void

  @Environment(\.colorScheme) private var colorScheme
  @Environment(\.colorSchemeContrast) private var contrast
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @State private var previewNineKey: Bool
  @State private var choicesPending = OnboardingChoices.shared.hasPending
  @State private var resourcesReady: Bool?
  @State private var preparingResources = false

  init(scheme: ChineseInputScheme, skin: KeyboardTheme, skinName: String, tryout: @escaping () -> Void) {
    self.scheme = scheme
    self.skin = skin
    self.skinName = skinName
    self.tryout = tryout
    _previewNineKey = State(initialValue: scheme.isMandarinNineKey)
  }

  private var stageGradient: LinearGradient {
    if colorScheme == .dark {
      return LinearGradient(
        colors: [
          Color(red: 16 / 255, green: 32 / 255, blue: 54 / 255),
          Color(red: 22 / 255, green: 28 / 255, blue: 38 / 255),
          Color(red: 28 / 255, green: 30 / 255, blue: 36 / 255),
        ],
        startPoint: .topLeading,
        endPoint: .bottomTrailing
      )
    }
    return LinearGradient(
      colors: [
        Color(red: 221 / 255, green: 232 / 255, blue: 247 / 255),
        Color(red: 237 / 255, green: 242 / 255, blue: 250 / 255),
        Color(red: 228 / 255, green: 233 / 255, blue: 242 / 255),
      ],
      startPoint: .topLeading,
      endPoint: .bottomTrailing
    )
  }

  private var borderColor: Color {
    if contrast == .increased { return MetasequoiaTheme.cardStroke }
    return colorScheme == .dark
      ? MetasequoiaTheme.accent.opacity(0.22)
      : MetasequoiaTheme.accent.opacity(0.14)
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      headerRow
      KeyboardSkinPreview(
        skin: skin,
        nineKey: previewNineKey,
        topStrip: .candidates,
        letterHints: true
      )
      .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
      .overlay {
        RoundedRectangle(cornerRadius: 12, style: .continuous)
          .strokeBorder(MetasequoiaTheme.hair, lineWidth: 0.5)
      }
      .animation(reduceMotion ? nil : .spring(response: 0.30, dampingFraction: 0.84), value: previewNineKey)

      tryoutButton

      if resourcesReady == false {
        Button("运行资源准备失败，点击重试") { prepareResources() }
          .font(.footnote.weight(.semibold))
          .foregroundStyle(MetasequoiaTheme.danger)
          .frame(minHeight: 44, alignment: .leading)
          .disabled(preparingResources)
          .accessibilityIdentifier("retryOnboardingResources")
      } else if preparingResources {
        ProgressView("正在准备本地运行资源")
          .font(.footnote)
          .foregroundStyle(MetasequoiaTheme.sub)
      }
      if choicesPending {
        Button("引导选择尚未保存，点击重试") {
          choicesPending = !OnboardingChoices.shared.sync()
        }
        .font(.footnote.weight(.semibold))
        .foregroundStyle(MetasequoiaTheme.accent)
        .frame(minHeight: 44, alignment: .leading)
        .accessibilityIdentifier("retryPendingOnboardingChoices")
      }
    }
    .padding(14)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(stageGradient, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
    .overlay {
      RoundedRectangle(cornerRadius: 20, style: .continuous)
        .strokeBorder(borderColor, lineWidth: 1)
    }
    .onChange(of: scheme) { _, next in
      previewNineKey = next.isMandarinNineKey
    }
    .reloadOnAppearAndActive { prepareResources() }
  }

  private var headerRow: some View {
    HStack(spacing: 8) {
      VStack(alignment: .leading, spacing: 2) {
        Text(scheme.shortLabel)
          .font(.subheadline.weight(.semibold))
          .foregroundStyle(.primary)
          .accessibilityIdentifier("keyboardStatusScheme")
        Text("\(skinName) · 实时键帽预览")
          .font(.caption)
          .foregroundStyle(MetasequoiaTheme.sub)
      }
      Spacer(minLength: 8)
      layoutSwitchPill
    }
  }

  private var layoutSwitchPill: some View {
    HStack(spacing: 2) {
      layoutChoiceButton(title: "26 键", selected: !previewNineKey) { previewNineKey = false }
      layoutChoiceButton(title: "9 键", selected: previewNineKey) { previewNineKey = true }
    }
    .padding(2)
    .background(
      colorScheme == .dark ? Color.black.opacity(0.32) : Color.white.opacity(0.72),
      in: Capsule()
    )
    .overlay { Capsule().strokeBorder(MetasequoiaTheme.hair, lineWidth: 0.5) }
  }

  private func layoutChoiceButton(title: String, selected: Bool, action: @escaping () -> Void) -> some View {
    Button {
      if reduceMotion {
        action()
      } else {
        withAnimation(.spring(response: 0.30, dampingFraction: 0.84)) { action() }
      }
    } label: {
      Text(title)
        .font(.caption.weight(.semibold))
        .foregroundStyle(selected ? MetasequoiaTheme.accent : MetasequoiaTheme.sub)
        .padding(.horizontal, 10)
        .frame(minHeight: 28)
        .background(selected ? MetasequoiaTheme.surface : Color.clear, in: Capsule())
        .contentShape(Capsule())
    }
    .buttonStyle(.plain)
    .accessibilityAddTraits(selected ? .isSelected : [])
  }

  private var tryoutButton: some View {
    Button(action: tryout) {
      HStack(spacing: 6) {
        Image(systemName: "keyboard")
          .font(.subheadline.weight(.semibold))
          .accessibilityHidden(true)
        Text("立即试用键盘")
          .font(.headline)
      }
      .foregroundStyle(MetasequoiaTheme.onAccent)
      .frame(maxWidth: .infinity, minHeight: 46)
      .background(MetasequoiaTheme.accent, in: Capsule())
      .contentShape(Capsule())
    }
    .buttonStyle(StagePressButtonStyle())
    .accessibilityIdentifier("keyboardTryoutLink")
  }

  private func prepareResources() {
    guard !preparingResources else { return }
    preparingResources = true
    Task { @MainActor in
      resourcesReady = await Task.detached(priority: .userInitiated) {
        MetasequoiaInputSessionBridge.prepareOnboardingResources()
      }.value
      preparingResources = false
      choicesPending = !OnboardingChoices.shared.sync()
    }
  }
}

/// 可折叠的系统键盘两步启用指引：完成系统配置后可收起，不再每次打开 App 永久占据半屏。
struct KeyboardSetupGuideCard: View {
  @AppStorage("hasCollapsedKeyboardSetupGuide") private var collapsed = false
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      Button {
        if reduceMotion {
          collapsed.toggle()
        } else {
          withAnimation(.easeInOut(duration: 0.22)) { collapsed.toggle() }
        }
      } label: {
        HStack(spacing: 10) {
          Image(systemName: collapsed ? "checkmark.circle.fill" : "checklist")
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(MetasequoiaTheme.accent)
            .frame(width: 28, height: 28)
            .background(MetasequoiaTheme.accentSoft, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .accessibilityHidden(true)
          Text("系统键盘启用指引（2 步）")
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(.primary)
          Spacer(minLength: 8)
          Text(collapsed ? "展开" : "收起")
            .font(.footnote.weight(.semibold))
            .foregroundStyle(MetasequoiaTheme.accent)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, minHeight: 48, alignment: .leading)
        .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      .accessibilityIdentifier("keyboardSetupGuideToggle")

      if !collapsed {
        DesignDivider(leading: 14)
        VStack(alignment: .leading, spacing: 10) {
          Text("在 iOS 系统设置中添加 iBoard；「允许完全访问」仅用于本机按键音效、振动与剪贴板历史，输入全程离线。")
            .designSubtext()
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier("keyboardStatusManualCheckNotice")
          stepRow(
            number: 1,
            title: "添加到键盘列表",
            identifier: "openKeyboardSettingsButton",
            hint: "设置 → 通用 → 键盘 → 键盘 → 添加新键盘"
          )
          stepRow(
            number: 2,
            title: "允许完全访问",
            identifier: "openFullAccessSettingsButton",
            hint: "按键音效、振动与剪贴板历史需要它，全程离线运行"
          )
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
      }
    }
    .background(MetasequoiaTheme.surface, in: RoundedRectangle(cornerRadius: MetasequoiaTheme.cardRadius, style: .continuous))
    .overlay {
      RoundedRectangle(cornerRadius: MetasequoiaTheme.cardRadius, style: .continuous)
        .strokeBorder(MetasequoiaTheme.cardStroke, lineWidth: 1)
    }
  }

  private func stepRow(number: Int, title: String, identifier: String, hint: String) -> some View {
    HStack(spacing: 10) {
      Text("\(number)")
        .font(.caption.weight(.semibold))
        .foregroundStyle(MetasequoiaTheme.accent)
        .frame(width: 22, height: 22)
        .background(MetasequoiaTheme.accentSoft, in: Circle())
        .accessibilityHidden(true)
      Text(title)
        .font(.subheadline)
        .foregroundStyle(.primary)
        .accessibilityHidden(true)
      Spacer(minLength: 8)
      Button {
        guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
        UIApplication.shared.open(url)
      } label: {
        Text("前往设置")
          .font(.footnote.weight(.semibold))
          .foregroundStyle(MetasequoiaTheme.accent)
          .padding(.horizontal, 12)
          .frame(minHeight: 36)
          .background(MetasequoiaTheme.accentSoft, in: Capsule())
          .frame(minHeight: 44)
          .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      .accessibilityLabel("前往设置：\(title)")
      .accessibilityIdentifier(identifier)
      .accessibilityHint(hint)
    }
  }
}

private struct StagePressButtonStyle: ButtonStyle {
  func makeBody(configuration: Configuration) -> some View {
    configuration.label
      .opacity(configuration.isPressed ? 0.78 : 1)
      .scaleEffect(configuration.isPressed ? 0.985 : 1)
  }
}
