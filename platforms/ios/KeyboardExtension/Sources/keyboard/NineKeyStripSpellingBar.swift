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

  /// 判断当前是否处于「单个未锁定数字键」状态（例如刚按 1 下 `5(JKL)` / `8(TUV)`，或锁定前段音节后末尾仅剩 1 个数字 `ni'5` / `w'9`）。
  static func isSingleUnlockedDigit(
    preedit: String,
    editingText: String,
    lastChosenIsLetter: Bool = false,
    isBrowsing: Bool = false,
    browsingSingleDigit: Bool? = nil
  ) -> Bool {
    if isBrowsing, let browsingSingleDigit {
      return browsingSingleDigit
    }
    if editingText.count == 1 {
      return true
    }
    if !editingText.isEmpty {
      let unlocked = unlockedDigitCount(
        preedit: preedit,
        editingText: editingText,
        lastChosenIsLetter: lastChosenIsLetter,
        isBrowsing: isBrowsing
      )
      if unlocked > 0 {
        return unlocked == 1
      }
    }
    guard !preedit.isEmpty else { return false }
    let tail = preedit.split(separator: "'").last.map(String.init) ?? ""
    return tail.count == 1
  }

  /// 当前未锁定数字位数（全部锁定时为 0）。
  static func unlockedDigitCount(
    preedit: String,
    editingText: String,
    lastChosenIsLetter: Bool = false,
    isBrowsing: Bool = false
  ) -> Int {
    guard !editingText.isEmpty else { return 0 }
    let lockedCount = lockedSegments(
      preedit: preedit,
      editingText: editingText,
      lastChosenIsLetter: lastChosenIsLetter,
      isBrowsing: isBrowsing
    ).reduce(0) { $0 + $1.utf8.count }
    return max(0, editingText.utf8.count - lockedCount)
  }

  /// 将小写拼音音节编码为连续重复折叠后的九键数字轨迹（如 `cai`/`bai`/`chi` 折叠为 `24`，`shi` 折叠为 `74`）。
  static func collapsedNineKeyDigits(forSyllable syllable: String) -> String? {
    guard !syllable.isEmpty else { return nil }
    var out = ""
    out.reserveCapacity(syllable.utf8.count)
    var last: UInt8 = 0
    for b in syllable.utf8 {
      let digit: UInt8
      switch b {
      case 97...99: digit = 50   // a b c -> 2
      case 100...102: digit = 51 // d e f -> 3
      case 103...105: digit = 52 // g h i -> 4
      case 106...108: digit = 53 // j k l -> 5
      case 109...111: digit = 54 // m n o -> 6
      case 112...115: digit = 55 // p q r s -> 7
      case 116...118: digit = 56 // t u v -> 8
      case 119...122: digit = 57 // w x y z -> 9
      default: return nil
      }
      if digit != last {
        out.append(Character(UnicodeScalar(digit)))
        last = digit
      }
    }
    return out
  }

  /// 提取数字串里的九键按键（`2`–`9`）并折叠连续重复按键。
  static func collapsedNineKeyDigits(forDigits digits: Substring) -> String {
    var out = ""
    out.reserveCapacity(digits.utf8.count)
    var last: UInt8 = 0
    for b in digits.utf8 where (50...57).contains(b) {
      if b != last {
        out.append(Character(UnicodeScalar(b)))
        last = b
      }
    }
    return out
  }

  /// 为 iOS 原生九键顶栏投影要展示的候选拼音列表：
  /// - 单键态（未锁定数字只有 1 位）与系统原生九键一致，仅展示当前键可作拼音起头的单字母（小写，如 `5`→`j | k | l`、`6`→`m | n | o`、`8`→`t`）；
  /// - 多键态只保留**当前已按按键实际能拼出的音节**（长度不超过当前未锁定按键数，如 `746` 仅展示 `pin | qin | qi | si | pi | ri`，过滤掉超长预测补全 `shou/qing/ping/qiong` 与末尾 `W/X/Y/Z/9`）；
  /// - 当 `allowGlideCollapsedAlternatives` 为 `true`（当前未锁定段源自九键滑行）时，额外放行与未锁定数字轨迹折叠后同前缀的跨码重键备选音节（如 `24` 下的 `cai/bai/chi`、`26` 下的 `cao/bao/ban/can`、`74` 下的 `shi`），但仍严格过滤需要额外落键的前缀补全（如 `24` 下的 `chao`、`746` 下的 `qing/shou`）；
  /// - 多键无任何可组合音节时（如 `99`、`46`）回退展示当前首键小写声母（如 `w | x | y | z`、`g | h`）。
  static func nativeDisplayedItems(
    from spellings: [String],
    preedit: String,
    editingText: String,
    lastChosenIsLetter: Bool = false,
    isBrowsing: Bool = false,
    browsingSingleDigit: Bool? = nil,
    allowGlideCollapsedAlternatives: Bool = false
  ) -> [DisplayedItem] {
    if isSingleUnlockedDigit(
      preedit: preedit,
      editingText: editingText,
      lastChosenIsLetter: lastChosenIsLetter,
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
    let lockedCount = lockedSegments(
      preedit: preedit,
      editingText: editingText,
      lastChosenIsLetter: lastChosenIsLetter,
      isBrowsing: isBrowsing
    ).reduce(0) { $0 + $1.utf8.count }
    let maxSyllableLength: Int? = {
      guard !editingText.isEmpty else { return nil }
      let unlocked = max(0, editingText.utf8.count - lockedCount)
      if unlocked > 0 {
        return unlocked
      }
      let tailLen = preedit.split(separator: "'", omittingEmptySubsequences: true).last?.utf8.count ?? 0
      return tailLen > 0 ? tailLen : nil
    }()
    let unlockedCollapsed: String = {
      guard allowGlideCollapsedAlternatives, !editingText.isEmpty else { return "" }
      let digitsOnly = editingText.filter { $0 >= "2" && $0 <= "9" }
      guard lockedCount < digitsOnly.count else { return "" }
      return collapsedNineKeyDigits(forDigits: digitsOnly.dropFirst(lockedCount))
    }()
    let syllables = spellings.enumerated().compactMap { index, raw -> DisplayedItem? in
      guard isSyllable(raw) else { return nil }
      if let maxSyllableLength, raw.utf8.count > maxSyllableLength {
        guard !unlockedCollapsed.isEmpty,
              let syllableCollapsed = collapsedNineKeyDigits(forSyllable: raw),
              !syllableCollapsed.isEmpty,
              unlockedCollapsed.hasPrefix(syllableCollapsed) else {
          return nil
        }
      }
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

  /// 提取 `preedit` 中已真正点选锁定的前段拼音分片（含完整音节及多键简拼锁定的单声母，排除单键首字母限定与底部「选拼音」原地浏览中的临时段）。
  static func lockedSegments(
    preedit: String,
    editingText: String = "",
    lastChosenIsLetter: Bool = false,
    isBrowsing: Bool = false
  ) -> [String] {
    let parts = preedit.split(separator: "'", omittingEmptySubsequences: true)
    guard !parts.isEmpty else { return [] }
    let hasAnyDigits = parts.contains { part in
      part.utf8.contains { (48...57).contains($0) }
    }
    var segments: [String] = []
    for part in parts {
      guard !part.isEmpty, part.utf8.allSatisfy({ (97...122).contains($0) }) else {
        break
      }
      if part.utf8.count == 1 && editingText.count == 1 && lastChosenIsLetter {
        break
      }
      if part.utf8.count == 1 && editingText.count < 2 && !singleVowelSyllables.contains(String(part)) {
        break
      }
      segments.append(String(part))
    }
    if isBrowsing, !segments.isEmpty {
      if !lastChosenIsLetter || !hasAnyDigits {
        segments.removeLast()
      }
    }
    return segments
  }

  /// 当前九键组字是否仍有尚未锁定为候选拼音的按键段（用于决定顶栏右侧是否继续展示待选候选拼音）。
  static func hasPendingSpellingSelection(
    preedit: String,
    editingText: String = "",
    lastChosenIsLetter: Bool = false,
    isBrowsing: Bool = false
  ) -> Bool {
    let parts = preedit.split(separator: "'", omittingEmptySubsequences: true)
    guard !parts.isEmpty else { return false }
    let locked = lockedSegments(
      preedit: preedit,
      editingText: editingText,
      lastChosenIsLetter: lastChosenIsLetter,
      isBrowsing: isBrowsing
    )
    return locked.count < parts.count
  }

  /// 提取九键顶栏最左侧合并选中气泡内的展示文本（已选前段汉字 + 已选拼音音节之间以 `'` 分词，如 `pin`、`pin'yin`、`w'x`）。
  static func lockedBubbleText(
    phrasePrefix: String,
    preedit: String,
    editingText: String = "",
    lastChosenIsLetter: Bool = false,
    isBrowsing: Bool = false
  ) -> String {
    let locked = lockedSegments(
      preedit: preedit,
      editingText: editingText,
      lastChosenIsLetter: lastChosenIsLetter,
      isBrowsing: isBrowsing
    )
    return phrasePrefix + locked.joined(separator: "'")
  }

  /// 九键组字态下用户已点选/浏览候选拼音时，按「确认」直接上屏的拼音文本；未选候选拼音时返回 `nil`（沿用默认选首个候选词）。
  /// - 全部锁定（如 `ni`、`ni'hao`）或单键选中首字母（如 `m`）：直接上屏去掉分词符 `'` 后的所选拼音；
  /// - 部分锁定或带剩余未锁数字（如 `ni'426`、读音 `ni'hao`；或 `m4`、读音 `mi`）：上屏当前完整读音（去 `'`）；若读音为空或仍含数字，退回已选字母段；
  /// - 仅原地浏览数字项（如 `6`）：上屏该数字；
  /// - 若已有已选前段汉字（`phrasePrefix`），拼接在前面（与 26 键原文上屏一致）。
  static func returnCommitPinyin(
    phrasePrefix: String,
    preedit: String,
    reading: String,
    lastChosen: (spelling: String, isBrowsing: Bool)? = nil
  ) -> String? {
    let hasSelectedLetters = preedit.utf8.contains { (97...122).contains($0) }
    let hasBrowsedChoice = lastChosen?.isBrowsing == true
    guard hasSelectedLetters || hasBrowsedChoice else { return nil }

    let hasUnlockedDigits = preedit.utf8.contains { (48...57).contains($0) }
    if hasSelectedLetters && !hasUnlockedDigits {
      let letters = preedit.filter { $0 != "'" }
      guard !letters.isEmpty else { return nil }
      return phrasePrefix + letters
    }

    if !hasSelectedLetters, let chosen = lastChosen, chosen.isBrowsing, !chosen.spelling.isEmpty {
      return phrasePrefix + chosen.spelling.lowercased()
    }

    let cleanReading = reading.filter { $0 != "'" }
    let readingHasDigits = cleanReading.utf8.contains { (48...57).contains($0) }
    if !cleanReading.isEmpty && !readingHasDigits {
      return phrasePrefix + cleanReading
    }

    let selectedLetters = preedit.filter { ch in
      guard let byte = ch.asciiValue else { return false }
      return (97...122).contains(byte)
    }
    guard !selectedLetters.isEmpty else { return nil }
    return phrasePrefix + selectedLetters
  }

  /// 兼容旧调用点：返回带 `'` 分隔符的已选前段串。
  static func lockedInlineMarkedText(
    phrasePrefix: String,
    preedit: String,
    editingText: String = "",
    lastChosenIsLetter: Bool = false,
    isBrowsing: Bool = false
  ) -> String {
    let locked = lockedSegments(
      preedit: preedit,
      editingText: editingText,
      lastChosenIsLetter: lastChosenIsLetter,
      isBrowsing: isBrowsing
    )
    return phrasePrefix + locked.joined(separator: "'")
  }
}

/// 九键顶栏横向「选拼音」条（同时用于 iOS 原生九键组字态候选词上方常驻行，以及展开候选面板时的顶部选拼音行）。
///
/// 未限定拼音时所有项均不画底框容器，仅当用户实际选中或浏览某一项时才在该项上显示高亮胶囊容器；点按任意一项或「选拼音」键均可切换并原地刷新候选。
@MainActor
final class NineKeyStripSpellingBar: UIView {
  let scrollView = CandidateScrollView()
  var onSelect: ((Int) -> Void)?

  struct SelectionContext: Equatable {
    let document: UUID?
    let epoch: UInt64
    let generation: UInt64?
  }

  var selectionContext: (() -> SelectionContext?)?

  private struct SelectedVisualStyle: Equatable {
    let fill: UIColor
    let cornerRadius: CGFloat
    let borderWidth: CGFloat
    let borderColor: UIColor?
    let shadowColor: UIColor?
    let shadowRadius: CGFloat
    let shadowOffset: CGSize
    let underlineColor: UIColor?
    let underlineHeight: CGFloat
    let underlineLengthRatio: CGFloat
    let isRopeUnderline: Bool
    let foregroundColor: UIColor

    var usesUnderlineMarker: Bool {
      underlineColor != nil
    }

    /// 是否有外框/底色容器（圆角底色、描边或桌面主题底框），用于决定是否隐藏相邻竖线与触发胶囊形变。
    var showsContainerBox: Bool {
      !usesUnderlineMarker && (fill.cgColor.alpha > 0.001 || borderWidth > 0.01)
    }
  }

  private struct AppliedButtonState: Equatable {
    let title: String
    let raw: String
    let engineIndex: Int
    let isSelected: Bool
    let animatedCapsule: Bool
    let selectedStyle: SelectedVisualStyle?
    let regularTextColor: UIColor?

    /// 比较决定按钮外观的四个字段，仅供增量更新判断能否复用原 configuration。
    func matchesAppearance(of other: AppliedButtonState) -> Bool {
      isSelected == other.isSelected
        && animatedCapsule == other.animatedCapsule
        && selectedStyle == other.selectedStyle
        && regularTextColor == other.regularTextColor
    }
  }

  private let itemIdentifierPrefix: String
  private let showsSeparators: Bool
  /// 顶栏拼音滚动区与首位按钮的统一几何常量，供实时预览标签与正式拼音按钮共享，消除滑行结束后首位拼音横向跳动。
  private var scrollLeadingInset: CGFloat { showsSeparators ? 8 : 0 }
  private var buttonHorizontalInset: CGFloat { showsSeparators ? 13 : 11 }
  private var buttonMinimumWidth: CGFloat { showsSeparators ? 44 : 36 }
  private var itemFontSize: CGFloat { showsSeparators ? 15 : 16 }
  /// 允许向左侧外扩吸收的边距（覆盖顶栏 2pt 内缩与键盘左外边距），仅在无已锁前缀且停在起点时路由给首位候选拼音。
  var leadingEdgeHitExpansion: CGFloat = 0
  private let stack = UIStackView()
  private let selectionCapsuleView = UIView()
  private let lockedPrefixBubbleView = UIView()
  private let lockedPrefixUnderlineView = UIView()
  private let readingPrefixLabel = UILabel()
  private let readingPrefixDivider = UIView()
  private let previewLabel = UILabel()
  private var buttons: [KeyboardKeyButton] = []
  private var separators: [UIView] = []
  private var appliedItems: [NineKeySpellingCyclePolicy.DisplayedItem] = []
  private var appliedReadingPrefix: String?
  private var appliedSelectedStyle: SelectedVisualStyle?
  private var appliedSeparatorColor: UIColor?
  private var appliedRegularTextColor: UIColor?
  private var appliedButtonStates: [AppliedButtonState?] = []
  private var hasAppliedUpdate = false
  private(set) var appliedSelectedIndex: Int?
  private var capsuleAnimationGeneration: UInt64 = 0
  private var scrollLeadingToEdgeConstraint: NSLayoutConstraint?
  private var scrollLeadingAfterPrefixConstraint: NSLayoutConstraint?
  private var prefixDividerLeadingConstraint: NSLayoutConstraint?
  private var previewDividerLeadingConstraint: NSLayoutConstraint?
  private var previewMaxWidthWithItemsConstraint: NSLayoutConstraint?
  private var prefixMaxWidthWithItemsConstraint: NSLayoutConstraint?
  private var prefixMaxWidthFullConstraint: NSLayoutConstraint?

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
    // 不裁切自身边界，避免「圆角底色 · 按键颜色」的轻投影在 26pt/22pt 紧凑拼音行下被底边削平；水平滚动仍由 scrollView 自身裁切。
    clipsToBounds = false
    setContentHuggingPriority(.init(1), for: .horizontal)
    setContentCompressionResistancePriority(.init(1), for: .horizontal)

    scrollView.showsHorizontalScrollIndicator = false
    scrollView.disableEdgeEffects()
    scrollView.edgeFadePreset = .compactSyllable
    scrollView.backgroundColor = .clear
    if showsSeparators {
      // 左侧起始留白由 `scrollLeadingToEdgeConstraint`（8pt，对齐锁定气泡与下方候选胶囊）统一承担，
      // 保持 `contentInset.left = 0` 使静止起点恒为 `contentOffset = .zero`，彻底避免左侧羽化遮罩在未滚动时误挂载切边。
      scrollView.contentInset = UIEdgeInsets(top: 0, left: 0, bottom: 0, right: 6)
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
    stack.spacing = showsSeparators ? 2 : 6
    stack.translatesAutoresizingMaskIntoConstraints = false
    scrollView.addSubview(stack)

    lockedPrefixBubbleView.isHidden = true
    lockedPrefixBubbleView.isUserInteractionEnabled = false
    lockedPrefixBubbleView.accessibilityIdentifier = "\(accessibilityIdentifier)_lockedPrefixBubble"
    lockedPrefixBubbleView.layer.cornerCurve = .continuous
    lockedPrefixBubbleView.clipsToBounds = false
    lockedPrefixBubbleView.setContentHuggingPriority(.required, for: .horizontal)
    lockedPrefixBubbleView.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
    lockedPrefixBubbleView.translatesAutoresizingMaskIntoConstraints = false
    addSubview(lockedPrefixBubbleView)

    lockedPrefixUnderlineView.isHidden = true
    lockedPrefixUnderlineView.isUserInteractionEnabled = false
    lockedPrefixUnderlineView.isAccessibilityElement = false
    lockedPrefixUnderlineView.accessibilityIdentifier = "\(accessibilityIdentifier)_lockedPrefixUnderline"
    lockedPrefixUnderlineView.layer.cornerCurve = .continuous
    lockedPrefixBubbleView.addSubview(lockedPrefixUnderlineView)

    readingPrefixLabel.isHidden = true
    readingPrefixLabel.font = .systemFont(ofSize: showsSeparators ? 15 : 16, weight: .semibold)
    readingPrefixLabel.lineBreakMode = .byTruncatingHead
    readingPrefixLabel.isUserInteractionEnabled = false
    readingPrefixLabel.accessibilityIdentifier = "\(accessibilityIdentifier)_readingPrefix"
    readingPrefixLabel.setContentHuggingPriority(.required, for: .horizontal)
    readingPrefixLabel.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
    readingPrefixLabel.translatesAutoresizingMaskIntoConstraints = false
    lockedPrefixBubbleView.addSubview(readingPrefixLabel)

    readingPrefixDivider.isHidden = true
    readingPrefixDivider.isUserInteractionEnabled = false
    readingPrefixDivider.accessibilityElementsHidden = true
    readingPrefixDivider.translatesAutoresizingMaskIntoConstraints = false
    addSubview(readingPrefixDivider)

    previewLabel.isHidden = true
    previewLabel.font = .systemFont(ofSize: itemFontSize, weight: .regular)
    previewLabel.textAlignment = .center
    previewLabel.lineBreakMode = .byTruncatingHead
    previewLabel.isUserInteractionEnabled = false
    previewLabel.accessibilityIdentifier = "\(accessibilityIdentifier)_previewReading"
    previewLabel.translatesAutoresizingMaskIntoConstraints = false
    addSubview(previewLabel)

    let leadingEdge = scrollView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: scrollLeadingInset)
    let leadingAfterPrefix = scrollView.leadingAnchor.constraint(equalTo: readingPrefixDivider.trailingAnchor, constant: 4)
    scrollLeadingToEdgeConstraint = leadingEdge
    scrollLeadingAfterPrefixConstraint = leadingAfterPrefix

    let dividerLeadingFromPrefix = readingPrefixDivider.leadingAnchor.constraint(equalTo: lockedPrefixBubbleView.trailingAnchor, constant: 6)
    let dividerLeadingFromPreview = readingPrefixDivider.leadingAnchor.constraint(equalTo: previewLabel.trailingAnchor, constant: 6)
    prefixDividerLeadingConstraint = dividerLeadingFromPrefix
    previewDividerLeadingConstraint = dividerLeadingFromPreview
    let dividerWidth = readingPrefixDivider.widthAnchor.constraint(equalToConstant: 1.0 / max(UIScreen.main.scale, 2.0))
    let dividerHeight = readingPrefixDivider.heightAnchor.constraint(equalToConstant: showsSeparators ? 13 : 14)
    dividerHeight.priority = .defaultHigh
    let previewMaxWidthWithItems = previewLabel.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, multiplier: 0.48)
    previewMaxWidthWithItems.priority = UILayoutPriority(751)
    previewMaxWidthWithItemsConstraint = previewMaxWidthWithItems
    let prefixMaxWidthWithItems = lockedPrefixBubbleView.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, multiplier: 0.48)
    prefixMaxWidthWithItems.priority = .defaultHigh
    let prefixMaxWidthFull = lockedPrefixBubbleView.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -8)
    prefixMaxWidthFull.priority = .defaultHigh
    prefixMaxWidthWithItemsConstraint = prefixMaxWidthWithItems
    prefixMaxWidthFullConstraint = prefixMaxWidthFull
    let bubbleHeight = lockedPrefixBubbleView.heightAnchor.constraint(equalToConstant: showsSeparators ? 22 : 28)
    bubbleHeight.priority = .defaultHigh

    let previewMinWidth = previewLabel.widthAnchor.constraint(
      greaterThanOrEqualToConstant: max(0, buttonMinimumWidth - buttonHorizontalInset * 2))
    previewMinWidth.priority = .defaultHigh
    let stackHeight = stack.heightAnchor.constraint(equalTo: scrollView.frameLayoutGuide.heightAnchor)
    stackHeight.priority = .init(998)
    NSLayoutConstraint.activate([
      leadingEdge,
      scrollView.trailingAnchor.constraint(equalTo: trailingAnchor),
      scrollView.topAnchor.constraint(equalTo: topAnchor),
      scrollView.bottomAnchor.constraint(equalTo: bottomAnchor),
      lockedPrefixBubbleView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
      lockedPrefixBubbleView.centerYAnchor.constraint(equalTo: centerYAnchor),
      bubbleHeight,
      prefixMaxWidthWithItems,
      readingPrefixLabel.leadingAnchor.constraint(equalTo: lockedPrefixBubbleView.leadingAnchor, constant: 10),
      readingPrefixLabel.trailingAnchor.constraint(equalTo: lockedPrefixBubbleView.trailingAnchor, constant: -10),
      readingPrefixLabel.centerYAnchor.constraint(equalTo: lockedPrefixBubbleView.centerYAnchor),
      dividerLeadingFromPrefix,
      readingPrefixDivider.centerYAnchor.constraint(equalTo: centerYAnchor),
      dividerWidth,
      dividerHeight,
      previewLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: scrollLeadingInset + buttonHorizontalInset),
      previewLabel.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -10),
      previewLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
      previewMinWidth,
      stack.leadingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.leadingAnchor),
      stack.trailingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.trailingAnchor),
      stack.topAnchor.constraint(equalTo: scrollView.contentLayoutGuide.topAnchor),
      stack.bottomAnchor.constraint(equalTo: scrollView.contentLayoutGuide.bottomAnchor),
      stackHeight,
    ])
  }

  override func layoutSubviews() {
    super.layoutSubviews()
    syncLockedBubbleGeometry()
    syncSelectedButtonShadowAndUnderline()
  }

  /// 当前是否允许把顶栏最左侧留白（含 `scrollLeadingInset` 与外扩屏幕左缘）路由给第 1 个可见候选拼音。
  private var canRouteLeadingEdgeToFirstButton: Bool {
    showsSeparators
      && !isHidden
      && alpha > 0.01
      && isUserInteractionEnabled
      && !scrollView.isHidden
      && lockedPrefixBubbleView.isHidden
      && previewLabel.isHidden
      && scrollView.contentOffset.x <= -scrollView.adjustedContentInset.left + 1.0
  }

  override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
    if bounds.contains(point) { return true }
    guard leadingEdgeHitExpansion > 0, canRouteLeadingEdgeToFirstButton else { return false }
    return point.x >= bounds.minX - leadingEdgeHitExpansion
      && point.x < bounds.minX
      && point.y >= bounds.minY
      && point.y <= bounds.maxY
  }

  override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
    guard !isHidden, alpha > 0.01, isUserInteractionEnabled, self.point(inside: point, with: event) else {
      return nil
    }
    let direct = super.hitTest(point, with: event)
    if direct is UIControl { return direct }
    guard !scrollView.isHidden, point.y >= bounds.minY, point.y <= bounds.maxY else {
      return bounds.contains(point) ? direct : nil
    }
    // 1) 无已锁前缀且滚动区停在起点时，左侧安全留白与外扩屏幕边缘全部归属第 1 个候选拼音，消除左上角点击死区。
    if canRouteLeadingEdgeToFirstButton, point.x < scrollView.frame.minX {
      if let first = buttons.first(where: { !$0.isHidden && $0.isEnabled && $0.bounds.width > 0.5 }) {
        return first
      }
      return bounds.contains(point) ? direct : nil
    }
    // 2) 滚动视口内补齐上下行高死区与竖分隔线间隙，按横向距离归属最近可见候选拼音（中点平手优先靠前项）。
    guard point.x >= scrollView.frame.minX, point.x <= scrollView.frame.maxX else {
      return bounds.contains(point) ? direct : nil
    }
    let scrollPoint = convert(point, to: scrollView)
    let visibleViewport = scrollView.bounds
    let maxGapReach = max(stack.spacing * 2 + 2.5, 6.0)
    var best: (button: KeyboardKeyButton, dx: CGFloat)?
    for button in buttons where !button.isHidden && button.isEnabled {
      let frame = button.convert(button.bounds, to: scrollView)
      guard frame.width > 0.5, frame.maxX > visibleViewport.minX, frame.minX < visibleViewport.maxX else {
        continue
      }
      if scrollPoint.x >= frame.minX && scrollPoint.x <= frame.maxX {
        return button
      }
      let dx = max(frame.minX - scrollPoint.x, 0, scrollPoint.x - frame.maxX)
      guard dx <= maxGapReach else { continue }
      if best == nil || dx < best!.dx {
        best = (button, dx)
      }
    }
    if let matched = best?.button { return matched }
    return bounds.contains(point) ? direct : nil
  }

  override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
    super.traitCollectionDidChange(previousTraitCollection)
    guard traitCollection.hasDifferentColorAppearance(comparedTo: previousTraitCollection),
          let style = appliedSelectedStyle else { return }
    hasAppliedUpdate = false
    appliedButtonStates = Array(repeating: nil, count: buttons.count)
    applyBubbleLayerStyle(style, to: lockedPrefixBubbleView)
    syncLockedBubbleGeometry()
    if let selected = appliedSelectedIndex, buttons.indices.contains(selected), !buttons[selected].isHidden {
      if style.usesUnderlineMarker {
        applyLineMarkerAppearance(to: selectionCapsuleView, style: style, size: selectionCapsuleView.bounds.size)
      } else {
        applyShadow(from: style, to: buttons[selected], cornerRadius: resolvedCornerRadius(style.cornerRadius, for: buttons[selected].bounds.size))
      }
    }
    if !selectionCapsuleView.isHidden, !style.usesUnderlineMarker {
      applyBubbleLayerStyle(style, to: selectionCapsuleView)
    }
  }

  /// 为下划线或绞绳下划线视图应用对应填充/CoreGraphics 绞绳图像。
  private func applyLineMarkerAppearance(to view: UIView, style: SelectedVisualStyle, size: CGSize) {
    guard let underlineColor = style.underlineColor else { return }
    if style.isRopeUnderline {
      let scale = traitCollection.displayScale > 0 ? traitCollection.displayScale : UIScreen.main.scale
      let resolved = underlineColor.resolvedColor(with: traitCollection)
      view.backgroundColor = .clear
      view.layer.cornerRadius = 0
      let image = CandidateRopeRenderer.image(size: size, color: resolved, scale: scale)
      view.layer.contents = image?.cgImage
      view.layer.contentsScale = scale
      view.layer.contentsGravity = .resize
    } else {
      view.layer.contents = nil
      view.backgroundColor = underlineColor
      view.layer.cornerRadius = style.underlineHeight * 0.5
    }
  }

  private func resolvedCornerRadius(_ nominal: CGFloat, for size: CGSize) -> CGFloat {
    let maxRadius = min(size.width, size.height) * 0.5
    return maxRadius > 0 ? min(nominal, maxRadius) : nominal
  }

  /// 按 `CandidateSelectionPillView` 同源规则将阴影、边框与圆角写入指定容器层。
  private func applyShadow(from style: SelectedVisualStyle, to view: UIView, cornerRadius: CGFloat) {
    if let shadowColor = style.shadowColor {
      let resolved = shadowColor.resolvedColor(with: traitCollection)
      let alpha = Float(resolved.cgColor.alpha)
      view.layer.shadowColor = resolved.withAlphaComponent(1).cgColor
      view.layer.shadowOpacity = alpha
      view.layer.shadowRadius = style.shadowRadius
      view.layer.shadowOffset = style.shadowOffset
      if view.bounds.width > 1, view.bounds.height > 1 {
        view.layer.shadowPath = UIBezierPath(roundedRect: view.bounds, cornerRadius: cornerRadius).cgPath
      } else {
        view.layer.shadowPath = nil
      }
    } else {
      view.layer.shadowColor = nil
      view.layer.shadowOpacity = 0
      view.layer.shadowRadius = 0
      view.layer.shadowOffset = .zero
      view.layer.shadowPath = nil
    }
  }

  private func applyBubbleLayerStyle(_ style: SelectedVisualStyle, to view: UIView) {
    let resolvedRadius = resolvedCornerRadius(style.cornerRadius, for: view.bounds.size)
    view.backgroundColor = style.fill
    view.layer.cornerRadius = resolvedRadius
    view.layer.borderWidth = style.borderWidth
    view.layer.borderColor = style.borderColor?.resolvedColor(with: traitCollection).cgColor
    applyShadow(from: style, to: view, cornerRadius: resolvedRadius)
  }

  /// 更新最左侧已选拼音气泡的夹紧圆角、投影路径以及下划线几何。
  private func syncLockedBubbleGeometry() {
    guard !lockedPrefixBubbleView.isHidden, let style = appliedSelectedStyle else { return }
    let bounds = lockedPrefixBubbleView.bounds
    let resolvedRadius = resolvedCornerRadius(style.cornerRadius, for: bounds.size)
    if !style.usesUnderlineMarker {
      lockedPrefixBubbleView.layer.cornerRadius = resolvedRadius
    }
    applyShadow(from: style, to: lockedPrefixBubbleView, cornerRadius: resolvedRadius)
    if style.underlineColor != nil, bounds.width > 1, bounds.height > 1 {
      let barHeight = style.underlineHeight
      let textWidth = readingPrefixLabel.bounds.width > 1 ? readingPrefixLabel.bounds.width : max(bounds.width - 20, 8)
      let barWidth = min(max(textWidth * style.underlineLengthRatio, barHeight), max(bounds.width - 4, barHeight))
      lockedPrefixUnderlineView.frame = CGRect(
        x: (bounds.width - barWidth) * 0.5,
        y: max(0, bounds.height - barHeight),
        width: barWidth,
        height: barHeight
      )
      applyLineMarkerAppearance(to: lockedPrefixUnderlineView, style: style, size: lockedPrefixUnderlineView.bounds.size)
      if lockedPrefixUnderlineView.isHidden { lockedPrefixUnderlineView.isHidden = false }
    } else if !lockedPrefixUnderlineView.isHidden {
      lockedPrefixUnderlineView.layer.contents = nil
      lockedPrefixUnderlineView.isHidden = true
    }
  }

  /// 在静态落稳态下同步右侧已选拼音按钮的阴影路径或下划线矩形。
  private func syncSelectedButtonShadowAndUnderline() {
    guard let style = appliedSelectedStyle else { return }
    guard let selected = appliedSelectedIndex,
          buttons.indices.contains(selected),
          !buttons[selected].isHidden else { return }
    let button = buttons[selected]
    if style.usesUnderlineMarker {
      if selectionCapsuleView.layer.animationKeys()?.isEmpty ?? true {
        let target = underlineFrame(for: button, style: style)
        if target.width > 0.5, target.height > 0.5 {
          selectionCapsuleView.frame = target
          applyLineMarkerAppearance(to: selectionCapsuleView, style: style, size: target.size)
          selectionCapsuleView.isHidden = false
        }
      }
    } else if selectionCapsuleView.isHidden {
      let resolvedRadius = resolvedCornerRadius(style.cornerRadius, for: button.bounds.size)
      applyShadow(from: style, to: button, cornerRadius: resolvedRadius)
    }
  }

  private func underlineFrame(for button: UIButton, style: SelectedVisualStyle) -> CGRect {
    let rawFrame = button.convert(button.bounds, to: scrollView)
    guard rawFrame.width > 1, rawFrame.height > 1 else { return .zero }
    let barHeight = style.underlineHeight
    let baseWidth = max(rawFrame.width - 8, barHeight)
    let barWidth = min(max(baseWidth * style.underlineLengthRatio, barHeight), rawFrame.width)
    return CGRect(
      x: rawFrame.midX - barWidth * 0.5,
      y: max(rawFrame.minY, rawFrame.maxY - barHeight),
      width: barWidth,
      height: barHeight
    )
  }

  /// 将「候选词选中样式」映射为顶栏已选拼音的 100% 同源视觉参数（键盘配色直连 `CandidateSelectionRenderer`）。
  private func resolvedSelectedStyle(
    selectionConfig: CandidateSelectionConfiguration,
    skin: KeyboardTheme,
    palette: CandidatePalette?,
    fontSize: CGFloat
  ) -> SelectedVisualStyle {
    let usesDesktopPalette = palette.map { !$0.usesKeyboardStyle } ?? false
    if usesDesktopPalette, let palette {
      return SelectedVisualStyle(
        fill: palette.selected,
        cornerRadius: palette.layout?.itemRadius ?? 9,
        borderWidth: palette.layout?.borderWidth ?? 1,
        borderColor: palette.border,
        shadowColor: nil,
        shadowRadius: 0,
        shadowOffset: .zero,
        underlineColor: nil,
        underlineHeight: 0,
        underlineLengthRatio: 0,
        isRopeUnderline: false,
        foregroundColor: palette.selectedText ?? palette.accent
      )
    }

    let pillStyle = CandidateSelectionRenderer.pillStyle(
      config: selectionConfig,
      converting: false,
      skin: skin,
      fontSize: fontSize
    )
    let foreground = CandidateSelectionRenderer.foregroundColor(
      config: selectionConfig,
      skin: skin,
      palette: palette,
      primarySelected: true,
      pinned: false,
      confidentCorrection: false
    )
    if selectionConfig.style.isLineStyle {
      let isRope = selectionConfig.style == .rope
      let rawHeight = selectionConfig.resolvedLineMarkerHeight(for: selectionConfig.style)
      let barHeight = isRope ? min(rawHeight, showsSeparators ? 5.0 : 6.0) : rawHeight
      let barColor = (isRope ? pillStyle.ropeColor : pillStyle.backgroundColor)
        ?? CandidateSelectionRenderer.tintColor(config: selectionConfig, skin: skin)
      return SelectedVisualStyle(
        fill: .clear,
        cornerRadius: 0,
        borderWidth: 0,
        borderColor: nil,
        shadowColor: nil,
        shadowRadius: 0,
        shadowOffset: .zero,
        underlineColor: barColor,
        underlineHeight: barHeight,
        underlineLengthRatio: selectionConfig.clampedUnderlineLength,
        isRopeUnderline: isRope,
        foregroundColor: foreground
      )
    }

    return SelectedVisualStyle(
      fill: pillStyle.backgroundColor ?? .clear,
      cornerRadius: pillStyle.cornerRadius,
      borderWidth: pillStyle.borderWidth,
      borderColor: pillStyle.borderColor,
      shadowColor: pillStyle.shadowColor,
      shadowRadius: pillStyle.shadowRadius,
      shadowOffset: pillStyle.shadowOffset,
      underlineColor: nil,
      underlineHeight: 0,
      underlineLengthRatio: 0,
      isRopeUnderline: false,
      foregroundColor: foreground
    )
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  /// 切换九键最左侧已选拼音合并选中气泡与分割线的显示状态及约束。
  private func setReadingPrefixVisible(_ visible: Bool, hasItems: Bool, anchoredToPreview: Bool = false) {
    if lockedPrefixBubbleView.isHidden == visible { lockedPrefixBubbleView.isHidden = !visible }
    if readingPrefixLabel.isHidden == visible { readingPrefixLabel.isHidden = !visible }
    let showDivider = (visible || anchoredToPreview) && hasItems
    if readingPrefixDivider.isHidden == showDivider { readingPrefixDivider.isHidden = !showDivider }
    func setActive(_ constraint: NSLayoutConstraint?, _ active: Bool) {
      if let constraint, constraint.isActive != active {
        constraint.isActive = active
      }
    }
    let usesDivider = visible || (anchoredToPreview && hasItems)
    setActive(prefixDividerLeadingConstraint, !anchoredToPreview)
    setActive(previewDividerLeadingConstraint, anchoredToPreview)
    setActive(previewMaxWidthWithItemsConstraint, anchoredToPreview && hasItems)
    setActive(scrollLeadingToEdgeConstraint, !usesDivider)
    setActive(scrollLeadingAfterPrefixConstraint, usesDivider)
    setActive(prefixMaxWidthWithItemsConstraint, visible && hasItems)
    setActive(prefixMaxWidthFullConstraint, visible && !hasItems)
  }

  /// 26 键输入 / 滑行实时预览态：在候选词上方行里直接展示当前未确认拼音串（不拦截触摸），空态自动折叠归零。
  func showPreviewReading(
    _ reading: String,
    skin: KeyboardTheme,
    palette: CandidatePalette?
  ) {
    hasAppliedUpdate = false
    cancelSelectionCapsuleAnimation()
    let usesDesktopPalette = palette.map { !$0.usesKeyboardStyle } ?? false
    appliedReadingPrefix = nil
    readingPrefixLabel.text = nil
    setReadingPrefixVisible(false, hasItems: false)
    previewLabel.text = reading
    previewLabel.textColor = usesDesktopPalette
      ? (palette?.text ?? skin.keyForeground)
      : skin.keyForeground
    if previewLabel.isHidden { previewLabel.isHidden = false }
    if !scrollView.isHidden { scrollView.isHidden = true }
  }

  /// 26 键全拼收起态：左侧保留 `previewLabel` 展示完整未确认读音，右侧紧接淡竖线与原生九键同款横向可点选候选拼音条。
  func showPreviewReadingWithChoices(
    reading: String,
    items: [NineKeySpellingCyclePolicy.DisplayedItem],
    selectedIndex: Int? = nil,
    skin: KeyboardTheme,
    palette: CandidatePalette?,
    canvasLoaded: Bool,
    selectionConfig: CandidateSelectionConfiguration = .default
  ) {
    update(
      items: items,
      selectedIndex: selectedIndex,
      readingPrefix: nil,
      skin: skin,
      palette: palette,
      canvasLoaded: canvasLoaded,
      selectionConfig: selectionConfig,
      previewReading: reading
    )
  }

  /// 退出滑行实时预览与 26 键未确认拼音展示：隐藏并清空文本，恢复常规候选拼音滚动条并归零滚动偏移。
  func clearPreviewReading() {
    hasAppliedUpdate = false
    appliedItems = []
    cancelSelectionCapsuleAnimation()
    appliedReadingPrefix = nil
    readingPrefixLabel.text = nil
    setReadingPrefixVisible(false, hasItems: false)
    previewLabel.text = nil
    if !previewLabel.isHidden { previewLabel.isHidden = true }
    if scrollView.isHidden { scrollView.isHidden = false }
    let leadingOffset = CGPoint(x: -scrollView.adjustedContentInset.left, y: 0)
    if scrollView.contentOffset != leadingOffset {
      scrollView.setContentOffset(leadingOffset, animated: false)
    }
  }

  private func cancelSelectionCapsuleAnimation() {
    capsuleAnimationGeneration &+= 1
    selectionCapsuleView.layer.removeAllAnimations()
    selectionCapsuleView.layer.contents = nil
    selectionCapsuleView.alpha = 1
    selectionCapsuleView.transform = .identity
    selectionCapsuleView.isHidden = true
  }

  /// 更新横向拼音按钮列表并同步当前皮肤/候选配色与候选词选中样式：
  /// - 左侧已选拼音合并气泡与右侧选中项 100% 同源复用 `CandidateSelectionRenderer`（支持圆角底色·按键/标识色、描边、下划线、文字颜色及桌面主题）；
  /// - 切换选中项时浮层胶囊或下划线平滑弹簧跟随并自动滚入视口；
  /// - 对完整入参与单颗按钮状态做增量比对，同帧重复调用或连续未变笔段直接短路，避免无谓重建 `UIButton.Configuration` 与同步布局。
  func update(
    items: [NineKeySpellingCyclePolicy.DisplayedItem],
    selectedIndex: Int? = nil,
    readingPrefix: String? = nil,
    skin: KeyboardTheme,
    palette: CandidatePalette?,
    canvasLoaded: Bool,
    selectionConfig: CandidateSelectionConfiguration = .default,
    previewReading: String? = nil
  ) {
    let usesDesktopPalette = palette.map { !$0.usesKeyboardStyle } ?? false
    let separatorColor: UIColor = usesDesktopPalette
      ? (palette?.border ?? skin.hairline)
      : skin.keyForeground.withAlphaComponent(0.20)
    let regularTextColor: UIColor = usesDesktopPalette ? (palette?.text ?? skin.keyForeground) : skin.keyForeground
    let normalizedPreview = (previewReading?.isEmpty == false) ? previewReading : nil
    let normalizedPrefix = normalizedPreview == nil ? ((readingPrefix?.isEmpty == false) ? readingPrefix : nil) : nil
    let validSelected = selectedIndex.flatMap { items.indices.contains($0) ? $0 : nil }
    let fontSize = itemFontSize
    let style = resolvedSelectedStyle(
      selectionConfig: selectionConfig,
      skin: skin,
      palette: palette,
      fontSize: fontSize
    )
    if hasAppliedUpdate
      && previewLabel.isHidden == (normalizedPreview == nil)
      && previewLabel.text == normalizedPreview
      && !scrollView.isHidden
      && appliedItems == items
      && appliedSelectedIndex == validSelected
      && appliedReadingPrefix == normalizedPrefix
      && appliedSelectedStyle == style
      && appliedSeparatorColor == separatorColor
      && appliedRegularTextColor == regularTextColor {
      return
    }
    if let normalizedPreview {
      previewLabel.text = normalizedPreview
      previewLabel.textColor = regularTextColor
      if previewLabel.isHidden { previewLabel.isHidden = false }
    } else if !previewLabel.isHidden {
      previewLabel.isHidden = true
    }
    if scrollView.isHidden { scrollView.isHidden = false }
    let previousPrefix = appliedReadingPrefix
    let prefixChanged = previousPrefix != normalizedPrefix
    let styleChanged = appliedSelectedStyle != style
    appliedReadingPrefix = normalizedPrefix
    appliedSelectedStyle = style
    appliedSeparatorColor = separatorColor
    appliedRegularTextColor = regularTextColor
    hasAppliedUpdate = true

    let regularFont = UIFont.systemFont(ofSize: fontSize, weight: .regular)
    let selectedFont = UIFont.systemFont(ofSize: fontSize, weight: .semibold)
    let insets = showsSeparators
      ? NSDirectionalEdgeInsets(top: 1, leading: buttonHorizontalInset, bottom: 1, trailing: buttonHorizontalInset)
      : NSDirectionalEdgeInsets(top: 4, leading: buttonHorizontalInset, bottom: 4, trailing: buttonHorizontalInset)

    if let normalizedPrefix {
      if prefixChanged || styleChanged || readingPrefixLabel.text != normalizedPrefix {
        readingPrefixLabel.text = normalizedPrefix
        readingPrefixLabel.font = selectedFont
        readingPrefixLabel.textColor = style.foregroundColor
        applyBubbleLayerStyle(style, to: lockedPrefixBubbleView)
        readingPrefixDivider.backgroundColor = separatorColor
      }
      setReadingPrefixVisible(true, hasItems: !items.isEmpty)
      if prefixChanged || styleChanged {
        // 同步落位 `scrollView` 约束，避免前缀变化做 `layoutIfNeeded` 弹簧动画期间视觉位置与模型层命中框错位。
        UIView.performWithoutAnimation {
          self.layoutIfNeeded()
          syncLockedBubbleGeometry()
        }
      }
      if window != nil, !UIAccessibility.isReduceMotionEnabled, previousPrefix == nil {
        lockedPrefixBubbleView.alpha = 0
        lockedPrefixBubbleView.transform = CGAffineTransform(scaleX: 0.92, y: 0.92)
        UIView.animate(
          withDuration: 0.20,
          delay: 0,
          usingSpringWithDamping: 0.88,
          initialSpringVelocity: 0,
          options: [.beginFromCurrentState, .allowUserInteraction],
          animations: {
            self.lockedPrefixBubbleView.alpha = 1
            self.lockedPrefixBubbleView.transform = .identity
          }
        )
      } else {
        lockedPrefixBubbleView.alpha = 1
        lockedPrefixBubbleView.transform = .identity
      }
    } else if let normalizedPreview {
      lockedPrefixBubbleView.layer.removeAllAnimations()
      lockedPrefixBubbleView.alpha = 1
      lockedPrefixBubbleView.transform = .identity
      if !lockedPrefixUnderlineView.isHidden { lockedPrefixUnderlineView.isHidden = true }
      if readingPrefixLabel.text != nil { readingPrefixLabel.text = nil }
      readingPrefixDivider.backgroundColor = separatorColor
      setReadingPrefixVisible(false, hasItems: !items.isEmpty, anchoredToPreview: true)
      if prefixChanged || previewLabel.text != normalizedPreview {
        UIView.performWithoutAnimation {
          self.layoutIfNeeded()
        }
      }
    } else {
      lockedPrefixBubbleView.layer.removeAllAnimations()
      lockedPrefixBubbleView.alpha = 1
      lockedPrefixBubbleView.transform = .identity
      if !lockedPrefixUnderlineView.isHidden { lockedPrefixUnderlineView.isHidden = true }
      if readingPrefixLabel.text != nil { readingPrefixLabel.text = nil }
      setReadingPrefixVisible(false, hasItems: !items.isEmpty)
      if prefixChanged {
        UIView.performWithoutAnimation {
          self.layoutIfNeeded()
        }
      }
    }
    let listChanged = appliedItems != items
    let previousSelected = appliedSelectedIndex
    let selectionChanged = previousSelected != validSelected
    let previousCapsuleFrame: CGRect? = {
      if !selectionCapsuleView.isHidden {
        let liveFrame = selectionCapsuleView.layer.presentation()?.frame ?? selectionCapsuleView.frame
        if liveFrame.width > 1, liveFrame.height > 1 { return liveFrame }
      }
      guard let prev = previousSelected,
            buttons.indices.contains(prev),
            !buttons[prev].isHidden else { return nil }
      if style.usesUnderlineMarker {
        let frame = underlineFrame(for: buttons[prev], style: style)
        return (frame.width > 1 && frame.height > 0.5) ? frame : nil
      }
      let frame = buttons[prev].convert(buttons[prev].bounds, to: scrollView)
      return (frame.width > 1 && frame.height > 1) ? frame : nil
    }()
    appliedItems = items
    appliedSelectedIndex = validSelected

    var createdAnyButton = false
    while buttons.count < items.count {
      if showsSeparators, !buttons.isEmpty {
        let separator = makeSeparatorView()
        separators.append(separator)
        stack.addArrangedSubview(separator)
      }
      let button = makeSpellingButton()
      buttons.append(button)
      appliedButtonStates.append(nil)
      stack.addArrangedSubview(button)
      createdAnyButton = true
    }
    while appliedButtonStates.count < buttons.count {
      appliedButtonStates.append(nil)
    }

    let canAnimateCapsule = window != nil
      && !UIAccessibility.isReduceMotionEnabled
      && selectionChanged
      && (!listChanged || previousCapsuleFrame != nil)
      && (style.showsContainerBox || style.usesUnderlineMarker)

    var anyButtonOrVisibilityChanged = createdAnyButton
    UIView.performWithoutAnimation {
      for (index, button) in buttons.enumerated() {
        guard items.indices.contains(index) else {
          if !button.isHidden {
            button.isHidden = true
            anyButtonOrVisibilityChanged = true
          }
          appliedButtonStates[index] = nil
          continue
        }
        let item = items[index]
        let isSelected = index == validSelected
        if button.isHidden {
          button.isHidden = false
          anyButtonOrVisibilityChanged = true
        }
        let targetState = AppliedButtonState(
          title: item.title,
          raw: item.raw,
          engineIndex: item.engineIndex,
          isSelected: isSelected,
          animatedCapsule: isSelected && canAnimateCapsule,
          selectedStyle: isSelected ? style : nil,
          regularTextColor: isSelected ? nil : regularTextColor
        )
        let previousState = appliedButtonStates[index]
        if previousState == targetState {
          continue
        }
        if let previous = appliedButtonStates[index],
           previous.matchesAppearance(of: targetState),
           var config = button.configuration {
          // 外观未变，仅标题、原始串或引擎下标变化：复用原 configuration，避免逐钮重建字体与背景。
          appliedButtonStates[index] = targetState
          if previous.title != targetState.title {
            config.title = item.title
            button.configuration = config
            button.accessibilityIdentifier = "\(itemIdentifierPrefix)\(item.title)"
            anyButtonOrVisibilityChanged = true
          }
          if previous.raw != targetState.raw {
            button.accessibilityLabel = KeyboardNineKeyPanelColumns.spellingAccessibilityLabel(item.raw)
          }
          if previous.engineIndex != targetState.engineIndex {
            button.tag = item.engineIndex
          }
          continue
        }
        appliedButtonStates[index] = targetState
        anyButtonOrVisibilityChanged = true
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
          if style.showsContainerBox {
            // 浮层胶囊在途动画期间将按钮自身底色压至近透明（有底色时仍非 `.clear` 以兼容选中态语义检查），落稳后恢复原底色。
            config.background.backgroundColor = canAnimateCapsule
              ? (style.fill.cgColor.alpha > 0 ? style.fill.withAlphaComponent(0.001) : .clear)
              : style.fill
            config.background.cornerRadius = style.cornerRadius
            config.background.strokeWidth = canAnimateCapsule ? 0 : style.borderWidth
            config.background.strokeColor = canAnimateCapsule ? nil : style.borderColor
          } else {
            config.background.backgroundColor = .clear
            config.background.cornerRadius = 0
            config.background.strokeWidth = 0
            config.background.strokeColor = nil
          }
          config.baseForegroundColor = style.foregroundColor
        } else {
          config.background.backgroundColor = .clear
          config.background.cornerRadius = 0
          config.background.strokeWidth = 0
          config.background.strokeColor = nil
          config.baseForegroundColor = regularTextColor
        }
        button.configuration = config
        button.isSelected = isSelected
        button.layer.shadowColor = nil
        button.layer.shadowOpacity = 0
        button.layer.shadowRadius = 0
        button.layer.shadowOffset = .zero
        button.layer.shadowPath = nil
        button.tag = item.engineIndex
        button.accessibilityLabel = KeyboardNineKeyPanelColumns.spellingAccessibilityLabel(item.raw)
        button.accessibilityIdentifier = "\(itemIdentifierPrefix)\(item.title)"
        button.accessibilityTraits = isSelected ? [.button, .selected] : [.button]
      }
      if showsSeparators {
        for (sepIndex, separator) in separators.enumerated() {
          let visible = sepIndex + 1 < items.count
          if separator.isHidden == visible {
            separator.isHidden = !visible
            anyButtonOrVisibilityChanged = true
          }
          if visible {
            separator.backgroundColor = separatorColor
            if !canAnimateCapsule {
              let adjacentToSelected = style.showsContainerBox
                && (validSelected.map { $0 == sepIndex || $0 == sepIndex + 1 } ?? false)
              separator.alpha = adjacentToSelected ? 0 : 1
            }
          }
        }
      }
      if anyButtonOrVisibilityChanged || listChanged || selectionChanged || prefixChanged {
        stack.layoutIfNeeded()
        scrollView.layoutIfNeeded()
      }
      if let validSelected,
         buttons.indices.contains(validSelected),
         !buttons[validSelected].isHidden,
         style.showsContainerBox,
         !canAnimateCapsule {
        let selectedButton = buttons[validSelected]
        let resolvedRadius = resolvedCornerRadius(style.cornerRadius, for: selectedButton.bounds.size)
        applyShadow(from: style, to: selectedButton, cornerRadius: resolvedRadius)
      }
    }

    animateSelectionCapsuleIfNeeded(
      canAnimate: canAnimateCapsule,
      validSelected: validSelected,
      previousFrame: previousCapsuleFrame,
      style: style
    )

    let leadingOffset = CGPoint(x: -scrollView.adjustedContentInset.left, y: 0)
    if listChanged, scrollView.contentOffset != leadingOffset {
      scrollView.setContentOffset(leadingOffset, animated: false)
    }
    if (listChanged || selectionChanged),
       let validSelected,
       buttons.indices.contains(validSelected),
       !buttons[validSelected].isHidden,
       scrollView.bounds.width > 0,
       scrollView.contentSize.width > scrollView.bounds.width {
      if validSelected == 0 {
        scrollView.setContentOffset(leadingOffset, animated: !listChanged)
      } else {
        var targetRect = buttons[validSelected].convert(buttons[validSelected].bounds, to: scrollView)
          .insetBy(dx: -8, dy: 0)
        targetRect.origin.x = max(0, targetRect.origin.x)
        scrollView.scrollRectToVisible(targetRect, animated: !listChanged)
      }
    }
  }

  /// 驱动顶栏选拼音高亮胶囊（或下划线）在选中项变化时的弹簧平移与显隐动画（对齐 Y 键盘 `SyllableBarView` 浮层胶囊）。
  private func animateSelectionCapsuleIfNeeded(
    canAnimate: Bool,
    validSelected: Int?,
    previousFrame: CGRect?,
    style: SelectedVisualStyle
  ) {
    if style.usesUnderlineMarker {
      applyUnderlineMarker(
        canAnimate: canAnimate,
        validSelected: validSelected,
        previousFrame: previousFrame,
        style: style
      )
      return
    }
    guard canAnimate, style.showsContainerBox else {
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
      restoreStaticSelectedBackground(on: targetButton, style: style)
      cancelSelectionCapsuleAnimation()
      applySeparatorAlphas()
      return
    }

    let resolvedRadius = resolvedCornerRadius(style.cornerRadius, for: targetFrame.size)
    UIView.performWithoutAnimation {
      selectionCapsuleView.layer.contents = nil
      selectionCapsuleView.backgroundColor = style.fill
      selectionCapsuleView.layer.cornerRadius = resolvedRadius
      selectionCapsuleView.layer.borderWidth = style.borderWidth
      selectionCapsuleView.layer.borderColor = style.borderColor?.resolvedColor(with: traitCollection).cgColor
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
      applyShadow(from: style, to: selectionCapsuleView, cornerRadius: resolvedRadius)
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
          self.selectionCapsuleView.layer.cornerRadius = resolvedRadius
          self.applyShadow(from: style, to: self.selectionCapsuleView, cornerRadius: resolvedRadius)
        }
        applySeparatorAlphas()
      },
      completion: { [weak self, weak targetButton] _ in
        guard let self, self.capsuleAnimationGeneration == generation else { return }
        if let targetButton, self.appliedSelectedIndex == validSelected {
          self.restoreStaticSelectedBackground(on: targetButton, style: style)
        }
        self.selectionCapsuleView.isHidden = true
      }
    )
  }

  /// 「下划线」选中样式下复用 `selectionCapsuleView` 在右侧已选拼音下方常驻绘制圆头下划线并支持弹簧平移。
  private func applyUnderlineMarker(
    canAnimate: Bool,
    validSelected: Int?,
    previousFrame: CGRect?,
    style: SelectedVisualStyle
  ) {
    capsuleAnimationGeneration &+= 1
    let generation = capsuleAnimationGeneration
    selectionCapsuleView.layer.removeAllAnimations()
    selectionCapsuleView.layer.borderWidth = 0
    selectionCapsuleView.layer.borderColor = nil
    selectionCapsuleView.layer.shadowColor = nil
    selectionCapsuleView.layer.shadowOpacity = 0
    selectionCapsuleView.layer.shadowRadius = 0
    selectionCapsuleView.layer.shadowOffset = .zero
    selectionCapsuleView.layer.shadowPath = nil

    guard let validSelected,
          buttons.indices.contains(validSelected),
          !buttons[validSelected].isHidden else {
      selectionCapsuleView.isHidden = true
      selectionCapsuleView.alpha = 1
      selectionCapsuleView.transform = .identity
      return
    }

    let targetFrame = underlineFrame(for: buttons[validSelected], style: style)
    guard targetFrame.width > 0.5, targetFrame.height > 0.5 else {
      selectionCapsuleView.layer.contents = nil
      selectionCapsuleView.isHidden = true
      return
    }
    if canAnimate, let previousFrame {
      UIView.performWithoutAnimation {
        selectionCapsuleView.transform = .identity
        selectionCapsuleView.alpha = 1
        selectionCapsuleView.frame = previousFrame
        applyLineMarkerAppearance(to: selectionCapsuleView, style: style, size: targetFrame.size)
        selectionCapsuleView.isHidden = false
      }
      UIView.animate(
        withDuration: 0.24,
        delay: 0,
        usingSpringWithDamping: 0.86,
        initialSpringVelocity: 0,
        options: [.beginFromCurrentState, .allowUserInteraction],
        animations: {
          self.selectionCapsuleView.frame = targetFrame
        },
        completion: { [weak self] _ in
          guard let self, self.capsuleAnimationGeneration == generation else { return }
          self.selectionCapsuleView.frame = targetFrame
          self.applyLineMarkerAppearance(to: self.selectionCapsuleView, style: style, size: targetFrame.size)
        }
      )
    } else {
      UIView.performWithoutAnimation {
        selectionCapsuleView.transform = .identity
        selectionCapsuleView.alpha = 1
        selectionCapsuleView.frame = targetFrame
        applyLineMarkerAppearance(to: selectionCapsuleView, style: style, size: targetFrame.size)
        selectionCapsuleView.isHidden = false
      }
    }
  }

  private func restoreStaticSelectedBackground(
    on button: UIButton,
    style: SelectedVisualStyle
  ) {
    if let index = buttons.firstIndex(where: { $0 === button }), appliedButtonStates.indices.contains(index) {
      appliedButtonStates[index] = nil
    }
    UIView.performWithoutAnimation {
      guard var config = button.configuration else { return }
      config.background.backgroundColor = style.fill
      config.background.cornerRadius = style.cornerRadius
      config.background.strokeWidth = style.borderWidth
      config.background.strokeColor = style.borderColor
      button.configuration = config
      button.layoutIfNeeded()
      let resolvedRadius = resolvedCornerRadius(style.cornerRadius, for: button.bounds.size)
      applyShadow(from: style, to: button, cornerRadius: resolvedRadius)
    }
  }

  private func makeSeparatorView() -> UIView {
    let view = UIView()
    view.isUserInteractionEnabled = false
    view.accessibilityElementsHidden = true
    view.translatesAutoresizingMaskIntoConstraints = false
    let width = view.widthAnchor.constraint(equalToConstant: 1.0 / max(UIScreen.main.scale, 2.0))
    let height = view.heightAnchor.constraint(equalToConstant: 13)
    height.priority = .defaultHigh
    NSLayoutConstraint.activate([width, height])
    return view
  }

  private func makeSpellingButton() -> KeyboardKeyButton {
    struct PressedSpelling: Equatable {
      let context: SelectionContext?
      let index: Int
      let item: String?
    }
    func current(_ bar: NineKeyStripSpellingBar, _ button: UIButton) -> PressedSpelling {
      PressedSpelling(context: bar.selectionContext?(), index: button.tag, item: button.accessibilityIdentifier)
    }
    var pressed: PressedSpelling?
    let button = KeyboardKeyButton(
      configuration: .plain(),
      primaryAction: UIAction { [weak self] action in
        guard let self, let sender = action.sender as? UIButton else { return }
        let began = pressed
        pressed = nil
        guard !self.isHidden, !self.scrollView.isHidden, !sender.isHidden, sender.isEnabled,
              began == nil || began == current(self, sender) else { return }
        self.onSelect?(sender.tag)
      })
    // 按钮按位置复用；候选在按住期间刷新时，不能把旧手势交给新拼音。
    button.addAction(UIAction { [weak self] action in
      guard let self, let sender = action.sender as? UIButton else { return }
      pressed = current(self, sender)
    }, for: .touchDown)
    button.addAction(UIAction { _ in pressed = nil }, for: [.touchCancel, .touchUpOutside])
    button.animatesPressFeedback = false
    button.pressFeedback = .opacity(0.6)
    button.releaseOutsideTolerance = 12
    button.setContentCompressionResistancePriority(.required, for: .horizontal)
    let minWidth = button.widthAnchor.constraint(greaterThanOrEqualToConstant: buttonMinimumWidth)
    minWidth.priority = .init(999)
    let minHeight = button.heightAnchor.constraint(greaterThanOrEqualToConstant: showsSeparators ? 22 : 32)
    minHeight.priority = showsSeparators ? .defaultHigh : .init(999)
    NSLayoutConstraint.activate([minWidth, minHeight])
    return button
  }
}
