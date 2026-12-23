import SwiftUI

/// 滑行起滑 A/B 页（设置 → 开发者选项）：选键盘实际使用的起滑曲线，导出录下的起滑触摸。
///
/// 曲线选择只存在本机 App Group（见 `GlideStartTouchRecorder`），不随云端或桌面设置同步，下次弹出键盘时生效；
/// 触摸记录只在开发者选项的「录制滑行起滑触摸」打开且键盘有「完全访问」时写入，超过 8 MiB 时保留一份 `.1`。
struct GlideStartAbView: View {
  @State private var curve = ""
  @State private var turnArcTrial = false
  @State private var tailRecovery = false
  @State private var size = 0
  @State private var lineCount = 0
  @State private var confirmsClear = false

  private var file: URL? { GlideStartTouchRecorder.sharedFileURL() }

  var body: some View {
    Form {
      Section {
        Picker("起滑曲线", selection: curveBinding) {
          Text("出厂默认").tag("")
          Text("阶跃（discrete）").tag("discrete")
          Text("时长闸（gatedDecay）").tag("gatedDecay")
          Text("研究规格（gboardSpec）").tag("gboardSpec")
        }
        .accessibilityIdentifier("glideStartCurve")
      } footer: {
        Text("下次弹出键盘时生效。")
      }
      .designRow()

      Section {
        DesignToggleRow(
          title: "切角折减实验",
          info: "仅中文 26 键内置引擎，关闭双语；下次弹出键盘时生效。",
          isOn: turnArcTrialBinding)
          .accessibilityIdentifier("glideStartTurnArcTrialToggle")
      }
      .designRow()

      Section {
        DesignToggleRow(
          title: "空候选恢复实验",
          info: "仅中文 26 键全拼内置引擎，无已有组字；下次弹出键盘时生效。",
          isOn: tailRecoveryBinding)
          .accessibilityIdentifier("glideStartTailRecoveryToggle")
      }
      .designRow()

      Section {
        LabeledContent("记录条数", value: "\(lineCount)")
        LabeledContent("大小", value: ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file))
        if let file, size > 0 {
          ShareLink(item: file) {
            Label("导出触摸记录 (.jsonl)", systemImage: "square.and.arrow.up")
          }
          .accessibilityIdentifier("glideStartTouchShare")
          SettingsActionRow(title: "清空触摸记录", symbol: "trash.fill", destructive: true) {
            confirmsClear = true
          }
          .accessibilityIdentifier("glideStartTouchClear")
        }
      } header: {
        DesignSectionHeader(
          subject: "触摸记录",
          info: "每行是一次触摸：按下、整笔移动事件和这一笔的结局。导出后在 Mac 上用 scripts/glide-start-replay.sh 按不同曲线回放比较。"
        ) {
          SettingsGroupHeader(title: "触摸记录")
        }
      }
      .designRow()
    }
    .designPage()
    .navigationTitle("滑行起滑 A/B")
    .navigationBarTitleDisplayMode(.inline)
    .confirmationDialog("清空滑行起滑触摸记录？", isPresented: $confirmsClear, titleVisibility: .visible) {
      Button("清空", role: .destructive, action: clear)
    }
    .reloadOnAppearAndActive(reload)
  }

  private var curveBinding: Binding<String> {
    Binding(
      get: { curve },
      set: { value in
        curve = value
        GlideStartTouchRecorder.curveOverride = value.isEmpty ? nil : value
      }
    )
  }

  private var turnArcTrialBinding: Binding<Bool> {
    Binding(
      get: { turnArcTrial },
      set: { value in
        turnArcTrial = value
        GlideStartTouchRecorder.isTurnArcTrialEnabled = value
      }
    )
  }

  private var tailRecoveryBinding: Binding<Bool> {
    Binding(
      get: { tailRecovery },
      set: { value in
        tailRecovery = value
        GlideStartTouchRecorder.isTailRecoveryEnabled = value
      }
    )
  }

  private func clear() {
    guard let file else { return }
    try? FileManager.default.removeItem(at: file)
    try? FileManager.default.removeItem(at: file.appendingPathExtension("1"))
    reload()
  }

  private func reload() {
    curve = GlideStartTouchRecorder.curveOverride ?? ""
    turnArcTrial = GlideStartTouchRecorder.isTurnArcTrialEnabled
    tailRecovery = GlideStartTouchRecorder.isTailRecoveryEnabled
    guard let file,
          let result = try? NineKeyGlideTraceRecorder.readTail(from: file, maximumBytes: 1024) else {
      size = 0
      lineCount = 0
      return
    }
    size = result.size
    lineCount = result.lineCount
  }
}
