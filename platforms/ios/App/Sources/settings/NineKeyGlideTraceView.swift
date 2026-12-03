import SwiftUI

/// 九键真实滑行轨迹调试录制的开关、概览与 `.jsonl` 导出页面（设置 → 开发者选项）。
///
/// 与 `DiagnosticLogSettingsView` 一样，文件保存在本机 App Group 状态目录内，超过 2 MiB 时保留 `.1` 备份，
/// 不随云端或桌面设置同步；仅在「录制九键滑行轨迹」打开且开启「完全访问」时由键盘写入。
struct NineKeyGlideTraceView: View {
  @Environment(\.horizontalSizeClass) private var sizeClass
  @State private var enabled = false
  @State private var text = ""
  @State private var size = 0
  @State private var lineCount = 0
  @State private var confirmsClear = false

  private var file: URL? { NineKeyGlideTraceRecorder.sharedFileURL() }

  var body: some View {
    Form {
      Section {
        Toggle(isOn: traceBinding) {
          SettingsOptionLabel(
            title: "录制九键滑行轨迹",
            info: "仅在本机记录九键滑行的触控坐标序列、键位几何、引擎解码候选以及你的最终选词/撤回动作，用于定位重键或偏移误判；密码框与隐私模式下自动暂停。"
          )
        }
        .accessibilityIdentifier("nineKeyGlideTraceEnabled")
      } footer: {
        Text("仅保存在本机且不会上传。键盘需要开启“完全访问”才能写入；开关变化在下次弹出键盘时生效。")
      }
      .designRow()

      Section {
        LabeledContent("记录条数", value: "\(lineCount)")
        LabeledContent("大小", value: ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file))
        if let file, size > 0 {
          ShareLink(item: file) {
            Label("导出轨迹 (.jsonl)", systemImage: "square.and.arrow.up")
          }
          .accessibilityIdentifier("nineKeyGlideTraceShare")
          if sizeClass != .regular {
            NavigationLink("查看最近记录") {
              logText.designCanvasBackground()
                .navigationTitle("九键滑行轨迹")
                .navigationBarTitleDisplayMode(.inline)
            }
            .accessibilityIdentifier("nineKeyGlideTracePreview")
          }
          SettingsActionRow(title: "清空轨迹", symbol: "trash.fill", destructive: true) {
            confirmsClear = true
          }
          .accessibilityIdentifier("nineKeyGlideTraceClear")
        }
      } header: {
        DesignSectionHeader(
          subject: "轨迹数据",
          info: "导出 `.jsonl` 后可直接交给离线回放脚本复现每一次真机手指滑行。"
        ) {
          SettingsGroupHeader(title: "轨迹数据")
        }
      }
      .designRow()

      if sizeClass == .regular, size > 0 {
        Section {
          logText.frame(minHeight: 240)
        } header: {
          SettingsGroupHeader(title: "最近记录")
        }
        .designRow()
      }
    }
    .designPage()
    .navigationTitle("九键滑行轨迹")
    .navigationBarTitleDisplayMode(.inline)
    .confirmationDialog("清空九键滑行轨迹？", isPresented: $confirmsClear, titleVisibility: .visible) {
      Button("清空", role: .destructive, action: clear)
    }
    .reloadOnAppearAndActive(reload)
  }

  private var logText: some View {
    ScrollView {
      Text(text)
        .font(.caption.monospaced())
        .textSelection(.enabled)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 4)
    }
    .defaultScrollAnchor(.bottom)
  }

  private var traceBinding: Binding<Bool> {
    Binding(
      get: { enabled },
      set: { newValue in
        enabled = newValue
        NineKeyGlideTraceRecorder.isPreferenceEnabled = newValue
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
    enabled = NineKeyGlideTraceRecorder.isPreferenceEnabled
    guard let file,
          let result = try? NineKeyGlideTraceRecorder.readTail(from: file, maximumBytes: 48 * 1024) else {
      text = ""
      size = 0
      lineCount = 0
      return
    }
    size = result.size
    lineCount = result.lineCount
    text = String(decoding: result.data, as: UTF8.self)
  }
}
