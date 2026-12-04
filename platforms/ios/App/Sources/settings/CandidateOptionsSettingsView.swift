import SwiftUI
import UIKit
import CoreFoundation

/// 候选栏：候选字号、字体、每页候选数、拼写时候选栏显示什么，以及中文候选里混入哪些内容（云候选、英文、符号、emoji、颜文字、以词定字）。
///
/// Like the punctuation page, these live only in the shared preference document, nested under `quanpin`, `word_character` and `mixed_input`, so each write merges one field into its object and leaves the rest of the object as stored. Cloud candidates are the exception: an iOS-only switch in the App Group (see CloudCandidatePreference). The keyboard hands a change to its live session the next time it appears. The candidate package, mode and colours are part of the custom theme and live on the 主题 page (CustomThemeCandidateSection).
///
/// 设计稿里的候选栏高度由「候选栏大小」（`candidate_scale_percent`）承担：候选栏连同字号、空闲时占同一行的工具栏一起缩放（#10137）。翻页一行没有做：键盘没有翻页按钮，扩展也拿不到可用来翻页的硬件按键。
struct CandidateOptionsSettingsView: View {
  @State private var multilingualEnabled = false
  @State private var multilingualLanguages = ["chinese", "english", "japanese"]
  @State private var mixedEnabled = true
  @State private var firstPageCount = 1
  @State private var english = true
  @State private var minimumPrefix = 5
  @State private var emoji = false
  @State private var kaomoji = false
  @State private var symbols = true
  @State private var wordCharacter = true
  @AppStorage(CloudCandidatePreference.key, store: CloudCandidatePreference.defaults)
  private var cloudCandidates = false
  @AppStorage(CandidatePageSizePreference.key, store: CandidatePageSizePreference.defaults)
  private var pageSize = CandidatePageSizePreference.defaultSize
  @AppStorage(CandidateTransitionPreference.key, store: CandidateTransitionPreference.defaults)
  private var candidateTransitionRaw = CandidateTransitionPreference.defaultStyle.rawValue
  @State private var selectionConfig = CandidateSelectionPreference.current
  @State private var spellingSelectionConfig = SpellingSelectionPreference.current
  @AppStorage(EnglishSuggestionsPreference.enabledKey, store: EnglishSuggestionsPreference.defaults)
  private var englishSuggestions = true
  @State private var candidateSize = CandidateFontPreference.defaultCandidateSize
  @State private var preeditSize = CandidateFontPreference.defaultPreeditSize
  @State private var scalePercent = CandidateFontPreference.defaultScalePercent
  @State private var fontFamily = CandidateFontPreference.defaultFamily
  @State private var englishFamily: String?
  @State private var fontFamilies: [String] = []
  @State private var saveFailed = false
  @State private var cloudRecipient = "Google input-tools（inputtools.google.com）"
  /// A docked iPad keyboard has room for larger candidates than a phone strip; the keyboard applies the same limits when it draws.
  private let tablet = UIDevice.current.userInterfaceIdiom == .pad

  var body: some View {
    ScrollView {
      VStack(spacing: 28) {
        DesignGroup(title: "候选栏") {
          DesignSliderRow(title: "候选字号", value: fontSizeSlider, range: sliderRange, step: 1,
                          identifier: "candidateFontSize") { "\(Int($0))px" }
          DesignDivider()
          // 与 Android、鸿蒙同一范围和说法（#10137）：候选栏和空闲时占同一行的工具栏一起缩放，按键不动。
          DesignSliderRow(title: "候选栏大小", info: "候选字和工具栏一起缩放，按键大小不变", value: scaleSlider,
                          range: Double(CandidateFontPreference.scaleRange.lowerBound)...Double(CandidateFontPreference.scaleRange.upperBound),
                          step: Double(CandidateFontPreference.scaleStep), identifier: "candidateScale") { "\(Int($0))%" }
          DesignDivider()
          DesignSelectRow(
            title: "候选词切换动画",
            info: "输入或删改拼音时候选栏词语更新的过渡动画；开启系统「减弱动态效果」时自动改为轻柔淡入。",
            options: CandidateTransitionStyle.allCases.map {
              DesignOption(title: $0.title, value: $0, identifier: "candidateTransition-\($0.rawValue)")
            },
            selection: candidateTransitionBinding,
            sheetTitle: "候选词切换动画",
            identifier: "candidateTransitionStyle"
          )
          DesignDivider()
          CandidateTransitionPreviewRow(
            style: candidateTransitionStyle,
            selectionConfig: selectionConfig,
            spellingSelectionConfig: spellingSelectionConfig.followsCandidate
              ? nil
              : spellingSelectionConfig.resolvedConfiguration(fallback: selectionConfig)
          )
          DesignDivider()
          CandidateSelectionSettingsSection(
            config: $selectionConfig,
            spellingConfig: $spellingSelectionConfig,
            estimatedBarHeight: estimatedCandidateBarHeight
          )
        }

        DesignGroup(title: "字体") {
          stepperRow("编码字号", value: "\(preeditSize)", binding: storedTop(CandidateFontPreference.preeditKey, $preeditSize),
                     in: CandidateFontPreference.preeditRange(tablet: tablet), identifier: "candidatePreeditFontSize") {
            Text("shui'shan").font(Font(CandidateFontPreference.font(
              .subheadline, scale: CGFloat(preeditSize) / CGFloat(CandidateFontPreference.defaultPreeditSize))))
              .foregroundStyle(MetasequoiaTheme.sub)
          }
          DesignDivider()
          NavigationLink {
            CandidateFontFamilyList(title: "中文字体", selection: fontFamily, none: nil) { family in
              write { $0[CandidateFontPreference.familyKey] = family ?? CandidateFontPreference.defaultFamily }
            }
          } label: {
            DesignNavRowLabel(title: "中文字体", value: familyTitle(fontFamily))
          }
          .buttonStyle(PressFillButtonStyle())
          .accessibilityIdentifier("candidateFontFamily")
          DesignDivider()
          NavigationLink {
            CandidateFontFamilyList(title: "英文字体", selection: englishFamily, none: "跟随中文字体") { family in
              write { $0[CandidateFontPreference.englishFamilyKey] = family }
            }
          } label: {
            DesignNavRowLabel(title: "英文字体", value: englishFamily.map(familyTitle) ?? "跟随中文字体")
          }
          .buttonStyle(PressFillButtonStyle())
          .accessibilityIdentifier("candidateEnglishFont")
        }

        DesignGroup(title: "每页候选数") {
          stepperRow("每页候选数", value: "\(CandidatePageSizePreference.clamped(pageSize))",
                     binding: Binding(get: { CandidatePageSizePreference.clamped(pageSize) },
                                      set: { pageSize = CandidatePageSizePreference.clamped($0) }),
                     in: CandidatePageSizePreference.range, identifier: "candidatePageSize",
                     info: "编号的候选个数，其余的展开候选面板查看")
        }

        if MSIMEAppEdition.offers("quanpin") {
          DesignGroup(title: "连续多语言输入", info: "至少选择两种可用语言。日文使用已有词典，未安装或准备中时暂不参与。") {
            DesignToggleRow(title: "连续多语言输入（实验）", info: "开启候选混输后，在全拼 26 键中连续输入所选语言的编码；完整中文优先，混合结果作为备选",
                            isOn: stored("multilingual_input", "enabled", $multilingualEnabled))
              .accessibilityIdentifier("multilingualInputEnabled")
            ForEach([("chinese", "中文"), ("english", "英文"), ("japanese", "日文")], id: \.0) { language, title in
              DesignDivider()
              DesignToggleRow(title: "连续输入：\(title)", isOn: multilingualLanguage(language))
                .accessibilityIdentifier("multilingualInput.\(language)")
                .disabled(!multilingualEnabled)
            }
          }
        }

        DesignGroup(title: "候选内容", footer: saveFailed ? SettingsSaveFailure.message : nil) {
          // 副标题就是隐私说明：只有打开这个开关，输入的编码才会离开设备。
          DesignToggleRow(title: "云候选", info: "仅将当前拼写发送给 \(cloudRecipient)，不发送已上屏内容、词库或历史；需允许完全访问",
                          isOn: $cloudCandidates)
            .accessibilityIdentifier("cloudCandidates")
          DesignDivider()
          NavigationLink {
            CloudCandidateServiceSettingsView()
          } label: {
            DesignNavRowLabel(title: "云候选服务", value: cloudRecipient)
          }
          .buttonStyle(PressFillButtonStyle())
          .accessibilityIdentifier("cloudCandidateService")
          DesignDivider()
          DesignToggleRow(title: "英文单词提示", info: "英文输入时提示常用单词，点选补全", isOn: $englishSuggestions)
            .accessibilityIdentifier("englishSuggestions")
          DesignDivider()
          DesignToggleRow(title: "候选混输", info: "关闭后保留各项设置，再开启时恢复",
                          isOn: stored("mixed_input", "enabled", $mixedEnabled))
            .accessibilityIdentifier("mixedInputEnabled")
          DesignDivider()
          // 候选混输关着时下面几行变灰，但「?」仍能点开：用行的 `enabled`，不要对整行用 `.disabled`（那会连「?」一起禁用）。
          DesignToggleRow(title: "中英混输", info: "中文输入时在候选中补充英文单词", enabled: mixedEnabled,
                          isOn: stored("mixed_input", "english", $english))
            .accessibilityIdentifier("mixedEnglish")
          DesignDivider()
          stepperRow("触发字母数", value: "\(minimumPrefix)", binding: stored("mixed_input", "minimum_prefix", $minimumPrefix),
                     in: 1...8, identifier: "mixedEnglishMinimumPrefix", info: "达到此长度后补全英文；26 键中更短的完整词仍可选",
                     enabled: mixedEnabled && english)
          DesignDivider()
          stepperRow("首页英文候选数", value: "\(firstPageCount)",
                     binding: stored("mixed_input", "first_page_count", $firstPageCount),
                     in: 1...3, identifier: "mixedEnglishFirstPageCount", info: "首页有空间时优先排列的英文候选数",
                     enabled: mixedEnabled && english)
          DesignDivider()
          DesignToggleRow(title: "符号混输", info: "打出符号的名称时在候选中加入对应符号，如「正负」后面是 ±", enabled: mixedEnabled,
                          isOn: stored("mixed_input", "symbols", $symbols))
            .accessibilityIdentifier("mixedSymbols")
          DesignDivider()
          DesignToggleRow(title: "emoji 混输", info: "在候选中加入匹配的 emoji，紧跟在它描绘的那个词后面", enabled: mixedEnabled,
                          isOn: stored("mixed_input", "emoji", $emoji))
            .accessibilityIdentifier("mixedEmoji")
          DesignDivider()
          DesignToggleRow(title: "颜文字混输", info: "在候选中加入匹配的颜文字，排在同一个词的 emoji 之后", enabled: mixedEnabled,
                          isOn: stored("mixed_input", "kaomoji", $kaomoji))
            .accessibilityIdentifier("mixedKaomoji")
          DesignDivider()
          DesignToggleRow(title: "以词定字", info: "长按词语候选，只上屏首字或末字",
                          isOn: stored("word_character", "enabled", $wordCharacter))
            .accessibilityIdentifier("wordCharacter")
        }
      }
      .padding(.horizontal, 16)
      .padding(.top, 16)
      .padding(.bottom, 32)
    }
    .designCanvasBackground()
    .navigationTitle("候选栏").navigationBarTitleDisplayMode(.inline)
    .reloadOnAppearAndActive(reload)
  }

  private var candidateTransitionStyle: CandidateTransitionStyle {
    CandidateTransitionPreference.parse(candidateTransitionRaw)
  }

  private var candidateTransitionBinding: Binding<CandidateTransitionStyle> {
    Binding(
      get: { candidateTransitionStyle },
      set: { candidateTransitionRaw = $0.rawValue }
    )
  }

  /// 当前缩放比例下候选栏的估算高度（基准 44pt 随「候选栏大小」比例缩放），供「标识高度」滑块对齐实际范围。
  private var estimatedCandidateBarHeight: CGFloat {
    let base: CGFloat = tablet ? 48 : 44
    return (base * CGFloat(scalePercent) / 100.0).rounded()
  }

  private var sliderRange: ClosedRange<Double> {
    let range = CandidateFontPreference.candidateRange(tablet: tablet)
    return Double(range.lowerBound)...Double(range.upperBound)
  }

  /// The slider of dc.html L1991 over the same field and limits the stepper used; a drag writes the document once per whole step, not per frame.
  private var fontSizeSlider: Binding<Double> {
    let size = storedTop(CandidateFontPreference.candidateKey, $candidateSize)
    return Binding(get: { Double(candidateSize) }, set: { value in
      let rounded = Int(value.rounded())
      if rounded != candidateSize { size.wrappedValue = rounded }
    })
  }

  /// 「候选栏大小」滑块：拖动时每跨过一个步长写一次文档；回到 100% 时删掉这一项，与共享设置页和 Android 写缺省值的方式相同。
  private var scaleSlider: Binding<Double> {
    Binding(get: { Double(scalePercent) }, set: { value in
      let step = CandidateFontPreference.scaleStep
      let rounded = Int((value / Double(step)).rounded()) * step
      guard rounded != scalePercent, CandidateFontPreference.scaleRange.contains(rounded) else { return }
      scalePercent = rounded
      write {
        if rounded == CandidateFontPreference.defaultScalePercent {
          $0.removeValue(forKey: CandidateFontPreference.scaleKey)
        } else {
          $0[CandidateFontPreference.scaleKey] = rounded
        }
      }
    })
  }

  /// 带标题、说明「?」、当前值和步进器的一行，布局同 DesignKit 的行。
  private func stepperRow<Value: Strideable>(
    _ title: String, value: String, binding: Binding<Value>, in range: ClosedRange<Value>, identifier: String,
    info: String, enabled: Bool = true
  ) -> some View {
    stepperRow(title, value: value, binding: binding, in: range, identifier: identifier, info: info, enabled: enabled) {
      EmptyView()
    }
  }

  /// 同上，标题下面另画一段内容（例如编码字号的预览）；`info` 仍收进「?」。
  private func stepperRow<Value: Strideable, Detail: View>(
    _ title: String, value: String, binding: Binding<Value>, in range: ClosedRange<Value>, identifier: String,
    info: String? = nil, enabled: Bool = true, @ViewBuilder detail: () -> Detail
  ) -> some View {
    HStack(spacing: 12) {
      VStack(alignment: .leading, spacing: 2) {
        DesignInfoTitle(title: title, info: info)
        detail().fixedSize(horizontal: false, vertical: true)
      }
      Spacer(minLength: 8)
      Text(value).font(.system(size: 16)).foregroundStyle(MetasequoiaTheme.sub).monospacedDigit()
        .accessibilityHidden(true)
      // 不可用时只禁用步进器，标题旁的「?」照样能点开，与 `DesignToggleRow` 的 `enabled` 同一规则。
      Stepper(title, value: binding, in: range)
        .labelsHidden()
        .disabled(!enabled)
        .accessibilityValue(value)
        .accessibilityIdentifier(identifier)
    }
    .opacity(enabled ? 1 : DesignToggleRow.disabledOpacity)
    .padding(.vertical, 8)
    .padding(.horizontal, 20)
    .frame(maxWidth: .infinity, minHeight: 52, alignment: .leading)
  }

  /// A binding that merges one field into a nested object of the shared document; a refused write puts the stored value back.
  private func stored<Value>(_ object: String, _ key: String, _ state: Binding<Value>) -> Binding<Value> {
    SharedPreferenceBinding.nested(object, key: key, state: state) { saved in
      saveFailed = !saved
      if !saved { reload() }
    }
  }

  /// A family name, marked when this device does not have it and the keyboard therefore skips it.
  private func familyTitle(_ family: String) -> String {
    CandidateFontPreference.isInstalled(family) ? family : "\(family)（未安装）"
  }

  /// 修改一个语言时保留其它语言和未来字段；显式空列表不回退到默认值。
  private func multilingualLanguage(_ language: String) -> Binding<Bool> {
    Binding(get: { multilingualLanguages.contains(language) }, set: { selected in
      write {
        var multilingual = $0["multilingual_input"] as? [String: Any] ?? [:]
        var languages = multilingual["languages"] as? [String] ?? ["chinese", "english", "japanese"]
        languages.removeAll { $0 == language }
        if selected { languages.append(language) }
        multilingual["languages"] = languages
        $0["multilingual_input"] = multilingual
      }
    })
  }

  private func write(_ mutate: (inout [String: Any]) -> Void) {
    saveFailed = !MetasequoiaInputSessionBridge.updateSharedPreferences(mutate)
    reload()
  }

  /// A binding that writes one top-level field of the shared document; a refused write puts the stored value back.
  private func storedTop<Value>(_ key: String, _ state: Binding<Value>) -> Binding<Value> {
    SharedPreferenceBinding.topLevel(key, state: state) { saved in
      saveFailed = !saved
      if !saved { reload() }
    }
  }

  private func reload() {
    guard let preferences = MetasequoiaInputSessionBridge.loadSharedPreferences() else { return }
    let provider = preferences["cloud_candidate_provider"] as? [String: Any] ?? [:]
    if provider["source"] as? String == "custom", let endpoint = provider["endpoint"] as? String {
      cloudRecipient = URL(string: endpoint.replacingOccurrences(of: "{query}", with: "query"))?.host ?? "所选自定义服务"
    } else { cloudRecipient = "Google input-tools（inputtools.google.com）" }
    let multilingual = preferences["multilingual_input"] as? [String: Any] ?? [:]
    multilingualEnabled = multilingual["enabled"] as? Bool ?? false
    multilingualLanguages = multilingual["languages"] as? [String] ?? ["chinese", "english", "japanese"]
    let mixed = preferences["mixed_input"] as? [String: Any] ?? [:]
    mixedEnabled = mixed["enabled"] as? Bool ?? true
    firstPageCount = mixed["first_page_count"] as? Int ?? 1
    english = mixed["english"] as? Bool ?? english
    minimumPrefix = Self.minimumPrefix(mixed["minimum_prefix"]) ?? minimumPrefix
    emoji = mixed["emoji"] as? Bool ?? emoji
    kaomoji = mixed["kaomoji"] as? Bool ?? kaomoji
    symbols = Self.symbolsEnabled(mixed)
    candidateSize = CandidateFontPreference.candidateSize(in: preferences, tablet: tablet)
    preeditSize = CandidateFontPreference.preeditSize(in: preferences, tablet: tablet)
    scalePercent = CandidateFontPreference.scalePercent(in: preferences)
    fontFamily = preferences[CandidateFontPreference.familyKey] as? String ?? CandidateFontPreference.defaultFamily
    englishFamily = (preferences[CandidateFontPreference.englishFamilyKey] as? String).flatMap { $0.isEmpty ? nil : $0 }
    fontFamilies = CandidateFontPreference.families(in: preferences)
    wordCharacter = (preferences["word_character"] as? [String: Any])?["enabled"] as? Bool ?? wordCharacter
    selectionConfig = CandidateSelectionPreference.current
    spellingSelectionConfig = SpellingSelectionPreference.current
  }

  /// 符号混输（`mixed_input.symbols`）默认开，共享文档只在关掉时才写这个键，所以缺键读作开，不沿用页面上的旧值。
  static func symbolsEnabled(_ mixed: [String: Any]) -> Bool {
    mixed["symbols"] as? Bool ?? true
  }

  static func minimumPrefix(_ value: Any?) -> Int? {
    guard let number = value as? NSNumber,
          CFGetTypeID(number) != CFBooleanGetTypeID(),
          let integer = Int(number.stringValue),
          NSNumber(value: integer).compare(number) == .orderedSame,
          (1...8).contains(integer) else { return nil }
    return integer
  }
}

/// The font families this device has, each drawn in itself, for one of the candidate font fields. A name synced from another device that this one lacks stays listed at the top, so the page shows what the document says rather than silently picking something else.
private struct CandidateFontFamilyList: View {
  let title: String
  let selection: String?
  /// The title of the "no family" row, or nil when the field always names one; choosing it passes nil.
  let none: String?
  let choose: (String?) -> Void
  @Environment(\.dismiss) private var dismiss
  @State private var query = ""
  private let installed = UIFont.familyNames.sorted()

  var body: some View {
    List {
      if let none, query.isEmpty { row(none, family: nil, font: .body) }
      if let selection, !installed.contains(selection), query.isEmpty {
        Section {
          row(selection, family: selection, font: .body)
        } footer: {
          Text("此设备没有这个字体，键盘会跳过它。")
        }
      }
      Section {
        ForEach(installed.filter { query.isEmpty || $0.localizedCaseInsensitiveContains(query) }, id: \.self) { family in
          row(family, family: family, font: .custom(family, size: UIFont.preferredFont(forTextStyle: .body).pointSize,
                                                  relativeTo: .body))
        }
      }
    }
    .searchable(text: $query)
    .navigationTitle(title).navigationBarTitleDisplayMode(.inline)
  }

  private func row(_ title: String, family: String?, font: Font) -> some View {
    Button {
      choose(family)
      dismiss()
    } label: {
      HStack {
        Text(title).font(font).foregroundStyle(.primary)
        Spacer()
        if family == selection { Image(systemName: "checkmark").foregroundStyle(.tint) }
      }
    }
    .accessibilityAddTraits(family == selection ? .isSelected : [])
  }
}


/// 所有服务字段一次交给共享偏好保存，避免编辑尚未完成时覆盖有效配置。
private struct CloudCandidateServiceSettingsView: View {
  @State private var source = "google"
  @State private var endpoint = ""
  @State private var method = "GET"
  @State private var headers = "{}"
  @State private var bodyTemplate = ""
  @State private var responseFormat = "candidates"
  @State private var responsePath = ""
  @State private var timeout = ""
  @State private var cacheEnabled = true
  @State private var saveFailed = false
  @Environment(\.dismiss) private var dismiss

  var body: some View {
    Form {
      Section {
        Picker("云候选来源", selection: $source) {
          Text("Google input-tools").tag("google")
          Text("自定义 HTTP 接口").tag("custom")
        }
        .accessibilityIdentifier("cloudCandidateSource")
      } footer: {
        Text("只发送当前正在组的拼写，不发送已上屏内容、词库或历史。配置和凭据只保存在本机。")
      }
      if source == "custom" {
        Section("HTTP 请求") {
          TextField("接口地址（GET 用 {query}）", text: $endpoint)
            .accessibilityIdentifier("cloudCandidateEndpoint")
          Picker("请求方法", selection: $method) {
            Text("GET").tag("GET"); Text("POST").tag("POST")
          }
          Text("请求头（JSON，例如 Authorization）").font(.caption)
          TextEditor(text: $headers).frame(minHeight: 80)
            .accessibilityIdentifier("cloudCandidateHeaders")
          if method == "POST" {
            Text("请求体模板（JSON，字符串中的 {query} 自动转义替换）").font(.caption)
            TextEditor(text: $bodyTemplate).frame(minHeight: 100)
              .accessibilityIdentifier("cloudCandidateBodyTemplate")
          }
        }
        Section("响应") {
          Picker("响应格式", selection: $responseFormat) {
            Text("标准 candidates 数组").tag("candidates")
            Text("Google input-tools").tag("google")
            Text("JSON 路径").tag("json_path")
          }
          if responseFormat == "json_path" {
            TextField("JSON 路径，例如 data.0", text: $responsePath)
              .accessibilityIdentifier("cloudCandidateResponsePath")
          }
        }
      }
      Section {
        TextField("超时（毫秒）", text: $timeout).keyboardType(.numberPad)
          .accessibilityIdentifier("cloudCandidateTimeout")
        Toggle("缓存云候选", isOn: $cacheEnabled)
      } footer: {
        Text("超时范围由共享层校验（100–10000 毫秒）。缓存仅留在本机内存，各来源独立；无结果缓存 60 秒。公网地址使用 HTTPS，本机服务可用 HTTP。")
      }
      if saveFailed { Text("保存失败，请检查接口地址、请求头 JSON、请求体模板、响应路径和超时。").foregroundStyle(.red) }
    }
    .textInputAutocapitalization(.never).autocorrectionDisabled()
    .navigationTitle("云候选服务").navigationBarTitleDisplayMode(.inline)
    .toolbar {
      ToolbarItem(placement: .topBarTrailing) { Button("保存", action: save) }
    }
    .onAppear(perform: load)
  }

  private func load() {
    guard let preferences = MetasequoiaInputSessionBridge.loadSharedPreferences(),
          let provider = preferences["cloud_candidate_provider"] as? [String: Any] else { return }
    source = provider["source"] as? String ?? source
    endpoint = provider["endpoint"] as? String ?? endpoint
    method = provider["method"] as? String ?? method
    headers = provider["headers_json"] as? String ?? headers
    bodyTemplate = provider["body_template"] as? String ?? bodyTemplate
    responseFormat = provider["response_format"] as? String ?? responseFormat
    responsePath = provider["response_path"] as? String ?? responsePath
    timeout = (provider["timeout_ms"] as? NSNumber)?.stringValue ?? timeout
    cacheEnabled = provider["cache_enabled"] as? Bool ?? cacheEnabled
  }

  private func save() {
    guard let milliseconds = Int(timeout) else { saveFailed = true; return }
    let provider: [String: Any] = ["source": source, "endpoint": endpoint, "method": method,
      "headers_json": headers, "body_template": bodyTemplate, "response_format": responseFormat,
      "response_path": responsePath, "timeout_ms": milliseconds, "cache_enabled": cacheEnabled]
    saveFailed = !MetasequoiaInputSessionBridge.updateSharedPreferences { $0["cloud_candidate_provider"] = provider }
    if !saveFailed { dismiss() }
  }
}

/// 候选栏效果的紧凑预览条：实时展示「首位候选标识」与「候选词切换动画」，切换参数即刻刷新，轻点可立即重放动画。
private struct CandidateTransitionPreviewRow: View {
  let style: CandidateTransitionStyle
  let selectionConfig: CandidateSelectionConfiguration
  /// 独立设置候选拼音样式时传入已合并的拼音选态配置，驱动预览条升级为「拼音行 + 候选词行」双行实时对比预览。
  var spellingSelectionConfig: CandidateSelectionConfiguration? = nil
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @Environment(\.colorScheme) private var colorScheme
  @Environment(\.displayScale) private var displayScale
  @State private var batchIndex = 0
  @State private var revealed = true
  @State private var replayGeneration = 0
  /// 记录旧一帧首选标识的几何矩形，用于在非形变样式中演播旧选中框退场替身。
  @State private var exitGhostMarkerRect: CGRect?
  @State private var exitGhostCellWidth: CGFloat = 0
  @State private var exitGhostActive = false
  @State private var exitGhostFaded = false

  /// 两组示例词刻意错开单字/多字宽度，便于直观对比「形变」与各类位移动画及标识宽度模式的差异。
  private static let batches: [[String]] = [
    ["你好", "输入法", "词", "流畅"],
    ["明天见", "顺", "候选词", "切换"],
  ]
  private static let previewBarHeight: CGFloat = 44
  private static let previewFontSize: CGFloat = 17
  private static let previewSkinDefaultRadius: CGFloat = CandidateSelectionConfiguration.defaultCornerRadius

  private var effectiveStyle: CandidateTransitionStyle {
    style.resolved(reduceMotion: reduceMotion)
  }

  private var physics: CandidateTransitionPhysics? {
    CandidateTransitionPhysics.parameters(for: effectiveStyle)
  }

  private var words: [String] {
    Self.batches[batchIndex % Self.batches.count]
  }

  private var previousWords: [String] {
    Self.batches[(batchIndex + Self.batches.count - 1) % Self.batches.count]
  }

  private var previewTintColor: Color {
    if let custom = selectionConfig.resolvedCustomColor {
      return Color(uiColor: custom)
    }
    return MetasequoiaTheme.accent
  }

  private var currentFirstCellWidth: CGFloat {
    estimatedChipWidth(words.first ?? "", isFirst: true)
  }

  private var previousFirstCellWidth: CGFloat {
    estimatedChipWidth(previousWords.first ?? "", isFirst: true)
  }

  private var currentMarkerRect: CGRect? {
    markerRect(for: words.first ?? "")
  }

  private var previousMarkerRect: CGRect? {
    markerRect(for: previousWords.first ?? "")
  }

  private var displayedMarkerRect: CGRect? {
    guard let current = currentMarkerRect else { return nil }
    guard let physics, physics.selectionPillBehavior == .morphFrame, let previous = previousMarkerRect else {
      return current
    }
    return revealed ? current : previous
  }

  var body: some View {
    Button(action: replay) {
      HStack(spacing: 8) {
        VStack(alignment: .leading, spacing: 0) {
          if let spellingSelectionConfig {
            SpellingSelectionPreviewStrip(config: spellingSelectionConfig)
              .padding(.top, 5)
              .padding(.bottom, 3)
            Rectangle()
              .fill(Color.primary.opacity(0.08))
              .frame(height: 1.0 / max(displayScale, 2.0))
              .padding(.bottom, 3)
          }
          ZStack(alignment: .topLeading) {
          // 独立浮于候选词下层的选中标识（与键盘扩展 `CandidateSelectionPillView` 同源公式）：
          if exitGhostActive, let ghostRect = exitGhostMarkerRect,
             let physics, physics.selectionPillBehavior != .morphFrame {
            markerShape(for: ghostRect)
              .opacity(exitGhostFaded ? 0 : 1)
              .scaleEffect(exitGhostFaded ? physics.exit.toScale : 1)
              .rotation3DEffect(
                .radians(exitGhostFaded ? Double(physics.exit.flipAngleX) : 0),
                axis: (x: 1, y: 0, z: 0),
                perspective: 0.45
              )
              .offset(
                x: ghostRect.minX + (exitGhostFaded ? physics.exit.resolvedTranslationX(forWidth: ghostRect.width) : 0),
                y: ghostRect.minY + (exitGhostFaded ? physics.exit.resolvedTranslationY(forHeight: Self.previewBarHeight) : 0)
              )
              .animation(.easeOut(duration: physics.exit.duration), value: exitGhostFaded)
              .allowsHitTesting(false)
          }

          if let rect = displayedMarkerRect {
            markerShape(for: rect)
              .opacity(pillOpacity)
              .scaleEffect(pillScale)
              .rotation3DEffect(
                .radians(pillFlipAngleX),
                axis: (x: 1, y: 0, z: 0),
                perspective: 0.45
              )
              .offset(x: rect.minX + pillOffsetX, y: rect.minY + pillOffsetY)
              .animation(pillSpringAnimation, value: revealed)
              .allowsHitTesting(false)
          }

          // 旧一帧候选词退场残影层（与键盘扩展 `candidateWordExitGhost` 同源，覆盖形变 0.12s 淡出及各动态样式退场位移）。
          if exitGhostActive, let physics {
            HStack(spacing: 12) {
              ForEach(Array(previousWords.enumerated()), id: \.offset) { index, word in
                let chipWidth = estimatedChipWidth(word, isFirst: index == 0)
                Text(word)
                  .font(.system(size: Self.previewFontSize, weight: index == 0 ? .semibold : .regular))
                  .foregroundStyle(wordForeground(isFirst: index == 0))
                  .lineLimit(1)
                  .frame(width: index == 0 ? exitGhostCellWidth : nil, height: Self.previewBarHeight)
                  .opacity(exitGhostFaded ? 0 : 1)
                  .scaleEffect(exitGhostFaded ? physics.exit.toScale : 1)
                  .rotation3DEffect(
                    .radians(exitGhostFaded ? Double(physics.exit.flipAngleX) : 0),
                    axis: (x: 1, y: 0, z: 0),
                    perspective: 0.45
                  )
                  .offset(
                    x: exitGhostFaded ? physics.exit.resolvedTranslationX(forWidth: chipWidth) : 0,
                    y: exitGhostFaded ? physics.exit.resolvedTranslationY(forHeight: Self.previewBarHeight) : 0
                  )
                  .animation(.easeOut(duration: physics.exit.duration), value: exitGhostFaded)
              }
            }
            .allowsHitTesting(false)
          }

          HStack(spacing: 12) {
            ForEach(Array(words.enumerated()), id: \.offset) { index, word in
              Text(word)
                .font(.system(size: Self.previewFontSize, weight: index == 0 ? .semibold : .regular))
                .foregroundStyle(wordForeground(isFirst: index == 0))
                .lineLimit(1)
                .frame(width: index == 0 ? currentFirstCellWidth : nil, height: Self.previewBarHeight)
                .opacity(revealed ? 1 : startOpacity)
                .scaleEffect(x: revealed ? 1 : startScaleX(index: index), y: revealed ? 1 : startScaleY)
                .rotation3DEffect(
                  .radians(revealed ? 0 : startFlipAngleX),
                  axis: (x: 1, y: 0, z: 0),
                  perspective: 0.45
                )
                .offset(x: revealed ? 0 : startOffsetX(index: index), y: revealed ? 0 : startOffsetY)
                .animation(springAnimation(index: index), value: revealed)
                .overlay(alignment: .trailing) {
                  if shouldShowPreviewDivider(after: index) {
                    previewDividerView
                      .offset(x: 6)
                      .allowsHitTesting(false)
                  }
                }
            }
          }
        }
        .frame(maxWidth: .infinity, minHeight: Self.previewBarHeight, maxHeight: Self.previewBarHeight, alignment: .topLeading)
        }
        .padding(.horizontal, 12)
        .background(
          RoundedRectangle(cornerRadius: 10, style: .continuous)
            .fill(MetasequoiaTheme.segBg)
        )
        .clipped()

        Image(systemName: "arrow.clockwise")
          .font(.system(size: 14, weight: .medium))
          .foregroundStyle(MetasequoiaTheme.sub)
          .frame(width: 28, height: 28)
      }
      .padding(.vertical, 10)
      .padding(.horizontal, 20)
      .contentShape(Rectangle())
    }
    .buttonStyle(PressFillButtonStyle())
    .accessibilityLabel("预览候选栏选中效果与切换动画")
    .accessibilityValue("\(selectionConfig.style.title)，\(style.title)")
    .accessibilityIdentifier("candidateTransitionPreview")
    .onChange(of: style) { _, _ in
      replay()
    }
  }

  private func shouldShowPreviewDivider(after index: Int) -> Bool {
    guard selectionConfig.dividerStyle != .none, index + 1 < words.count else { return false }
    if index == 0 && (selectionConfig.style == .capsule || selectionConfig.style == .outline) {
      return false
    }
    return true
  }

  @ViewBuilder
  private var previewDividerView: some View {
    switch selectionConfig.dividerStyle {
    case .none:
      EmptyView()
    case .line:
      Capsule(style: .continuous)
        .fill(Color.primary.opacity(0.22))
        .frame(width: 1.0 / max(displayScale, 2.0), height: 14)
    case .dot:
      Circle()
        .fill(Color.primary.opacity(0.34))
        .frame(width: 3, height: 3)
    }
  }

  private func wordForeground(isFirst: Bool) -> Color {
    guard isFirst else { return .primary }
    return selectionConfig.style == .text ? previewTintColor : .primary
  }

  @ViewBuilder
  private func markerShape(for rect: CGRect) -> some View {
    let cornerRadius = selectionConfig.resolvedCornerRadius(
      for: rect.size,
      skinDefault: Self.previewSkinDefaultRadius
    )
    let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
    switch selectionConfig.style {
    case .text:
      EmptyView()
    case .underline:
      shape
        .fill(previewTintColor)
        .frame(width: rect.width, height: rect.height)
    case .rope:
      let traits = UITraitCollection(userInterfaceStyle: colorScheme == .dark ? .dark : .light)
      let ropeColor = (selectionConfig.resolvedCustomColor ?? UIColor(MetasequoiaTheme.accent))
        .resolvedColor(with: traits)
      if let image = CandidateRopeRenderer.image(size: rect.size, color: ropeColor, scale: max(displayScale, 2.0)) {
        Image(uiImage: image)
          .resizable()
          .interpolation(.high)
          .frame(width: rect.width, height: rect.height)
      } else {
        shape
          .fill(previewTintColor)
          .frame(width: rect.width, height: rect.height)
      }
    case .capsule:
      let fill: Color = selectionConfig.capsuleColorMode == .key
        ? Color(uiColor: UIColor { traits in
          traits.userInterfaceStyle == .dark ? UIColor(white: 1.0, alpha: 0.24) : .white
        })
        : previewTintColor.opacity(CandidateSelectionConfiguration.capsuleTintAlpha)
      shape
        .fill(fill)
        .shadow(
          color: selectionConfig.capsuleColorMode == .key ? .black.opacity(0.10) : .clear,
          radius: 1.5,
          x: 0,
          y: 1
        )
        .frame(width: rect.width, height: rect.height)
    case .outline:
      shape
        .strokeBorder(previewTintColor, lineWidth: selectionConfig.clampedLineWidth(for: .outline))
        .frame(width: rect.width, height: rect.height)
    }
  }

  private func markerRect(for word: String) -> CGRect? {
    let cellWidth = estimatedChipWidth(word, isFirst: true)
    let cellFrame = CGRect(x: 0, y: 0, width: cellWidth, height: Self.previewBarHeight)
    return selectionConfig.markerFrame(
      cellFrame: cellFrame,
      textWidth: measuredTextWidth(word),
      barHeight: Self.previewBarHeight
    )
  }

  private func measuredTextWidth(_ word: String) -> CGFloat {
    let font = UIFont.systemFont(ofSize: Self.previewFontSize, weight: .semibold)
    return ceil((word as NSString).size(withAttributes: [.font: font]).width)
  }

  private var pillOpacity: Double {
    guard let physics else { return 1 }
    switch physics.selectionPillBehavior {
    case .morphFrame:
      return 1
    case .syncWithSelectedWord:
      return revealed ? 1 : 0
    }
  }

  private var pillScale: CGFloat {
    guard let physics, physics.selectionPillBehavior == .syncWithSelectedWord else { return 1 }
    return revealed ? 1 : physics.fromScale
  }

  private var pillFlipAngleX: Double {
    guard let physics, physics.selectionPillBehavior == .syncWithSelectedWord else { return 0 }
    return revealed ? 0 : Double(physics.flipAngleX)
  }

  private var pillOffsetX: CGFloat {
    guard let physics, physics.selectionPillBehavior == .syncWithSelectedWord else { return 0 }
    return revealed ? 0 : physics.translationX
  }

  private var pillOffsetY: CGFloat {
    guard let physics, physics.selectionPillBehavior == .syncWithSelectedWord else { return 0 }
    return revealed ? 0 : physics.resolvedTranslationY(forHeight: Self.previewBarHeight)
  }

  private var pillSpringAnimation: Animation? {
    guard revealed, let physics else { return nil }
    switch physics.selectionPillBehavior {
    case .morphFrame, .syncWithSelectedWord:
      return .spring(
        response: physics.effectiveResponse,
        dampingFraction: Double(physics.effectiveDampingFraction)
      )
    }
  }

  private func estimatedChipWidth(_ word: String, isFirst: Bool) -> CGFloat {
    measuredTextWidth(word) + (isFirst ? 22 : 0)
  }

  private func estimatedChipMidX(in list: [String], index: Int) -> CGFloat {
    var cursor: CGFloat = 0
    for i in 0..<index {
      cursor += estimatedChipWidth(list[i], isFirst: i == 0) + 12
    }
    return cursor + estimatedChipWidth(list[index], isFirst: index == 0) * 0.5
  }

  private func startOffsetX(index: Int) -> CGFloat {
    guard let physics else { return 0 }
    if physics.usesMorph {
      guard previousWords.indices.contains(index), words.indices.contains(index) else { return 0 }
      return estimatedChipMidX(in: previousWords, index: index) - estimatedChipMidX(in: words, index: index)
    }
    return physics.translationX
  }

  private var startOffsetY: CGFloat {
    guard let physics else { return 0 }
    return physics.resolvedTranslationY(forHeight: Self.previewBarHeight)
  }

  private func startScaleX(index: Int) -> CGFloat {
    guard let physics else { return 1 }
    if physics.usesMorph {
      guard previousWords.indices.contains(index), words.indices.contains(index) else { return 1 }
      let oldWidth = estimatedChipWidth(previousWords[index], isFirst: index == 0)
      let newWidth = max(estimatedChipWidth(words[index], isFirst: index == 0), 1)
      return max(oldWidth / newWidth, physics.morphMinScaleX)
    }
    return physics.fromScale
  }

  private var startScaleY: CGFloat {
    guard let physics else { return 1 }
    return physics.usesMorph ? 1 : physics.fromScale
  }

  private var startFlipAngleX: Double {
    guard let physics else { return 0 }
    return Double(physics.flipAngleX)
  }

  private var startOpacity: Double {
    guard let physics else { return 1 }
    return physics.usesMorph ? Double(physics.morphFromOpacity) : 0
  }

  private func springAnimation(index: Int) -> Animation? {
    guard revealed, let physics else { return nil }
    let delay = Double(min(index, physics.maxStaggerStep)) * physics.stagger
    return .spring(
      response: physics.effectiveResponse,
      dampingFraction: Double(physics.effectiveDampingFraction)
    ).delay(delay)
  }

  private func replay() {
    let oldCellWidth = currentFirstCellWidth
    let oldMarkerRect = currentMarkerRect
    guard let physics, effectiveStyle != .none else {
      batchIndex += 1
      revealed = true
      exitGhostActive = false
      exitGhostFaded = false
      return
    }
    replayGeneration &+= 1
    let current = replayGeneration
    var transaction = Transaction()
    transaction.disablesAnimations = true
    withTransaction(transaction) {
      batchIndex += 1
      revealed = false
      exitGhostCellWidth = oldCellWidth
      exitGhostMarkerRect = oldMarkerRect
      exitGhostActive = true
      exitGhostFaded = false
    }
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.02) {
      guard replayGeneration == current else { return }
      revealed = true
      exitGhostFaded = true
    }
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.02 + physics.exit.duration + 0.04) {
      guard replayGeneration == current else { return }
      exitGhostActive = false
      exitGhostFaded = false
    }
  }
}
