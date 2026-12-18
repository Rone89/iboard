import SwiftUI
import UIKit

/// 复刻 Y 键盘的分类按键音效选择器，同时兼容系统按键音与水杉自有音效包。
struct KeySoundPickerView: View {
  @Binding var selectedPack: String
  let pluginPacks: [KeySoundPackPolicy.Pack]
  let soundTuning: KeyboardSoundTuning
  let onSelect: (String) -> Bool

  @AppStorage(KeyboardFeedbackPreference.soundPianoSourceKey, store: KeyboardFeedbackPreference.defaults)
  private var pianoSourceRaw = YKeySoundPianoSource.recorded.rawValue
  @AppStorage(KeyboardFeedbackPreference.soundPianoToneKey, store: KeyboardFeedbackPreference.defaults)
  private var pianoToneRaw = YKeySoundPianoTone.mellow.rawValue
  @AppStorage(KeyboardFeedbackPreference.soundPickerLayoutKey, store: KeyboardFeedbackPreference.defaults)
  private var pickerLayoutRaw = YKeySoundPickerLayout.pills.rawValue

  @State private var query = ""
  @State private var saveFailed = false
  @State private var previewPlayer = KeyboardSoundPlayer(respectHostRecordingSession: true, idlePauseInterval: 3.0)

  private var pianoSource: YKeySoundPianoSource {
    YKeySoundPianoSource(rawValue: pianoSourceRaw) ?? .recorded
  }

  private var pianoTone: YKeySoundPianoTone {
    YKeySoundPianoTone(rawValue: pianoToneRaw) ?? .mellow
  }

  private var pickerLayout: YKeySoundPickerLayout {
    YKeySoundPickerLayout(rawValue: pickerLayoutRaw) ?? .pills
  }

  private var trimmedQuery: String {
    query.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  private var filteredGroups: [(group: YKeySoundGroup, items: [YKeySoundBuiltIn])] {
    let q = trimmedQuery.lowercased()
    return YKeySoundGroup.allCases.compactMap { group in
      let allItems = YKeySoundCatalog.items(in: group)
      if q.isEmpty {
        return (group, allItems)
      }
      let groupMatched = group.title.lowercased().contains(q)
      let matched = allItems.filter { item in
        groupMatched
          || item.title.lowercased().contains(q)
          || item.blurb.lowercased().contains(q)
          || item.id.lowercased().contains(q)
      }
      return matched.isEmpty ? nil : (group, matched)
    }
  }

  private var filteredPluginPacks: [KeySoundPackPolicy.Pack] {
    let q = trimmedQuery.lowercased()
    guard !q.isEmpty else { return pluginPacks }
    return pluginPacks.filter { pack in
      pack.name.lowercased().contains(q) || pack.id.lowercased().contains(q)
    }
  }

  private var matchesSystemPack: Bool {
    let q = trimmedQuery.lowercased()
    return q.isEmpty || "系统按键音 system".contains(q)
  }

  private var currentBuiltIn: YKeySoundBuiltIn? {
    YKeySoundCatalog.builtIn(forPackID: selectedPack)
  }

  private var currentGroupLabel: String {
    if YKeySoundCatalog.isSystemPack(selectedPack) { return "系统原生" }
    if let builtIn = currentBuiltIn { return builtIn.group.title }
    if let plugin = pluginPacks.first(where: { $0.id == selectedPack }) {
      return plugin.isMelody ? "水杉旋律" : "水杉音效"
    }
    return "按键音效"
  }

  var body: some View {
    ScrollView {
      VStack(spacing: 20) {
        if saveFailed {
          Text(SettingsSaveFailure.message)
            .font(.footnote)
            .foregroundStyle(.red)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        searchAndLayoutBar
        auditionGroup
        if currentBuiltIn?.isPiano == true {
          pianoOptionsGroup
        }
        if matchesSystemPack {
          systemSoundGroup
        }
        ForEach(filteredGroups, id: \.group.id) { section in
          builtInSection(group: section.group, items: section.items)
        }
        if !filteredPluginPacks.isEmpty {
          pluginPacksGroup(filteredPluginPacks)
        }
        if !trimmedQuery.isEmpty && !matchesSystemPack && filteredGroups.isEmpty && filteredPluginPacks.isEmpty {
          emptySearchView
        }
      }
      .padding(.horizontal, 16)
      .padding(.top, 10)
      .padding(.bottom, 32)
    }
    .designCanvasBackground()
    .tint(MetasequoiaTheme.accent)
    .navigationTitle("按键音效")
    .navigationBarTitleDisplayMode(.inline)
    .onAppear {
      if !YKeySoundCatalog.isSystemPack(selectedPack) {
        previewPlayer.want(selectedPack, pianoSource: pianoSource, pianoTone: pianoTone)
      }
    }
    .onDisappear {
      previewPlayer.release()
    }
  }

  // MARK: - 搜索与视图切换

  private var searchAndLayoutBar: some View {
    HStack(spacing: 10) {
      HStack(spacing: 8) {
        Image(systemName: "magnifyingglass")
          .font(.system(size: 14, weight: .medium))
          .foregroundStyle(.secondary)
        TextField("搜索 123 款音效或分类", text: $query)
          .textInputAutocapitalization(.never)
          .disableAutocorrection(true)
          .accessibilityIdentifier("keySoundSearchField")
        if !query.isEmpty {
          Button {
            query = ""
          } label: {
            Image(systemName: "xmark.circle.fill")
              .foregroundStyle(.secondary)
          }
          .buttonStyle(.plain)
          .accessibilityLabel("清空搜索")
        }
      }
      .padding(.horizontal, 12)
      .padding(.vertical, 9)
      .background(
        RoundedRectangle(cornerRadius: 12, style: .continuous)
          .fill(Color(.secondarySystemGroupedBackground))
      )

      Button {
        pickerLayoutRaw = (pickerLayout == .pills ? YKeySoundPickerLayout.list : .pills).rawValue
      } label: {
        Image(systemName: pickerLayout == .pills ? "list.bullet" : "square.grid.2x2")
          .font(.system(size: 15, weight: .medium))
          .frame(width: 38, height: 38)
          .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
              .fill(Color(.secondarySystemGroupedBackground))
          )
      }
      .buttonStyle(.plain)
      .accessibilityIdentifier("keySoundLayoutToggle")
      .accessibilityLabel(pickerLayout == .pills ? "切换为列表视图" : "切换为胶囊视图")
    }
  }

  // MARK: - 实时试听条

  private var auditionGroup: some View {
    DesignGroup(title: "当前音效 · \(currentGroupLabel)") {
      VStack(alignment: .leading, spacing: 12) {
        HStack {
          Text(YKeySoundCatalog.displayName(forPackID: selectedPack, pluginPacks: pluginPacks))
            .font(.headline)
          Spacer()
          if let blurb = currentBuiltIn?.blurb, !blurb.isEmpty {
            Text(blurb)
              .font(.caption)
              .foregroundStyle(.secondary)
              .lineLimit(1)
          }
        }

        if YKeySoundCatalog.isSystemPack(selectedPack) {
          auditionButton(title: "试听系统按键音") {
            UIDevice.current.playInputClick()
          }
        } else if currentBuiltIn?.isPiano == true {
          ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
              ForEach(Array(["1": "Do", "2": "Re", "3": "Mi", "4": "Fa", "5": "Sol", "6": "La", "7": "Ti"].sorted(by: { $0.key < $1.key })), id: \.key) { pair in
                auditionPill(title: pair.value) {
                  audition(keyClass: .standard, keyText: pair.key)
                }
              }
              auditionPill(title: "空格") { audition(keyClass: .space, keyText: nil) }
              auditionPill(title: "删除") { audition(keyClass: .backspace, keyText: nil) }
              auditionPill(title: "回车") { audition(keyClass: .enter, keyText: nil) }
            }
          }
        } else {
          ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
              auditionPill(title: "普通") { audition(keyClass: .standard, keyText: nil) }
              auditionPill(title: "空格") { audition(keyClass: .space, keyText: nil) }
              auditionPill(title: "删除") { audition(keyClass: .backspace, keyText: nil) }
              auditionPill(title: "回车") { audition(keyClass: .enter, keyText: nil) }
              auditionPill(title: "功能") { audition(keyClass: .function, keyText: nil) }
            }
          }
        }
      }
      .padding(.horizontal, 16)
      .padding(.vertical, 12)
    }
  }

  private func auditionPill(title: String, action: @escaping () -> Void) -> some View {
    Button(action: action) {
      Text(title)
        .font(.subheadline.weight(.medium))
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(
          Capsule(style: .continuous)
            .fill(MetasequoiaTheme.accent.opacity(0.12))
        )
        .foregroundStyle(MetasequoiaTheme.accent)
    }
    .buttonStyle(.plain)
  }

  private func auditionButton(title: String, action: @escaping () -> Void) -> some View {
    Button(action: action) {
      HStack(spacing: 6) {
        Image(systemName: "speaker.wave.2.fill")
        Text(title)
      }
      .font(.subheadline.weight(.medium))
      .frame(maxWidth: .infinity)
      .padding(.vertical, 9)
      .background(
        RoundedRectangle(cornerRadius: 10, style: .continuous)
          .fill(MetasequoiaTheme.accent.opacity(0.12))
      )
      .foregroundStyle(MetasequoiaTheme.accent)
    }
    .buttonStyle(.plain)
  }

  // MARK: - 钢琴音色子选项

  private var pianoOptionsGroup: some View {
    DesignGroup(
      title: "钢琴音色",
      info: "真琴采样源自 Salamander Grand Piano V3（CC BY 3.0，Alexander Holm 录制 Yamaha C5）；合成音色更轻巧明快。"
    ) {
      HStack {
        Text("音源")
        Spacer()
        DesignSegmentedControl(
          items: YKeySoundPianoSource.allCases.map { ($0.title, $0.rawValue) },
          selection: $pianoSourceRaw.markingSettingsChange(),
          identifierPrefix: "keySoundPianoSource"
        )
        .frame(width: 176)
      }
      .padding(.horizontal, 16)
      .padding(.vertical, 10)
      .onChange(of: pianoSourceRaw) { _, _ in reloadPianoPreview() }

      DesignDivider()

      HStack {
        Text("音色")
        Spacer()
        DesignSegmentedControl(
          items: YKeySoundPianoTone.allCases.map { ($0.title, $0.rawValue) },
          selection: $pianoToneRaw.markingSettingsChange(),
          identifierPrefix: "keySoundPianoTone"
        )
        .frame(width: 140)
      }
      .padding(.horizontal, 16)
      .padding(.vertical, 10)
      .onChange(of: pianoToneRaw) { _, _ in reloadPianoPreview() }
    }
  }

  // MARK: - 系统 & 分类列表

  private var systemSoundGroup: some View {
    DesignGroup(title: "系统") {
      listRow(
        title: "系统按键音",
        blurb: "iOS 原生按键滴答声",
        selected: YKeySoundCatalog.isSystemPack(selectedPack),
        identifier: "keyboardSoundPack.system"
      ) {
        selectPack(YKeySoundCatalog.systemPackID)
      }
    }
  }

  private func builtInSection(group: YKeySoundGroup, items: [YKeySoundBuiltIn]) -> some View {
    DesignGroup(title: "\(group.title)（\(items.count)）") {
      if pickerLayout == .pills {
        LazyVGrid(
          columns: [GridItem(.adaptive(minimum: 84, maximum: 150), spacing: 8)],
          alignment: .leading,
          spacing: 8
        ) {
          ForEach(items) { item in
            let isSelected = selectedPack == item.packID
            Button {
              selectPack(item.packID)
            } label: {
              Text(item.title)
                .font(.subheadline.weight(isSelected ? .semibold : .regular))
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .frame(maxWidth: .infinity)
                .padding(.horizontal, 10)
                .padding(.vertical, 9)
                .background(
                  RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(isSelected ? MetasequoiaTheme.accent : Color(.tertiarySystemGroupedBackground))
                )
                .foregroundStyle(isSelected ? Color.white : Color.primary)
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("keyboardSoundPack.\(item.packID)")
          }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 12)
      } else {
        ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
          if index > 0 { DesignDivider() }
          listRow(
            title: item.title,
            blurb: item.blurb,
            selected: selectedPack == item.packID,
            identifier: "keyboardSoundPack.\(item.packID)"
          ) {
            selectPack(item.packID)
          }
        }
      }
    }
  }

  private func pluginPacksGroup(_ packs: [KeySoundPackPolicy.Pack]) -> some View {
    DesignGroup(title: "水杉音效包（\(packs.count)）") {
      ForEach(Array(packs.enumerated()), id: \.element.id) { index, pack in
        if index > 0 { DesignDivider() }
        listRow(
          title: pack.isMelody && !pack.missing ? "\(pack.name)（旋律）" : pack.name,
          blurb: pack.missing ? "本机未找到该音效包" : nil,
          selected: selectedPack == pack.id,
          identifier: "keyboardSoundPack.\(pack.id)"
        ) {
          selectPack(pack.id)
        }
      }
    }
  }

  private func listRow(
    title: String,
    blurb: String?,
    selected: Bool,
    identifier: String,
    action: @escaping () -> Void
  ) -> some View {
    Button(action: action) {
      HStack(spacing: 12) {
        VStack(alignment: .leading, spacing: 2) {
          Text(title)
            .font(.body)
            .foregroundStyle(.primary)
          if let blurb, !blurb.isEmpty {
            Text(blurb)
              .font(.caption)
              .foregroundStyle(.secondary)
          }
        }
        Spacer()
        if selected {
          Image(systemName: "checkmark")
            .font(.body.weight(.semibold))
            .foregroundStyle(MetasequoiaTheme.accent)
        }
      }
      .padding(.horizontal, 16)
      .padding(.vertical, 11)
      .contentShape(Rectangle())
    }
    .buttonStyle(PressFillButtonStyle())
    .accessibilityIdentifier(identifier)
  }

  private var emptySearchView: some View {
    Text("没有找到匹配“\(trimmedQuery)”的音效")
      .font(.subheadline)
      .foregroundStyle(.secondary)
      .frame(maxWidth: .infinity)
      .padding(.vertical, 32)
  }

  // MARK: - 选择与试听调度

  private func selectPack(_ packID: String) {
    let saved = onSelect(packID)
    saveFailed = !saved
    guard saved else { return }
    if YKeySoundCatalog.isSystemPack(packID) {
      previewPlayer.want(packID)
      UIDevice.current.playInputClick()
      return
    }
    let keyText: String? = YKeySoundCatalog.builtIn(forPackID: packID)?.isPiano == true ? "1" : nil
    previewPlayer.want(packID, pianoSource: pianoSource, pianoTone: pianoTone) {
      previewPlayer.resetMelodyCursor()
      previewPlayer.play(keyClass: .standard, keyText: keyText, secure: false, tuning: soundTuning)
    }
  }

  private func audition(keyClass: KeySoundClass, keyText: String?) {
    if previewPlayer.loaded?.pack == selectedPack {
      previewPlayer.play(keyClass: keyClass, keyText: keyText, secure: false, tuning: soundTuning)
    } else {
      previewPlayer.want(selectedPack, pianoSource: pianoSource, pianoTone: pianoTone) {
        previewPlayer.play(keyClass: keyClass, keyText: keyText, secure: false, tuning: soundTuning)
      }
    }
  }

  private func reloadPianoPreview() {
    guard currentBuiltIn?.isPiano == true else { return }
    previewPlayer.want(selectedPack, pianoSource: pianoSource, pianoTone: pianoTone) {
      previewPlayer.play(keyClass: .standard, keyText: "1", secure: false, tuning: soundTuning)
    }
  }
}
