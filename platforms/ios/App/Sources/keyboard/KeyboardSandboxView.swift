import SwiftUI

/// 本地离线键盘试用沙盒（打字试验台）：提供「日常混排」与「验证码与数字」双场景，附一键合成测试语料与当前方案状态反馈，全程本机离线运行。
struct KeyboardSandboxView: View {
  private enum Mode: String, CaseIterable {
    case regular = "日常混排"
    case numeric = "验证码与数字"
  }

  private enum Field: Hashable {
    case regular
    case numeric
  }

  private static let quickPrompts: [(label: String, text: String)] = [
    ("中英混输", "在 iOS 里测试 iBoard 液态玻璃手感"),
    ("全拼长句", "今天天气真不错我们一起去公园散步吧"),
    ("盘古空格", "iPhone 18 Pro 搭载原生离线输入引擎"),
  ]

  var focusRequest: Int = 0
  @State private var mode: Mode = .regular
  @State private var regularText = ""
  @State private var numericText = ""
  @State private var scheme = InputSchemePreference.scheme
  @State private var skin = KeyboardTheme.current
  @FocusState private var focusedField: Field?

  private var skinName: String {
    guard let design = skin.design else { return skin.title }
    return CustomSkinLibrary.designs.first { $0.design == design }?.name ?? skin.title
  }

  var body: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 18) {
        Picker("测试场景", selection: $mode) {
          ForEach(Mode.allCases, id: \.self) { item in
            Text(item.rawValue).tag(item)
          }
        }
        .pickerStyle(.segmented)
        .accessibilityIdentifier("sandboxModePicker")

        if mode == .regular {
          regularBench
          quickPromptsSection
        } else {
          numericBench
        }
      }
      .padding(.horizontal, 16)
      .padding(.top, 14)
      .padding(.bottom, 32)
    }
    .scrollDismissesKeyboard(.interactively)
    .designCanvasBackground()
    .navigationTitle("试用键盘")
    .navigationBarTitleDisplayMode(.inline)
    .toolbar {
      if !regularText.isEmpty || !numericText.isEmpty {
        ToolbarItem(placement: .topBarTrailing) {
          Button("清空") {
            regularText = ""
            numericText = ""
          }
          .accessibilityIdentifier("sandboxClearButton")
        }
      }
    }
    .onChange(of: mode) { _, next in
      focusedField = next == .regular ? .regular : .numeric
    }
    .onAppear {
      refreshMetadata()
      if focusRequest > 0 {
        focusedField = mode == .regular ? .regular : .numeric
      }
    }
    .onChange(of: focusRequest) { _, _ in
      mode = .regular
      focusedField = .regular
    }
  }

  private var regularBench: some View {
    DesignGroup(
      title: "日常混排输入",
      info: "可在此测试全拼 26 键、全拼 9 键、滑行输入、空格滑动选词、手写、盘古空格以及自定义皮肤效果。"
    ) {
      VStack(alignment: .leading, spacing: 0) {
        TextField("在这里点按或滑行输入…", text: $regularText, axis: .vertical)
          .lineLimit(4...8)
          .font(.body)
          .padding(.horizontal, 16)
          .padding(.vertical, 14)
          .focused($focusedField, equals: .regular)
          .accessibilityIdentifier("sandboxRegularField")
        DesignDivider(leading: 16)
        HStack(spacing: 8) {
          Text("\(scheme.shortLabel) · \(skinName)")
            .font(.caption)
            .foregroundStyle(MetasequoiaTheme.sub)
            .lineLimit(1)
          Spacer(minLength: 8)
          OfflineStatusBadge()
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
      }
    }
  }

  private var quickPromptsSection: some View {
    VStack(alignment: .leading, spacing: 8) {
      Text("一键填入测试语料")
        .font(.footnote)
        .foregroundStyle(MetasequoiaTheme.groupTitle)
        .padding(.horizontal, 16)
      ScrollView(.horizontal, showsIndicators: false) {
        HStack(spacing: 8) {
          ForEach(Self.quickPrompts, id: \.label) { item in
            Button {
              regularText = item.text
              focusedField = .regular
            } label: {
              Text(item.label)
                .font(.footnote.weight(.medium))
                .foregroundStyle(.primary)
                .padding(.horizontal, 14)
                .frame(minHeight: 36)
                .background(MetasequoiaTheme.surface, in: Capsule())
                .overlay { Capsule().strokeBorder(MetasequoiaTheme.hair, lineWidth: 0.75) }
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
          }
        }
        .padding(.horizontal, 16)
      }
    }
  }

  private var numericBench: some View {
    DesignGroup(
      title: "验证码与纯数字",
      info: "模拟短信验证码和纯数字输入框，可验证 4×3 数字键盘排版以及切回 26 键或 9 键时的高度衔接。"
    ) {
      VStack(alignment: .leading, spacing: 0) {
        TextField("输入数字或验证码（0–9）", text: $numericText)
          .keyboardType(.numberPad)
          .font(.title3.weight(.medium).monospacedDigit())
          .padding(.horizontal, 16)
          .padding(.vertical, 16)
          .focused($focusedField, equals: .numeric)
          .accessibilityIdentifier("sandboxNumericField")
        DesignDivider(leading: 16)
        HStack(spacing: 8) {
          Text("纯数字键盘场景")
            .font(.caption)
            .foregroundStyle(MetasequoiaTheme.sub)
          Spacer(minLength: 8)
          OfflineStatusBadge()
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
      }
    }
  }

  private func refreshMetadata() {
    let preferences = MetasequoiaInputSessionBridge.loadSharedPreferences()
    InputSchemePreference.mirror(preferences)
    scheme = InputSchemePreference.scheme
    skin = KeyboardTheme.reload(preferences)
  }
}
