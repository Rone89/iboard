import UIKit

/// 九键展开候选面板下「当前选中拼音」解析与「按一下切到下一个候选拼音」的纯规则。
enum NineKeySpellingCyclePolicy {
  /// 顶栏候选拼音条展示的一项：保留显示文本、引擎原始值与引擎真实下标的映射。
  struct DisplayedItem: Equatable {
    let title: String
    let raw: String
    let engineIndex: Int
  }

  /// 完整拼音音节（纯 ASCII 小写字母，如 `ni`、`ning`、`cai`）。
  static func isSyllable(_ choice: String) -> Bool {
    guard !choice.isEmpty else { return false }
    return choice.utf8.allSatisfy { (97...122).contains($0) }
  }

  /// 首字母限定项（单个 ASCII 大写字母，如 `M`、`N`、`O`）。
  static func isLetter(_ choice: String) -> Bool {
    guard choice.utf8.count == 1, let byte = choice.utf8.first else { return false }
    return (65...90).contains(byte)
  }

  /// 判断当前是否处于「单个未锁定数字键」状态（例如刚按 1 下 `5(JKL)` / `8(TUV)`，或锁定前段音节后末尾仅剩 1 个数字 `ni'5`）。
  static func isSingleUnlockedDigit(
    preedit: String,
    editingText: String,
    isBrowsing: Bool = false,
    browsingSingleDigit: Bool? = nil
  ) -> Bool {
    if isBrowsing, let browsingSingleDigit {
      return browsingSingleDigit
    }
    if editingText.count == 1 {
      return true
    }
    guard !preedit.isEmpty else { return false }
    let tail = preedit.split(separator: "'").last.map(String.init) ?? ""
    return tail.count == 1
  }

  /// 为 iOS 原生九键顶栏投影要展示的候选拼音列表：
  /// - 单键态（未锁定数字只有 1 位）与系统原生九键一致，仅展示当前键可作拼音起头的单字母（小写，如 `5`→`j | k | l`、`6`→`m | n | o`、`8`→`t`）；
  /// - 多键态若能组合成合法拼音音节（如 `96`→`you | zou | yong | zong`），仅展示可组合的拼音音节，不再展示末尾的 `W/X/Y/Z/9`；
  /// - 多键纯声母无组合音节态（如 `99`）回退展示当前首键小写声母 `w | x | y | z`。
  static func nativeDisplayedItems(
    from spellings: [String],
    preedit: String,
    editingText: String,
    isBrowsing: Bool = false,
    browsingSingleDigit: Bool? = nil
  ) -> [DisplayedItem] {
    if isSingleUnlockedDigit(
      preedit: preedit,
      editingText: editingText,
      isBrowsing: isBrowsing,
      browsingSingleDigit: browsingSingleDigit
    ) {
      let letters = spellings.enumerated().compactMap { index, raw -> DisplayedItem? in
        guard isLetter(raw) else { return nil }
        return DisplayedItem(title: raw.lowercased(), raw: raw, engineIndex: index)
      }
      if !letters.isEmpty {
        return letters
      }
    }
    let syllables = spellings.enumerated().compactMap { index, raw -> DisplayedItem? in
      guard isSyllable(raw) else { return nil }
      return DisplayedItem(title: raw, raw: raw, engineIndex: index)
    }
    if !syllables.isEmpty {
      return syllables
    }
    let letters = spellings.enumerated().compactMap { index, raw -> DisplayedItem? in
      guard isLetter(raw) else { return nil }
      return DisplayedItem(title: raw.lowercased(), raw: raw, engineIndex: index)
    }
    if !letters.isEmpty {
      return letters
    }
    return spellings.enumerated().map { index, raw in
      DisplayedItem(title: raw, raw: raw, engineIndex: index)
    }
  }

  /// 将引擎原始选中下标映射到当前展示列表中的下标（单键态同时兼容 `o` / `O`、`a` / `A`、`e` / `E`）。
  static func displayedSelectedIndex(
    in items: [DisplayedItem],
    rawSelectedIndex: Int?,
    rawSpellings: [String]
  ) -> Int? {
    guard let rawSelectedIndex, rawSpellings.indices.contains(rawSelectedIndex) else { return nil }
    if let direct = items.firstIndex(where: { $0.engineIndex == rawSelectedIndex }) {
      return direct
    }
    let lowered = rawSpellings[rawSelectedIndex].lowercased()
    return items.firstIndex(where: { $0.title == lowered })
  }

  /// 参与「选拼音」原地循环切换的下标列表：
  /// 引擎侧 `browse_spelling` 已完整支持音节、大写首字母（原地筛选不缩表）与末尾数字（仅候选首位展示不误上屏），
  /// 因此顶栏可见的每一项全部按原顺序参与循环。
  static func cyclableIndices(in spellings: [String]) -> [Int] {
    Array(spellings.indices)
  }

  /// 计算当前在横向拼音条里应当显示选中容器的下标。
  ///
  /// 只有引擎真正处于「原地浏览」「全部锁定换选」或「首字母限定」状态时才高亮对应项；
  /// 未限定任何拼音时（如 `56` 下 `preedit == "56"`、`reading == "ko"`，下方混排 `口/空/扣/咯/控`）返回 `nil`，
  /// 绝不把未生效的首个音节（如 `lo`）伪装成已选中，同时让首次点按「选拼音」正好选中第 0 项。
  static func selectedIndex(
    in spellings: [String],
    preedit: String,
    reading: String = "",
    lastChosen: (spelling: String, spellings: [String], isBrowsing: Bool)? = nil
  ) -> Int? {
    guard !spellings.isEmpty else { return nil }
    let preeditParts = preedit.split(separator: "'").map(String.init).filter { !$0.isEmpty }
    let firstDigitPart = preeditParts.first { part in
      part.utf8.contains { (48...57).contains($0) }
    }
    let hasAnyDigits = firstDigitPart != nil
    let tailPart = preeditParts.last ?? ""
    let leadingInitialLetter: String? = {
      guard let part = firstDigitPart,
            let first = part.utf8.first,
            (97...122).contains(first) else { return nil }
      return String(UnicodeScalar(first)).uppercased()
    }()

    if let last = lastChosen, last.spellings == spellings,
       let idx = spellings.firstIndex(of: last.spelling) {
      if last.isBrowsing {
        return idx
      }
      if isLetter(last.spelling) {
        if leadingInitialLetter == last.spelling {
          return idx
        }
        if !hasAnyDigits, tailPart.count == 1, tailPart.uppercased() == last.spelling {
          return idx
        }
      }
      if isSyllable(last.spelling), !hasAnyDigits, tailPart == last.spelling {
        return idx
      }
    }

    if let letter = leadingInitialLetter,
       let idx = spellings.firstIndex(of: letter) {
      return idx
    }
    if !hasAnyDigits, !tailPart.isEmpty {
      if let idx = spellings.firstIndex(of: tailPart) {
        return idx
      }
      if tailPart.count == 1,
         let idx = spellings.firstIndex(of: tailPart.uppercased()) {
        return idx
      }
    }
    return nil
  }

  /// 按一下「选拼音」时应当切换到的下一个候选拼音下标；末尾自动回绕到第一项。
  static func nextIndex(in spellings: [String], currentSelected: Int?) -> Int? {
    let cyclable = cyclableIndices(in: spellings)
    guard !cyclable.isEmpty else { return nil }
    if let current = currentSelected, let pos = cyclable.firstIndex(of: current) {
      return cyclable[(pos + 1) % cyclable.count]
    }
    return cyclable[0]
  }

  private static let singleVowelSyllables: Set<String> = ["a", "o", "e"]

  /// 判断单段 `preedit` 分片是否已是用户选定锁定的拼音分片（含完整音节及多键简拼锁定的单声母，排除未锁定数字段、单键首字母限定与原地浏览中的临时段）。
  private static func isLockedSyllableSegment(
    _ segment: Substring,
    isLastSegment: Bool,
    editingText: String,
    lastChosenIsLetter: Bool,
    isBrowsing: Bool
  ) -> Bool {
    guard !segment.isEmpty else { return false }
    let allLowercaseASCII = segment.utf8.allSatisfy { (97...122).contains($0) }
    guard allLowercaseASCII else { return false }
    if segment.utf8.count >= 2 {
      return !(isBrowsing && isLastSegment)
    }
    if editingText.count == 1 && lastChosenIsLetter {
      return false
    }
    if isBrowsing && isLastSegment && lastChosenIsLetter {
      return false
    }
    return singleVowelSyllables.contains(String(segment)) || editingText.count >= 2
  }

  /// 当前九键组字是否仍有尚未锁定为候选拼音的按键段（用于决定顶栏候选拼音行是否继续展示待选音节）。
  static func hasPendingSpellingSelection(
    preedit: String,
    editingText: String = "",
    lastChosenIsLetter: Bool = false,
    isBrowsing: Bool = false
  ) -> Bool {
    let parts = preedit.split(separator: "'", omittingEmptySubsequences: true)
    guard !parts.isEmpty else { return false }
    let lastIndex = parts.count - 1
    return parts.enumerated().contains { index, part in
      !isLockedSyllableSegment(
        part,
        isLastSegment: index == lastIndex,
        editingText: editingText,
        lastChosenIsLetter: lastChosenIsLetter,
        isBrowsing: isBrowsing
      )
    }
  }

  /// 提取九键组字中「已明确选定」的前缀文本（含已选前段汉字 `phrasePrefix` 与已点选锁定的拼音段，供写入宿主输入框 `markedText`）；
  /// 尚未选定拼音的原始按键段不写入输入框。
  static func lockedInlineMarkedText(
    phrasePrefix: String,
    preedit: String,
    editingText: String = "",
    lastChosenIsLetter: Bool = false,
    isBrowsing: Bool = false
  ) -> String {
    let parts = preedit.split(separator: "'", omittingEmptySubsequences: true)
    let lastIndex = parts.count - 1
    var lockedSyllables: [String] = []
    for (index, part) in parts.enumerated() {
      guard isLockedSyllableSegment(
        part,
        isLastSegment: index == lastIndex,
        editingText: editingText,
        lastChosenIsLetter: lastChosenIsLetter,
        isBrowsing: isBrowsing
      ) else {
        break
      }
      lockedSyllables.append(String(part))
    }
    return phrasePrefix + lockedSyllables.joined(separator: "'")
  }
}

/// 九键顶栏横向「选拼音」条（同时用于 iOS 原生九键组字态候选词上方常驻行，以及展开候选面板时的顶部选拼音行）。
///
/// 未限定拼音时所有项均不画底框容器，仅当用户实际选中或浏览某一项时才在该项上显示高亮胶囊容器；点按任意一项或「选拼音」键均可切换并原地刷新候选。
@MainActor
final class NineKeyStripSpellingBar: UIView {
  let scrollView = CandidateScrollView()
  var onSelect: ((Int) -> Void)?

  private let itemIdentifierPrefix: String
  private let showsSeparators: Bool
  private let stack = UIStackView()
  private let selectionCapsuleView = UIView()
  private let readingPrefixLabel = UILabel()
  private let readingPrefixDivider = UIView()
  private let previewLabel = UILabel()
  private var buttons: [KeyboardKeyButton] = []
  private var separators: [UIView] = []
  private var appliedItems: [NineKeySpellingCyclePolicy.DisplayedItem] = []
  private(set) var appliedSelectedIndex: Int?
  private var capsuleAnimationGeneration: UInt64 = 0
  private var scrollLeadingToEdgeConstraint: NSLayoutConstraint?
  private var scrollLeadingAfterPrefixConstraint: NSLayoutConstraint?

  init(
    accessibilityIdentifier: String = "nineKeyStripSpellingBar",
    itemIdentifierPrefix: String = "candidatePanelSpelling_",
    showsSeparators: Bool = false
  ) {
    self.itemIdentifierPrefix = itemIdentifierPrefix
    self.showsSeparators = showsSeparators
    super.init(frame: .zero)
    self.accessibilityIdentifier = accessibilityIdentifier
    backgroundColor = .clear
    clipsToBounds = showsSeparators
    setContentHuggingPriority(.init(1), for: .horizontal)
    setContentCompressionResistancePriority(.init(1), for: .horizontal)

    scrollView.showsHorizontalScrollIndicator = false
    scrollView.disableEdgeEffects()
    scrollView.edgeFadePreset = .compactSyllable
    scrollView.backgroundColor = .clear
    if showsSeparators {
      scrollView.contentInset = UIEdgeInsets(top: 0, left: 2, bottom: 0, right: 6)
    }
    scrollView.translatesAutoresizingMaskIntoConstraints = false
    addSubview(scrollView)

    selectionCapsuleView.isHidden = true
    selectionCapsuleView.isUserInteractionEnabled = false
    selectionCapsuleView.isAccessibilityElement = false
    selectionCapsuleView.accessibilityIdentifier = "\(accessibilityIdentifier)_selectionCapsule"
    selectionCapsuleView.layer.cornerCurve = .continuous
    scrollView.addSubview(selectionCapsuleView)

    stack.axis = .horizontal
    stack.alignment = .center
    stack.spacing = showsSeparators ? 0 : 6
    stack.translatesAutoresizingMaskIntoConstraints = false
    scrollView.addSubview(stack)

    readingPrefixLabel.isHidden = true
    readingPrefixLabel.font = .systemFont(ofSize: 14.5, weight: .medium)
    readingPrefixLabel.lineBreakMode = .byTruncatingHead
    readingPrefixLabel.isUserInteractionEnabled = false
    readingPrefixLabel.accessibilityIdentifier = "\(accessibilityIdentifier)_readingPrefix"
    readingPrefixLabel.setContentHuggingPriority(.required, for: .horizontal)
    readingPrefixLabel.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
    readingPrefixLabel.translatesAutoresizingMaskIntoConstraints = false
    addSubview(readingPrefixLabel)

    readingPrefixDivider.isHidden = true
    readingPrefixDivider.isUserInteractionEnabled = false
    readingPrefixDivider.accessibilityElementsHidden = true
    readingPrefixDivider.translatesAutoresizingMaskIntoConstraints = false
    addSubview(readingPrefixDivider)

    previewLabel.isHidden = true
    previewLabel.font = .systemFont(ofSize: 14.5, weight: .medium)
    previewLabel.lineBreakMode = .byTruncatingHead
    previewLabel.isUserInteractionEnabled = false
    previewLabel.accessibilityIdentifier = "\(accessibilityIdentifier)_previewReading"
    previewLabel.translatesAutoresizingMaskIntoConstraints = false
    addSubview(previewLabel)

    let leadingEdge = scrollView.leadingAnchor.constraint(equalTo: leadingAnchor)
    let leadingAfterPrefix = scrollView.leadingAnchor.constraint(equalTo: readingPrefixDivider.trailingAnchor, constant: 4)
    scrollLeadingToEdgeConstraint = leadingEdge
    scrollLeadingAfterPrefixConstraint = leadingAfterPrefix

    let dividerWidth = readingPrefixDivider.widthAnchor.constraint(equalToConstant: 1.0 / max(UIScreen.main.scale, 2.0))
    let dividerHeight = readingPrefixDivider.heightAnchor.constraint(equalToConstant: 14)
    dividerHeight.priority = .defaultHigh
    let prefixMaxWidth = readingPrefixLabel.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, multiplier: 0.48)
    prefixMaxWidth.priority = .defaultHigh

    let stackHeight = stack.heightAnchor.constraint(equalTo: scrollView.frameLayoutGuide.heightAnchor)
    stackHeight.priority = .init(998)
    NSLayoutConstraint.activate([
      leadingEdge,
      scrollView.trailingAnchor.constraint(equalTo: trailingAnchor),
      scrollView.topAnchor.constraint(equalTo: topAnchor),
      scrollView.bottomAnchor.constraint(equalTo: bottomAnchor),
      readingPrefixLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
      readingPrefixLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
      prefixMaxWidth,
      readingPrefixDivider.leadingAnchor.constraint(equalTo: readingPrefixLabel.trailingAnchor, constant: 8),
      readingPrefixDivider.centerYAnchor.constraint(equalTo: centerYAnchor),
      dividerWidth,
      dividerHeight,
      previewLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
      previewLabel.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -10),
      previewLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
      stack.leadingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.leadingAnchor),
      stack.trailingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.trailingAnchor),
      stack.topAnchor.constraint(equalTo: scrollView.contentLayoutGuide.topAnchor),
      stack.bottomAnchor.constraint(equalTo: scrollView.contentLayoutGuide.bottomAnchor),
      stackHeight,
    ])
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  /// 切换九键左侧当前完整未确认拼音前缀的显示状态与约束。
  private func setReadingPrefixVisible(_ visible: Bool) {
    if readingPrefixLabel.isHidden == visible { readingPrefixLabel.isHidden = !visible }
    if readingPrefixDivider.isHidden == visible { readingPrefixDivider.isHidden = !visible }
    scrollLeadingToEdgeConstraint?.isActive = !visible
    scrollLeadingAfterPrefixConstraint?.isActive = visible
  }

  /// 26 键输入 / 滑行实时预览态：在候选词上方行里直接展示当前未确认拼音串（不拦截触摸），空态自动折叠归零。
  func showPreviewReading(
    _ reading: String,
    skin: KeyboardTheme,
    palette: CandidatePalette?
  ) {
    cancelSelectionCapsuleAnimation()
    let usesDesktopPalette = palette.map { !$0.usesKeyboardStyle } ?? false
    readingPrefixLabel.text = nil
    setReadingPrefixVisible(false)
    previewLabel.text = reading
    previewLabel.textColor = usesDesktopPalette
      ? (palette?.preeditText ?? palette?.secondary ?? skin.secondary)
      : skin.keyForeground.withAlphaComponent(0.78)
    if previewLabel.isHidden { previewLabel.isHidden = false }
    if !scrollView.isHidden { scrollView.isHidden = true }
  }

  /// 退出滑行实时预览与 26 键未确认拼音展示：隐藏并清空文本，恢复常规候选拼音滚动条。
  func clearPreviewReading() {
    cancelSelectionCapsuleAnimation()
    readingPrefixLabel.text = nil
    setReadingPrefixVisible(false)
    previewLabel.text = nil
    if !previewLabel.isHidden { previewLabel.isHidden = true }
    if scrollView.isHidden { scrollView.isHidden = false }
  }

  private func cancelSelectionCapsuleAnimation() {
    capsuleAnimationGeneration &+= 1
    selectionCapsuleView.layer.removeAllAnimations()
    selectionCapsuleView.alpha = 1
    selectionCapsuleView.transform = .identity
    selectionCapsuleView.isHidden = true
  }

  /// 更新横向拼音按钮列表并同步当前皮肤/候选配色：仅 `selectedIndex` 显示胶囊容器，其余项仅展示文字；切换时胶囊平滑弹簧跟随并自动滚入视口。
  func update(
    items: [NineKeySpellingCyclePolicy.DisplayedItem],
    selectedIndex: Int? = nil,
    readingPrefix: String? = nil,
    skin: KeyboardTheme,
    palette: CandidatePalette?,
    canvasLoaded: Bool
  ) {
    if !previewLabel.isHidden { previewLabel.isHidden = true }
    if scrollView.isHidden { scrollView.isHidden = false }
    let usesDesktopPalette = palette.map { !$0.usesKeyboardStyle } ?? false
    let separatorColor: UIColor = usesDesktopPalette
      ? (palette?.border ?? skin.hairline)
      : skin.keyForeground.withAlphaComponent(0.20)
    if let readingPrefix, !readingPrefix.isEmpty {
      readingPrefixLabel.text = readingPrefix
      readingPrefixLabel.textColor = usesDesktopPalette
        ? (palette?.preeditText ?? palette?.secondary ?? skin.secondary)
        : skin.keyForeground.withAlphaComponent(0.84)
      readingPrefixDivider.backgroundColor = separatorColor
      setReadingPrefixVisible(true)
    } else {
      readingPrefixLabel.text = nil
      setReadingPrefixVisible(false)
    }
    let listChanged = appliedItems != items
    let previousSelected = appliedSelectedIndex
    let validSelected = selectedIndex.flatMap { items.indices.contains($0) ? $0 : nil }
    let selectionChanged = previousSelected != validSelected
    let previousCapsuleFrame: CGRect? = {
      if !selectionCapsuleView.isHidden {
        let liveFrame = selectionCapsuleView.layer.presentation()?.frame ?? selectionCapsuleView.frame
        if liveFrame.width > 1, liveFrame.height > 1 { return liveFrame }
      }
      guard let prev = previousSelected,
            buttons.indices.contains(prev),
            !buttons[prev].isHidden else { return nil }
      let frame = buttons[prev].convert(buttons[prev].bounds, to: scrollView)
      return (frame.width > 1 && frame.height > 1) ? frame : nil
    }()
    appliedItems = items
    appliedSelectedIndex = validSelected

    while buttons.count < items.count {
      if showsSeparators, !buttons.isEmpty {
        let separator = makeSeparatorView()
        separators.append(separator)
        stack.addArrangedSubview(separator)
      }
      let button = makeSpellingButton()
      buttons.append(button)
      stack.addArrangedSubview(button)
    }

    let fontSize: CGFloat = showsSeparators ? 15.5 : 16
    let regularFont = UIFont.systemFont(ofSize: fontSize, weight: .regular)
    let selectedFont = UIFont.systemFont(ofSize: fontSize, weight: .semibold)
    let insets = showsSeparators
      ? NSDirectionalEdgeInsets(top: 2, leading: 13, bottom: 2, trailing: 13)
      : NSDirectionalEdgeInsets(top: 4, leading: 11, bottom: 4, trailing: 11)

    let selectedFill: UIColor
    let selectedRadius: CGFloat
    let selectedStrokeWidth: CGFloat
    let selectedStrokeColor: UIColor?
    if usesDesktopPalette, let palette {
      selectedFill = palette.selected
      selectedRadius = palette.layout?.itemRadius ?? 9
      selectedStrokeWidth = palette.layout?.borderWidth ?? 1
      selectedStrokeColor = palette.border
    } else {
      selectedFill = skin.keyBackground
      selectedRadius = showsSeparators ? (skin.isNative ? 11 : 8) : (skin.isNative ? 14 : 9)
      selectedStrokeWidth = skin.isNative ? 0.5 : 0
      selectedStrokeColor = skin.isNative ? skin.calloutBorder : nil
    }

    let canAnimateCapsule = window != nil
      && !UIAccessibility.isReduceMotionEnabled
      && selectionChanged
      && (!listChanged || previousCapsuleFrame != nil)

    UIView.performWithoutAnimation {
      for (index, button) in buttons.enumerated() {
        guard items.indices.contains(index) else {
          if !button.isHidden { button.isHidden = true }
          continue
        }
        let item = items[index]
        let isSelected = index == validSelected
        if button.isHidden { button.isHidden = false }
        var config = button.configuration ?? UIButton.Configuration.plain()
        config.title = item.title
        config.titleLineBreakMode = .byClipping
        config.contentInsets = insets
        let font = isSelected ? selectedFont : regularFont
        config.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { attributes in
          var out = attributes
          out.font = font
          return out
        }
        config.background.customView = nil
        if isSelected {
          // 浮层胶囊在途动画期间将按钮自身底色压至近透明（仍非 `.clear` 以兼容选中态语义检查），落稳后恢复原底色。
          config.background.backgroundColor = canAnimateCapsule
            ? selectedFill.withAlphaComponent(0.001)
            : selectedFill
          config.background.cornerRadius = selectedRadius
          config.background.strokeWidth = canAnimateCapsule ? 0 : selectedStrokeWidth
          config.background.strokeColor = canAnimateCapsule ? nil : selectedStrokeColor
          if usesDesktopPalette, let palette {
            config.baseForegroundColor = palette.selectedText ?? palette.accent
          } else {
            config.baseForegroundColor = skin.keyForeground
          }
        } else {
          config.background.backgroundColor = .clear
          config.background.cornerRadius = 0
          config.background.strokeWidth = 0
          config.background.strokeColor = nil
          config.baseForegroundColor = usesDesktopPalette ? (palette?.text ?? skin.keyForeground) : skin.keyForeground
        }
        button.configuration = config
        button.isSelected = isSelected
        button.layer.shadowOpacity = 0
        button.tag = item.engineIndex
        button.accessibilityLabel = KeyboardNineKeyPanelColumns.spellingAccessibilityLabel(item.raw)
        button.accessibilityIdentifier = "\(itemIdentifierPrefix)\(item.title)"
        button.accessibilityTraits = isSelected ? [.button, .selected] : [.button]
      }
      if showsSeparators {
        for (sepIndex, separator) in separators.enumerated() {
          let visible = sepIndex + 1 < items.count
          if separator.isHidden == visible { separator.isHidden = !visible }
          if visible {
            separator.backgroundColor = separatorColor
            if !canAnimateCapsule {
              let adjacentToSelected = validSelected.map { $0 == sepIndex || $0 == sepIndex + 1 } ?? false
              separator.alpha = adjacentToSelected ? 0 : 1
            }
          }
        }
      }
      stack.layoutIfNeeded()
      scrollView.layoutIfNeeded()
    }

    animateSelectionCapsuleIfNeeded(
      canAnimate: canAnimateCapsule,
      validSelected: validSelected,
      previousFrame: previousCapsuleFrame,
      fill: selectedFill,
      cornerRadius: selectedRadius,
      strokeWidth: selectedStrokeWidth,
      strokeColor: selectedStrokeColor
    )

    if listChanged, scrollView.contentOffset != .zero {
      scrollView.setContentOffset(.zero, animated: false)
    }
    if (listChanged || selectionChanged),
       let validSelected,
       buttons.indices.contains(validSelected),
       !buttons[validSelected].isHidden,
       scrollView.bounds.width > 0,
       scrollView.contentSize.width > scrollView.bounds.width {
      let targetRect = buttons[validSelected].convert(buttons[validSelected].bounds, to: scrollView)
        .insetBy(dx: -8, dy: 0)
      scrollView.scrollRectToVisible(targetRect, animated: !listChanged)
    }
  }

  /// 驱动顶栏选拼音高亮胶囊在选中项变化时的弹簧平移与显隐动画（对齐 Y 键盘 `SyllableBarView` 浮层胶囊）。
  private func animateSelectionCapsuleIfNeeded(
    canAnimate: Bool,
    validSelected: Int?,
    previousFrame: CGRect?,
    fill: UIColor,
    cornerRadius: CGFloat,
    strokeWidth: CGFloat,
    strokeColor: UIColor?
  ) {
    guard canAnimate else {
      cancelSelectionCapsuleAnimation()
      return
    }
    capsuleAnimationGeneration &+= 1
    let generation = capsuleAnimationGeneration
    let applySeparatorAlphas = { [weak self] in
      guard let self, self.showsSeparators else { return }
      for (sepIndex, separator) in self.separators.enumerated() where !separator.isHidden {
        let adjacent = validSelected.map { $0 == sepIndex || $0 == sepIndex + 1 } ?? false
        separator.alpha = adjacent ? 0 : 1
      }
    }

    guard let validSelected,
          buttons.indices.contains(validSelected),
          !buttons[validSelected].isHidden else {
      guard let previousFrame else {
        cancelSelectionCapsuleAnimation()
        applySeparatorAlphas()
        return
      }
      UIView.performWithoutAnimation {
        selectionCapsuleView.transform = .identity
        selectionCapsuleView.frame = previousFrame
        selectionCapsuleView.alpha = 1
        selectionCapsuleView.isHidden = false
      }
      UIView.animate(
        withDuration: 0.14,
        delay: 0,
        options: [.beginFromCurrentState, .allowUserInteraction, .curveEaseOut],
        animations: {
          self.selectionCapsuleView.alpha = 0
          applySeparatorAlphas()
        },
        completion: { [weak self] _ in
          guard let self, self.capsuleAnimationGeneration == generation else { return }
          self.selectionCapsuleView.isHidden = true
          self.selectionCapsuleView.alpha = 1
        }
      )
      return
    }

    let targetButton = buttons[validSelected]
    let targetFrame = targetButton.convert(targetButton.bounds, to: scrollView)
    guard targetFrame.width > 1, targetFrame.height > 1 else {
      restoreStaticSelectedBackground(
        on: targetButton,
        fill: fill,
        cornerRadius: cornerRadius,
        strokeWidth: strokeWidth,
        strokeColor: strokeColor
      )
      cancelSelectionCapsuleAnimation()
      applySeparatorAlphas()
      return
    }

    let resolvedCornerRadius = min(cornerRadius, min(targetFrame.width, targetFrame.height) * 0.5)
    UIView.performWithoutAnimation {
      selectionCapsuleView.backgroundColor = fill
      selectionCapsuleView.layer.cornerRadius = resolvedCornerRadius
      selectionCapsuleView.layer.borderWidth = strokeWidth
      selectionCapsuleView.layer.borderColor = strokeColor?.resolvedColor(with: traitCollection).cgColor
      if let previousFrame {
        selectionCapsuleView.transform = .identity
        selectionCapsuleView.alpha = 1
        if selectionCapsuleView.isHidden {
          selectionCapsuleView.frame = previousFrame
        }
      } else {
        selectionCapsuleView.transform = .identity
        selectionCapsuleView.frame = targetFrame
        selectionCapsuleView.alpha = 0
        selectionCapsuleView.transform = CGAffineTransform(scaleX: 0.92, y: 0.92)
      }
      selectionCapsuleView.isHidden = false
    }

    let duration: TimeInterval = previousFrame != nil ? 0.26 : 0.22
    let damping: CGFloat = previousFrame != nil ? 0.86 : 0.88
    UIView.animate(
      withDuration: duration,
      delay: 0,
      usingSpringWithDamping: damping,
      initialSpringVelocity: 0,
      options: [.beginFromCurrentState, .allowUserInteraction],
      animations: {
        self.selectionCapsuleView.alpha = 1
        self.selectionCapsuleView.transform = .identity
        if previousFrame != nil {
          self.selectionCapsuleView.frame = targetFrame
          self.selectionCapsuleView.layer.cornerRadius = resolvedCornerRadius
        }
        applySeparatorAlphas()
      },
      completion: { [weak self, weak targetButton] _ in
        guard let self, self.capsuleAnimationGeneration == generation else { return }
        if let targetButton, self.appliedSelectedIndex == validSelected {
          self.restoreStaticSelectedBackground(
            on: targetButton,
            fill: fill,
            cornerRadius: cornerRadius,
            strokeWidth: strokeWidth,
            strokeColor: strokeColor
          )
        }
        self.selectionCapsuleView.isHidden = true
      }
    )
  }

  private func restoreStaticSelectedBackground(
    on button: UIButton,
    fill: UIColor,
    cornerRadius: CGFloat,
    strokeWidth: CGFloat,
    strokeColor: UIColor?
  ) {
    UIView.performWithoutAnimation {
      guard var config = button.configuration else { return }
      config.background.backgroundColor = fill
      config.background.cornerRadius = cornerRadius
      config.background.strokeWidth = strokeWidth
      config.background.strokeColor = strokeColor
      button.configuration = config
      button.layoutIfNeeded()
    }
  }

  private func makeSeparatorView() -> UIView {
    let view = UIView()
    view.isUserInteractionEnabled = false
    view.accessibilityElementsHidden = true
    view.translatesAutoresizingMaskIntoConstraints = false
    let width = view.widthAnchor.constraint(equalToConstant: 1.0 / max(UIScreen.main.scale, 2.0))
    let height = view.heightAnchor.constraint(equalToConstant: 15)
    height.priority = .defaultHigh
    NSLayoutConstraint.activate([width, height])
    return view
  }

  private func makeSpellingButton() -> KeyboardKeyButton {
    let button = KeyboardKeyButton(
      configuration: .plain(),
      primaryAction: UIAction { [weak self] action in
        guard let self, let sender = action.sender as? UIButton else { return }
        self.onSelect?(sender.tag)
      })
    button.animatesPressFeedback = false
    button.pressFeedback = .opacity(0.6)
    button.setContentCompressionResistancePriority(.required, for: .horizontal)
    let minWidth = button.widthAnchor.constraint(greaterThanOrEqualToConstant: showsSeparators ? 38 : 36)
    minWidth.priority = .init(999)
    let minHeight = button.heightAnchor.constraint(greaterThanOrEqualToConstant: showsSeparators ? 26 : 32)
    minHeight.priority = showsSeparators ? .defaultHigh : .init(999)
    NSLayoutConstraint.activate([minWidth, minHeight])
    return button
  }
}
