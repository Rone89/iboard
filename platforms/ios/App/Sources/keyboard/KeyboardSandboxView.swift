import SwiftUI

/// 本地离线键盘试用沙盒：提供常规输入框与纯数字输入框，无需任何联网或 AI 服务即可测试 26 键、九键、手写、纯数字键盘与自定义皮肤外观。
struct KeyboardSandboxView: View {
  private enum Field: Hashable {
    case regular
    case numeric
  }

  var focusRequest: Int = 0
  @State private var regularText = ""
  @State private var numericText = ""
  @FocusState private var focusedField: Field?

  var body: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 20) {
        DesignGroup(title: "常规输入测试", info: "可在此测试全拼 26 键、全拼 9 键、滑行输入、空格滑动选词、手写以及自定义皮肤效果。") {
          TextField("在这里点按或滑行输入…", text: $regularText, axis: .vertical)
            .lineLimit(4...8)
            .font(.system(size: 17))
            .padding(.horizontal, 16)
            .padding(.vertical, 14)
            .focused($focusedField, equals: .regular)
            .accessibilityIdentifier("sandboxRegularField")
        }

        DesignGroup(title: "纯数字场景测试", info: "模拟验证码与纯数字输入框（.numberPad），可测试 4×3 纯数字键盘及切入九键/26 键的外观表现。") {
          TextField("纯数字输入框（0–9）", text: $numericText)
            .keyboardType(.numberPad)
            .font(.system(size: 17).monospacedDigit())
            .padding(.horizontal, 16)
            .padding(.vertical, 14)
            .focused($focusedField, equals: .numeric)
            .accessibilityIdentifier("sandboxNumericField")
        }
      }
      .padding(.horizontal, 16)
      .padding(.top, 16)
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
    .onAppear {
      if focusRequest > 0 {
        focusedField = .regular
      }
    }
    .onChange(of: focusRequest) { _, _ in
      focusedField = .regular
    }
  }
}
