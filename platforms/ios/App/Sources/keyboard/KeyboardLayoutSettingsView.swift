import AudioToolbox
import SwiftUI
import UIKit

/// 键盘页，对应 Android 的 `KeyboardOptionsPage`：带高度拖柄的实时预览，然后是布局（中文键盘 26 / 18 / 14 / 9 键、五笔字母键布局、高度和间距）、按键反馈、手势、iPad 选项、恢复默认和更多（候选栏、键盘工具栏、AI 润色与回复）。
///
/// 按键反馈里的「音效」选按键音包：列表是 `msime_client_plugins` 的 `catalog` 里的按键音包（`KeySoundPackPolicy.packs`），选中时写共享偏好 `plugins.key_sound.pack` 并试听这个包的普通键声音。按键音关着时这一行置灰。
///
/// 设计稿里的按键弹出预览没有做：键盘本身不支持。手势里的滑动输入符号、显示字母键角标和长按空格语音输入与 Android 一样是本机开关（`KeyboardLayoutPreference.swipeSymbols`、`letterCornerHints`、`spaceVoice`），默认开；排在 26 键滑动方向和「显示字母键角标」之后的「九键滑动输入数字」写共享偏好 `touch_nine_key_swipe_digits`（`NineKeySwipeDigits`），默认关，三端同一行文字。长按空格语音另在语音输入页有同一个开关；iOS 工具栏不放语音按钮，不读写 `touch_voice_shortcut`。这里每次只保存用户刚动的那一项几何尺寸，见 `save(_:)`。
struct KeyboardLayoutSettingsView: View {
  @State private var keySpacing = KeyboardLayoutPreference.keySpacing
  @State private var rowSpacing = KeyboardLayoutPreference.rowSpacing
  @State private var height = KeyboardLayoutPreference.heightAdjustment
  @State private var skin = KeyboardTheme.current
  @State private var scheme = InputSchemePreference.scheme
  @State private var wubiLayout = TouchWubiLayoutPreference.layout
  @State private var hideLanguageKey = KeyboardLayoutPreference.hideLanguageKey
  @State private var tabletFullKeys = KeyboardLayoutPreference.tabletFullKeys
  @State private var tabletSplit = KeyboardLayoutPreference.tabletSplit
  /// iPhone 的「分离式键盘」（#10224），App Group `keyboard.phone.landscapeSplit`。
  @State private var phoneSplit = KeyboardLayoutPreference.phoneLandscapeSplit
  /// 「大屏单手时侧边显示数字键盘」（共享偏好 `touch_one_handed_side_panel`），取自共享文档。
  @State private var oneHandSidePad = TouchOneHandedSidePanelPreference.load() == .numberPad
  @State private var glideTyping = KeyboardLayoutPreference.glideTyping
  @State private var glideEngine = GlideEnginePreference.choice
  @State private var bilingualGlide = KeyboardLayoutPreference.bilingualGlide
  @State private var backspaceBySyllable = TouchBackspaceSyllablePreference.isEnabled
  @State private var backspaceBySyllableGlideOnly = TouchBackspaceSyllablePreference.glideOnly
  @State private var cursorSwipe = KeyboardLayoutPreference.cursorSwipe
  @State private var swipeSymbols = KeyboardLayoutPreference.swipeSymbols
  @State private var swipeSymbolsDirection = KeyboardLayoutPreference.swipeSymbolsDirection
  @State private var letterCornerHints = KeyboardLayoutPreference.letterCornerHints
  /// 「九键滑动输入数字」，共享偏好 `touch_nine_key_swipe_digits`。
  @State private var nineKeySwipeDigits = NineKeySwipeDigits.mirrored
  @State private var spaceVoice = KeyboardLayoutPreference.spaceVoice
  @State private var touchTargetTolerance = KeyboardLayoutPreference.touchTargetTolerance
  @State private var adaptiveTouchOffset = KeyboardLayoutPreference.adaptiveTouchOffset
  @State private var touchOffsetSamples = TouchOffsetTrainer.shared.totalSampleCount
  @State private var spaceCursorSensitivity = KeyboardLayoutPreference.spaceCursorSensitivity
  @State private var boardSwipeDismiss = KeyboardLayoutPreference.boardSwipeDismiss
  @State private var spaceSwipeCandidate = KeyboardLayoutPreference.spaceSwipeCandidate
  @State private var quickSymbols = KeyboardLayoutPreference.quickPunctuationSymbols.joined()
  @State private var tabOpensCandidates = true
  /// 「按键布局」里的顶部数字行决定手机键盘有几排，高度百分比按它算（`heightPercent`）。
  @State private var keyLayoutStyle = TouchKeyLayoutStyle.mirrored
  @State private var dragBase: (height: Double, keySpacing: Double, rowSpacing: Double)?
  @State private var dragAxis: Axis?
  @State private var saveFailed = false
  @AppStorage(KeyboardFeedbackPreference.soundKey, store: KeyboardFeedbackPreference.defaults)
  private var soundEnabled = true
  @AppStorage(KeyboardFeedbackPreference.soundVolumePercentKey, store: KeyboardFeedbackPreference.defaults)
  private var soundVolumePercent = KeyboardSoundTuning.defaultVolumePercent
  @AppStorage(KeyboardFeedbackPreference.soundPitchKey, store: KeyboardFeedbackPreference.defaults)
  private var soundPitchSemitones = KeyboardSoundTuning.defaultPitchSemitones
  @AppStorage(KeyboardFeedbackPreference.soundPitchSpreadKey, store: KeyboardFeedbackPreference.defaults)
  private var soundPitchSpreadSemitones = KeyboardSoundTuning.defaultPitchSpreadSemitones
  @AppStorage(KeyboardFeedbackPreference.soundPianoSourceKey, store: KeyboardFeedbackPreference.defaults)
  private var soundPianoSourceRaw = YKeySoundPianoSource.recorded.rawValue
  @AppStorage(KeyboardFeedbackPreference.soundPianoToneKey, store: KeyboardFeedbackPreference.defaults)
  private var soundPianoToneRaw = YKeySoundPianoTone.mellow.rawValue
  @AppStorage(KeyboardFeedbackPreference.hapticsKey, store: KeyboardFeedbackPreference.defaults)
  private var hapticsEnabled = false
  @AppStorage(KeyboardFeedbackPreference.strengthKey, store: KeyboardFeedbackPreference.defaults)
  private var hapticStrength = KeyboardHapticStrength.medium.rawValue
  @AppStorage(KeyboardFeedbackPreference.customHapticsKey, store: KeyboardFeedbackPreference.defaults)
  private var customHapticsEnabled = false
  @AppStorage(KeyboardFeedbackPreference.customIntensityKey, store: KeyboardFeedbackPreference.defaults)
  private var customHapticIntensity = KeyboardHapticProfile.defaultCustomIntensity
  @AppStorage(KeyboardFeedbackPreference.customSharpnessKey, store: KeyboardFeedbackPreference.defaults)
  private var customHapticSharpness = KeyboardHapticProfile.defaultCustomSharpness
  @AppStorage(KeyboardFeedbackPreference.richHapticsKey, store: KeyboardFeedbackPreference.defaults)
  private var richHapticsEnabled = true
  @AppStorage(KeyboardFeedbackPreference.dualPulseKey, store: KeyboardFeedbackPreference.defaults)
  private var hapticDualPulseEnabled = false
  @AppStorage(KeyboardFeedbackPreference.keyPreviewKey, store: KeyboardFeedbackPreference.defaults)
  private var keyPreviewEnabled = true
  @AppStorage(KeyboardFeedbackPreference.pressStyleKey, store: KeyboardFeedbackPreference.defaults)
  private var pressStyleRaw = KeyboardPressStyle.native.rawValue
  @AppStorage(KeyboardFeedbackPreference.neighborNudgeKey, store: KeyboardFeedbackPreference.defaults)
  private var neighborNudgeEnabled = false
  @State private var previewFeedback: UIImpactFeedbackGenerator?
  @State private var previewHapticsEngine = KeyboardHapticsEngine()
  @State private var previewSoundPlayer = KeyboardSoundPlayer(respectHostRecordingSession: true, idlePauseInterval: 3.0)
  @State private var lastSoundPreviewTime: TimeInterval = 0
  @State private var previewKeyClassCursor = 0
  /// 选中的按键音包，优先读 App Group 镜像避免首帧闪回默认，再由共享文档对齐。
  @State private var keySoundPack = KeyboardFeedbackPreference.mirroredSoundPack ?? KeySoundPackPolicy.defaultPack
  /// 本机能播的按键音包；目录还没读出来时为 nil。
  @State private var keySoundPacks: [KeySoundPackPolicy.Pack]?
  @State private var keySoundSaveFailed = false

  private enum Axis { case vertical, horizontal }
  /// 一次保存只写用户刚动的那一项，见 `save(_:)`。
  private enum Field { case height, keySpacing, rowSpacing }
  private static let spacingDragScale: Double = 18

  var body: some View {
    VStack(spacing: 0) {
      preview
      ScrollView {
        VStack(spacing: 28) {
          layoutGroup
          quickSymbolsGroup
          feedbackGroup
          touchPrecisionGroup
          gestureGroup
          if UIDevice.current.userInterfaceIdiom == .pad { tabletGroup }
          resetGroup
          moreGroup
        }
        .padding(.horizontal, 16)
        .padding(.top, 8)
        .padding(.bottom, 32)
      }
    }
    .designCanvasBackground()
    .tint(MetasequoiaTheme.accent)
    .navigationTitle("键盘").navigationBarTitleDisplayMode(.inline)
    // 这一页停在后台时，用户可能在键盘里改了高度或间距；回到前台重新读一遍文档，页面上才不会留着旧值。
    .reloadOnAppearAndActive(readPreferences)
    .onAppear {
      if hapticsEnabled { previewHapticsEngine.warmUp(profile: currentHapticProfile) }
      if soundEnabled { previewSoundPlayer.want(keySoundPack, pianoSource: currentPianoSource, pianoTone: currentPianoTone) }
    }
    .onDisappear {
      previewHapticsEngine.stop()
      previewSoundPlayer.release()
    }
    // 目录要读每个包的清单，放到主线程之外；页面消失时任务随之取消。
    .task { keySoundPacks = await Task.detached(priority: .userInitiated) { Self.installedKeySoundPacks() }.value }
  }

  // MARK: - 预览

  private var nineKey: Bool { scheme.isMandarinNineKey }
  private var letterGrid: LetterKeyGrid? {
    LetterKeyGrid.of(scheme, shuangpinLayout: .twentySixKey, wubiLayout: wubiLayout)
  }
  /// 键盘上有没有 iPad 的数字行：九键、14 键和 18 键都不画它。
  private var drawsNumberRow: Bool { !nineKey && letterGrid == nil }
  /// 手机键盘上有没有「按键布局」的顶部数字行：26 键、14 键和 18 键画，九键、笔画、手写、假名和大千不画。
  private var drawsPhoneNumberRow: Bool {
    keyLayoutStyle.numberRow && !nineKey && scheme != .japaneseNineKey && scheme != .handwriting
      && !scheme.isStroke && !scheme.isZhuyin
  }
  /// 预览画的键面：用户当前的中文键盘属于哪一类（`KeyboardPreviewFace`），九键一族连同笔画都画九宫格外框，与键盘和 Android、鸿蒙的「键盘」页一致。
  private var previewFace: KeyboardPreviewFace {
    KeyboardPreviewFace(scheme, shuangpinLayout: .twentySixKey, wubiLayout: wubiLayout)
  }
  /// 预览按的「按键布局」：当前方案读样式时（`KeyboardPreviewFace.styled`）用用户在这一类里选的样式，笔画因此和拼音九键一样画九键样式（含右侧大回车）；日文罗马字、韩文等不读这几项样式的方案画标准底行，「符」与「123」互换照旧，与键盘一致；顶部数字行只在键盘上真会画时画（`drawsPhoneNumberRow`）。
  private var previewKeyLayout: TouchKeyLayoutStyle {
    var style = previewFace.styled ? keyLayoutStyle : TouchKeyLayoutStyle(symbolFirst: keyLayoutStyle.symbolFirst)
    style.numberRow = drawsPhoneNumberRow
    return style
  }

  private var preview: some View {
    let face = previewFace
    return VStack(spacing: 6) {
      grip
      KeyboardSkinPreview(
        skin: skin, nineKey: face.nineKey, letterGrid: face.letterGrid,
        layout: KeyboardGeometry(keySpacing: keySpacing, rowSpacing: rowSpacing, showsBottomLanguage: !hideLanguageKey),
        heightAdjustment: height, keyLayout: previewKeyLayout, nineKeyZero: face.nineKeyZero
      )
      .gesture(spacingDrag)
      .accessibilityIdentifier("keyboardLayoutPreview")
      Text(dragHint).font(.caption2).foregroundStyle(MetasequoiaTheme.sub)
    }
    .padding(.horizontal, 16).padding(.top, 6).padding(.bottom, 8)
  }

  private var grip: some View {
    Capsule()
      .fill(MetasequoiaTheme.accent.opacity(0.45))
      .frame(width: 44, height: 5)
      .frame(maxWidth: .infinity)
      .frame(minHeight: 44)
      .contentShape(Rectangle())
      .gesture(heightDrag)
      .accessibilityIdentifier("keyboardHeightGrip")
      .accessibilityLabel("键盘高度")
      .accessibilityValue(heightPercent(height))
      .accessibilityAdjustableAction { direction in
        height = KeyboardGeometry.clamped(height + (direction == .increment ? 2 : -2), -12, 48)
        save(.height)
      }
  }

  private var dragHint: String {
    switch dragAxis {
    case .vertical: return "行间距 \(String(format: "%.1f", rowSpacing))"
    case .horizontal: return "按键间距 \(String(format: "%.1f", keySpacing))"
    case nil: return "拖上面的把手改高度，在键盘上左右拖改键距、上下拖改行间距"
    }
  }

  private var heightDrag: some Gesture {
    DragGesture(minimumDistance: 1)
      .onChanged { value in
        let base = dragBase ?? snapshot()
        if dragBase == nil { dragBase = base }
        height = KeyboardGeometry.clamped(base.height - Double(value.translation.height), -12, 48)
      }
      .onEnded { _ in
        dragBase = nil
        save(.height)
      }
  }

  private var spacingDrag: some Gesture {
    DragGesture(minimumDistance: 4)
      .onChanged { value in
        let base = dragBase ?? snapshot()
        if dragBase == nil { dragBase = base }
        let axis = dragAxis
          ?? (abs(value.translation.height) >= abs(value.translation.width) ? .vertical : .horizontal)
        dragAxis = axis
        switch axis {
        case .vertical:
          rowSpacing = KeyboardGeometry.clamped(base.rowSpacing + Double(value.translation.height) / Self.spacingDragScale, 4, 10)
        case .horizontal:
          keySpacing = KeyboardGeometry.clamped(base.keySpacing + Double(value.translation.width) / Self.spacingDragScale, 3, 6)
        }
      }
      .onEnded { _ in
        let axis = dragAxis
        dragBase = nil
        dragAxis = nil
        switch axis {
        case .vertical: save(.rowSpacing)
        case .horizontal: save(.keySpacing)
        case nil: break
        }
      }
  }

  private func snapshot() -> (height: Double, keySpacing: Double, rowSpacing: Double) {
    (height, keySpacing, rowSpacing)
  }

  // MARK: - 分组

  private var layoutGroup: some View {
    DesignGroup(title: "布局", footer: saveFailed ? SettingsSaveFailure.message : nil) {
      chineseKeyboardRow
      // 本版本一组都不提供时（`TouchKeyLayoutOffering.offersAnyGroup`）不列这一行，免得点进去是空页。
      if TouchKeyLayoutOffering.edition.offersAnyGroup {
        DesignDivider()
        NavigationLink(destination: KeyboardKeyLayoutSettingsView()) {
          DesignNavRowLabel(title: "按键布局", info: TouchKeyLayoutOffering.entrySubtitle)
        }
        .buttonStyle(PressFillButtonStyle())
        .accessibilityIdentifier("keyLayoutSettingsLink")
      }
      DesignDivider()
      DesignToggleRow(title: "隐藏中/英键", info: "加宽底行空格键；中英文仍可在工具栏的输入方式中切换",
                      isOn: Binding(get: { hideLanguageKey }, set: { enabled in
                        hideLanguageKey = enabled
                        KeyboardLayoutPreference.hideLanguageKey = enabled
                      }))
        .accessibilityIdentifier("appHideLanguageKeySwitch")
      // iPhone 横屏的分离式键盘只在 iPhone 上列出；iPad 的开关在「iPad」一组。
      if UIDevice.current.userInterfaceIdiom == .phone {
        DesignToggleRow(title: Self.splitKeyboardTitle, info: Self.phoneSplitKeyboardSubtitle,
                        isOn: Binding(get: { phoneSplit }, set: { enabled in
                          phoneSplit = enabled
                          KeyboardLayoutPreference.phoneLandscapeSplit = enabled
                        }))
          .accessibilityIdentifier("appPhoneSplitSwitch")
      }
      DesignDivider()
      sliderRow("键盘高度", value: $height, range: -12...48, identifier: "appKeyboardHeightSlider",
                field: .height, format: heightPercent)
      DesignDivider()
      sliderRow("按键间距", value: $keySpacing, range: 3...6, identifier: "appKeySpacingSlider", field: .keySpacing)
      DesignDivider()
      sliderRow("行间距", value: $rowSpacing, range: 4...10, identifier: "appRowSpacingSlider", field: .rowSpacing)
      DesignDivider()
      DesignInlineButtonRow(
        title: "高度与间距",
        subtitle: isDefaultSpacingAndHeight ? "当前已为默认" : nil,
        buttonTitle: "恢复默认",
        doneTitle: "已恢复",
        identifier: "appResetSpacingAndHeightButton",
        action: resetSpacingAndHeight
      )
      .disabled(isDefaultSpacingAndHeight)
      .opacity(isDefaultSpacingAndHeight ? 0.45 : 1)
    }
  }

  /// 在当前方案所属的一组触屏方案之间切换：全拼在 26 键、18 键、14 键、9 键中选一种，日语是 26 键和 9 键。双拼和五笔的布局独立保存，手写等只有一种排列，因此这些方案没有这一组；在那里提供全拼会悄悄把小鹤用户切到全拼，所以这一行只显示方案名。
  @ViewBuilder
  private var chineseKeyboardRow: some View {
    if let layouts = Self.layoutChoices(scheme), layouts.count > 1 {
      DesignSelectRow(
        title: "中文键盘",
        options: layouts.map { DesignOption(title: $0.title, value: $0.scheme, identifier: $0.identifier) },
        selection: Binding(get: { scheme }, set: { _ in }),
        sheetTitle: "中文键盘", identifier: "chineseKeyboardPicker",
        onSelect: selectScheme)
    } else {
      HStack(spacing: 12) {
        VStack(alignment: .leading, spacing: 2) {
          Text("中文键盘").font(.system(size: 17)).foregroundStyle(.primary)
          Text(scheme == .wubi ? "下方可选择五笔的 26 键或 14 键布局"
            : Self.layoutChoices(scheme) == nil ? "当前方案只有一种键盘，在「输入」里换方案" : "本版本只有一种键盘")
            .designSubtext()
            .fixedSize(horizontal: false, vertical: true)
        }
        Spacer(minLength: 8)
        Text(scheme.title).font(.system(size: 16)).foregroundStyle(MetasequoiaTheme.sub).lineLimit(1)
      }
      .padding(.vertical, 8)
      .padding(.horizontal, 20)
      .frame(maxWidth: .infinity, minHeight: 52, alignment: .leading)
      .accessibilityElement(children: .combine)
      .accessibilityIdentifier("chineseKeyboardPicker")
    }
  }

  private var feedbackInfo: String {
    let sound = "按键音需要在系统设置里为iBoard打开“允许完全访问”。所选音效由iBoard自己播放，跟随静音模式和媒体音量，与正在播放的音乐混音，不受“声音与触感 › 键盘反馈 › 声音”影响；音效还没准备好时用系统按键声。"
    return KeyboardFeedbackPreference.hapticsAvailable ? sound + "振动效果取决于设备与系统支持。" : sound
  }

  private var currentPressStyle: KeyboardPressStyle {
    KeyboardPressStyle(rawValue: pressStyleRaw) ?? .native
  }

  private var feedbackGroup: some View {
    DesignGroup(title: "按键反馈", info: feedbackInfo,
                footer: keySoundSaveFailed ? SettingsSaveFailure.message : nil) {
      DesignToggleRow(title: "按键音", isOn: $soundEnabled.markingSettingsChange())
        .accessibilityIdentifier("keyboardSoundToggle")
        .onChange(of: soundEnabled) { _, enabled in
          if enabled {
            previewSoundPlayer.want(keySoundPack, pianoSource: currentPianoSource, pianoTone: currentPianoTone) {
              previewSound(keyClass: .standard, throttle: false)
            }
          } else {
            previewSoundPlayer.release()
          }
        }
      DesignDivider()
      NavigationLink(destination: KeySoundPickerView(
        selectedPack: $keySoundPack,
        pluginPacks: keySoundPacks ?? [],
        soundTuning: currentSoundTuning,
        onSelect: persistKeySoundPack
      )) {
        DesignNavRowLabel(title: "音效", value: currentSoundPackDisplayName)
      }
      .buttonStyle(PressFillButtonStyle())
      .disabled(!soundEnabled)
      .opacity(soundEnabled ? 1 : 0.45)
      .accessibilityIdentifier("keyboardSoundPackPicker")
      if soundEnabled && !isSystemSoundPack {
        if currentSoundPackIsPiano {
          DesignDivider()
          HStack {
            Text("钢琴音源")
            Spacer()
            DesignSegmentedControl(
              items: YKeySoundPianoSource.allCases.map { ($0.title, $0.rawValue) },
              selection: $soundPianoSourceRaw.markingSettingsChange(),
              identifierPrefix: "keyboardSoundPianoSource"
            )
            .frame(width: 176)
          }
          .padding(.horizontal, 16)
          .padding(.vertical, 10)
          .onChange(of: soundPianoSourceRaw) { _, _ in reloadPianoSoundPreview() }

          DesignDivider()
          HStack {
            Text("钢琴音色")
            Spacer()
            DesignSegmentedControl(
              items: YKeySoundPianoTone.allCases.map { ($0.title, $0.rawValue) },
              selection: $soundPianoToneRaw.markingSettingsChange(),
              identifierPrefix: "keyboardSoundPianoTone"
            )
            .frame(width: 140)
          }
          .padding(.horizontal, 16)
          .padding(.vertical, 10)
          .onChange(of: soundPianoToneRaw) { _, _ in reloadPianoSoundPreview() }
        }
        DesignDivider()
        DesignSliderRow(
          title: "按键音量",
          info: "0%–200%；超过 100% 时启用软件增益放大（最高 +6dB），让柔和或机械轴音色在嘈杂环境下也清晰可闻。",
          value: soundVolumeSlider,
          range: Double(KeyboardSoundTuning.minVolumePercent)...Double(KeyboardSoundTuning.maxVolumePercent),
          step: 5,
          identifier: "keyboardSoundVolumeSlider"
        ) { "\(Int($0.rounded()))%" }
        DesignDivider()
        DesignSliderRow(
          title: "按键音调",
          info: "以半音为单位整体升高或降低音调（-12 到 +12 半音）；对旋律包会自动整首移调。",
          value: soundPitchSlider,
          range: KeyboardSoundTuning.minPitchSemitones...KeyboardSoundTuning.maxPitchSemitones,
          step: 1,
          identifier: "keyboardSoundPitchSlider"
        ) { value in
          let rounded = Int(value.rounded())
          return rounded > 0 ? "+\(rounded)" : "\(rounded)"
        }
        DesignDivider()
        DesignSliderRow(
          title: "音高随机变化",
          info: currentSoundPackFixedPitch
            ? "当前为固定音高或旋律音色：演奏时保持原调准确，不叠加随机偏音。"
            : "每次击键附加细微随机音高微扰（最高 ±1.5 半音），消除连续打字时的机械重复感。",
          enabled: !currentSoundPackFixedPitch,
          value: soundPitchSpreadSlider,
          range: 0...100,
          step: 5,
          identifier: "keyboardSoundPitchSpreadSlider"
        ) { "\(Int($0.rounded()))%" }
        DesignDivider()
        DesignInlineButtonRow(
          title: currentSoundPackIsMelody ? "试弹旋律" : "音效预览",
          buttonTitle: currentSoundPackIsMelody ? "弹下一个音" : "试听按键音",
          identifier: "previewKeyboardSound",
          action: { previewNextSoundSample() }
        )
        if !isDefaultSoundTuning {
          DesignDivider()
          DesignInlineButtonRow(
            title: "音效调音",
            buttonTitle: "恢复默认调音",
            identifier: "resetKeyboardSoundTuning",
            action: resetSoundTuning
          )
        }
      } else if soundEnabled && isSystemSoundPack {
        DesignDivider()
        DesignInlineButtonRow(
          title: "音效预览",
          buttonTitle: "试听系统音",
          identifier: "previewKeyboardSound",
          action: { UIDevice.current.playInputClick() }
        )
      }
      if UIDevice.current.userInterfaceIdiom == .phone {
        DesignDivider()
        DesignToggleRow(
          title: "按键预览",
          info: "按下字母或符号键时在上方放大显示当前字符；关闭后不再弹出预览气泡。",
          isOn: $keyPreviewEnabled.markingSettingsChange())
        .accessibilityIdentifier("keyboardKeyPreviewToggle")
      }
      DesignDivider()
      DesignSelectRow(
        title: "按键动效",
        options: KeyboardPressStyle.allCases.map { DesignOption(title: $0.title, value: $0.rawValue) },
        selection: $pressStyleRaw.markingSettingsChange(),
        sheetTitle: "按键动效",
        sheetMessage: "控制按下键帽时的形变、光影与回弹质感，可在下方试按区即刻体验",
        identifier: "keyboardPressStylePicker"
      )
      DesignDivider()
      DesignToggleRow(
        title: "邻键微推",
        info: currentPressStyle.supportsNeighborNudge
          ? "按下键帽时左右紧邻按键轻微外推再弹簧回位，模拟实体键帽联动。"
          : "「极速无形变」模式下自动关闭邻键微推。",
        enabled: currentPressStyle.supportsNeighborNudge,
        isOn: $neighborNudgeEnabled.markingSettingsChange()
      )
      .accessibilityIdentifier("keyboardNeighborNudgeToggle")
      DesignDivider()
      KeyboardPressMotionPreviewStrip(
        style: currentPressStyle,
        neighborNudgeEnabled: neighborNudgeEnabled && currentPressStyle.supportsNeighborNudge,
        accentColor: MetasequoiaTheme.accent,
        onPressRole: { role in
          if soundEnabled { previewSound(keyClass: role, throttle: false) }
          if hapticsEnabled && KeyboardFeedbackPreference.hapticsAvailable {
            previewHaptics(event: .key(role), isPreview: true)
          }
        }
      )
      if KeyboardFeedbackPreference.hapticsAvailable {
        DesignDivider()
        DesignToggleRow(title: "按键振动", isOn: $hapticsEnabled.markingSettingsChange())
          .accessibilityIdentifier("keyboardHapticsToggle")
          .onChange(of: hapticsEnabled) { _, enabled in
            if enabled {
              previewHapticsEngine.warmUp(profile: currentHapticProfile)
              previewHaptics()
            } else {
              previewHapticsEngine.stop()
            }
          }
        if hapticsEnabled {
          DesignDivider()
          DesignSelectRow(
            title: "振动强度",
            options: KeyboardHapticStrength.allCases.map { DesignOption(title: $0.title, value: $0.rawValue) },
            selection: $hapticStrength.markingSettingsChange(), sheetTitle: "振动强度", identifier: "keyboardHapticStrengthPicker",
            onSelect: { raw in
              let preset = KeyboardHapticStrength(rawValue: raw) ?? .medium
              applyHapticPreset(preset)
            })
          DesignDivider()
          KeyboardHapticPadView(
            profile: currentHapticProfile,
            accentColor: MetasequoiaTheme.accent,
            onDragFeel: { intensity, sharpness in
              updateCustomHapticFeel(intensity: intensity, sharpness: sharpness, commit: false)
            },
            onCommitFeel: { intensity, sharpness in
              updateCustomHapticFeel(intensity: intensity, sharpness: sharpness, commit: true)
            },
            onPreviewRole: { event in
              previewHaptics(event: event, isPreview: true)
            },
            onResetToPreset: {
              let preset = KeyboardHapticStrength(rawValue: hapticStrength) ?? .medium
              applyHapticPreset(preset)
            }
          )
          if currentHapticProfile.usesCoreHaptics {
            DesignDivider()
            DesignToggleRow(
              title: "分键层次",
              info: "开启后空格与回车更沉稳、退格更利落、光标移动带细腻棘轮感；关闭后所有按键手感一致。",
              isOn: $richHapticsEnabled.markingSettingsChange()
            )
            .accessibilityIdentifier("keyboardRichHapticsToggle")
            .onChange(of: richHapticsEnabled) { _, _ in
              previewHaptics(event: .key(.space), isPreview: true)
            }
            DesignDivider()
            DesignToggleRow(
              title: "段落双脉冲",
              info: "在普通字母键按下后追加一记 12ms 触底回弹脉冲，模拟机械键盘段落轴手感。",
              isOn: Binding(
                get: { currentHapticProfile.effectiveDualPulse },
                set: { enabled in
                  if !customHapticsEnabled {
                    let preset = KeyboardHapticStrength(rawValue: hapticStrength) ?? .medium
                    let feel = preset.canonicalFeel
                    customHapticIntensity = feel.intensity
                    customHapticSharpness = feel.sharpness
                    customHapticsEnabled = true
                  }
                  hapticDualPulseEnabled = enabled
                  previewHaptics(event: .key(.standard), isPreview: true)
                }
              )
            )
            .accessibilityIdentifier("keyboardDualPulseToggle")
          }
          DesignDivider()
          DesignInlineButtonRow(title: "振动预览", buttonTitle: "试一下振动", identifier: "previewKeyboardHaptics",
                                action: { previewHaptics(event: .key(.standard), isPreview: true) })
        }
      }
    }
  }

  private var quickSymbolsGroup: some View {
    DesignGroup(title: "快捷符号", info: "修改列表后，手机 26 键轻点输入第一项、长按选择；九键快捷栏按顺序显示。最多 12 个字符，留空恢复默认逗号与句号。") {
      VStack(alignment: .leading, spacing: 8) {
        TextField("，。？！、；：", text: $quickSymbols)
          .textFieldStyle(.roundedBorder)
          .textInputAutocapitalization(.never)
          .autocorrectionDisabled()
          .accessibilityLabel("快捷符号")
          .accessibilityIdentifier("appQuickPunctuationSymbolsField")
        HStack {
          Spacer()
          Button("保存") { saveQuickSymbols() }
            .font(.system(size: 15, weight: .medium))
            .foregroundStyle(MetasequoiaTheme.accent)
            .accessibilityIdentifier("appSaveQuickPunctuationSymbols")
        }
      }
      .padding(.vertical, 8)
      .padding(.horizontal, 20)
    }
  }

  private var gestureGroup: some View {
    DesignGroup(title: "手势", info: "滑行输入支持 26 键全拼、双拼、英文及九键拼音键盘，轻点照常输入单个字符。",
                footer: saveFailed ? SettingsSaveFailure.message : nil) {
      DesignToggleRow(title: "滑动输入符号", info: "沿设定方向滑动输入角标符号，默认上滑；长按字母键始终可以输入",
                      isOn: Binding(get: { swipeSymbols }, set: { enabled in
                        swipeSymbols = enabled
                        KeyboardLayoutPreference.swipeSymbols = enabled
                      }))
      .accessibilityIdentifier("appSwipeSymbolsSwitch")
      DesignDivider()
      DesignSelectRow(title: "滑动方向",
                      options: [DesignOption(title: "上滑", value: KeyboardLayoutPreference.SwipeDirection.up, identifier: "appSwipeSymbolsUp"),
                                DesignOption(title: "下滑", value: KeyboardLayoutPreference.SwipeDirection.down, identifier: "appSwipeSymbolsDown")],
                      selection: Binding(get: { swipeSymbolsDirection }, set: { direction in
                        swipeSymbolsDirection = direction
                        KeyboardLayoutPreference.swipeSymbolsDirection = direction
                      }),
                      sheetTitle: "滑动方向", identifier: "appSwipeSymbolsDirection")
        .disabled(!swipeSymbols)
      DesignDivider()
      // 只管画不画，不跟着「滑动输入符号」置灰：关掉滑动后长按仍输入角标，键面上的角标仍有用（#10587）。
      DesignToggleRow(title: "显示字母键角标", info: "26 键字母键右上角显示长按或滑动输入的符号；关闭后只是不显示，长按和滑动照样输入",
                      isOn: Binding(get: { letterCornerHints }, set: { enabled in
                        letterCornerHints = enabled
                        KeyboardLayoutPreference.letterCornerHints = enabled
                      }))
      .accessibilityIdentifier("appLetterCornerHintsSwitch")
      DesignDivider()
      // 九键的滑动与 26 键的开关、方向各管各的，不跟着 26 键置灰；没有拼音九键的版本不列这一行。
      if Self.offersNineKeySwipeDigits {
        DesignSelectRow(title: NineKeySwipeDigits.title,
                        subtitle: glideTyping && nineKeySwipeDigits != .off ? "滑行优先，长按输数字" : nil,
                        info: NineKeySwipeDigits.subtitle + "开启滑行输入时，九键优先滑行，可长按按键选择数字；关闭滑行后恢复原方向。",
                        options: NineKeySwipeDigits.allCases.map {
                          DesignOption(title: $0.optionTitle, value: $0, identifier: Self.nineKeySwipeDigitsIdentifier($0))
                        },
                        selection: Binding(get: { nineKeySwipeDigits }, set: { saveNineKeySwipeDigits($0) }),
                        sheetTitle: NineKeySwipeDigits.title, identifier: "appNineKeySwipeDigits")
        DesignDivider()
      }
      DesignToggleRow(title: "滑行输入", info: "在字母键上连续滑动输入拼音，停留可确认经过的键",
                      isOn: Binding(get: { glideTyping }, set: { enabled in
                        glideTyping = enabled
                        KeyboardLayoutPreference.glideTyping = enabled
                      }))
      .accessibilityIdentifier("appGlideTypingSwitch")
      DesignDivider()
      DesignToggleRow(title: "中英混合滑行", info: "在全拼 26 键或拼音九键上滑行，同时提供中文和英文候选，无需切换中英文。",
                      enabled: glideTyping,
                      isOn: Binding(get: { bilingualGlide }, set: { enabled in
                        bilingualGlide = enabled
                        KeyboardLayoutPreference.bilingualGlide = enabled
                      }))
        .accessibilityIdentifier("appBilingualGlideSwitch")
      DesignDivider()
      DesignToggleRow(title: "按音节回删",
                      info: "全拼、双拼和拼音九键组字时，每次删一个音节。26 键和九键刚滑完时，先撤销最后一笔滑行；九键已选拼音时，先取消选择。",
                      isOn: Binding(get: { backspaceBySyllable }, set: { saveBackspaceBySyllable($0) }))
        .accessibilityIdentifier("appBackspaceBySyllableSwitch")
      DesignDivider()
      DesignToggleRow(title: "仅滑行输入生效",
                      info: "点按输入仍逐键删。滑行输入按音节删，但在组字末尾优先整笔撤销。比如，26 键一笔滑出 nihao，按一次删除就会撤销整笔。",
                      enabled: backspaceBySyllable,
                      isOn: Binding(get: { backspaceBySyllableGlideOnly }, set: { enabled in
                        backspaceBySyllableGlideOnly = enabled
                        TouchBackspaceSyllablePreference.glideOnly = enabled
                      }))
        .accessibilityIdentifier("appBackspaceBySyllableGlideOnlySwitch")
      DesignDivider()
      DesignToggleRow(title: "滑动空格切换候选词",
                      info: "26 键或九键有候选词时左右滑动空格切换候选词，松手保持高亮并轻点空格上屏；无候选词时滑动空格仍移动光标。九键「选拼音」键始终支持左右滑动切换候选拼音，多音节时点击确认当前候选拼音。",
                      isOn: Binding(get: { spaceSwipeCandidate }, set: { enabled in
                        spaceSwipeCandidate = enabled
                        KeyboardLayoutPreference.spaceSwipeCandidate = enabled
                      }))
      .accessibilityIdentifier("appSpaceSwipeCandidateSwitch")
      DesignDivider()
      DesignToggleRow(title: "横滑键盘移动光标", info: "无组字时从字符键左右滑动；开启滑行输入时，字母键优先输入拼音",
                      isOn: Binding(get: { cursorSwipe }, set: { enabled in
                        cursorSwipe = enabled
                        KeyboardLayoutPreference.cursorSwipe = enabled
                      }))
      .accessibilityIdentifier("appCursorSwipeSwitch")
      DesignDivider()
      InlineSliderRow(
        title: "光标滑动灵敏度",
        value: $spaceCursorSensitivity,
        range: KeyboardLayoutPreference.spaceCursorSensitivityRange,
        identifier: "appSpaceCursorSensitivitySlider",
        format: { String(format: "%.1fx", $0) }
      ) {
        let rounded = (spaceCursorSensitivity * 10).rounded() / 10
        spaceCursorSensitivity = rounded
        KeyboardLayoutPreference.spaceCursorSensitivity = rounded
      }
      DesignDivider()
      DesignToggleRow(title: "下滑收起键盘",
                      info: "无组字时快速向下轻扫键盘区收起键盘；已开启下滑角标或滑行输入时自动避让字母键",
                      isOn: Binding(get: { boardSwipeDismiss }, set: { enabled in
                        boardSwipeDismiss = enabled
                        KeyboardLayoutPreference.boardSwipeDismiss = enabled
                      }))
      .accessibilityIdentifier("appBoardSwipeDismissSwitch")
    }
  }

  private var touchPrecisionGroup: some View {
    DesignGroup(title: "触控与精度") {
      DesignSelectRow(
        title: "按键命中容差",
        info: touchTargetTolerance.subtitle,
        options: TouchTargetTolerance.allCases.map {
          DesignOption(title: $0.title, value: $0, identifier: "touchTargetTolerance.\($0.rawValue)")
        },
        selection: Binding(get: { touchTargetTolerance }, set: { next in
          touchTargetTolerance = next
          KeyboardLayoutPreference.touchTargetTolerance = next
        }),
        sheetTitle: "按键命中容差",
        identifier: "appTouchTargetTolerancePicker"
      )
      DesignDivider()
      DesignToggleRow(
        title: "自适应触点学习",
        info: touchOffsetSamples > 0
          ? "已学习 \(touchOffsetSamples) 次按键落点；仅本地保存脱敏偏移均值（±18% 上限），密码框自动停用"
          : "按竖屏/横屏分别学习每键落点习惯并微调键缝判定，仅本地保存脱敏均值，密码框自动停用",
        isOn: Binding(get: { adaptiveTouchOffset }, set: { enabled in
          adaptiveTouchOffset = enabled
          KeyboardLayoutPreference.adaptiveTouchOffset = enabled
        })
      )
      .accessibilityIdentifier("appAdaptiveTouchOffsetSwitch")
      if touchOffsetSamples > 0 {
        DesignDivider()
        Button {
          TouchOffsetTrainer.shared.reset()
          touchOffsetSamples = 0
        } label: {
          Text("重置触点学习数据")
            .font(.system(size: 16))
            .foregroundStyle(MetasequoiaTheme.danger)
            .padding(.vertical, 8)
            .padding(.horizontal, 20)
            .frame(maxWidth: .infinity, minHeight: 48, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(PressFillButtonStyle())
        .accessibilityIdentifier("appResetTouchOffsetButton")
      }
    }
  }

  private var tabletGroup: some View {
    DesignGroup(title: "iPad", info: "全尺寸键盘在字母上方多一排数字、Q 左边多一个 Tab 键。组字时数字键选候选，Tab 打开全部候选（桌面端的 Tab 翻页）；没有组字时照常输入。浮动键盘和分屏的窄窗口用 iPhone 布局，不显示这两样。\n\n分离式键盘只在横屏时生效：字母、数字行和 123 符号页从中间分成左右两半，中间留空，方便双手握持时用拇指打字；九键、14 键、笔画、手写和注音不分。竖屏、浮动键盘和窄窗口照常显示整块键盘。\n\n功能面板的单手模式在 iPad 全宽键盘上把按键缩到手机大小、贴到一侧；分离式键盘画着时单手模式让位。\n\n外接实体键盘（妙控键盘、蓝牙键盘）时，iOS 不会把实体按键交给任何第三方键盘，实体键盘打出的是系统输入法的结果。要用iBoard 的拼音、候选和皮肤，请在屏幕键盘上输入。") {
      DesignToggleRow(title: "数字行与 Tab 键", isOn: Binding(get: { tabletFullKeys }, set: { enabled in
        tabletFullKeys = enabled
        KeyboardLayoutPreference.tabletFullKeys = enabled
      }))
      .accessibilityIdentifier("appTabletFullKeysSwitch")
      if tabletFullKeys {
        DesignDivider()
        DesignToggleRow(title: "组字时 Tab 打开全部候选", isOn: Binding(get: { tabOpensCandidates }, set: { saveTab($0) }))
          .accessibilityIdentifier("appTabletTabCandidatesSwitch")
      }
      DesignDivider()
      DesignToggleRow(title: Self.splitKeyboardTitle, isOn: Binding(get: { tabletSplit }, set: { enabled in
        tabletSplit = enabled
        KeyboardLayoutPreference.tabletSplit = enabled
      }))
      .accessibilityIdentifier("appTabletSplitSwitch")
      DesignDivider()
      DesignToggleRow(title: TouchOneHandedSidePanelPreference.title, info: TouchOneHandedSidePanelPreference.subtitle,
                      isOn: Binding(get: { oneHandSidePad }, set: { saveOneHandSidePad($0) }))
        .accessibilityIdentifier("appOneHandSidePadSwitch")
    }
  }

  /// 「分离式键盘」的标题，与 Android 和鸿蒙的设置页相同（`touch-split-keyboard-rows.tsx`）。
  static let splitKeyboardTitle = "分离式键盘"
  /// iPhone 那一行的说明：后一句与 Android、鸿蒙的说明相同，前面写 iPhone 自己的生效条件。
  static let phoneSplitKeyboardSubtitle = "仅在 iPhone 横屏时生效：26 键和韩文键盘分成左右两半，方便双手握持时用拇指输入"

  /// 打开写 `number_pad`，关掉写 `off`（client-core 存成缺键）；文档没接受时页面回到文档里的值，并在「布局」一组下面提示没保存上。「恢复默认」不动它：它不是这一页的间距或高度。
  private func saveOneHandSidePad(_ enabled: Bool) {
    saveFailed = !TouchOneHandedSidePanelPreference.save(enabled ? .numberPad : .off)
    oneHandSidePad = saveFailed ? TouchOneHandedSidePanelPreference.load() == .numberPad : enabled
  }

  private var resetGroup: some View {
    DesignGroup(footer: "把这一页的间距、高度、中/英键和分离式键盘恢复成默认值。") {
      Button {
        saveFailed = !KeyboardLayoutPreference.resetGeometry()
        readPreferences()
      } label: {
        Text("恢复默认").font(.system(size: 17)).foregroundStyle(MetasequoiaTheme.danger)
          .padding(.vertical, 8)
          .padding(.horizontal, 20)
          .frame(maxWidth: .infinity, minHeight: 52, alignment: .leading)
          .contentShape(Rectangle())
      }
      .buttonStyle(PressFillButtonStyle())
      .accessibilityIdentifier("appResetKeyboardSettings")
    }
  }

  private var moreGroup: some View {
    DesignGroup(title: "更多") {
      NavigationLink(destination: CandidateOptionsSettingsView()) {
        DesignNavRowLabel(title: "候选栏", info: "字号、选中效果、预编辑和候选内容")
      }
      .buttonStyle(PressFillButtonStyle())
      .accessibilityIdentifier("candidateOptionsSettingsLink")
      DesignDivider()
      NavigationLink(destination: KeyboardToolbarSettingsView()) {
        DesignNavRowLabel(title: "键盘工具栏", info: "键盘顶部显示哪些按钮")
      }
      .buttonStyle(PressFillButtonStyle())
      .accessibilityIdentifier("keyboardToolbarSettingsLink")
    }
  }

  // MARK: - 行

  /// 设计稿的行内滑块行（110pt 轨道，regular 宽度下 160pt，外加 46pt 数值列）。松开滑块后才写入：滑块每帧都会回报，而每次写入都要拿共享文档的锁。
  private func sliderRow(
    _ title: String,
    value: Binding<Double>,
    range: ClosedRange<Double>,
    identifier: String,
    field: Field,
    format: @escaping (Double) -> String = { String(format: "%.1f", $0) }
  ) -> some View {
    InlineSliderRow(title: title, value: value, range: range, identifier: identifier, format: format) { save(field) }
  }

  // MARK: - 存储

  /// 当前方案所属的一组键盘，只留本版本提供的：全拼按 Android 的顺序有 26 键、18 键、14 键和 9 键，日语有 26 键和 9 键。双拼的 14 键、18 键布局单独由上面的行保存，避免切换方案时丢掉双拼 profile。
  static func layoutChoices(_ scheme: ChineseInputScheme) -> [(title: String, scheme: ChineseInputScheme, identifier: String)]? {
    let choices: [(title: String, scheme: ChineseInputScheme, identifier: String)]
    switch scheme {
    case .quanpin, .eighteenKey, .fourteenKey, .nineKey:
      choices = [("26 键", .quanpin, "chineseKeyboard26Key"), ("18 键", .eighteenKey, "chineseKeyboard18Key"),
                 ("14 键", .fourteenKey, "chineseKeyboard14Key"),
                 ("9 键", .nineKey, "chineseKeyboard9Key")]
    case .japanese, .japaneseNineKey:
      choices = [("26 键", .japanese, "chineseKeyboard26Key"), ("9 键", .japaneseNineKey, "chineseKeyboard9Key")]
    default:
      return nil
    }
    return choices.filter { $0.scheme.isOfferedByEdition }
  }

  /// 把存储的点数调整量换算成键盘自己的键盘高度条在竖屏下显示的百分比：同一个 `KeyboardHeightPercent` 公式，作用于本设备在当前行距下的按键区；数字行与 Tab 键打开且布局带数字行时，按带数字行的全宽 iPad 键盘计算。
  private func heightPercent(_ adjustment: Double) -> String {
    let tablet = UIDevice.current.userInterfaceIdiom == .pad
    let keyBlock = KeyboardHeightPercent.portraitKeyBlockHeight(
      tablet: tablet, numberRow: tablet && tabletFullKeys && drawsNumberRow, rowSpacing: CGFloat(rowSpacing),
      phoneNumberRow: !tablet && drawsPhoneNumberRow)
    return "\(KeyboardHeightPercent.percent(adjustment: CGFloat(adjustment), keyBlock: keyBlock))%"
  }

  /// 选中正在使用的排列不写入任何东西；写入被拒绝时这一行停留在已存储的方案上。
  private func selectScheme(_ next: ChineseInputScheme) {
    guard next != scheme else { return }
    saveFailed = !InputSchemePreference.select(next)
    readPreferences()
  }

  private func selectWubiLayout(_ next: TouchWubiLayoutPreference.Layout) {
    guard next != wubiLayout else { return }
    saveFailed = !TouchWubiLayoutPreference.save(next)
    if saveFailed {
      wubiLayout = TouchWubiLayoutPreference.layout(in: MetasequoiaInputSessionBridge.loadSharedPreferences())
    } else {
      wubiLayout = next
    }
  }

  private var currentHapticProfile: KeyboardHapticProfile {
    KeyboardHapticProfile(
      strength: KeyboardHapticStrength(rawValue: hapticStrength) ?? .medium,
      customEnabled: customHapticsEnabled,
      customIntensity: customHapticIntensity,
      customSharpness: customHapticSharpness,
      richHaptics: richHapticsEnabled,
      dualPulse: hapticDualPulseEnabled
    )
  }

  private func applyHapticPreset(_ preset: KeyboardHapticStrength) {
    customHapticsEnabled = false
    let feel = preset.canonicalFeel
    customHapticIntensity = feel.intensity
    customHapticSharpness = feel.sharpness
    hapticDualPulseEnabled = preset.defaultDualPulse
    let profile = KeyboardHapticProfile.preset(preset, richHaptics: richHapticsEnabled)
    if profile.usesCoreHaptics {
      previewHapticsEngine.warmUp(profile: profile)
    }
    previewHaptics(profile: profile, event: .key(.standard), isPreview: true)
  }

  private func updateCustomHapticFeel(intensity: Double, sharpness: Double, commit: Bool) {
    if KeyboardHapticStrength(rawValue: hapticStrength) == .system {
      hapticStrength = KeyboardHapticStrength.medium.rawValue
      hapticDualPulseEnabled = false
    }
    customHapticsEnabled = true
    customHapticIntensity = intensity
    customHapticSharpness = sharpness
  }

  private func previewHaptics(
    profile: KeyboardHapticProfile? = nil,
    event: KeyboardHapticsEngine.EventKind = .key(.standard),
    isPreview: Bool = true
  ) {
    guard hapticsEnabled else { return }
    let active = profile ?? currentHapticProfile
    if previewHapticsEngine.play(profile: active, event: event, isPreview: isPreview) {
      return
    }
    let generator = UIImpactFeedbackGenerator(style: active.fallbackImpactStyle)
    previewFeedback = generator
    if let intensity = active.fallbackImpactIntensity {
      generator.impactOccurred(intensity: intensity)
    } else {
      generator.impactOccurred()
    }
    generator.prepare()
  }

  private var currentSoundTuning: KeyboardSoundTuning {
    KeyboardSoundTuning(
      volumePercent: soundVolumePercent,
      pitchSemitones: soundPitchSemitones,
      pitchSpreadSemitones: soundPitchSpreadSemitones
    )
  }

  private var currentPianoSource: YKeySoundPianoSource {
    YKeySoundPianoSource(rawValue: soundPianoSourceRaw) ?? .recorded
  }

  private var currentPianoTone: YKeySoundPianoTone {
    YKeySoundPianoTone(rawValue: soundPianoToneRaw) ?? .mellow
  }

  private var isSystemSoundPack: Bool {
    YKeySoundCatalog.isSystemPack(keySoundPack)
  }

  private var currentSoundPackIsPiano: Bool {
    YKeySoundCatalog.builtIn(forPackID: keySoundPack)?.isPiano ?? false
  }

  private var currentSoundPackDisplayName: String {
    YKeySoundCatalog.displayName(forPackID: keySoundPack, pluginPacks: keySoundPacks ?? [])
  }

  private var currentSoundPackIsMelody: Bool {
    if let loaded = previewSoundPlayer.loaded, loaded.pack == keySoundPack {
      return loaded.isMelody
    }
    return keySoundPacks?.first(where: { $0.id == keySoundPack })?.isMelody ?? false
  }

  private var currentSoundPackFixedPitch: Bool {
    if let loaded = previewSoundPlayer.loaded, loaded.pack == keySoundPack {
      return loaded.isFixedPitch
    }
    if let builtIn = YKeySoundCatalog.builtIn(forPackID: keySoundPack) {
      return builtIn.fixedPitch
    }
    return currentSoundPackIsMelody
  }

  private var isDefaultSoundTuning: Bool {
    currentSoundTuning == .default
  }

  private var soundVolumeSlider: Binding<Double> {
    Binding(
      get: { Double(soundVolumePercent) },
      set: { next in
        let rounded = Int((next / 5.0).rounded()) * 5
        let clamped = Swift.min(KeyboardSoundTuning.maxVolumePercent, Swift.max(KeyboardSoundTuning.minVolumePercent, rounded))
        guard clamped != soundVolumePercent else { return }
        soundVolumePercent = clamped
        previewSound(keyClass: .standard, throttle: true)
      }
    )
  }

  private var soundPitchSlider: Binding<Double> {
    Binding(
      get: { soundPitchSemitones },
      set: { next in
        let rounded = next.rounded()
        let clamped = Swift.min(KeyboardSoundTuning.maxPitchSemitones, Swift.max(KeyboardSoundTuning.minPitchSemitones, rounded))
        guard clamped != soundPitchSemitones else { return }
        soundPitchSemitones = clamped
        previewSound(keyClass: .standard, throttle: true)
      }
    )
  }

  private var soundPitchSpreadSlider: Binding<Double> {
    Binding(
      get: {
        let ratio = soundPitchSpreadSemitones / KeyboardSoundTuning.maxPitchSpreadSemitones
        return ((ratio * 100.0) / 5.0).rounded() * 5.0
      },
      set: { percent in
        let snappedPercent = Swift.min(100.0, Swift.max(0.0, (percent / 5.0).rounded() * 5.0))
        let nextSpread = (snappedPercent / 100.0) * KeyboardSoundTuning.maxPitchSpreadSemitones
        guard abs(nextSpread - soundPitchSpreadSemitones) > 0.001 else { return }
        soundPitchSpreadSemitones = nextSpread
        previewSound(keyClass: .standard, throttle: true)
      }
    )
  }

  /// 写进共享文档的 `plugins.key_sound.pack` 并同步写入 App Group 镜像，键盘下次唤醒首帧即刻生效；写不进去时回到已存的选择。
  @discardableResult
  private func persistKeySoundPack(_ id: String) -> Bool {
    let saved = MetasequoiaInputSessionBridge.updateSharedPreferences { KeySoundPackPolicy.choose(id, document: &$0) }
    keySoundSaveFailed = !saved
    if saved {
      keySoundPack = id
      KeyboardFeedbackPreference.mirrorSoundPack(id)
      previewKeyClassCursor = 0
    } else if let loaded = MetasequoiaInputSessionBridge.loadSharedPreferences() {
      let persisted = KeySoundPackPolicy.selectedPack(in: loaded)
      keySoundPack = persisted
      KeyboardFeedbackPreference.mirrorSoundPack(persisted)
    } else if let mirrored = KeyboardFeedbackPreference.mirroredSoundPack {
      keySoundPack = mirrored
    }
    return saved
  }

  private func reloadPianoSoundPreview() {
    guard currentSoundPackIsPiano, soundEnabled else { return }
    previewSoundPlayer.want(keySoundPack, pianoSource: currentPianoSource, pianoTone: currentPianoTone) {
      previewSoundPlayer.play(keyClass: .standard, keyText: "1", secure: false, tuning: currentSoundTuning)
    }
  }

  private func previewNextSoundSample() {
    let keyClass: KeySoundClass
    if currentSoundPackIsMelody || currentSoundPackIsPiano {
      keyClass = .standard
    } else {
      let order: [KeySoundClass] = [.standard, .space, .enter, .backspace, .function]
      keyClass = order[previewKeyClassCursor % order.count]
      previewKeyClassCursor &+= 1
    }
    previewSound(keyClass: keyClass, throttle: false)
  }

  private func resetSoundTuning() {
    soundVolumePercent = KeyboardSoundTuning.defaultVolumePercent
    soundPitchSemitones = KeyboardSoundTuning.defaultPitchSemitones
    soundPitchSpreadSemitones = KeyboardSoundTuning.defaultPitchSpreadSemitones
    previewSound(keyClass: .standard, throttle: false)
  }

  private func previewSound(keyClass: KeySoundClass, throttle: Bool) {
    guard soundEnabled else { return }
    if isSystemSoundPack {
      UIDevice.current.playInputClick()
      return
    }
    let now = ProcessInfo.processInfo.systemUptime
    if throttle && now - lastSoundPreviewTime < 0.11 {
      return
    }
    lastSoundPreviewTime = now
    let tuning = currentSoundTuning
    if previewSoundPlayer.loaded?.pack == keySoundPack {
      if !previewSoundPlayer.play(keyClass: keyClass, secure: false, tuning: tuning) {
        KeySoundPackPreview.play(keySoundPack)
      }
    } else {
      previewSoundPlayer.want(keySoundPack, pianoSource: currentPianoSource, pianoTone: currentPianoTone) {
        if !previewSoundPlayer.play(keyClass: keyClass, secure: false, tuning: tuning) {
          KeySoundPackPreview.play(keySoundPack)
        }
      }
    }
  }

  /// 本机的按键音包：随包内置的和装在共享状态目录里的。读每个包的清单，在主线程之外调用。
  nonisolated static func installedKeySoundPacks() -> [KeySoundPackPolicy.Pack] {
    guard case .success(let value) = MetasequoiaInputSessionBridge.plugins(["operation": "catalog"]) else { return [] }
    return KeySoundPackPolicy.packs(inCatalog: value)
  }

  private var isDefaultSpacingAndHeight: Bool {
    abs(height) < 0.05
      && abs(keySpacing - 6.0) < 0.05
      && abs(rowSpacing - KeyboardLayoutPreference.defaultRowSpacing) < 0.05
  }

  private func resetSpacingAndHeight() {
    saveFailed = !KeyboardLayoutPreference.resetSpacingAndHeight()
    readPreferences()
  }

  /// The drags and sliders only move the preview while they run; the settled value is saved here, into the shared document the keyboard reloads. A save the document refuses puts the page back to what is stored.
  ///
  /// 只写动过的那一项：页面上其余的值可能已经过时（键盘里刚调过高度，这一页还停在后台），一起写回去就会把键盘里的调整盖掉。
  private func save(_ field: Field) {
    let saved = switch field {
    case .height: KeyboardLayoutPreference.saveGeometry(heightAdjustment: height)
    case .keySpacing: KeyboardLayoutPreference.saveGeometry(keySpacing: keySpacing)
    case .rowSpacing: KeyboardLayoutPreference.saveGeometry(rowSpacing: rowSpacing)
    }
    saveFailed = !saved
    if saveFailed { readPreferences() }
  }

  /// 「九键滑动输入数字」只在本版本提供拼音九键（触屏方案 `nine_key`）时列出。
  static var offersNineKeySwipeDigits: Bool { ChineseInputScheme.nineKey.isOfferedByEdition }

  /// 选项单里各项的无障碍标识。
  static func nineKeySwipeDigitsIdentifier(_ value: NineKeySwipeDigits) -> String {
    switch value {
    case .off: "appNineKeySwipeDigitsOff"
    case .up: "appNineKeySwipeDigitsUp"
    case .down: "appNineKeySwipeDigitsDown"
    }
  }

  /// 写用户点的那一项（包括关闭），写进共享偏好；写不进去时退回文档里的值。
  private func saveNineKeySwipeDigits(_ value: NineKeySwipeDigits) {
    saveFailed = !NineKeySwipeDigits.save(value)
    nineKeySwipeDigits = saveFailed ? NineKeySwipeDigits(in: MetasequoiaInputSessionBridge.loadSharedPreferences()) : value
  }

  private func saveBackspaceBySyllable(_ enabled: Bool) {
    saveFailed = !TouchBackspaceSyllablePreference.save(enabled)
    backspaceBySyllable = saveFailed
      ? TouchBackspaceSyllablePreference.isEnabled(in: MetasequoiaInputSessionBridge.loadSharedPreferences()) : enabled
  }

  private func saveTab(_ enabled: Bool) {
    saveFailed = !KeyboardLayoutPreference.saveTabShowsMoreCandidates(enabled)
    tabOpensCandidates = saveFailed
      ? KeyboardLayoutPreference.tabShowsMoreCandidates(MetasequoiaInputSessionBridge.loadSharedPreferences()) : enabled
  }

  private func saveQuickSymbols() {
    let symbols = KeyboardLayoutPreference.quickPunctuationSymbols(from: quickSymbols)
    guard KeyboardLayoutPreference.saveQuickPunctuationSymbols(symbols) else { saveFailed = true; return }
    quickSymbols = KeyboardLayoutPreference.quickPunctuationSymbols.joined()
  }

  private func readPreferences() {
    let preferences = MetasequoiaInputSessionBridge.loadSharedPreferences()
    // 文档里的选择（取不到时退回 App Group 镜像）就是键盘下次打开时用的方案。
    scheme = InputSchemePreference.current(in: preferences).scheme
    wubiLayout = TouchWubiLayoutPreference.layout(in: preferences)
    backspaceBySyllable = TouchBackspaceSyllablePreference.isEnabled(in: preferences)
    backspaceBySyllableGlideOnly = TouchBackspaceSyllablePreference.glideOnly
    keySpacing = KeyboardLayoutPreference.keySpacing
    rowSpacing = KeyboardLayoutPreference.rowSpacing
    height = KeyboardLayoutPreference.heightAdjustment
    skin = KeyboardTheme.reload(preferences)
    hideLanguageKey = KeyboardLayoutPreference.hideLanguageKey
    tabletFullKeys = KeyboardLayoutPreference.tabletFullKeys
    tabletSplit = KeyboardLayoutPreference.tabletSplit
    phoneSplit = KeyboardLayoutPreference.phoneLandscapeSplit
    glideTyping = KeyboardLayoutPreference.glideTyping
    bilingualGlide = KeyboardLayoutPreference.bilingualGlide
    cursorSwipe = KeyboardLayoutPreference.cursorSwipe
    swipeSymbols = KeyboardLayoutPreference.swipeSymbols
    swipeSymbolsDirection = KeyboardLayoutPreference.swipeSymbolsDirection
    letterCornerHints = KeyboardLayoutPreference.letterCornerHints
    spaceVoice = KeyboardLayoutPreference.spaceVoice
    touchTargetTolerance = KeyboardLayoutPreference.touchTargetTolerance
    adaptiveTouchOffset = KeyboardLayoutPreference.adaptiveTouchOffset
    TouchOffsetTrainer.shared.reload()
    touchOffsetSamples = TouchOffsetTrainer.shared.totalSampleCount
    spaceCursorSensitivity = KeyboardLayoutPreference.spaceCursorSensitivity
    boardSwipeDismiss = KeyboardLayoutPreference.boardSwipeDismiss
    spaceSwipeCandidate = KeyboardLayoutPreference.spaceSwipeCandidate
    quickSymbols = KeyboardLayoutPreference.quickPunctuationSymbols.joined()
    let resolvedPack = KeySoundPackPolicy.resolvedSelectedPack(
      in: preferences,
      mirrored: KeyboardFeedbackPreference.mirroredSoundPack
    )
    keySoundPack = resolvedPack
    if preferences != nil {
      KeyboardFeedbackPreference.mirrorSoundPack(resolvedPack)
    }
    if soundEnabled {
      previewSoundPlayer.want(keySoundPack, pianoSource: currentPianoSource, pianoTone: currentPianoTone)
    }
    // The document is what the keyboard will use, including a value synced from another device that no keyboard has mirrored into the App Group yet.
    guard let preferences else { return }
    tabOpensCandidates = KeyboardLayoutPreference.tabShowsMoreCandidates(preferences)
    oneHandSidePad = TouchOneHandedSidePanel(in: preferences) == .numberPad
    // 文档是权威：先抄进 App Group，再从 App Group 读回页面，两边才是同一个值。
    KeyboardLayoutPreference.mirrorGeometry(preferences)
    quickSymbols = KeyboardLayoutPreference.quickPunctuationSymbols.joined()
    keySpacing = KeyboardLayoutPreference.keySpacing
    rowSpacing = KeyboardLayoutPreference.rowSpacing
    height = KeyboardLayoutPreference.heightAdjustment
    NineKeySwipeDigits.mirror(preferences)
    nineKeySwipeDigits = NineKeySwipeDigits(in: preferences)
    TouchKeyLayoutStyle.mirror(preferences)
    keyLayoutStyle = TouchKeyLayoutStyle.mirrored
  }
}

/// 键盘页的一行行内滑块：标题、短轨道和格式化后的数值，布局同 DesignSliderRow，但会回报拖动结束，让页面每次手势只保存一次。
private struct InlineSliderRow: View {
  let title: String
  @Binding var value: Double
  let range: ClosedRange<Double>
  let identifier: String
  let format: (Double) -> String
  let commit: () -> Void
  @Environment(\.horizontalSizeClass) private var widthClass

  init(title: String, value: Binding<Double>, range: ClosedRange<Double>, identifier: String,
       format: @escaping (Double) -> String, commit: @escaping () -> Void) {
    self.title = title
    _value = value
    self.range = range
    self.identifier = identifier
    self.format = format
    self.commit = commit
  }

  var body: some View {
    HStack(spacing: 12) {
      Text(title).font(.system(size: 17)).foregroundStyle(.primary)
      Spacer(minLength: 8)
      HStack(spacing: 8) {
        Slider(value: $value, in: range) { Text(title) } onEditingChanged: { editing in
          if !editing { commit() }
        }
        .tint(MetasequoiaTheme.accent)
        .frame(width: widthClass == .regular ? 160 : 110)
        .accessibilityValue(format(value))
        .accessibilityIdentifier(identifier)
        Text(format(value)).designSubtext()
          .monospacedDigit().lineLimit(1).minimumScaleFactor(0.8)
          .frame(width: 46, alignment: .trailing)
          .accessibilityHidden(true)
      }
    }
    .padding(.vertical, 8)
    .padding(.horizontal, 20)
    .frame(maxWidth: .infinity, minHeight: 52, alignment: .leading)
  }
}

/// 设置 App 里试听一个按键音包：播放它的普通键样本。用系统声音（`AudioServicesPlaySystemSound`）而不是 `AVAudioPlayer`：App 的音频会话属于语音输入的录音服务（`VoiceSessionService`），试听不能去改它的类别；系统声音不碰会话，跟随静音模式，与正在播放的音乐混音。所以试听的音量是系统提示音的音量，不按 `plugins.key_sound.volume` 缩放。
private enum KeySoundPackPreview {
  static func play(_ pack: String) {
    Task.detached(priority: .userInitiated) {
      guard case .success(let value) = MetasequoiaInputSessionBridge.keySoundPack(pack),
            let samples = KeySoundPackPolicy.Samples(pack: pack, value: value) else { return }
      var sound: SystemSoundID = 0
      guard AudioServicesCreateSystemSoundID(samples.standard as CFURL, &sound) == kAudioServicesNoError else { return }
      AudioServicesPlaySystemSoundWithCompletion(sound) { AudioServicesDisposeSystemSoundID(sound) }
    }
  }
}

/// 按键动效交互试按条：直接复用 `KeyboardPressTransformSpec` 与邻键位移算法，点击字母、空格左右侧或退格即可直观感受不同风格。
private struct KeyboardPressMotionPreviewStrip: View {
  private struct DemoKey: Identifiable {
    let id: Int
    let title: String
    let role: KeySoundClass
    let weight: CGFloat
    let isSymbol: Bool
  }

  private static let keys: [DemoKey] = [
    DemoKey(id: 0, title: "Q", role: .standard, weight: 1.0, isSymbol: false),
    DemoKey(id: 1, title: "W", role: .standard, weight: 1.0, isSymbol: false),
    DemoKey(id: 2, title: "E", role: .standard, weight: 1.0, isSymbol: false),
    DemoKey(id: 3, title: "空格", role: .space, weight: 2.5, isSymbol: false),
    DemoKey(id: 4, title: "delete.left", role: .backspace, weight: 1.25, isSymbol: true),
  ]

  let style: KeyboardPressStyle
  let neighborNudgeEnabled: Bool
  let accentColor: Color
  let onPressRole: (KeySoundClass) -> Void

  @Environment(\.colorScheme) private var colorScheme
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @State private var pressedIndex: Int?
  @State private var pressedTouchX: CGFloat = 0

  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      HStack(spacing: 6) {
        Text("试按预览")
          .font(.system(size: 13, weight: .medium))
          .foregroundStyle(.secondary)
        Spacer(minLength: 8)
        Text(style.title)
          .font(.system(size: 12, weight: .medium))
          .foregroundStyle(accentColor)
      }
      GeometryReader { proxy in
        let spacing: CGFloat = 6
        let totalWeight = Self.keys.reduce(CGFloat(0)) { $0 + $1.weight }
        let usableWidth = max(120, proxy.size.width - spacing * CGFloat(Self.keys.count - 1))
        let unitWidth = usableWidth / totalWeight
        let keyHeight: CGFloat = 42
        HStack(spacing: spacing) {
          ForEach(Self.keys) { item in
            let width = unitWidth * item.weight
            demoKeyView(item, size: CGSize(width: width, height: keyHeight))
          }
        }
      }
      .frame(height: 44)
      Text(style.summary + "；点按空格左右两侧可体验偏心下压倾角。")
        .font(.system(size: 12))
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
    }
    .padding(.vertical, 12)
    .padding(.horizontal, 20)
    .accessibilityElement(children: .contain)
    .accessibilityIdentifier("keyboardPressMotionPreviewStrip")
  }

  @ViewBuilder
  private func demoKeyView(_ item: DemoKey, size: CGSize) -> some View {
    let isPressed = pressedIndex == item.id
    let spec = KeyboardPressTransformSpec.resolve(
      style: style,
      keySize: size,
      role: item.role,
      normalizedTouchX: isPressed ? pressedTouchX : 0
    )
    let nudgeX: CGFloat = {
      guard !reduceMotion, neighborNudgeEnabled, let active = pressedIndex, active != item.id else { return 0 }
      let distance = abs(item.id - active)
      guard distance <= 2 else { return 0 }
      return KeyboardPressTransformSpec.neighborNudgeOffset(
        style: style,
        distance: distance,
        direction: item.id < active ? -1 : 1
      )
    }()

    let scaleX: CGFloat = (!reduceMotion && isPressed) ? spec.scaleX : 1
    let scaleY: CGFloat = (!reduceMotion && isPressed) ? spec.scaleY : 1
    let offsetX: CGFloat = reduceMotion ? 0 : (isPressed ? spec.translateX : nudgeX)
    let offsetY: CGFloat = (!reduceMotion && isPressed) ? spec.translateY : 0
    let tiltY: CGFloat = (!reduceMotion && isPressed) ? spec.tiltYRadians : 0
    let shadeAlpha: CGFloat = isPressed ? spec.shadeOpacity : 0
    let glowAlpha: CGFloat = isPressed ? spec.glowOpacity : 0
    let rimAlpha: CGFloat = isPressed ? spec.rimOpacity : 0
    let shadowCollapse: CGFloat = isPressed ? spec.shadowCollapseFactor : 0
    let baseFill: Color = colorScheme == .dark
      ? Color(white: item.role == .backspace ? 0.24 : 0.30)
      : (item.role == .backspace ? Color(white: 0.86) : Color.white)
    let shadeColor: Color = colorScheme == .dark ? .white : .black
    let rimColor: Color = colorScheme == .dark ? .white.opacity(0.65) : accentColor.opacity(0.45)

    let releaseAnim: Animation? = reduceMotion
      ? nil
      : (spec.releaseDamping < 0.999
        ? .spring(response: max(0.16, spec.releaseDuration), dampingFraction: spec.releaseDamping)
        : .easeOut(duration: max(0.06, spec.releaseDuration)))

    ZStack {
      RoundedRectangle(cornerRadius: 8.5, style: .continuous)
        .fill(baseFill)
        .shadow(
          color: Color.black.opacity(colorScheme == .dark ? 0.45 : 0.22),
          radius: 1.8 * (1 - 0.45 * shadowCollapse),
          x: 0,
          y: 1.5 * (1 - 0.70 * shadowCollapse)
        )
      if glowAlpha > 0.001 {
        let spotX = min(0.82, max(0.18, 0.5 + (isPressed ? pressedTouchX : 0) * 0.24))
        RoundedRectangle(cornerRadius: 8.5, style: .continuous)
          .fill(
            RadialGradient(
              colors: [
                Color.white.opacity(colorScheme == .dark ? 0.55 : 0.90),
                accentColor.opacity(0.22),
                Color.clear,
              ],
              center: UnitPoint(x: spotX, y: 0.36),
              startRadius: 2,
              endRadius: max(size.width, size.height) * 0.75
            )
          )
          .opacity(glowAlpha)
      }
      RoundedRectangle(cornerRadius: 8.5, style: .continuous)
        .fill(shadeColor.opacity(shadeAlpha))
      if rimAlpha > 0.001 {
        RoundedRectangle(cornerRadius: 8.5, style: .continuous)
          .stroke(rimColor, lineWidth: 0.85)
          .opacity(rimAlpha)
      }
      if item.isSymbol {
        Image(systemName: item.title)
          .font(.system(size: 16, weight: .regular))
          .foregroundStyle(.primary)
      } else {
        Text(item.title)
          .font(.system(size: item.role == .space ? 13 : 17, weight: .regular))
          .foregroundStyle(item.role == .space ? .secondary : .primary)
      }
    }
    .frame(width: size.width, height: size.height)
    .scaleEffect(x: scaleX, y: scaleY)
    .offset(x: offsetX, y: offsetY)
    .rotation3DEffect(.radians(tiltY), axis: (x: 0, y: 1, z: 0), perspective: 0.45)
    .animation(isPressed ? nil : releaseAnim, value: isPressed)
    .animation(reduceMotion ? nil : .spring(response: 0.18, dampingFraction: 0.78), value: nudgeX)
    .contentShape(Rectangle())
    .gesture(
      DragGesture(minimumDistance: 0)
        .onChanged { value in
          let normalized = size.width > 1 ? min(1, max(-1, (value.location.x / size.width) * 2 - 1)) : 0
          if pressedIndex != item.id {
            pressedTouchX = normalized
            pressedIndex = item.id
            onPressRole(item.role)
          } else if item.role == .space {
            pressedTouchX = normalized
          }
        }
        .onEnded { _ in
          if pressedIndex == item.id {
            pressedIndex = nil
            pressedTouchX = 0
          }
        }
    )
    .accessibilityLabel("试按 \(item.isSymbol ? "删除" : item.title)")
    .accessibilityAddTraits(.isButton)
  }
}
