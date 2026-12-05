import SwiftUI
import UIKit

/// 基于系统原生皮肤进行精细微调并生成新皮肤的专属定制页面。
/// 支持整套皮肤共用外观参数，或开启「26 键与 9 键分别设置」为两种布局分别调节按键透明度、圆角、边框、阴影、行距、键距、高度与候选栏效果。
struct NativeSkinStudioView: View {
  /// 传入已有皮肤时进入二次编辑模式，可原地覆盖更新或另存为新皮肤。
  var editingSkin: SavedKeyboardSkin? = nil
  var onSaved: (() -> Void)? = nil

  @Environment(\.dismiss) private var dismiss
  @Environment(\.colorScheme) private var systemColorScheme

  @State private var design: CustomKeyboardSkin
  @State private var previewNineKey = InputSchemePreference.scheme.isMandarinNineKey
  @State private var separatePerLayout: Bool
  @State private var previewDark: Bool? = nil
  @State private var showSavePrompt = false
  @State private var saveName = ""
  @State private var saveAsNewCopy = false
  @State private var statusMessage: String? = nil
  @State private var statusIsError = false
  @State private var showLibraryFullAlert = false

  init(editingSkin: SavedKeyboardSkin? = nil, onSaved: (() -> Void)? = nil) {
    self.editingSkin = editingSkin
    self.onSaved = onSaved
    let initial = (editingSkin?.design ?? CustomKeyboardSkin.nativeBase()).normalized
    _design = State(initialValue: initial)
    _separatePerLayout = State(initialValue: initial.hasPerLayoutOverrides)
  }

  private var resolvedPreviewScheme: ColorScheme {
    if let previewDark { return previewDark ? .dark : .light }
    return systemColorScheme
  }

  private var followsNativePalette: Bool {
    design.followsNativePalette ?? false
  }

  /// 当前正在编辑的作用域解析出的扁平参数视图：
  /// - 关闭「分别设置」时直接读取主皮肤；
  /// - 开启「分别设置」时按顶部选中的「26 键 / 9 键」读取对应布局参数。
  private var editingScopeDesign: CustomKeyboardSkin {
    separatePerLayout ? design.resolved(forNineKey: previewNineKey) : design
  }

  private var activeScopeLabel: String {
    guard separatePerLayout else { return "" }
    return previewNineKey ? "（9 键）" : "（26 键）"
  }

  private var effectiveKeyOpacity: Double {
    editingScopeDesign.keyOpacity ?? (followsNativePalette ? 0.75 : 1.0)
  }

  private var effectiveCandidateBarOpacity: Double {
    editingScopeDesign.candidateBarOpacity ?? 0.0
  }

  /// 将外观、几何或候选栏字段写入当前作用域（共用模式写主皮肤，分设模式仅写当前选中的 26 键或 9 键覆盖）。
  private func updateScoped(
    main: (inout CustomKeyboardSkin) -> Void,
    override: (inout SkinLayoutOverrides) -> Void
  ) {
    if separatePerLayout {
      if previewNineKey {
        var next = design.nineKey ?? SkinLayoutOverrides.capturing(from: design)
        override(&next)
        design.nineKey = next
      } else {
        var next = design.twentySixKey ?? SkinLayoutOverrides.capturing(from: design)
        override(&next)
        design.twentySixKey = next
      }
    } else {
      main(&design)
    }
  }

  private func setSeparatePerLayout(_ enabled: Bool) {
    guard enabled != separatePerLayout else { return }
    separatePerLayout = enabled
    if enabled {
      let snapshot = SkinLayoutOverrides.capturing(from: design)
      if design.twentySixKey == nil { design.twentySixKey = snapshot }
      if design.nineKey == nil { design.nineKey = snapshot }
    } else {
      let merged = design.resolved(forNineKey: previewNineKey)
      design = merged
    }
  }

  private func copyCurrentLayoutToOther() {
    guard separatePerLayout else { return }
    let snapshot = SkinLayoutOverrides.capturing(from: editingScopeDesign)
    if previewNineKey {
      design.twentySixKey = snapshot
      statusIsError = false
      statusMessage = "已将 9 键外观参数同步到 26 键。"
    } else {
      design.nineKey = snapshot
      statusIsError = false
      statusMessage = "已将 26 键外观参数同步到 9 键。"
    }
  }

  var body: some View {
    VStack(spacing: 0) {
      previewDeck
      ScrollView {
        VStack(alignment: .leading, spacing: 24) {
          if let statusMessage {
            Text(statusMessage)
              .font(.system(size: 13))
              .foregroundStyle(statusIsError ? MetasequoiaTheme.danger : MetasequoiaTheme.accent)
              .padding(.horizontal, 20)
              .accessibilityIdentifier("nativeSkinStudioStatus")
          }
          layoutScopeGroup
          keyAppearanceGroup
          geometryGroup
          candidateBarGroup
          paletteGroup
        }
        .padding(.horizontal, 16)
        .padding(.top, 16)
        .padding(.bottom, 32)
      }
    }
    .background(MetasequoiaTheme.canvas.ignoresSafeArea())
    .navigationTitle(editingSkin == nil ? "基于原生定制皮肤" : "编辑皮肤")
    .navigationBarTitleDisplayMode(.inline)
    .toolbar {
      ToolbarItem(placement: .topBarTrailing) {
        HStack(spacing: 12) {
          Button("重置") {
            withAnimation(.easeInOut(duration: 0.18)) {
              design = CustomKeyboardSkin.nativeBase()
              separatePerLayout = false
              statusMessage = nil
            }
          }
          .font(.system(size: 15))
          .accessibilityIdentifier("nativeSkinResetButton")

          Button(editingSkin == nil ? "生成皮肤" : "保存") {
            prepareSave(asNew: editingSkin == nil)
          }
          .font(.system(size: 15, weight: .semibold))
          .accessibilityIdentifier("nativeSkinSaveButton")
        }
      }
    }
    .alert(saveAsNewCopy ? "生成新皮肤" : "保存皮肤修改", isPresented: $showSavePrompt) {
      TextField("输入皮肤名称", text: $saveName)
      Button("取消", role: .cancel) {}
      Button("保存并应用") {
        commitSave(asNew: saveAsNewCopy)
      }
      if editingSkin != nil && !saveAsNewCopy {
        Button("另存为新皮肤") {
          commitSave(asNew: true)
        }
      }
    } message: {
      Text("保存后会出现在「皮肤 → 我的」与键盘换肤面板中，并立即应用到键盘。")
    }
    .alert("皮肤库已满", isPresented: $showLibraryFullAlert) {
      Button("好", role: .cancel) {}
    } message: {
      Text("本机最多保存 12 套自定义皮肤，请先在「我的」里长按删除一套后再新建。")
    }
  }

  // MARK: - 实时预览区

  private var previewDeck: some View {
    VStack(spacing: 10) {
      HStack(spacing: 8) {
        previewPill(
          title: separatePerLayout ? "编辑 26 键" : "26 键",
          active: !previewNineKey
        ) { previewNineKey = false }
          .accessibilityIdentifier("nativeSkinPreview26")
        previewPill(
          title: separatePerLayout ? "编辑 9 键" : "9 键",
          active: previewNineKey
        ) { previewNineKey = true }
          .accessibilityIdentifier("nativeSkinPreview9")
        Spacer()
        previewPill(title: "浅色", active: resolvedPreviewScheme == .light) { previewDark = false }
          .accessibilityIdentifier("nativeSkinPreviewLight")
        previewPill(title: "深色", active: resolvedPreviewScheme == .dark) { previewDark = true }
          .accessibilityIdentifier("nativeSkinPreviewDark")
      }
      .padding(.horizontal, 16)

      ZStack {
        // 模拟系统桌面透底层，便于直观看出按键透明度与候选栏底板透明度的通透变化。
        LinearGradient(
          colors: resolvedPreviewScheme == .dark
            ? [Color(red: 0.10, green: 0.14, blue: 0.22), Color(red: 0.16, green: 0.12, blue: 0.20)]
            : [Color(red: 0.80, green: 0.87, blue: 0.96), Color(red: 0.92, green: 0.86, blue: 0.90)],
          startPoint: .topLeading,
          endPoint: .bottomTrailing
        )
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))

        KeyboardSkinPreview(
          skin: .designed(design),
          nineKey: previewNineKey,
          topStrip: .candidates
        )
        .environment(\.colorScheme, resolvedPreviewScheme)
        .padding(4)
      }
      .padding(.horizontal, 12)
    }
    .padding(.top, 8)
    .padding(.bottom, 12)
    .background(MetasequoiaTheme.surface.opacity(0.65))
    .overlay(alignment: .bottom) {
      DesignDivider(leading: 0)
    }
  }

  private func previewPill(title: String, active: Bool, action: @escaping () -> Void) -> some View {
    Button(action: action) {
      DesignPillLabel(title: title, style: active ? .filled : .neutral, size: .compact)
    }
    .buttonStyle(.plain)
  }

  // MARK: - 布局作用域

  private var layoutScopeGroup: some View {
    DesignGroup(
      title: "布局外观作用域",
      info: "开启后，切换顶部「编辑 26 键 / 编辑 9 键」可为同一套皮肤的 26 键和 9 键分别设置按键透明度、圆角、边框、阴影、行距、键距、高度与候选栏效果。"
    ) {
      DesignToggleRow(
        title: "26 键与 9 键分别设置",
        isOn: Binding(
          get: { separatePerLayout },
          set: { enabled in
            withAnimation(.easeInOut(duration: 0.16)) {
              setSeparatePerLayout(enabled)
            }
          }
        )
      )
      .accessibilityIdentifier("nativeSkinSeparateLayoutSwitch")

      if separatePerLayout {
        DesignDivider()
        Button(action: copyCurrentLayoutToOther) {
          HStack(spacing: 12) {
            Text(previewNineKey ? "将 9 键参数复制到 26 键" : "将 26 键参数复制到 9 键")
              .font(.system(size: 16))
              .foregroundStyle(MetasequoiaTheme.accent)
            Spacer()
            Image(systemName: "doc.on.doc")
              .font(.system(size: 14, weight: .medium))
              .foregroundStyle(MetasequoiaTheme.accent)
          }
          .padding(.vertical, 8)
          .padding(.horizontal, 20)
          .frame(maxWidth: .infinity, minHeight: 48, alignment: .leading)
          .contentShape(Rectangle())
        }
        .buttonStyle(PressFillButtonStyle())
        .accessibilityIdentifier("nativeSkinCopyScopeButton")
      }
    }
  }

  // MARK: - 按键外观

  private var keyAppearanceGroup: some View {
    DesignGroup(
      title: "按键外观\(activeScopeLabel)",
      info: "以系统原生液态玻璃键盘为基底，调整按键不透明度、圆角、边框与阴影。"
    ) {
      StudioSliderRow(
        title: "按键不透明度",
        valueText: "\(Int((effectiveKeyOpacity * 100).rounded()))%",
        value: Binding(
          get: { effectiveKeyOpacity },
          set: { value in
            updateScoped(main: { $0.keyOpacity = value }, override: { $0.keyOpacity = value })
          }
        ),
        range: 0.25...1.0,
        step: 0.05,
        identifier: "nativeSkinKeyOpacitySlider"
      )
      DesignDivider()
      StudioSliderRow(
        title: "按键圆角",
        valueText: String(format: "%.1f pt", editingScopeDesign.cornerRadius),
        value: Binding(
          get: { editingScopeDesign.cornerRadius },
          set: { value in
            updateScoped(main: { $0.cornerRadius = value }, override: { $0.cornerRadius = value })
          }
        ),
        range: 0...20,
        step: 0.5,
        identifier: "nativeSkinCornerRadiusSlider"
      )
      DesignDivider()
      StudioSliderRow(
        title: "按键边框",
        valueText: editingScopeDesign.borderWidth < 0.05 ? "无" : String(format: "%.1f pt", editingScopeDesign.borderWidth),
        value: Binding(
          get: { editingScopeDesign.borderWidth },
          set: { value in
            updateScoped(main: { $0.borderWidth = value }, override: { $0.borderWidth = value })
          }
        ),
        range: 0...2.0,
        step: 0.5,
        identifier: "nativeSkinBorderWidthSlider"
      )
      DesignDivider()
      StudioSliderRow(
        title: "按键阴影",
        valueText: editingScopeDesign.shadow < 0.01 ? "无" : "\(Int((editingScopeDesign.shadow * 100).rounded()))%",
        value: Binding(
          get: { editingScopeDesign.shadow },
          set: { value in
            updateScoped(main: { $0.shadow = value }, override: { $0.shadow = value })
          }
        ),
        range: 0...0.4,
        step: 0.05,
        identifier: "nativeSkinShadowSlider"
      )
    }
  }

  // MARK: - 行距与高度

  private var geometryGroup: some View {
    let scope = editingScopeDesign
    return DesignGroup(
      title: "行距与高度\(activeScopeLabel)",
      info: "仅对这套定制皮肤生效，切回内置原生或其他皮肤时自动还原全局布局参数。"
    ) {
      DesignToggleRow(
        title: "自定义行距",
        isOn: Binding(
          get: { scope.rowSpacing != nil },
          set: { enabled in
            // 九键原生默认行距为 7pt，26 键沿用当前全局行距作为初始值。
            let next: Double? = enabled ? (previewNineKey ? 7.0 : KeyboardLayoutPreference.rowSpacing) : nil
            updateScoped(main: { $0.rowSpacing = next }, override: { $0.rowSpacing = next })
          }
        )
      )
      .accessibilityIdentifier("nativeSkinRowSpacingToggle")

      if scope.rowSpacing != nil {
        StudioSliderRow(
          title: "行距大小",
          valueText: String(format: "%.1f pt", scope.rowSpacing ?? KeyboardLayoutPreference.defaultRowSpacing),
          value: Binding(
            get: { scope.rowSpacing ?? KeyboardLayoutPreference.defaultRowSpacing },
            set: { value in
              updateScoped(main: { $0.rowSpacing = value }, override: { $0.rowSpacing = value })
            }
          ),
          range: 4...14,
          step: 0.5,
          identifier: "nativeSkinRowSpacingSlider"
        )
      }

      DesignDivider()
      DesignToggleRow(
        title: "自定义键距",
        isOn: Binding(
          get: { scope.keySpacing != nil },
          set: { enabled in
            let next: Double? = enabled ? KeyboardLayoutPreference.keySpacing : nil
            updateScoped(main: { $0.keySpacing = next }, override: { $0.keySpacing = next })
          }
        )
      )
      .accessibilityIdentifier("nativeSkinKeySpacingToggle")

      if scope.keySpacing != nil {
        StudioSliderRow(
          title: "键距大小",
          valueText: String(format: "%.1f pt", scope.keySpacing ?? 6.0),
          value: Binding(
            get: { scope.keySpacing ?? 6.0 },
            set: { value in
              updateScoped(main: { $0.keySpacing = value }, override: { $0.keySpacing = value })
            }
          ),
          range: 2...10,
          step: 0.5,
          identifier: "nativeSkinKeySpacingSlider"
        )
      }

      DesignDivider()
      DesignToggleRow(
        title: "自定义键盘高度",
        isOn: Binding(
          get: { scope.heightAdjustment != nil },
          set: { enabled in
            let next: Double? = enabled ? KeyboardLayoutPreference.heightAdjustment : nil
            updateScoped(main: { $0.heightAdjustment = next }, override: { $0.heightAdjustment = next })
          }
        )
      )
      .accessibilityIdentifier("nativeSkinHeightToggle")

      if scope.heightAdjustment != nil {
        let current = Int((scope.heightAdjustment ?? 0).rounded())
        StudioSliderRow(
          title: "高度微调",
          valueText: current > 0 ? "+\(current) pt" : "\(current) pt",
          value: Binding(
            get: { scope.heightAdjustment ?? 0 },
            set: { value in
              let rounded = value.rounded()
              updateScoped(main: { $0.heightAdjustment = rounded }, override: { $0.heightAdjustment = rounded })
            }
          ),
          range: -12...48,
          step: 2,
          identifier: "nativeSkinHeightSlider"
        )
      }
    }
  }

  // MARK: - 候选栏效果

  private var candidateBarGroup: some View {
    let scope = editingScopeDesign
    return DesignGroup(
      title: "候选栏效果\(activeScopeLabel)",
      info: "定制这套皮肤专属的首选高亮风格、隔断、缩放与底板透明度，不覆盖全局候选栏设置。"
    ) {
      menuRow(
        title: "首选标识样式",
        value: scope.candidateSelectionStyle.flatMap { CandidateSelectionStyle(rawValue: $0)?.title } ?? "跟随全局"
      ) {
        Button("跟随全局") {
          updateScoped(main: { $0.candidateSelectionStyle = nil }, override: { $0.candidateSelectionStyle = nil })
        }
        ForEach(CandidateSelectionStyle.allCases, id: \.self) { style in
          Button(style.title) {
            updateScoped(main: { $0.candidateSelectionStyle = style.rawValue }, override: { $0.candidateSelectionStyle = style.rawValue })
          }
        }
      }
      .accessibilityIdentifier("nativeSkinCandidateStyleMenu")

      if scope.candidateSelectionStyle == CandidateSelectionStyle.capsule.rawValue {
        DesignDivider()
        menuRow(
          title: "胶囊底色来源",
          value: scope.candidateCapsuleColorMode.flatMap { CandidateCapsuleColorMode(rawValue: $0)?.title } ?? "跟随全局"
        ) {
          Button("跟随全局") {
            updateScoped(main: { $0.candidateCapsuleColorMode = nil }, override: { $0.candidateCapsuleColorMode = nil })
          }
          ForEach(CandidateCapsuleColorMode.allCases, id: \.self) { mode in
            Button(mode.title) {
              updateScoped(main: { $0.candidateCapsuleColorMode = mode.rawValue }, override: { $0.candidateCapsuleColorMode = mode.rawValue })
            }
          }
        }
        .accessibilityIdentifier("nativeSkinCandidateCapsuleModeMenu")
      }

      DesignDivider()
      menuRow(
        title: "候选词隔断",
        value: scope.candidateDividerStyle.flatMap { CandidateDividerStyle(rawValue: $0)?.title } ?? "跟随全局"
      ) {
        Button("跟随全局") {
          updateScoped(main: { $0.candidateDividerStyle = nil }, override: { $0.candidateDividerStyle = nil })
        }
        ForEach(CandidateDividerStyle.allCases, id: \.self) { divider in
          Button(divider.title) {
            updateScoped(main: { $0.candidateDividerStyle = divider.rawValue }, override: { $0.candidateDividerStyle = divider.rawValue })
          }
        }
      }
      .accessibilityIdentifier("nativeSkinCandidateDividerMenu")

      DesignDivider()
      DesignToggleRow(
        title: "自定义候选栏大小",
        isOn: Binding(
          get: { scope.candidateBarScale != nil },
          set: { enabled in
            let next: Double? = enabled ? 1.0 : nil
            updateScoped(main: { $0.candidateBarScale = next }, override: { $0.candidateBarScale = next })
          }
        )
      )
      .accessibilityIdentifier("nativeSkinCandidateScaleToggle")

      if scope.candidateBarScale != nil {
        let scale = scope.candidateBarScale ?? 1.0
        StudioSliderRow(
          title: "候选栏缩放",
          valueText: "\(Int((scale * 100).rounded()))%",
          value: Binding(
            get: { scope.candidateBarScale ?? 1.0 },
            set: { value in
              updateScoped(main: { $0.candidateBarScale = value }, override: { $0.candidateBarScale = value })
            }
          ),
          range: 0.85...1.25,
          step: 0.05,
          identifier: "nativeSkinCandidateScaleSlider"
        )
      }

      DesignDivider()
      StudioSliderRow(
        title: "候选栏底板透明度",
        valueText: effectiveCandidateBarOpacity < 0.01 ? "通透" : "\(Int((effectiveCandidateBarOpacity * 100).rounded()))%",
        value: Binding(
          get: { effectiveCandidateBarOpacity },
          set: { value in
            updateScoped(main: { $0.candidateBarOpacity = value }, override: { $0.candidateBarOpacity = value })
          }
        ),
        range: 0...1.0,
        step: 0.05,
        identifier: "nativeSkinCandidateBarOpacitySlider"
      )

      DesignDivider()
      DesignToggleRow(
        title: "自定义首选高亮色",
        isOn: Binding(
          get: { scope.candidateSelectionColor != nil },
          set: { enabled in
            let next: UInt32? = enabled ? 0x0A5DC8 : nil
            updateScoped(main: { $0.candidateSelectionColor = next }, override: { $0.candidateSelectionColor = next })
          }
        )
      )
      .accessibilityIdentifier("nativeSkinCandidateColorToggle")

      if let rgb = scope.candidateSelectionColor {
        DesignDivider()
        HStack {
          Text("高亮颜色").font(.system(size: 17)).foregroundStyle(.primary)
          Spacer()
          ColorPicker(
            "",
            selection: Binding(
              get: { Color(uiColor: CustomKeyboardSkin.color(rgb)) },
              set: { color in
                let value = CustomKeyboardSkin.rgb(UIColor(color))
                updateScoped(main: { $0.candidateSelectionColor = value }, override: { $0.candidateSelectionColor = value })
              }
            ),
            supportsOpacity: false
          )
          .labelsHidden()
        }
        .padding(.vertical, 8)
        .padding(.horizontal, 20)
        .frame(maxWidth: .infinity, minHeight: 52)
      }
    }
  }

  // MARK: - 皮肤配色基调（26 键与 9 键共用）

  private var paletteGroup: some View {
    DesignGroup(
      title: "配色与材质",
      info: "整套皮肤共用的配色基调。保持开启时自动随系统浅色/深色原生配色切换；关闭后可固定自定义键帽与文字配色。"
    ) {
      DesignToggleRow(
        title: "跟随系统浅深色原生配色",
        isOn: Binding(
          get: { followsNativePalette },
          set: { enabled in
            design.followsNativePalette = enabled
            if enabled {
              design.usesSystemBackdrop = true
            }
          }
        )
      )
      .accessibilityIdentifier("nativeSkinFollowPaletteSwitch")

      if !followsNativePalette {
        DesignDivider()
        DesignToggleRow(
          title: "保留系统毛玻璃底板",
          isOn: Binding(
            get: { design.usesSystemBackdrop ?? true },
            set: { design.usesSystemBackdrop = $0 }
          )
        )
        DesignDivider()
        colorPickerRow(title: "按键底色", keyPath: \.keyBackground)
        DesignDivider()
        colorPickerRow(title: "按键文字色", keyPath: \.keyForeground)
        DesignDivider()
        colorPickerRow(title: "回车键颜色", keyPath: \.actionBackground)
        if design.usesSystemBackdrop == false {
          DesignDivider()
          colorPickerRow(title: "键盘底板色", keyPath: \.background)
        }
      }
    }
  }

  // MARK: - 通用行控件

  private func colorPickerRow(title: String, keyPath: WritableKeyPath<CustomKeyboardSkin, UInt32>) -> some View {
    HStack {
      Text(title).font(.system(size: 17)).foregroundStyle(.primary)
      Spacer()
      ColorPicker(
        "",
        selection: Binding(
          get: { Color(uiColor: CustomKeyboardSkin.color(design[keyPath: keyPath])) },
          set: { design[keyPath: keyPath] = CustomKeyboardSkin.rgb(UIColor($0)) }
        ),
        supportsOpacity: false
      )
      .labelsHidden()
    }
    .padding(.vertical, 8)
    .padding(.horizontal, 20)
    .frame(maxWidth: .infinity, minHeight: 52)
  }

  private func menuRow<MenuContent: View>(
    title: String,
    value: String,
    @ViewBuilder content: () -> MenuContent
  ) -> some View {
    Menu {
      content()
    } label: {
      HStack(spacing: 12) {
        Text(title).font(.system(size: 17)).foregroundStyle(.primary)
        Spacer(minLength: 8)
        HStack(spacing: 6) {
          Text(value)
            .font(.system(size: 16))
            .foregroundStyle(MetasequoiaTheme.sub)
            .lineLimit(1)
          Image(systemName: "chevron.up.chevron.down")
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(MetasequoiaTheme.sub.opacity(0.65))
        }
      }
      .padding(.vertical, 8)
      .padding(.horizontal, 20)
      .frame(maxWidth: .infinity, minHeight: 52, alignment: .leading)
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
  }

  // MARK: - 保存与应用

  private func prepareSave(asNew: Bool) {
    let existing = CustomSkinLibrary.designs
    if asNew && existing.count >= 12 {
      showLibraryFullAlert = true
      return
    }
    saveAsNewCopy = asNew
    if let editingSkin, !asNew {
      saveName = editingSkin.name
    } else {
      saveName = Self.nextDefaultSkinName(existing: existing.map(\.name))
    }
    showSavePrompt = true
  }

  private func commitSave(asNew: Bool) {
    var library = CustomSkinLibrary.designs
    let normalizedDesign = design.normalized
    let trimmed = saveName.trimmingCharacters(in: .whitespacesAndNewlines)
    let finalName = trimmed.isEmpty ? Self.nextDefaultSkinName(existing: library.map(\.name)) : String(trimmed.prefix(32))

    let targetId: UUID
    if !asNew, let editingSkin, let idx = library.firstIndex(where: { $0.id == editingSkin.id }) {
      library[idx].name = finalName
      library[idx].design = normalizedDesign
      targetId = editingSkin.id
    } else {
      guard library.count < 12 else {
        showLibraryFullAlert = true
        return
      }
      let newItem = SavedKeyboardSkin(name: finalName, design: normalizedDesign)
      library.insert(newItem, at: 0)
      targetId = newItem.id
    }

    guard CustomSkinLibrary.save(library) else {
      statusIsError = true
      statusMessage = "皮肤保存失败，请稍后重试。"
      return
    }
    guard GlobalThemePreference.apply(normalizedDesign) else {
      statusIsError = true
      statusMessage = "皮肤已保存至「我的」，但同步到键盘失败，请在皮肤列表重试点击应用。"
      return
    }
    TypingStatisticsExtras.recordSkin(targetId.uuidString)
    statusIsError = false
    statusMessage = "已保存并应用「\(finalName)」。"
    onSaved?()
    dismiss()
  }

  /// 生成不重名的默认原生定制皮肤名称（如「原生定制 1」「原生定制 2」）。
  static func nextDefaultSkinName(existing: [String]) -> String {
    let occupied = Set(existing)
    for index in 1...99 {
      let candidate = "原生定制 \(index)"
      if !occupied.contains(candidate) {
        return candidate
      }
    }
    return "原生定制"
  }
}

private struct StudioSliderRow: View {
  let title: String
  let valueText: String
  @Binding var value: Double
  let range: ClosedRange<Double>
  let step: Double
  let identifier: String

  var body: some View {
    VStack(spacing: 6) {
      HStack {
        Text(title)
          .font(.system(size: 16))
          .foregroundStyle(.primary)
        Spacer()
        Text(valueText)
          .font(.system(size: 14, weight: .medium).monospacedDigit())
          .foregroundStyle(MetasequoiaTheme.sub)
      }
      Slider(value: $value, in: range, step: step)
        .tint(MetasequoiaTheme.accent)
        .accessibilityIdentifier(identifier)
    }
    .padding(.vertical, 10)
    .padding(.horizontal, 20)
  }
}
