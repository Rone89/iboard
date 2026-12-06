import SwiftUI
import CoreFoundation
import UIKit

@MainActor
final class KeyboardViewController: UIInputViewController, UIGestureRecognizerDelegate, KeyboardViewServiceHostReadyObserver {
  private enum LetterCaseState: Equatable {
    case lowercase, shifted, capsLock
  }

  /// 承载 `skinBackdrop` 的独立裁剪容器：仅裁切背景图负偏移露出的顶部区域，避免对根视图开 `clipsToBounds` 误裁第一排按键放大气泡。
  private let skinBackdropClipContainer = UIView()
  private let skinBackdrop = KeyboardSkinBackgroundView()
  private var skinBackdropTopConstraint: NSLayoutConstraint?
  private var topBandCoordinator: KeyboardTopBandCoordinator?
  private var keyboardRoot: UIStackView?
  private var nineGrid: UIStackView?
  private var nineControls: UIStackView?
  private var nineSidebarWidth: NSLayoutConstraint?
  private var fullSymbolsWidth: NSLayoutConstraint?
  private var bottomLanguageWidth: NSLayoutConstraint?
  private var bottomLanguageButton: UIButton?
  private var appliedLayout: KeyboardGeometry?
  private var appliedEffectiveRowSpacing: CGFloat?
  private var appliedNativeNineRowSpacing: CGFloat?

  private var keyboardHeightConstraint: NSLayoutConstraint?
  /// Seeded from the stored setting because updatePreferredKeyboardHeight() runs long before the
  /// first shared-preferences sync; starting at zero discarded the user's height on every load.
  private var sharedKeyboardHeightAdjustment =
    CGFloat(KeyboardLayoutPreference.heightAdjustment)
  /// 准备引擎选项之前的内存读数。存储属性按声明顺序初始化：前面几个属性（皮肤背景视图、读 App Group 的键盘高度）算进它自己，`keyboard_loaded` 把它记成 `base=`。`session` 到 `viewDidLoad` 才准备，所以与 `session=` 之差除了准备选项（读文档、校验资源），还有其余存储属性和 `loadView` 的开销。
  private let launchMemory = DiagnosticLog.MemorySample.current()
  /// 这里只准备选项、不建会话：会话一建就在 App Group 里持着词库租约和下载代次的锁，控制器创建时键盘还没出现，也可能永远不出现，进程那时被挂起，iOS 以 0xdead10cc 结束扩展（#10634）。会话在 `viewWillAppear` 里建，在 `viewWillDisappear` 里销毁，锁的持有期不超过键盘的可见期。
  ///
  /// 第一次用到时才准备（`viewDidLoad` 一开始），那时 `hasFullAccess` 已经可信：没有完全访问时 App Group 只读，可写的准备第一步就以 EPERM 失败，键盘打不了字（#10945），所以这时选只读的准备。iOS 在用户切换完全访问时结束扩展进程，进程活着时这个值不变。
  ///
  /// 没有完全访问时再实际试写一次共享目录（`MetasequoiaInputSessionBridge.sharedStateIsWritable`），写得进就仍走可写的准备：`hasFullAccess` 只在连上键盘宿主之后才是真值，单元测试的宿主直接创建控制器、从不连上，它恒为 false，而那里的共享目录（取不到 App Group 时是应用自己的 Application Support）是可写的。只看 `hasFullAccess` 时所有用真实控制器的测试都被推到只读路径上。真机没有完全访问时试写被沙盒拒绝，结果与只看 `hasFullAccess` 相同。
  private lazy var session: MetasequoiaInputSessionBridge = {
    self.sessionPrepared = true
    let writable = self.hasFullAccess || MetasequoiaInputSessionBridge.sharedStateIsWritable()
    return MetasequoiaInputSessionBridge(startsSuspended: true, sharedStateWritable: writable)
  }()
  /// `session` 是否已经准备过；控制器在 `viewDidLoad` 之前就释放时 `deinit` 不能为了看一眼去准备它。
  private var sessionPrepared = false
  private var englishCorrectionRejectedPrefix = ""
  private var englishCorrectionRejectedDocument: UUID?
  /// 候选条内容每换一次加一，在途的英文建议回来时拿它判断自己是否已过时。
  private var englishSuggestionStripGeneration: UInt64 = 0
  /// 当前可点的英文建议所属的词和输入框；点击时再次核对，不能拿旧答案替换新词。
  private var englishSuggestionPrefix = ""
  private var englishSuggestionDocument: UUID?
  /// 候选栏当前的英文建议第二行是否为纠错；只有补全时点原文不算拒绝纠错。
  private var englishSuggestionCorrected = false
  /// 候选栏当前展示的是否为空格后的英文下一词预测（点击直接插入词与尾随空格）。
  private var englishSuggestionIsNextWord = false
  /// 当前正在输入的英文词逐键归一化触点偏移缓冲。
  private var englishTouchBuffer = EnglishTouchBuffer()
  /// 分层 Jetsam 主动内存防护控制器（基于 `phys_footprint` 与系统余量节流裁剪）。
  private let memoryPressureManager = MemoryPressureManager()
  /// 引擎选项准备好时的内存读数，`keyboard_loaded` 记成 `session=`：先让 `session` 准备好再读数。会话本身在第一次出现时才建，它的内存算进 `keyboard_shown`。
  private lazy var sessionMemory: DiagnosticLog.MemorySample = {
    _ = self.session
    return DiagnosticLog.MemorySample.current()
  }()
  /// 「全角输入」 for the running keyboard: starts from the shared `character_width`, then the 全角 card switches it.
  private var fullWidthInput = false
  /// The document's `character_width` as last applied, so a reload replaces the card's switch only when that field changed.
  private var appliedCharacterWidth: String?
  /// 「中文标点」 for the running keyboard: starts from the shared `chinese_punctuation`; the 更多 card flips it, and switching back to Chinese restores the document's value, as Windows does on every 中/英 switch.
  private var chinesePunctuation = true
  private var appliedChinesePunctuation = true
  private lazy var snapshotWorker: DictionarySnapshotWorker = {
    let worker = DictionarySnapshotWorker(session: session)
    worker.report = { [weak self] in self?.showDiagnostic($0) }
    worker.applied = { [weak self] in self?.synchronizePersonalDictionary(force: true) }
    return worker
  }()
  private let candidateGlossQueue = DispatchQueue(
    label: "app.msime.ios.candidate-gloss", qos: .utility)
  private let statisticsQueue = DispatchQueue(
    label: "app.msime.ios.typing-statistics", qos: .utility)
  private var candidateGlossEpoch: UInt64 = 0
  private var candidateGlossRequestedGeneration: UInt64?
  /// Whether the request for `candidateGlossRequestedGeneration` covered the whole candidate list. When false it covered only the strip's page, and opening the candidate grid still asks once more for the whole list of the same generation.
  private var candidateGlossRequestedFullList = false
  private let translations = CandidateTranslationStore()
  /// The translation service the shared document picks; `.none` means nothing was chosen or the chosen provider is incomplete, and no words leave the device.
  private var translationRoute: TranslationRoute = .none
  /// Account glosses are tied to the login generation, not just to the provider name. The
  /// keyboard can outlive the account screen, so this identity is refreshed asynchronously.
  private var translationAccountScope: String?
  private var translationAccountIdentityTask: Task<Void, Never>?
  private var translationRouteGeneration = 0
  private lazy var onlineCandidates: OnlineCandidateProvider = {
    let provider = OnlineCandidateProvider(session: session)
    provider.onApplied = { [weak self] in self?.render($0) }
    return provider
  }()
  /// 云候选和候选栏 AI 都关闭时，按键路径不需要为每个字符序列化一次在线查询。
  private var onlineCandidatesEnabled = false
  private var servicePanel: UIViewController?
  private var replyPanel: UIHostingController<ReplyKeyboardView>?
  private weak var compositionContainer: CandidateCanvasHostView?
  private let replyModel = ReplyKeyboardModel()
  private var personalDictionaryTimer: Timer?
  private let idleMaintenance = IdleMaintenancePoll()
  /// 键盘持着 App Group 里的锁（会话的词库租约与代次锁、快照工作者的 `worker.lock`）期间开着的 expiring activity：宿主被结束时扩展收不到任何回调、几十毫秒后就被挂起，只有它能让系统先通知、等放完锁再挂起（#10910）。`viewWillAppear` 建会话之前开，收起时会话放掉之后关。
  private let appGroupLockActivity = AppGroupLockActivity(reason: "MSIME keyboard releases App Group locks before suspension")
  /// 「我的词条」在键盘里变了之后让词库同步记下来（`local_change`），见 `KeyboardDictionarySync`。
  private let dictionarySync = KeyboardDictionarySync()
  private var lastKeyTouchTime: TimeInterval = -.infinity
  /// 最近一次 26 键普通点按提交字母的时间戳（单调时钟），用于识别快打节律并提高 26 键滑行起滑门槛防误触。
  private var lastLetterTapTime: TimeInterval = -.infinity
  private var synchronizingPersonalDictionary = false
  private let preeditButton = PreeditButton()
  private var appliedPreeditMenuKey: String?
  private lazy var candidateStripExpandSwipe: CandidateStripVerticalSwipeRecognizer = {
    let recognizer = CandidateStripVerticalSwipeRecognizer(
      target: self, action: #selector(handleCandidateStripVerticalSwipe(_:)))
    recognizer.interactiveDownward = true
    recognizer.delegate = self
    recognizer.allowsDownward = { [weak self] in
      guard let self else { return false }
      return self.candidatePanel == nil && !self.expandCandidatesButton.isHidden
    }
    recognizer.allowsUpward = { [weak self] in
      guard let self else { return false }
      return self.candidatePanel != nil && !self.expandCandidatesButton.isHidden
    }
    return recognizer
  }()
  private let exitLocalModeButton = UIButton()
  /// 漢 on the candidate row: the touch counterpart of a Korean keyboard's Hanja key. Shown only while a Korean syllable composes; it lists the syllable's Hanja on the strip and closes the list again.
  private let hanjaButton = UIButton()
  private var localModeTrigger: String?
  private var standardRowHeights: [(UIView, NSLayoutConstraint)] = []
  private let candidateScrollView = CandidateScrollView()
  /// 九键展开候选面板时显示在顶部候选栏里的横向「选拼音」条。
  private let nineKeyStripSpellingBar = NineKeyStripSpellingBar()
  /// iOS 原生九键组字时显示在候选词上方的横向候选拼音条（带细竖分隔线，仅组字态动态撑高展开）。
  private let nativeNineKeyTopSpellingBar = NineKeyStripSpellingBar(
    accessibilityIdentifier: "iosNativeNineKeyTopSpellingBar",
    itemIdentifierPrefix: "nativeNineKeySpelling_",
    showsSeparators: true)
  /// 原生九键上方候选拼音条与下方候选词条之间的细分隔线（居中置于两行 6pt 行距中线）。
  private let nativeNineKeyTopSpellingDivider = UIView()
  private var nativeNineKeyTopSpellingHeightConstraint: NSLayoutConstraint?
  private var nativeNineKeyTopSpellingContentGapConstraint: NSLayoutConstraint?
  private var nativeNineKeyTopSpellingCompositionGapConstraint: NSLayoutConstraint?
  private var nativeNineKeyTopSpellingDividerCenterConstraint: NSLayoutConstraint?
  private let diagnosticLabel = UILabel()
  private let expandCandidatesButton = UIButton()
  /// 上屏后联想时展开箭头左边的关闭键 ×（#10078 在 Android 定下的三种样式之一），显示与否看 `NextWordPredictionButtons`；点它送取消，不往文档写任何字符。
  private let closePredictionButton = UIButton()
  /// 候选词块与展开箭头之间那条 1×22 的细线。
  private let expandDivider = UIView()
  private let candidateStrip = CandidateStripRow()
  private var candidateStack: UIStackView { candidateStrip.stack }
  /// 独立浮于候选词下层的选中框（对齐 Y 键盘 `marker`，支持形变平滑伸缩且连打保留动量，及其余样式联动入退场）。
  private let candidateSelectionPill = CandidateSelectionPillView()
  private var activeCandidateSelectionIndex: Int?
  private var activeCandidateSelectionConverting = false
  private var pendingPreviousStripSnapshot: CandidateStripSnapshot?
  private var pendingLateCandidateRefresh = false
  private let candidateTransitionAnimator = CandidateStripTransitionAnimator()
  private let topStripModeTransitionController = TopStripModeTransitionController()
  private var candidateTransitionStyle = CandidateTransitionPreference.style
  private var candidateSelectionConfig = CandidateSelectionPreference.current
  private var spellingSelectionConfig = SpellingSelectionPreference.current
  private var effectiveSpellingSelectionConfig: CandidateSelectionConfiguration {
    spellingSelectionConfig.resolvedConfiguration(fallback: candidateSelectionConfig)
  }
  private let candidateEmptySpacer = UIView()
  private struct CandidateButtonInputs: Equatable {
    let candidate: String
    let hint: String
    let hintSpoken: String?
    let reading: String?
    let glosses: [String]
    let pronunciation: String?
    let markers: [CandidateMarker]
    let number: Int
    let selected: Bool
    let converting: Bool
    let aiPlaceholder: Bool
    let source: Int
    let confidentCorrection: Bool
    let styleRevision: UInt64
  }
  private var candidateButtonInputs: [CandidateButtonInputs?] = []
  private var candidateButtonStyleRevision: UInt64 = 0
  /// 输入方式：始终在工具栏里，在键区打开方案选择。
  private let schemeButton = KeyboardToolbarButton(icon: .toolbarScheme, accessibilityLabel: "选择输入方案")
  private let shortcutBar = UIStackView()
  private let shortcutSpacer = UIView()
  private var candidateContent: UIStackView?
  /// 工具栏的语音按钮。iOS 的语音入口是长按空格和功能菜单的「语音输入」，工具栏不放语音按钮；按钮仍排在栏里但保持隐藏，与下面的高情商回复一样，按标识符查找它的地方不会找到别的控件。
  private let scriptShortcut = UIButton()
  /// 高情商回复已移进功能菜单；按钮仍排在栏里但保持隐藏，按标识符查找它的地方不会找到别的控件。
  private let replyShortcut = UIButton()
  private let emojiShortcut = KeyboardToolbarButton(icon: .toolbarEmoji, accessibilityLabel: "表情")
  /// 常用语：与 Android 一样始终在工具栏里，因为 `touch_toolbar` 没有它的开关。
  private let phrasesShortcut = KeyboardToolbarButton(icon: .toolbarPhrase, accessibilityLabel: "常用语")
  private let skinShortcut = KeyboardToolbarButton(icon: .toolbarSkin, accessibilityLabel: "切换皮肤")
  /// 「工具栏按钮」（`touch_toolbar`）里的可选按钮，用户没有固定时隐藏；每一个在功能菜单里也有。
  private let clipboardShortcut = KeyboardToolbarButton(icon: .toolbarClipboard, accessibilityLabel: "剪贴板历史")
  private let aiShortcut = UIButton()
  private let characterSetShortcut = UIButton()
  private let fullwidthShortcut = UIButton()
  private let punctuationShortcut = UIButton()
  private let languageShortcut = UIButton()
  private let quickPasteShortcut = QuickPasteToolbarButton()
  /// 进程级缓存当前剪贴板 `changeCount` 与已解析预览，跨应用重建控制器时免除重复 `UIPasteboard` XPC。
  private static var cachedQuickPasteChangeCount: Int?
  private static var cachedQuickPastePreview: QuickPastePreview?
  private let undoDeleteShortcut = UndoDeleteToolbarButton()
  private var undoDeleteRecord: BackspaceUndoRecord?
  /// 滑行过程中的只读实时预览数据：直接渲染到正式候选栏词块上，抬手后同帧平滑交接给会话候选，不再另盖独立预览条。
  private var activeGlideLivePreview: MetasequoiaGlidePreview?
  private var glideLivePreviewCoalescer = GlideLivePreviewCoalescer()
  private var glideLivePreviewCanQuerySession = false
  private var glideEngineReleasePending = false
  private var glideUndoTracker = GlideUndoTracker()
  private var glideOriginTracker = GlideCompositionOriginTracker()
  private var glideInflectionTracker = GlideInflectionTracker()
  private struct ChineseCommitUndoRecord {
    let committedText: String
    let engineCommittedText: String
    let rawKeys: String
    let document: UUID?
    let timestamp: Date
  }
  private var chineseCommitUndo: ChineseCommitUndoRecord?
  /// 记录最近一次中文完整上屏，紧接着按退格回删时调用引擎 `undoLastLearning` 撤销误学的新造词与词频。
  private var commitLearningUndo = CommitLearningUndoTracker()
  private var activeChineseRawKeys = ""
  /// 引擎基于真实候选与联想词算出的 26 键下一键概率（范围 `0...1`），用于动态热区与静态先验融合。
  private var activeEngineNextKeyWeights: [Float]?
  /// 记录九键最近一笔滑行落地后的编辑态，供单按 ⌫ 经引擎 `segmentBackspace()` 原子逐笔撤销（兼容多笔词网格跨笔回溯）。
  private var nineKeyLastGlideUndo: NineKeyGlideUndoRecord?
  /// 本次九键滑行调试录制序号，供紧随的选词、换拼音或删除撤回写入对应结局。
  private var activeNineKeyTraceStrokeId: UInt64?
  private var englishTypingAssist = EnglishTypingAssistTracker()
  private let systemLexicon = SystemLexiconStore.shared
  private var visibleLexiconOverrides: [Int: String] = [:]
  private var clipboardPanel: KeyboardClipboardView?
  private var textEditPanel: KeyboardTextEditPanelView?
  private var cursorVerticalStepper = SpaceCursorVerticalStepper()
  /// 当前正在候选栏展示的中文选区同音重选目标；用户点选候选项后直接替换选区并清空。
  private var reconversionTarget: (original: String, document: UUID?)?
  private var reconversionGeneration: UInt64 = 0
  private var skinPicker: KeyboardSkinPickerView?
  private var schemePicker: KeyboardSchemePickerView?
  private var phrasesPanel: KeyboardPhrasesView?
  /// 正在进行的常用语读取；其间打开或关闭面板会清掉它，回来时令牌已经变了的读取结果直接丢弃。
  private var phrasesRequest: UUID?
  /// 顶栏下方键区里的面板（`installPanel`）：功能菜单、表情、常用语、剪贴板、皮肤、方案或候选网格。面板打开期间各排按键隐藏。
  private var keyAreaPanel: UIView?
  /// 长按候选打开的释义卡片（#10915）和它对应的候选。从候选条打开时它就是 `keyAreaPanel`；从展开网格打开时叠在网格上面，关掉卡片回到网格。
  private var glossCard: CandidateGlossCardView?
  private var glossCardTarget: CandidateGlossCardTarget?
  /// 卡片开着时盖在顶栏上的透明按钮：点卡片外的候选栏关掉卡片，不选词。
  private var glossCardDismissArea: UIButton?
  /// 卡片打开时的输入框；换了输入框就关卡片。
  private var glossCardDocument: UUID?
  private let moreShortcut = KeyboardBrandMarkButton()
  private var morePicker: KeyboardMorePickerView?
  /// 输入方式或功能面板打开时是不是横屏；转屏后行数变了就关掉它（`closePickerBuiltForOtherOrientation`）。
  private var pickerLandscape = false
  /// 键盘调整：盖住整块键盘的遮罩和它的预览，只在打开期间存在。
  private var adjustOverlay: KeyboardAdjustOverlay?
  private var adjustSession: KeyboardAdjustSession?
  /// 打开键盘调整时所在输入框的 `documentIdentifier`。`textDidChange` 拿它判断换了输入框，不依赖之前打过字（`asynchronousInputDocument` 只在异步投递字母时才记下）。
  private var adjustDocument: UUID?
  /// 整块键盘的底部抬高、宽度和水平位置（`KeyboardPlacement`），本机设置，键盘出现时从 App Group 读；遮罩打开期间是预览值。
  private var keyboardPlacement = KeyboardLayoutPreference.placement
  /// 隐私模式，在键盘出现时和点它的磁贴时读取，按键时不读 App Group。
  private var incognito = false
  /// 当前输入框下各类记录是否允许（`KeyboardPrivacyGate`）：隐私模式或凭据输入框里统计、剪贴板历史、云剪贴板和诊断日志一律不记。
  private var privacyGate: KeyboardPrivacyGate {
    KeyboardPrivacyGate(incognito: incognito, credentialField: isCredentialField)
  }
  /// 「长按空格语音输入」（`KeyboardLayoutPreference.spaceVoice`）的开关，每次键盘出现时读一次。
  private var spaceVoiceEnabled = false
  /// 「滑动输入符号」（`KeyboardLayoutPreference.swipeSymbols`）的开关，每次键盘出现时读一次，再交给每个字母键。
  private var swipeSymbolsEnabled = true
  private var swipeSymbolsDirection: KeyboardLayoutPreference.SwipeDirection = .up
  /// 「显示字母键角标」（`KeyboardLayoutPreference.letterCornerHints`），每次键盘出现时读一次。只管画不画，按键上的 `cornerHint` 照旧赋值，长按和滑动不受它影响。
  private var letterCornerHintsEnabled = true
  /// 上次配置诊断日志时闸门是否挡着它，`textDidChange` 据此判断要不要重新配置。
  private var diagnosticLogSuppressed = false
  /// 存储的单手模式，在键盘出现时读取，由它的磁贴和侧栏修改。
  private var oneHandedMode: KeyboardOneHandedMode = .off
  /// 本机的工具栏设置（`TouchToolbarLocalPreference`），与 Android 的 `applyLocalSettings` 一样在键盘出现时读取：常用语和输入方式按钮，以及显示方式「隐藏」。
  private var toolbarPhrases = true
  private var toolbarScheme = true
  private var toolbarLanguage = false
  private var toolbarHidden = false
  /// 工具栏上除品牌键和收起键之外还有没有显示的按钮，由 `updateShortcutButtons` 算出；一个都没有时空闲工具栏内容按显示方式「隐藏」处理（`toolbarRowHidden`）。
  private var toolbarHasTools = true
  /// 按键行当前按哪种单手模式布局（`applyOneHanded`）；第一次布局之前为 nil。
  private var appliedOneHanded: KeyboardOneHandedMode?
  /// 上一次 `applyOneHanded` 排出的样子：模式之外还有 iPad 单手的块宽和侧边数字键盘的宽度，任何一项变了才重排。
  private var appliedOneHandArrangement: OneHandArrangement?
  /// 顶栏下面的那一行：各排按键组成的列，单手模式下还有它旁边的侧栏；iPad 单手时还有空出来那一侧的空白和侧边数字键盘。
  private let oneHandRow = UIStackView()
  /// 所有按键行，依次叠在顶栏下方。
  private let keyColumn = UIStackView()
  /// 承载 `keyColumn` 的普通视图容器（拥有真实 `CALayer`），确保布局切换时的透明度与缩放动画正常渲染。
  private let keyColumnContainer = UIView()
  private let oneHandGutter = KeyboardOneHandGutterView()
  /// 手机单手时侧栏占整行的 15%。
  private var oneHandGutterWidth: NSLayoutConstraint?
  /// iPad 单手时侧栏和按键列的宽度是常量（手机大小的一块，`KeyboardOneHandLayout.blockWidth`），空出来的宽度交给 `oneHandSideSpacer`。
  private var oneHandGutterTabletWidth: NSLayoutConstraint?
  private var keyColumnTabletWidth: NSLayoutConstraint?
  /// iPad 单手时空出来的那一侧：一块不接触摸、也不把触摸交给任何键的空白（普通 `UIView`，不是 stack view，`KeyAreaStackView` 不会为它找键），吃掉块和侧边数字键盘之外的宽度。
  private let oneHandSideSpacer = UIView()
  /// iPad 单手时贴在空出来那一侧屏幕边上的侧边数字键盘（共享偏好 `touch_one_handed_side_panel` 选了 `number_pad`，主键区画九键一族的字母层时显示）。它是行里的一个容器，里面的 `oneHandSidePadStack` 从顶上排下来：三行数字与九宫格逐行同高，`. 0 ⌫` 一行与底行同高。
  private let oneHandSidePad = UIView()
  private let oneHandSidePadStack = UIStackView()
  private let oneHandSidePadGrid = UIStackView()
  private var oneHandSidePadRows: [UIStackView] = []
  private var oneHandSidePadWidth: NSLayoutConstraint?
  /// 侧边数字键盘三行与九宫格同高、最后一行与底行同高；只在它显示时生效，九宫格隐藏时不跟着压成零高。
  private var oneHandSidePadHeights: [NSLayoutConstraint] = []
  /// 共享偏好 `touch_one_handed_side_panel`，键盘出现和读到新文档时更新。
  private var oneHandedSidePanel: TouchOneHandedSidePanel = .off
  /// 长按空格键时在键区打开的语音面板。
  private var voicePanel: KeyboardVoicePanelView?
  /// 正在进行的按住说话，录音和识别在后台的主 App 里（`KeyboardVoiceDictation`）。
  private var voiceDictation: KeyboardVoiceDictation?
  /// 听写开始时的输入位置；结果回来时位置变了就不直接上屏。
  private var voiceDictationContext: KeyboardDocumentContext?
  /// 听写开始时读到的语音标点（`voice_input.punctuation_mode`，#10595），与 Android 一样在开始聆听时取值，最终结果上屏前按它处理一次。
  private var voiceDictationPunctuation = VoicePunctuation.auto
  /// 按住空格开始听写时手指的纵坐标，用来判断上滑取消；松手后或读屏开始的听写为 nil。
  private var voiceHoldOriginY: CGFloat?
  /// 手写区：铺满键盘宽度的书写卡片，与 Android 的 rebuildHandwritingRows、HarmonyOS 的 handwritingPad 一致；⌫ 与「重写」在底行（`handwritingRewriteButton`、`handwritingDeleteButton`）。
  /// 手写面板延迟到首次切入手写方案时才构造，避免 26 键/九键冷启动触发 ML Kit 容器配置与画布建树。
  private var handwritingView: HandwritingInputView?
  private var isHandwritingVisible: Bool { handwritingView?.isHidden == false }
  private var hasHandwritingInk: Bool { isHandwritingVisible && (handwritingView?.hasInk == true) }
  private var handwritingResults: [String] = []
  private var handwritingActionHeight: NSLayoutConstraint?
  private var candidatePanel: KeyboardCandidatePanelView?
  /// 展开候选面板实景快收、交互下拉阻尼与九键侧栏浮现控制器。
  private let candidatePanelTransitionController = CandidatePanelTransitionController()
  /// 主键盘布局切换退场/入场动画器（防止九键与 26 键等切换时字符漂移与叠影）。
  private let layoutTransitionAnimator = KeyboardLayoutTransitionAnimator()
  private var lastLayoutVisualMode: KeyboardLayoutVisualMode?
  private var shouldAnimateCandidatePanel: Bool {
    view.window != nil
  }

  /// 候选面板展开/收起与键区退场统一动画：正常动效对齐 Y 键盘 `0.36s` 弹簧（`damping: 0.9, velocity: 0`），减少动态效果时仅做 `0.16s` 透明度渐变。
  private func animateCandidatePanelTransition(
    animations: @escaping () -> Void,
    completion: ((Bool) -> Void)? = nil
  ) {
    if UIAccessibility.isReduceMotionEnabled {
      UIView.animate(
        withDuration: KeyboardCandidatePanelView.reduceMotionFadeDuration,
        delay: 0,
        options: [.allowUserInteraction, .beginFromCurrentState],
        animations: animations,
        completion: completion
      )
    } else {
      UIView.animate(
        withDuration: KeyboardCandidatePanelView.transitionSpringDuration,
        delay: 0,
        usingSpringWithDamping: KeyboardCandidatePanelView.transitionSpringDamping,
        initialSpringVelocity: KeyboardCandidatePanelView.transitionSpringVelocity,
        options: [.allowUserInteraction, .beginFromCurrentState],
        animations: animations,
        completion: completion
      )
    }
  }
  /// 面板正在显示的那一代候选（已剔除候选栏上保留的可见词项），选择和长按菜单按它里面的全局序号定位。
  private var candidatePanelSnapshot: CandidatePanelSnapshot?
  /// 与 `candidatePanelSnapshot` 对应的完整未过滤快照，供判断「是不是只有 AI 行变了」（#6888）。
  private var candidatePanelFullSnapshot: CandidatePanelSnapshot?
  /// 打开候选面板时保留在候选栏上的词条下标；nil 表示面板关闭、候选栏完整分页可横滑。
  private var expandedStripKeptOffsets: Set<Int>?
  /// 面板里刚选了候选、这次选择的快照正在画：普通网格这时换代也不收起，而是换上新的一代，由 `selectPanelCandidate` 画完后决定面板留不留（#9193）。
  private var candidatePanelFollowsSelection = false
  /// 全拼九键展开面板的左右两栏；不为 nil 时面板是三栏布局，换代时不关而是重建。
  private var nineKeyPanelColumns: KeyboardNineKeyPanelColumns?
  /// 九键面板左栏正显示笔画键。只是面板自己的状态，收起面板就回到拼音。
  private var nineKeyPanelStrokeMode = false
  private var emojiPicker: KeyboardEmojiPickerView?
  private var symbolPanel: KeyboardSymbolPanelView?
  private var nineKeyHoldPopup: UIView?
  private weak var nineKeyHoldCallout: KeyActionCalloutView?
  private weak var nineKeyHoldTriggerKey: UIView?
  private var keyHoldCommitAction: ((String) -> Void)?
  private struct NineKeyGridKey {
    let button: UIButton
    let digit: Int
    let letters: String?
    let numberHint: UILabel?
  }
  private var nineKeyGridKeys: [NineKeyGridKey] = []
  /// 「九键滑动输入数字」（共享偏好 `touch_nine_key_swipe_digits`，#10229），键盘出现时从共享文档同步；九宫格的键每次判定时经 `activeNineKeySwipeDigits` 读它。
  private var nineKeySwipeDigits = NineKeySwipeDigits.mirrored
  /// 26 键双拼画不画键位提示（共享偏好 `touch_shuangpin_key_hints`），键盘出现时从共享文档同步，绘制键面时不再读 App Group。
  private var shuangpinKeyHintsEnabled = KeyboardLayoutPreference.shuangpinKeyHints

  private enum MoreToolsPage { case root, localInput }
  private var moreToolsPage: MoreToolsPage = .root
  private let dismissShortcut = KeyboardToolbarButton(icon: .collapse, accessibilityLabel: "收起键盘")
  /// 每个字母键及其两个提示：`hint` 是沿底边显示的双拼韵母，`corner` 是下滑时输入的符号（`LetterHintTable`），画在右上角。
  private var letterButtons: [(button: UIButton, lowercase: String, hint: UILabel, corner: UILabel)] = []
  /// 滑行输入（`KeyboardLayoutPreference.glideTyping`）的开关，每次键盘出现时读一次，按键时不再读 App Group。
  private var glideTypingEnabled = false
  private var bilingualGlideEnabled = false
  private let glideGesture = GlideTypingGestureRecognizer()
  private let glideTrail = GlideTrailView()
  private var glideActive = false
  private var cursorSwipeEnabled = false
  private var cursorSwipeActive = false
  private var cursorSwipeHadMultipleTouches = false
  private var cursorSwipeDocument: UUID?
  private var touchTargetTolerance: TouchTargetTolerance = .standard
  private var adaptiveTouchOffsetEnabled = true
  private var spaceCursorSensitivity: Double = 1.0
  private var boardSwipeDismissEnabled = true
  private var boardSwipeDismissTriggered = false
  private var spaceSwipeCandidateEnabled = true
  private var spaceCandidateSwipe = SpaceCandidateSwipeStepper(
    baseStepDistance: SpaceCandidateSwipePolicy.candidateStepDistance,
    minimumStepDistance: 16,
    maximumStepDistance: 36
  )
  private weak var spaceCandidateSwipeButton: UIButton?
  /// 用户通过左右滑动空格主动高亮的候选下标（松手保持高亮，轻点空格上屏；候选列表刷新时清零）。
  private var spaceHighlightedCandidateIndex: Int?
  private var nineKeySpellingSwipe = SpaceCandidateSwipeStepper(
    baseStepDistance: SpaceCandidateSwipePolicy.spellingStepDistance,
    minimumStepDistance: 14,
    maximumStepDistance: 32
  )
  private weak var activeSpellingSwipeButton: UIButton?
  /// 个人触点偏移在线学习器；默认使用 App Group 共享单例，测试可注入隔离实例。
  var touchOffsetTrainer: TouchOffsetTrainer = .shared
  /// 26 键动态热区撤回反馈跟踪器：用户按 ⌫ 并重按原键时自动衰减该键对的改判幅度，并持久化到 App Group。
  private var dynamicHitboxRevertTracker = DynamicHitboxRevertTracker(defaults: InputSchemePreference.appGroupDefaults)
  /// 当前真实握姿（全宽竖屏 / 横屏 / 左单手 / 右单手），供点按偏心学习与滑行校准独立分桶。
  private var currentTouchPosture: KeyboardPosture {
    let effective = KeyboardOneHandLayout.effective(
      oneHandedMode, formFactor: formFactor, split: splitKeyboardShown)
    return KeyboardPosture.resolve(landscape: isLandscape, oneHanded: effective)
  }
  private lazy var keyboardCursorPan: UIPanGestureRecognizer = {
    let pan = UIPanGestureRecognizer(target: self, action: #selector(handleKeyboardCursorPan(_:)))
    pan.name = "keyboardCursorPan"
    pan.maximumNumberOfTouches = 1
    pan.cancelsTouchesInView = true
    pan.delaysTouchesBegan = false
    pan.delaysTouchesEnded = false
    pan.delegate = self
    return pan
  }()
  private lazy var boardSwipeDismissPan: UIPanGestureRecognizer = {
    let pan = UIPanGestureRecognizer(target: self, action: #selector(handleBoardSwipeDismissPan(_:)))
    pan.name = "boardSwipeDismissPan"
    pan.maximumNumberOfTouches = 1
    pan.cancelsTouchesInView = true
    pan.delaysTouchesBegan = false
    pan.delaysTouchesEnded = false
    pan.delegate = self
    return pan
  }()
  /// a..z 二十六个字母键，按字母顺序；滑行请求里的键中心按这个顺序给出。
  private var glideLetterKeys: [UIButton] = []
  /// 第二排 L 右边的 `;` 键，微软双拼和粤语双拼显示（`ChineseInputScheme.showsSemicolonFinalKey`）。名字沿用最早只给微软双拼时的叫法，测试按 `microsoftFinalKey` 这个无障碍 id 找它。
  private var microsoftFinalKey: UIButton?
  /// Comma and full stop at the end of the third letter row; shown only on the tablet keyboard.
  private var letterRowPunctuationKeys: [UIButton] = []
  /// 键盘的设备形态：键盘高度、上下内边距、顶栏下的间隔、按键高度和排数，以及面板和候选栏都按它。
  private var formFactor: KeyboardFormFactor { .resolve(traitCollection) }
  /// 测试注入的屏幕尺寸（不依赖真机/模拟器型号），未设时优先读取窗口所在屏幕，其次 `UIScreen.main`。
  var screenSizeOverride: CGSize? {
    didSet {
      if isViewLoaded { updatePreferredKeyboardHeight() }
    }
  }
  private var resolvedScreenSize: CGSize? {
    screenSizeOverride ?? view.window?.windowScene?.screen.bounds.size ?? UIScreen.main.bounds.size
  }
  private var isLargeScreen: Bool {
    KeyboardFormFactor.isLargeScreen(idiom: traitCollection.userInterfaceIdiom, screenSize: resolvedScreenSize)
  }
  /// 键面按哪种形态画：iPad 全宽键盘单手时按键缩到手机大小，键面用手机的（没有 Tab 和 iPad 底行，字母字号、中间一排缩进和底行样式都按手机；「数字行与 Tab 键」的数字行照画，见 `updateKeyboardLayout`），键盘高度和内边距仍按 `formFactor`，单手开关不改键盘外框的高度。
  private var keyFaceFormFactor: KeyboardFormFactor {
    formFactor == .tablet && (appliedOneHanded ?? .off) != .off ? .phone : formFactor
  }
  private var letterRowViews: [UIView] = []
  private var symbolExtraRowView: UIStackView?
  private var symbolExtraRowKeys: [UIButton] = []
  /// iPad 字母上方的数字行及 Q 前的 Tab 键，见 `KeyboardLayoutPreference.tabletFullKeys`。
  private var numberRowView: UIStackView?
  private var tabKey: UIButton?
  /// 横屏分离式键盘每一排中间的中缝（见 `KeyboardSplitLayout`）。不分离时隐藏，stack view 不给它宽度也不给它两侧的键距；分离时它是一块普通视图，落在上面的触摸由它接住后丢掉，不会被 `KeyAreaStackView` 当成键距交给旁边的键。
  private var splitGaps: [UIView] = []
  private var splitGapWidths: [NSLayoutConstraint] = []
  /// 第三排字母的中缝只给一种键面用：iPad 键面这一排末尾有 ，。，九个字符键从 b 后面分（zxcvb | nm，。）；手机键面 ，。 隐藏，七个字母从 v 后面分（zxcv | bnm）。两段中缝都插好，按键面只显示其中一段。
  private var tabletOnlySplitGap: UIView?
  private var phoneOnlySplitGap: UIView?
  /// 分离时右半最里面的第二个空格键，和 `spaceButton` 做同样的事。
  private weak var splitSpaceButton: UIButton?
  /// 上一次 `updateKeyboardLayout` 画的是不是分离式键盘；旋转或改设置后与 `wantsSplitKeyboard` 不同就重新布局。
  private var splitKeyboardShown = false
  /// 共用的每排十键符号行：大千注音的 #+= 页。大千的 123 与别的键面一样打开数字九宫格，从它左列的 #+= 进这一页，底行的切换键印 123、回到数字九宫格（`toggleLayout`）；其他键面的 #+= 是设计稿的符号层（`drawsSymbolLayer`）。按键经 `handleSymbol` 的注音分支原样写出，不当作注音键。
  private var symbolRowViews: [UIView] = []
  /// 设计稿 123 / #+= 层的三排按键（`SymbolLayerLayout`）；底行是为该层排好的功能行。
  private var symbolLayerRowViews: [UIStackView] = []
  /// 这几排里的字符键，依次为十、十、五（Lokey 样式为六）个，键面跟随屏幕上显示的层。
  private var symbolLayerKeys: [[UIButton]] = []
  /// 123 / #+= 层第三排的第 6 个标点键（仅 Lokey 样式显示，如中文 123 的半角 `.`）。
  private weak var symbolLayerExtraPunctuationKey: UIButton?
  /// 123 / #+= 层第三排右端的删除键。
  private weak var symbolLayerDeleteKey: UIButton?
  /// 123 / #+= 层第三排两端按标准比例（`1.4x`）计算的宽度约束。
  private var symbolLayerStandardEdgeConstraints: [NSLayoutConstraint] = []
  /// 123 / #+= 层第三排两端按 Lokey 几何（`max(keyW * 1.348, 42)`）计算的宽度约束。
  private var symbolLayerLokeyEdgeConstraints: [NSLayoutConstraint] = []
  /// Lokey 样式对称底行的像素级宽度约束（`123`/`🌐`/`☺`/`换行`），随 `keysWidth` 实时更新。
  private var lokeyActionWidthConstraints: [(slot: TouchBottomRowLayout.Slot, constraint: NSLayoutConstraint)] = []
  /// 上一次应用到键帽上的有效圆角（区分 Lokey 7pt 与默认 Liquid Glass 9pt）。
  private var appliedKeyCornerRadius: CGFloat?
  /// 上一次应用到按键行的有效水平键距，用于在 Lokey `6.25pt` 与标准 `6.0pt` 切换时立即刷新。
  private var appliedEffectiveKeySpacing: CGFloat?
  /// 上一次刷新 `123` / `#+=` 符号层时是否处于 Lokey 样式，便于动态切换时立即重算 `22pt / 13.8pt` 字号。
  private var appliedSymbolLayerLokeyFont: Bool?
  private struct ReturnFontState: Equatable {
    let lokey: Bool
    let accented: Bool
    let confirms: Bool
  }
  /// 上一次应用到回车文字键的字号/字重状态，避免标题未变时漏切 Lokey `16.5pt` regular/medium。
  private var appliedReturnFontState: ReturnFontState?
  /// Lokey 触控热区路由器：顶排防吞点直通 `Q–P` 与组字态/空闲态边缘防误触重映射。
  private let lokeyTouchRouter = LokeyTouchHitRouter()
  /// 123 层上是 `#+=`，#+= 层上是 `123`。
  private var symbolLayerToggle: UIButton?
  /// 123 层的表情键，在底行里紧挨回到字母的那个键。
  private var layerEmojiButton: UIButton!
  /// 九键外框底行的 0，位于空格键和回车之间。
  private var nineKeyZeroButton: UIButton!
  /// 九键外框右列的中间键：拼音网格上是分词，其数字层上是句点，笔画键旁边是重输。
  private var nineKeyMiddleButton: UIButton?
  /// 拼音网格 1 键放进候选条的常用标点；为空时候选条画 Engine 的候选。下一次 `render` 换回 Engine 的候选。
  private var nineKeyQuickSymbols: [String] = []
  /// 九键 1 键常用标点当前高亮下标：默认指向第 0 项，点「选拼音」循环步进，按「空格」确认上屏。
  private var nineKeyQuickSymbolIndex: Int = 0
  /// 候选条上正显示的邮箱后缀（`EmailSuffixPolicy`）；为空时候选条画别的内容。每次 `updateCandidateStrip` 都按光标前的文字重新决定，不另外保存读到的上文。
  private var visibleEmailSuffixes: [String] = []
  /// 自己改了文档之后，下一轮主线程上已排好一次邮箱后缀的重新匹配。
  private var emailSuffixRefreshScheduled = false
  /// The four Dachen rows, shown instead of the letter rows while the Zhuyin scheme is active.
  private var zhuyinRowViews: [UIView] = []
  /// 全拼 14 键的三排键（`FourteenKeyLayout`），中文模式下代替三排字母。
  private var fourteenKeyRowViews: [UIView] = []
  /// 18 键的三排键（`EighteenKeyLayout`），与 14 键一样代替三排字母；三排从同一左右边界铺开，第二排六个键平分整行。
  private var eighteenKeyRowViews: [UIView] = []
  /// 14 键和 18 键的各键和它代表的那一组字母，长按和横滑时据此找出这一键的字母。
  private var letterGridButtons: [(button: UIButton, key: FourteenKeyLayout.Key)] = []
  /// 第三排两端分词键和 ⌫ 的宽度：手机上是 26 键 ⇧ 和 ⌫ 的 44pt，iPad 上是 26 键 ⇧ 占一排的比例（`applyTabletLetterKeys` 切换）。
  private var fourteenKeyEdgeWidths: [(phone: NSLayoutConstraint, tablet: NSLayoutConstraint)] = []
  /// 14 键和 18 键第三排最左的键：组字时是「分词」，送 `'`；空闲时是「符」，打开符号面板，与九键的 1 键相同。
  private var letterGridSeparatorButtons: [UIButton] = []
  /// 14 键的拼音选择条：挂在读音行右侧，横向滚动，不盖住候选行。九键的拼音条仍在网格左侧的侧栏里。
  private let readingSpellingScrollView = EdgeFadingScrollView(axis: .horizontal, preset: .compactSyllable)
  private let readingSpellingStack = UIStackView()
  private var readingSpellingButtons: [UIButton] = []
  /// 拼音选择条显示时给它留的最小宽度，读音再长也不会把它挤没；隐藏时停用，读音照旧占满这一行。
  private var readingSpellingMinimumWidth: NSLayoutConstraint?
  // Symbol keys show the punctuation they actually emit in Chinese mode.
  private var symbolKeyFaces: [(key: UIButton, ascii: String, chinese: String)] = []
  /// 符号页第三排的 `=` 键：藏文方案下换成威利叠写用的 `+`（见 `symbolRowKey`）。
  private weak var tibetanPlusKey: UIButton?
  private var layoutToggleButton: UIButton?
  private weak var shiftButton: UIButton?
  private weak var enterButton: UIButton?
  /// iPad 键盘专有的键（`TabletLetterLayout`）：第一排字母末尾的 ⌫、第二排末尾的回车，以及 ，。 之后的第二个 ⇧，同时隐藏手机第三排的 ⌫。在手机上这些键都留在各自的行里，处于隐藏状态。
  private weak var tabletDeleteKey: UIButton?
  private weak var tabletReturnKey: UIButton?
  private weak var rightShiftButton: UIButton?
  private weak var letterDeleteKey: UIButton?
  /// 手机 26 键第三排（⇧ Z–M ⌫）最后一个字母键与右端 ⌫ 宽度约束，随 `keysWidth` 实时计算并保持 `Z..M` 等宽对齐。
  private weak var phoneThirdRowLastLetter: UIButton?
  private var phoneDeleteWidth: NSLayoutConstraint?
  /// 左侧 ⇧ 的宽度：手机上随 `phoneThirdRowEdgeLayout` 自适应计算，iPad 上按设计稿为 1.4 个键宽。
  private var phoneShiftWidth: NSLayoutConstraint?
  private var tabletShiftWidth: NSLayoutConstraint?
  private weak var spaceButton: UIButton?
  private var cursorMovement = SpaceCursorMovement()
  private var spaceHoldMovesCursor = false
  private var backspaceRepeatTimer: Timer?
  private var didRepeatBackspace = false
  private var backspaceRepeatSteps = 0
  private var backspaceSwipeSession = BackspaceSwipeDeleteSession()
  private var shiftChordSession = ShiftChordSession()
  private var symbolSlideSession = SymbolSlideSession()
  private weak var modifierSlideHoveredKey: KeyboardKeyButton?
  private let cursorSelectionFeedback = UISelectionFeedbackGenerator()
  private var spaceCursorDimmed = false
  private var renderedComposition = false
  private var requiresCandidateSelection = false
  private var hasComposition: Bool {
    get { renderedComposition || hasPendingAsynchronousInput }
    set { renderedComposition = newValue }
  }
  /// 测试宿主没有真实文档代理；系统扩展默认启用异步，回归可显式覆盖以检查交付顺序。
  /// 真机扩展里在后台输入线程异步重建会话，不挡住 `viewWillAppear` 首帧；单测环境默认同步以保持既有断言稳定，测试可显式设为 true 验证异步链路。
  var resumesSessionAsynchronously = Bundle.main.bundleURL.pathExtension == "appex"
  var asynchronousInputEnabled = Bundle.main.bundleURL.pathExtension == "appex"
  private var inputDeliveryEpoch: UInt64 = 0
  private var asynchronousInputDocument: UUID?
  /// 连续异步按键（九键数字、26 键全拼和双拼字母）返回的中间组字只保留最新一帧，避免主线程逐个重画候选栏；含上屏文本的快照仍立即交付。
  private var deferredInputSnapshot: MetasequoiaInputSnapshot?
  private var deferredInputRenderScheduled = false
  /// 查询已交付但最新候选尚未绘制时仍算输入中，避免提前开始空闲维护或切换方案。
  var hasPendingAsynchronousInput: Bool {
    session.hasPendingCharacters || deferredInputSnapshot != nil
  }
  private var visibleInputGeneration: UInt64?
  private var visibleCandidateIdentities: [MetasequoiaCandidateIdentity?] = []
  /// 组字中收到内存警告、引擎缓存还没清，等这次组字结束时清（见 `didReceiveMemoryWarning`）。
  private var engineCacheResetPending = false
  private var pairedPunctuation = PairedPunctuationStack()
  /// Japanese conversion keeps the selected candidate in the strip until Return commits it.
  private var japaneseConversionIndex: Int?
  private var isChineseMode = true
  /// 经功能菜单「手写」进入手写前的方案和中英状态，再点一次这个图块回到它们（#9703）；经其他途径换方案时清掉，那时离开手写按 `InputSchemePreference.handwritingReturn` 取第一个不是手写的方案。
  private var schemeBeforeHandwriting: ChineseInputScheme?
  private var englishBeforeHandwriting = false

  /// The mode a newly opened keyboard starts in, from the shared `default_ime_mode`.
  ///
  /// Only a new keyboard reads it: once the 中/英 key has been pressed, that choice holds for as long as this keyboard lives, and a settings change never flips the mode under the typist. iOS does not tell a keyboard which app it is typing into, so `ime_mode_scope` has nothing to key a per-app memory on and is not used here (see `HostCapabilities::ime_mode_scope`).
  static func startsInChinese(_ preferences: [String: Any]?) -> Bool {
    preferences?["default_ime_mode"] as? String != "english"
  }
  private var inputContext = KeyboardInputContext()
  private var inputScheme: ChineseInputScheme = .editionFallback {
    didSet {
      if (letterGrid(for: oldValue) == nil) != (letterGrid(for: inputScheme) == nil)
        || (oldValue == .nineKey) != (inputScheme == .nineKey) {
        applyReadingRowPlacement()
      }
    }
  }
  /// 当前控制器实际应用的布局；App Group 可被设置页随时改写，不能拿镜像判断旧键面。
  private var shuangpinLayout: TouchShuangpinLayoutPreference.Layout = .twentySixKey {
    didSet {
      if inputScheme.shuangpinProfile != nil && oldValue != shuangpinLayout { applyReadingRowPlacement() }
    }
  }
  /// 当前控制器实际应用的五笔布局，理由同 `shuangpinLayout`。
  private var wubiLayout: TouchWubiLayoutPreference.Layout = .twentySixKey {
    didSet {
      if inputScheme == .wubi && oldValue != wubiLayout { applyReadingRowPlacement() }
    }
  }
  /// `scheme` 在本控制器已应用的双拼、五笔布局下画哪种字母网格（14 键或 18 键）；26 键字母和其他键区为 nil。
  private func letterGrid(for scheme: ChineseInputScheme) -> LetterKeyGrid? {
    LetterKeyGrid.of(scheme, shuangpinLayout: shuangpinLayout, wubiLayout: wubiLayout)
  }
  private var letterGrid: LetterKeyGrid? { letterGrid(for: inputScheme) }
  /// 当前方案画字母网格：全拼或双拼的 14 键、18 键，或五笔 14 键。
  private var usesLetterGrid: Bool { letterGrid != nil }
  /// 此刻第二排 L 右边是否显示 `;` 键：方案要它（微软双拼、粤语双拼），而且在中文模式、不在本地模式、不画 14/18 键网格。键的显隐和手机中间一排的缩进都按它算，切到英文或本地模式时 `;` 藏起来，中间一排要回到两侧各缩进半个键。
  private var showsSemicolonKey: Bool {
    isChineseMode && inputScheme.showsSemicolonFinalKey && !isInLocalMode && !usesLetterGrid
  }
  private var usesShuangpin: Bool { inputScheme.shuangpinProfile != nil }
  private var supportsLocalTools: Bool { isChineseMode && inputScheme != .wubi && inputScheme.writesChinese }
  /// Whether the letter keys feed the Korean syllable automaton: their faces are jamo and Shift picks the tense consonants instead of switching to English.
  private var typesKorean: Bool { isChineseMode && inputScheme.isKorean && !isInLocalMode }
  /// Whether the Hanja list of the composing Korean syllable is on the strip. The Engine offers Korean no candidates until MSIME_CONVERT_HANJA (msime_client.h), so a Korean composition with candidates is that list.
  private var koreanHanjaListOpen: Bool { typesKorean && hasComposition && !visibleCandidates.isEmpty }
  /// Whether the Dachen keys are on screen and feed the Zhuyin editor: their faces are bopomofo and tone marks, and each sends the ASCII key the Engine reads for it.
  private var typesZhuyin: Bool { isChineseMode && inputScheme.isZhuyin && !isInLocalMode }
  /// Whether the Zhuyin candidate list is on the strip. The editor offers no candidates while the list is closed, so a Zhuyin composition with candidates is that list.
  private var zhuyinListOpen: Bool { typesZhuyin && hasComposition && !visibleCandidates.isEmpty }
  /// Whether the stroke keys are on screen and feed the Stroke editor: their faces are the stroke glyphs 一丨丿丶乛＊, and each sends the letter the Engine reads for it.
  private var typesStroke: Bool { isChineseMode && inputScheme.isStroke && !isInLocalMode }
  /// Whether the letter keys feed the Vietnamese word: Shift and Caps Lock give capitals, as in English, instead of switching to English.
  private var typesVietnamese: Bool { isChineseMode && inputScheme.isVietnamese && !isInLocalMode }
  /// 字母键是否在拼藏文威利转写：Shift 和大写锁定给出大写字母，大写字母是另一种拼写（T D N Sh A I U M H 等），不是切到英文。
  private var typesTibetan: Bool { isChineseMode && inputScheme.isTibetan && !isInLocalMode }
  /// 字母键是否按 Shift 给出的大小写交给 Engine（越南语和藏文），而不是把 Shift 当成切到英文。
  private var typesCasedLetters: Bool { isChineseMode && inputScheme.typesCasedLetters && !isInLocalMode }
  /// 正在组的内容是否已经就是正文（韩语音节、注音转换结果、越南语单词、藏文音节），因此回车不是确认而是直接上屏，除非有可选的列表打开着。
  private var composesInPlace: Bool { isChineseMode && inputScheme.composesInPlace && !isInLocalMode }
  private var nineKeyRows: [UIView] = []
  private var actionRow: UIStackView!
  private var actionDeleteButton: UIButton!
  private var actionGlobeButton: UIButton!
  private var globeWidthConstraint: NSLayoutConstraint?
  private var japaneseKeys: JapaneseNineKeyView?
  /// 笔画方案在九键外框里替换 3×3 网格的 2×3 笔画键。
  private var strokeKeys: StrokeKeypadView?
  private weak var japaneseGlobeButton: UIButton?
  private weak var japaneseSpaceButton: UIButton?
  private weak var japaneseReturnButton: UIButton?
  private var japaneseHeight: NSLayoutConstraint?
  private var nineKeyHeight: NSLayoutConstraint!
  /// 九键外框内容（网格/笔画/侧栏/右侧大回车）是否已经按需构造。
  private var nineKeyLayoutInstalled = false
  /// 九键外框的左侧栏（字母层放标点、数字层放运算符）：数字层改排原生网格后整体隐藏。
  private var nineKeySidebarView: UIView?
  private var nineKeySymbolsButton: UIButton!
  private let punctuationStack = UIStackView()
  /// 字母层用自定义符号表（`touch_nine_key_sidebar_symbols`）时的左列：一屏最多三项、等高，多的上下滚动。出厂表时隐藏，左列仍是原来的 `punctuationStack`，画面不变。
  private let customSidebarScroll = NineKeySidebarScrollView()
  /// 两张符号表此刻画在左列上的样子（空表是出厂表），变了才重建按键。
  private var builtLetterSidebar: [String] = []
  private var builtDigitSidebar: [String] = []
  /// 数字层左列此刻是否画着半角语境追加的符号（`NineKeySidebar.asciiDigitExtras`）。
  private var builtDigitSidebarExtras = false
  private let numberPadSidebar = UIStackView()
  private let numberPadOperators = UIStackView()
  /// 九键右列的 ⌫：数字九宫格左列每一项与它同高。
  private weak var nineKeyDeleteKey: UIButton?
  private var quickPunctuationButton: UIButton!
  private var quickPunctuationWidth: NSLayoutConstraint?
  /// 14 键和手写等底行的独立句号；手机 26 键通过逗号长按输入句号。
  private var periodKey: UIButton!
  /// 分离式键盘底行的中缝，留着引用是为了重排这一行时它仍紧挨空格键。
  private var actionSplitGap: UIView?
  private var symbolDeleteWidth: NSLayoutConstraint?
  private var standardActionWidths: [NSLayoutConstraint] = []
  /// 九键字母层底行的弹性权重，以空格键的 4.2 为基准：123 1.25、地球键 1、0 1.05、中 1.05、回车 1.6。
  private var nineKeyActionWidths: [NSLayoutConstraint] = []
  /// 123 / #+= 层的底行，以空格键的 6 为基准（`SymbolLayerLayout`）。
  private var layerActionWidths: [NSLayoutConstraint] = []
  /// 设计稿的手机底行弹性权重，以空格键的 4 为基准：123 1.25、中 1.05、地球键 1、， 1、。 1、回车 1.9。
  private var phoneActionWidths: [NSLayoutConstraint] = []
  /// iPad 26 键底行，以空格键的 6.4 为基准（`TabletLetterLayout`）：123 1.5、中 1.2、地球键 1、123 1.5、⌄ 1.2。
  private var tabletActionWidths: [NSLayoutConstraint] = []
  private var phoneExpandedSpaceWidths: [NSLayoutConstraint] = []
  /// 英文 26 键底行：空格左边多一个句点，空格以 `englishPhoneSpaceWeight` 为基准，其余键与中文 26 键同宽；隐藏 中/英 时用 expanded 那一组。
  private var phoneEnglishActionWidths: [NSLayoutConstraint] = []
  private var phoneEnglishExpandedSpaceWidths: [NSLayoutConstraint] = []
  /// 手写底行的弹性权重（`handwritingSpaceWeight` 等）；隐藏 中/英 时改用 expanded 那一组，把它的份额交给空格。
  private var handwritingActionWidths: [NSLayoutConstraint] = []
  private var handwritingExpandedSpaceWidths: [NSLayoutConstraint] = []
  /// 手写底行 中 与回车之间的「重写」和 ⌫；其他底行上都隐藏。
  private var handwritingRewriteButton: UIButton!
  private var handwritingDeleteButton: UIButton!
  /// 手写底行 ， 和 。 右上角的 ？ ！ 角标，长按输入它们；其他底行上隐藏。
  private var handwritingCommaHint: UILabel!
  private var handwritingPeriodHint: UILabel!
  private var nineKeyExpandedSpaceWidths: [NSLayoutConstraint] = []
  private var tabletExpandedSpaceWidths: [NSLayoutConstraint] = []
  private var tabletSplitExpandedSpaceWidths: [NSLayoutConstraint] = []
  /// iPad 底行的第二个 123 和收起键盘的 ⌄；其他底行上都隐藏。
  private var tabletLayerButton: UIButton!
  private var dismissKeyButton: UIButton!
  /// 底行是否按手机 26 键底行布局（`usesPhoneBottomRow`），是的话 ， 跟随标点键面，而不是快捷标点菜单的第一个标点。
  private var phoneBottomRowShown = false
  /// 九键字母层按「底栏带标点」画着 ， 和 。：这时 ， 与手机底行一样发逗号键、跟随标点键面，长按仍是快捷标点菜单。
  private var nineKeyPunctuationRowShown = false
  /// 「按键布局」（`TouchKeyLayoutStyle`）：三类键面的底行样式和顶部数字行。键盘出现和重载文档时从共享文档同步，画键时不读 App Group。
  private var keyLayoutStyle = TouchKeyLayoutStyle.mirrored
  /// 非标准样式底行的宽度约束，按 `TouchBottomRowLayout` 的一行缓存，换样式或换键面时整组停用再启用另一组。
  private var styledActionWidthCache: [[TouchBottomRowLayout.Key]: [NSLayoutConstraint]] = [:]
  private var activeStyledActionWidths: [NSLayoutConstraint] = []
  /// 九键「右侧大回车」底行的宽度约束（`tallReturnActionWidths`），按行和底行键距缓存：约束的常数里扣了键距，键距一变就是另一组。
  private var tallReturnActionWidthCache: [TallReturnWidthsKey: [NSLayoutConstraint]] = [:]
  private struct TallReturnWidthsKey: Hashable {
    let row: [TouchBottomRowLayout.Key]
    let spacing: CGFloat
  }
  /// 九键「右侧大回车」的回车（`installTallReturnKey`）：叠在按键列上，从右列第三格伸到底行。
  private weak var tallReturnKey: UIButton?
  /// 「右侧大回车」在底行原来回车的位置留出的空格，与右列同宽，伸下来的回车盖在它上面。
  private let tallReturnSlot = UIView()
  /// 九键右列第三格的 ！；「右侧大回车」时它让出位置给回车，！ 改由符号栏末尾的 `nineKeySidebarClosingMark` 输入。
  private weak var nineKeyClosingButton: UIButton?
  private weak var nineKeySidebarClosingMark: UIButton?
  /// 九键数字层符号栏第三排的 符；「右侧大回车」时 符 在符号栏下方的底行，这一个隐藏，运算符占满整条符号栏。
  private weak var numberPadSymbolsKey: UIButton?
  /// `numberPadSymbolsKey` 与右列 ⌫ 的等高约束：隐藏该键时必须停用，避免 `UIStackView` 的零高隐藏约束反过来压扁九宫格。
  private var numberPadSymbolsHeight: NSLayoutConstraint?
  /// 26 键「长空格」时 123 / #+= 层底行原来放表情或符号入口的那一格换成的逗号，上滑、下滑或长按输入句号。
  private var layerCommaButton: UIButton!
  private let nineKeyContainer = UIStackView()
  /// 九键「iOS 原生」样式的独立 5×4 对称键盘视图，仅用户选用该样式时按需构造。
  private var iosNativeNineKeyView: IOSNativeNineKeyView?
  private let spellingScrollView = KeyboardSpellingScrollView()
  private var spellingButtons: [UIButton] = []
  private var usesTraditionalOutput = false
  /// 高情商回复面板是否由工具栏的「回复」按钮打开。它是工具而不是方案：打开时盖住键区，关闭后回到原来的键盘，引擎方案始终不变。
  private var replyKeyboardShown = false
  private var reportedStatisticsFailure = false
  /// Key presses waiting for the next write. Counted only while statistics are on, which the store is asked on every appearance; with them off nothing is kept, not even in memory.
  private var keyPresses = TypingKeyCounter()
  private var countsKeyPresses = false
  /// 上次要共享层写出以来，有没有交给它 `record` 过上屏；没有就不必再调 flush。只在主线程读写。
  private var typingStatisticsUnflushed = false
  private var keyPressFlushTimer: Timer?
  private var visiblePreedit = ""
  /// The already-chosen half of a phrase at the front of `visiblePreedit`, which 「候选栏预编辑」 never hides.
  private var visiblePhrasePrefix = ""
  /// The spelling with the Engine's caret drawn in, while the user has moved that caret off the end.
  private var visibleCaretSpelling: String?
  /// 五笔 14 键正在组字时引擎的组码（`editing_text`，每一位是一键的代表字母）；其他情况为空。
  private var visibleWubiGridKeys = ""
  /// Whether the current space-bar drag moves the caret inside the composition rather than in the document.
  private var spaceDragEditsComposition = false
  /// The desktop candidate skin the strip draws with, or nil while it follows the keyboard skin (see CandidatePalette).
  private var candidatePalette: CandidatePalette?
  /// 当前候选皮肤的解码快照，普通条与展开面板共用；解码在后台完成。
  private var candidateCanvasSkin: ExternalCandidateSkin.Canvas?
  /// 上一次加载候选皮肤时的请求（开关、明暗、主题、皮肤目录和清单的修改时间与大小），没变就沿用已解码的快照。只有内存警告清它（见 `viewWillAppear` 里的说明）。
  private var candidateCanvasRequestKey: Data?
  private var candidateCanvasEpoch: UInt64 = 0
  /// Whether the top row shows candidates (or the reading, a diagnostic or the local mode) rather than the toolbar; set by `renderCandidateStrip`, read by `currentStripBackground`.
  private var stripShowsCandidates = false
  private var candidateCanvasActive = true
  /// 从 `viewWillAppear` 到 `viewWillDisappear` 之间为 true，即引擎会话应当存在的那段时间。UIKit 的外观回调可能乱序（收起之后才到的 `viewDidAppear`），词库维护和 `viewDidDisappear` 里的第二次释放都按它判断键盘是否还在屏幕上：维护会取 App Group 里的锁，键盘收起后再开始一轮，锁就可能跨过挂起（#10634）。
  private var isPresented = false
  /// 这一次显示时键盘视图在窗口里（`viewDidAppear` 那一刻）。只有进过窗口的键盘，后来不在窗口里才说明宿主把它带走了（`maintenanceTick`，#10910）；进程内构造、从不进窗口的控制器（测试）不受影响。
  private var appearedInWindow = false
  /// 上一次给整棵按键树换装（`applyKeyboardSkin` 里的 `recolor`）时的皮肤和 trait。`viewWillAppear` 和 `viewIsAppearing` 拿它和现在的比，都没变就不再重新换装。
  private var appliedKeySkin: KeyboardTheme?
  private var appliedKeySkinTraits: UITraitCollection?
  /// 上一次换装是否套用了 Lokey 扁平键帽视觉样式，便于在 `.lokey` 与其他样式之间实时切换时完整重涂。
  private var appliedLokeyKeycapStyle: Bool?
  /// 防止 `applyKeyboardSkin` 内部调用 `updateKeyboardLayout` 时再次触发换肤重入。
  private var isApplyingKeyboardSkin = false
  /// 有按键在窗口外经过 `decorateKey`：阴影色是静态的 CGColor，这时按默认外观解析，要等一次在窗口里的完整换装重新解析。
  private var keySkinNeedsWindowPass = true
  private var candidatePreeditGapConstraint: NSLayoutConstraint?
  private static let candidateCanvasQueue = DispatchQueue(label: "app.msime.candidate-canvas", qos: .userInitiated)
  private var candidateRevision: UInt64 = 0
  private var visibleCandidates: [String] = []
  private var visibleCandidateCodes: [String] = []
  private var visibleCandidateGlosses: [String] = []
  /// Offline glosses in the non-English target languages, by language code and then candidate text. Replaced per language by each answer; an entry left over from an earlier composition is still that word's gloss.
  private var candidateTargetGlosses: [String: [String: String]] = [:]
  private var offlineGlossInstalled: (resources: String, languages: Set<String>)?
  /// 「显示读音」：查询的键（`CandidatePronunciationModel.key`，语言加文字）到读音的缓存，查不到的记作 ""。读音只取决于文字、语言和本机的表，与候选代次无关，开关或表变了才整份丢掉（`candidatePronunciationEpoch`）。
  private var candidatePronunciations: [String: String] = [:]
  private var candidatePronunciationsPending = Set<String>()
  private var candidatePronunciationEpoch: UInt64 = 0
  /// 音标表装好没有，在应用候选栏布局时重查（`applyCandidateGlossLayout`）；顶栏是否多留一行按它和开关定，打字过程中不变。
  private var candidatePronunciationTableInstalled = false
  private var visibleCandidateAnnotations: [String] = []
  private var visibleCandidateSources: [Int] = []
  private var visibleCandidateFixedPositions: [Int] = []
  private var visibleCandidateHighlighted: [Bool] = []
  /// 候选条上每个候选是不是坐了首选的双拼纠错（View 的 `confident_correction`），与 `visibleCandidates` 对齐。
  private var visibleCandidateConfidentCorrections: [Bool] = []
  private var visibleCandidateCorrected: [Bool] = []
  /// 候选条隐藏云占位行后，显示序号对应的 Engine 当前页索引。
  private var visibleCandidateEngineIndices: [Int] = []
  private var visibleCandidatePageCount = 0
  private var appliedCandidateColumnWidth: CGFloat = 0
  private var visibleCandidatesAnsweredByPinyinFallback = false
  /// 最近一次快照是不是上屏后联想（View 的 `prediction`）。看的是会话的状态，不是候选条：数字键要不要交给会话去选联想，按会话里有没有联想定。
  private var enginePrediction = false
  /// 候选条此刻画的就是会话的联想（不是邮箱后缀、英文建议这些键盘自己的列表），关闭键和长按菜单据此决定。
  private var visibleCandidatesArePrediction = false
  private var visibleDiagnostic: String?
  private var diagnosticDismissTimer: Timer?
  private var shuangpinKeyHints: [String: String] = [:]
  private var nineKeyShuangpinLayout: NineKeyShuangpinLayout?
  // What the last commit armed, if anything. These belong to the editor rather than to Engine:
  // a different document, a moved caret, or a session rebuilt while the keyboard was away all
  // mean the gesture is about something else, which is what the editor generation carries.
  // The last snapshot's own answers. Every one of these was in the response the keyboard just
  // received; asking the session again costs a full C ABI round trip per question, and the render
  // path asks several times for every keystroke.
  private var currentLocalMode = "none"
  /// 最近一次快照报告的引号与方头括号样式（View 的 `punctuation_marks`）。
  private var currentCornerQuotes = false
  private var currentHollowBrackets = false
  /// View 的 `punctuation_marks` 顿号开关：`\` 缺省开、`/` 缺省关，快照里读到什么用什么。
  private var currentEnumerationCommaBackslash = true
  private var currentEnumerationCommaSlash = false
  private var currentNineKeySpellings: [String] = []
  private var currentNineKeyPreedit = ""
  private var currentNineKeyEditingText = ""
  private var currentNineKeyReading = ""
  /// 记录最近一次手动或原地循环选中的拼音及其所属列表与引擎 preedit，用于在原地循环浏览、全锁定换选或首字母筛选时精确高亮当前选中项。
  private var lastChosenNineKeySpelling: (spelling: String, spellings: [String], preedit: String, isBrowsing: Bool, isSingleDigit: Bool)?
  private var currentNineKeySingleCharacter = false
  private var currentNineKeyStrokes = ""
  private struct AppliedLearningState: Equatable {
    var mode: MetasequoiaFrequencyAdjustmentMode
    var triggerCount: Int
    var linearStep: Int
    var learningEnabled: Bool
    var privateSession: Bool
  }
  private struct PronunciationTableCheckKey: Equatable {
    var enabled: Bool
    var languageCode: String
  }
  private var appliedLayoutInputs: KeyboardLayoutInputs?
  private var appliedLetterCaseInputs: LetterCaseInputs?
  private var appliedSpellingStripInputs: SpellingStripInputs?
  private var appliedLearningState: AppliedLearningState?
  private var checkedPronunciationTableKey: PronunciationTableCheckKey?
  private var candidateGlossTimer: Timer?
  /// Engine's local mode, as of the last snapshot.
  ///
  /// Every snapshot carries it, and every path that can change it renders one, so this is the
  /// same answer the session would give. Asking the session instead costs a full C ABI round trip
  /// - the whole view serialised to JSON and parsed back - and the keystroke path asked more than
  /// thirty times per key before this.
  private var isInLocalMode: Bool { !currentLocalMode.isEmpty && currentLocalMode != "none" }
  /// 拆字模式（Engine 的 `chaizi`）：候选下的注释是读音，不是还要输入的编码。
  private var readsChaizi: Bool { currentLocalMode == "chaizi" }
  private var armedPunctuationRepeat: Any?
  private var armedSpaceConversion: Any?
  private var showsSymbols = false {
    didSet { if !showsSymbols { showsMoreSymbols = false } }
  }
  /// 符号层当前是否在 #+= 页而不是 123 页。关闭符号层时清掉它，所以符号层总是从 123 页打开，与 Android 的 `moreSymbols` 一致。
  private var showsMoreSymbols = false
  private var letterCaseState = LetterCaseState.lowercase
  private var isAutomaticShift = false
  private var lastShiftTapTime: TimeInterval?
  /// UIKit 也为键盘自己的改动回调 `textWillChange`，而它会结束组字：没认出回声，一次留着剩余组字的上屏会在一轮之后把组字毁掉，下一键刚开始的组字也会被前一键迟到的回声结束。怎么认见 `OwnEditEchoWindow`。
  private var ownEditEcho = OwnEditEchoWindow()
  /// What 行内预编辑 last wrote into the host as marked text; empty when nothing is marked.
  private(set) var inlineMarkedText = ""

  /// The chips the strip numbers, the page size the session was given (see CandidatePageSizePreference), so a digit picks the chip carrying its number. Everything past it is in the expanded panel.
  private var candidatePageSize: Int {
    CandidatePageSizePreference.clamped(session.sharedPreferences?["candidate_page_size"] as? Int)
  }
  // 顶栏空闲时是工具栏；组字时由读音和候选占据同一位置。不管显示什么，它的高度都取组字布局的高度，所以组字开始或结束时按键不会移动。
  // 读音默认画在候选行最左边，顶栏只有候选行那么高（#7405：用户反馈候选区和工具栏占地方，设计稿和 Android 的读音行另占 14pt，打字时顶栏是 56pt）。全拼 14 键例外，仍是读音行在上、候选行在下：它的拼音选择条排在读音右边，挤进候选行就没有位置了。
  // 不是 private：高度断言从这些值推出，而不是把总和再写一遍。
  /// 顶栏不会低于它：工具栏按钮激活时的底板是 40pt（`KeyboardToolbarButton.padSide`），上下各留 1pt。
  static let topRowMinimumHeight: CGFloat = 42
  /// 全拼 14 键在候选上方单独一行的读音行，以 12pt 显示拼写。
  static let readingRowHeight: CGFloat = 14
  /// 候选词上方独立横向候选拼音行基准高度（`26pt`，搭配下方 `6pt` 独立行距共预留 `32pt`）。
  static let nativeNineKeyTopSpellingRowHeight: CGFloat = 26
  /// 顶部候选拼音行与下方候选词行之间的独立行距（`6pt`，细分割线居中绘制在中线上）。
  static let nativeNineKeyTopSpellingRowGap: CGFloat = 6
  static func nativeNineKeyTopSpellingRowHeight(barScale: CGFloat = 1) -> CGFloat {
    round(nativeNineKeyTopSpellingRowHeight * barScale)
  }
  static func nativeNineKeyTopSpellingRowGap(barScale: CGFloat = 1) -> CGFloat {
    round(nativeNineKeyTopSpellingRowGap * barScale)
  }
  /// 顶部候选拼音带总预留高度（拼音行 + 行距，默认 `32pt`），用于顶栏与键盘总高预算。
  static func nativeNineKeyTopSpellingReservedHeight(barScale: CGFloat = 1) -> CGFloat {
    nativeNineKeyTopSpellingRowHeight(barScale: barScale)
      + nativeNineKeyTopSpellingRowGap(barScale: barScale)
  }
  /// 读音行上的拼写（dc.html：12px、kb.sub、letter-spacing .02em）。
  static let preeditFontSize: CGFloat = 12
  private static let candidateRowHeight: CGFloat = 38
  /// 带释义的候选行：第一行释义和候选字同在这一行里，18pt 候选（21）加 10pt 释义（13）再加上下内边距各 4 正好 42，与 Android 的 `ImeToolbar.CANDIDATE_LINE_DP` 一致。原先释义另加一整行 14pt，开着释义时顶栏是 66pt，比 Android 高 10pt，空闲时工具栏也一直按这个高度留着。
  static let glossedCandidateRowHeight: CGFloat = 42
  /// 第二行释义起每行再加的高度（Android 的 `EXTRA_GLOSS_ROW_DP`）。
  static let glossLineHeight: CGFloat = 14
  static func glossHeight(lines: Int, barScale: CGFloat = 1) -> CGFloat {
    CGFloat(max(lines, 0)) * glossLineHeight * barScale
  }
  // 候选或编码字号调大时所在行跟着变高，调小时行高不会低于默认值：这一行同时也是触摸目标。「候选栏大小」（`barScale`，#10137）连这个默认值一起缩放，用户调小候选栏时这一行跟着变矮；`candidateScale`、`preeditScale` 是已经乘过 `barScale` 的字号倍数。
  static func readingRowHeight(preeditScale: CGFloat, barScale: CGFloat = 1) -> CGFloat {
    max(readingRowHeight * barScale, ceil(readingRowHeight * preeditScale))
  }
  static func candidateRowHeight(candidateScale: CGFloat, glossed: Bool = false, barScale: CGFloat = 1) -> CGFloat {
    let base = glossed ? glossedCandidateRowHeight : candidateRowHeight
    return max(base * barScale, ceil(base * candidateScale))
  }
  /// 顶栏：候选行，第一行释义在候选行里，其余释义行在它下面；`separateReadingRow`（全拼 14 键）时上面再加一行读音。高度不低于 `topRowMinimumHeight` 乘以「候选栏大小」：空闲时这一行是工具栏，它和候选栏一起变矮或变高，组字开始、结束时按键仍不动。
  static func topRowHeight(
    glossLines: Int, candidateScale: CGFloat = 1, preeditScale: CGFloat = 1, separateReadingRow: Bool = false,
    barScale: CGFloat = 1
  ) -> CGFloat {
    max(topRowMinimumHeight * barScale,
        (separateReadingRow ? readingRowHeight(preeditScale: preeditScale, barScale: barScale) : 0)
      + candidateRowHeight(candidateScale: candidateScale, glossed: glossLines > 0, barScale: barScale)
      + glossHeight(lines: glossLines - 1, barScale: barScale))
  }
  /// 用户调整之前的键盘高度：按默认候选字号和存储的行距计算，每个候选下带 `glossLines` 行释义（默认取配置的行数）；`separateReadingRow` 同 `topRowHeight`。
  /// Tests and host layout consumers use this contract so the default gloss row stays accounted for.
  static func keyboardHeight(
    _ formFactor: KeyboardFormFactor = .phone, landscape: Bool = false, handwriting: Bool = false,
    numberRow: Bool = false, glossLines: Int? = nil, separateReadingRow: Bool = false, letterKeys: Bool = false,
    phoneNumberRow: Bool = false, largeScreen: Bool? = nil
  ) -> CGFloat {
    let lines = glossLines ?? configuredGlossLines(fullAccess: false, onlineRoute: false)
    let resolvedLarge = largeScreen ?? KeyboardFormFactor.isLargeScreen(
      idiom: formFactor == .tablet ? .pad : .phone, screenSize: UIScreen.main.bounds.size)
    return formFactor.keyboardHeight(
      topRow: topRowHeight(glossLines: lines, separateReadingRow: separateReadingRow),
      rowSpacing: CGFloat(KeyboardLayoutPreference.effectiveRowSpacing(tablet: formFactor == .tablet, landscape: landscape)),
      landscape: landscape, handwriting: handwriting, numberRow: numberRow,
      letterKeys: letterKeys, phoneNumberRow: phoneNumberRow, largeScreen: resolvedLarge)
  }
  /// 手机竖屏键盘：`keyboardHeight()`。
  static var defaultKeyboardHeight: CGFloat { keyboardHeight() }

  /// 离线词典可直接填充释义；仅在启用了在线服务且确实需要网络时读取系统完全访问权限。
  /// `offline` 是已安装离线释义词典的语言代码，`onlineRoute` 表示已选择翻译服务。
  static func canFillGloss(_ language: CandidateTranslationLanguage, fullAccess: @autoclosure () -> Bool, onlineRoute: Bool,
                           offline: Set<String> = []) -> Bool {
    !CandidateTranslationPreference.needsNetwork(language, offline: offline)
      || (CandidateTranslationPreference.onlineEnabled && onlineRoute && fullAccess())
  }

  static func configuredGlossLines(fullAccess: Bool, onlineRoute: Bool, offline: Set<String> = []) -> Int {
    guard CandidateGlossPreference.enabled else { return 0 }
    var lines = canFillGloss(CandidateTranslationPreference.primary, fullAccess: fullAccess, onlineRoute: onlineRoute,
                             offline: offline) ? 1 : 0
    if let secondary = CandidateTranslationPreference.secondary,
       canFillGloss(secondary, fullAccess: fullAccess, onlineRoute: onlineRoute, offline: offline) {
      lines += 1
    }
    return lines
  }

  /// The lines reserved under each candidate for a scheme: the configured gloss lines, and in the Korean scheme one more for the Hanja's 훈음, which is drawn there whatever the gloss setting.
  static func stripGlossLines(scheme: ChineseInputScheme, fullAccess: Bool, onlineRoute: Bool,
                              offline: Set<String> = []) -> Int {
    configuredGlossLines(fullAccess: fullAccess, onlineRoute: onlineRoute, offline: offline)
      + (scheme.isKorean ? 1 : 0)
  }
  private var glossLineCount = 0
  /// 候选和编码的字号倍数，已经乘过 `candidateBarScale`。
  private var candidateFontScale: CGFloat = 1
  private var preeditFontScale: CGFloat = 1
  /// 「候选栏大小」（`candidate_scale_percent`）：顶栏、候选行、读音行和释义行的高度倍数（#10137）。
  private var candidateBarScale: CGFloat = 1
  /// 每个候选词块的最小高度约束，常量是 `candidateChipMinimumSize.height` 乘以 `candidateBarScale`，「候选栏大小」变化时在 `applyCandidateGlossLayout` 里一起更新。
  private var candidateChipHeightConstraints: [NSLayoutConstraint] = []
  private var candidateFontFamilies: [String] = []
  private var topRowHeightConstraint: NSLayoutConstraint?
  private var readingRowHeightConstraint: NSLayoutConstraint?
  /// 测试注入的 iOS 26/27 宿主顶部留白覆盖值（nil 时按真实运行环境判定）。
  var overrideHostTopPaddingForTesting: CGFloat?
  /// 顶栏的读音；只在候选行显示时才显示。默认是候选行最左边的一段，全拼 14 键是候选行上面单独的一行（`separateReadingRow`）。
  private let readingRow = ReadingRowView()
  /// 读音单独一行时才生效的约束，和读音并入候选行时的约束，由 `applyReadingRowPlacement` 二选一。
  private var separateReadingConstraints: [NSLayoutConstraint] = []
  private var inlineReadingConstraints: [NSLayoutConstraint] = []
  /// 读音并入候选行而此刻没有读音时，把那一段收成零宽，候选从行首开始。
  private var inlineReadingCollapse: NSLayoutConstraint?
  /// 读音是否在候选行上面单独一行：14 键和 18 键是，它们的拼音选择条排在读音右边。按方案而不是按中英文状态判断，切到英文时顶栏高度不变，按键不跳。
  private var separateReadingRow: Bool { usesLetterGrid }
  /// 根视图在键盘外框（`keyboardFrameGuide`）里的内边距（`KeyboardFormFactor.padding`）：上、前、后、下。
  private var keyboardPaddingConstraints: [NSLayoutConstraint] = []
  /// 键盘根视图底边上界约束：防止宿主给出高于目标高度的容器时底部强拉，多余高度留在下方安全区之前。
  private var keyboardBottomBoundConstraint: NSLayoutConstraint?
  /// 键盘根视图最大高度约束（优先级 999，高于底边贴齐 998，低于容器收缩上界 1000），避免多余容器高度拉伸按钮。
  private var keyboardRootMaxHeightConstraint: NSLayoutConstraint?
  /// 键盘外框：整块键盘（工具栏或候选行、按键区和盖在按键上的面板）在键盘视图里占的地方。键盘调整收窄、平移或抬高时它离开视图的边，空出来的地方露出铺满视图的皮肤背景，点在那里不落到任何键上。
  private let keyboardFrameGuide = UILayoutGuide()
  /// 外框到视图的上、前、后、下距离，由 `applyKeyboardPlacement` 设置。
  private var keyboardFrameConstraints: [NSLayoutConstraint] = []

  /// 按键音效包（`KeySoundPackPolicy`）：要哪个包、已经加载的样本和音量。偏好在键盘出现和重读之后由 `synchronizeKeySoundPack` 更新，按键时只读这几个缓存。
  private let keySounds = KeyboardSoundPlayer()
  /// 长按候选菜单的「朗读」；键盘收起时停下正在读的。
  private let readAloudSpeaker = ReadAloudSpeaker()
  private var wantedKeySoundPack: String?
  /// 按键音调音、振动的开关和档位都从这一个 App Group 实例读。`KeyboardFeedbackPreference.hapticsEnabled` 这类属性每读一次都新建一个 `UserDefaults`，原来开着振动时按下、松开一次键要建五六个，都压在触摸处理的主线程上。不把值缓存起来：App 的设置页里也有输入框，键盘开着时在那里改振动或音量音调，下一下按键就要按新的来。
  private let feedbackDefaults = KeyboardFeedbackPreference.defaults
  private var soundEnabled: Bool { KeyboardFeedbackPreference.soundEnabled(in: feedbackDefaults) }
  private var keySoundTuning: KeyboardSoundTuning { KeyboardFeedbackPreference.soundTuning(in: feedbackDefaults) }
  private var hapticsEnabled: Bool { KeyboardFeedbackPreference.hapticsEnabled(in: feedbackDefaults) }
  private var hapticStrength: KeyboardHapticStrength { KeyboardFeedbackPreference.hapticStrength(in: feedbackDefaults) }
  private var hapticProfile: KeyboardHapticProfile { KeyboardFeedbackPreference.hapticProfile(in: feedbackDefaults) }
  private let hapticsEngine = KeyboardHapticsEngine()
  private var feedbackStrength: KeyboardHapticStrength?
  private var feedbackCustomEnabled: Bool?
  private var feedbackStyle: UIImpactFeedbackGenerator.FeedbackStyle?
  private var feedbackGenerator: UIImpactFeedbackGenerator?
  private var keyFeedback: UIImpactFeedbackGenerator {
    let profile = hapticProfile
    let style = profile.fallbackImpactStyle
    if let feedbackGenerator,
       feedbackStrength == profile.strength,
       feedbackCustomEnabled == profile.customEnabled,
       feedbackStyle == style {
      return feedbackGenerator
    }
    let generator: UIImpactFeedbackGenerator
    if #available(iOS 17.5, *) {
      if let feedbackGenerator { view.removeInteraction(feedbackGenerator) }
      generator = UIImpactFeedbackGenerator(style: style, view: view)
    } else {
      generator = UIImpactFeedbackGenerator(style: style)
    }
    feedbackStrength = profile.strength
    feedbackCustomEnabled = profile.customEnabled
    feedbackStyle = style
    feedbackGenerator = generator
    return generator
  }

  /// CoreHaptics 未就绪、设备不支持或处于「跟随系统」档时，使用原生 `UIImpactFeedbackGenerator` 兜底。
  private func triggerFallbackImpact(profile: KeyboardHapticProfile, overrideIntensity: CGFloat? = nil) {
    let generator = keyFeedback
    if !profile.usesCoreHaptics {
      generator.impactOccurred()
    } else if let overrideIntensity {
      generator.impactOccurred(intensity: overrideIntensity)
    } else if let intensity = profile.fallbackImpactIntensity {
      generator.impactOccurred(intensity: intensity)
    } else {
      generator.impactOccurred()
    }
    generator.prepare()
  }

  private let letterRows = [
    Array("qwertyuiop"),
    Array("asdfghjkl"),
    Array("zxcvbnm"),
  ]
  private let symbolRows = [
    Array("1234567890").map(String.init),
    [",", ".", "?", "!", ";", ":", "'", "\"", "@", "/"],
    ["(", ")", "[", "]", "<", ">", "\\", "-", "_", "="],
  ]

  /// Chinese punctuation faces copied from the Engine's punctuation contract.
  ///
  /// The key input remains ASCII so the Engine chooses the punctuation mark (including quote alternation and book-title nesting) and smart punctuation; only the visible face changes. English and local-input modes keep the literal ASCII face.
  static let chineseSymbolFaces: [String: String] = [
    ",": "，", ".": "。", "?": "？", "!": "！", ";": "；", ":": "：",
    "(": "（", ")": "）", "[": "【", "]": "】", "\\": "、", "/": "、",
    "<": "《", ">": "》", "'": "‘", "\"": "“", "_": "——",
  ]

  /// 按引号与方头括号样式（View 的 `punctuation_marks`）取中文键面：直角引号下 `'` 画「、`"` 画『，空心括号下 `[` `]` 画〖〗，其余与 `chineseSymbolFaces` 相同。这些键经 Engine 上屏，键面与写出的字一致。顿号键随 View 的顿号开关：`\` 关着时画 `\`，`/` 开着时画 `、`。不是 private：键面测试会固定它。
  static func chineseSymbolFace(_ ascii: String, cornerQuotes: Bool, hollowBrackets: Bool,
                                enumerationCommaBackslash: Bool = true,
                                enumerationCommaSlash: Bool = false) -> String? {
    switch ascii {
    case "'" where cornerQuotes: return "「"
    case "\"" where cornerQuotes: return "『"
    case "[" where hollowBrackets: return "〖"
    case "]" where hollowBrackets: return "〗"
    case "\\": return enumerationCommaBackslash ? "、" : ascii
    case "/": return enumerationCommaSlash ? "、" : ascii
    default: return chineseSymbolFaces[ascii]
    }
  }

  /// 英文模式下标点锁定为中文时，按当前 View 的顿号开关选择发给 Engine 的键。nonisolated：纯函数，SmartPunctuationTests 这类非隔离测试可直接钉住。
  nonisolated static func lockedEnglishPunctuationInput(
    for symbol: String, enumerationCommaBackslash: Bool, enumerationCommaSlash: Bool) -> String? {
    KeyboardPunctuationContext.engineInput(
      for: symbol, japanese: false,
      enumerationCommaBackslash: enumerationCommaBackslash,
      enumerationCommaSlash: enumerationCommaSlash)
  }

  /// Whether Chinese punctuation is on for marks the keyboard writes itself rather than through the Engine (the Zhuyin symbol panel): a 中文 lock, or the 中文标点 switch under 跟随中英文; an 英文 lock turns it off. Not private: the scheme tests pin it.
  static func writesChinesePunctuation(switchOn: Bool, punctuationLock: String?) -> Bool {
    switch punctuationLock ?? "follow" {
    case "chinese": return true
    case "english": return false
    default: return switchOn
    }
  }

  /// 藏文威利转写里属于拼写的符号，与 Engine 组字时报告的 `spelling_symbols`（`'+-./`）一致：这些键先作为字符交给会话，而不是走标点路由。不是 private：方案测试会固定它。
  static let tibetanSpellingSymbols: Set<String> = ["'", "+", "-", ".", "/"]

  /// 符号页按键实际发出的字符：藏文方案下 `=` 键发 `+`，让组字中的叠写（如 `pad+ma`）经 `handleSymbol` 交给 Engine；符号面板会先上屏组字，不能用来叠写。其他方案原样发出。不是 private：方案测试会固定它。
  static func symbolRowKey(_ symbol: String, tibetan: Bool) -> String {
    tibetan && symbol == "=" ? "+" : symbol
  }

  /// What a Zhuyin symbol-panel key writes: the Chinese mark for an ASCII mark that has one while Chinese punctuation is on, else the key itself. Not private: the scheme tests pin it.
  static func zhuyinSymbolText(_ symbol: String, chinesePunctuation: Bool, cornerQuotes: Bool = false,
                               hollowBrackets: Bool = false,
                               enumerationCommaBackslash: Bool = true,
                               enumerationCommaSlash: Bool = false) -> String {
    chinesePunctuation
      ? chineseSymbolFace(symbol, cornerQuotes: cornerQuotes, hollowBrackets: hollowBrackets,
                          enumerationCommaBackslash: enumerationCommaBackslash,
                          enumerationCommaSlash: enumerationCommaSlash) ?? symbol : symbol
  }

  /// Whether the Zhuyin symbol panel writes Chinese marks now.
  private var zhuyinWritesChinesePunctuation: Bool {
    Self.writesChinesePunctuation(switchOn: chinesePunctuation,
                                  punctuationLock: session.sharedPreferences?["punctuation_lock"] as? String)
  }

  /// 根视图是普通视图，不是 `UIInputView`：后者释放不掉，会把整套键盘和它的布局引擎留在进程里，见 `KeyboardInputView`（#10944）。
  override func loadView() {
    view = KeyboardInputView()
  }

  /// UIKit 总在主线程上释放视图控制器，所以这里可以按主线程执行。根视图和整棵键盘视图随控制器一起释放，不用在这里摘。
  deinit {
    MainActor.assumeIsolated {
      topBandCoordinator?.handleViewWillDisappear()
      // 会话随桥一起销毁；释放时还持着会话，说明它跳过了 `viewWillDisappear`，在那之前锁一直在手上（#10634）。
      if sessionPrepared, session.holdsSession { DiagnosticLog.shared.write("controller_released session_held=1") }
    }
  }

  override func viewDidLoad() {
    super.viewDidLoad()
    registerForTraitChanges([UITraitUserInterfaceStyle.self, UITraitHorizontalSizeClass.self]) {
      (controller: KeyboardViewController, previous: UITraitCollection) in controller.refreshTraits(previous)
    }
    // 先准备会话的选项（`sessionMemory` 随之读数），再读数做别的：与 `sessionMemory` 之差是 `loadView` 的开销，与下面 `keyboard_built` 之差是建键盘界面的开销。
    _ = sessionMemory
    let loadedMemory = DiagnosticLog.MemorySample.current()
    translations.onArrival = { [weak self] in self?.renderCandidateStrip() }
    // 方案以共享文档为准。会话在本控制器创建时已经同步读过一次文档，先把其中记的方案抄进 App Group 镜像再按镜像行事，不额外读盘；否则在 `viewWillAppear` 的后台重载回来之前，键盘会先按镜像里的旧方案（比如双拼）画出来并开始接收按键。
    InputSchemePreference.mirror(session.sharedPreferences)
    TouchShuangpinLayoutPreference.mirror(session.sharedPreferences)
    TouchWubiLayoutPreference.mirror(session.sharedPreferences)
    TouchKeyLayoutStyle.mirror(session.sharedPreferences)
    TouchBackspaceSyllablePreference.mirror(session.sharedPreferences)
    keyLayoutStyle = TouchKeyLayoutStyle.mirrored
    NineKeySwipeDigits.mirror(session.sharedPreferences)
    nineKeySwipeDigits = NineKeySwipeDigits.mirrored
    // 输入习惯（学习、调频、离线释义、候选翻译与语言）同理以文档为准。镜像里没写过释义开关时读作开启，而文档默认关闭（`candidate_english_gloss` 是 opt-in）；不先抄过来，下面按镜像算出的顶栏会多留一行释义，键盘高 4pt，等后台重载把文档抄进镜像后又缩回去，文档没有更新时重载不抄，就一直按镜像显示释义。
    InputHabitPreference.mirror(InputHabitPreference.settings(in: session.sharedPreferences))
    shuangpinLayout = TouchShuangpinLayoutPreference.layout
    wubiLayout = TouchWubiLayoutPreference.layout
    inputScheme = InputSchemePreference.scheme
    isChineseMode = ImeModeMemoryPreference.startsInChinese(fallback: Self.startsInChinese(session.sharedPreferences))
    appliedCharacterWidth = CharacterWidthPreference.value(in: session.sharedPreferences)
    setFullWidthInput(CharacterWidthPreference.startsFullwidth(in: session.sharedPreferences))
    appliedChinesePunctuation = Self.sharedChinesePunctuation(session.sharedPreferences)
    chinesePunctuation = appliedChinesePunctuation
    synchronizeAICredential()
    synchronizeOnlineCandidatePreference()
    applyKeyboardAppearance()
    // 隐私模式要在诊断日志配置之前读出来：开着时日志一行也不写，包括下面这行。
    incognito = KeyboardPrivacyPreference.incognito
    readGesturePreferences()
    configureDiagnosticLog()
    DiagnosticLog.forwardHostLines()
    DiagnosticLog.shared.write("keyboard_loaded full_access=\(hasFullAccess ? 1 : 0) idiom=\(UIDevice.current.userInterfaceIdiom == .pad ? "pad" : "phone") base=\(DiagnosticLog.MemorySample.mebibytes(launchMemory.footprint)) session=\(DiagnosticLog.MemorySample.mebibytes(sessionMemory.footprint)) \(loadedMemory.fields)")
    if session.initializationFailed { DiagnosticLog.shared.write("runtime_initialization_failed") }
    // 音标表在不在决定顶栏多不多留一行，第一帧之前就要知道。
    refreshPronunciationTable()
    glossLineCount = currentGlossLines()
    // 简繁与方案同理以共享文档为准：先把会话创建时读到的文档里记的字形抄进镜像，否则在后台重载回来之前（文档没有更新时它根本不会抄），键盘按镜像里的旧字形转换上屏文字。
    ChineseOutputPreference.mirror(session.sharedPreferences)
    usesTraditionalOutput = ChineseOutputPreference.usesTraditional
    oneHandedMode = KeyboardLayoutPreference.oneHanded
    oneHandedSidePanel = TouchOneHandedSidePanel(in: session.sharedPreferences)
    readToolbarPreferences()
    _ = applyInputScheme()
    applyLearningPreferences()
    view.backgroundColor = MetasequoiaTheme.keyboardBackground
    configureTopBandCoordinator()
    skinBackdropClipContainer.translatesAutoresizingMaskIntoConstraints = false
    skinBackdropClipContainer.backgroundColor = .clear
    skinBackdropClipContainer.isUserInteractionEnabled = false
    skinBackdropClipContainer.isAccessibilityElement = false
    skinBackdropClipContainer.clipsToBounds = true
    view.insertSubview(skinBackdropClipContainer, at: 0)
    skinBackdrop.translatesAutoresizingMaskIntoConstraints = false
    skinBackdropClipContainer.addSubview(skinBackdrop)
    let backdropTop = skinBackdrop.topAnchor.constraint(equalTo: skinBackdropClipContainer.topAnchor)
    skinBackdropTopConstraint = backdropTop
    NSLayoutConstraint.activate([
      skinBackdropClipContainer.leadingAnchor.constraint(equalTo: view.leadingAnchor),
      skinBackdropClipContainer.trailingAnchor.constraint(equalTo: view.trailingAnchor),
      skinBackdropClipContainer.topAnchor.constraint(equalTo: view.topAnchor),
      skinBackdropClipContainer.bottomAnchor.constraint(equalTo: view.bottomAnchor),
      skinBackdrop.leadingAnchor.constraint(equalTo: skinBackdropClipContainer.leadingAnchor),
      skinBackdrop.trailingAnchor.constraint(equalTo: skinBackdropClipContainer.trailingAnchor),
      backdropTop,
      skinBackdrop.bottomAnchor.constraint(equalTo: skinBackdropClipContainer.bottomAnchor),
    ])
    installKeyboard()
    let height = view.heightAnchor.constraint(equalToConstant:
      preferredKeyboardHeight + CGFloat(KeyboardLayoutPreference.heightAdjustment))
    height.priority = .init(999)
    height.identifier = "keyboardHeight"
    height.isActive = true
    keyboardHeightConstraint = height
    updatePreferredKeyboardHeight()
    updateReturnKey()
    updateSpaceKeyTitle()
    // installKeyboard builds the candidate strip before the letter rows exist, so the hints the
    // scheme button gathered there have not reached any key yet.
    updateLetterCaseControls()
    updateCandidateStrip(preedit: "", candidates: [])
    // `installKeyboard` 刚按当前皮肤造完并装饰好所有可见按键；这里只刷背景、顶栏与回车样式，跳过对刚建按键的整棵重涂，真正的进窗补走交给 `viewIsAppearing`。
    applyKeyboardSkin(recolorBuiltKeys: false)
    synchronizeInputContext()
    synchronizeReplyKeyboard()
    // The host going to the background may end the extension without a viewWillDisappear.
    NotificationCenter.default.addObserver(
      self, selector: #selector(flushStatistics), name: .NSExtensionHostWillResignActive, object: nil)
    // 切到别的应用也是离开键盘调整的一种方式，与收起键盘一样按确认保存。
    NotificationCenter.default.addObserver(
      self, selector: #selector(saveKeyboardAdjustOnResign), name: .NSExtensionHostWillResignActive, object: nil)
    NotificationCenter.default.addObserver(
      self, selector: #selector(handleHostDidBecomeActiveNotification), name: .NSExtensionHostDidBecomeActive, object: nil)
    // 宿主进了后台、扩展随时会被挂起，这时还持着会话就会带着 App Group 里的锁被挂起（#10634）。只记一行，真机验收时据此判断还有没有这条路径。
    NotificationCenter.default.addObserver(
      self, selector: #selector(noteSessionInBackground), name: .NSExtensionHostDidEnterBackground, object: nil)
    NotificationCenter.default.addObserver(
      self, selector: #selector(handlePasteboardChanged), name: UIPasteboard.changedNotification, object: nil)
    DiagnosticLog.shared.write("keyboard_built \(DiagnosticLog.MemorySample.current().fields)")
  }

  override func viewDidAppear(_ animated: Bool) {
    super.viewDidAppear(animated)
    appearedInWindow = view.window != nil
    topBandCoordinator?.handleViewDidAppear()
    // 到这里键盘已经画出第一帧，视图的位图缓冲和皮肤图片都已分配；`keyboard_built` 之前的几行量不到这部分。
    DiagnosticLog.shared.write("keyboard_shown \(DiagnosticLog.MemorySample.current().fields)")
    // UIKit may publish the document identifier and keyboard type one run-loop turn after the
    // extension appears. Refresh the first frame once those host traits are available.
    DispatchQueue.main.async { [weak self] in
      guard let self else { return }
      // Do not let a delayed proxy callback cancel text typed between appearance and this turn.
      // The next keyboard activation retries synchronization if the host withheld its identifier.
      guard !self.hasComposition else { return }
      self.synchronizeInputContext()
      self.synchronizeInputSchemePreference()
      self.updateLanguageModeButton()
      self.updateLetterCaseControls()
      // 邮箱后缀不是候选条底下的内容，由 `updateCandidateStrip` 按这时的上文重新决定给不给。
      // 重画的是同一份会话候选时，上屏后联想的标记跟着留下，关闭键和展开键不因这次重画消失。
      self.updateCandidateStrip(preedit: self.visiblePreedit,
                                candidates: self.visibleEmailSuffixes.isEmpty ? self.visibleCandidates : [],
                                prediction: self.visibleCandidatesArePrediction)
      self.systemLexicon.loadIfStale(from: self)
    }
    prepareKeyFeedback()
    // 首帧提交后再异步预热 CoreHaptics 引擎与高频按键播放器，既不拖慢首帧，也消除第一键的马达冷启动延迟。
    if hapticsEnabled {
      DispatchQueue.main.async { [weak self] in
        guard let self, self.isPresented, self.hapticsEnabled else { return }
        self.hapticsEngine.warmUp(profile: self.hapticProfile)
      }
    }
    // 收起之后才到的 `viewDidAppear` 不再开始维护：`viewWillDisappear` 已经停了定时器、放了锁，这里再开一轮会把锁重新取回来，而键盘已经不在屏幕上。
    guard isPresented else { return }
    // 出现时先跑一轮词库维护，不必等两秒的定时器：两份队列文件在后台读，个人词库只在有待应用的编辑、设置页要求刷新或上次列出已超过 15 分钟（`PersonalDictionaryStore.listingLifetime`）时才同步，快照版本照常按 `DictionarySnapshotWorker.idleVersionPollInterval`（已有版本、没有活动请求时一分钟）节流。以前这里每次出现都在主线程上强制同步一次个人词库、强制重算一次词库版本，没有任何变化时也要读写共享文件、查询引擎。
    startIdleMaintenance()
    personalDictionaryTimer?.invalidate()
    personalDictionaryTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
      MainActor.assumeIsolated { self?.maintenanceTick() }
    }
  }

  /// 两秒一轮的定时器。先看键盘还在不在窗口里：宿主应用被结束时扩展进程留着，控制器收不到 `viewWillDisappear`、`viewDidDisappear`，也收不到 `NSExtensionHostDidEnterBackground`，键盘视图的 `didMoveToWindow` 也不来，只是视图已经不在任何窗口里（#10910，模拟器的系统键盘里量到的）。不处理的话会话和这个定时器一直在，App Group 里的锁带进挂起（#10634 的同一条路径），所以这时按收起处理，走 `viewWillDisappear` 的全套，定时器随之停掉。宿主再拉起键盘时系统新建控制器，会话照常在 `viewWillAppear` 里重建。
  private func maintenanceTick() {
    if isPresented && appearedInWindow && view.window == nil {
      DiagnosticLog.shared.write("keyboard_window_lost")
      viewWillDisappear(false)
      viewDidDisappear(false)
      return
    }
    startIdleMaintenance()
  }

  /// 异步首键或后台会话恢复尚未完成时也在输入/准备窗口内；词间的短暂停顿不触发同步权限和词库维护。
  private var idleForMaintenance: Bool {
    isPresented && !hasComposition && !isInLocalMode && !session.hasPendingCharacters && !session.isResumingSession
      && ProcessInfo.processInfo.systemUptime - lastKeyTouchTime >= 0.3
  }

  /// 两秒一轮的词库维护。读两份共享文件放到后台，主线程只在读完、并且仍然空闲时做真正要做的同步；通常两边都无事可做，主线程这一轮只读一次完全访问权限。
  private func startIdleMaintenance() {
    guard idleForMaintenance, !idleMaintenance.isRunning else { return }
    let fullAccess = hasFullAccess
    guard fullAccess else {
      // 没有完全访问时个人词库不同步，快照工作者停下并归还租约，两边都不读共享目录。
      snapshotWorker.tick(idle: true, fullAccess: false)
      return
    }
    idleMaintenance.start(readSnapshotState: snapshotWorker.stateReader()) { [weak self] outcome in
      // 后台读文件期间用户可能已经开始输入：这一轮让给按键，下一次定时器再来。
      guard let self, self.idleForMaintenance else { return }
      switch outcome.personalDictionary {
      case .success(true): self.synchronizePersonalDictionary(force: false, fullAccess: fullAccess)
      case .success(false): break
      case .failure(let error): self.showDiagnostic(error.localizedDescription)
      }
      self.snapshotWorker.tick(idle: true, fullAccess: fullAccess, prefetched: outcome.snapshotState)
    }
  }

  override func viewWillAppear(_ animated: Bool) {
    super.viewWillAppear(animated)
    candidateCanvasActive = true
    isPresented = true
    // 不清候选皮肤的请求键：键里已有皮肤 id、明暗、主题和清单的修改时间与大小，皮肤真的换了照样重新加载。以前这里每次出现都清掉它，跟随桌面候选皮肤的用户每次出现都要丢掉快照、在后台把整包图片重新读一遍解一遍，候选条先退回配色再换回皮肤。
    InputSchemePreference.refreshResourceAvailabilityAsync { [weak self] changed in
      guard let self, changed, self.isPresented else { return }
      self.synchronizeInputSchemePreference()
    }
    // 进程可能跨过换季或应用主题的改动；在下面任何地方解析皮肤之前先刷新。变了就重新解析主题，让末尾的 `applyKeyboardSkin` 给按键换上新的颜色实例：按键进窗口时已按旧季节解析过同一批动态色，同一个实例再设一次 UIButton 不会重新解析。
    let seasonChanged = KeyboardTheme.refreshSeason()
    if seasonChanged { KeyboardTheme.reload(session.sharedPreferences, dark: drawsDark) }
    incognito = KeyboardPrivacyPreference.incognito
    oneHandedMode = KeyboardLayoutPreference.oneHanded
    if adjustOverlay == nil {
      keyboardPlacement = KeyboardLayoutPreference.placement
      applyKeyboardPlacement()
    }
    topBandCoordinator?.syncHostStripBeforeLayout()
    if adjustOverlay == nil {
      updatePreferredKeyboardHeight()
    }
    readToolbarPreferences()
    readGesturePreferences()
    refreshQuickPasteShortcut(deferUncachedXPC: true)
    applyOneHanded()
    // 隐私模式和输入框都可能在两次出现之间变了，日志开不开要重新判断。
    configureDiagnosticLog()
    DiagnosticLog.shared.write("focus_in \(DiagnosticLog.MemorySample.current().fields)")
    // 新的编辑会话不欠任何回调，上一次出现时留下的回声窗口不能延续到这里。
    ownEditEcho.reset()
    inlineMarkedText = ""
    if schemePicker != nil { closeKeyboardPicker() }
    // 先把本机上下文、方案和学习偏好记在桥上（会话挂起时零 FFI 往返），随后建出来的会话一次带上全部最新状态。
    // 上下文同步与布局样式镜像读取放在 `updateKeyboardLayoutIfNeeded` 之前，确保切完设置返回键盘首帧即生效。
    synchronizeInputContext()
    keyLayoutStyle = TouchKeyLayoutStyle.mirrored
    updateKeyboardLayoutIfNeeded()
    synchronizeInputSchemePreference()
    if adjustOverlay == nil {
      updatePreferredKeyboardHeight()
    }
    topBandCoordinator?.pushHeightOnViewWillAppear()
    synchronizeChineseOutputPreference()
    applyLearningPreferences(force: true, deferPronunciationDiskCheck: true)
    refreshPronunciationTableAsync()
    _ = synchronizeTranslationRoute()
    synchronizeOnlineCandidatePreference()
    glideTypingEnabled = KeyboardLayoutPreference.glideTyping
    bilingualGlideEnabled = KeyboardLayoutPreference.bilingualGlide
    candidateTransitionStyle = CandidateTransitionPreference.style
    let latestSelectionConfig = resolvedCandidateSelectionConfig(for: activeSkin)
    let latestSpellingSelectionConfig = SpellingSelectionPreference.current
    if latestSelectionConfig != candidateSelectionConfig || latestSpellingSelectionConfig != spellingSelectionConfig {
      candidateSelectionConfig = latestSelectionConfig
      spellingSelectionConfig = latestSpellingSelectionConfig
      candidateButtonStyleRevision &+= 1
      updateShortcutButtons()
    }
    #if GLIDE_ENGINE_LINKED
    if (!glideTypingEnabled || GlideEnginePreference.choice != .glidebeam) && GlideBeamEngine.shared.isReady {
      GlideBeamEngine.shared.releaseForMemoryPressure()
    }
    #endif
    // 完全访问和按键音开关都可能在两次出现之间变了；包先按会话手上的文档开始加载，重读之后选择变了再换。
    synchronizeKeySoundPack()
    let rebuildsSession = session.dictionarySessionSuspended
    appGroupLockActivity.begin { [weak self] in self?.releaseLocksBeforeSuspension() }
    let resumeStart = ProcessInfo.processInfo.systemUptime
    if resumesSessionAsynchronously && rebuildsSession {
      // 真机扩展上在后台输入线程重建会话，避免阻塞键盘滑出的第一帧；抢跑按键会排在同一输入线程之后顺序执行。
      session.resumeDictionarySessionAsync { [weak self] result in
        guard let self, self.isPresented else { return }
        switch result {
        case .success:
          self.finishDictionarySessionResumed(rebuildsSession: true, resumeStart: resumeStart)
          if self.appearedInWindow { self.startIdleMaintenance() }
        case .failure(let error):
          DiagnosticLog.shared.write("dictionary_resume_failed")
          self.showDiagnostic(error.localizedDescription)
        }
      }
    } else {
      do {
        try session.resumeDictionarySession()
        finishDictionarySessionResumed(rebuildsSession: rebuildsSession, resumeStart: resumeStart)
      } catch {
        DiagnosticLog.shared.write("dictionary_resume_failed")
        showDiagnostic(error.localizedDescription)
      }
    }
    candidateGlossEpoch &+= 1
    candidateGlossRequestedGeneration = nil
    translations.cancel()
    onlineCandidates.cancel()
    renderCandidateStrip()
    scheduleCandidateGlosses()
    // 换了季节必须整棵重新换装（见上面 `refreshSeason` 的注释）；否则只在皮肤变了时才在这里重走按键树，trait 和窗口外建过的按键留给 `viewIsAppearing`。
    applyKeyboardSkin(onlyIfChanged: !seasonChanged)
    synchronizeReplyKeyboard()
    startCountingKeyPresses()
  }

  /// 会话重建完成后的统一收尾：记录耗时、刷新双拼键面提示并异步重读共享偏好文档。
  private func finishDictionarySessionResumed(rebuildsSession: Bool, resumeStart: TimeInterval) {
    if rebuildsSession {
      DiagnosticLog.shared.write("dictionary_resumed ms=\(Self.elapsedMilliseconds(since: resumeStart))")
      // 第一次出现之前会话还不在（#10634），`viewDidLoad` 里取到的键面提示表是空的；会话建好了再取一次。以后每次出现重建的会话方案不变，表相同，不重画。
      refreshShuangpinKeyHints()
      updateLetterCaseControls()
      // 异步恢复期间 UIKit 的 `textDidChange` 因 `dictionarySessionSuspended` 早退，会话就绪后补一次光标前上文同步。
      syncSurroundingContext()
    }
    // The Tauri settings app writes the shared PreferencesStore rather than the
    // legacy App Group UserDefaults used by the old SwiftUI settings page.
    // Reload it off-thread so a fuzzy-pinyin change is visible the next time
    // the keyboard appears without blocking UIKit's input lifecycle.
    session.reloadSharedPreferences { [weak self] loaded in
      guard let self else { return }
      // Not applied also covers a document no newer than the one the session has, which is not a failure.
      guard loaded else { DiagnosticLog.shared.write("preferences_not_applied"); return }
      self.configureDiagnosticLog()
      DiagnosticLog.shared.write("preferences_applied \(DiagnosticLog.MemorySample.current().fields)")
      // A candidate skin, theme or colour synced from the desktop arrives with the document.
      self.refreshCandidatePalette()
      self.applyKeyboardAppearance()
      let translationSettingsChanged = self.synchronizeSharedTouchPreferences()
      self.synchronizeCharacterWidth()
      self.synchronizeChinesePunctuation()
      self.synchronizeAICredential()
      self.synchronizeOnlineCandidatePreference()
      self.synchronizeChineseOutputPreference()
      self.applyLearningPreferences()
      self.synchronizeKeySoundPack()
      let translationRouteChanged = self.synchronizeTranslationRoute()
      if translationSettingsChanged || translationRouteChanged {
        self.translations.cancel()
        self.requestCandidateTranslations()
      }
      // The local-mode menu follows the modes the settings app leaves on.
      self.updatePreeditButton()
    }
  }

  /// 到这里视图已经进了窗口、trait 也定了，而第一帧还没画。`viewWillAppear` 时视图通常还不在窗口里：在那里按 trait 和「有按键在窗口外装饰过」判断，`viewDidLoad` 留下的标记会让第一次出现再整棵走一遍，在窗口外走完又把标记留给下一次，每次出现都是完整换装。所以这两项在这里判断，只有确实要补的时候才换装。
  override func viewIsAppearing(_ animated: Bool) {
    super.viewIsAppearing(animated)
    if keySkinNeedsWindowPass || appliedKeySkin != activeSkin
      || appliedKeySkinTraits != traitCollection || appliedLokeyKeycapStyle != usesLokeyKeycapStyle {
      applyKeyboardSkin()
    }
    if adjustOverlay == nil {
      updatePreferredKeyboardHeight()
    }
    topBandCoordinator?.handleViewIsAppearing()
  }

  /// 诊断日志里的耗时：从 `start`（`systemUptime`）到现在的整毫秒数。
  private static func elapsedMilliseconds(since start: TimeInterval) -> Int {
    Int(((ProcessInfo.processInfo.systemUptime - start) * 1000).rounded())
  }

  /// iOS ends a keyboard extension that keeps using too much memory, so a warning is worth a line when a report says the keyboard vanished.
  override func didReceiveMemoryWarning() {
    super.didReceiveMemoryWarning()
    DiagnosticLog.shared.write("memory_warning \(DiagnosticLog.MemorySample.current().fields)")
    // 收到警告后仍占着可选面板、释义结果或引擎候选缓存的键盘扩展很快会被系统结束。能重建的都丢掉，正在进行的组字和会话保留。
    closeKeyboardPicker()
    closeKeyboardService()
    handwritingView?.deactivate()
    if let panel = handwritingView, panel.isHidden {
      keyColumn.removeArrangedSubview(panel)
      panel.removeFromSuperview()
      (keyboardRoot as? KeyAreaStackView)?.gapRoutingExclusions.removeAll { $0 === panel }
      handwritingView = nil
      keyColumn.updateConstraintsIfNeeded()
    }
    snapshotWorker.stop()
    // 内存紧张时裁剪多余声道，保留自定义按键音不退回系统音；同时停掉 CoreHaptics、清空按键预览池与音标缓存。
    keySounds.trimVoicesForMemoryPressure()
    hapticsEngine.stop()
    KeyboardKeyButton.clearCachesForMemoryPressure()
    touchOffsetTrainer.flush()
    invalidateCandidatePronunciations()
    #if GLIDE_ENGINE_LINKED
    if glideActive {
      glideEngineReleasePending = true
    } else {
      glideEngineReleasePending = false
      GlideBeamEngine.shared.releaseForMemoryPressure()
    }
    #endif
    Self.cachedQuickPasteChangeCount = nil
    Self.cachedQuickPastePreview = nil
    candidateGlossEpoch &+= 1
    candidateGlossRequestedGeneration = nil
    translations.clearCacheForMemoryPressure()
    onlineCandidates.cancel()
    // 引擎清缓存后会为当前组字重查一遍候选（`reset_cache` 末尾的 `refresh_candidates`），返回的快照才是此后点选序号所对应的列表。组字中清缓存却丢掉快照，候选条和引擎是否一致就只能靠重查碰巧排出同样的结果；照「清除候选缓存」那样重画，又要在内存最紧的时候重查词图、重置候选条。组字中的缓存多半正是这次组字要用的行，清掉马上又查回来，省不下多少。所以没有组字时当场清：这时引擎没有候选，候选条上的英文联想和手写结果不归引擎管，快照里没有要画的东西；组字中只记下来，等这次组字结束（上屏或取消）时由 `render` 补清，长句组字攒下的缓存不会一直留到下一次空闲时的警告。
    let engineCache: String
    if hasComposition {
      engineCacheResetPending = true
      engineCache = "deferred"
    } else {
      engineCacheResetPending = false
      _ = session.resetCache()
      engineCache = "reset"
    }
    let trimLevel: MemoryPressureLevel = hasComposition ? .moderate : .critical
    session.trimMemory(level: trimLevel.rawValue)
    memoryPressureManager.noteExternalTrim(level: trimLevel, now: ProcessInfo.processInfo.systemUptime)
    ResolvedTheme.clearCacheForMemoryPressure()
    candidateCanvasEpoch &+= 1
    candidateCanvasRequestKey = nil
    candidateCanvasSkin = nil
    candidatePalette = currentCandidatePalette()
    applyCandidateAppearance()
    DiagnosticLog.shared.write("memory_released engine_cache=\(engineCache) \(DiagnosticLog.MemorySample.current().fields)")
  }

  /// 补上组字中那次内存警告没清的引擎缓存。只在组字刚结束时由 `render` 调用：引擎这时没有候选，清缓存返回的快照没有要画的东西，丢掉它和空闲时的警告是同一个道理。
  private func releaseDeferredEngineCache() {
    guard !hasComposition else { return }
    if engineCacheResetPending {
      engineCacheResetPending = false
      _ = session.resetCache()
      DiagnosticLog.shared.write("engine_cache_reset \(DiagnosticLog.MemorySample.current().fields)")
      return
    }
    guard sessionPrepared else { return }
    let sample = DiagnosticLog.MemorySample.current()
    guard let level = memoryPressureManager.recommendedProactiveLevel(
      footprintBytes: sample.footprint,
      availableBytes: sample.available,
      now: ProcessInfo.processInfo.systemUptime
    ) else { return }
    session.trimMemory(level: level.rawValue)
    if level >= .moderate {
      KeyboardKeyButton.clearCachesForMemoryPressure()
      keySounds.trimVoicesForMemoryPressure()
    }
    if level >= .critical {
      #if GLIDE_ENGINE_LINKED
      if !glideActive {
        GlideBeamEngine.shared.releaseForMemoryPressure()
      }
      #endif
    }
  }

  /// `diagnostic_log.server` 开着时让诊断日志写到共享目录，关掉后停写；隐私模式和凭据输入框里同样停写（`KeyboardPrivacyGate` 的 `diagnosticLog`）。
  private func configureDiagnosticLog() {
    let preferences = session.sharedPreferences ?? MetasequoiaInputSessionBridge.loadSharedPreferences()
    diagnosticLogSuppressed = !privacyGate.allows(.diagnosticLog)
    let directory = session.stateDirectory ?? MetasequoiaInputSessionBridge.sharedStateDirectory
    let enabled = DiagnosticLog.isEnabled(in: preferences) && !diagnosticLogSuppressed
    DiagnosticLog.shared.configure(directory: directory, enabled: enabled)
    let traceEnabled = NineKeyGlideTraceRecorder.isPreferenceEnabled && !diagnosticLogSuppressed
    NineKeyGlideTraceRecorder.shared.configure(directory: directory, enabled: traceEnabled)
    // 键位几何的调试导出跟着诊断日志开关走（#10018）；刚打开时把已注册的那份补写出来，不必等布局再变。
    keyGeometryExportDirectory = enabled && directory.hasPrefix("/")
      ? URL(fileURLWithPath: directory, isDirectory: true).appendingPathComponent("debug", isDirectory: true) : nil
    exportKeyGeometry()
  }

  /// 读取本机手势开关；字母键和根手势使用缓存，按键时不再读 App Group。
  private func readGesturePreferences() {
    // 读取本机手势开关；精简版已移除内置语音输入，长按空格始终用于移动光标。
    let spaceVoice = false
    let spaceVoiceChanged = spaceVoice != spaceVoiceEnabled
    spaceVoiceEnabled = spaceVoice
    swipeSymbolsEnabled = KeyboardLayoutPreference.swipeSymbols
    swipeSymbolsDirection = KeyboardLayoutPreference.swipeSymbolsDirection
    let letterCornerHints = KeyboardLayoutPreference.letterCornerHints
    let letterCornerHintsChanged = letterCornerHints != letterCornerHintsEnabled
    letterCornerHintsEnabled = letterCornerHints
    cursorSwipeEnabled = KeyboardLayoutPreference.cursorSwipe
    if !cursorSwipeEnabled { endKeyboardCursorSwipe() }
    keyboardCursorPan.isEnabled = cursorSwipeEnabled
    touchTargetTolerance = KeyboardLayoutPreference.touchTargetTolerance
    adaptiveTouchOffsetEnabled = KeyboardLayoutPreference.adaptiveTouchOffset
    spaceCursorSensitivity = KeyboardLayoutPreference.spaceCursorSensitivity
    boardSwipeDismissEnabled = KeyboardLayoutPreference.boardSwipeDismiss
    boardSwipeDismissPan.isEnabled = boardSwipeDismissEnabled
    spaceSwipeCandidateEnabled = KeyboardLayoutPreference.spaceSwipeCandidate
    if !spaceSwipeCandidateEnabled {
      cancelSpaceCandidateSwipe(clearSelection: true)
      cancelNineKeySpellingSwipe()
    }
    if touchOffsetTrainer === TouchOffsetTrainer.shared {
      touchOffsetTrainer.reload()
    }
    if let root = keyboardRoot as? KeyAreaStackView {
      root.touchTargetTolerance = touchTargetTolerance
    }
    for letter in letterButtons {
      (letter.button as? KeyboardKeyButton)?.swipesCornerHint = swipeSymbolsEnabled
      (letter.button as? KeyboardKeyButton)?.cornerHintSwipeDirection = swipeSymbolsDirection
    }
    for space in spaceKeys {
      space.configuration?.contentInsets = .zero
      space.titleLabel?.adjustsFontSizeToFitWidth = true
      space.titleLabel?.minimumScaleFactor = Self.narrowFunctionLabelScale
      space.accessibilityHint = Self.spaceAccessibilityHint(voice: spaceVoiceEnabled)
      space.accessibilityCustomActions = spaceAccessibilityActions()
    }
    // 空格键上的麦克风跟着长按空格语音走：从设置 App 改完切回键盘时立刻换键面（#10143）。键盘还没建好时（`viewDidLoad` 里第一次读）由建完后的那次 `updateSpaceKeyTitle` 画。
    if spaceVoiceChanged && !spaceKeys.isEmpty { updateSpaceKeyTitle() }
    // 从设置 App 切回键盘时已经画好的字母键当场收起或画回角标；`LetterCaseInputs` 带着这一位，键面会重写。
    if letterCornerHintsChanged { updateLetterCaseControls() }
  }

  /// 空格键的 VoiceOver 提示：语音关闭时，长按空格改为移动光标。
  private static func spaceAccessibilityHint(voice: Bool) -> String {
    voice ? "轻点输入空格或选词，左右滑动移动光标，按住说话，松开上屏" : "轻点输入空格或选词，左右滑动或长按移动光标"
  }

  override func selectionWillChange(_ textInput: UITextInput?) {
    super.selectionWillChange(textInput)
    if !ownEditEcho.isEcho(at: ProcessInfo.processInfo.systemUptime) {
      englishCorrectionRejectedPrefix = ""
      clearUndoDeleteShortcut()
      glideUndoTracker.clearAll()
      englishTypingAssist.clearAll()
    }
    replyModel.invalidateContext()
    handwritingView?.clear()
    closeKeyboardService()
  }

  override func textWillChange(_ textInput: UITextInput?) {
    super.textWillChange(textInput)
    replyModel.invalidateContext()
    handwritingView?.clear()
    closeKeyboardService()
    // 自己改动的回声：那次改动之后的组字仍是当前的组字。
    if ownEditEcho.isEcho(at: ProcessInfo.processInfo.systemUptime) { return }
    clearUndoDeleteShortcut()
    glideUndoTracker.clearAll()
    lastEnglishGlideWord = nil
    nineKeyLastGlideUndo = nil
    englishTypingAssist.clearAll()
    lastChosenNineKeySpelling = nil
    clearNineKeyQuickSymbols(refreshStrip: true)
    // 会话在键盘出现前或收起后没有组字可结束；异步恢复尚在进行且没有抢跑按键时也不去问尚未就绪的句柄。
    guard !session.dictionarySessionSuspended || session.hasPendingCharacters else { return }
    session.flushPendingCharacters()
    flushDeferredInputSnapshot()
    inputDeliveryEpoch &+= 1
    englishCorrectionRejectedPrefix = ""
    resetLetterCaseState()
    // With 行内预编辑 the host already holds the letters: moving the caret out of marked text makes them ordinary text, and clearing the field removes them. Committing the composition as well would write it a second time, so the engine lets it go instead.
    if !inlineMarkedText.isEmpty {
      inlineMarkedText = ""
      textDocumentProxy.unmarkText()
      noteOwnEdit()
      render(discardComposition())
      return
    }
    // 上屏后联想还在时，外部移动光标或改了文字：在同一个会话上重新获得焦点，清掉联想，也切断个人词序与重排的上下文，随后选中的词不会记成旧位置的后续词（与 Android 一样）。结束组字只清建议，保留已上屏的词序，代替不了它。
    if enginePrediction {
      render(session.refocus())
      return
    }
    // A genuine host-initiated change — the caret moved, the field was cleared, the document was
    // swapped. Commit what is composed rather than discarding it, the way macOS commits on every
    // automatic boundary.
    render(session.finishComposition())
  }

  /// 键盘放弃组字时发 MSIME_CANCEL。就地组字的方案第一次取消可能只退一步（msime_client.h）：关闭韩语汉字列表或注音列表，或把越南语单词、藏文音节退回原始按键（藏文是威利原文）。第二次取消再丢掉剩下的内容，否则 Engine 里会一直留着组字，而宿主已经把它当作输入的文字。
  private func discardComposition() -> MetasequoiaInputSnapshot {
    let inPlace = composesInPlace
    let snapshot = session.cancel()
    return inPlace && !snapshot.preedit.isEmpty ? session.cancel() : snapshot
  }

  override func textDidChange(_ textInput: UITextInput?) {
    super.textDidChange(textInput)
    let document = KeyboardHostContext.documentIdentifier(for: textDocumentProxy)
    if let previous = asynchronousInputDocument, previous != document {
      inputDeliveryEpoch &+= 1
      session.flushPendingCharacters()
      flushDeferredInputSnapshot()
      render(discardComposition())
      asynchronousInputDocument = document
      // 换了输入框就是上一个失焦了：攒着的上屏这时写出，不等键盘收起。
      flushTypingStatistics()
    }
    // 键盘调整开着时换输入框，同样按确认保存并关掉遮罩。拿打开时记下的输入框比，没打过字也能发现。
    if adjustOverlay != nil, let document, document != adjustDocument {
      closeKeyboardAdjust()
    }
    // 换了输入框，释义卡片对应的候选已经不属于眼前这个输入框。
    if glossCard != nil, document != glossCardDocument { closeGlossCard() }
    if let undo = undoDeleteRecord, undo.document != document { clearUndoDeleteShortcut() }
    if let commitUndo = chineseCommitUndo, commitUndo.document != document { chineseCommitUndo = nil }
    commitLearningUndo.clearIfDocumentChanged(document)
    synchronizeInputContext()
    syncSurroundingContext()
    // 宿主可能把焦点换到了凭据输入框，诊断日志跟着当前输入框开关；只在闸门的判断变了时重新配置，不必每次按键都去读偏好。
    if privacyGate.allows(.diagnosticLog) == diagnosticLogSuppressed { configureDiagnosticLog() }
    updateReturnKey()
    updateAutomaticCapitalization()
    synchronizeReplyKeyboard()
    refreshEmailSuffixes()
  }

  override func selectionDidChange(_ textInput: UITextInput?) {
    super.selectionDidChange(textInput)
    cancelCursorSwipeIfDocumentChanged()
    syncSurroundingContext()
    // 光标移到了 `xxx@` 后面，或者从那里移开。
    refreshEmailSuffixes()
    // 空闲态光标回点英文单词末尾或框选 1–4 字汉字时，触发对应同音/纠错重选。
    refreshReconversionCandidates()
  }

  /// 在空闲态把光标前文档文本同步到引擎重排上下文，密码框或隐私场景下清零。
  private func syncSurroundingContext(explicitBeforeCursor: String? = nil) {
    guard !hasComposition, !session.dictionarySessionSuspended else { return }
    if textDocumentProxy.isSecureTextEntry == true || !privacyGate.allows(.typing) {
      session.setSurroundingContext("")
      return
    }
    let before = explicitBeforeCursor ?? InlineCompositionPolicy.contextBefore(
      textDocumentProxy.documentContextBeforeInput,
      marked: inlineMarkedText
    ) ?? ""
    session.setSurroundingContext(before)
  }

  override func viewWillDisappear(_ animated: Bool) {
    super.viewWillDisappear(animated)
    layoutTransitionAnimator.cancelActiveTransition(on: keyColumnContainer)
    topBandCoordinator?.handleViewWillDisappear()
    readAloudSpeaker.stop()
    candidateCanvasActive = false
    isPresented = false
    compositionContainer?.canvasVisible = false
    candidatePanel?.canvasVisible = false
    session.flushPendingCharacters()
    flushDeferredInputSnapshot()
    inputDeliveryEpoch &+= 1
    englishCorrectionRejectedPrefix = ""
    resetLetterCaseState()
    touchOffsetTrainer.flush()
    if sessionPrepared {
      session.trimMemory(level: MemoryPressureLevel.light.rawValue)
      memoryPressureManager.noteExternalTrim(level: .light, now: ProcessInfo.processInfo.systemUptime)
    }
    DiagnosticLog.shared.write("focus_out")
    replyModel.setText("")
    // 回复面板是工具，键盘收起时跟其他面板一起关掉，下次出现回到原来的键盘。
    closeReplyKeyboard()
    handwritingView?.deactivate()
    snapshotWorker.stop()
    candidateGlossEpoch &+= 1
    candidateGlossRequestedGeneration = nil
    translations.cancel()
    onlineCandidates.cancel()
    closeKeyboardService()
    candidateGlossTimer?.invalidate()
    candidateGlossTimer = nil
    personalDictionaryTimer?.invalidate()
    personalDictionaryTimer = nil
    idleMaintenance.cancel()
    closeKeyboardPicker()
    // 键盘收起时还开着键盘调整就按确认保存：调到满意直接收起是最自然的结束方式，与 Android 收起即保存一致。
    closeKeyboardAdjust()
    endKeyboardCursorSwipe()
    cursorMovement.cancel()
    cancelSpaceCandidateSwipe(clearSelection: true)
    cancelNineKeySpellingSwipe()
    spaceHoldMovesCursor = false
    endGlide()
    updateSpaceKeyTitle()
    // Putting the keyboard away used to drop whatever was composed. macOS commits in
    // prepareForDeactivation: for the same reason: the user typed those letters and never asked to
    // throw them away.
    render(session.finishComposition())
    releaseDictionarySession()
    endLockActivityIfReleased()
    ownEditEcho.reset()
    cancelBackspacePress()
    backspaceSwipeSession.cancel()
    clearUndoDeleteShortcut()
    stopGlideLivePreview()
    pendingPreviousStripSnapshot = nil
    pendingLateCandidateRefresh = false
    activeCandidateSelectionIndex = nil
    candidateSelectionPill.isHidden = true
    candidateTransitionAnimator.reset(buttons: candidateStrip.buttons, selectionPill: candidateSelectionPill)
    topStripModeTransitionController.reset(
      shortcutBar: shortcutBar,
      expandControls: [expandDivider, closePredictionButton, expandCandidatesButton]
    )
    candidatePanelTransitionController.reset(sideRailScrollView: spellingScrollView)
    glideUndoTracker.clearAll()
    lastEnglishGlideWord = nil
    nineKeyLastGlideUndo = nil
    englishTypingAssist.clearAll()
    lastChosenNineKeySpelling = nil
    clearNineKeyQuickSymbols(refreshStrip: true)
    diagnosticDismissTimer?.invalidate()
    diagnosticDismissTimer = nil
    keyPressFlushTimer?.invalidate()
    keyPressFlushTimer = nil
    flushStatistics()
    // A reused controller must not count presses on its next appearance until that appearance's isEnabled() answer arrives.
    countsKeyPresses = false
  }

  /// 第二道保险：`viewWillDisappear` 里没能放掉的会话在这里再放一次（已经放掉时什么也不做）。在这之前又来了 `viewWillAppear` 的话键盘还在屏幕上，会话不能动。
  override func viewDidDisappear(_ animated: Bool) {
    super.viewDidDisappear(animated)
    guard !isPresented else { return }
    hapticsEngine.stop()
    keySounds.pauseImmediately()
    releaseDictionarySession()
    endLockActivityIfReleased()
  }

  /// 会话放掉了才结束 expiring activity：放不掉（`dictionary_suspend_failed`）时让它开着，系统要挂起之前还会经 `releaseLocksBeforeSuspension` 再放一次。
  private func endLockActivityIfReleased() {
    guard !session.holdsSession else { return }
    appGroupLockActivity.end()
  }

  /// expiring activity 到期，系统马上要挂起扩展（#10910）。在主线程上同步执行，返回之前放掉 App Group 里的全部锁。还显示着就按收起走 `viewWillDisappear`、`viewDidDisappear` 的全套。iPhone XR 上量到：宿主在时活动不计时；宿主被结束后活动让扩展继续跑，通常由 `maintenanceTick` 在两秒内发现视图不在窗口里、放锁并结束活动；定时器没赶上（主线程被占着、定时器还没起）时，约 25 秒后系统发出到期，走这里。
  private func releaseLocksBeforeSuspension() {
    let start = ProcessInfo.processInfo.systemUptime
    DiagnosticLog.shared.write("suspension_imminent presented=\(isPresented ? 1 : 0) window=\(viewIfLoaded?.window != nil ? 1 : 0) session_held=\(session.holdsSession ? 1 : 0)")
    if isPresented {
      viewWillDisappear(false)
      viewDidDisappear(false)
    } else {
      snapshotWorker.stop()
      idleMaintenance.cancel()
      releaseDictionarySession()
    }
    // 即将被系统挂起时压低后台常驻占用，减少被 Jetsam 强杀后下次唤醒退回完整冷启动的概率。
    keySounds.trimVoicesForMemoryPressure()
    KeyboardKeyButton.clearCachesForMemoryPressure()
    #if GLIDE_ENGINE_LINKED
    GlideBeamEngine.shared.releaseForMemoryPressureSync()
    #endif
    DiagnosticLog.shared.write("suspension_released ms=\(Self.elapsedMilliseconds(since: start)) session_held=\(session.holdsSession ? 1 : 0)")
  }

  /// 销毁引擎会话，放掉它在 App Group 里持着的锁（词库访问租约和下载代次的共享锁）。键盘被系统挂起时还持着这些锁，iOS 以 0xdead10cc 结束扩展（#10634），所以放不掉时不能就此作罢。
  ///
  /// 调用方已经用 `finishComposition` 把组字上屏；还留着组字（个别本地模式和方案的组字不随它结束）时会话拒绝销毁，这时取消剩下的组字再试一次。用户写下的内容已经上屏，取消的只是没上屏的那一截，比扩展连同整个会话被系统结束要好。仍然失败就记一行诊断，真机上据此判断是哪条路径。
  private func releaseDictionarySession() {
    guard !session.dictionarySessionSuspended || session.isResumingSession else { return }
    let suspendStart = ProcessInfo.processInfo.systemUptime
    // 销毁会话时引擎同步写完选词计数和个人上下文，也在主线程上。
    var released = session.suspendDictionarySession()
    if !released {
      DiagnosticLog.shared.write("dictionary_suspend_retry composing=\(hasComposition ? 1 : 0)")
      render(session.cancel())
      released = session.suspendDictionarySession()
    }
    if released {
      DiagnosticLog.shared.write("dictionary_suspended ms=\(Self.elapsedMilliseconds(since: suspendStart))")
    } else {
      DiagnosticLog.shared.write("dictionary_suspend_failed")
    }
  }

  private func installKeyboard() {
    let root = KeyAreaStackView()
    keyboardRoot = root
    root.axis = .vertical
    root.spacing = 7
    root.translatesAutoresizingMaskIntoConstraints = false
    view.addSubview(root)

    // 键盘外框：键盘调整的宽度、水平位置和底部抬高，由 `applyKeyboardPlacement` 设置；没调过时与视图重合。
    view.addLayoutGuide(keyboardFrameGuide)
    keyboardFrameConstraints = [
      keyboardFrameGuide.topAnchor.constraint(equalTo: view.topAnchor),
      keyboardFrameGuide.leadingAnchor.constraint(equalTo: view.leadingAnchor),
      keyboardFrameGuide.trailingAnchor.constraint(equalTo: view.trailingAnchor),
      keyboardFrameGuide.bottomAnchor.constraint(equalTo: view.bottomAnchor),
    ]
    NSLayoutConstraint.activate(keyboardFrameConstraints)
    // 这些常量是设备形态的内边距，由 `applyKeyboardMetrics` 设置；底部贴齐设为 998 并在上方约束最大高度（999），
    // 当宿主给的容器高度高于请求高度时，多余高度不会把按钮排撑大。
    let bottomPull = root.bottomAnchor.constraint(equalTo: keyboardFrameGuide.bottomAnchor)
    bottomPull.priority = .init(998)
    let bottomBound = root.bottomAnchor.constraint(lessThanOrEqualTo: keyboardFrameGuide.bottomAnchor)
    let maxRootHeight = root.heightAnchor.constraint(
      lessThanOrEqualToConstant: expectedKeyboardRootHeight(for: preferredKeyboardHeight))
    maxRootHeight.priority = .init(999)
    keyboardPaddingConstraints = [
      root.topAnchor.constraint(equalTo: keyboardFrameGuide.topAnchor),
      root.leadingAnchor.constraint(equalTo: keyboardFrameGuide.leadingAnchor),
      root.trailingAnchor.constraint(equalTo: keyboardFrameGuide.trailingAnchor),
      bottomPull,
    ]
    keyboardBottomBoundConstraint = bottomBound
    keyboardRootMaxHeightConstraint = maxRootHeight
    NSLayoutConstraint.activate(keyboardPaddingConstraints + [bottomBound, maxRootHeight])

    let candidateStrip = makeCandidateStrip()
    root.addArrangedSubview(candidateStrip)
    // 候选栏和手写区不是键：落在它们里面的触摸照旧，它们的按钮也不来接键距里的触摸（手写面板懒建时再追加进排除列表）。
    root.gapRoutingExclusions = [candidateStrip]
    installOneHandRow(in: root)
    // 数字行与符号补充行只在开启顶部数字行或 iPad 全尺寸键盘时才需要，延迟到 `updateKeyboardLayout` 实际显示时再按需构造。
    for (index, row) in letterRows.enumerated() {
      let rowView = makeLetterRow(row, includesShift: index == letterRows.count - 1)
      letterRowViews.append(rowView)
      keyColumn.addArrangedSubview(rowView)
    }
    // 大千注音、14 键和 18 键的各排不在这里建：只有用这几种方案的人用得到，第一次要画它们时由 `ensureAlternateLetterRows` 插到字母行和九键外框之间。
    // 九键外框先只放空容器占位，内部九宫格/笔画/侧栏/大回车以及日文九键、手写面板、数字/补充行、两套符号层、iPad 单手数字侧栏均延迟到首次实际显示时再按需构造，大幅减轻冷启动首帧建树开销。
    nineKeyContainer.isHidden = true
    keyColumn.addArrangedSubview(nineKeyContainer)
    actionRow = makeActionRow()
    keyColumn.addArrangedSubview(actionRow)
    // 中/英紧挨回车的底行（手机、九键），回车把键帽左边几 pt 让给中/英；别的排法里两者不相邻，不起作用。
    root.yieldingKey = enterButton
    root.yieldReceiver = bottomLanguageButton
    configureLokeyTouchRouter(on: root, topBar: candidateStrip)
    installSplitGaps(in: root)
    standardRowHeights = letterRowViews.map {
      ($0, $0.heightAnchor.constraint(equalTo: actionRow.heightAnchor))
    }
    // Keep the three keypad rows the same height as the bottom controls.
    nineKeyHeight = nineKeyContainer.heightAnchor.constraint(
      equalTo: actionRow.heightAnchor, multiplier: 3, constant: 14)
    // Extra handwriting space belongs to the canvas, not enlarged Space/Return keys.
    handwritingActionHeight = actionRow.heightAnchor.constraint(equalToConstant: 44)
    installGlideTyping(on: root)
    configureTouchHitTuning(on: root)
    root.addGestureRecognizer(keyboardCursorPan)
    root.addGestureRecognizer(boardSwipeDismissPan)
    updateKeyboardLayout()
  }

  /// 首次需要显示九宫格、笔画或数字九宫格时才构造九键内部按键与右侧大回车。
  private func ensureNineKeyLayout() {
    guard !nineKeyLayoutInstalled, actionRow != nil else { return }
    nineKeyLayoutInstalled = true
    _ = makeNineKeyLayout()
    installTallReturnKey()
    (keyboardRoot as? KeyAreaStackView)?.overlayKeys = [tallReturnKey].compactMap { $0 }
    if let layout = appliedLayout {
      let rowSpacing = keyRowSpacing
      let keySpacing = effectiveKeySpacing
      nineGrid?.spacing = rowSpacing
      nineControls?.spacing = rowSpacing
      strokeKeys?.applySpacing(row: rowSpacing, key: keySpacing)
      nineKeyRows.forEach { ($0 as? UIStackView)?.spacing = keySpacing }
      nineKeyContainer.spacing = keySpacing
      if let sidebar = nineSidebarWidth?.firstItem as? UIView {
        nineSidebarWidth?.isActive = false
        nineSidebarWidth = sidebar.widthAnchor.constraint(equalTo: nineKeyContainer.widthAnchor, multiplier: layout.sidebarRatio)
        nineSidebarWidth?.isActive = true
      }
    }
    styleReturnKey()
    refreshShadowColors(in: [nineKeyContainer] + [tallReturnKey].compactMap { $0 })
  }

  /// 首次启用九键「iOS 原生」样式时才按需构造 5 等宽列 × 4 等高行键盘视图并插在九键容器之后。
  private func ensureIOSNativeNineKeyLayout() {
    guard iosNativeNineKeyView == nil, actionRow != nil else { return }
    let nativeView = IOSNativeNineKeyView(callbacks: .init(
      makeKey: { [unowned self] title, label, action in
        makeKey(title: title, accessibilityLabel: label, action: action)
      },
      makeDeleteKey: { [unowned self] in
        makeDeleteKey(symbolConfig: Self.nineKeyDeleteSymbolConfig, icon: Self.nineKeyBackspaceIcon)
      },
      makeSpaceKey: { [unowned self] in makeSpaceKey() },
      makeGlobeKey: { [unowned self] in
        let globe = makeSymbolKey(symbol: "globe", accessibilityLabel: "选择下一个键盘")
        globe.addTarget(self, action: #selector(handleInputModeButton(_:event:)), for: .allTouchEvents)
        return globe
      },
      configureDigitKey: { [unowned self] button, digit, letters in
        let hold = UILongPressGestureRecognizer(target: self, action: #selector(handleNineKeyHold(_:)))
        hold.minimumPressDuration = Self.nineKeyHoldDuration
        hold.name = "nineKeyDigitHold"
        hold.delegate = self
        button.addGestureRecognizer(hold)
        button.accessibilityHint = letters.map { "长按输入 \(digit) 或 \($0)" } ?? "长按输入 1"
        if let key = button as? KeyboardKeyButton {
          key.recordsTouchDown = (2...9).contains(digit)
          key.nineKeySwipeDigit = digit
          key.nineKeySwipeHasLetters = letters != nil
          key.nineKeySwipeMode = { [weak self] in self?.activeNineKeySwipeDigits ?? .off }
          key.onNineKeySwipe = { [weak self, weak key] gesture in
            guard let self, let key else { return }
            self.handleNineKeySwipe(gesture, from: key, digit: digit)
          }
          key.onNineKeySwipeDrag = { [weak self, weak key] windowPoint, ended in
            guard let self, let key else { return }
            self.trackKeyHoldOptions(from: key, windowPoint: windowPoint, ended: ended)
          }
          key.onNineKeySwipeDragCancelled = { [weak self, weak key] in
            guard let self, let key, self.nineKeyHoldTriggerKey === key else { return }
            self.dismissNineKeyHoldOptions()
          }
        }
      },
      onDigitTap: { [weak self] digit in
        guard let self else { return }
        self.countKeyPress(self.numberPadKeyID(digit))
        let record = (self.iosNativeNineKeyView?.digitButtons[digit] as? KeyboardKeyButton)?.takeTouchDownRecord()
        self.handleCharacter(String(digit), touchDown: record?.point, isRealTouch: record?.isRealTouch ?? false)
      },
      onPunctuationOrSeparatorTap: { [weak self] in
        guard let self else { return }
        if self.hasComposition {
          self.countKeyPress(TypingKeyID.character("'"))
          self.handleCharacter("'")
        } else {
          self.countKeyPress(TypingKeyID.punctuation)
          self.showNineKeyQuickSymbols()
        }
      },
      onToggleNumbers: { [weak self] in
        self?.clearNineKeyQuickSymbols(refreshStrip: true)
        self?.countKeyPress(TypingKeyID.layer)
        self?.toggleLayout()
      },
      onShowSymbols: { [weak self] in
        self?.clearNineKeyQuickSymbols(refreshStrip: true)
        self?.countKeyPress(TypingKeyID.symbol)
        self?.showSymbolPanel()
      },
      onToggleLanguage: { [weak self] in
        guard let self else { return }
        self.clearNineKeyQuickSymbols(refreshStrip: true)
        self.countKeyPress(TypingKeyID.language)
        if self.showsSymbols { self.showsSymbols = false }
        self.toggleInputMode()
      },
      onKaomojiOrClear: { [weak self] in
        guard let self else { return }
        if self.hasComposition {
          self.playInputClick()
          self.render(self.discardComposition())
        } else {
          self.clearNineKeyQuickSymbols(refreshStrip: true)
          self.countKeyPress(TypingKeyID.emoji)
          self.showEmojiPicker()
        }
      },
      onReturn: { [weak self] in
        self?.countKeyPress(TypingKeyID.enter)
        self?.handleReturn()
      },
      onOpenSpellingPanel: { [weak self] in
        guard let self else { return }
        if !self.nineKeyQuickSymbols.isEmpty {
          self.cycleNineKeyQuickSymbol()
          return
        }
        guard self.hasComposition, !self.currentNineKeySpellings.isEmpty, !self.visibleCandidates.isEmpty else { return }
        self.confirmMultiSyllableNineKeySpelling()
      },
      onNumericDigitTap: { [weak self] digit in
        guard let self else { return }
        if !self.nineKeyQuickSymbols.isEmpty {
          let index = self.nineKeyQuickSymbols.indices.contains(self.nineKeyQuickSymbolIndex) ? self.nineKeyQuickSymbolIndex : 0
          self.commitNineKeyQuickSymbol(at: index, playClick: false)
        }
        self.countKeyPress(self.numberPadKeyID(digit))
        self.typeNumberPadText(String(digit))
      },
      onNumericPunctuationTap: { [weak self] in
        guard let self else { return }
        self.countKeyPress(TypingKeyID.punctuation)
        if !self.nineKeyQuickSymbols.isEmpty {
          self.cycleNineKeyQuickSymbol()
        } else {
          self.showNineKeyNumericQuickSymbols()
        }
      },
      onMoreSymbols: { [weak self] in
        self?.clearNineKeyQuickSymbols(refreshStrip: true)
        self?.countKeyPress(TypingKeyID.layer)
        self?.toggleMoreSymbols()
      }
    ), skin: activeSkin)
    nativeView.isHidden = true
    if let index = keyColumn.arrangedSubviews.firstIndex(of: nineKeyContainer) {
      keyColumn.insertArrangedSubview(nativeView, at: index + 1)
    } else {
      keyColumn.addArrangedSubview(nativeView)
    }
    nativeView.applySpacing(row: effectiveIOSNativeNineKeyRowSpacing, key: effectiveKeySpacing)
    iosNativeNineKeyView = nativeView
    installNineKeySpellingPan(on: nativeView.spellingToggleButton)
    updateReturnKey()
    nativeView.applyTheme(activeSkin)
    styleReturnKey()
    refreshShadowColors(in: [nativeView])
  }

  /// 首次切换到日文假名九键时才构造日文九键视图及侧边功能键，并插在九键外框与手写区之间。
  private func ensureJapaneseNineKeyLayout() {
    guard japaneseKeys == nil else { return }
    let japaneseSymbols = makeKey(title: "123", accessibilityLabel: "切换到数字和符号") { [weak self] in
      self?.countKeyPress(TypingKeyID.layer)
      self?.toggleLayout()
    }
    japaneseSymbols.accessibilityIdentifier = "japaneseSymbols"
    let japaneseEmoji = makeKey(title: "^_^", accessibilityLabel: "顔文字と絵文字") { [weak self] in
      self?.countKeyPress(TypingKeyID.emoji)
      self?.showEmojiPicker()
    }
    japaneseEmoji.accessibilityIdentifier = "japaneseEmoji"
    let japaneseLanguage = makeKey(title: "英", accessibilityLabel: "切换中英文") { [weak self] in
      self?.countKeyPress(TypingKeyID.language)
      self?.toggleInputMode()
    }
    japaneseLanguage.accessibilityIdentifier = "japaneseLanguage"
    let japaneseGlobe = makeSymbolKey(symbol: "globe", accessibilityLabel: "选择下一个键盘")
    japaneseGlobe.accessibilityIdentifier = "japaneseGlobe"
    japaneseGlobe.addTarget(
      self, action: #selector(handleInputModeButton(_:event:)), for: .allTouchEvents)
    let japaneseSpace = makeKey(title: "空白", accessibilityLabel: "空白") { [weak self] in
      self?.countKeyPress(TypingKeyID.space)
      self?.handleSpace()
    }
    japaneseSpace.accessibilityIdentifier = "japaneseSpace"
    (japaneseSpace as? KeyboardKeyButton)?.pressSoundClass = .space
    let japaneseReturn = makeKey(title: "改行", accessibilityLabel: "改行", emphasized: true) { [weak self] in
      self?.countKeyPress(TypingKeyID.enter)
      self?.handleReturn()
    }
    japaneseReturn.accessibilityIdentifier = "japaneseReturn"
    (japaneseReturn as? KeyboardKeyButton)?.pressSoundClass = .enter
    japaneseSpaceButton = japaneseSpace
    japaneseReturnButton = japaneseReturn
    let keys = JapaneseNineKeyView(makeKey: { [unowned self] title, label, action in
      makeKey(title: title, accessibilityLabel: label, action: action)
    }, makeDelete: { [unowned self] in makeDeleteKey() },
       sideKeys: [japaneseSpace, japaneseReturn],
       modeKeys: [japaneseSymbols, japaneseEmoji, japaneseLanguage, japaneseGlobe])
    japaneseGlobeButton = japaneseGlobe
    keys.onKeyPress = { [weak self] index in self?.countKeyPress(TypingKeyID.japaneseKana(index)) }
    keys.onInput = { [weak self] input in
      guard let self, isChineseMode, inputScheme.isJapanese else { return }
      playInputClick()
      for character in input { render(session.handleCharacter(String(character))) }
    }
    keys.onSymbol = { [weak self] symbol in self?.handleSymbol(symbol) }
    keys.onDelete = { [weak self] in self?.handleBackspace() }
    keys.onVariant = { [weak self] in
      guard let self, isChineseMode, inputScheme.isJapanese else { return }
      playInputClick()
      render(session.cycleKanaVariant())
    }
    keys.isHidden = true
    japaneseKeys = keys
    let anchor: UIView? = handwritingView ?? symbolRowViews.first ?? symbolLayerRowViews.first ?? actionRow
    let insertAt = anchor.flatMap { keyColumn.arrangedSubviews.firstIndex(of: $0) } ?? keyColumn.arrangedSubviews.count
    keyColumn.insertArrangedSubview(keys, at: insertAt)
    japaneseHeight = keys.heightAnchor.constraint(equalToConstant: Self.japaneseKeyBlockHeight)
    refreshShadowColors(in: [keys])
  }

  /// 首次需要显示每排十键的共享符号行时再按需构造并插在符号层/底行之前。
  private func ensureSymbolRows() {
    guard symbolRowViews.isEmpty, let actionRow else { return }
    let anchor: UIView = symbolLayerRowViews.first ?? actionRow
    var index = keyColumn.arrangedSubviews.firstIndex(of: anchor) ?? keyColumn.arrangedSubviews.count
    let keySpacing = effectiveKeySpacing
    for row in symbolRows {
      let rowView = makeSymbolRow(row)
      rowView.isHidden = true
      (rowView as? UIStackView)?.spacing = keySpacing
      symbolRowViews.append(rowView)
      keyColumn.insertArrangedSubview(rowView, at: index)
      index += 1
      if let stack = rowView as? UIStackView, let root = keyboardRoot {
        installSplitGap(in: stack, root: root)
      }
      standardRowHeights.append((rowView, rowView.heightAnchor.constraint(equalTo: actionRow.heightAnchor)))
    }
    refreshShadowColors(in: symbolRowViews)
  }

  /// 首次需要显示设计稿符号层（123 / #+=）时再按需构造并插在底行之前。
  private func ensureSymbolLayerRows() {
    guard symbolLayerRowViews.isEmpty, let actionRow else { return }
    var index = keyColumn.arrangedSubviews.firstIndex(of: actionRow) ?? keyColumn.arrangedSubviews.count
    let keySpacing = effectiveKeySpacing
    for rowIndex in 0..<3 {
      let rowView = makeSymbolLayerRow(rowIndex)
      rowView.isHidden = true
      rowView.spacing = keySpacing
      symbolLayerRowViews.append(rowView)
      keyColumn.insertArrangedSubview(rowView, at: index)
      index += 1
      if let root = keyboardRoot {
        installSplitGap(in: rowView, root: root)
      }
      standardRowHeights.append((rowView, rowView.heightAnchor.constraint(equalTo: actionRow.heightAnchor)))
    }
    refreshShadowColors(in: symbolLayerRowViews)
  }

  /// 首次需要显示顶部数字行时再按需构造 10 个数字键并插在按键列最上方。
  private func ensureNumberRow() {
    guard numberRowView == nil, let actionRow else { return }
    let row = makeNumberRow()
    row.isHidden = true
    row.spacing = effectiveKeySpacing
    numberRowView = row
    keyColumn.insertArrangedSubview(row, at: 0)
    if let root = keyboardRoot {
      installSplitGap(in: row, root: root)
    }
    standardRowHeights.append((row, row.heightAnchor.constraint(equalTo: actionRow.heightAnchor)))
    refreshShadowColors(in: [row])
  }

  /// 首次需要在数字/符号层显示顶部补充行时再按需构造并插在数字行之后、字母行之前。
  private func ensureSymbolExtraRow() {
    guard symbolExtraRowView == nil, let actionRow else { return }
    let row = makeSymbolExtraRow()
    row.isHidden = true
    row.spacing = effectiveKeySpacing
    symbolExtraRowView = row
    let insertAt = numberRowView != nil ? 1 : 0
    keyColumn.insertArrangedSubview(row, at: insertAt)
    if let root = keyboardRoot {
      installSplitGap(in: row, root: root)
    }
    standardRowHeights.append((row, row.heightAnchor.constraint(equalTo: actionRow.heightAnchor)))
    refreshShadowColors(in: [row])
  }

  /// 首次切换到手写方案时才构造手写面板（含 ML Kit 识别器配置）并插入键区。
  private func ensureHandwritingView() {
    guard handwritingView == nil else { return }
    let panel = HandwritingInputView()
    panel.isHidden = true
    panel.onInsert = { [weak self] text in
      guard let self, inputScheme == .handwriting, isChineseMode else { return }
      render(session.finishComposition())
      insertOwnText(ChineseTextConversion.outputString(text, traditional: usesTraditionalOutput), source: .handwriting)
      playInputClick()
    }
    panel.onResults = { [weak self] words in
      guard let self, inputScheme == .handwriting, isChineseMode else { return }
      handwritingResults = words
      updateCandidateStrip(preedit: "", candidates: words)
    }
    panel.canDownload = { [weak self] in self?.hasFullAccess == true }
    panel.overrideUserInterfaceStyle = KeyboardAppearancePreference.style(
      KeyboardAppearancePreference.handwritingKey, in: session.sharedPreferences)
    let anchor: UIView? = symbolRowViews.first ?? symbolLayerRowViews.first ?? actionRow
    let insertAt = anchor.flatMap { keyColumn.arrangedSubviews.firstIndex(of: $0) } ?? keyColumn.arrangedSubviews.count
    keyColumn.insertArrangedSubview(panel, at: insertAt)
    (keyboardRoot as? KeyAreaStackView)?.gapRoutingExclusions.append(panel)
    handwritingView = panel
  }

  /// 键盘已进窗口后懒建的键区按当前窗口 trait 补解析阴影色（同 `insertAlternateLetterRows`）。
  private func refreshShadowColors(in roots: [UIView]) {
    let skin = KeyboardTheme.current
    guard view.window != nil, skin.design == nil else { return }
    func visit(_ node: UIView) {
      if let button = node as? UIButton, let color = button.configuration?.background.backgroundColor, color.cgColor.alpha > 0 {
        button.layer.shadowColor = skin.shadowColor.resolvedColor(with: button.traitCollection).cgColor
      }
      for child in node.subviews { visit(child) }
    }
    for root in roots { visit(root) }
  }

  /// 顶栏下面的那一行：填满它的按键列，以及单手模式的侧栏；侧栏默认隐藏，由 `applyOneHanded` 显示在按键的另一侧。iPad 单手时这一行里还有空出来那一侧的空白和侧边数字键盘（`installOneHandSidePad` 建它的键），默认也隐藏。这一行总是从左到右排列，因为存储的模式记的就是按键靠哪一侧。
  private func installOneHandRow(in root: UIStackView) {
    keyColumn.axis = .vertical
    keyColumn.spacing = root.spacing
    keyColumn.translatesAutoresizingMaskIntoConstraints = false
    keyColumnContainer.clipsToBounds = false
    keyColumnContainer.addSubview(keyColumn)
    NSLayoutConstraint.activate([
      keyColumn.leadingAnchor.constraint(equalTo: keyColumnContainer.leadingAnchor),
      keyColumn.trailingAnchor.constraint(equalTo: keyColumnContainer.trailingAnchor),
      keyColumn.topAnchor.constraint(equalTo: keyColumnContainer.topAnchor),
      keyColumn.bottomAnchor.constraint(equalTo: keyColumnContainer.bottomAnchor),
    ])
    oneHandRow.axis = .horizontal
    oneHandRow.alignment = .fill
    oneHandRow.distribution = .fill
    oneHandRow.spacing = KeyboardOneHandLayout.gap
    oneHandRow.semanticContentAttribute = .forceLeftToRight
    oneHandSidePad.isHidden = true
    oneHandSidePad.accessibilityIdentifier = "oneHandSidePad"
    oneHandRow.addArrangedSubview(oneHandSidePad)
    oneHandSideSpacer.isHidden = true
    oneHandSideSpacer.isAccessibilityElement = false
    oneHandSideSpacer.accessibilityIdentifier = "oneHandSideSpacer"
    oneHandRow.addArrangedSubview(oneHandSideSpacer)
    oneHandRow.addArrangedSubview(keyColumnContainer)
    oneHandGutter.isHidden = true
    oneHandRow.addArrangedSubview(oneHandGutter)
    // 设为 required，且只在侧栏显示时生效：底行隐藏的键会打破它们可选的宽度权重，侧栏宽度如果也只是可选的，布局引擎会拿它和那些约束权衡，把按键压窄。
    oneHandGutterWidth = oneHandGutter.widthAnchor.constraint(equalTo: oneHandRow.widthAnchor, multiplier: KeyboardOneHandLayout.gutterRatio)
    oneHandGutterTabletWidth = oneHandGutter.widthAnchor.constraint(equalToConstant: 0)
    // 按键列的常量宽度也是 required，理由与上面侧栏的相同：字母行里 iPad 才画的键（Tab、iPad 的 ⌫ 和回车、行内 ，。、第二个 ⇧）隐藏时，它们按字母键宽度定的 999 宽度约束一直被 stack view 的零宽约束打破，字母越窄违反得越少；按键列的宽度若也是 999，布局引擎会把按键列压到字母键的下限（约 164pt），多出来的宽度都给了没有任何宽度约束的空白。空白只靠 stack view 的首尾相接定宽，窗口窄到放不下「块加间距」时（全宽 iPad 键盘实际不会这么窄，转屏的那一趟布局里可能短暂出现）由它让出那几 pt，不与这条约束冲突；多出来的宽度同样都给它。
    keyColumnTabletWidth = keyColumnContainer.widthAnchor.constraint(equalToConstant: 0)
    oneHandSidePadWidth = oneHandSidePad.widthAnchor.constraint(equalToConstant: 0)
    oneHandGutter.onSwap = { [weak self] in
      guard let self else { return }
      setOneHanded(oneHandedMode.toggled(swapSide: true))
    }
    oneHandGutter.onExit = { [weak self] in
      guard let self, oneHandedMode != .off else { return }
      setOneHanded(oneHandedMode.toggled(swapSide: false))
    }
    root.addArrangedSubview(oneHandRow)
  }

  /// iPad 单手时空出来那一侧的侧边数字键盘：3 × 4 拨号盘 `1 2 3 / 4 5 6 / 7 8 9 / . 0 ⌫`，不随别的设置变。键用 `makeKey` 建，数字的键面和字号与九键数字层的数字相同；数字和 `.` 走数字层的字面上屏（`insertNumberPadLiteral`：正在组的拼音先按原样上屏，全角开关照常作用），⌫ 与九键右列的 ⌫ 同一个动作和连删。统计记普通数字键、`Period` 和 `Backspace`。不挂滑行、横滑光标、长按选项和角标。
  ///
  /// 键在 `oneHandSidePadStack` 里从顶上排下来：前三行平分与九键外框同高的一块（九宫格三行逐行对齐），`. 0 ⌫` 一行与底行同高。在底行建好之后调用，高度约束要用到它和九键外框；只在面板显示时生效（`applyOneHanded`）。
  private func installOneHandSidePad() {
    oneHandSidePad.accessibilityIdentifier = "oneHandSidePad"
    oneHandSidePadStack.axis = .vertical
    oneHandSidePadStack.alignment = .fill
    oneHandSidePadStack.spacing = keyColumn.spacing
    oneHandSidePadGrid.axis = .vertical
    oneHandSidePadGrid.distribution = .fillEqually
    oneHandSidePadGrid.spacing = 7
    for digits in [["1", "2", "3"], ["4", "5", "6"], ["7", "8", "9"]] {
      let row = makeRow()
      for digit in digits { row.addArrangedSubview(makeSidePadDigitKey(digit)) }
      oneHandSidePadRows.append(row)
      oneHandSidePadGrid.addArrangedSubview(row)
    }
    let bottom = makeRow()
    let decimal = makeKey(title: ".", accessibilityLabel: "小数点") { [weak self] in
      self?.countKeyPress(TypingKeyID.character("."))
      self?.insertNumberPadLiteral(".")
    }
    decimal.accessibilityIdentifier = "sidePadDecimal"
    Self.drawNumberPadDigitFace(decimal)
    bottom.addArrangedSubview(decimal)
    bottom.addArrangedSubview(makeSidePadDigitKey("0"))
    let delete = makeDeleteKey()
    delete.accessibilityIdentifier = "sidePadDelete"
    bottom.addArrangedSubview(delete)
    oneHandSidePadRows.append(bottom)
    oneHandSidePadStack.addArrangedSubview(oneHandSidePadGrid)
    oneHandSidePadStack.addArrangedSubview(bottom)
    oneHandSidePadStack.translatesAutoresizingMaskIntoConstraints = false
    oneHandSidePad.addSubview(oneHandSidePadStack)
    // 面板隐藏时 stack view 把容器压成零宽，三列键的键距放不进去；所以右边略低于 required，隐藏时让开，显示时照样成立。
    let trailing = oneHandSidePadStack.trailingAnchor.constraint(equalTo: oneHandSidePad.trailingAnchor)
    trailing.priority = .init(999)
    NSLayoutConstraint.activate([
      oneHandSidePadStack.topAnchor.constraint(equalTo: oneHandSidePad.topAnchor),
      oneHandSidePadStack.leadingAnchor.constraint(equalTo: oneHandSidePad.leadingAnchor),
      trailing,
      oneHandSidePadStack.bottomAnchor.constraint(lessThanOrEqualTo: oneHandSidePad.bottomAnchor),
    ])
    oneHandSidePadHeights = [
      oneHandSidePadGrid.heightAnchor.constraint(equalTo: nineKeyContainer.heightAnchor),
      bottom.heightAnchor.constraint(equalTo: actionRow.heightAnchor),
    ]
  }

  private func makeSidePadDigitKey(_ digit: String) -> UIButton {
    let key = makeKey(title: digit, accessibilityLabel: "数字 \(digit)") { [weak self] in
      self?.countKeyPress(TypingKeyID.character(digit))
      self?.insertNumberPadLiteral(digit)
    }
    key.accessibilityIdentifier = "sidePadDigit\(digit)"
    Self.drawNumberPadDigitFace(key)
    return key
  }

  /// 九键数字层数字的键面：21pt 中粗、不留内边距，窄键上缩小而不换行（`makeNineKeyLayout` 给九宫格的同一套）。
  private static func drawNumberPadDigitFace(_ button: UIButton) {
    guard var configuration = button.configuration else { return }
    configuration.contentInsets = .zero
    configuration.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { attributes in
      var attributes = attributes
      attributes.font = KeyboardTheme.current.usesMonospacedFont
        ? .monospacedSystemFont(ofSize: 21, weight: .medium) : .systemFont(ofSize: 21, weight: .medium)
      return attributes
    }
    button.configuration = configuration
    button.titleLabel?.adjustsFontSizeToFitWidth = true
    button.titleLabel?.minimumScaleFactor = 0.7
  }

  /// `applyOneHanded` 排出的样子。`blockWidth` 是 iPad 单手时「侧栏加按键」那一块的宽度，手机上和宽度还没定下来时为 0（侧栏按比例跟着整行走）；`padWidth` 是侧边数字键盘的宽度，不显示时为 0。
  private struct OneHandArrangement: Equatable {
    let mode: KeyboardOneHandedMode
    let blockWidth: CGFloat
    let padWidth: CGFloat
  }

  /// 侧边数字键盘此刻该不该画（宽度另算）：偏好选了数字键盘，主键区画的是九键一族（拼音九键、九键双拼、笔画，`TouchKeyLayoutOffering.nineKeySchemes`）的字母层。英文、本地模式（画 26 键）、123 数字层和 #+= 层、注音、假名九键、手写、14/18 键和 26 键都不画。面板盖住按键时它和按键一起遮住（`setKeyRowsCovered`），不在这里判断。
  private var oneHandSidePadWanted: Bool {
    oneHandedSidePanel == .numberPad && isChineseMode && !isInLocalMode && !showsSymbols
      && TouchKeyLayoutOffering.nineKeySchemes.contains(inputScheme)
  }

  /// 按单手模式布局按键行：按键收窄到侧栏留下的宽度，靠在存储的那一侧，侧栏在另一侧。手机上「侧栏加按键」占整行；全宽的 iPad 键盘上这一块缩到手机大小贴到那一侧，空出来的一侧是空白，够宽、又画着九键一族的字母层时贴屏幕边放侧边数字键盘（键在右：面板、空白、侧栏、按键；键在左：按键、侧栏、空白、面板）。iPad 画横屏分离式键盘时单手让位（`KeyboardOneHandLayout.effective`）；存储的值无论如何都保留。工具栏、候选和盖在按键上的面板保持全宽。
  ///
  /// 模式变了键面也跟着变（`keyFaceFormFactor`），调用方随后要 `updateKeyboardLayoutIfNeeded`；`updateKeyboardLayout` 自己在排键面之前调用它。
  private func applyOneHanded() {
    // 方案在按键建好之前就已应用，那一步已经请求过布局。
    guard keyColumnContainer.superview === oneHandRow else { return }
    let formFactor = formFactor
    // 升级前存下的单手模式只在手机形态的键盘上画过，第一次在全宽 iPad 键盘上画时按关闭处理，见 `KeyboardLayoutPreference.oneHandedDockedTabletKey`。
    if formFactor == .tablet && !splitKeyboardShown && oneHandedMode != .off {
      oneHandedMode = KeyboardLayoutPreference.adoptOneHandedOnDockedTablet()
    }
    let mode = KeyboardOneHandLayout.effective(oneHandedMode, formFactor: formFactor, split: splitKeyboardShown)
    let available = keyRowWidth
    // 宽度还没定下来（第一次布局之前）时先按手机的比例排，`viewDidLayoutSubviews` 有了宽度再排一次。
    let tablet = formFactor == .tablet && mode != .off && available > 0
    let arrangement = OneHandArrangement(
      mode: mode,
      blockWidth: tablet ? KeyboardOneHandLayout.blockWidth(available: available, formFactor: formFactor) : 0,
      padWidth: tablet && oneHandSidePadWanted ? KeyboardOneHandLayout.sidePadWidth(available: available, formFactor: formFactor) : 0)
    guard arrangement != appliedOneHandArrangement else { return }
    let previousKeyFace = keyFaceFormFactor
    appliedOneHandArrangement = arrangement
    appliedOneHanded = mode
    let on = mode != .off
    let padShown = arrangement.padWidth > 0
    oneHandGutter.setKeysOnRight(mode == .right)
    let order: [UIView] = mode == .left
      ? [keyColumnContainer, oneHandGutter, oneHandSideSpacer, oneHandSidePad]
      : [oneHandSidePad, oneHandSideSpacer, oneHandGutter, keyColumnContainer]
    for (index, item) in order.enumerated() where oneHandRow.arrangedSubviews.firstIndex(of: item) != index {
      oneHandRow.removeArrangedSubview(item)
      oneHandRow.insertArrangedSubview(item, at: index)
    }
    // 面板和空白之间不留间距，空白另一侧照常隔 6pt 才是侧栏或按键：面板贴屏幕边，「面板加空白」正好是整行减去块再减去一个间距。
    oneHandRow.setCustomSpacing(mode == .left ? UIStackView.spacingUseDefault : 0, after: oneHandSidePad)
    oneHandRow.setCustomSpacing(mode == .left ? 0 : UIStackView.spacingUseDefault, after: oneHandSideSpacer)
    // 宽度约束在视图隐藏之前停用、在显示之后启用，这样它不会碰上 stack view 给隐藏视图的零宽约束。
    if !on || tablet { oneHandGutterWidth?.isActive = false }
    if !tablet {
      oneHandGutterTabletWidth?.isActive = false
      keyColumnTabletWidth?.isActive = false
    }
    if !padShown {
      oneHandSidePadWidth?.isActive = false
      NSLayoutConstraint.deactivate(oneHandSidePadHeights)
    }
    if oneHandGutter.isHidden == on { oneHandGutter.isHidden = !on }
    if oneHandSideSpacer.isHidden == tablet { oneHandSideSpacer.isHidden = !tablet }
    if oneHandSidePad.isHidden == padShown { oneHandSidePad.isHidden = !padShown }
    if on && !tablet { oneHandGutterWidth?.isActive = true }
    if tablet {
      let gutter = arrangement.blockWidth * KeyboardOneHandLayout.gutterRatio
      oneHandGutterTabletWidth?.constant = gutter
      keyColumnTabletWidth?.constant = max(0, arrangement.blockWidth - gutter - KeyboardOneHandLayout.gap)
      oneHandGutterTabletWidth?.isActive = true
      keyColumnTabletWidth?.isActive = true
    }
    if padShown {
      if oneHandSidePadRows.isEmpty, actionRow != nil {
        installOneHandSidePad()
        if let layout = appliedLayout {
          oneHandSidePadGrid.spacing = layout.rowSpacing
          oneHandSidePadStack.spacing = layout.rowSpacing
          oneHandSidePadRows.forEach { $0.spacing = layout.keySpacing }
        }
        refreshShadowColors(in: [oneHandSidePad])
      }
      oneHandSidePadWidth?.constant = arrangement.padWidth
      oneHandSidePadWidth?.isActive = true
      NSLayoutConstraint.activate(oneHandSidePadHeights)
    }
    // 字母键的字号在按键重画配置时才按 `keyFaceFormFactor` 取（`applyLetterFont`），键面形态变了就让它们重画一次。把同一份配置原样赋回去不算变化，按键不会重画，字号停在旧键面上；重新装一个变换器才是一份新的配置，再请求一次配置更新，下一趟布局之前按新键面重画。
    if keyFaceFormFactor != previousKeyFace {
      let buttons: [UIButton] = letterButtons.map { $0.button } + letterGridButtons.map { $0.button }
      for button in buttons {
        applyLetterFont(to: button)
        button.setNeedsUpdateConfiguration()
      }
    }
    updateLetterRowInsets()
  }

  /// 存储并画出新的单手模式，与 Android 的 `toggleOneHanded` 从磁贴和侧栏触发时一样。iPad 上单手换了键面，随后按新键面重排。功能菜单开着时重画它的磁贴。
  private func setOneHanded(_ mode: KeyboardOneHandedMode) {
    oneHandedMode = mode
    KeyboardLayoutPreference.oneHanded = mode
    applyOneHanded()
    updateKeyboardLayoutIfNeeded()
    updateShortcutButtons()
  }

  /// 滑行输入的手势和轨迹都挂在键区上：手势看得到键区里的每一根手指，轨迹盖在键的上面。
  private func installGlideTyping(on root: KeyAreaStackView) {
    glideLetterKeys = GlideTyping.letters.compactMap { letter in
      letterButtons.first { $0.lowercase == String(letter) }?.button
    }
    glideTrail.frame = root.bounds
    glideTrail.autoresizingMask = [.flexibleWidth, .flexibleHeight]
    root.addSubview(glideTrail)
    glideGesture.isArmed = { [weak self] in self?.glideTypingArmed ?? false }
    glideGesture.letterIndex = { [weak self, weak root] view in
      guard let self, let root else { return nil }
      var node: UIView? = view
      while let current = node, current !== root {
        if self.nineKeyGlideArmed {
          if let digit = self.nineKeyGlideDigit(for: current) {
            return GlideTyping.nineKeyRepresentativeIndex(forDigit: digit)
          }
        } else if let index = glideLetterKeys.firstIndex(where: { $0 === current }) {
          return index
        }
        node = current.superview
      }
      return nil
    }
    glideGesture.keyFrames = { [weak self] in
      guard let self else { return [] }
      if self.nineKeyGlideArmed {
        return self.currentNineKeyGlideFrames()
      }
      return self.currentKeyLayout?.letters ?? []
    }
    glideGesture.semicolonFrame = { [weak self] in
      guard let self, self.typesShuangpinLetters else { return nil }
      return self.currentKeyLayout?.semicolon
    }
    glideGesture.allowsVerticalGlide = { [weak self] downKey, down, current in
      guard let self else { return true }
      // 九键滑行需要自由向上/向下跨排（如 7→4 打「是」、9→6 打「我」），始终允许纵滑起滑。
      if self.nineKeyGlideArmed { return true }
      guard swipeSymbolsEnabled,
            glideLetterKeys.indices.contains(downKey),
            let key = glideLetterKeys[downKey] as? KeyboardKeyButton,
            key.cornerHint != nil else { return true }
      let dy = current.y - down.y
      // 仅当滑动方向与角标纵滑设定一致时，优先保护短距角标手势；反向或未设角标均允许直接纵滑起滑。
      switch swipeSymbolsDirection {
      case .up: return dy >= 0
      case .down: return dy <= 0
      }
    }
    glideGesture.isRapidTyping = { [weak self] in
      guard let self else { return false }
      return ProcessInfo.processInfo.systemUptime - self.lastLetterTapTime < GlideTyping.rapidTypingWindow
    }
    glideGesture.timeSinceLastTap = { [weak self] in
      guard let self, self.lastLetterTapTime > 0 else { return nil }
      return max(0, ProcessInfo.processInfo.systemUptime - self.lastLetterTapTime)
    }
    // 启用 Gboard 风格平滑余弦衰减起滑曲线：消除 240ms 连打窗口边界阶跃，兼顾点按后防滚指与常态快滑跟手。
    glideGesture.startThresholdCurve = .smoothDecay
    glideGesture.shouldAbortBeforeStarting = { [weak self] downKey in
      guard let self else { return false }
      if self.nineKeyHoldCallout != nil { return true }
      guard !self.nineKeyGlideArmed,
            self.glideLetterKeys.indices.contains(downKey),
            let key = self.glideLetterKeys[downKey] as? KeyboardKeyButton else { return false }
      return key.cornerHintTriggered
    }
    glideGesture.onBegan = { [weak self, weak root] in
      guard let self, let root else { return }
      glideActive = true
      updateKeyHitSuppression()
      // 空组字起滑即同步光标前文档上文：一方面保证实时预览与抬手提交共享一致语境、消除抬手候选跳变，
      // 另一方面利用拖动期 150–400ms 窗口提前触发后台 ONNX 上文 KV-Cache 预热。
      if !hasComposition { syncSurroundingContext() }
      beginGlideLivePreview()
      if hapticsEnabled {
        let profile = hapticProfile
        if !hapticsEngine.play(profile: profile, event: .glideStart) {
          triggerFallbackImpact(profile: profile, overrideIntensity: profile.usesCoreHaptics ? CGFloat(max(0.2, profile.effectiveIntensity * 0.65)) : nil)
        }
      }
      // 仅中文 26 键全拼且选中 GlideBeam 时趁起手到抬手预热词典；九键/双拼/英文绝不触发加载。
      #if GLIDE_ENGINE_LINKED
      if GlideEnginePreference.shouldUseGlideBeam(
        isChineseMode: isChineseMode,
        inputScheme: inputScheme,
        usesLetterGrid: usesLetterGrid,
        isInLocalMode: isInLocalMode
      ) {
        GlideBeamEngine.shared.prepare()
      }
      #endif
      root.bringSubviewToFront(glideTrail)
    }
    glideGesture.onMoved = { [weak self, weak glideGesture] samples in
      guard let self else { return }
      glideTrail.draw(samples, predicted: glideGesture?.predictedPoints ?? [], color: KeyboardTheme.current.glideTrailColor)
      if let frames = glideGesture?.currentFrames {
        if let first = samples.first, glideInflectionTracker.lastAnchoredKey == nil {
          glideInflectionTracker.reset(initialKey: GlideTyping.keyIndex(at: CGPoint(x: first.x, y: first.y), in: frames))
        }
        if let anchorIndex = glideInflectionTracker.detectAnchor(samples: samples, frames: frames) {
          triggerGlideInflectionFeedback(at: anchorIndex)
        }
        scheduleGlideLivePreview(
          samples: samples,
          frames: frames,
          pathLength: glideGesture?.cumulativePathLength
        )
      }
    }
    glideGesture.onEnded = { [weak self] samples, frames in
      guard let self else { return }
      // 九键由 Rust 解码器先在原始轨迹上识别首/尾键回环重键（如 2→4 尾环打 chi=244、7→4 尾环打 shi=744），再做离屏回勾裁剪；
      // 仅对 26 键在 Swift 侧做统一预裁剪，避免把九键主动回环的收口点提前误删。
      let cleanedSamples = GlideTyping.isNineKeyFrames(frames)
        ? samples
        : GlideTyping.trimmedLiftoffHook(samples, frames: frames)
      // 无论同步还是异步解码，抬手瞬间先冻结当前预览词块，交由 `typeGlide` 在候选落地或无果时统一收口，消除闪回与重复播切换动画。
      endGlide(fading: true, keepPreviewUntilCommit: true)
      typeGlide(cleanedSamples, frames: frames)
    }
    glideGesture.onCancelled = { [weak self] in self?.endGlide() }
    glideGesture.onDropped = { [weak self] reason, samples, frames, pathLength in
      guard let self, self.nineKeyGlideArmed else { return }
      NineKeyGlideTraceBridge.recordDrop(
        reason: reason, frames: frames, samples: samples, pathLength: pathLength, landscape: self.isLandscape)
    }
    root.addGestureRecognizer(glideGesture)
  }

  /// 此刻是否处于拼音九键字母层且开启了滑行输入（同时覆盖标准九键与「iOS 原生」十键视图）。
  private var nineKeyGlideArmed: Bool {
    guard glideTypingEnabled, isChineseMode, inputScheme == .nineKey, !isInLocalMode, !showsSymbols,
          !replyKeyboardShown else { return false }
    if let native = iosNativeNineKeyView, !native.isHidden { return true }
    return !nineKeyContainer.isHidden && !(nineGrid?.isHidden ?? true) && nineKeyGridKeys.count >= 9
  }

  /// 当前可见九键 2–9 按键中对应 `view` 的数字；非 2–9 键返回 nil。
  private func nineKeyGlideDigit(for view: UIView) -> Int? {
    if let native = iosNativeNineKeyView, !native.isHidden {
      for digit in 2...9 where native.digitButtons[digit] === view {
        return digit
      }
      return nil
    }
    for entry in nineKeyGridKeys where (2...9).contains(entry.digit) && entry.button === view {
      return entry.digit
    }
    return nil
  }

  /// 按当前可见九键视图（标准九键或「iOS 原生」十键）采集 2–9 键矩形并映射为 26 槽滑行坐标。
  private func currentNineKeyGlideFrames() -> [CGRect] {
    guard let root = keyboardRoot as? KeyAreaStackView else { return [] }
    var digitFrames: [Int: CGRect] = [:]
    if let native = iosNativeNineKeyView, !native.isHidden {
      for digit in 2...9 {
        if let button = native.digitButtons[digit] {
          digitFrames[digit] = KeyAreaStackView.layoutFrame(of: button, in: root)
        }
      }
    } else {
      for entry in nineKeyGridKeys where (2...9).contains(entry.digit) {
        digitFrames[entry.digit] = KeyAreaStackView.layoutFrame(of: entry.button, in: root)
      }
    }
    return GlideTyping.nineKeyFrames(from: digitFrames)
  }

  /// 26 键纯英文滑行武装：开关打开、非中文模式、26 键字母层、非本地模式/符号/回复键盘。
  private var englishGlideArmed: Bool {
    glideTypingEnabled && !isChineseMode && !isInLocalMode && !showsSymbols
      && !replyKeyboardShown && !usesLetterGrid
      && glideLetterKeys.count == GlideTyping.letters.count
      && !letterRowViews.isEmpty && letterRowViews.allSatisfy { !$0.isHidden }
  }

  /// 此刻按下的字母键或九键 2–9 键能否开始滑行：覆盖 26 键全拼、26 键双拼（含微软 `;`）、26 键纯英文与拼音九键。
  private var glideTypingArmed: Bool {
    if nineKeyGlideArmed { return true }
    if englishGlideArmed { return true }
    return glideTypingEnabled && isChineseMode && (inputScheme == .quanpin || typesShuangpinLetters)
      && !isInLocalMode && !showsSymbols
      && !replyKeyboardShown && letterCaseState == .lowercase && glideLetterKeys.count == GlideTyping.letters.count
      && !letterRowViews.isEmpty && letterRowViews.allSatisfy { !$0.isHidden }
  }

  /// 滑行结束：键区重新接受新的手指，轨迹抬手时淡出，被打断时直接清空；若滑行期间收到内存告警则在此补放 GlideBeam 词典句柄。
  private func endGlide(fading: Bool = false, keepPreviewUntilCommit: Bool = false) {
    glideActive = false
    if keepPreviewUntilCommit {
      freezeGlideLivePreview()
    } else {
      glideDecodeGeneration &+= 1
      stopGlideLivePreview()
    }
    updateKeyHitSuppression()
    if fading { glideTrail.fadeOut() } else { glideTrail.clear() }
    #if GLIDE_ENGINE_LINKED
    if glideEngineReleasePending {
      glideEngineReleasePending = false
      GlideBeamEngine.shared.releaseForMemoryPressure()
    }
    #endif
  }

  private func beginGlideLivePreview() {
    glideLivePreviewCoalescer.reset()
    session.cancelPendingGlidePreviews()
    glideInflectionTracker.reset()
    // 只读 `"preview": true` / `"english_only": true` 路径不改动会话组字态，因此连续滑行与英文滑行期间同样可实时查询候选。
    glideLivePreviewCanQuerySession = !hasPendingAsynchronousInput
      && !isInLocalMode
      && (englishGlideArmed
          || (isChineseMode && (inputScheme == .quanpin || inputScheme == .nineKey || typesShuangpinLetters)))
    candidateTransitionAnimator.beginGlideStroke()
    setGlideLivePreview(nil)
  }

  /// 滑行途中在拐点或驻留键上形成音节锚定时的微脉冲与极轻触感反馈。
  private func triggerGlideInflectionFeedback(at keyIndex: Int) {
    if nineKeyGlideArmed {
      if let digit = GlideTyping.nineKeyDigit(forIndex: keyIndex) {
        if let native = iosNativeNineKeyView, !native.isHidden {
          (native.digitButtons[digit] as? KeyboardKeyButton)?.pulseGlideAnchor()
        } else if let button = nineKeyGridKeys.first(where: { $0.digit == digit })?.button as? KeyboardKeyButton {
          button.pulseGlideAnchor()
        }
      }
    } else if glideLetterKeys.indices.contains(keyIndex),
              let button = glideLetterKeys[keyIndex] as? KeyboardKeyButton {
      button.pulseGlideAnchor()
    }
    if hapticsEnabled {
      let profile = hapticProfile
      if !hapticsEngine.play(profile: profile, event: .glideInflection) {
        triggerFallbackImpact(profile: profile, overrideIntensity: profile.usesCoreHaptics ? CGFloat(max(0.15, profile.effectiveIntensity * 0.44)) : nil)
      }
    }
  }

  /// 停止继续发起新的实时预览解码，并立即作废队列中尚未执行的旧只读预览让位于抬手提交；
  /// 保留当前已显示的预览候选词，等待异步抬手解码结果在同一帧平滑接管候选栏。
  private func freezeGlideLivePreview() {
    glideLivePreviewCoalescer.reset()
    session.cancelPendingGlidePreviews()
    glideLivePreviewCanQuerySession = false
  }

  /// 仅清空实时预览态而不立即触发空候选重绘，供抬手解码成功紧接着调用 `render(snapshot)` 同帧无缝接管，避免闪回或重复播动画。
  private func clearGlideLivePreviewState() {
    glideLivePreviewCoalescer.reset()
    session.cancelPendingGlidePreviews()
    glideLivePreviewCanQuerySession = false
    activeGlideLivePreview = nil
  }

  private func stopGlideLivePreview() {
    let hadPreview = activeGlideLivePreview != nil
    clearGlideLivePreviewState()
    if hadPreview {
      renderCandidateStrip()
    }
  }

  /// 滑行实时预览在正式候选栏中展示的词块列表：优先展示候选词（至多一页 `candidatePageSize` 个），尚无候选时回退显示当前读音。
  private var activeGlidePreviewWords: [String] {
    guard let preview = activeGlideLivePreview, !preview.isEmpty else { return [] }
    if !preview.candidates.isEmpty {
      return Array(preview.candidates.prefix(candidatePageSize))
    }
    return preview.reading.isEmpty ? [] : [preview.reading]
  }

  /// 更新滑行实时预览并直接渲染到正式候选栏词块，同步隐藏工具栏避免透明底板叠画。
  func setGlideLivePreview(_ preview: MetasequoiaGlidePreview?) {
    let normalized = preview.flatMap { $0.isEmpty ? nil : $0 }
    guard activeGlideLivePreview != normalized else { return }
    activeGlideLivePreview = normalized
    renderCandidateStrip()
  }

  /// 统一裁决顶栏（工具栏与候选/读音区）的互斥可见性，并在模式切换时施加与 Y 键盘对齐的双向过渡动效。
  private func syncTopStripVisibility(previousStripSnapshot: CandidateStripSnapshot? = nil) {
    // 工具栏内容可以隐藏，但 iOS 键盘扩展不能在组字开始和结束时改变顶栏高度；否则 UIKit 会重排键盘，表现为键盘抖动，严重时还会重新选择输入法。
    topStripModeTransitionController.syncMode(
      showsCandidates: stripShowsCandidates,
      toolbarRowHidden: toolbarRowHidden,
      container: compositionContainer,
      shortcutBar: shortcutBar,
      readingRow: readingRow,
      candidateContent: candidateContent,
      candidateScrollView: candidateScrollView,
      previousStripSnapshot: previousStripSnapshot,
      style: candidateTransitionStyle
    )
  }

  /// 节流并自适应合并的滑行实时预览：
  /// - 26 键常态 55ms（忙时 80ms）、九键常态 80ms（忙时 100ms），在途期间仅保留最新一帧轨迹；
  /// - 一轮预览完成后自动消费期间合并的最新轨迹，抬手时立即作废所有排队旧预览让位于提交。
  private func scheduleGlideLivePreview(samples: [GlideTyping.Sample], frames: [CGRect], pathLength: CGFloat? = nil) {
    guard glideActive, glideTypingArmed, frames.count == GlideTyping.letters.count,
          !samples.isEmpty else { return }
    let now = CACurrentMediaTime()
    guard glideLivePreviewCoalescer.submitOrCoalesce(
      samples: samples,
      frames: frames,
      pathLength: pathLength,
      now: now
    ) else { return }

    let generation = glideLivePreviewCoalescer.generation
    let canQuerySession = glideLivePreviewCanQuerySession && !hasPendingAsynchronousInput
    let landscape = isLandscape
    let semicolonFrame = typesShuangpinLetters ? currentKeyLayout?.semicolon : nil

    let completePreview: (MetasequoiaGlidePreview?) -> Void = { [weak self] preview in
      guard let self, self.glideActive, self.glideLivePreviewCoalescer.generation == generation else { return }
      let trailing = self.glideLivePreviewCoalescer.finishInFlight(
        generation: generation,
        now: CACurrentMediaTime()
      )
      if let preview, !preview.isEmpty {
        self.setGlideLivePreview(preview)
      }
      if let trailing {
        self.scheduleGlideLivePreview(
          samples: trailing.samples,
          frames: trailing.frames,
          pathLength: trailing.pathLength
        )
      }
    }

    #if GLIDE_ENGINE_LINKED
    // GlideBeam 仅面向中文 26 键全拼；双拼、纯英文与九键拖动走下方只读 `session.previewGlideAsync` 快速预览档。
    if GlideEnginePreference.shouldUseGlideBeam(
      isChineseMode: isChineseMode,
      inputScheme: inputScheme,
      usesLetterGrid: usesLetterGrid,
      isInLocalMode: isInLocalMode
    ), GlideBeamEngine.shared.isReady {
      let calibratedFrames = glideBeamCalibratedFrames(from: frames)
      GlideBeamEngine.shared.decodeScoredReadingsAsync(
        samples: samples, letters: GlideTyping.letterCodes, frames: calibratedFrames, limit: 3
      ) { [weak self] scored in
        guard let self, self.glideActive, self.glideLivePreviewCoalescer.generation == generation else { return }
        let readings = scored.map(\.reading)
        let scores = scored.map(\.score)
        guard let topReading = readings.first, !topReading.isEmpty else {
          completePreview(nil)
          return
        }
        if canQuerySession, let request = GlideTyping.request(
          frames: frames,
          samples: samples,
          bilingual: false,
          readings: readings,
          readingScores: scores,
          preview: true,
          landscape: landscape,
          posture: currentTouchPosture
        ) {
          self.session.previewGlideAsync(request, maxCandidates: self.candidatePageSize) { preview in
            if let preview, !preview.isEmpty {
              completePreview(preview)
            } else {
              completePreview(MetasequoiaGlidePreview(reading: topReading, candidates: Array(readings.prefix(3))))
            }
          }
        } else {
          completePreview(MetasequoiaGlidePreview(reading: topReading, candidates: Array(readings.prefix(3))))
        }
      }
      return
    }
    #endif

    // 拖动中的实时预览走只读 `"preview": true` 快速档（26 键预览不跑全词库双语扫描，九键紧凑 8×8 英文缓存 <0.5ms 可同步开启双语预览）。
    if canQuerySession, let request = GlideTyping.request(
      frames: frames,
      samples: samples,
      bilingual: inputScheme == .nineKey && bilingualGlideEnabled,
      preview: true,
      englishOnly: !isChineseMode,
      semicolon: semicolonFrame,
      landscape: landscape,
      posture: currentTouchPosture
    ) {
      session.previewGlideAsync(request, maxCandidates: candidatePageSize) { preview in
        completePreview(preview)
      }
      return
    }

    _ = glideLivePreviewCoalescer.finishInFlight(generation: generation, now: now)
    let keyPath = GlideLivePreviewPolicy.keyPathPreview(samples: samples, frames: frames)
    if !keyPath.isEmpty {
      setGlideLivePreview(MetasequoiaGlidePreview(reading: keyPath, candidates: []))
    }
  }

  /// 两种根手势各自结束，不清掉另一种手势仍持有的按键抑制。
  private func updateKeyHitSuppression() {
    (keyboardRoot as? KeyAreaStackView)?.suppressesKeyHits = glideActive || cursorSwipeActive
  }

  private var cursorSwipeAllowed: Bool {
    cursorSwipeEnabled && !cursorSwipeHadMultipleTouches && !hasComposition && !isInLocalMode && !replyKeyboardShown
      && !glideTypingArmed && !glideActive
      // 假名网格的横滑是选假名，所以假名九键的字母层不挂横滑光标；它的数字九宫格和 #+= 页与别的键面一样可以。
      && !(isChineseMode && inputScheme == .japaneseNineKey && !showsSymbols)
  }

  private func cancelCursorSwipeIfDocumentChanged() {
    if cursorSwipeActive && KeyboardHostContext.documentIdentifier(for: textDocumentProxy) != cursorSwipeDocument {
      endKeyboardCursorSwipe()
    }
  }

  /// 步进器失去文档或自行取消时，同时终止识别序列，旧的 changed 不能重新启动光标移动。
  private func endKeyboardCursorSwipe(cancelGesture: Bool = true) {
    if cursorSwipeActive {
      cursorMovement.cancel()
      updateSpaceKeyTitle()
    }
    cursorSwipeActive = false
    cursorSwipeDocument = nil
    updateKeyHitSuppression()
    if cancelGesture && (keyboardCursorPan.state == .began || keyboardCursorPan.state == .changed) {
      let enabled = keyboardCursorPan.isEnabled
      keyboardCursorPan.isEnabled = false
      keyboardCursorPan.isEnabled = enabled
    }
  }

  @objc private func handleKeyboardCursorPan(_ pan: UIPanGestureRecognizer) {
    switch pan.state {
    case .began:
      guard cursorSwipeAllowed, !cursorMovement.isActive,
            let document = KeyboardHostContext.documentIdentifier(for: textDocumentProxy) else {
        endKeyboardCursorSwipe()
        return
      }
      cursorSwipeActive = true
      cursorSwipeDocument = document
    case .changed:
      guard cursorSwipeActive else { return }
    case .ended, .cancelled, .failed:
      endKeyboardCursorSwipe(cancelGesture: false)
      return
    default: return
    }
    let translation = pan.translation(in: view)
    handleSpaceCursorMovement(pan.state, at: translation.x, verticalPosition: translation.y,
                              velocity: pan.velocity(in: view).x, space: nil)
    if cursorMovement.isActive { updateKeyHitSuppression() }
    else { endKeyboardCursorSwipe() }
  }

  /// 异步 GlideBeam/英文滑行解码代次，防止键盘收起或新输入到来后过期的异步结果覆盖当前会话。
  private var glideDecodeGeneration: UInt64 = 0
  /// 纯英文 26 键滑行刚上屏的词、是否附带自动前置空格及文档身份，供点击候选栏备选词替换并延续一键退格整词撤回。
  private var lastEnglishGlideWord: (word: String, leadingSpace: Bool, document: UUID?)?

  /// 为 GlideBeam 外部引擎叠加当前姿态（竖屏/横屏）学到的个人键心偏移：
  /// 优先采用 Rust `GlideKeyCalibrator` 学到的滑行专用偏移（与内置滑行引擎完全同源），尚未起效时退回点按 `touchOffsetTrainer` 补偿，并限幅在 ±0.35 键宽/键高内避免过偏。
  private func glideBeamCalibratedFrames(from frames: [CGRect]) -> [CGRect] {
    guard adaptiveTouchOffsetEnabled, !isCredentialField, !isVoiceOverRunning(),
          frames.count == GlideTyping.letters.count,
          !GlideTyping.isNineKeyFrames(frames) else {
      return frames
    }
    let landscape = isLandscape
    let posture = currentTouchPosture
    let rustGlideOffsets = session.cachedGlideCalibrationOffsets(landscape: landscape)
    return frames.enumerated().map { index, frame in
      let maxDX = frame.width * 0.35
      let maxDY = frame.height * 0.35
      let dx: CGFloat
      let dy: CGFloat
      if let rustGlideOffsets, index < rustGlideOffsets.count {
        let g = rustGlideOffsets[index]
        let gDX = CGFloat(g.dx) * frame.width
        let gDY = CGFloat(g.dy) * frame.height
        if abs(gDX) > 0.01 || abs(gDY) > 0.01 {
          dx = min(max(gDX, -maxDX), maxDX)
          dy = min(max(gDY, -maxDY), maxDY)
        } else {
          let key = String(GlideTyping.letters[index])
          let tapBias = touchOffsetTrainer.offset(forKey: key, keyFrame: frame, posture: posture)
          dx = min(max(tapBias.dx, -maxDX), maxDX)
          dy = min(max(tapBias.dy, -maxDY), maxDY)
        }
      } else {
        let key = String(GlideTyping.letters[index])
        let tapBias = touchOffsetTrainer.offset(forKey: key, keyFrame: frame, posture: posture)
        dx = min(max(tapBias.dx, -maxDX), maxDX)
        dy = min(max(tapBias.dy, -maxDY), maxDY)
      }
      guard abs(dx) > 0.01 || abs(dy) > 0.01 else { return frame }
      return frame.offsetBy(dx: dx, dy: dy)
    }
  }

  /// 供测试读取当前会话在指定姿态下由 Rust 导出的 26 键滑行校准偏移。
  func currentGlideCalibrationOffsets(landscape: Bool) -> [MetasequoiaInputSessionBridge.GlideCalibrationOffset]? {
    session.glideCalibrationOffsets(landscape: landscape)
  }

  /// 抬手：把这一笔交给 Engine，回应像轻点字母键那样渲染。Engine 不处理（方案或模式不对、解不出音节）时丢掉这一笔，一个键也不输入。
  private func typeGlide(_ samples: [GlideTyping.Sample], frames: [CGRect]) {
    synchronizeInputSchemePreference()
    if !hasComposition { syncSurroundingContext() }
    if !isChineseMode {
      typeEnglishGlide(samples, frames: frames)
      return
    }
    #if GLIDE_ENGINE_LINKED
    // GlideBeam 仅面向中文 26 键全拼；双拼与九键滑行直接交给 Rust 内置解码器。
    if GlideEnginePreference.shouldUseGlideBeam(
      isChineseMode: isChineseMode,
      inputScheme: inputScheme,
      usesLetterGrid: usesLetterGrid,
      isInLocalMode: isInLocalMode
    ) {
      if GlideBeamEngine.shared.isReady {
        let calibratedFrames = glideBeamCalibratedFrames(from: frames)
        if asynchronousInputEnabled {
          decodeGlideWithGlideBeamAsync(samples, frames: frames, calibratedFrames: calibratedFrames)
          return
        }
        let scored = GlideBeamEngine.shared.decodeScoredReadings(
          samples: samples, letters: GlideTyping.letterCodes, frames: calibratedFrames, limit: 5)
        fallbackGlideToSession(
          samples,
          frames: frames,
          readings: scored.map(\.reading),
          readingScores: scored.map(\.score))
        return
      }
      GlideBeamEngine.shared.prepare()
    }
    #endif
    fallbackGlideToSession(samples, frames: frames)
  }

  private func fallbackGlideToSession(
    _ samples: [GlideTyping.Sample],
    frames: [CGRect],
    readings: [String] = [],
    readingScores: [Double] = []
  ) {
    let semicolonFrame = typesShuangpinLetters ? currentKeyLayout?.semicolon : nil
    guard glideTypingArmed,
          let request = GlideTyping.request(
            frames: frames,
            samples: samples,
            bilingual: (inputScheme == .quanpin || inputScheme == .nineKey || typesShuangpinLetters) && bilingualGlideEnabled,
            readings: readings,
            readingScores: readingScores,
            semicolon: semicolonFrame,
            landscape: isLandscape,
            posture: currentTouchPosture) else {
      stopGlideLivePreview()
      return
    }
    let digitsBefore = inputScheme == .nineKey ? currentNineKeyEditingText : ""
    let traceLandscape = isLandscape
    let traceStrokeId: UInt64? = (inputScheme == .nineKey && NineKeyGlideTraceRecorder.shared.isEnabled)
      ? NineKeyGlideTraceRecorder.shared.allocateStrokeId()
      : nil
    let traceStartedAt = traceStrokeId != nil ? CFAbsoluteTimeGetCurrent() : 0
    let recordNineKeyGlideUndo: (MetasequoiaInputSnapshot) -> Void = { [weak self] snapshot in
      guard let self else { return }
      if self.inputScheme == .nineKey {
        self.nineKeyLastGlideUndo = NineKeyGlideUndoRecord.make(
          digitsBefore: digitsBefore,
          editingTextAfter: snapshot.editingText
        )
      } else {
        self.nineKeyLastGlideUndo = nil
      }
      if self.inputScheme == .nineKey {
        self.activeNineKeyTraceStrokeId = NineKeyGlideTraceBridge.recordStroke(
          strokeId: traceStrokeId,
          frames: frames,
          samples: samples,
          landscape: traceLandscape,
          digitsBefore: digitsBefore,
          snapshot: snapshot,
          startedAt: traceStartedAt
        )
      }
    }
    if asynchronousInputEnabled {
      glideDecodeGeneration &+= 1
      let generation = glideDecodeGeneration
      let accepted = session.enqueueGlide(request) { [weak self] snapshot in
        guard let self else { return }
        guard self.glideDecodeGeneration == generation else {
          self.stopGlideLivePreview()
          return
        }
        guard snapshot.isHandled else {
          _ = NineKeyGlideTraceBridge.recordStroke(
            strokeId: traceStrokeId, frames: frames, samples: samples, landscape: traceLandscape,
            digitsBefore: digitsBefore, snapshot: snapshot, startedAt: traceStartedAt)
          self.stopGlideLivePreview()
          return
        }
        self.clearGlideLivePreviewState()
        if !snapshot.preedit.isEmpty { self.glideUndoTracker.markGlideDecoded() }
        self.render(snapshot, compositionOrigin: .glide)
        recordNineKeyGlideUndo(snapshot)
      }
      if accepted { return }
    }
    let snapshot = session.glide(request)
    guard snapshot.isHandled else {
      _ = NineKeyGlideTraceBridge.recordStroke(
        strokeId: traceStrokeId, frames: frames, samples: samples, landscape: traceLandscape,
        digitsBefore: digitsBefore, snapshot: snapshot, startedAt: traceStartedAt)
      stopGlideLivePreview()
      return
    }
    clearGlideLivePreviewState()
    if !snapshot.preedit.isEmpty { glideUndoTracker.markGlideDecoded() }
    render(snapshot, compositionOrigin: .glide)
    recordNineKeyGlideUndo(snapshot)
  }

  /// 纯英文 26 键滑行抬手解码：只读请求 Rust 676 桶双通道英文引擎，支持上文二元/三元语境重排、智能前置空格、句首/Shift 大小写、滑后一键退格整词撤销与候选栏备选词替换。
  private func typeEnglishGlide(_ samples: [GlideTyping.Sample], frames: [CGRect]) {
    guard englishGlideArmed,
          let request = GlideTyping.request(
            frames: frames,
            samples: samples,
            preview: false,
            englishOnly: true,
            landscape: isLandscape,
            posture: currentTouchPosture) else {
      stopGlideLivePreview()
      return
    }
    syncSurroundingContext()
    if asynchronousInputEnabled {
      glideDecodeGeneration &+= 1
      let generation = glideDecodeGeneration
      session.previewGlideAsync(request, maxCandidates: candidatePageSize) { [weak self] preview in
        guard let self else { return }
        guard self.glideDecodeGeneration == generation, !self.isChineseMode else {
          self.stopGlideLivePreview()
          return
        }
        self.commitEnglishGlidePreview(preview)
      }
      return
    }
    commitEnglishGlidePreview(session.englishGlide(request, maxCandidates: candidatePageSize))
  }

  private func applyEnglishGlideCasing(_ word: String, caseState: LetterCaseState) -> String {
    switch caseState {
    case .lowercase:
      return word
    case .shifted:
      guard let first = word.first else { return word }
      if first.isUppercase { return word }
      return first.uppercased() + word.dropFirst()
    case .capsLock:
      return word.uppercased()
    }
  }

  private func commitEnglishGlidePreview(_ preview: MetasequoiaGlidePreview?) {
    guard let preview, !preview.reading.isEmpty else {
      stopGlideLivePreview()
      return
    }
    clearGlideLivePreviewState()
    let caseState = letterCaseState
    let committedWord = applyEnglishGlideCasing(preview.reading, caseState: caseState)
    let alternatives: [String] = {
      var list: [String] = [committedWord]
      for candidate in preview.candidates {
        let cased = applyEnglishGlideCasing(candidate, caseState: caseState)
        if !cased.isEmpty && !list.contains(cased) {
          list.append(cased)
        }
      }
      return list
    }()
    let before = textDocumentProxy.documentContextBeforeInput ?? ""
    let needsLeadingSpace: Bool = {
      guard let lastScalar = before.unicodeScalars.last else { return false }
      return CharacterSet.alphanumerics.contains(lastScalar)
        || ".,!?;:)]}\"'".unicodeScalars.contains(lastScalar)
    }()
    let writtenText = (needsLeadingSpace ? " " : "") + committedWord
    insertDirectText(writtenText)
    if caseState == .shifted {
      consumeOneShotShiftAfterCharacter()
    }
    let document = KeyboardHostContext.documentIdentifier(for: textDocumentProxy)
    glideUndoTracker.markGlideDecoded()
    glideUndoTracker.recordCommittedIfFromGlide(
      text: writtenText,
      stillComposing: false,
      document: document)
    lastEnglishGlideWord = (committedWord, needsLeadingSpace, document)
    englishSuggestionPrefix = committedWord
    englishSuggestionDocument = document
    englishSuggestionCorrected = false
    updateCandidateStrip(preedit: "", candidates: alternatives)
  }

  /// 点击纯英文滑行候选栏中的备选词，就地替换刚滑入的英文词，并保留单键 ⌫ 整词撤回能力。
  private func useEnglishGlideCandidate(at index: Int) -> Bool {
    guard let tracked = lastEnglishGlideWord else { return false }
    lastEnglishGlideWord = nil
    guard visibleCandidates.indices.contains(index),
          tracked.document == KeyboardHostContext.documentIdentifier(for: textDocumentProxy),
          let before = textDocumentProxy.documentContextBeforeInput,
          before.hasSuffix(tracked.word) else {
      return false
    }
    let chosen = visibleCandidates[index]
    if chosen != tracked.word {
      for _ in 0..<tracked.word.count { deleteOwnBackward() }
      insertDirectText(chosen)
      // 备选词替换后继续保留滑后单键 ⌫ 整词撤回（含原本自动补入的前置空格）。
      let replacedText = (tracked.leadingSpace ? " " : "") + chosen
      glideUndoTracker.markGlideDecoded()
      glideUndoTracker.recordCommittedIfFromGlide(
        text: replacedText,
        stillComposing: false,
        document: tracked.document)
    }
    updateCandidateStrip(preedit: "", candidates: [])
    return true
  }

  /// GlideBeam 异步多读音解码：在后台队列取 Top 5 读音候选及真实分数，一次性随轨迹提交到共享 `msime_client_glide` 会话入口。
  /// 由 Rust 引擎统一完成 `'` 续滑分隔、个人词频/上文重排、次优读音候选合并、中英混合竞争与无果无缝回退，绝不误清已有组字。
  #if GLIDE_ENGINE_LINKED
  private func decodeGlideWithGlideBeamAsync(
    _ samples: [GlideTyping.Sample],
    frames: [CGRect],
    calibratedFrames: [CGRect]
  ) {
    guard glideTypingArmed else {
      stopGlideLivePreview()
      return
    }
    glideDecodeGeneration &+= 1
    let generation = glideDecodeGeneration
    GlideBeamEngine.shared.decodeScoredReadingsAsync(
      samples: samples, letters: GlideTyping.letterCodes, frames: calibratedFrames, limit: 5
    ) { [weak self] scored in
      guard let self else { return }
      guard self.glideDecodeGeneration == generation, self.glideTypingArmed else {
        self.stopGlideLivePreview()
        return
      }
      self.fallbackGlideToSession(
        samples,
        frames: frames,
        readings: scored.map(\.reading),
        readingScores: scored.map(\.score))
    }
  }
  #endif

  /// 字母键此刻是不是 26 键双拼：中文模式、双拼方案、不画 14/18 键网格、不在本地模式。
  private var typesShuangpinLetters: Bool { isChineseMode && usesShuangpin && !usesLetterGrid && !isInLocalMode }

  /// 字母键此刻是不是 26 键全拼：中文模式、全拼方案、不画 14/18 键网格、不在本地模式。
  private var typesQuanpinLetters: Bool { isChineseMode && inputScheme == .quanpin && !usesLetterGrid && !isInLocalMode }

  /// 已注册给会话的键位几何（#10018）。代次每注册一次加一，测试据此数注册了几次。
  private(set) var keyGeometryRegistration = TouchPointPolicy.Registration()

  /// 带着按下点交给引擎（`msime_client_touch_character`）的按键数，测试据此分辨一键走的是哪个入口。
  private(set) var touchCharacterCount = 0

  /// 此刻是否开着 VoiceOver：读屏的双击落在键的激活点，不是手指的落点。测试替换它来模拟读屏。
  var isVoiceOverRunning: () -> Bool = { UIAccessibility.isVoiceOverRunning }

  /// 键位几何缓存键：只要键区尺寸、单手/位置/方案或微软 `;` 显隐未变，逐键无需重复做 26 次坐标变换。
  private struct KeyLayoutCacheKey: Equatable {
    let rootSize: CGSize
    let oneHanded: KeyboardOneHandedMode
    let placement: KeyboardPlacement
    let scheme: ChineseInputScheme
    let semicolonHidden: Bool
    let firstLetterFrame: CGRect
  }
  private var cachedKeyLayoutKey: KeyLayoutCacheKey?
  private var cachedKeyLayout: TouchPointPolicy.Layout?

  /// 键区里此刻 26 个字母键（及微软双拼 `;` 键）或九宫格 `2..9` 键的布局矩形，坐标系与按键记下的按下点相同。
  private var currentKeyLayout: TouchPointPolicy.Layout? {
    guard let root = keyboardRoot as? KeyAreaStackView else {
      cachedKeyLayoutKey = nil
      cachedKeyLayout = nil
      return nil
    }
    if inputScheme == .nineKey && isChineseMode && !showsSymbols && !isInLocalMode {
      var digitFrames: [Int: CGRect] = [:]
      if let native = iosNativeNineKeyView, !native.isHidden {
        for digit in 2...9 {
          if let btn = native.digitButtons[digit] {
            digitFrames[digit] = KeyAreaStackView.layoutFrame(of: btn, in: root)
          }
        }
      } else {
        for entry in nineKeyGridKeys where (2...9).contains(entry.digit) {
          digitFrames[entry.digit] = KeyAreaStackView.layoutFrame(of: entry.button, in: root)
        }
      }
      guard let layout = TouchPointPolicy.nineKeyLayout(digitFrames: digitFrames) else {
        cachedKeyLayoutKey = nil
        cachedKeyLayout = nil
        return nil
      }
      return layout
    }
    guard glideLetterKeys.count == GlideTyping.letters.count,
          !letterRowViews.isEmpty, letterRowViews.allSatisfy({ !$0.isHidden }) else {
      cachedKeyLayoutKey = nil
      cachedKeyLayout = nil
      return nil
    }
    let semicolonHidden = microsoftFinalKey?.isHidden ?? true
    let firstFrame = KeyAreaStackView.layoutFrame(of: glideLetterKeys[0], in: root)
    let key = KeyLayoutCacheKey(
      rootSize: root.bounds.size,
      oneHanded: oneHandedMode,
      placement: keyboardPlacement,
      scheme: inputScheme,
      semicolonHidden: semicolonHidden,
      firstLetterFrame: firstFrame
    )
    if key == cachedKeyLayoutKey, let cachedKeyLayout {
      return cachedKeyLayout
    }
    let letters = glideLetterKeys.map { KeyAreaStackView.layoutFrame(of: $0, in: root) }
    let semicolon = semicolonHidden ? nil : microsoftFinalKey.map { KeyAreaStackView.layoutFrame(of: $0, in: root) }
    let layout = TouchPointPolicy.Layout(letters: letters, semicolon: semicolon)
    cachedKeyLayoutKey = key
    cachedKeyLayout = layout
    return layout
  }

  /// 保证会话里注册着键区此刻的几何，返回它的代次。旋转、单手、分离、键距和行距调整、微软 `;` 显隐都会改变布局矩形，这时换一个代次重新注册；没变、会话里也还是这份几何时不发。拼不出几何或引擎拒绝时为 nil，这一键不带落点。
  private func registeredKeyGeometryID() -> UInt32? {
    guard let layout = currentKeyLayout else { return nil }
    guard keyGeometryRegistration.needsRegistering(layout, sessionID: session.keyGeometryID) else {
      return keyGeometryRegistration.id
    }
    let id = keyGeometryRegistration.advance(to: layout)
    guard let request = TouchPointPolicy.request(id: id, layout: layout), session.setKeyGeometry(request, id: id) else {
      keyGeometryRegistration.reset()
      return nil
    }
    registeredKeyGeometryRequest = request
    exportKeyGeometry()
    return id
  }

  /// 最近一次注册成功的几何 JSON，原样留给调试导出。
  private var registeredKeyGeometryRequest: Data?
  /// 上次写进导出文件的内容，没变就不重写。
  private var exportedKeyGeometryRequest: Data?

  /// 键位几何调试导出的目录：诊断日志（`diagnostic_log.server`）开着时是共享状态目录下的 `debug`，关着时为 nil（`configureDiagnosticLog` 设它，测试可以直接指向临时目录）。
  var keyGeometryExportDirectory: URL?
  /// 导出文件名，与 Android 的 `debug/key-geometry.json` 相同。
  static let keyGeometryExportFile = "key-geometry.json"

  /// 调试导出（#10018）：把键盘真正注册给引擎的几何 JSON 原样写进 `keyGeometryExportDirectory`，评测拿它替换参考布局。只在注册成功或刚打开诊断日志时写，内容没变不重写；写不了（没有完全访问权限进不了 App Group）只记一行日志，不影响打字。
  private func exportKeyGeometry() {
    guard let directory = keyGeometryExportDirectory, let request = registeredKeyGeometryRequest,
          request != exportedKeyGeometryRequest else { return }
    do {
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
      try request.write(to: directory.appendingPathComponent(Self.keyGeometryExportFile), options: .atomic)
      exportedKeyGeometryRequest = request
    } catch {
      DiagnosticLog.shared.write("key_geometry_export_failed")
    }
  }

  /// 键区此刻会注册给引擎的键位几何 JSON（代次记为 1），XCTest 据此在模拟器上按指定宽度和特征导出几何；键盘真正注册的那份由 `exportKeyGeometry` 写出。字母行没在显示时为 nil。
  var keyGeometryExport: Data? {
    currentKeyLayout.flatMap { TouchPointPolicy.request(id: 1, layout: $0) }
  }

  /// 给数字行、三排字母、三排符号和底部功能键那一排各插入一段中缝，默认隐藏，分离时由 `updateKeyboardLayout` 显示。
  ///
  /// 中缝要有自己的宽度，所以原来 `.fillEqually` 的排改成 `.fill` 再给字符键加上等宽约束，不分离时排出来和原来一样。字符键的中缝位置按 `KeyboardSplitLayout.leftKeyCount` 定，是固定的，不随 `;` 等键的显隐移动；底部那一排的中缝在两个空格键之间。
  private func installSplitGaps(in root: UIStackView) {
    let rows = ([numberRowView as UIView?, symbolExtraRowView as UIView?].compactMap { $0 } + letterRowViews + symbolRowViews + symbolLayerRowViews).compactMap { $0 as? UIStackView }
    for row in rows {
      installSplitGap(in: row, root: root)
    }
    if let space = spaceButton {
      insertSplitGap(into: actionRow, after: space, root: root)
      actionSplitGap = splitGaps.last
    }
  }

  private func installSplitGap(in row: UIStackView, root: UIStackView) {
    let characterKeys = row.arrangedSubviews.filter { ($0 as? KeyboardKeyButton)?.isFunctionKey != true }
    guard !characterKeys.isEmpty else { return }
    if row.distribution == .fillEqually {
      row.distribution = .fill
      for key in characterKeys.dropFirst() {
        let width = key.widthAnchor.constraint(equalTo: characterKeys[0].widthAnchor)
        // `;` 只在微软双拼和粤语双拼下显示：等宽约束低于 required，让 stack view 隐藏它时的零宽约束胜出。
        if key === microsoftFinalKey { width.priority = .init(999) }
        width.isActive = true
      }
    }
    insertSplitGap(into: row, after: characterKeys[KeyboardSplitLayout.leftKeyCount(characterKeys.count) - 1], root: root)
    // 第三排字母：手机键面没有 ，。，按看得见的七个字母另插一段中缝（见 `tabletOnlySplitGap`）。
    if let comma = letterRowPunctuationKeys.first, characterKeys.contains(where: { $0 === comma }) {
      tabletOnlySplitGap = splitGaps.last
      let letters = characterKeys.filter { key in !letterRowPunctuationKeys.contains { $0 === key } }
      insertSplitGap(into: row, after: letters[KeyboardSplitLayout.leftKeyCount(letters.count) - 1], root: root)
      phoneOnlySplitGap = splitGaps.last
    }
  }

  private func insertSplitGap(into row: UIStackView, after key: UIView, root: UIStackView) {
    guard let index = row.arrangedSubviews.firstIndex(of: key) else { return }
    let gap = UIView()
    gap.accessibilityIdentifier = "splitKeyboardGap"
    gap.isAccessibilityElement = false
    gap.isHidden = true
    row.insertArrangedSubview(gap, at: index + 1)
    // 中缝两侧各还有一个键距，宽度减去它们，两半最里面的键之间正好空出 `gapRatio`（见 `KeyboardSplitLayout.gapViewWidth`）。低于 required，隐藏时让 stack view 的零宽约束胜出。
    let width = gap.widthAnchor.constraint(
      equalTo: root.widthAnchor, multiplier: KeyboardSplitLayout.gapRatio,
      constant: -2 * CGFloat(KeyboardLayoutPreference.keySpacing))
    width.priority = .init(999)
    width.isActive = true
    splitGaps.append(gap)
    splitGapWidths.append(width)
  }

  /// A key in the nine-key sidebar: text only, on the sidebar's translucent fill. The fill, outline and shadow decorateKey gives a grid key are all removed - a shadow left under a clear key draws as a grey block offset from its title.
  private static func drawBareInSidebar(_ button: UIButton) {
    button.configuration?.background.backgroundColor = .clear
    button.configuration?.background.customView = nil
    button.configuration?.background.strokeWidth = 0
    button.layer.shadowOpacity = 0
  }

  private func makeNineKeyLayout() -> UIView {
    nineKeyContainer.axis = .horizontal
    nineKeyContainer.spacing = 6
    let sidebar = UIView()
    sidebar.accessibilityIdentifier = "nineKeySidebar"
    sidebar.backgroundColor = KeyboardTheme.current.opaqueKeyBackground.withAlphaComponent(0.5)
    sidebar.layer.cornerRadius = 8
    punctuationStack.axis = .vertical
    punctuationStack.distribution = .fillEqually
    // ，。？ 在左边竖排，与网格的三行对齐；！ 在右列底部，与 Android 的 rebuildNineKeyRows 一致。
    for symbol in Self.nineKeySidebarMarks {
      let button = makeKey(title: symbol, accessibilityLabel: "符号 \(symbol)") { [weak self] in
        guard let self else { return }
        countKeyPress(TypingKeyID.punctuation)
        handleSymbol(symbol)
      }
      Self.drawBareInSidebar(button)
      punctuationStack.addArrangedSubview(button)
    }
    // 「右侧大回车」去掉右列的 ！，把它接在符号栏默认标点的末尾，四个键平分符号栏（`applyNineKeyTallReturn`）；其他样式隐藏。
    let closingMark = Self.nineKeyClosingMark
    let sidebarClosing = makeKey(title: closingMark, accessibilityLabel: "符号 \(closingMark)") { [weak self] in
      guard let self else { return }
      countKeyPress(TypingKeyID.punctuation)
      handleSymbol(closingMark)
    }
    Self.drawBareInSidebar(sidebarClosing)
    sidebarClosing.accessibilityIdentifier = "nineKeySidebarClosingMark"
    sidebarClosing.isHidden = true
    nineKeySidebarClosingMark = sidebarClosing
    punctuationStack.addArrangedSubview(sidebarClosing)
    numberPadSidebar.axis = .vertical
    numberPadSidebar.spacing = 7
    let operators = numberPadOperators
    operators.axis = .vertical
    operators.spacing = 7
    let operatorScroll = CandidateScrollView()
    operatorScroll.accessibilityIdentifier = "numberPadOperatorScroll"
    operatorScroll.showsVerticalScrollIndicator = true
    operators.translatesAutoresizingMaskIntoConstraints = false
    operatorScroll.addSubview(operators)
    NSLayoutConstraint.activate([
      operators.leadingAnchor.constraint(equalTo: operatorScroll.contentLayoutGuide.leadingAnchor),
      operators.trailingAnchor.constraint(equalTo: operatorScroll.contentLayoutGuide.trailingAnchor),
      operators.topAnchor.constraint(equalTo: operatorScroll.contentLayoutGuide.topAnchor),
      operators.bottomAnchor.constraint(equalTo: operatorScroll.contentLayoutGuide.bottomAnchor),
      operators.widthAnchor.constraint(equalTo: operatorScroll.frameLayoutGuide.widthAnchor),
    ])
    numberPadSidebar.addArrangedSubview(operatorScroll)
    for (index, symbol) in NineKeySidebar.defaultDigitSymbols.enumerated() {
      operators.addArrangedSubview(makeDigitSidebarKey(symbol, index: index, custom: false))
    }
    let more = makeKey(title: "#+=", accessibilityLabel: "更多符号", function: true) { [weak self] in
      self?.countKeyPress(TypingKeyID.layer)
      self?.toggleMoreSymbols()
    }
    Self.drawBareInSidebar(more)
    more.accessibilityIdentifier = "numberPadMoreSymbols"
    operators.addArrangedSubview(more)
    let symbols = makeKey(title: "符", accessibilityLabel: "符号", function: true) { [weak self] in
      self?.countKeyPress(TypingKeyID.symbol)
      self?.showSymbolPanel()
    }
    symbols.configuration?.contentInsets = .zero
    symbols.accessibilityIdentifier = "numberPadSymbolPanelKey"
    Self.drawBareInSidebar(symbols)
    numberPadSidebar.addArrangedSubview(symbols)
    numberPadSymbolsKey = symbols
    customSidebarScroll.accessibilityIdentifier = "nineKeyCustomSidebar"
    customSidebarScroll.isHidden = true
    for content in [punctuationStack, customSidebarScroll, numberPadSidebar, makeSpellingStrip()] {
      content.translatesAutoresizingMaskIntoConstraints = false
      sidebar.addSubview(content)
      NSLayoutConstraint.activate([
        content.leadingAnchor.constraint(equalTo: sidebar.leadingAnchor),
        content.trailingAnchor.constraint(equalTo: sidebar.trailingAnchor),
        content.topAnchor.constraint(equalTo: sidebar.topAnchor),
        content.bottomAnchor.constraint(equalTo: sidebar.bottomAnchor),
      ])
    }
    nineKeyContainer.addArrangedSubview(sidebar)
    nineKeySidebarView = sidebar
    nineSidebarWidth = sidebar.widthAnchor.constraint(equalTo: nineKeyContainer.widthAnchor, multiplier: 0.14)
    nineSidebarWidth?.isActive = true
    let nineKeyGrid = UIStackView()
    nineGrid = nineKeyGrid
    nineKeyGrid.axis = .vertical
    nineKeyGrid.spacing = 7
    nineKeyGrid.distribution = .fillEqually
    nineKeyContainer.addArrangedSubview(nineKeyGrid)
    // 笔画键与九键网格占同一格：笔画方案沿用九键的标点栏、删除列和动作行，只换中间这块。
    let strokePadView = StrokeKeypadView(makeKey: { [unowned self] title, label, action in
      makeKey(title: title, accessibilityLabel: label, action: action)
    })
    strokePadView.isHidden = true
    strokePadView.onStroke = { [weak self] key in
      self?.countKeyPress(TypingKeyID.character(key))
      self?.handleStrokeKey(key)
    }
    strokeKeys = strokePadView
    nineKeyContainer.addArrangedSubview(strokePadView)
    // 九格都显示数字提示并提供长按数字；1 键短按把常用标点放进候选条（`showNineKeyQuickSymbols`），不把 1 送进拼音引擎，符号面板从底行的 符 打开。分词仍由右列中间键承担。
    for rowIndex in 0..<3 {
      let row = makeRow()
      for column in 0..<3 {
        let digit = rowIndex * 3 + column + 1
        let letters = Self.nineKeyLetters[digit]
        let button = makeKey(
          title: letters ?? Self.nineKeySymbolsFace,
          accessibilityLabel: letters.map { "\(digit) \($0)" } ?? "1 符号"
        ) { [weak self] in
          guard let self else { return }
          self.countKeyPress(self.numberPadKeyID(digit))
          if self.showsSymbols {
            self.typeNumberPadText(String(digit))
          }
          else if letters == nil && self.inputScheme != .nineKeyShuangpin { self.showNineKeyQuickSymbols() }
          else {
            let record = (self.nineKeyGridKeys.first(where: { $0.digit == digit })?.button as? KeyboardKeyButton)?.takeTouchDownRecord()
            self.handleCharacter(String(digit), touchDown: record?.point, isRealTouch: record?.isRealTouch ?? false)
          }
        }
        // 连续输入时，按压状态直接跟随手指，不在抬指后继续缩放。
        if let keyButton = button as? KeyboardKeyButton {
          keyButton.animatesPressFeedback = false
          keyButton.recordsTouchDown = (2...9).contains(digit)
        }
        button.accessibilityIdentifier = "nineKey\(digit)"
        if var configuration = button.configuration {
          configuration.contentInsets = .zero
          configuration.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { attributes in
            var attributes = attributes
            attributes.font = KeyboardTheme.current.usesMonospacedFont
              ? .monospacedSystemFont(ofSize: 21, weight: .medium) : .systemFont(ofSize: 21, weight: .medium)
            return attributes
          }
          button.configuration = configuration
        }
        button.titleLabel?.adjustsFontSizeToFitWidth = true
        button.titleLabel?.minimumScaleFactor = 0.7
        let number = UILabel()
        number.text = String(digit)
        number.font = .systemFont(ofSize: 10)
        number.textColor = KeyboardTheme.current.secondary
        number.accessibilityIdentifier = "keyNumberHint"
        number.translatesAutoresizingMaskIntoConstraints = false
        number.isAccessibilityElement = false
        button.addSubview(number)
        // 数字提示画在右上角，与 26 键的符号角标同一位置和颜色（距上边 3pt、右边 5pt，皮肤的次要色，`attachCornerHintLabel`），键面文字因此居中，不再为提示下移。
        NSLayoutConstraint.activate([
          number.topAnchor.constraint(equalTo: button.topAnchor, constant: 3),
          number.trailingAnchor.constraint(equalTo: button.trailingAnchor, constant: -5),
        ])
        button.tag = digit
        let hold = UILongPressGestureRecognizer(target: self, action: #selector(handleNineKeyHold(_:)))
        // 0.5 秒与 UIKit 自己的默认值、HarmonyOS `LongPressGesture` 的默认 500ms 一致；Android 这里用系统长按时长 `ViewConfiguration.getLongPressTimeout()`，12 起默认 400ms、之前 500ms。原来的 0.3 秒比哪一端都短，主线程稍一卡顿，一次普通的点按就会被当成长按、弹出菜单而不出字。
        hold.minimumPressDuration = Self.nineKeyHoldDuration
        hold.name = "nineKeyDigitHold"
        hold.delegate = self
        button.addGestureRecognizer(hold)
        button.accessibilityHint = letters.map { "长按输入 \(digit) 或 \($0)" } ?? "长按输入 1"
        if let key = button as? KeyboardKeyButton {
          key.recordsTouchDown = (2...9).contains(digit)
          key.nineKeySwipeDigit = digit
          key.nineKeySwipeHasLetters = letters != nil
          key.nineKeySwipeHint = number
          key.nineKeySwipeMode = { [weak self] in self?.activeNineKeySwipeDigits ?? .off }
          key.onNineKeySwipe = { [weak self, weak key] gesture in
            guard let self, let key else { return }
            self.handleNineKeySwipe(gesture, from: key, digit: digit)
          }
          key.onNineKeySwipeDrag = { [weak self, weak key] windowPoint, ended in
            guard let self, let key else { return }
            self.trackKeyHoldOptions(from: key, windowPoint: windowPoint, ended: ended)
          }
          key.onNineKeySwipeDragCancelled = { [weak self, weak key] in
            guard let self, let key, self.nineKeyHoldTriggerKey === key else { return }
            self.dismissNineKeyHoldOptions()
          }
        }
        nineKeyGridKeys.append(
          NineKeyGridKey(button: button, digit: digit, letters: letters, numberHint: number))
        row.addArrangedSubview(button)
      }
      nineKeyGrid.addArrangedSubview(row)
      nineKeyRows.append(row)
    }
    let controls = UIStackView()
    nineControls = controls
    controls.axis = .vertical
    controls.spacing = 7
    controls.distribution = .fillEqually
    // ⌫、中间键和 ！ 各占这一列的三分之一，与网格的三行对齐。组字时按住 ⌫ 会丢掉整个组字（`repeatBackspace`），这就是设计稿拼音网格上的重输；Android 也是这样取舍的，这个位置改放分隔符。
    let delete = makeDeleteKey()
    delete.accessibilityIdentifier = "nineKeyDelete"
    controls.addArrangedSubview(delete)
    nineKeyDeleteKey = delete
    let middle = makeKey(title: "", accessibilityLabel: "", function: true) { [weak self] in
      self?.handleNineKeyMiddleKey()
    }
    middle.configuration?.contentInsets = .zero
    middle.configuration?.titleTextAttributesTransformer = Self.functionLabelTransformer
    middle.accessibilityIdentifier = "nineKeyMiddleKey"
    nineKeyMiddleButton = middle
    controls.addArrangedSubview(middle)
    let closing = Self.nineKeyClosingMark
    // 写出的是此刻的键面：英文和写 ASCII 标点的方案借来的数字九宫格上是 !（`nineKeyClosingFace`，`updateKeyboardLayout` 换键面）。
    let exclamation = makeKey(title: closing, accessibilityLabel: "符号 \(closing)", function: true) { [weak self] in
      guard let self else { return }
      countKeyPress(TypingKeyID.punctuation)
      handleSymbol(nineKeyClosingFace)
    }
    exclamation.configuration?.contentInsets = .zero
    exclamation.accessibilityIdentifier = "nineKeyClosingMark"
    nineKeyClosingButton = exclamation
    controls.addArrangedSubview(exclamation)
    nineKeyContainer.addArrangedSubview(controls)
    // 符固定在第三排，运算符按同一排高滚动，避免五项挤在三排高度里。排高取右列的 ⌫：「右侧大回车」的数字层把这个 符 移到底行、在这里隐藏，它的排高约束因此略低于 required，隐藏时让给 stack view 的零高约束。
    for button in operators.arrangedSubviews {
      button.heightAnchor.constraint(equalTo: delete.heightAnchor).isActive = true
    }
    let symbolsHeight = symbols.heightAnchor.constraint(equalTo: delete.heightAnchor)
    symbolsHeight.priority = .init(999)
    symbolsHeight.isActive = !symbols.isHidden
    numberPadSymbolsHeight = symbolsHeight
    controls.widthAnchor.constraint(equalTo: sidebar.widthAnchor).isActive = true
    return nineKeyContainer
  }

  /// 数字九宫格左列的一项。出厂表（`custom` 为 false）照原来的运算符键：读作「运算符 +」，按数字页的路径上屏（`typeNumberPadText`）；半角语境在出厂表后追加的符号（`extra`，`NineKeySidebar.asciiDigitExtras`）走同一条路径，读作「符号 @」；自定义表的项读作「符号 …」，按 `insertSidebarLiteral` 上屏，标识是 `numberPadSidebarSymbol` 加下标。
  private func makeDigitSidebarKey(_ symbol: String, index: Int, custom: Bool, extra: Bool = false) -> UIButton {
    let button = makeKey(title: symbol, accessibilityLabel: custom || extra ? "符号 \(symbol)" : "运算符 \(symbol)") { [weak self] in
      guard let self else { return }
      countKeyPress(TypingKeyID.punctuation)
      if custom { insertSidebarLiteral(symbol, digits: true) } else { typeNumberPadText(symbol) }
    }
    Self.drawBareInSidebar(button)
    if custom { button.accessibilityIdentifier = "numberPadSidebarSymbol\(index)" }
    return button
  }

  /// 字母层自定义左列的一项：按 `insertSidebarLiteral` 上屏，标识是 `nineKeySidebarSymbol` 加下标。「……」这类两个字宽的符号缩小字号，不折行。
  private func makeLetterSidebarKey(_ symbol: String, index: Int) -> UIButton {
    let button = makeKey(title: symbol, accessibilityLabel: "符号 \(symbol)") { [weak self] in
      guard let self else { return }
      countKeyPress(TypingKeyID.punctuation)
      insertSidebarLiteral(symbol, digits: false)
    }
    Self.drawBareInSidebar(button)
    button.titleLabel?.adjustsFontSizeToFitWidth = true
    button.titleLabel?.minimumScaleFactor = 0.5
    button.accessibilityIdentifier = "nineKeySidebarSymbol\(index)"
    return button
  }

  /// 按两张符号表换左列的键，表和语境没变时不做事。字母层：空表时左列是原来的 ，。？（`punctuationStack`，右侧大回车时末尾接 ！），自定义表换成 `customSidebarScroll`。数字层：空表是原来的四个运算符，半角语境（数字九宫格右列是 ASCII `!` 的那些，`symbolLayerIsChinese` 为 false）再按 `@ : ; ( ) ' " $` 的顺序追加还没有的半角符号；自定义表换成用户的表，不追加（`TouchKeyLayoutStyle.numberPadSidebarSymbols`）。几种都在同一个滚动栈里、#+= 总在最后，每项与右列的 ⌫ 同高；切中英文、进出本地模式或换方案时随 `updateKeyboardLayout` 重建。
  private func applySidebarSymbols(_ style: TouchKeyLayoutStyle) {
    if !NineKeySidebar.same(style.nineKeySidebar, builtLetterSidebar) {
      builtLetterSidebar = style.nineKeySidebar
      customSidebarScroll.buttons.forEach { $0.removeFromSuperview() }
      customSidebarScroll.buttons = style.nineKeySidebar.enumerated().map { index, symbol in
        let button = makeLetterSidebarKey(symbol, index: index)
        customSidebarScroll.addSubview(button)
        return button
      }
      customSidebarScroll.setContentOffset(.zero, animated: false)
    }
    let custom = !style.digitSidebar.isEmpty
    let extras = !custom && !symbolLayerIsChinese
    if !NineKeySidebar.same(style.digitSidebar, builtDigitSidebar) || extras != builtDigitSidebarExtras,
       let delete = nineKeyDeleteKey {
      builtDigitSidebar = style.digitSidebar
      builtDigitSidebarExtras = extras
      for key in numberPadOperators.arrangedSubviews where key.accessibilityIdentifier != "numberPadMoreSymbols" {
        key.removeFromSuperview()
      }
      let defaultCount = NineKeySidebar.defaultDigitSymbols.count
      for (index, symbol) in style.numberPadSidebarSymbols(ascii: extras).enumerated() {
        let key = makeDigitSidebarKey(symbol, index: index, custom: custom, extra: extras && index >= defaultCount)
        numberPadOperators.insertArrangedSubview(key, at: index)
        key.heightAnchor.constraint(equalTo: delete.heightAnchor).isActive = true
      }
    }
  }

  private func applyNineKeyDigitLayer(_ digits: Bool) {
    let shuangpin = inputScheme == .nineKeyShuangpin
    let officialNumericPad = digits && KeyboardInputContext.prefersNumericPad(inputContext.keyboardType)
    let isPhonePad = officialNumericPad && inputContext.keyboardType == .phonePad
    for key in nineKeyGridKeys {
      if shuangpin {
        let face = nineKeyShuangpinLayout?.keys.first { $0.key == String(key.digit) }
        key.button.configuration?.title = String(key.digit)
        key.button.configuration?.subtitle = digits ? nil : face?.compactHint
        key.button.configuration?.subtitleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { attributes in
          var attributes = attributes
          attributes.font = .systemFont(ofSize: 11)
          return attributes
        }
        key.button.accessibilityLabel = digits ? "数字 \(key.digit)" : (face?.accessibilityLabel ?? "数字 \(key.digit)")
        key.button.accessibilityHint = nil
        key.numberHint?.isHidden = true
      } else {
        if var cfg = key.button.configuration {
          if officialNumericPad {
            // 对齐官方 iOS 4×3 纯数字键盘：1 居中大号 25pt 数字，2–9 主数字 24pt + 下方 10pt 粗体 ABC…WXYZ 副标。
            cfg.title = String(key.digit)
            cfg.subtitle = key.letters
            cfg.titleAlignment = .center
            cfg.titlePadding = -1
            let titleSize: CGFloat = key.letters == nil ? 25 : 24
            cfg.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { attributes in
              var attributes = attributes
              attributes.font = KeyboardTheme.current.usesMonospacedFont
                ? .monospacedSystemFont(ofSize: titleSize, weight: .regular)
                : .systemFont(ofSize: titleSize, weight: .regular)
              return attributes
            }
            cfg.subtitleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { attributes in
              var attributes = attributes
              attributes.font = .systemFont(ofSize: 10, weight: .bold)
              attributes.kern = 1.2
              return attributes
            }
          } else {
            cfg.subtitle = nil
            cfg.title = digits ? String(key.digit) : (key.letters ?? Self.nineKeySymbolsFace)
            cfg.titleAlignment = .center
            cfg.titlePadding = 0
            let titleSize: CGFloat = digits ? 24 : 21
            let weight: UIFont.Weight = digits ? .regular : .medium
            cfg.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { attributes in
              var attributes = attributes
              attributes.font = KeyboardTheme.current.usesMonospacedFont
                ? .monospacedSystemFont(ofSize: titleSize, weight: weight)
                : .systemFont(ofSize: titleSize, weight: weight)
              return attributes
            }
          }
          key.button.configuration = cfg
        }
        key.button.accessibilityLabel = digits
          ? "数字 \(key.digit)"
          : (key.letters.map { "\(key.digit) \($0)" } ?? "1 符号")
        key.numberHint?.isHidden = digits
        key.button.accessibilityHint = digits ? nil
          : (key.letters.map { "长按输入 \(key.digit) 或 \($0)" } ?? "长按输入 1")
      }
      key.button.gestureRecognizers?.filter { $0.name == "nineKeyDigitHold" }.forEach { $0.isEnabled = !shuangpin && !digits }
    }
    let zero = nineKeyShuangpinLayout?.keys.first { $0.key == "0" }
    if var zeroCfg = nineKeyZeroButton?.configuration {
      if digits {
        zeroCfg.title = "0"
        zeroCfg.subtitle = isPhonePad ? "+" : nil
        zeroCfg.titleAlignment = .center
        zeroCfg.titlePadding = isPhonePad ? -2 : 0
        let zeroSize: CGFloat = officialNumericPad ? 25 : 24
        zeroCfg.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { attributes in
          var attributes = attributes
          attributes.font = KeyboardTheme.current.usesMonospacedFont
            ? .monospacedSystemFont(ofSize: zeroSize, weight: .regular)
            : .systemFont(ofSize: zeroSize, weight: .regular)
          return attributes
        }
        if isPhonePad {
          zeroCfg.subtitleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { attributes in
            var attributes = attributes
            attributes.font = .systemFont(ofSize: 11, weight: .bold)
            return attributes
          }
        }
      } else {
        zeroCfg.subtitle = nil
        zeroCfg.titlePadding = 0
        zeroCfg.titleTextAttributesTransformer = Self.functionLabelTransformer
      }
      nineKeyZeroButton?.configuration = zeroCfg
    }
    nineKeyZeroButton?.accessibilityLabel = shuangpin && !digits ? (zero?.accessibilityLabel ?? "数字 0") : "数字 0"
  }

  /// 九键「右侧大回车」的回车：从右列第三格（`nineKeyClosingButton` 让出的位置）一直伸到底行，两倍高、中间无缝。它不在任何一行里，而是叠在按键列上，按右列的左右边、第三格的上边和底行的下边约束；底行在它下面留出同宽的一格（`tallReturnSlot`）。外观和行为与底行的回车相同（`returnKeys`），按下记 `Return`。只在这个样式的九键外框上显示。
  private func installTallReturnKey() {
    guard let closing = nineKeyClosingButton, let controls = nineControls, let actionRow else { return }
    let enter = makeKey(title: "换行", accessibilityLabel: "换行", function: true) { [weak self] in
      self?.countKeyPress(TypingKeyID.enter)
      self?.handleReturn()
    }
    enter.accessibilityIdentifier = "tallReturnKey"
    (enter as? KeyboardKeyButton)?.pressSoundClass = .enter
    enter.titleLabel?.adjustsFontSizeToFitWidth = true
    enter.titleLabel?.minimumScaleFactor = 0.65
    enter.isHidden = true
    enter.translatesAutoresizingMaskIntoConstraints = false
    keyColumn.addSubview(enter)
    NSLayoutConstraint.activate([
      enter.leadingAnchor.constraint(equalTo: controls.leadingAnchor),
      enter.trailingAnchor.constraint(equalTo: controls.trailingAnchor),
      enter.topAnchor.constraint(equalTo: closing.topAnchor),
      enter.bottomAnchor.constraint(equalTo: actionRow.bottomAnchor),
    ])
    tallReturnKey = enter
  }

  /// 右列第三格的 ！ 让位：「右侧大回车」伸下来的回车盖在它上面时，留着占位、不画不接触摸。
  private func applyNineKeyClosingCovered(_ covered: Bool) {
    guard let closing = nineKeyClosingButton else { return }
    closing.alpha = covered ? 0 : 1
    closing.isUserInteractionEnabled = !covered
    closing.isAccessibilityElement = !covered
  }

  /// 换上或撤下九键「右侧大回车」的外框：右列第三格的 ！ 让位给伸下来的回车（`applyNineKeyClosingCovered`），！ 接到符号栏默认标点的末尾。底行由 `TouchBottomRowLayout.nineKeyTallReturn` 排。数字层改排原生底排后不再有大回车。
  private func applyNineKeyTallReturn(_ shown: Bool) {
    if tallReturnKey?.isHidden == shown { tallReturnKey?.isHidden = !shown }
    if nineKeySidebarClosingMark?.isHidden == shown { nineKeySidebarClosingMark?.isHidden = !shown }
  }

  /// 九键外框的左列；！ 是右列的最后一个键（`nineKeyClosingMark`）。
  static let nineKeySidebarMarks = ["，", "。", "？"]
  static let nineKeyClosingMark = "！"
  /// 拼音网格的 1 键，用来打开符号面板。
  static let nineKeySymbolsFace = "@#"

  /// 九键外框里当前界面右列中间键的用途。不是 private：布局测试会固定它。
  enum NineKeyMiddleKey: Equatable {
    /// 拼音网格：音节分隔符 `'`，只定音节在哪里结束，不定它的拼写。
    case separator
    /// 网格的数字层：句点，用于小数和版本号。
    case period
    /// 笔画键：丢掉已输入的笔画（即 Android 那里的重输）。
    case rewrite

    static func resolve(stroke: Bool, digits: Bool) -> NineKeyMiddleKey {
      stroke ? .rewrite : digits ? .period : .separator
    }

    var face: String {
      switch self {
      case .separator: return "分词"
      case .period: return "."
      case .rewrite: return "重输"
      }
    }

    var accessibilityLabel: String {
      switch self {
      case .separator: return "拼音分词"
      case .period: return "句点"
      case .rewrite: return "重新输入笔画"
      }
    }
  }

  private var nineKeyMiddleKey: NineKeyMiddleKey {
    NineKeyMiddleKey.resolve(stroke: typesStroke && !showsSymbols, digits: showsSymbols)
  }

  private func updateNineKeyMiddleKey() {
    guard let button = nineKeyMiddleButton else { return }
    let key = nineKeyMiddleKey
    if button.configuration?.title != key.face { button.configuration?.title = key.face }
    button.accessibilityLabel = key.accessibilityLabel
  }

  /// 拼音网格的 1 键：候选条换成当前模式的常用标点（与 ， 长按的那一组相同），点选即上屏；
  /// 在常用标点候选态下，可通过「选拼音」循环切换高亮符号，并通过「空格」确认当前高亮符号上屏；按其他键时 `render` 换回 Engine 的候选。
  private func showNineKeyQuickSymbols() {
    playInputClick()
    nineKeyQuickSymbols = quickPunctuationSymbols
    nineKeyQuickSymbolIndex = 0
    updateCandidateStrip(preedit: visiblePreedit, candidates: nineKeyQuickSymbols)
  }

  /// 数字九宫格的 `.,:` 键：候选条展示常用数字标点并默认高亮 `.`，再点可循环高亮，点数字/空格自动确认上屏。
  private func showNineKeyNumericQuickSymbols() {
    playInputClick()
    nineKeyQuickSymbols = [".", ",", ":", ";", "/", "-", "+", "*", "%", "@"]
    nineKeyQuickSymbolIndex = 0
    updateCandidateStrip(preedit: visiblePreedit, candidates: nineKeyQuickSymbols)
  }

  /// 九键 1 键常用标点态下点按「选拼音」：将候选条高亮循环切到下一个符号并自动滚入视口。
  private func cycleNineKeyQuickSymbol() {
    guard !nineKeyQuickSymbols.isEmpty else { return }
    playInputClick()
    nineKeyQuickSymbolIndex = (nineKeyQuickSymbolIndex + 1) % nineKeyQuickSymbols.count
    renderCandidateStrip()
    if candidateStrip.buttons.indices.contains(nineKeyQuickSymbolIndex) {
      let targetButton = candidateStrip.buttons[nineKeyQuickSymbolIndex]
      if !targetButton.isHidden,
         candidateScrollView.bounds.width > 0,
         candidateScrollView.contentSize.width > candidateScrollView.bounds.width {
        let targetRect = targetButton.convert(targetButton.bounds, to: candidateScrollView)
          .insetBy(dx: -8, dy: 0)
        candidateScrollView.scrollRectToVisible(targetRect, animated: true)
      }
    }
  }

  /// 确认上屏九键 1 键常用标点里的第 `index` 项并清空常用标点候选态。
  private func commitNineKeyQuickSymbol(at index: Int, playClick: Bool = true) {
    guard nineKeyQuickSymbols.indices.contains(index) else { return }
    let symbol = nineKeyQuickSymbols[index]
    nineKeyQuickSymbols = []
    nineKeyQuickSymbolIndex = 0
    // 没在组字时 Engine 没有候选，写标点的路线也不一定经过 `render`，所以先把候选条清空；组字中写标点会上屏首选并重画候选条。
    if !hasComposition { updateCandidateStrip(preedit: "", candidates: []) }
    handleSymbol(symbol, playClick: playClick)
  }

  /// 清空九键 1 键常用标点候选态。
  private func clearNineKeyQuickSymbols(refreshStrip: Bool) {
    guard !nineKeyQuickSymbols.isEmpty else { return }
    nineKeyQuickSymbols = []
    nineKeyQuickSymbolIndex = 0
    if refreshStrip && !hasComposition {
      updateCandidateStrip(preedit: "", candidates: [])
    }
  }

  private func handleNineKeyMiddleKey() {
    switch nineKeyMiddleKey {
    case .separator:
      countKeyPress(TypingKeyID.character("'"))
      handleCharacter("'")
    case .period:
      countKeyPress(TypingKeyID.character("."))
      typeNumberPadText(".")
    case .rewrite:
      playInputClick()
      if hasComposition { render(discardComposition()) }
    }
  }

  /// 九键 2–9 按住多久弹出数字与字母菜单，理由见 `makeNineKeyLayout` 里设置它的地方。
  static let nineKeyHoldDuration: TimeInterval = 0.5

  /// 数字层底排的 0 长按输入句点：原生排法没有右列中格，小数和版本号的 `.` 从这里进，与 Android Gboard 的 0 长按一致。九键双拼字母层的 0 照旧直接打 0，不挂这个手势。
  @objc private func handleDigitPadZeroHold(_ gesture: UILongPressGestureRecognizer) {
    guard gesture.state == .began, showsSymbols else { return }
    let text = inputContext.keyboardType == .phonePad ? "+" : "."
    countKeyPress(TypingKeyID.character(text))
    typeNumberPadText(text)
  }

  private static let nineKeyLetters: [Int: String] = [
    2: "ABC", 3: "DEF", 4: "GHI", 5: "JKL", 6: "MNO", 7: "PQRS", 8: "TUV", 9: "WXYZ",
  ]

  @objc private func handleNineKeyHold(_ gesture: UILongPressGestureRecognizer) {
    guard !showsSymbols, inputScheme != .nineKeyShuangpin, let key = gesture.view as? UIButton,
      (1...9).contains(key.tag) else { return }
    trackKeyHoldLongPress(gesture, keyID: TypingKeyID.nineKey(key.tag), options: Self.nineKeyHoldOptions(key.tag))
  }

  private func trackKeyHoldLongPress(_ gesture: UILongPressGestureRecognizer,
                                     keyID: @autoclosure () -> String?,
                                     options: @autoclosure () -> [String],
                                     onCommit: ((String) -> Void)? = nil) {
    guard let key = gesture.view as? UIButton else { return }
    switch gesture.state {
    case .began:
      let values = options()
      guard !values.isEmpty else { return }
      // 长按替代点按，只统计一次；菜单选项经字面输入路径上屏，1 不进入拼音引擎。
      countKeyPress(keyID())
      showKeyHoldOptions(from: key, options: values, onCommit: onCommit)
      nineKeyHoldCallout?.beginDrag(at: key.window == nil ? nil : gesture.location(in: nil))
    case .changed:
      trackKeyHoldOptions(from: key, windowPoint: key.window == nil ? nil : gesture.location(in: nil), ended: false)
    case .ended:
      trackKeyHoldOptions(from: key, windowPoint: key.window == nil ? nil : gesture.location(in: nil), ended: true)
    case .cancelled, .failed:
      if nineKeyHoldTriggerKey === key { dismissNineKeyHoldOptions() }
    default:
      break
    }
  }

  /// 同步九键长按、九键反滑弹出或 14/18 键长按期间的单指横滑选字与松手上屏。
  private func trackKeyHoldOptions(from key: UIView, windowPoint: CGPoint?, ended: Bool) {
    guard let callout = nineKeyHoldCallout, nineKeyHoldTriggerKey === key else { return }
    let commit = keyHoldCommitAction ?? { [weak self] option in self?.commitNineKeyHoldOption(option) }
    callout.trackDrag(
      at: windowPoint,
      ended: ended,
      triggerKey: key,
      onCommit: commit,
      onCancel: { [weak self] in self?.dismissNineKeyHoldOptions() }
    )
  }

  /// 九宫格的键此刻按哪种「九键滑动输入数字」判定：只在拼音九键的字母层生效；开启九键滑行输入时让位给滑行（避免 7→4、9→6 等向上滑行被误判成上滑输数字，数字仍可通过长按输入）；数字层、九键双拼、长按菜单弹出、横滑移光标、读屏开着时一律按关闭。
  var activeNineKeySwipeDigits: NineKeySwipeDigits {
    guard nineKeySwipeDigits != .off, !nineKeyGlideArmed, !showsSymbols, inputScheme == .nineKey,
          nineKeyHoldPopup == nil, !cursorSwipeActive, !isVoiceOverRunning() else { return .off }
    return nineKeySwipeDigits
  }

  /// 九键滑动的结果（#10229）。沿设定方向松手：记一次这个键（与点按同一个统计 id），按长按菜单里选数字的同一条路径上屏（先结束组字再上屏、跟随全角开关，按键反馈也在那里出）。反方向滑过：与长按一样记一次这个键，弹出同样的数字和字母并接入同次拖动直选。
  private func handleNineKeySwipe(_ gesture: NineKeySwipePolicy.Gesture, from key: UIButton, digit: Int) {
    switch gesture {
    case .digit:
      countKeyPress(numberPadKeyID(digit))
      commitNineKeyHoldOption(String(digit))
    case .letters:
      countKeyPress(TypingKeyID.nineKey(digit))
      showKeyHoldOptions(from: key, options: Self.nineKeyHoldOptions(digit))
    case .none:
      break
    }
  }

  static func nineKeyHoldOptions(_ digit: Int) -> [String] {
    guard (1...9).contains(digit) else { return [] }
    return [String(digit)] + (nineKeyLetters[digit] ?? "").lowercased().map(String.init)
  }

  /// 长按/反滑菜单：采用 KeyboardKit `KeyboardActionCallout` 一体化高对比气泡并在屏边自动内收；选中的一项先结束组字再上屏，全角开关打开时写全角（`commitNineKeyHoldOption`）。
  private func showKeyHoldOptions(from key: UIButton, options optionTexts: [String], onCommit: ((String) -> Void)? = nil) {
    dismissNineKeyHoldOptions()
    (key as? KeyboardKeyButton)?.cancelPressPreview()
    playInputClick()
    let skin = KeyboardTheme.current
    let backdrop = UIView()
    backdrop.accessibilityIdentifier = "nineKeyHoldBackdrop"
    backdrop.backgroundColor = .clear
    backdrop.translatesAutoresizingMaskIntoConstraints = false
    backdrop.addGestureRecognizer(
      UITapGestureRecognizer(target: self, action: #selector(dismissNineKeyHoldOptionsGesture)))

    let commit = onCommit ?? { [weak self] option in self?.commitNineKeyHoldOption(option) }
    keyHoldCommitAction = commit
    let options = KeyActionCalloutView(options: optionTexts, skin: skin, onSelect: commit)
    options.onHighlightChanged = { [weak self] index in
      guard let self, index != nil, self.hapticsEnabled else { return }
      if !self.hapticsEngine.play(profile: self.hapticProfile, event: .cursorTick) {
        self.cursorSelectionFeedback.selectionChanged()
      }
    }

    view.addSubview(backdrop)
    backdrop.addSubview(options)
    let bottom = options.bottomAnchor.constraint(equalTo: key.topAnchor, constant: -6)
    bottom.priority = .defaultHigh
    let centred = options.centerXAnchor.constraint(equalTo: key.centerXAnchor)
    centred.priority = .defaultHigh
    NSLayoutConstraint.activate([
      backdrop.leadingAnchor.constraint(equalTo: view.leadingAnchor),
      backdrop.trailingAnchor.constraint(equalTo: view.trailingAnchor),
      backdrop.topAnchor.constraint(equalTo: view.topAnchor),
      backdrop.bottomAnchor.constraint(equalTo: view.bottomAnchor),
      bottom,
      options.topAnchor.constraint(greaterThanOrEqualTo: view.topAnchor, constant: 2),
      centred,
      options.leadingAnchor.constraint(greaterThanOrEqualTo: view.leadingAnchor, constant: 6),
      options.trailingAnchor.constraint(lessThanOrEqualTo: view.trailingAnchor, constant: -6),
    ])
    nineKeyHoldPopup = backdrop
    nineKeyHoldCallout = options
    nineKeyHoldTriggerKey = key
    view.layoutIfNeeded()
    UIAccessibility.post(notification: .layoutChanged, argument: options)
  }

  /// 上屏的数字和字母跟着全角开关走（`insertDirectText`），与 Android、HarmonyOS 相同。
  private func commitNineKeyHoldOption(_ text: String) {
    playInputClick()
    render(session.finishComposition())
    insertDirectText(text)
    dismissNineKeyHoldOptions()
  }

  @objc private func dismissNineKeyHoldOptionsGesture() {
    dismissNineKeyHoldOptions()
  }

  private func dismissNineKeyHoldOptions() {
    nineKeyHoldPopup?.removeFromSuperview()
    nineKeyHoldPopup = nil
    nineKeyHoldCallout = nil
    nineKeyHoldTriggerKey = nil
    keyHoldCommitAction = nil
  }

  /// 通用长按气泡手势：触发后立即展开 `KeyActionCalloutView`，不抬手即可单指横滑直选。
  private func attachCalloutLongPress(to button: UIButton, action: Selector) {
    let hold = UILongPressGestureRecognizer(target: self, action: action)
    hold.minimumPressDuration = 0.35
    hold.cancelsTouchesInView = true
    button.addGestureRecognizer(hold)
  }

  @objc private func handleQuickPunctuationHold(_ gesture: UILongPressGestureRecognizer) {
    guard let key = gesture.view as? KeyboardKeyButton, !(key.holdsCornerHint && key.cornerHint != nil) else { return }
    let contextOptions = usesCustomQuickPunctuation
      ? [] : KeyHoldCalloutPolicy.urlOrEmailQuickPunctuationOptions(keyboardType: inputContext.keyboardType)
    let options = contextOptions.isEmpty
      ? KeyHoldCalloutPolicy.quickPunctuationOptions(symbols: quickPunctuationSymbols)
      : contextOptions
    trackKeyHoldLongPress(gesture, keyID: TypingKeyID.quickPunctuation, options: options) { [weak self] option in
      self?.commitContextSymbolHoldOption(option)
    }
  }

  @objc private func handlePeriodKeyHold(_ gesture: UILongPressGestureRecognizer) {
    let handwritingRow = formFactor == .phone && isHandwritingVisible
    let options = KeyHoldCalloutPolicy.periodOptions(keyboardType: inputContext.keyboardType, handwriting: handwritingRow)
    trackKeyHoldLongPress(gesture, keyID: TypingKeyID.character("."), options: options) { [weak self] option in
      self?.commitContextSymbolHoldOption(option)
    }
  }

  @objc private func handleSymbolLayerKeyHold(_ gesture: UILongPressGestureRecognizer) {
    guard let button = gesture.view as? UIButton, let face = button.configuration?.title, !face.isEmpty else { return }
    let options = KeyHoldCalloutPolicy.symbolLayerOptions(for: face, chinese: symbolLayerIsChinese)
    trackKeyHoldLongPress(gesture, keyID: TypingKeyID.symbol, options: options) { [weak self] option in
      self?.commitSymbolLayerHoldOption(option)
    }
  }

  private func commitContextSymbolHoldOption(_ option: String) {
    playInputClick()
    if KeyHoldCalloutPolicy.commitsDirectText(option) {
      if hasComposition { render(session.finishComposition()) }
      insertDirectText(option)
    } else {
      handleSymbol(option)
    }
    dismissNineKeyHoldOptions()
  }

  private func commitSymbolLayerHoldOption(_ option: String) {
    playInputClick()
    if KeyHoldCalloutPolicy.commitsDirectText(option) {
      if hasComposition { render(session.finishComposition()) }
      insertDirectText(option)
    } else {
      typeSymbolLayerFace(option)
    }
    dismissNineKeyHoldOptions()
  }

  private func makeCandidateStrip() -> UIView {
    let container = CandidateCanvasHostView()
    container.minimumContentHeight = 28
    compositionContainer = container
    container.accessibilityIdentifier = "candidateStrip"
    container.backgroundColor = Self.stripBackground(KeyboardTheme.current, palette: nil)

    // 读音默认并入候选行，占它最左边的一段（最多三成宽，长了截掉尾部），换来顶栏少一行 14pt；代价是候选少了这一段宽度。全拼 14 键仍单独一行，见 `separateReadingRow`。
    let compositionRow = readingRow
    compositionRow.accessibilityIdentifier = "compositionRow"
    compositionRow.translatesAutoresizingMaskIntoConstraints = false
    container.addSubview(compositionRow)

    var preeditConfiguration = UIButton.Configuration.plain()
    // 按设计稿，拼写比候选列向内缩进 10pt（dc.html `padding-left: 10px`）。
    preeditConfiguration.contentInsets = NSDirectionalEdgeInsets(
      top: 0, leading: 10, bottom: 0, trailing: 8)
    // Truncate the tail. The head of a spelling is what tells the typist where a long composition
    // went wrong, so dropping it is dropping the useful half.
    preeditConfiguration.titleLineBreakMode = .byTruncatingTail
    preeditConfiguration.baseForegroundColor = KeyboardTheme.current.secondary
    preeditConfiguration.titleTextAttributesTransformer = Self.preeditTransformer(scale: preeditFontScale)
    preeditButton.configuration = preeditConfiguration
    preeditButton.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
    // 读音并入候选行时它和候选滚动区排在同一行，只占读音自己的宽度，余下的都给候选。
    preeditButton.setContentHuggingPriority(.defaultHigh, for: .horizontal)
    preeditButton.accessibilityIdentifier = "preeditButton"
    container.addGestureRecognizer(candidateStripExpandSwipe)

    updateLanguageModeButton()


    updateSchemeButton()


    candidateStack.axis = .horizontal
    candidateStack.spacing = 6
    candidateStack.translatesAutoresizingMaskIntoConstraints = false
    candidateScrollView.showsHorizontalScrollIndicator = false
    candidateScrollView.addSubview(candidateSelectionPill)
    candidateScrollView.addSubview(candidateStack)
    candidateScrollView.onLayoutSubviews = { [weak self] in
      self?.syncCandidateSelectionPillGeometry(allowWhileMorphing: false)
    }

    diagnosticLabel.font = .preferredFont(forTextStyle: .footnote)
    diagnosticLabel.textColor = MetasequoiaTheme.coneUIColor
    diagnosticLabel.adjustsFontForContentSizeCategory = true
    diagnosticLabel.adjustsFontSizeToFitWidth = true
    diagnosticLabel.minimumScaleFactor = 0.7
    diagnosticLabel.isHidden = true
    diagnosticLabel.accessibilityIdentifier = "diagnosticLabel"

    configureExpandButton()
    expandCandidatesButton.addAction(
      UIAction { [weak self] _ in self?.toggleCandidatePanel() },
      for: .primaryActionTriggered)
    closePredictionButton.addTarget(self, action: #selector(prepareKeyFeedback), for: .touchDown)
    closePredictionButton.addAction(
      UIAction { [weak self] _ in self?.dismissPrediction() },
      for: .primaryActionTriggered)

    preeditButton.translatesAutoresizingMaskIntoConstraints = false
    compositionRow.addSubview(preeditButton)
    let spellingStripEdges = installReadingSpellingStrip(in: compositionRow)

    nativeNineKeyTopSpellingBar.isHidden = true
    nativeNineKeyTopSpellingBar.translatesAutoresizingMaskIntoConstraints = false
    nativeNineKeyTopSpellingBar.onSelect = { [weak self] index in
      guard let self else { return }
      self.playInputClick()
      self.chooseVisibleNineKeySpelling(at: UInt(index))
    }
    container.addSubview(nativeNineKeyTopSpellingBar)
    nativeNineKeyTopSpellingDivider.isHidden = true
    nativeNineKeyTopSpellingDivider.isUserInteractionEnabled = false
    nativeNineKeyTopSpellingDivider.accessibilityElementsHidden = true
    nativeNineKeyTopSpellingDivider.accessibilityIdentifier = "iosNativeNineKeyTopSpellingDivider"
    nativeNineKeyTopSpellingDivider.translatesAutoresizingMaskIntoConstraints = false
    container.addSubview(nativeNineKeyTopSpellingDivider)

    nineKeyStripSpellingBar.isHidden = true
    nineKeyStripSpellingBar.onSelect = { [weak self] index in
      guard let self else { return }
      self.playInputClick()
      self.chooseVisibleNineKeySpelling(at: UInt(index))
    }

    let content = UIStackView(arrangedSubviews: [
      candidateScrollView, nineKeyStripSpellingBar, diagnosticLabel,
      candidateEmptySpacer, expandDivider, closePredictionButton, expandCandidatesButton, exitLocalModeButton, hanjaButton,
    ])
    content.axis = .horizontal
    content.alignment = .center
    content.spacing = 12
    // 箭头紧贴它的分隔线，对应设计稿里紧跟细线的那个 40pt 按钮。
    content.setCustomSpacing(0, after: expandDivider)
    // 关闭键和箭头并排时也紧挨着，同一条细线只画在 × 左边，与 Android 一样。
    content.setCustomSpacing(0, after: closePredictionButton)
    content.translatesAutoresizingMaskIntoConstraints = false
    container.addSubview(content)
    candidateContent = content
    var exitConfiguration = UIButton.Configuration.plain()
    exitConfiguration.image = UIImage(systemName: "xmark.circle.fill")
    exitConfiguration.contentInsets = .zero
    exitLocalModeButton.configuration = exitConfiguration
    exitLocalModeButton.accessibilityIdentifier = "exitLocalModeButton"
    exitLocalModeButton.accessibilityLabel = "退出本地模式"
    exitLocalModeButton.widthAnchor.constraint(equalToConstant: 38).isActive = true
    exitLocalModeButton.isHidden = true
    exitLocalModeButton.addAction(UIAction { [weak self] _ in
      guard let self else { return }
      render(session.cancel())
    }, for: .primaryActionTriggered)
    // 漢 sits at the trailing end of the candidate row, after the list it opens, so the Hanja scroll beside it and it stays put while the list fills the row.
    var hanjaConfiguration = UIButton.Configuration.plain()
    hanjaConfiguration.title = "漢"
    hanjaConfiguration.baseForegroundColor = KeyboardTheme.current.accent
    hanjaConfiguration.contentInsets = .zero
    hanjaConfiguration.background.cornerRadius = 9
    hanjaConfiguration.titleTextAttributesTransformer = Self.fontTransformer(.body, scale: 1)
    hanjaButton.configuration = hanjaConfiguration
    hanjaButton.accessibilityIdentifier = "hanjaButton"
    hanjaButton.widthAnchor.constraint(equalToConstant: 38).isActive = true
    hanjaButton.isHidden = true
    hanjaButton.addTarget(self, action: #selector(prepareKeyFeedback), for: .touchDown)
    hanjaButton.addAction(UIAction { [weak self] _ in self?.convertKoreanSyllableToHanja() }, for: .primaryActionTriggered)
    installShortcutBar(in: container)

    let stripHeight = container.heightAnchor.constraint(
      equalToConstant: shownTopRowHeight)
    topRowHeightConstraint = stripHeight
    let initialTopSpellingHeight: CGFloat = (reservesTopPinyinRow && !nineKeyPanelUsesTopBarSpellings)
      ? currentNativeTopSpellingRowHeight
      : 0
    let initialTopSpellingGap: CGFloat = currentNativeTopSpellingRowGap
    let topSpellingHeight = nativeNineKeyTopSpellingBar.heightAnchor.constraint(equalToConstant: initialTopSpellingHeight)
    nativeNineKeyTopSpellingHeightConstraint = topSpellingHeight
    let topSpellingContentGap = content.topAnchor.constraint(
      equalTo: nativeNineKeyTopSpellingBar.bottomAnchor,
      constant: initialTopSpellingGap)
    nativeNineKeyTopSpellingContentGapConstraint = topSpellingContentGap
    let topSpellingCompositionGap = compositionRow.topAnchor.constraint(
      equalTo: nativeNineKeyTopSpellingBar.bottomAnchor,
      constant: initialTopSpellingGap)
    nativeNineKeyTopSpellingCompositionGapConstraint = topSpellingCompositionGap
    let topSpellingDividerCenter = nativeNineKeyTopSpellingDivider.centerYAnchor.constraint(
      equalTo: nativeNineKeyTopSpellingBar.bottomAnchor,
      constant: initialTopSpellingGap * 0.5)
    nativeNineKeyTopSpellingDividerCenterConstraint = topSpellingDividerCenter
    let compositionHeight = compositionRow.heightAnchor.constraint(
      equalToConstant: Self.readingRowHeight(preeditScale: preeditFontScale, barScale: candidateBarScale))
    readingRowHeightConstraint = compositionHeight
    // 略低于 required：收起的顶栏（显示方式「隐藏」）比读音行还矮，这时由隐藏的候选行让步，而不是破坏这一行的高度。
    let contentBottom = content.bottomAnchor.constraint(equalTo: container.candidateContentGuide.bottomAnchor)
    contentBottom.priority = .init(999)
    // 读音并入候选行时与候选行同高，收起的顶栏里同样由它让步。
    let inlineReadingBottom = compositionRow.bottomAnchor.constraint(equalTo: container.candidateContentGuide.bottomAnchor)
    inlineReadingBottom.priority = .init(999)
    let preeditGap = content.topAnchor.constraint(equalTo: compositionRow.bottomAnchor)
    candidatePreeditGapConstraint = preeditGap
    separateReadingConstraints = [
      compositionRow.trailingAnchor.constraint(equalTo: container.candidateContentGuide.trailingAnchor, constant: -2),
      compositionHeight,
      preeditButton.trailingAnchor.constraint(lessThanOrEqualTo: compositionRow.trailingAnchor),
      content.leadingAnchor.constraint(equalTo: container.candidateContentGuide.leadingAnchor, constant: 2),
      preeditGap,
    ] + spellingStripEdges
    inlineReadingConstraints = [
      inlineReadingBottom,
      preeditButton.trailingAnchor.constraint(equalTo: compositionRow.trailingAnchor),
      compositionRow.widthAnchor.constraint(lessThanOrEqualTo: container.widthAnchor, multiplier: Self.inlineReadingMaximumShare),
      content.leadingAnchor.constraint(equalTo: compositionRow.trailingAnchor),
      topSpellingContentGap,
    ]
    inlineReadingCollapse = compositionRow.widthAnchor.constraint(equalToConstant: 0)
    // 设计稿里这一行两端各有 2pt 内边距（dc.html `padding: 0 2px`），工具栏和候选列都一样。
    NSLayoutConstraint.activate([
      stripHeight,
      topSpellingHeight,
      nativeNineKeyTopSpellingBar.topAnchor.constraint(equalTo: container.candidateContentGuide.topAnchor),
      nativeNineKeyTopSpellingBar.leadingAnchor.constraint(equalTo: container.candidateContentGuide.leadingAnchor, constant: 2),
      nativeNineKeyTopSpellingBar.trailingAnchor.constraint(equalTo: container.candidateContentGuide.trailingAnchor, constant: -2),
      topSpellingDividerCenter,
      nativeNineKeyTopSpellingDivider.leadingAnchor.constraint(equalTo: container.candidateContentGuide.leadingAnchor, constant: 8),
      nativeNineKeyTopSpellingDivider.trailingAnchor.constraint(equalTo: container.candidateContentGuide.trailingAnchor, constant: -8),
      nativeNineKeyTopSpellingDivider.heightAnchor.constraint(equalToConstant: 1.0 / max(UIScreen.main.scale, 2.0)),
      compositionRow.leadingAnchor.constraint(equalTo: container.candidateContentGuide.leadingAnchor, constant: 2),
      topSpellingCompositionGap,
      preeditButton.leadingAnchor.constraint(equalTo: compositionRow.leadingAnchor),
      preeditButton.centerYAnchor.constraint(equalTo: compositionRow.centerYAnchor),
      content.trailingAnchor.constraint(equalTo: container.candidateContentGuide.trailingAnchor, constant: -2),
      contentBottom,
      candidateStack.leadingAnchor.constraint(
        equalTo: candidateScrollView.contentLayoutGuide.leadingAnchor),
      candidateStack.trailingAnchor.constraint(
        equalTo: candidateScrollView.contentLayoutGuide.trailingAnchor),
      candidateStack.topAnchor.constraint(
        equalTo: candidateScrollView.contentLayoutGuide.topAnchor),
      candidateStack.bottomAnchor.constraint(
        equalTo: candidateScrollView.contentLayoutGuide.bottomAnchor),
      candidateStack.heightAnchor.constraint(
        equalTo: candidateScrollView.frameLayoutGuide.heightAnchor),
    ])
    // 候选滚动区及右侧操作按钮均贴齐 `content` 整行高度（从 `y = 0` 撑满顶栏），消除候选词块上方数 pt 不可点死区。
    let candidateScrollHeight = candidateScrollView.heightAnchor.constraint(equalTo: content.heightAnchor)
    candidateScrollHeight.priority = .init(998)
    let spellingBarHeight = nineKeyStripSpellingBar.heightAnchor.constraint(equalTo: content.heightAnchor)
    spellingBarHeight.priority = .init(998)
    let expandHeight = expandCandidatesButton.heightAnchor.constraint(equalTo: content.heightAnchor)
    expandHeight.priority = .init(998)
    let closePredictionHeight = closePredictionButton.heightAnchor.constraint(equalTo: content.heightAnchor)
    closePredictionHeight.priority = .init(998)
    let exitLocalHeight = exitLocalModeButton.heightAnchor.constraint(equalTo: content.heightAnchor)
    exitLocalHeight.priority = .init(998)
    let hanjaHeight = hanjaButton.heightAnchor.constraint(equalTo: content.heightAnchor)
    hanjaHeight.priority = .init(998)
    NSLayoutConstraint.activate([
      candidateScrollHeight, spellingBarHeight, expandHeight, closePredictionHeight, exitLocalHeight, hanjaHeight,
    ])
    NSLayoutConstraint.activate(separateReadingRow ? separateReadingConstraints : inlineReadingConstraints)
    return container
  }

  /// 读音并入候选行时最多占这一行的这一份宽度，更长的读音截掉尾部。
  static let inlineReadingMaximumShare: CGFloat = 0.3

  /// 读音按钮只有拼写那么大，打 wo 这样的短拼写时很难点中（#10474）。它的可点区域放大到整个读音段（`compositionRow`）：读音单独一行时是这一行从行首到行尾、上下占满，再加上它和候选行之间的皮肤行距（`ReadingRowView.hitBottomExtension`），拼音选择条显示时叠在它上面，先接住落在选择条里的触摸；读音并入候选行时这一段只有读音那么宽，放大的是上下，占满候选行的高度。只改命中，不改布局，行高、标题位置和候选的位置都不变。
  private final class PreeditButton: UIButton {
    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
      guard let row = superview else { return super.point(inside: point, with: event) }
      if let reading = row as? ReadingRowView { return reading.hits(convert(point, to: reading)) }
      return convert(row.bounds, from: row).contains(point)
    }
  }

  /// 读音段。读音单独一行时，它和候选行之间的皮肤行距（`lineGap`，`updateCandidateCanvasMetrics` 设进 `hitBottomExtension`）也归读音（#10591）：与 Android 读音行的下内边距一样，点在读音和候选之间的缝里也打开编辑。拼音选择条下面那一段缝不归读音，与 Android 只扩到读音那一段为止相同。
  final class ReadingRowView: UIView {
    var hitBottomExtension: CGFloat = 0
    /// 只在行距那一段里限制横向范围的视图（14 键的拼音选择条）；它显示时，缝里只有它左边那部分归读音。
    weak var bandLimit: UIView?

    func hits(_ point: CGPoint) -> Bool {
      if bounds.contains(point) { return true }
      guard hitBottomExtension > 0, point.x >= bounds.minX, point.x < bounds.maxX,
            point.y >= bounds.maxY, point.y < bounds.maxY + hitBottomExtension else { return false }
      guard let limit = bandLimit, !limit.isHidden else { return true }
      return point.x < limit.frame.minX
    }

    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool { hits(point) }
  }

  /// 按当前方案把读音放到单独一行或候选行最左边，顶栏和键盘高度跟着变；顶栏还没建好时（`viewDidLoad` 里先读方案）什么都不做，建顶栏时直接按当前方案装约束。
  private func applyReadingRowPlacement() {
    guard let collapse = inlineReadingCollapse else { return }
    let separate = separateReadingRow
    collapse.isActive = false
    NSLayoutConstraint.deactivate(separate ? inlineReadingConstraints : separateReadingConstraints)
    NSLayoutConstraint.activate(separate ? separateReadingConstraints : inlineReadingConstraints)
    updateNineKeyStripSpellingBar()
    topRowHeightConstraint?.constant = shownTopRowHeight
    applyKeyboardMetrics()
    updatePreferredKeyboardHeight()
    updatePreeditButton()
    updateCandidateCanvasMetrics()
  }

  /// 14 键的拼音选择条：读音右边、横向滚动的一行按钮，内容与九键左列相同（完整音节，再是下一键上能作声母的大写字母）。它只占读音行，不盖住下面的候选行，三端放在同一个位置。
  /// 返回把选择条左右两端接到读音行上的两条约束，由调用方随读音单独成行时才启用。
  private func installReadingSpellingStrip(in row: UIView) -> [NSLayoutConstraint] {
    readingSpellingScrollView.accessibilityIdentifier = "readingSpellingStrip"
    readingSpellingScrollView.showsHorizontalScrollIndicator = false
    readingSpellingScrollView.disableEdgeEffects()
    readingSpellingScrollView.isHidden = true
    readingSpellingScrollView.translatesAutoresizingMaskIntoConstraints = false
    readingSpellingStack.axis = .horizontal
    readingSpellingStack.spacing = 4
    readingSpellingStack.translatesAutoresizingMaskIntoConstraints = false
    readingSpellingScrollView.addSubview(readingSpellingStack)
    row.addSubview(readingSpellingScrollView)
    readingRow.bandLimit = readingSpellingScrollView
    readingSpellingMinimumWidth = readingSpellingScrollView.widthAnchor.constraint(
      greaterThanOrEqualTo: row.widthAnchor, multiplier: Self.readingSpellingMinimumShare)
    NSLayoutConstraint.activate([
      readingSpellingScrollView.topAnchor.constraint(equalTo: row.topAnchor),
      readingSpellingScrollView.bottomAnchor.constraint(equalTo: row.bottomAnchor),
      readingSpellingStack.leadingAnchor.constraint(equalTo: readingSpellingScrollView.contentLayoutGuide.leadingAnchor),
      readingSpellingStack.trailingAnchor.constraint(equalTo: readingSpellingScrollView.contentLayoutGuide.trailingAnchor),
      readingSpellingStack.topAnchor.constraint(equalTo: readingSpellingScrollView.contentLayoutGuide.topAnchor),
      readingSpellingStack.bottomAnchor.constraint(equalTo: readingSpellingScrollView.contentLayoutGuide.bottomAnchor),
      readingSpellingStack.heightAnchor.constraint(equalTo: readingSpellingScrollView.frameLayoutGuide.heightAnchor),
    ])
    return [
      readingSpellingScrollView.leadingAnchor.constraint(equalTo: preeditButton.trailingAnchor, constant: 4),
      readingSpellingScrollView.trailingAnchor.constraint(equalTo: row.trailingAnchor),
    ]
  }

  /// 拼音选择条显示时至少占读音行的这一份宽度；读音更长时由读音截断让出来。
  static let readingSpellingMinimumShare: CGFloat = 0.5

  private func installShortcutBar(in container: UIView) {
    shortcutBar.axis = .horizontal
    // 品牌键固定在左边，其余工具聚到右边；等分整行会把图标拉得过开。
    shortcutBar.distribution = .fill
    shortcutBar.alignment = .fill
    shortcutBar.spacing = 8
    shortcutBar.accessibilityIdentifier = "keyboardShortcutBar"
    shortcutBar.translatesAutoresizingMaskIntoConstraints = false
    moreShortcut.accessibilityIdentifier = "moreShortcut"
    emojiShortcut.accessibilityIdentifier = "emojiShortcut"
    phrasesShortcut.accessibilityIdentifier = "phrasesShortcut"
    clipboardShortcut.accessibilityIdentifier = "clipboardShortcut"
    skinShortcut.accessibilityIdentifier = "skinShortcut"
    schemeButton.accessibilityIdentifier = "schemeButton"
    dismissShortcut.accessibilityIdentifier = "dismissShortcut"
    // 先按设计稿手机工具栏的顺序，再排「工具栏按钮」可以固定的 iOS 额外按钮，语音入口和收起放在最后。
    let shortcuts: [UIButton] = [
      moreShortcut, emojiShortcut, phrasesShortcut, clipboardShortcut, skinShortcut, schemeButton,
      aiShortcut, characterSetShortcut, fullwidthShortcut, punctuationShortcut, languageShortcut,
      replyShortcut, scriptShortcut, dismissShortcut,
    ]
    shortcutSpacer.accessibilityElementsHidden = true
    shortcutSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
    shortcutSpacer.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    shortcutBar.addArrangedSubview(moreShortcut)
    moreShortcut.widthAnchor.constraint(equalToConstant: KeyboardToolbarButton.padSide).isActive = true
    quickPasteShortcut.isHidden = true
    quickPasteShortcut.addAction(UIAction { [weak self] _ in self?.performQuickPaste() }, for: .primaryActionTriggered)
    quickPasteShortcut.onDismiss = { [weak self] in self?.dismissQuickPaste() }
    quickPasteShortcut.onLongPressPasteFull = { [weak self] in self?.performQuickPaste(forceFullText: true) }
    shortcutBar.addArrangedSubview(quickPasteShortcut)
    undoDeleteShortcut.isHidden = true
    undoDeleteShortcut.addAction(UIAction { [weak self] _ in self?.performUndoDelete() }, for: .primaryActionTriggered)
    shortcutBar.addArrangedSubview(undoDeleteShortcut)
    shortcutBar.addArrangedSubview(shortcutSpacer)
    for button in shortcuts.dropFirst() {
      shortcutBar.addArrangedSubview(button)
      button.widthAnchor.constraint(equalToConstant: KeyboardToolbarButton.padSide).isActive = true
    }
    for button in shortcuts {
      // 长按任何一个按钮（含品牌键和收起键）打开 App 的「键盘工具栏」设置页，在那里选择显示哪些按钮，与 Android 的 `bindEditor` 一致。长按会取消这次触摸，所以不会再触发按钮自己的点按动作。
      let hold = UILongPressGestureRecognizer(target: self, action: #selector(handleToolbarEditorHold(_:)))
      hold.name = "toolbarEditorHold"
      hold.minimumPressDuration = Self.nineKeyHoldDuration
      hold.cancelsTouchesInView = true
      button.addGestureRecognizer(hold)
      button.accessibilityCustomActions = [
        UIAccessibilityCustomAction(name: "编辑工具栏") { [weak self] _ in
          self?.openApp(KeyboardAppLauncher.toolbarSettingsURL)
          return true
        }
      ]
    }
    container.addSubview(shortcutBar)
    // 与候选行相同：顶栏收起时由隐藏的工具栏让步。
    let shortcutBarBottom = shortcutBar.bottomAnchor.constraint(equalTo: container.bottomAnchor)
    shortcutBarBottom.priority = .init(999)
    // 空闲时顶栏只显示工具栏，图标在整行里居中；组字时在同一位置换成读音行和候选行，所以组字开始时什么都不会移位。
    NSLayoutConstraint.activate([
      shortcutBar.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 2),
      shortcutBar.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -2),
      shortcutBar.topAnchor.constraint(equalTo: container.topAnchor),
      shortcutBarBottom,
    ])
    scriptShortcut.addAction(UIAction { [weak self] _ in
      guard let self else { return }
      countKeyPress(TypingKeyID.voice)
      startVoiceFromSpace(held: false)
    }, for: .primaryActionTriggered)
    replyShortcut.addAction(UIAction { [weak self] _ in self?.toggleReplyKeyboard() }, for: .primaryActionTriggered)
    // 工具栏图标对应的面板已打开时，再点就关掉；否则在键区打开它的面板。
    emojiShortcut.addAction(UIAction { [weak self] _ in
      guard let self else { return }
      if emojiPicker != nil { closeKeyboardPicker(); return }
      countKeyPress(TypingKeyID.emoji)
      showEmojiPicker()
    }, for: .primaryActionTriggered)
    phrasesShortcut.addAction(UIAction { [weak self] _ in
      guard let self else { return }
      if phrasesPanel != nil { closeKeyboardPicker() } else { showPhrasesPanel() }
    }, for: .primaryActionTriggered)
    skinShortcut.addAction(UIAction { [weak self] _ in
      guard let self else { return }
      if skinPicker != nil { closeKeyboardPicker() } else { showSkinPicker() }
    }, for: .primaryActionTriggered)
    clipboardShortcut.addAction(UIAction { [weak self] _ in
      guard let self else { return }
      if clipboardPanel != nil { closeKeyboardPicker() } else { showClipboardHistory() }
    }, for: .primaryActionTriggered)
    schemeButton.addAction(UIAction { [weak self] _ in
      guard let self else { return }
      if schemePicker != nil { closeKeyboardPicker() } else { showSchemePicker() }
    }, for: .primaryActionTriggered)
    aiShortcut.addAction(UIAction { [weak self] _ in self?.closeKeyboardPicker(); self?.showKeyboardAI() }, for: .primaryActionTriggered)
    characterSetShortcut.addAction(UIAction { [weak self] _ in
      self?.toggleCharacterSet()
    }, for: .primaryActionTriggered)
    fullwidthShortcut.addAction(UIAction { [weak self] _ in
      guard let self else { return }
      setFullWidthInput(!fullWidthInput)
      updateShortcutButtons()
    }, for: .primaryActionTriggered)
    punctuationShortcut.addAction(UIAction { [weak self] _ in
      guard let self else { return }
      setChinesePunctuation(!chinesePunctuation)
      updateShortcutButtons()
    }, for: .primaryActionTriggered)
    languageShortcut.addAction(UIAction { [weak self] _ in
      guard let self else { return }
      countKeyPress(TypingKeyID.language)
      toggleInputMode()
    }, for: .primaryActionTriggered)
    moreShortcut.addAction(UIAction { [weak self] _ in self?.toggleMorePicker() }, for: .primaryActionTriggered)
    dismissShortcut.addAction(UIAction { [weak self] _ in self?.dismissOrReturnToKeys() }, for: .primaryActionTriggered)
    updateShortcutButtons()
  }

  private func updateShortcutButtons() {
    let skin = activeSkin
    // 固定的额外按钮保留 SF Symbols 或文字键面；与旁边的工具栏图标（`KeyboardToolbarButton`）一样使用 `skin.secondary`。
    func configure(_ button: UIButton, title: String?, symbol: String?, label: String, id: String) {
      var configuration = UIButton.Configuration.plain()
      configuration.title = title
      configuration.image = symbol.flatMap { UIImage(systemName: $0) }
      configuration.preferredSymbolConfigurationForImage = .init(pointSize: 18, weight: .regular)
      configuration.baseForegroundColor = skin.secondary
      configuration.contentInsets = .zero
      configuration.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { attributes in
        var attributes = attributes
        attributes.font = .systemFont(ofSize: 16, weight: .medium)
        return attributes
      }
      button.configuration = configuration
      button.accessibilityLabel = label
      button.accessibilityIdentifier = id
    }
    syncTopBarCompactChrome()
    for button in [emojiShortcut, phrasesShortcut, clipboardShortcut, skinShortcut, schemeButton, dismissShortcut] {
      button.apply(skin: skin, selectionConfig: candidateSelectionConfig)
    }
    moreShortcut.apply(skin: skin, selectionConfig: candidateSelectionConfig)
    moreShortcut.accessibilityLabel = "功能"
    quickPasteShortcut.apply(skin: skin)
    undoDeleteShortcut.apply(skin: skin)
    refreshQuickPasteShortcut(deferUncachedXPC: true)
    // iOS 的语音入口是长按空格，工具栏不放语音按钮：共享文档里的 `touch_voice_shortcut` 是 Android 的「启动方式」，iOS 设置里没有对应的开关，按它显示就成了关不掉的按钮。关掉长按空格时从功能菜单的「语音输入」开始说话。简繁是设一次就很少再动的开关，和其他开关一起放在功能菜单里。
    configure(scriptShortcut, title: nil, symbol: "waveform", label: "语音输入", id: "layoutVoiceShortcut")
    scriptShortcut.isEnabled = true
    scriptShortcut.accessibilityValue = nil
    scriptShortcut.isHidden = true
    configure(replyShortcut, title: nil, symbol: "bubble.left.and.text.bubble.right",
      label: "高情商回复", id: "replyShortcut")
    replyShortcut.accessibilityValue = replyPanel != nil ? "已打开" : nil
    replyShortcut.isHidden = true
    skinShortcut.accessibilityValue = skin.title
    schemeButton.accessibilityValue = inputScheme.title
    // The switches show their state as a character, the way the Windows floating toolbar does: 简/繁, 全/半, and a Chinese or ASCII comma.
    let pinned = TouchToolbarPreference(in: session.sharedPreferences)
    configure(aiShortcut, title: nil, symbol: "sparkles", label: "AI 润色", id: "aiShortcut")
    let showsTraditional = showsTraditionalCharacterSet
    configure(characterSetShortcut, title: showsTraditional ? "繁" : "简", symbol: nil,
              label: "简繁切换", id: "characterSetShortcut")
    characterSetShortcut.accessibilityValue = showsTraditional ? "繁体" : "简体"
    characterSetShortcut.isEnabled = characterSetSwitchApplies
    configure(fullwidthShortcut, title: fullWidthInput ? "全" : "半", symbol: nil,
              label: "全角半角", id: "fullwidthShortcut")
    fullwidthShortcut.accessibilityValue = fullWidthInput ? "全角" : "半角"
    configure(punctuationShortcut, title: chinesePunctuation ? "，" : ",", symbol: nil,
              label: "中英文标点", id: "punctuationShortcut")
    punctuationShortcut.accessibilityValue = chinesePunctuation ? "中文标点" : "英文标点"
    punctuationShortcut.isEnabled = chinesePunctuationSwitchApplies
    let languageTitle = isChineseMode ? Self.languageKeyTitle(inputScheme) : "A"
    configure(languageShortcut, title: nil, symbol: nil,
              label: isChineseMode ? "切换到英文输入" : "切换到所选输入方案", id: "languageShortcut")
    languageShortcut.configuration?.image = KeyboardToolbarButton.badgeImage(text: languageTitle)
    languageShortcut.accessibilityValue = isChineseMode ? Self.languageKeyValue(inputScheme) : "英文输入"
    emojiShortcut.isHidden = !pinned.emoji
    phrasesShortcut.isHidden = !toolbarPhrases
    schemeButton.isHidden = !toolbarScheme
    skinShortcut.isHidden = !pinned.skin
    clipboardShortcut.isHidden = !pinned.clipboard
    // iOS 已移除 AI 润色功能，工具栏按钮始终隐藏。
    aiShortcut.isHidden = true
    characterSetShortcut.isHidden = !pinned.characterSet
    fullwidthShortcut.isHidden = !pinned.fullwidth
    punctuationShortcut.isHidden = !pinned.punctuation
    languageShortcut.isHidden = !toolbarLanguage
    let hasTools = optionalShortcuts.contains { !$0.isHidden }
    if hasTools != toolbarHasTools {
      toolbarHasTools = hasTools
      // 顶栏建好之后，最后一个可选按钮被关掉或重新打开一个时，空闲工具栏行跟着消失或出现；建顶栏时由之后的 `renderCandidateStrip` 读它。
      if topRowHeightConstraint != nil { renderCandidateStrip() }
    }
    updateToolbarActiveState()
    updateMorePickerPage()
  }

  /// 长按工具栏按钮（见 `installShortcutBar`）：响一下按键反馈，再打开 App 的「键盘工具栏」设置页，对应 Android 的 `ImeToolbar.openEditor`。
  @objc private func handleToolbarEditorHold(_ gesture: UILongPressGestureRecognizer) {
    guard gesture.state == .began else { return }
    playInputClick()
    openApp(KeyboardAppLauncher.toolbarSettingsURL)
  }

  @objc private func handlePasteboardChanged() {
    refreshQuickPasteShortcut()
  }

  /// 根据 `UIPasteboard.general.changeCount` 刷新工具栏「一键粘贴」按钮显隐与预览；先以轻量 `changeCount` 与进程级缓存短路。
  /// 当 `deferUncachedXPC == true`（`viewDidLoad`/`viewWillAppear` 首帧前）且检测到未缓存的新剪贴板内容时，将跨进程 `hasImages`/`hasStrings`/`string` XPC 延后到首帧提交后的下一轮主队列，避免阻塞键盘滑出动画。
  private func refreshQuickPasteShortcut(deferUncachedXPC: Bool = false) {
    if undoDeleteRecord != nil {
      quickPasteShortcut.isHidden = true
      return
    }
    let pasteboard = UIPasteboard.general
    let changeCount = pasteboard.changeCount
    guard QuickPasteToolbarPolicy.isUnhandled(changeCount: changeCount) else {
      quickPasteShortcut.isHidden = true
      quickPasteShortcut.configure(preview: nil)
      if Self.cachedQuickPasteChangeCount != changeCount {
        Self.cachedQuickPasteChangeCount = nil
        Self.cachedQuickPastePreview = nil
      }
      return
    }
    if Self.cachedQuickPasteChangeCount != changeCount {
      if deferUncachedXPC {
        quickPasteShortcut.isHidden = true
        quickPasteShortcut.configure(preview: nil)
        DispatchQueue.main.async { [weak self] in
          guard let self, self.isPresented else { return }
          self.refreshQuickPasteShortcut(deferUncachedXPC: false)
        }
        return
      }
      let hasImages = pasteboard.hasImages
      let hasStrings = !hasImages && pasteboard.hasStrings
      guard QuickPasteToolbarPolicy.shouldShow(
        changeCount: changeCount,
        hasStrings: hasStrings,
        hasImages: hasImages
      ) else {
        quickPasteShortcut.isHidden = true
        quickPasteShortcut.configure(preview: nil)
        Self.cachedQuickPasteChangeCount = changeCount
        Self.cachedQuickPastePreview = nil
        return
      }
      var preview: QuickPastePreview?
      if hasStrings, let text = pasteboard.string {
        if let smart = QuickPasteSmartExtractor.extract(from: text) {
          preview = .smart(
            preview: smart.displayLabel,
            pasteText: smart.pasteText,
            fullText: text,
            iconSystemName: smart.iconSystemName
          )
        } else {
          let summary = QuickPasteToolbarPolicy.truncatedTextPreview(text)
          if !summary.isEmpty {
            preview = .text(preview: summary, fullText: text)
          }
        }
      }
      Self.cachedQuickPasteChangeCount = changeCount
      Self.cachedQuickPastePreview = preview
    }
    guard let preview = Self.cachedQuickPastePreview else {
      quickPasteShortcut.isHidden = true
      quickPasteShortcut.configure(preview: nil)
      return
    }
    quickPasteShortcut.configure(preview: preview)
    quickPasteShortcut.isHidden = false
  }

  /// 点按「一键粘贴」：智能提取场景优先粘贴验证码/URL/邮箱/手机号（长按可粘贴完整原文），普通文本直接上屏，随后标记当前 `changeCount` 已处理并隐藏按钮。
  private func performQuickPaste(forceFullText: Bool = false) {
    playInputClick()
    let pasteboard = UIPasteboard.general
    QuickPasteToolbarPolicy.markHandled(changeCount: pasteboard.changeCount)
    let preview = Self.cachedQuickPastePreview
    Self.cachedQuickPasteChangeCount = nil
    Self.cachedQuickPastePreview = nil
    quickPasteShortcut.isHidden = true
    quickPasteShortcut.configure(preview: nil)
    switch preview {
    case let .text(_, fullText):
      insertDirectText(fullText)
    case let .smart(_, pasteText, fullText, _):
      insertDirectText(forceFullText ? fullText : pasteText)
    case .image:
      break
    case nil:
      if let text = pasteboard.string, !text.isEmpty {
        insertDirectText(text)
      }
    }
  }

  /// 点按粘贴提醒右侧关闭按钮：标记本次剪贴板 `changeCount` 已处理并收起提醒，不写入正文；下次复制新内容后重新提醒。
  private func dismissQuickPaste() {
    playInputClick()
    QuickPasteToolbarPolicy.markHandled(changeCount: UIPasteboard.general.changeCount)
    Self.cachedQuickPasteChangeCount = nil
    Self.cachedQuickPastePreview = nil
    quickPasteShortcut.isHidden = true
    quickPasteShortcut.configure(preview: nil)
  }

  /// 工具栏上可以在「键盘工具栏」设置里打开或关掉的按钮，即品牌键和收起键之外的全部按钮。
  private var optionalShortcuts: [UIButton] {
    [emojiShortcut, phrasesShortcut, clipboardShortcut, skinShortcut, schemeButton,
     aiShortcut, characterSetShortcut, fullwidthShortcut, punctuationShortcut, languageShortcut, replyShortcut, scriptShortcut]
  }

  /// 空闲时不显示工具栏内容：显示方式为「隐藏」，或者可选按钮一个都没打开，只剩品牌键和收起键，与 Android 的 `toolbarRowHidden` 一致。iOS 保留顶栏高度，组字时候选行在同一位置出现。
  private var toolbarRowHidden: Bool { toolbarHidden || !toolbarHasTools }

  /// 工具栏里高亮的按钮：面板已打开的那个图标，以及任何面板、候选网格或回复面板盖住按键时的品牌键。
  private func updateToolbarActiveState() {
    emojiShortcut.isActive = emojiPicker != nil
    phrasesShortcut.isActive = phrasesPanel != nil
    clipboardShortcut.isActive = clipboardPanel != nil
    skinShortcut.isActive = skinPicker != nil
    schemeButton.isActive = schemePicker != nil
    moreShortcut.isActive = keyAreaPanel != nil || replyKeyboardShown
    moreShortcut.accessibilityValue = morePicker != nil ? "已打开" : nil
    dismissShortcut.accessibilityLabel = keyAreaPanel != nil || replyKeyboardShown ? "返回键盘" : "收起键盘"
  }

  /// 锁定的标点设置自己说了算，英文模式无论如何都输入 ASCII 标点，所以「中文标点」开关只在「跟随中英文」下的中文模式里有意义，而且只对写中文标点的方案有意义：标点走 Engine 标点路由的方案，以及注音，它的符号面板也按同一个开关选标点。
  private var chinesePunctuationSwitchApplies: Bool {
    isChineseMode && (inputScheme.writesChinese || inputScheme.isCantonese || inputScheme.isZhuyin || inputScheme.isStroke)
      && (session.sharedPreferences?["punctuation_lock"] as? String ?? "follow") == "follow"
  }

  /// 模糊音是否适用：中文模式下的拼音方案，即 Engine 会按模糊规则读取其拼写的那些方案。
  private var fuzzyPinyinApplies: Bool {
    isChineseMode && inputScheme.writesChinese && inputScheme != .wubi && inputScheme != .handwriting
  }

  /// 功能菜单（功能），按 Android 的 `FunctionPanelModel` 顺序：先是设计稿里的项，再是没有别处可放的 iOS 工具。
  ///
  /// 开关类的项让菜单停在当前页；会跳到别处的项先关掉菜单。振动相关的项只在有 Taptic Engine 的设备上出现。
  private func makeTools() -> [KeyboardTool] {
    var tools: [KeyboardTool] = [
      KeyboardTool(id: "fullWidth", title: "全角", accessibilityLabel: "全角输入", face: .glyph("全"),
                   isToggle: true, selected: fullWidthInput) { [weak self] in
        guard let self else { return }
        setFullWidthInput(!fullWidthInput)
        updateShortcutButtons()
      },
      KeyboardTool(id: "chinesePunctuation", title: "中文标点", face: .glyph("，"), isToggle: true,
                   selected: chinesePunctuation, enabled: chinesePunctuationSwitchApplies) { [weak self] in
        guard let self else { return }
        setChinesePunctuation(!chinesePunctuation)
        updateShortcutButtons()
      },
      KeyboardTool(id: "fuzzyPinyin", title: "模糊音", face: .glyph("≈"), isToggle: true,
                   selected: FuzzyPinyinPreference.settings(in: session.sharedPreferences)?.enabled == true,
                   enabled: fuzzyPinyinApplies) { [weak self] in
        guard let self else { return }
        let enabled = FuzzyPinyinPreference.settings(in: session.sharedPreferences)?.enabled == true
        session.setFuzzyPinyinEnabled(!enabled)
        applyLearningPreferences()
        updateShortcutButtons()
      },
      // 用一个开关而不是一对卡片：输出字形只是一个布尔值。
      KeyboardTool(id: "traditional", title: "繁体", accessibilityLabel: "繁体输出", face: .glyph("繁"), isToggle: true,
                   selected: showsTraditionalCharacterSet, enabled: characterSetSwitchApplies) { [weak self] in
        self?.toggleCharacterSet()
      },
      KeyboardTool(id: "handwriting", title: "手写", face: .icon(.handwriting),
                   selected: isChineseMode && inputScheme == .handwriting,
                   enabled: InputSchemePreference.offeredSchemes.contains(.handwriting)) { [weak self] in
        self?.toggleHandwritingScheme()
      },
      KeyboardTool(id: "dictionary", title: "词库", face: .icon(.lexicon)) { [weak self] in
        self?.openApp(KeyboardAppLauncher.dictionaryURL)
      },
      KeyboardTool(id: "keyboardAdjust", title: "键盘调整", face: .icon(.keyboardHeight)) { [weak self] in
        self?.showKeyboardAdjust()
      },
      // 键盘只改这个菜单里有的设置；其余设置都在 app 里，正在打字的人没有别的路可以过去。
      KeyboardTool(id: "settings", title: "设置", face: .icon(.settings)) { [weak self] in
        self?.openApp(KeyboardAppLauncher.inputSettingsURL)
      },
      KeyboardTool(id: "keySound", title: "按键音", face: .icon(.keySound), isToggle: true,
                   selected: KeyboardFeedbackPreference.soundEnabled) { [weak self] in
        KeyboardFeedbackPreference.set(!KeyboardFeedbackPreference.soundEnabled,
                                       forKey: KeyboardFeedbackPreference.soundKey)
        self?.synchronizeKeySoundPack()
        if KeyboardFeedbackPreference.soundEnabled {
          // 系统只给开了完全访问的键盘播放按键音（`playInputClick` 和音效包都是），没有权限时开关打开了也一声不响，要当场说明原因。
          if self?.hasFullAccess == false { self?.showDiagnostic("按键音需要开启键盘的“允许完全访问”。") }
          UIDevice.current.playInputClick()
        }
        self?.updateShortcutButtons()
      },
    ]
    if KeyboardFeedbackPreference.hapticsAvailable {
      tools.append(KeyboardTool(id: "vibration", title: "振动", accessibilityLabel: "按键振动", face: .icon(.vibration),
                                isToggle: true, selected: KeyboardFeedbackPreference.hapticsEnabled) { [weak self] in
        KeyboardFeedbackPreference.set(!KeyboardFeedbackPreference.hapticsEnabled,
                                       forKey: KeyboardFeedbackPreference.hapticsKey)
        if let self, hapticsEnabled {
          let profile = hapticProfile
          hapticsEngine.warmUp(profile: profile)
          if !hapticsEngine.play(profile: profile, event: .key(.standard), isPreview: true) {
            triggerFallbackImpact(profile: profile)
          }
          prepareKeyFeedback()
        }
        self?.updateShortcutButtons()
      })
    }
    tools += [
      // 与 Android 的磁贴一样：轻点在关闭和靠右之间切换，长按换边。磁贴显示存储的模式；全宽的 iPad 键盘也画单手模式（手机大小的一块贴到一侧），只在画横屏分离式键盘时让位，所以磁贴不再变暗。
      KeyboardTool(id: "oneHand", title: "单手模式", face: .icon(.oneHand), isToggle: true, selected: oneHandedMode != .off) { [weak self] in
        guard let self else { return }
        setOneHanded(oneHandedMode.toggled(swapSide: false))
      } longPress: { [weak self] in
        guard let self else { return }
        setOneHanded(oneHandedMode.toggled(swapSide: true))
      },
      // 隐私模式打开期间停止学习和统计；磁贴保持选中状态来表明这一点。
      KeyboardTool(id: "incognito", title: "隐私模式", face: .icon(.incognito), isToggle: true, selected: incognito) { [weak self] in
        guard let self else { return }
        incognito.toggle()
        KeyboardPrivacyPreference.incognito = incognito
        applyLearningPreferences()
        // 隐私会话立即禁止上屏后联想，运行时当场清掉建议，但设置隐私的接口只回一个布尔值：另取会话此刻的视图重画，候选条上不留旧联想。
        if incognito && enginePrediction { render(session.currentSnapshot()) }
        configureDiagnosticLog()
        updateShortcutButtons()
      },
      KeyboardTool(id: "about", title: "关于", face: .icon(.about)) { [weak self] in
        self?.openApp(KeyboardAppLauncher.aboutURL)
      },
    ]
    if KeyboardFeedbackPreference.hapticsAvailable {
      let profile = KeyboardFeedbackPreference.hapticProfile(in: feedbackDefaults)
      tools.append(KeyboardTool(id: "vibrationStrength", title: "振动强度 \(profile.displayTitle)", accessibilityLabel: "振动强度",
                                face: .icon(.vibrationStrength), enabled: KeyboardFeedbackPreference.hapticsEnabled,
                                caption: profile.displayTitle) { [weak self] in
        guard let self else { return }
        let strengths = KeyboardHapticStrength.allCases
        let current = strengths.firstIndex(of: KeyboardFeedbackPreference.hapticStrength(in: feedbackDefaults)) ?? 0
        let next = strengths[(current + 1) % strengths.count]
        KeyboardFeedbackPreference.set(next.rawValue, forKey: KeyboardFeedbackPreference.strengthKey)
        KeyboardFeedbackPreference.set(false, forKey: KeyboardFeedbackPreference.customHapticsKey)
        let nextProfile = KeyboardFeedbackPreference.hapticProfile(in: feedbackDefaults)
        hapticsEngine.warmUp(profile: nextProfile)
        if !hapticsEngine.play(profile: nextProfile, event: .key(.standard), isPreview: true) {
          triggerFallbackImpact(profile: nextProfile)
        }
        prepareKeyFeedback()
        updateShortcutButtons()
      })
    }
    tools += [
      KeyboardTool(id: "emoji", title: "表情", face: .icon(.toolbarEmoji)) { [weak self] in
        self?.showEmojiPicker()
      },
      KeyboardTool(id: "clipboardHistory", title: "剪贴板历史", face: .icon(.clipboardHistory)) { [weak self] in
        self?.showClipboardHistory()
      },
      KeyboardTool(id: "textEdit", title: "文本编辑", face: .glyph("↕")) { [weak self] in
        self?.showTextEditPanel()
      },
      // Windows 用 Ctrl+Shift+Alt+C 清除候选缓存。iOS 不把硬件按键交给第三方键盘，这里按不出这个组合键，所以菜单把它做成一个磁贴。
      KeyboardTool(id: "clearCandidateCache", title: "清除候选缓存", face: .glyph("清")) { [weak self] in
        self?.closeKeyboardPicker(); self?.resetCandidateCache()
      },
    ]
    return tools
  }

  /// 关掉面板并打开 app 的某个页面；app 在前台时面板没有可显示的内容。
  private func openApp(_ url: URL) {
    closeKeyboardPicker()
    KeyboardAppLauncher.open(url, from: self) { [weak self] success in
      guard !success else { return }
      DispatchQueue.main.async { [weak self] in
        self?.showDiagnostic("未能打开 iBoard，请手动打开应用。")
      }
    }
  }

  private func resetCandidateCache() {
    let snapshot = session.resetCache()
    render(snapshot)
    guard snapshot.diagnosticText == nil else { return }
    showDiagnostic("已清除候选缓存")
    renderCandidateStrip()
  }

  /// 本地输入的各个模式以磁贴列出，前面是回到菜单的「返回工具」磁贴。每个磁贴标出该模式的触发字母，即在硬件键盘上打开它的那个键。
  private func makeLocalModeTools() -> [KeyboardTool] {
    [KeyboardTool(id: "backToTools", title: "返回工具", face: .glyph("‹")) { [weak self] in
      self?.showMoreToolsPage(.root)
    }] + enabledLocalInputModes.map { mode in
      KeyboardTool(id: "localMode-" + mode.trigger, title: mode.title, face: .glyph(mode.trigger),
                   enabled: supportsLocalTools) { [weak self] in
        self?.closeKeyboardPicker()
        self?.openLocalInputMode(mode.trigger)
      }
    }
  }

  private func showMoreToolsPage(_ page: MoreToolsPage) {
    moreToolsPage = page
    updateMorePickerPage()
    morePicker?.resetToFirstPage()
  }

  /// 按当前开关状态重画打开着的菜单；工具只在菜单显示时才构建。
  private func updateMorePickerPage() {
    guard let morePicker else { return }
    switch moreToolsPage {
    case .root: morePicker.update(tools: makeTools())
    case .localInput: morePicker.update(tools: makeLocalModeTools())
    }
  }

  private func makeSpellingStrip() -> UIView {
    spellingScrollView.showsVerticalScrollIndicator = false
    spellingScrollView.accessibilityIdentifier = "nineKeySpellingStrip"
    spellingScrollView.disableEdgeEffects()
    return spellingScrollView
  }

  /// 拼音选择条：九键画在网格左侧的侧栏里（竖排），全拼 14 键画在读音行右侧（横排）。两处按钮各自复用，只有当前布局的那一处有内容。
  private func updateSpellingStrip() {
    // 布局依赖仍然每次核对，但拼音条本身在连续输入中通常没有任何变化；重复给每个按钮写配置会把布局工作塞进每个按键的主线程路径。
    updateKeyboardLayoutIfNeeded()
    let spellings = currentNineKeySpellings
    iosNativeNineKeyView?.updateState(composing: hasComposition, spellings: spellings)
    if nineKeyPanelUsesTopBarSpellings
      || reservesTopPinyinRow
      || showsNativeNineKeyTopSpellingRow
      || (nativeNineKeyTopSpellingHeightConstraint?.constant ?? 0) > 0 {
      updateNineKeyStripSpellingBar()
    }
    let inReadingRow = readingRowCarriesSpellings
    candidatePanelTransitionController.syncSideSpellingRail(
      carriesSpellings: sidebarCarriesSpellings,
      scrollView: spellingScrollView
    )
    let inputs = SpellingStripInputs(spellings: spellings, inReadingRow: inReadingRow)
    guard appliedSpellingStripInputs != inputs else { return }
    appliedSpellingStripInputs = inputs
    fillSpellingButtons(&spellingButtons, in: nil, spellings: inReadingRow ? [] : spellings, readingRow: false)
    fillSpellingButtons(&readingSpellingButtons, in: readingSpellingStack, spellings: inReadingRow ? spellings : [],
                        readingRow: true)
    spellingScrollView.buttons = spellingButtons
    let readingStripShown = inReadingRow && !spellings.isEmpty
    if readingSpellingScrollView.isHidden == readingStripShown { readingSpellingScrollView.isHidden = !readingStripShown }
    readingSpellingMinimumWidth?.isActive = readingStripShown
    if spellingScrollView.contentOffset != .zero { spellingScrollView.setContentOffset(.zero, animated: false) }
    if readingSpellingScrollView.contentOffset != .zero { readingSpellingScrollView.setContentOffset(.zero, animated: false) }
  }

  /// 拼音选择条是否在读音行里：14 键和 18 键是，九键的在侧栏里。
  private var readingRowCarriesSpellings: Bool { typesLetterGrid }

  /// 九键侧栏此刻画拼音选择条，而不是标点列。14 键的选择条在读音行里，不占这个侧栏。
  private var sidebarCarriesSpellings: Bool { !showsSymbols && !readingRowCarriesSpellings && !currentNineKeySpellings.isEmpty }

  private func fillSpellingButtons(_ buttons: inout [UIButton], in stack: UIStackView?, spellings: [String], readingRow: Bool) {
    while buttons.count < spellings.count {
      let button = UIButton(type: .system)
      button.addAction(UIAction { [weak self, weak button] _ in
        guard let self, let button else { return }
        self.playInputClick()
        self.chooseVisibleNineKeySpelling(at: UInt(button.tag))
      }, for: .primaryActionTriggered)
      buttons.append(button)
      if let stack { stack.addArrangedSubview(button) } else { spellingScrollView.addSubview(button) }
    }
    for (index, button) in buttons.enumerated() {
      guard spellings.indices.contains(index) else {
        button.isHidden = true
        continue
      }
      let spelling = spellings[index]
      if button.isHidden { button.isHidden = false }
      // 列表变化不代表每一格都变化；复用同位置的拼写，避免整列重新排版。皮肤由统一的换肤路径更新。
      guard button.configuration?.title != spelling else { continue }
      // 与共用侧栏的标点一样，只画文字，强调色留给读音和首选词块。
      // 读音行里的拼音条同样只画文字，字号比读音大一号，左右留出间距好点中，高度就是读音行的高度。
      var configuration = UIButton.Configuration.plain()
      configuration.title = spelling
      configuration.titleLineBreakMode = .byClipping
      configuration.contentInsets = readingRow
        ? NSDirectionalEdgeInsets(top: 0, leading: 6, bottom: 0, trailing: 6)
        : NSDirectionalEdgeInsets(top: 6, leading: 2, bottom: 6, trailing: 2)
      let size: CGFloat = readingRow ? Self.preeditFontSize + 1 : 14
      configuration.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { attributes in
        var attributes = attributes
        attributes.font = .systemFont(ofSize: size)
        return attributes
      }
      configuration.baseForegroundColor = KeyboardTheme.current.keyForeground
      configuration.background.backgroundColor = .clear
      configuration.background.customView = nil
      configuration.background.strokeWidth = 0
      button.configuration = configuration
      button.layer.shadowOpacity = 0
      button.tag = index
      button.isHidden = false
      button.accessibilityLabel = KeyboardNineKeyPanelColumns.spellingAccessibilityLabel(spelling)
      button.accessibilityIdentifier = (readingRow ? "readingSpelling_" : "nineKeySpelling_") + spelling
    }
  }

  /// Digits 1–0: the full-size iPad keyboard's number row, and the phone's 顶部数字行 (`touch_number_row`). They go through the same path as the symbol layer's digits, so with a composition open 1–9 pick candidates as on the desktop.
  private func makeNumberRow() -> UIStackView {
    let row = makeRow()
    for digit in "1234567890" {
      let text = String(digit)
      let key = makeKey(title: text, accessibilityLabel: text) { [weak self] in
        self?.countKeyPress(TypingKeyID.character(text))
        self?.handleSymbol(text)
      }
      key.accessibilityIdentifier = "numberRowKey\(text)"
      // A phone key in a row of ten is about 33pt wide; the plain configuration's default side insets left a dynamic-type digit less room than it needs, and `.byClipping` cut its right half off. No insets and the fixed 20pt Android's number row uses, like the symbol layer's first row.
      key.configuration?.contentInsets = .zero
      applySymbolLayerFont(to: key, standardSize: 20)
      row.addArrangedSubview(key)
    }
    row.accessibilityIdentifier = "numberRow"
    row.isHidden = true
    return row
  }

  /// A row of Dachen keys. Each key draws its bopomofo symbol or tone mark and sends its ASCII key; the bottom row ends with Backspace, since Dachen takes the whole digit row and the symbol panel keeps its own.
  private func makeZhuyinRow(_ keys: [String], includesDelete: Bool) -> UIStackView {
    let row = makeRow()
    for key in keys {
      let face = ZhuyinKeyLayout.keycap(for: key) ?? key
      let button = makeKey(title: face, accessibilityLabel: "注音 \(face)") { [weak self] in
        self?.countKeyPress(TypingKeyID.character(key))
        self?.handleZhuyinKey(key)
      }
      button.accessibilityIdentifier = "zhuyinKey\(key)"
      row.addArrangedSubview(button)
    }
    if includesDelete {
      let delete = makeDeleteKey()
      delete.accessibilityIdentifier = "zhuyinDelete"
      row.addArrangedSubview(delete)
    }
    row.accessibilityIdentifier = "zhuyinRow"
    return row
  }

  /// 14 键或 18 键的一排（`FourteenKeyLayout`、`EighteenKeyLayout`）。点一下把这一组的组码交给引擎（`handleLetterGridKey`），长按弹出这一键的字母；18 键两个字母的键还挂着双拼横滑（`handleEighteenKeySwipe`）。键都用 `makeKey` 建，不进 `letterButtons` 和滑行的 `glideLetterKeys`，所以 Shift 的大小写、双拼键位提示、角标滑动和滑行输入都碰不到它们。第三排两端是分词键和 ⌫。14 键第二排不缩进，两端键与 26 键的 ⇧、⌫ 同宽；18 键第一排和第三排都是七个等宽的键（第三排两端键与字母键同宽），第二排六个键平分整行，A 与 Q 左对齐、L 与 P 右对齐，与 Android、鸿蒙相同。
  private func makeLetterGridRow(_ keys: [FourteenKeyLayout.Key], grid: LetterKeyGrid, includesEdges: Bool) -> UIStackView {
    let prefix = grid == .eighteenKey ? "eighteenKey" : "fourteenKey"
    let row = makeRow()
    row.accessibilityIdentifier = "\(prefix)Row"
    for key in keys {
      let button = makeKey(title: key.face, accessibilityLabel: key.accessibilityLabel) { [weak self] in
        self?.countKeyPress(key.keyID)
        self?.handleLetterGridKey(key)
      }
      button.accessibilityIdentifier = "\(prefix)\(key.face)"
      // 不画按键预览气泡，与九键和 Android、鸿蒙的 14 键相同：一键是一组字母，气泡里放大的键面说不出这一下打的是哪个字母。
      applyLetterFont(to: button)
      if grid == .eighteenKey {
        // 七个键一排，窄屏上两个字母的键面贴着键边；与 Android 的 12–22 自适应字号一样只缩小、不换行。
        button.configuration?.contentInsets = .zero
        button.titleLabel?.adjustsFontSizeToFitWidth = true
        button.titleLabel?.minimumScaleFactor = 12 / 22
      }
      if !key.holdLetters.isEmpty {
        let hold = UILongPressGestureRecognizer(target: self, action: #selector(handleFourteenKeyHold(_:)))
        // 与九键的长按同一个时长，理由见 `makeNineKeyLayout`。
        hold.minimumPressDuration = Self.nineKeyHoldDuration
        button.addGestureRecognizer(hold)
        button.accessibilityHint = "长按输入 " + key.holdLetters.joined(separator: " 或 ")
      }
      // 横滑总是挂上，接手时再看当前方案（`gestureRecognizerShouldBegin`）：键面先于方案配置建好，切到双拼后不必重建按键。
      if grid == .eighteenKey && key.letters.count == 2 {
        let swipe = EighteenKeySwipeGestureRecognizer(letters: key.letters, target: self,
                                                      action: #selector(handleEighteenKeySwipe(_:)))
        swipe.delegate = self
        button.addGestureRecognizer(swipe)
      }
      letterGridButtons.append((button, key))
      row.addArrangedSubview(button)
    }
    guard includesEdges else { return row }
    let separator = makeKey(title: "", accessibilityLabel: "", function: true) { [weak self] in
      self?.handleFourteenKeySeparator()
    }
    separator.configuration?.contentInsets = .zero
    separator.configuration?.titleTextAttributesTransformer = Self.functionLabelTransformer
    separator.accessibilityIdentifier = "\(prefix)Separator"
    letterGridSeparatorButtons.append(separator)
    row.insertArrangedSubview(separator, at: 0)
    updateFourteenKeySeparator()
    let delete = makeDeleteKey()
    delete.accessibilityIdentifier = "\(prefix)Delete"
    row.addArrangedSubview(delete)
    // 18 键第三排的七个键按 `fillEqually` 等分，与上面两排的键同宽。
    guard grid == .fourteenKey else { return row }
    row.distribution = .fill
    let letters = Array(row.arrangedSubviews.dropFirst().dropLast())
    NSLayoutConstraint.activate(letters.dropFirst().map { $0.widthAnchor.constraint(equalTo: letters[0].widthAnchor) })
    fourteenKeyEdgeWidths = [separator, delete].map { edge in
      (phone: edge.widthAnchor.constraint(equalToConstant: Self.phoneLetterEdgeWidth),
       tablet: edge.widthAnchor.constraint(equalTo: row.widthAnchor, multiplier: Self.tabletFourteenKeyEdgeRatio))
    }
    return row
  }

  /// iPad 上 14 键第三排两端键占这一排的比例：26 键第三排是 ⇧、七个字母、，。、⇧，两个 ⇧ 各 `TabletLetterLayout.shiftWeight` 个键宽，一个 ⇧ 占这一排的这么多。
  static let tabletFourteenKeyEdgeRatio: CGFloat = TabletLetterLayout.shiftWeight / (9 + 2 * TabletLetterLayout.shiftWeight)

  /// 字母网格的一键：把这一组的组码交给引擎。设置在键盘开着时被改掉、方案已经不是这种网格时，这次过期的点按什么也不做，组码不会落进别的方案或另一种网格。
  private func handleLetterGridKey(_ key: FourteenKeyLayout.Key) {
    playInputClick()
    guard isChineseMode else { return }
    synchronizeInputSchemePreference()
    guard typesLetterGrid, letterGrid == key.grid else { return }
    render(session.gridKey(key.code))
  }

  /// 14 键和 18 键第三排的分词键，照搬九键的 1 键：组字时送 `'`，在已打的组码末尾定一个音节分界，只定在哪里断、不定是哪个拼音；空闲时打开符号面板。五笔 14 键没有音节可分，引擎也不收 `'`，这个键总是打开符号面板。
  private func handleFourteenKeySeparator() {
    // 一个键一个键位 id：不论组字与否都记作符号键，与 Android、鸿蒙的 14 键相同。
    countKeyPress(TypingKeyID.symbol)
    if separatorSplitsSyllables {
      handleCharacter("'")
    } else {
      showSymbolPanel()
    }
  }

  /// 第三排左端键此刻是不是「分词」：拼音的字母网格正在组字时是，空闲时和五笔 14 键是「符」。
  private var separatorSplitsSyllables: Bool { hasComposition && !typesWubiGrid }

  /// 分词键的键面跟着组字状态在「符」和「分词」之间换，render 时调用。
  private func updateFourteenKeySeparator() {
    let splits = separatorSplitsSyllables
    let face = splits ? "分词" : "符"
    for button in letterGridSeparatorButtons {
      if button.configuration?.title != face { button.configuration?.title = face }
      button.accessibilityLabel = splits ? "拼音分词" : "符号"
    }
  }

  /// 长按 14 键或 18 键的一键：弹出这一键的字母，支持单指横滑直选或松手再点选，选中后与九键一样先结束组字，再上屏这个字母。长按取代这次点按，所以按键在这里记一次，菜单里选的那一项不再记。
  @objc private func handleFourteenKeyHold(_ gesture: UILongPressGestureRecognizer) {
    guard let button = gesture.view as? UIButton,
          let key = letterGridButtons.first(where: { $0.button === button })?.key, !key.holdLetters.isEmpty else { return }
    trackKeyHoldLongPress(gesture, keyID: key.keyID, options: key.holdLetters)
  }

  /// 18 键双拼的横滑：拖动时键面换成选中的字母，松手时把它作为精确组码（大写）交给当前双拼网格；回到起点附近或被取消时什么也不输入。这一下记在这个键上，与点按同一个统计 id。
  @objc private func handleEighteenKeySwipe(_ gesture: EighteenKeySwipeGestureRecognizer) {
    guard let button = gesture.view as? UIButton,
          let key = letterGridButtons.first(where: { $0.button === button })?.key else { return }
    switch gesture.state {
    case .began, .changed:
      let face = gesture.selected.map(String.init) ?? key.face
      if button.configuration?.title != face { button.configuration?.title = face }
    case .ended:
      button.configuration?.title = key.face
      guard let letter = gesture.selected else { return }
      // 横滑接管的是这个键的那次按下，按下时已经反馈过，松手上屏不再响第二下。
      KeyboardKeyButton.releasing(button) {
        countKeyPress(key.keyID)
        playInputClick()
        guard isChineseMode else { return }
        synchronizeInputSchemePreference()
        guard typesEighteenKeyShuangpin else { return }
        render(session.gridKey(String(letter)))
      }
    default:
      button.configuration?.title = key.face
    }
  }

  /// 中文模式的全拼或双拼 14 键、18 键和五笔 14 键把触摸交给引擎网格；英文模式和本地输入模式画 26 键字母。
  private var typesLetterGrid: Bool { isChineseMode && usesLetterGrid && !isInLocalMode }

  /// 五笔 14 键：组码由五笔方案按组展开码表，没有拼音选择，候选照五笔展开；组码字母（`editing_text`）不显示。
  private var typesWubiGrid: Bool { typesLetterGrid && inputScheme == .wubi }

  /// 18 键双拼：两个字母的键可以横滑选字母。全拼 18 键只点按，与 Android 相同。
  private var typesEighteenKeyShuangpin: Bool { typesLetterGrid && letterGrid == .eighteenKey && usesShuangpin }

  private func makeLetterRow(_ letters: [Character], includesShift: Bool) -> UIStackView {
    let row = makeRow()
    if includesShift {
      let button = makeIconKey(Self.shiftIcon, accessibilityLabel: "大写", symbolConfig: Self.functionSymbolConfig) { [weak self] in
        self?.handleLetterShift(keyID: TypingKeyID.shift)
      }
      button.accessibilityIdentifier = "shiftButton"
      shiftButton = button
      configureShiftChord(on: button)
      row.addArrangedSubview(button)
    }
    for letter in letters {
      let text = String(letter)
      let button = makeTouchKey(title: text, accessibilityLabel: text.uppercased()) { [weak self] key in
        self?.countKeyPress(TypingKeyID.character(text))
        let record = key?.takeTouchDownRecord()
        self?.handleCharacter(text, touchDown: record?.point, isRealTouch: record?.isRealTouch ?? false)
      }
      (button as? KeyboardKeyButton)?.showsPressPreview = true
      (button as? KeyboardKeyButton)?.supportsRollover = true
      // 下滑或长按会像符号层按键那样输入角标提示的符号，并记作这个字母键的一次按键，与 Android 的 commitNineKeyLiteral 路径一致。
      (button as? KeyboardKeyButton)?.onCornerHint = { [weak self] hint in
        self?.countKeyPress(TypingKeyID.character(text))
        self?.insertSymbolLayerLiteral(hint)
      }
      applyLetterFont(to: button)
      letterButtons.append((button: button, lowercase: text, hint: attachHintLabel(to: button),
                            corner: attachCornerHintLabel(to: button)))
      row.addArrangedSubview(button)
    }
    if includesShift {
      let delete = makeDeleteKey()
      delete.accessibilityIdentifier = "letterDeleteKey"
      letterDeleteKey = delete
      row.addArrangedSubview(delete)
      row.distribution = .fill
      // 让 Shift 和删除键容易按到；七个字母在两者之间均分。iPad 键盘把 ⌫ 移到第一排，所以它的宽度约束低于 required，让 stack view 能在这里把它隐藏。
      let shift = row.arrangedSubviews[0]
      let keys = Array(row.arrangedSubviews.dropFirst().dropLast())
      phoneThirdRowLastLetter = keys.last as? UIButton
      let deleteWidth = delete.widthAnchor.constraint(equalToConstant: Self.phoneLetterEdgeWidth)
      deleteWidth.priority = .init(999)
      phoneDeleteWidth = deleteWidth
      let shiftWidth = shift.widthAnchor.constraint(equalToConstant: Self.phoneLetterEdgeWidth)
      phoneShiftWidth = shiftWidth
      tabletShiftWidth = shift.widthAnchor.constraint(equalTo: keys[0].widthAnchor, multiplier: TabletLetterLayout.shiftWeight)
      NSLayoutConstraint.activate([shiftWidth, deleteWidth]
        + keys.dropFirst().map { $0.widthAnchor.constraint(equalTo: keys[0].widthAnchor) })
      // The iPad system keyboard ends this row with comma and full stop. They start hidden and
      // their widths sit below required so the stack view's own hiding constraint wins on phones.
      for ascii in [",", "."] {
        let chinese = Self.chineseSymbolFaces[ascii] ?? ascii
        let key = makeKey(title: chinese, accessibilityLabel: "符号 \(chinese)") { [weak self] in
          self?.countKeyPress(TypingKeyID.character(ascii))
          self?.handleSymbol(ascii)
        }
        key.accessibilityIdentifier = ascii == "," ? "letterRowCommaKey" : "letterRowPeriodKey"
        key.isHidden = true
        symbolKeyFaces.append((key, ascii, chinese))
        letterRowPunctuationKeys.append(key)
        row.insertArrangedSubview(key, at: row.arrangedSubviews.count - 1)
        let width = key.widthAnchor.constraint(equalTo: keys[0].widthAnchor)
        width.priority = .init(999)
        width.isActive = true
      }
      // iPad 键盘在 ，。 之后的第二个 ⇧，手机在这个位置是 ⌫。两个 Shift 是同一个键。
      let rightShift = makeIconKey(Self.shiftIcon, accessibilityLabel: "大写", symbolConfig: Self.functionSymbolConfig) { [weak self] in
        self?.handleLetterShift(keyID: TypingKeyID.shiftRight)
      }
      rightShift.accessibilityIdentifier = "rightShiftButton"
      rightShift.isHidden = true
      rightShiftButton = rightShift
      configureShiftChord(on: rightShift)
      row.addArrangedSubview(rightShift)
      let rightShiftWidth = rightShift.widthAnchor.constraint(equalTo: keys[0].widthAnchor, multiplier: TabletLetterLayout.shiftWeight)
      rightShiftWidth.priority = .init(999)
      rightShiftWidth.isActive = true
    }
    if letters == letterRows[0] {
      // iPad 键盘的 ⌫ 在第一排末尾；手机仍放在第三排。
      let delete = makeDeleteKey()
      delete.accessibilityIdentifier = "tabletDeleteKey"
      delete.isHidden = true
      tabletDeleteKey = delete
      row.addArrangedSubview(delete)
      let tab = makeSymbolKey(symbol: "arrow.right.to.line", accessibilityLabel: "Tab") { [weak self] in
        self?.countKeyPress(TypingKeyID.tab)
        self?.handleTab()
      }
      tab.accessibilityIdentifier = "tabKey"
      tab.isHidden = true
      tabKey = tab
      row.insertArrangedSubview(tab, at: 0)
      row.distribution = .fill
      // 字母保持等宽；Tab 宽一个半键，⌫ 宽 1.3 个键，都低于 required，Tab 或 ⌫ 隐藏时由字母填满这一排。
      let keys = row.arrangedSubviews.filter { $0 !== tab && $0 !== delete }
      NSLayoutConstraint.activate(keys.dropFirst().map { $0.widthAnchor.constraint(equalTo: keys[0].widthAnchor) })
      let width = tab.widthAnchor.constraint(equalTo: keys[0].widthAnchor, multiplier: 1.5)
      width.priority = .init(999)
      width.isActive = true
      let deleteWidth = delete.widthAnchor.constraint(equalTo: keys[0].widthAnchor, multiplier: TabletLetterLayout.deleteWeight)
      deleteWidth.priority = .init(999)
      deleteWidth.isActive = true
    }
    if letters == letterRows[1] {
      // 读屏标签随方案变化，由 `updateLetterCaseControls` 按当前方案写入。
      let key = makeTouchKey(title: ";", accessibilityLabel: inputScheme.semicolonFinalKeyAccessibilityLabel) { [weak self] key in
        self?.countKeyPress(TypingKeyID.character(";"))
        let record = key?.takeTouchDownRecord()
        self?.handleCharacter(";", touchDown: record?.point, isRealTouch: record?.isRealTouch ?? false)
      }
      key.accessibilityIdentifier = "microsoftFinalKey"
      (key as? KeyboardKeyButton)?.showsPressPreview = true
      (key as? KeyboardKeyButton)?.supportsRollover = true
      applyLetterFont(to: key)
      microsoftFinalKey = key
      letterButtons.append((button: key, lowercase: ";", hint: attachHintLabel(to: key), corner: attachCornerHintLabel(to: key)))
      row.addArrangedSubview(key)
      // iPad 键盘的回车在第二排末尾，底行没有回车。它的外观和行为都与底行的回车相同（`returnKeys`）。
      let enter = makeKey(title: "换行", accessibilityLabel: "换行", function: true) { [weak self] in
        self?.countKeyPress(TypingKeyID.enter)
        self?.handleReturn()
      }
      enter.accessibilityIdentifier = "tabletReturnKey"
      (enter as? KeyboardKeyButton)?.pressSoundClass = .enter
      enter.titleLabel?.adjustsFontSizeToFitWidth = true
      enter.titleLabel?.minimumScaleFactor = 0.65
      enter.isHidden = true
      tabletReturnKey = enter
      row.addArrangedSubview(enter)
      row.distribution = .fill
      // 字母保持等宽，`;`（微软双拼、粤语双拼）以低于 required 的约束与它们等宽，隐藏时 stack view 的零宽约束胜出；回车宽 1.75 个键，同样低于 required，让手机能把它隐藏。
      let keys = row.arrangedSubviews.filter { $0 !== enter }
      for other in keys.dropFirst() {
        let width = other.widthAnchor.constraint(equalTo: keys[0].widthAnchor)
        if other === key { width.priority = .init(999) }
        width.isActive = true
      }
      let enterWidth = enter.widthAnchor.constraint(equalTo: keys[0].widthAnchor, multiplier: TabletLetterLayout.returnWeight)
      enterWidth.priority = .init(999)
      enterWidth.isActive = true
    }
    return row
  }

  /// 手机第三排字母上的 ⇧ 和 ⌫。
  private static let phoneLetterEdgeWidth: CGFloat = 44

  /// 对齐 KeyboardKit / iOS 原生与 Lokey 字母键字号：小写态略大（手机 25pt / iPad 22pt），大写态收紧（Lokey 22.5pt / 其余手机 22pt / iPad 20pt），固定字号不跟随动态字体。
  static func letterFontSize(_ formFactor: KeyboardFormFactor, uppercase: Bool = false, lokey: Bool = false) -> CGFloat {
    if formFactor == .tablet { return uppercase ? 20 : 22 }
    if lokey { return uppercase ? LokeyVisualStyle.uppercaseLetterFontSize : LokeyVisualStyle.lowercaseLetterFontSize }
    return uppercase ? 22 : 25
  }

  private func applyLetterFont(to button: UIButton) {
    button.configuration?.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { [weak self] attributes in
      var attributes = attributes
      let uppercase = (self?.letterCaseState ?? .lowercase) != .lowercase
      let lokey = self?.lokeyStyleActive == true
      let size = Self.letterFontSize(self?.keyFaceFormFactor ?? .phone, uppercase: uppercase, lokey: lokey)
      attributes.font = KeyboardTheme.current.usesMonospacedFont
        ? .monospacedSystemFont(ofSize: size, weight: .regular) : .systemFont(ofSize: size, weight: .regular)
      return attributes
    }
  }

  // 双拼提示保持单行缩字，由按键按最终尺寸排版，避免隐藏标签参与约束引擎迁移。
  private func attachHintLabel(to button: UIButton) -> UILabel {
    let label = KeyboardBottomHintLabel()
    button.addSubview(label)
    (button as? KeyboardKeyButton)?.bottomHintLabel = label
    return label
  }

  /// 设计稿的符号提示：10pt，用皮肤的次要颜色，距按键上边 3pt、右边 5pt，与 Android 的 KeyHintButton 画法一致。它只是画上去的，所以按键的无障碍标签仍是字母。
  private func attachCornerHintLabel(to button: UIButton) -> UILabel {
    let label = UILabel()
    label.font = .systemFont(ofSize: 10, weight: .regular)
    label.textColor = KeyboardTheme.current.secondary
    label.textAlignment = .right
    label.numberOfLines = 1
    label.isHidden = true
    label.isAccessibilityElement = false
    label.accessibilityIdentifier = "letterCornerHint"
    label.translatesAutoresizingMaskIntoConstraints = false
    button.addSubview(label)
    NSLayoutConstraint.activate([
      label.topAnchor.constraint(equalTo: button.topAnchor, constant: 3),
      label.trailingAnchor.constraint(equalTo: button.trailingAnchor, constant: -5),
    ])
    return label
  }

  private func makeSymbolRow(_ symbols: [String]) -> UIStackView {
    let row = makeRow()
    for symbol in symbols {
      let key = makeKey(title: symbol, accessibilityLabel: "符号 \(symbol)") { [weak self] in
          guard let self else { return }
          let sent = Self.symbolRowKey(symbol, tibetan: typesTibetan)
          countKeyPress(TypingKeyID.character(sent))
          handleSymbol(sent)
        }
      (key as? KeyboardKeyButton)?.showsPressPreview = true
      if let chinese = Self.chineseSymbolFaces[symbol] {
        symbolKeyFaces.append((key, symbol, chinese))
      }
      if Self.symbolRowKey(symbol, tibetan: true) != symbol {
        tibetanPlusKey = key
      }
      row.addArrangedSubview(key)
    }
    return row
  }

  /// 补充行只在源字母页有数字行时显示，使用相同等高和分体规则。
  private func makeSymbolExtraRow() -> UIStackView {
    let row = makeRow()
    row.accessibilityIdentifier = "symbolExtraRow"
    row.isHidden = true
    for column in 0..<10 {
      let key = makeKey(title: "", accessibilityLabel: "") { [weak self] in
        guard let self else { return }
        let face = symbolExtraRowFaces[column]
        if numberPadShown {
          countKeyPress(TypingKeyID.character(face))
          typeNumberPadText(face)
        } else {
          typeSymbolLayerFace(face)
        }
      }
      key.accessibilityIdentifier = "symbolExtraKey\(column)"
      (key as? KeyboardKeyButton)?.showsPressPreview = true
      // Same ten-key width as the number row it stands in for, so the same zero insets (see `makeNumberRow`).
      key.configuration?.contentInsets = .zero
      applySymbolLayerFont(to: key, standardSize: 18)
      symbolExtraRowKeys.append(key)
      row.addArrangedSubview(key)
    }
    return row
  }

  private var symbolExtraRowFaces: [String] {
    SymbolLayerLayout.extraRow(more: showsMoreSymbols, numberPad: numberPadShown,
                              chinese: symbolLayerIsChinese && symbolLayerEngineWritesChinesePunctuation)
  }

  /// 设计稿 123 / #+= 层三排按键中的一排。按键只建一次，每次换层时从 `SymbolLayerLayout` 取键面（`updateSymbolLayerFaces`）；点按时读屏幕上的键面，所以按键显示的和写出的不会对不上。第三排建 6 个标点槽（第 6 槽仅 Lokey 样式显示），两端放 `#+=` / `123` 切换键和 ⌫。
  private func makeSymbolLayerRow(_ index: Int) -> UIStackView {
    let row = makeRow()
    row.accessibilityIdentifier = "symbolLayerRow\(index)"
    let count = index == 2 ? 6 : SymbolLayerLayout.characterRows(more: false, chinese: true)[index].count
    var keys: [UIButton] = []
    for column in 0..<count {
      let key = makeKey(title: "", accessibilityLabel: "") { [weak self] in
        self?.typeSymbolLayerKey(row: index, column: column)
      }
      (key as? KeyboardKeyButton)?.showsPressPreview = true
      key.configuration?.contentInsets = .zero
      // 标准样式沿用第一排 20pt、二三排 18pt；Lokey 样式全三排单字符统一 22pt（多字符 17.5pt）。
      applySymbolLayerFont(to: key, standardSize: index == 0 ? 20 : 18)
      key.accessibilityIdentifier = "symbolLayerKey\(index)_\(column)"
      attachCalloutLongPress(to: key, action: #selector(handleSymbolLayerKeyHold(_:)))
      keys.append(key)
      row.addArrangedSubview(key)
    }
    symbolLayerKeys.append(keys)
    guard index == 2, let first = keys.first else { return row }
    if keys.count > 5 {
      symbolLayerExtraPunctuationKey = keys[5]
      keys[5].isHidden = !lokeyStyleActive
    }
    let toggle = makeKey(title: SymbolLayerLayout.toggleTitle(more: false),
                         accessibilityLabel: SymbolLayerLayout.toggleLabel(more: false), function: true) { [weak self] in
      self?.countKeyPress(TypingKeyID.layer)
      self?.toggleMoreSymbols()
    }
    toggle.configuration?.contentInsets = .zero
    toggle.configuration?.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { [weak self, weak toggle] attributes in
      var attributes = attributes
      let size: CGFloat
      if self?.lokeyStyleActive == true {
        size = toggle?.configuration?.title == SymbolLayerLayout.toggleTitle(more: false)
          ? LokeyVisualStyle.symbolMoreToggleFontSize
          : LokeyVisualStyle.layerToggleFontSize
      } else {
        size = 16
      }
      attributes.font = .systemFont(ofSize: size, weight: .regular)
      return attributes
    }
    toggle.accessibilityIdentifier = "symbolLayerToggle"
    symbolLayerToggle = toggle
    row.insertArrangedSubview(toggle, at: 0)
    let delete = makeDeleteKey()
    delete.accessibilityIdentifier = "symbolLayerDeleteKey"
    symbolLayerDeleteKey = delete
    row.addArrangedSubview(delete)
    row.distribution = .fill
    let equalWidths = keys.dropFirst().enumerated().map { offset, key -> NSLayoutConstraint in
      let constraint = key.widthAnchor.constraint(equalTo: first.widthAnchor)
      // 第 6 颗标点键在非 Lokey 样式下会隐藏，略降优先级让 UIStackView 零宽约束无冲突胜出。
      if offset == 4 { constraint.priority = .init(999) }
      return constraint
    }
    let standardEdges = [
      toggle.widthAnchor.constraint(equalTo: first.widthAnchor, multiplier: SymbolLayerLayout.edgeWeight),
      delete.widthAnchor.constraint(equalTo: first.widthAnchor, multiplier: SymbolLayerLayout.edgeWeight),
    ]
    let lokeyEdges = [
      toggle.widthAnchor.constraint(equalToConstant: LokeyLayoutMetrics.sideKeyMinimumWidth),
      delete.widthAnchor.constraint(equalToConstant: LokeyLayoutMetrics.sideKeyMinimumWidth),
    ]
    symbolLayerStandardEdgeConstraints = standardEdges
    symbolLayerLokeyEdgeConstraints = lokeyEdges
    NSLayoutConstraint.activate(equalWidths + (lokeyStyleActive ? lokeyEdges : standardEdges))
    return row
  }

  /// 符号层按键的键面，与字母一样用固定字号，免得大字设置把符号挤出按键；Lokey 样式下全三排单字符统一 22pt（对应 `0x1001bef10`）。
  private func applySymbolLayerFont(to button: UIButton, standardSize: CGFloat) {
    button.configuration?.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { [weak self, weak button] attributes in
      var attributes = attributes
      let size: CGFloat
      if self?.lokeyStyleActive == true {
        let count = button?.configuration?.title?.count ?? 1
        size = count > 1 ? LokeyVisualStyle.multiCharacterSymbolFontSize : LokeyVisualStyle.symbolCharacterFontSize
      } else {
        size = standardSize
      }
      attributes.font = KeyboardTheme.current.usesMonospacedFont
        ? .monospacedSystemFont(ofSize: size, weight: .regular) : .systemFont(ofSize: size, weight: .regular)
      return attributes
    }
  }

  /// 123 / #+= 层是否画中文版本：与底行 ，。 遵循同一规则。英文、本地工具和写 ASCII 标点的方案（韩语、越南语、藏文）用 ASCII 版本，其中的标点正是这些输入会写出的。
  private var symbolLayerIsChinese: Bool {
    isChineseMode && !isInLocalMode && !inputScheme.writesAsciiPunctuation
  }

  /// 手机底行的逗号键是否画并输入日语的 、：日语方案的中文模式，不在本地输入模式里。
  private var writesJapaneseComma: Bool {
    isChineseMode && inputScheme.isJapanese && !isInLocalMode
  }

  /// 26 键、14/18 键、手写、英文与假名等非九宫格键面的 123 层，以及九宫格/笔画的 #+= 层此刻是否画设计稿符号层（`SymbolLayerLayout`）。大千注音的 `， . / ; -` 被注音键占用，它的 123 直接画每排十键的共享符号行（`symbolRowViews`，首排为 1…0），不走设计稿符号层。不是 private：布局测试会固定它。
  static func drawsSymbolLayer(symbols: Bool, numberPad: Bool, dachen: Bool) -> Bool {
    symbols && !numberPad && !dachen
  }

  /// 数字入口（123）一律打开数字九宫格：中文、英文、本地模式，以及日文（罗马字与假名）、韩文、越南文、藏文、大千注音、笔画、手写、14/18 键和 26 键一族都一样，iPhone 与 iPad 全尺寸键盘都一样；#+= 页仍是完整的符号层（大千注音是共享的每排十键符号行），从那里按 123 回到数字九宫格。这是维护者的产品决定，取代原来「独立语言、本地模式和英文保留各自 123 层」的约定。不是 private：布局测试会固定它。
  static func drawsNumberPad(symbols: Bool, moreSymbols: Bool, nineKey: Bool) -> Bool {
    symbols && !moreSymbols && nineKey
  }

  /// 数字九宫格上回到字母的那个键印什么：键面是进入前的那块键盘，与 Android `KeyboardActionRow.layerTitle` 的短名一致。只用在数字九宫格上，#+= 页的这个键印的字见 `moreSymbolsReturnTitle`。英文和本地模式是英文字母页的「ABC」（`SymbolLayerLayout.lettersTitle(chinese: false)`），日文罗马字、越南文和藏文的字母键也是拉丁字母，同样印「ABC」；韩文印「한」，假名九键印「あいう」，大千注音印「注」；中文里 14 键、18 键（含双拼 18 键，`letterGrid`）和笔画印各自的短名，拼音九键一族印「九键」，26 键一族和手写印中文字母页的「拼音」。不是 private：测试会固定它。
  static func numberPadReturnTitle(scheme: ChineseInputScheme, chinese: Bool, localMode: Bool,
                                   letterGrid: LetterKeyGrid? = nil) -> String {
    guard chinese && !localMode else { return SymbolLayerLayout.lettersTitle(chinese: false) }
    if let letterGrid { return letterGrid.shortTitle }
    switch scheme {
    case .fourteenKey: return LetterKeyGrid.fourteenKey.shortTitle
    case .eighteenKey: return LetterKeyGrid.eighteenKey.shortTitle
    case .stroke: return "笔"
    case .nineKey, .nineKeyShuangpin: return "九键"
    case .japaneseNineKey: return "あいう"
    case .zhuyin: return "注"
    default:
      if scheme.isKorean { return "한" }
      return SymbolLayerLayout.lettersTitle(chinese: !scheme.isJapanese && !scheme.writesAsciiPunctuation)
    }
  }

  /// #+= 页底行那个键印什么，保持数字入口改成数字九宫格之前的字样：设计稿的 #+= 层按这一层画中文版还是英文版印「拼音」或「ABC」（`SymbolLayerLayout.lettersTitle`，规则同 `symbolLayerIsChinese`），不按进入前的键面区分，所以 14/18 键、笔画、拼音九键和日文罗马字的中文 #+= 页也印「拼音」，韩文、越南文、藏文、英文和本地模式印「ABC」。假名九键原来没有 #+= 页，沿用它原来符号层的「あいう」。大千注音的 #+= 是共享符号行，这个键回到数字九宫格，印「123」（`SymbolLayerLayout.toggleTitle(more: true)`），与 HarmonyOS 相同。不是 private：测试会固定它。
  static func moreSymbolsReturnTitle(scheme: ChineseInputScheme, chinese: Bool, localMode: Bool,
                                     letterGrid: LetterKeyGrid? = nil) -> String {
    guard chinese && !localMode else { return SymbolLayerLayout.lettersTitle(chinese: false) }
    if scheme == .japaneseNineKey { return "あいう" }
    if scheme.isZhuyin { return "注" }
    if let letterGrid { return letterGrid.shortTitle }
    if scheme == .fourteenKey { return LetterKeyGrid.fourteenKey.shortTitle }
    if scheme == .eighteenKey { return LetterKeyGrid.eighteenKey.shortTitle }
    return SymbolLayerLayout.lettersTitle(chinese: !scheme.writesAsciiPunctuation)
  }

  /// 大千注音的 #+= 页（共享符号行）此刻是否画着：底行的切换键这时回到数字九宫格，不回字母层。
  private var dachenMoreSymbolsShown: Bool {
    typesZhuyin && showsSymbols && showsMoreSymbols
  }

  /// 数字九宫格此刻是否画着。26 键「长空格」也用它：数字九宫格底行（或「空格在右列」时右列）有空格，长按空格语音照常可用。
  /// 只收数字的输入框（`prefersNumericPad`）在数字层统一提供 `4×3` 数字九宫格，不因用户主方案是 26 键/英文而退成符号页。
  private var numberPadShown: Bool {
    Self.drawsNumberPad(
      symbols: showsSymbols,
      moreSymbols: showsMoreSymbols,
      nineKey: (isChineseMode && !isInLocalMode && (inputScheme.isMandarinNineKey || inputScheme.isStroke))
        || KeyboardInputContext.prefersNumericPad(inputContext.keyboardType)
    )
  }

  /// 数字九宫格右列第三格的结束标点：中文和日文写全角的 ！，英文、本地模式和写 ASCII 标点的方案（韩文、越南文、藏文）写 ASCII 的 !，与 #+= 层选中文版还是英文版是同一条规则（`symbolLayerIsChinese`）。拼音九键一族和笔画自己的字母层只在中文下出现，仍是 ！。
  private var nineKeyClosingFace: String {
    symbolLayerIsChinese ? Self.nineKeyClosingMark : "!"
  }

  /// 手机上画的是中文 26 键字母页（全拼、26 键双拼、五笔 26 键、粤拼），「按键布局」的 26 键样式作用于它和它的 #+= 层。与 Android `TouchKeyStyle.Styles.forLayout` 和 HarmonyOS 一样只认中文方案：日文罗马字、韩文、越南文和藏文的 26 键保留标准底行。英文和本地输入模式画标准的英文底行；九键、14 键、18 键、笔画、手写、假名、大千和 iPad 全尺寸键盘有各自的底行。
  private var drawsChineseTwentySixKey: Bool {
    isChineseMode && chineseTwentySixKeyboard
  }

  /// 这块键盘的中文键面是中文 26 键：与 `drawsChineseTwentySixKey` 同一套判断，但不看此刻的中/英，同一块键盘切到英文 26 键时仍为真，与 Android `TouchKeyStyle.Styles.keepsToolbarRow` 和鸿蒙 `chineseTwentySixKeyboard` 相同。
  private var chineseTwentySixKeyboard: Bool {
    keyFaceFormFactor == .phone && !isInLocalMode && !usesLetterGrid
      && !inputScheme.isMandarinNineKey && !inputScheme.isJapanese && !inputScheme.writesAsciiPunctuation
      && !inputScheme.isZhuyin && !inputScheme.isStroke && inputScheme != .handwriting
  }

  /// 26 键选了「长空格」并且正画着中文 26 键（含它的数字九宫格和 #+= 层）：#+= 层的表情或符号入口换成逗号。数字入口与其他样式一样是数字九宫格，它自带空格。
  private var longSpaceActive: Bool {
    activeKeyLayoutStyle.twentySixKey == .longSpace && drawsChineseTwentySixKey
  }

  /// 当前是否激活 Lokey 26 键样式（手机 26 键中文/英文及其 123/#+= 符号层，密码框与纯数字框退回标准样式）。
  private var lokeyStyleActive: Bool {
    activeKeyLayoutStyle.twentySixKey == .lokey && chineseTwentySixKeyboard
  }

  /// 是否套用 Lokey 原版键帽配色、无阴影与零缩放按压质感（原生 / 跟随系统默认皮肤且无自定义设计时生效；用户显式选择彩色或自定义皮肤时保留皮肤色彩）。
  private var usesLokeyKeycapStyle: Bool {
    let skin = activeSkin
    return lokeyStyleActive && skin.design == nil && (skin.isNative || skin.id == GlobalThemeCatalog.systemId)
  }

  /// 当前键盘容器对应的 Lokey 屏幕分档与几何度量表。
  private var currentLokeyProfile: LokeyScreenProfile {
    let width = keyboardFrame.width > 0 ? keyboardFrame.width : (view.bounds.width > 0 ? view.bounds.width : UIScreen.main.bounds.width)
    let screenSize = view.window?.windowScene?.screen.bounds.size ?? UIScreen.main.bounds.size
    return LokeyScreenProfile.resolve(containerWidth: width, screenSize: screenSize, landscape: isLandscape)
  }

  private var currentLokeyMetrics: LokeyGridMetrics {
    let width = keyboardFrame.width > 0 ? keyboardFrame.width : view.bounds.width
    return LokeyGridMetrics.forProfile(currentLokeyProfile, containerWidth: width)
  }

  private static let isRunningInKeyboardExtension: Bool =
    Bundle.main.bundleURL.pathExtension == "appex"

  /// 运行时读取宿主顶部系统带留白（pt，横屏与 iPad 不扣减）：
  /// - 测试注入值优先按 `[0, 17]` 夹紧；
  /// - 真实键盘扩展在 iOS 26/27 竖屏手机上优先采信 `KeyboardTopBand` 对当前宿主 PID 的精确探测结果（`0 pt` 或 `17 pt`，若宿主同时上报非零 `safeAreaInsets.top` 取较大值）；
  /// - 尚未判定该宿主或非扩展进程时，回退到 `LokeyLayoutMetrics.resolvedHostTopPadding`。
  private var measuredHostTopPadding: CGFloat {
    let isLiquidGlassOS = ProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 26
      && SystemKeyboardTokens.drawsLiquidGlassKeyboard
    let phonePortrait = formFactor == .phone && !isLandscape
    if overrideHostTopPaddingForTesting == nil,
       phonePortrait,
       let coordinator = topBandCoordinator,
       coordinator.isPresentationHeightLocked,
       let lockedPadding = coordinator.lockedHostTopPadding {
      return lockedPadding
    }
    if overrideHostTopPaddingForTesting == nil,
       Self.isRunningInKeyboardExtension,
       isLiquidGlassOS,
       phonePortrait,
       let detectedStrip = topBandCoordinator?.resolvedStripHeight {
      let safeAreaClamped = view.safeAreaInsets.top > 0.5
        ? LokeyLayoutMetrics.clampedHostTopPadding(view.safeAreaInsets.top)
        : 0
      return max(detectedStrip, safeAreaClamped)
    }
    return LokeyLayoutMetrics.resolvedHostTopPadding(
      safeAreaTop: view.safeAreaInsets.top,
      isPhonePortrait: phonePortrait,
      isLiquidGlassKeyboard: isLiquidGlassOS,
      isKeyboardExtensionProcess: Self.isRunningInKeyboardExtension,
      overrideForTesting: overrideHostTopPaddingForTesting
    )
  }

  /// 当前候选词块有效最小高度：跟随顶栏压缩夹紧至扣除顶部拼音行与行距预留高度后的候选区可用高度，避免 31pt 候选行下与底边约束冲突。
  private var effectiveCandidateChipMinimumHeight: CGFloat {
    let scaled = Self.candidateChipMinimumSize.height * candidateBarScale
    let nativeTop = (reservesTopPinyinRow && !nineKeyPanelUsesTopBarSpellings)
      ? (currentNativeTopSpellingRowHeight + currentNativeTopSpellingRowGap)
      : 0
    let available = max(0, shownTopRowHeight - nativeTop)
    return available > 0 ? min(scaled, available) : scaled
  }

  /// 当前是否处于 iOS 26/27 紧凑单行顶栏态（启用工具栏图标、单行候选文字与选中胶囊的轻度上移光学居中）。
  private var usesCompactSingleLineTopBar: Bool {
    measuredHostTopPadding > 0 && !separateReadingRow && !reservesTopPinyinRow && glossLineCount == 0
  }

  private var appliedCompactSingleLineTopBar = false
  private var isRenderingCandidateStrip = false

  /// 在 iOS 26/27 顶栏压缩态下同步工具栏图标基准行高（31pt 不缩水）、视觉轻微上移以及候选词块最小高度约束。
  private func syncTopBarCompactChrome() {
    let compactSingleLine = usesCompactSingleLineTopBar
    let baseline: CGFloat = compactSingleLine ? LokeyLayoutMetrics.minimumTopBarFloor : Self.topRowMinimumHeight
    let opticalOffset: CGFloat = compactSingleLine ? LokeyLayoutMetrics.compactTopBarOpticalOffset : 0
    for button in [emojiShortcut, phrasesShortcut, clipboardShortcut, skinShortcut, schemeButton, dismissShortcut] {
      button.contentScaleBaseline = baseline
      button.verticalOpticalOffset = opticalOffset
    }
    moreShortcut.contentScaleBaseline = baseline
    moreShortcut.verticalOpticalOffset = opticalOffset
    let chipMinHeight = effectiveCandidateChipMinimumHeight
    for constraint in candidateChipHeightConstraints where abs(constraint.constant - chipMinHeight) > 0.01 {
      constraint.constant = chipMinHeight
    }
    if appliedCompactSingleLineTopBar != compactSingleLine {
      appliedCompactSingleLineTopBar = compactSingleLine
      candidateButtonStyleRevision &+= 1
      if stripShowsCandidates && !isRenderingCandidateStrip {
        renderCandidateStrip()
      }
    }
  }

  /// 「按键布局」此刻作用的样式：密码框和只收数字的输入框里底行快捷排布（长空格、逗号句号、表情、右侧大回车）退回标准底行（`keepsStandardBottomRows`），
  /// 但「iOS 原生」（26 键 `lokey` / 9 键 `iosNative`）属于键面尺寸预设，不退回标准以免按钮在数字框里突然放大到 52 pt；顶部数字行不受影响。
  private var activeKeyLayoutStyle: TouchKeyLayoutStyle {
    guard Self.keepsStandardBottomRows(keyboardType: inputContext.keyboardType, secure: textDocumentProxy.isSecureTextEntry,
                                       contentType: textDocumentProxy.textContentType ?? nil) else { return keyLayoutStyle }
    // 「符」与「123」互换、数字键盘空格位置、左侧符号栏的两张表和中/英键在空格哪一边是键位习惯，不随输入框退回：标准底行同样有 符 和中/英，数字框里的数字键盘也按用户选的排法和符号表画。
    let twentySix: TouchTwentySixKeyStyle = keyLayoutStyle.twentySixKey == .lokey ? .lokey : .standard
    let nine: TouchNineKeyStyle = keyLayoutStyle.nineKey == .iosNative ? .iosNative : .standard
    return TouchKeyLayoutStyle(twentySixKey: twentySix, nineKey: nine, numberRow: keyLayoutStyle.numberRow,
                               symbolFirst: keyLayoutStyle.symbolFirst, numberPadSpace: keyLayoutStyle.numberPadSpace,
                               nineKeySidebar: keyLayoutStyle.nineKeySidebar, digitSidebar: keyLayoutStyle.digitSidebar,
                               languageKeySide: keyLayoutStyle.languageKeySide)
  }

  /// 输入框是否保留标准底行：安全输入或内容类型标成密码的框，以及数字键盘、小数键盘和电话键盘这些只收数字的框，对应 Android 的 `EditorPolicy.password` 与 `numberInput`。系统通常不在安全输入框和电话键盘里调用第三方键盘，宿主仍然调用时也按这条退回。不是 private：测试会固定它。
  static func keepsStandardBottomRows(keyboardType: UIKeyboardType, secure: Bool?, contentType: UITextContentType?) -> Bool {
    if secure == true { return true }
    if let contentType, contentType == .password || contentType == .newPassword { return true }
    return [.numberPad, .decimalPad, .asciiCapableNumberPad, .phonePad].contains(keyboardType)
  }

  /// 顶部数字行此刻放得下：手机横屏时键盘已经占了大半个屏幕，再加一排会把输入框挤没，所以不画，存着的设置不变，转回竖屏就回来，对应 Android 的 480 dp 窗口高度门槛。iPad 上浮动键盘或窄窗口用手机键盘时照画。
  private var numberRowFits: Bool {
    !(traitCollection.userInterfaceIdiom == .phone && isLandscape)
  }

  /// 借用网格不改变统计布局：拼音九键一族自己的网格记 Nine，从其他键面（含拼音九键切到英文或本地模式时的 26 键）进来的数字九宫格记 Digit。
  private func numberPadKeyID(_ digit: Int) -> String? {
    isChineseMode && inputScheme.isMandarinNineKey && !isInLocalMode
      ? TypingKeyID.nineKey(digit) : TypingKeyID.character(String(digit))
  }

  private func typeSymbolLayerKey(row: Int, column: Int) {
    let chinese = symbolLayerIsChinese
    let rows = SymbolLayerLayout.characterRows(more: showsMoreSymbols, chinese: chinese,
                                               cornerQuotes: currentCornerQuotes, lokey: lokeyStyleActive)
    guard row < rows.count, column < rows[row].count else { return }
    typeSymbolLayerFace(rows[row][column])
  }

  private func typeSymbolLayerFace(_ face: String) {
    switch SymbolLayerLayout.input(for: face, chinese: symbolLayerIsChinese, chinesePunctuation: symbolLayerEngineWritesChinesePunctuation) {
    case .symbol(let key):
      countKeyPress(TypingKeyID.character(key))
      handleSymbol(key)
    case .literal(let text):
      countKeyPress(TypingKeyID.character(text))
      insertSymbolLayerLiteral(text)
    }
  }

  /// Engine 此刻是否把中文层送出的 ASCII 键写成中文标点：中文标点开关与标点锁定共同决定，规则与注音符号面板相同。
  private var symbolLayerEngineWritesChinesePunctuation: Bool {
    Self.writesChinesePunctuation(switchOn: chinesePunctuation,
                                  punctuationLock: session.sharedPreferences?["punctuation_lock"] as? String)
  }

  /// 在 Engine 标点路由上没有对应按键的符号层标点、中文标点关闭时中文层上的标点，或字母键的角标提示：结束组字，按键面原样写出，与 `handleSymbol` 处理 Engine 没有路由的符号时一样。
  private func insertSymbolLayerLiteral(_ text: String) {
    playInputClick()
    guard isChineseMode else {
      insertDirectText(text)
      refreshEnglishSuggestions()
      return
    }
    render(session.finishComposition())
    insertDirectText(text)
  }

  /// 自定义左侧符号栏的一项（`touch_nine_key_sidebar_symbols` / `touch_nine_key_digit_sidebar_symbols`）：先结束组字，组字的处理与点同一层出厂项时相同（字母层按当前首选上屏，与 `handleSymbol` 遇到 Engine 没有路由的符号时一样；数字层与 `insertNumberPadLiteral` 一样原样结束），再把这一项按字面上屏，不做全半角转换。表项正好是一对成对符号（`NineKeySidebar.literalPairClosing`，如 `（）`、`()`）时光标退到两者中间，与 Android `commitLiteralText` 相同。
  private func insertSidebarLiteral(_ text: String, digits: Bool) {
    session.flushPendingCharacters()
    flushDeferredInputSnapshot()
    playInputClick()
    if digits {
      render(session.commitRaw())
    } else if isChineseMode {
      render(session.finishComposition())
    }
    insertOwnText(text)
    if let closing = NineKeySidebar.literalPairClosing(text) {
      textDocumentProxy.adjustTextPosition(byCharacterOffset: -closing.count)
      noteOwnEdit()
    }
    if !isChineseMode { refreshEnglishSuggestions() }
  }

  /// 数字九宫格上的数字、0、小数点、左列出厂项（运算符和半角语境追加的 `@ : ; ( ) ' " $`）和补充行的键。本地模式和越南文、藏文里，Engine 此刻把这个键列为拼写符号时（U 模式的十六进制数字，计算、网址模式的数字与符号，VNI 越南文正在拼的词的声调数字，藏文威利转写正在拼时的 `+ - . /`），与原来的 123 层一样作为字符交给会话，这些输入不能因为换成数字九宫格就被截断。藏文的 `'`（achung，如 `'od`）没有组字时也能开头一个音节，所以不看拼写符号表，总是先交给会话，与原来 123 页经 `handleSymbol` 的藏文分支相同：会话收下就留在组字里，不先上屏组字。双拼的 `/` 同样先按引擎发布的拼写符号处理，支持后置超级简拼并服从辅助码占用。会话不收时，以及其余所有情况（中文各方案的其他数字与符号、日文、韩文、大千注音和英文），按 `insertNumberPadLiteral` 原样结束组字再写出这个键：中文拼写里的 `$ %`、`www` 后的 `.` 在数字九宫格上仍按字面，大千把 1–0 列为拼写符号是因为它的数字行就是注音键，数字九宫格上的数字只是数字。
  private func typeNumberPadText(_ text: String) {
    // 双拼的 `/` 可能是引擎发布的组字入口；普通数字和其他符号仍按数字页原样上屏。
    if isInLocalMode || typesCasedLetters || (isChineseMode && usesShuangpin && text == "/") {
      // 拼写符号看的是会话此刻的组字，先画完此前异步投递的按键，与 `handleSymbol` 一样。
      session.flushPendingCharacters()
      flushDeferredInputSnapshot()
      if typesTibetan && text == "'" {
        let snapshot = session.handleCharacter(text)
        if snapshot.isHandled {
          playInputClick()
          render(snapshot)
          return
        }
      } else if session.engineSpellsWhileComposing(text) {
        let snapshot = session.handleCharacter(text)
        if snapshot.isHandled || snapshot.commitText?.isEmpty == false {
          playInputClick()
          render(snapshot)
          return
        }
      }
    }
    insertNumberPadLiteral(text)
  }

  /// 数字页原样结束组字，与 Android、鸿蒙一致；普通符号页仍沿用选词后插入的路径。
  private func insertNumberPadLiteral(_ text: String) {
    playInputClick()
    let literal = FullWidthInputPolicy.output(text, enabled: fullWidthInput && !typesKorean && !typesCasedLetters)
    render(session.commitRaw(), appendingLiteral: literal)
    if !isChineseMode { refreshEnglishSuggestions() }
  }

  private func toggleMoreSymbols() {
    playInputClick()
    showsMoreSymbols.toggle()
    updateKeyboardLayout()
  }

  private func updateSymbolLayerFaces() {
    let lokey = lokeyStyleActive
    let fontStyleChanged = appliedSymbolLayerLokeyFont != lokey
    appliedSymbolLayerLokeyFont = lokey
    for (key, face) in zip(symbolExtraRowKeys, symbolExtraRowFaces) where fontStyleChanged || key.configuration?.title != face {
      key.configuration?.title = face
      key.accessibilityLabel = "符号 \(face)"
      if fontStyleChanged { key.updateConfiguration() }
    }
    if let extra = symbolLayerExtraPunctuationKey, extra.isHidden == lokey {
      extra.isHidden = !lokey
    }
    let rows = SymbolLayerLayout.characterRows(more: showsMoreSymbols, chinese: symbolLayerIsChinese,
                                               cornerQuotes: currentCornerQuotes, lokey: lokey)
    for (keys, faces) in zip(symbolLayerKeys, rows) {
      for (key, face) in zip(keys, faces) where fontStyleChanged || key.configuration?.title != face {
        key.configuration?.title = face
        key.accessibilityLabel = "符号 \(face)"
        if fontStyleChanged { key.updateConfiguration() }
      }
    }
    let toggleTitle = SymbolLayerLayout.toggleTitle(more: showsMoreSymbols)
    if let toggle = symbolLayerToggle, fontStyleChanged || toggle.configuration?.title != toggleTitle {
      toggle.configuration?.title = toggleTitle
      toggle.accessibilityLabel = SymbolLayerLayout.toggleLabel(more: showsMoreSymbols)
      if fontStyleChanged { toggle.updateConfiguration() }
    }
    updateSymbolLayerLokeyGeometry()
  }

  /// 更新 123 / `#+=` 第三排的侧键宽度与内侧缓冲：Lokey 样式下两侧为 `max(keyW * 1.348, 42)` 并内侧追加 5pt 缓冲；其余样式恢复 `1.4x` 比例。
  private func updateSymbolLayerLokeyGeometry() {
    guard symbolLayerRowViews.count > 2 else { return }
    let thirdRow = symbolLayerRowViews[2]
    let lokey = lokeyStyleActive && !splitKeyboardShown
    let keysWidth = KeyboardOneHandLayout.keysWidth(
      available: effectiveKeyRowWidth, mode: appliedOneHanded ?? .off, formFactor: formFactor)
    if lokey && keysWidth > 0 {
      let edge = LokeyLayoutMetrics.symbolThirdRowLayout(keysWidth: keysWidth, keySpacing: effectiveKeySpacing)
      NSLayoutConstraint.deactivate(symbolLayerStandardEdgeConstraints)
      for constraint in symbolLayerLokeyEdgeConstraints where abs(constraint.constant - edge.sideWidth) > 0.01 {
        constraint.constant = edge.sideWidth
      }
      NSLayoutConstraint.activate(symbolLayerLokeyEdgeConstraints)
      if let toggle = symbolLayerToggle {
        thirdRow.setCustomSpacing(edge.innerGap, after: toggle)
      }
      if let extra = symbolLayerExtraPunctuationKey {
        thirdRow.setCustomSpacing(edge.innerGap, after: extra)
      }
    } else {
      NSLayoutConstraint.deactivate(symbolLayerLokeyEdgeConstraints)
      NSLayoutConstraint.activate(symbolLayerStandardEdgeConstraints)
      if let toggle = symbolLayerToggle {
        thirdRow.setCustomSpacing(UIStackView.spacingUseDefault, after: toggle)
      }
      if let extra = symbolLayerExtraPunctuationKey {
        thirdRow.setCustomSpacing(UIStackView.spacingUseDefault, after: extra)
      }
    }
  }

  private func makeActionRow() -> UIStackView {
    let row = UIStackView()
    row.axis = .horizontal
    row.alignment = .fill
    row.distribution = .fill
    row.spacing = 6

    let layoutToggle = makeKey(title: "123", accessibilityLabel: "切换到数字和符号", function: true) {
      [weak self] in
      guard let self else { return }
      if self.numberPadShown && self.inputContext.keyboardType == .decimalPad {
        self.countKeyPress(TypingKeyID.character("."))
        self.typeNumberPadText(".")
        return
      }
      if self.numberPadShown && self.inputContext.keyboardType == .phonePad {
        self.countKeyPress(TypingKeyID.character("*"))
        self.typeNumberPadText("*")
        return
      }
      self.countKeyPress(TypingKeyID.layer)
      self.toggleLayout()
    }
    if var configuration = layoutToggle.configuration {
      configuration.contentInsets = NSDirectionalEdgeInsets(
        top: 0, leading: 4, bottom: 0, trailing: 4)
      configuration.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { [weak self, weak layoutToggle] attributes in
        var attributes = attributes
        let title = layoutToggle?.configuration?.title
        if self?.numberPadShown == true && self?.inputContext.keyboardType == .decimalPad && title == "." {
          attributes.font = .systemFont(ofSize: 26, weight: .semibold)
          return attributes
        }
        let size: CGFloat
        if self?.lokeyStyleActive == true {
          size = title == SymbolLayerLayout.lettersTitle(chinese: true)
            ? LokeyVisualStyle.pinyinToggleFontSize
            : LokeyVisualStyle.layerToggleFontSize
        } else {
          size = 16
        }
        attributes.font = .systemFont(ofSize: size, weight: .regular)
        return attributes
      }
      layoutToggle.configuration = configuration
    }
    // 键盘调整收窄到最窄（约 240 pt）时这个键只剩 24 pt 左右宽，15 pt 的「123」「ABC」要缩到一半左右才排得下一行；缩到 0.7 为止时被截成「12」。
    layoutToggle.titleLabel?.adjustsFontSizeToFitWidth = true
    layoutToggle.titleLabel?.minimumScaleFactor = Self.narrowFunctionLabelScale
    layoutToggle.titleLabel?.lineBreakMode = .byClipping
    layoutToggle.accessibilityIdentifier = "layoutToggleButton"
    // 长按字母层的 123 直接打开符号面板，不必再经过 #+= 层；符号层里这个键是 ABC，手势不会开始（`gestureRecognizerShouldBegin`）。长按会取消这次触摸，所以不会再切层。
    let symbolsHold = UILongPressGestureRecognizer(target: self, action: #selector(handleLayoutToggleHold(_:)))
    symbolsHold.name = "layoutToggleSymbolsHold"
    symbolsHold.minimumPressDuration = Self.nineKeyHoldDuration
    symbolsHold.cancelsTouchesInView = true
    symbolsHold.delegate = self
    layoutToggle.addGestureRecognizer(symbolsHold)
    layoutToggle.accessibilityCustomActions = [
      UIAccessibilityCustomAction(name: "打开符号面板") { [weak self] _ in
        guard let self, !self.showsSymbols else { return false }
        self.openSymbolPanelFromLayoutToggle()
        return true
      }
    ]
    layoutToggleButton = layoutToggle
    configureLayoutToggleSlide(on: layoutToggle)
    nineKeySymbolsButton = makeKey(title: "符", accessibilityLabel: "符号", function: true) { [weak self] in
      self?.countKeyPress(TypingKeyID.symbol)
      self?.showSymbolPanel()
    }
    nineKeySymbolsButton.configuration?.contentInsets = .zero
    nineKeySymbolsButton.accessibilityIdentifier = "symbolPanelKey"
    row.addArrangedSubview(nineKeySymbolsButton)
    row.addArrangedSubview(layoutToggle)

    let emoji = makeSymbolKey(symbol: "face.smiling", accessibilityLabel: "表情") { [weak self] in
      self?.countKeyPress(TypingKeyID.emoji)
      self?.showEmojiPicker()
    }
    emoji.configuration?.image = Self.layerEmojiIcon
    emoji.configuration?.contentInsets = .zero
    emoji.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    emoji.accessibilityIdentifier = "layerEmojiKey"
    emoji.isHidden = true
    layerEmojiButton = emoji
    row.addArrangedSubview(emoji)
    // 26 键「长空格」时 123 / #+= 层用它代替表情或符号入口（`updateKeyboardLayout`）：轻点输入逗号，上滑、下滑或长按输入句号，与 Android 那两层的逗号键相同。键面和角标随层的中英文更新。
    let layerComma = makeKey(title: ",", accessibilityLabel: "符号 ,") { [weak self] in
      guard let self, let face = layerCommaButton.configuration?.title else { return }
      typeSymbolLayerFace(face)
    }
    layerComma.configuration?.contentInsets = .zero
    layerComma.accessibilityIdentifier = "layerCommaKey"
    layerComma.accessibilityHint = "轻点输入逗号，上滑、下滑或长按输入句号"
    layerComma.isHidden = true
    if let key = layerComma as? KeyboardKeyButton {
      key.cornerHintSwipesEitherWay = true
      key.onCornerHint = { [weak self] hint in self?.typeSymbolLayerFace(hint) }
    }
    layerCommaButton = layerComma
    row.addArrangedSubview(layerComma)

    let globe = makeSymbolKey(symbol: "globe", accessibilityLabel: "选择下一个键盘")
    globe.configuration?.contentInsets = .zero
    globe.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    globe.accessibilityIdentifier = "inputModeSwitchButton"
    globe.addTarget(
      self, action: #selector(handleInputModeButton(_:event:)), for: .allTouchEvents)
    row.addArrangedSubview(globe)

    let delete = makeDeleteKey()
    delete.accessibilityIdentifier = "symbolDeleteKey"
    actionDeleteButton = delete
    row.addArrangedSubview(delete)

    let punctuation = makeKey(title: ",", accessibilityLabel: "常用标点") { [weak self] in
      guard let self else { return }
      // 统计实际按下的标点键；键面和输出仍由当前方案及标点模式决定。
      countKeyPress(TypingKeyID.quickPunctuation)
      if let contextFace = KeyboardContextBottomPolicy.quickPunctuationFace(
        keyboardType: inputContext.keyboardType,
        customQuickPunctuation: usesCustomQuickPunctuation) {
        if hasComposition { render(session.finishComposition()) }
        insertDirectText(contextFace)
        return
      }
      // 手机 26 键底行上这个键是设计稿的 ，：发逗号键，由 Engine 的标点路由选出标点，与符号行一样。日语画的是 、，发的也是 、（经 `KeyboardPunctuationContext` 换成 `\` 键）：Engine 的日语方案走中文标点表，逗号键写出的是 ，，与键面不符。
      handleSymbol(usesCustomQuickPunctuation ? quickPunctuationSymbols[0] : phoneBottomRowShown || nineKeyPunctuationRowShown ? (writesJapaneseComma ? "、" : ",") : quickPunctuationSymbols[0])
    }
    punctuation.configuration?.contentInsets = .zero
    punctuation.accessibilityIdentifier = "quickPunctuationKey"
    punctuation.accessibilityHint = "轻点输入，长按选择常用标点"
    attachCalloutLongPress(to: punctuation, action: #selector(handleQuickPunctuationHold(_:)))
    quickPunctuationButton = punctuation
    quickPunctuationWidth = punctuation.widthAnchor.constraint(equalToConstant: 44)
    symbolKeyFaces.append((punctuation, ",", Self.chineseSymbolFaces[","] ?? ","))
    row.addArrangedSubview(punctuation)

    let space = makeSpaceKey()
    space.accessibilityIdentifier = "spaceKey"
    spaceButton = space
    row.addArrangedSubview(space)
    // 分离式键盘右半的空格：轻点、滑动移动光标和无障碍操作都与左边那个相同，宽度也相同；不分离时隐藏（中缝由 installSplitGaps 插在两者之间）。
    let splitSpace = makeSpaceKey()
    splitSpace.accessibilityIdentifier = "splitSpaceKey"
    splitSpace.isHidden = true
    splitSpaceButton = splitSpace
    row.addArrangedSubview(splitSpace)
    let splitSpaceWidth = splitSpace.widthAnchor.constraint(equalTo: space.widthAnchor)
    splitSpaceWidth.priority = .init(999)
    splitSpaceWidth.isActive = true
    // 14 键和手写等底行的独立句号；26 键字母层只在英文时显示，排在空格左边（`arrangeActionRow`）。
    let period = makeKey(title: "。", accessibilityLabel: "符号 。") { [weak self] in
      self?.countKeyPress(TypingKeyID.character("."))
      self?.handleSymbol(".")
    }
    period.configuration?.contentInsets = .zero
    period.accessibilityIdentifier = "bottomPeriodKey"
    period.isHidden = true
    attachCalloutLongPress(to: period, action: #selector(handlePeriodKeyHold(_:)))
    periodKey = period
    symbolKeyFaces.append((period, ".", Self.chineseSymbolFaces["."] ?? "."))
    row.addArrangedSubview(period)
    let language = makeKey(title: "中/英", accessibilityLabel: "切换中英文", function: true) { [weak self] in
      self?.countKeyPress(TypingKeyID.language)
      self?.toggleInputMode()
    }
    language.configuration?.contentInsets = .zero
    language.configuration?.titleTextAttributesTransformer = Self.functionLabelTransformer
    language.titleLabel?.adjustsFontSizeToFitWidth = true
    language.titleLabel?.minimumScaleFactor = Self.narrowFunctionLabelScale
    language.titleLabel?.lineBreakMode = .byClipping
    language.accessibilityIdentifier = "bottomLanguageKey"
    language.isHidden = false
    bottomLanguageButton = language
    bottomLanguageWidth = language.widthAnchor.constraint(equalToConstant: 34)
    fullSymbolsWidth = nineKeySymbolsButton.widthAnchor.constraint(equalToConstant: 34)
    row.addArrangedSubview(language)

    // 手写的「重写」和 ⌫：书写区铺满整行后从它两侧的列搬到底行，排在 中 和回车之间；⌫ 有笔迹时撤回一笔，没有时删除光标前的字符（`handleBackspace`）。其他底行隐藏。
    let rewrite = makeKey(title: "重写", accessibilityLabel: "清空手写", function: true) { [weak self] in
      self?.handwritingView?.clear()
    }
    rewrite.configuration?.contentInsets = .zero
    rewrite.configuration?.titleTextAttributesTransformer = Self.functionLabelTransformer
    rewrite.titleLabel?.adjustsFontSizeToFitWidth = true
    rewrite.titleLabel?.minimumScaleFactor = 0.7
    rewrite.accessibilityIdentifier = "handwritingRewrite"
    rewrite.isHidden = true
    handwritingRewriteButton = rewrite
    row.addArrangedSubview(rewrite)
    let handwritingDelete = makeDeleteKey()
    handwritingDelete.accessibilityIdentifier = "handwritingDelete"
    handwritingDelete.isHidden = true
    handwritingDeleteButton = handwritingDelete
    row.addArrangedSubview(handwritingDelete)
    // 原来书写区左侧的 ？ ！ 由 ， 和 。 的长按输入，角标与 26 键字母的符号角标画法相同。
    handwritingCommaHint = attachCornerHintLabel(to: punctuation)
    handwritingCommaHint.accessibilityIdentifier = "handwritingCommaHint"
    handwritingCommaHint.text = Self.chineseSymbolFaces["?"]
    handwritingPeriodHint = attachCornerHintLabel(to: period)
    handwritingPeriodHint.accessibilityIdentifier = "handwritingPeriodHint"
    handwritingPeriodHint.text = Self.chineseSymbolFaces["!"]

    // 九键网格数字层底行的 0：网格放 1-9，这个键补上 0。拼音网格和笔画键上它的位置让给最左边的 符。
    let zero = makeKey(title: "0", accessibilityLabel: "数字 0") { [weak self] in
      guard let self else { return }
      countKeyPress(numberPadKeyID(0))
      if inputScheme == .nineKeyShuangpin && !showsSymbols { handleCharacter("0") }
      else { typeNumberPadText("0") }
    }
    zero.configuration?.contentInsets = .zero
    zero.configuration?.titleTextAttributesTransformer = Self.functionLabelTransformer
    zero.accessibilityIdentifier = "nineKeyZero"
    zero.isHidden = true
    // 数字层改排原生底排后，小数点的 `.` 挂在 0 的长按上（`handleDigitPadZeroHold`）；九键双拼字母层的 0 不受影响。
    let zeroHold = UILongPressGestureRecognizer(target: self, action: #selector(handleDigitPadZeroHold(_:)))
    zeroHold.minimumPressDuration = Self.nineKeyHoldDuration
    zeroHold.name = "digitPadZeroHold"
    zero.addGestureRecognizer(zeroHold)
    nineKeyZeroButton = zero
    row.addArrangedSubview(zero)

    let enter = makeKey(title: "换行", accessibilityLabel: "换行", function: true) { [weak self] in
      self?.countKeyPress(TypingKeyID.enter)
      self?.handleReturn()
    }
    enter.accessibilityIdentifier = "returnKey"
    (enter as? KeyboardKeyButton)?.pressSoundClass = .enter
    enter.titleLabel?.adjustsFontSizeToFitWidth = true
    enter.titleLabel?.minimumScaleFactor = 0.65
    enterButton = enter
    row.addArrangedSubview(enter)

    // iPad 的 26 键底行：空格键之后是第二个 123 和收起键盘的 ⌄，占据原本回车的位置；回车移到第二排字母。
    let tabletLayer = makeKey(title: "123", accessibilityLabel: "切换到数字和符号", function: true) { [weak self] in
      self?.countKeyPress(TypingKeyID.layer)
      self?.toggleLayout()
    }
    tabletLayer.configuration?.contentInsets = NSDirectionalEdgeInsets(top: 0, leading: 4, bottom: 0, trailing: 4)
    tabletLayer.configuration?.titleTextAttributesTransformer = Self.functionLabelTransformer
    tabletLayer.titleLabel?.adjustsFontSizeToFitWidth = true
    tabletLayer.titleLabel?.minimumScaleFactor = Self.narrowFunctionLabelScale
    tabletLayer.titleLabel?.lineBreakMode = .byClipping
    tabletLayer.accessibilityIdentifier = "tabletLayerKey"
    tabletLayer.isHidden = true
    tabletLayerButton = tabletLayer
    configureLayoutToggleSlide(on: tabletLayer)
    row.addArrangedSubview(tabletLayer)
    let dismiss = makeKey(title: TabletLetterLayout.dismissFace, accessibilityLabel: "收起键盘", function: true) { [weak self] in
      self?.dismissKeyboard()
    }
    dismiss.configuration?.contentInsets = .zero
    dismiss.configuration?.titleTextAttributesTransformer = Self.functionLabelTransformer
    dismiss.accessibilityIdentifier = "dismissKeyboardKey"
    dismiss.isHidden = true
    dismissKeyButton = dismiss
    row.addArrangedSubview(dismiss)
    // 九键「右侧大回车」在回车的位置留空，右列伸下来的回车（`tallReturnKey`）盖在这里。
    tallReturnSlot.accessibilityIdentifier = "tallReturnSlot"
    tallReturnSlot.isUserInteractionEnabled = false
    tallReturnSlot.isHidden = true
    row.addArrangedSubview(tallReturnSlot)

    standardActionWidths = [
      layoutToggle.widthAnchor.constraint(equalToConstant: 48.4),
      space.widthAnchor.constraint(greaterThanOrEqualToConstant: 44),
      enter.widthAnchor.constraint(equalToConstant: 59.4),
    ]
    symbolDeleteWidth = delete.widthAnchor.constraint(equalToConstant: 44)
    // 每个权重都以空格键为基准，它是这一行里唯一总会显示的键。时有时无的键（地球键、， 和 。、大千符号层上的 ⌫、123 / #+= 层上的表情或符号键）略低于 required，隐藏时 stack view 的零宽约束胜出。
    func weight(_ key: UIView, _ value: CGFloat, space spaceWeight: CGFloat, optional: Bool = false) -> NSLayoutConstraint {
      let constraint = key.widthAnchor.constraint(equalTo: space.widthAnchor, multiplier: value / spaceWeight)
      if optional { constraint.priority = .init(999) }
      return constraint
    }
    // 字母层保留大空格；九键双拼的 0 仍占一个功能键的宽度。
    nineKeyActionWidths = [
      weight(nineKeySymbolsButton, 1.05, space: Self.nineKeySpaceWeight, optional: true),
      weight(layoutToggle, 1.25, space: Self.nineKeySpaceWeight),
      weight(language, 1.05, space: Self.nineKeySpaceWeight),
      weight(globe, 1, space: Self.nineKeySpaceWeight, optional: true),
      weight(zero, 1.05, space: Self.nineKeySpaceWeight, optional: true),
      weight(enter, 1.6, space: Self.nineKeySpaceWeight),
    ]
    // 数字层改排原生底排（`TouchBottomRowLayout.numberPadNative`）后，宽度统一由样式表约束相对 0 求解，
    // 这里不再为数字页单独建宽度组。
    layerActionWidths = [
      weight(layoutToggle, SymbolLayerLayout.lettersWeight, space: SymbolLayerLayout.spaceWeight),
      weight(emoji, SymbolLayerLayout.panelWeight, space: SymbolLayerLayout.spaceWeight, optional: true),
      weight(nineKeySymbolsButton, SymbolLayerLayout.panelWeight, space: SymbolLayerLayout.spaceWeight, optional: true),
      weight(layerComma, SymbolLayerLayout.panelWeight, space: SymbolLayerLayout.spaceWeight, optional: true),
      weight(globe, SymbolLayerLayout.globeWeight, space: SymbolLayerLayout.spaceWeight, optional: true),
      weight(enter, SymbolLayerLayout.returnWeight, space: SymbolLayerLayout.spaceWeight),
    ]
    let phoneSpace = Self.phoneSpaceWeight
    phoneActionWidths = [
      weight(nineKeySymbolsButton, TouchBottomRowLayout.symbolsWeight, space: phoneSpace, optional: true),
      weight(layoutToggle, TouchBottomRowLayout.layerWeight, space: phoneSpace),
      weight(language, TouchBottomRowLayout.languageWeight, space: phoneSpace),
      weight(globe, TouchBottomRowLayout.globeWeight, space: phoneSpace, optional: true),
      weight(delete, 1, space: phoneSpace, optional: true),
      weight(punctuation, TouchBottomRowLayout.punctuationWeight, space: phoneSpace, optional: true),
      weight(period, TouchBottomRowLayout.punctuationWeight, space: phoneSpace, optional: true),
      weight(enter, TouchBottomRowLayout.returnWeight, space: phoneSpace),
    ]
    let tabletSpace = TabletLetterLayout.spaceWeight
    tabletActionWidths = [
      weight(layoutToggle, TabletLetterLayout.layerWeight, space: tabletSpace),
      weight(language, TabletLetterLayout.languageWeight, space: tabletSpace),
      weight(globe, TabletLetterLayout.globeWeight, space: tabletSpace, optional: true),
      weight(tabletLayer, TabletLetterLayout.layerWeight, space: tabletSpace),
      weight(dismiss, TabletLetterLayout.dismissWeight, space: tabletSpace),
    ]
    // 隐藏语言键时把它的份额交给空格，避免仅隐藏视图后其他功能键也一起变宽。
    func expandedWidths(spaceWeight: CGFloat, entries: [(UIView, CGFloat, Bool)]) -> [NSLayoutConstraint] {
      entries.map { key, value, optional in weight(key, value, space: spaceWeight, optional: optional) }
    }
    phoneExpandedSpaceWidths = expandedWidths(spaceWeight: phoneSpace + TouchBottomRowLayout.languageWeight, entries: [
      (nineKeySymbolsButton, TouchBottomRowLayout.symbolsWeight, true),
      (layoutToggle, TouchBottomRowLayout.layerWeight, false),
      (globe, TouchBottomRowLayout.globeWeight, true),
      (delete, 1, true),
      (punctuation, TouchBottomRowLayout.punctuationWeight, true),
      (period, TouchBottomRowLayout.punctuationWeight, true),
      (enter, TouchBottomRowLayout.returnWeight, false),
    ])
    let englishSpace = Self.englishPhoneSpaceWeight
    let englishEntries: [(UIView, CGFloat, Bool)] = [
      (nineKeySymbolsButton, TouchBottomRowLayout.symbolsWeight, true),
      (layoutToggle, TouchBottomRowLayout.layerWeight, false),
      (globe, TouchBottomRowLayout.globeWeight, true),
      (punctuation, TouchBottomRowLayout.punctuationWeight, true),
      (period, TouchBottomRowLayout.punctuationWeight, true),
      (enter, TouchBottomRowLayout.returnWeight, false),
    ]
    phoneEnglishActionWidths = expandedWidths(spaceWeight: englishSpace, entries: englishEntries)
      + [weight(language, TouchBottomRowLayout.languageWeight, space: englishSpace)]
    phoneEnglishExpandedSpaceWidths = expandedWidths(
      spaceWeight: englishSpace + TouchBottomRowLayout.languageWeight, entries: englishEntries)
    let handwritingSpace = Self.handwritingSpaceWeight
    let handwritingEntries: [(UIView, CGFloat, Bool)] = [
      (layoutToggle, Self.handwritingLayerWeight, false), (globe, 1, true),
      (punctuation, Self.handwritingPunctuationWeight, true), (period, Self.handwritingPunctuationWeight, true),
      (rewrite, Self.handwritingRewriteWeight, true), (handwritingDelete, Self.handwritingDeleteWeight, true),
      (enter, Self.handwritingReturnWeight, false),
    ]
    handwritingActionWidths = expandedWidths(spaceWeight: handwritingSpace, entries: handwritingEntries)
      + [weight(language, Self.handwritingLanguageWeight, space: handwritingSpace)]
    handwritingExpandedSpaceWidths = expandedWidths(
      spaceWeight: handwritingSpace + Self.handwritingLanguageWeight, entries: handwritingEntries)
    nineKeyExpandedSpaceWidths = expandedWidths(spaceWeight: Self.nineKeySpaceWeight + 1.05, entries: [
      (nineKeySymbolsButton, 1.05, true), (layoutToggle, 1.25, false), (globe, 1, true), (zero, 1.05, true), (enter, 1.6, false),
    ])
    let tabletEntries: [(UIView, CGFloat, Bool)] = [
      (layoutToggle, TabletLetterLayout.layerWeight, false),
      (globe, TabletLetterLayout.globeWeight, true),
      (tabletLayer, TabletLetterLayout.layerWeight, false),
      (dismiss, TabletLetterLayout.dismissWeight, false),
    ]
    tabletExpandedSpaceWidths = expandedWidths(
      spaceWeight: tabletSpace + TabletLetterLayout.languageWeight, entries: tabletEntries)
    tabletSplitExpandedSpaceWidths = expandedWidths(
      spaceWeight: tabletSpace + TabletLetterLayout.languageWeight / 2, entries: tabletEntries)
    actionGlobeButton = globe
    return row
  }

  /// 手机 26 键底行上空格键的弹性权重（同步 `TouchBottomRowLayout.spaceWeight`）；其他键的权重都相对它来算。
  static let phoneSpaceWeight: CGFloat = TouchBottomRowLayout.spaceWeight
  /// 英文 26 键底行在空格左边多放一个句点，从空格里让出 `TouchBottomRowLayout.punctuationWeight`，使 123、符、逗号、中/英、回车保持中文 26 键宽度。
  static let englishPhoneSpaceWeight: CGFloat = phoneSpaceWeight - TouchBottomRowLayout.punctuationWeight
  /// 手写底行 123 |（地球键 1）| ， | 空格 | 。 | 中 | 重写 | ⌫ | 回车 的弹性权重，三个移动端相同（Android `KeyboardActionRow.HANDWRITING_*_WEIGHT`、HarmonyOS `HANDWRITING_*_SHARE`，`scripts/test-mobile-handwriting-pad-parity.py` 比对）。空格从 4 让到 2.4、回车从 1.9 让到 1.6（与九键底行的回车相同），腾出「重写」和 ⌫ 的位置：320pt 宽时 ， 。 约 25pt，与 26 键字母键相当，空格仍放得下麦克风和「手写」。
  static let handwritingLayerWeight: CGFloat = 1.25
  static let handwritingPunctuationWeight: CGFloat = 1
  static let handwritingSpaceWeight: CGFloat = 2.4
  static let handwritingLanguageWeight: CGFloat = 1.05
  static let handwritingRewriteWeight: CGFloat = 1.25
  static let handwritingDeleteWeight: CGFloat = 1.25
  static let handwritingReturnWeight: CGFloat = 1.6
  /// 九键字母层空格键及需要底行地球键时数字层 0 键的弹性权重。
  static let nineKeySpaceWeight: CGFloat = 4.2
  /// 123 层表情键上的系统 SF Symbols 图标（对齐 KeyboardKit）。
  private static let layerEmojiIconSide: CGFloat = 22
  private static let layerEmojiIcon: UIImage =
    UIImage(systemName: "face.smiling", withConfiguration: UIImage.SymbolConfiguration(pointSize: 19, weight: .regular))
    ?? KeyboardIcon.emoji.image(pointSize: layerEmojiIconSide)

  /// 按键没有自己设定时的键面字体：title3 文字样式，皮肤要求时用等宽字体。
  private static let keyLabelTransformer = UIConfigurationTextAttributesTransformer { attributes in
    var attributes = attributes
    attributes.font = KeyboardTheme.current.usesMonospacedFont
      ? .monospacedSystemFont(ofSize: UIFont.preferredFont(forTextStyle: .title3).pointSize, weight: .medium)
      : .preferredFont(forTextStyle: .title3)
    return attributes
  }

  /// 123 和 中 / 英：15pt medium，与字母一样固定字号。
  /// 底行功能键（123 / ABC、中/英、空格）键面最多缩到的比例。平时排得下不缩；键盘调整把整块键盘收窄到约 240 pt 时，这些键窄到原来的六成，缩到 0.7 仍会截掉末尾。
  static let narrowFunctionLabelScale: CGFloat = 0.5

  private static let functionLabelTransformer = UIConfigurationTextAttributesTransformer { attributes in
    var attributes = attributes
    attributes.font = .systemFont(ofSize: 16, weight: .regular)
    return attributes
  }

  /// 底部那一排的空格键：轻点输入空格或选词，左右滑动移动光标（`handleSpacePan`）。分离式键盘的两个空格都由这里做出来。
  private func makeSpaceKey() -> UIButton {
    let space = makeKey(title: "", accessibilityLabel: "空格") { [weak self] in
      self?.countKeyPress(TypingKeyID.space)
      self?.handleSpace()
    }
    (space as? KeyboardKeyButton)?.pressSoundClass = .space
    space.accessibilityHint = Self.spaceAccessibilityHint(voice: spaceVoiceEnabled)
    space.accessibilityCustomActions = spaceAccessibilityActions()
    let pan = UIPanGestureRecognizer(target: self, action: #selector(handleSpacePan(_:)))
    pan.name = "spaceCursorPan"
    pan.maximumNumberOfTouches = 1
    pan.cancelsTouchesInView = true
    pan.delegate = self
    space.addGestureRecognizer(pan)
    // 对应 Android 的 `SpaceGesturePolicy`：按住不动 450 ms 打开语音，先拖动超过 10pt 则改为移动光标。哪个先识别出来就算哪个，UIKit 只让其中一个识别成功；长按会取消这次触摸，所以不会输入空格。
    let hold = UILongPressGestureRecognizer(target: self, action: #selector(handleSpaceVoiceHold(_:)))
    hold.name = "spaceVoiceHold"
    hold.minimumPressDuration = Self.spaceVoiceHoldDuration
    hold.allowableMovement = Self.spaceVoiceHoldMovement
    hold.cancelsTouchesInView = true
    hold.delegate = self
    space.addGestureRecognizer(hold)
    return space
  }

  /// 对应 Android 的 `SpaceGesturePolicy.LONG_PRESS_MS` 和 `DRAG_THRESHOLD_DP`。
  static let spaceVoiceHoldDuration: TimeInterval = 0.45
  static let spaceVoiceHoldMovement: CGFloat = 10

  /// 按住空格是否打开语音，见 `armsSpaceVoice`。
  private var spaceVoiceArmed: Bool {
    Self.armsSpaceVoice(enabled: spaceVoiceEnabled, fullAccess: hasFullAccess,
                        handwritingInk: hasHandwritingInk,
                        composing: hasComposition, localMode: isInLocalMode)
  }

  /// 语音结果此刻能不能插入，同 Android 的 `voiceInsertionReady`：组字中或本地输入模式里不能。
  private var voiceInsertionReady: Bool {
    !hasComposition && !isInLocalMode
  }

  /// 按住空格是否打开语音：「长按空格语音输入」开着（Android 的 `platform.android.space_voice`），并且语音真能打开时才武装。没有完全访问权限时语音面板打不开，手写板上有笔迹时空格要上屏第一个识别结果，组字中或本地输入模式里与 Android 的 `voiceInsertionReady` 一样不武装；这些情况下这次按压保持普通空格和拖动移光标，慢一点的空格不会被吞掉。`localMode` 放在最后按需求值，`isInLocalMode` 要走一次完整的 C ABI 往返。
  static func armsSpaceVoice(enabled: Bool, fullAccess: Bool, handwritingInk: Bool, composing: Bool,
                             localMode: @autoclosure () -> Bool) -> Bool {
    enabled && fullAccess && !handwritingInk && !composing && !localMode()
  }

  /// 空格键的 VoiceOver 操作。关掉长按空格语音后不再提供「语音输入」；提供时它是用户明确的请求，所以不看完全访问权限，没有权限时由语音入口说明原因。
  private func spaceAccessibilityActions() -> [UIAccessibilityCustomAction] {
    var actions = [
      UIAccessibilityCustomAction(name: "光标左移") { [weak self] _ in self?.moveCursor(by: -1); return self != nil },
      UIAccessibilityCustomAction(name: "光标右移") { [weak self] _ in self?.moveCursor(by: 1); return self != nil },
    ]
    if spaceVoiceEnabled {
      actions.append(UIAccessibilityCustomAction(name: "语音输入") { [weak self] _ in
        guard let self, voiceInsertionReady else { return false }
        startVoiceFromSpace(held: false)
        return true
      })
    }
    return actions
  }

  /// 底部那一排的两个空格键；第二个只在分离式键盘里显示，标题随第一个一起更新。
  private var spaceKeys: [UIButton] {
    [spaceButton, splitSpaceButton].compactMap { $0 }
  }

  private func makeDeleteKey(
    symbolConfig: UIImage.SymbolConfiguration = KeyboardViewController.functionSymbolConfig,
    icon: UIImage = KeyboardViewController.backspaceIcon
  ) -> UIButton {
    let delete = makeIconKey(icon, accessibilityLabel: "删除", symbolConfig: symbolConfig)
    // 按下就响退格声（`keyPressFeedback`），松手删一个字时不再响；按住连删时每删一下仍各响一下（`repeatBackspace`）。
    (delete as? KeyboardKeyButton)?.pressSoundClass = .backspace
    delete.addTarget(self, action: #selector(beginBackspacePress), for: .touchDown)
    delete.addTarget(self, action: #selector(finishBackspacePress), for: .touchUpInside)
    delete.addTarget(
      self,
      action: #selector(cancelBackspacePress),
      for: [.touchUpOutside, .touchCancel, .touchDragExit])
    let swipeDelete = UIPanGestureRecognizer(target: self, action: #selector(handleBackspaceSwipePan(_:)))
    swipeDelete.name = "backspaceSwipeDelete"
    swipeDelete.maximumNumberOfTouches = 1
    swipeDelete.cancelsTouchesInView = true
    swipeDelete.delegate = self
    delete.addGestureRecognizer(swipeDelete)
    return delete
  }

  private func makeRow() -> UIStackView {
    let row = UIStackView()
    row.axis = .horizontal
    row.alignment = .fill
    row.distribution = .fillEqually
    row.spacing = 6
    return row
  }

  private func flushDeferredInputSnapshot() {
    guard let snapshot = deferredInputSnapshot else {
      deferredInputRenderScheduled = false
      return
    }
    deferredInputSnapshot = nil
    deferredInputRenderScheduled = false
    render(snapshot)
  }

  /// 投递之后换了方案（九键、全拼、双拼之间切换）、切到英文、换了输入框或经过焦点边界时，旧结果不再画出。
  private func deliverAsynchronousSnapshot(_ snapshot: MetasequoiaInputSnapshot, epoch: UInt64,
                                           scheme: ChineseInputScheme, document: UUID?) {
    guard inputDeliveryEpoch == epoch, isChineseMode, inputScheme == scheme,
          KeyboardHostContext.documentIdentifier(for: textDocumentProxy) == document else { return }
    if snapshot.commitText != nil {
      flushDeferredInputSnapshot()
      render(snapshot)
      return
    }
    deferredInputSnapshot = snapshot
    guard !deferredInputRenderScheduled else { return }
    deferredInputRenderScheduled = true
    DispatchQueue.main.async { [weak self] in
      guard let self else { return }
      self.flushDeferredInputSnapshot()
    }
  }

  /// 这一键能否异步交给会话线程：普通全拼九键的数字 2–9，26 键全拼的小写字母，26 键双拼的小写字母和 `;`。调用方已排除本地模式、韩语、越南语、藏文和辅助码大写；五笔、粤拼、日语等其他 26 键方案仍走同步入口。
  private func typesAsynchronously(_ character: String) -> Bool {
    guard character.utf8.count == 1, let byte = character.utf8.first else { return false }
    let letter = (97...122).contains(byte)
    switch inputScheme {
    case .nineKey: return (50...57).contains(byte)
    case .quanpin: return !usesLetterGrid && letter
    default: return typesShuangpinLetters && (letter || byte == 59)
    }
  }

  /// `touchDown` 是这一键按下时手指在键区里的位置（`KeyboardKeyButton.touchDownLocation`），只有 26 键的字母键和 `;` 的真实触摸才有；它只用于 26 键双拼/全拼的纠错计价（`TouchPointPolicy.sendsTouch`）及脱敏触点偏心学习，其余情况照常输入这个字符。
  private func handleCharacter(_ character: String, touchDown: CGPoint? = nil, isRealTouch: Bool = false) {
    if !glideActive, character.count == 1, let first = character.first,
       first.isASCII && (first.isLetter || (inputScheme == .nineKey && ("2"..."9").contains(character))) {
      lastLetterTapTime = ProcessInfo.processInfo.systemUptime
    }
    glideUndoTracker.clearAll()
    lastEnglishGlideWord = nil
    nineKeyLastGlideUndo = nil
    englishTypingAssist.clearAll()
    lastChosenNineKeySpelling = nil
    clearNineKeyQuickSymbols(refreshStrip: false)
    playInputClick()
    if isChineseMode {
      synchronizeInputSchemePreference()
      // A host setting can change while this view is open. Do not start an alphabetic composition
      // from a stale 26-key tap after switching to nine keys; local utilities still need letters.
      let gridDigits = inputScheme == .nineKeyShuangpin ? "0"..."9" : "2"..."9"
      if inputScheme.isMandarinNineKey && !isInLocalMode
        && !gridDigits.contains(character) && character != "'" {
        return
      }
      // 14 键和 18 键同理：它们的键经 `gridKey` 送组码，这里只收分词键的 `'`；切到字母网格之前按下的 26 键字母不再开始一段 26 键组字。
      if typesLetterGrid && character != "'" { return }
      // Korean sends the letter under the jamo on the key, in upper case for a tense consonant or an extra vowel, which is how the Engine tells ㄲ from ㄱ. The finished syllable, if this key started a new one, arrives as the snapshot's commit.
      if typesKorean, let key = DubeolsikKeyLayout.keyInput(for: character, shifted: letterCaseState != .lowercase) {
        render(session.handleCharacter(key, shifted: key != character))
        consumeOneShotShiftAfterCharacter()
        return
      }
      // 越南语和藏文按 Shift 或大写锁定给出的大小写取字母，与英文一样：越南语的 Engine 在声调和元音符号里保留这个大小写，藏文威利转写的大写字母本身就是另一个字母（如 `T` 是 ཊ、`A` 是长元音）。
      if typesCasedLetters, let letter = character.first, letter.isLetter {
        let shifted = letterCaseState != .lowercase
        render(session.handleCharacter(shifted ? character.uppercased() : character, shifted: shifted))
        consumeOneShotShiftAfterCharacter()
        return
      }
      // 中文 26 键等开启 ⇧ / 大写锁定时直接作为真实大写字母上屏（不切换到英文键盘）；若正在组字则先上屏当前首选结束组字。
      if letterCaseState != .lowercase, let first = character.first, first.isLetter {
        session.flushPendingCharacters()
        flushDeferredInputSnapshot()
        clearSmartPunctuationArming()
        if hasComposition || !visiblePreedit.isEmpty || isInLocalMode {
          render(session.finishComposition())
        }
        insertDirectText(character.uppercased())
        consumeOneShotShiftAfterCharacter()
        return
      }
      // 26 键双拼与 26 键全拼的字母（双拼含 `;`）带上按下点，引擎按落点给按错邻键的纠错计价。拿不到几何时退回不带落点，与 `sendActions` 和读屏的激活一样。几何要变时 `registeredKeyGeometryID` 先同步注册，排在此前已投递的按键之后、这一键之前。
      var touch: MetasequoiaInputSessionBridge.TouchPoint?
      if let touchDown {
        let adjustedTouchDown = recordAndCompensateTouchOffset(
          character: character, touchDown: touchDown, isRealTouch: isRealTouch)
        if let scalar = character.unicodeScalars.first, scalar.value >= 97, scalar.value <= 122 {
          dynamicHitboxRevertTracker.noteTypedKey(Int(scalar.value - 97), now: ProcessInfo.processInfo.systemUptime)
        }
        if TouchPointPolicy.sendsTouch(character: character, shuangpinLetters: typesShuangpinLetters,
                                       quanpinLetters: typesQuanpinLetters,
                                       nineKeyDigits: inputScheme == .nineKey && isChineseMode && !showsSymbols && !isInLocalMode,
                                       hasTouchDown: true,
                                       voiceOver: isVoiceOverRunning()),
           let geometryID = registeredKeyGeometryID() {
          touch = .init(geometryID: geometryID, x: Float(adjustedTouchDown.x), y: Float(adjustedTouchDown.y))
        }
      }
      // 普通全拼九键数字、26 键全拼和 26 键双拼的字母交给会话线程查询，主线程只投递（#10031）；结果按投递顺序回到主线程，空格、删除、Shift、符号和焦点边界先排空此前的按键。
      if asynchronousInputEnabled, !isInLocalMode, typesAsynchronously(character) {
        let document = KeyboardHostContext.documentIdentifier(for: textDocumentProxy)
        asynchronousInputDocument = document
        let epoch = inputDeliveryEpoch
        let scheme = inputScheme
        if session.enqueueCharacter(character, touch: touch, completion: { [weak self] snapshot in
          self?.deliverAsynchronousSnapshot(snapshot, epoch: epoch, scheme: scheme, document: document)
        }) {
          if touch != nil { touchCharacterCount += 1 }
          return
        }
      }
      if let touch {
        touchCharacterCount += 1
        render(session.handleTouchCharacter(character, geometryID: touch.geometryID, x: touch.x, y: touch.y))
        return
      }
      render(session.handleCharacter(character))
    } else {
      englishTypingAssist.clearAutocorrectUndo()
      var normalizedTouch: (Float, Float)? = nil
      if let touchDown {
        let adjusted = recordAndCompensateTouchOffset(character: character, touchDown: touchDown, isRealTouch: isRealTouch)
        normalizedTouch = normalizedEnglishKeyTouchOffset(character: character, touchDown: adjusted)
      }
      if let scalar = character.lowercased().unicodeScalars.first, scalar.value >= 97, scalar.value <= 122 {
        dynamicHitboxRevertTracker.noteTypedKey(Int(scalar.value - 97), now: ProcessInfo.processInfo.systemUptime)
      }
      let output = letterCaseState == .lowercase ? character : character.uppercased()
      englishTouchBuffer.append(character: output, normalizedOffset: normalizedTouch)
      insertDirectText(output)
      refreshEnglishSuggestions()
      consumeOneShotShiftAfterCharacter()
    }
  }

  /// A Dachen key: its ASCII key goes to the Zhuyin editor, which types the symbol, marks the tone or, for Space after a toned syllable, opens the list. With the list open a digit 1-9 would pick a row instead, so the list is closed first and the key types what its face shows; rows are picked on the strip. A key the editor leaves unclaimed (a tone key with nothing composing) is the host's to type, so its ASCII key is inserted after whatever the editor committed, as on a hardware keyboard and on Android.
  private func handleZhuyinKey(_ key: String) {
    playInputClick()
    guard isChineseMode else { return }
    synchronizeInputSchemePreference()
    guard typesZhuyin else { return }
    if zhuyinListOpen && ZhuyinKeyLayout.selectsWhileListOpen(key) { render(session.cancel()) }
    let snapshot = session.handleCharacter(key)
    render(snapshot)
    if !snapshot.isHandled { insertDirectText(key) }
  }

  /// A stroke key: its letter goes to the Stroke editor, which appends the stroke and looks the characters up. The wildcard only extends a composition (the Engine leaves an idle `x` unhandled, and the keypad greys it out then), so with nothing composing it does nothing rather than type a letter. Every stroke key the Engine takes is handled, so an unhandled answer is never typed into the document as a letter either.
  private func handleStrokeKey(_ key: String) {
    playInputClick()
    guard isChineseMode else { return }
    synchronizeInputSchemePreference()
    guard typesStroke, StrokeKeyLayout.accepts(key, composing: hasComposition) else { return }
    render(session.handleCharacter(key))
  }

  /// 从宿主读取当前词，跟随光标和外部编辑；非空选区不参与纠错，避免退格删掉用户选中的内容。
  private var englishWordBeforeCursor: String {
    guard englishCorrectionsEnabled, textDocumentProxy.selectedText?.isEmpty != false else { return "" }
    let before = textDocumentProxy.documentContextBeforeInput ?? ""
    return EnglishSuggestionPolicy.currentWord(before: before)
  }

  private func refreshEnglishSuggestions() {
    let beforeCursor = textDocumentProxy.documentContextBeforeInput ?? ""
    let prefix = englishWordBeforeCursor
    let contextWords = EnglishSuggestionPolicy.precedingWords(before: beforeCursor)
    if prefix != englishCorrectionRejectedPrefix {
      englishCorrectionRejectedPrefix = ""
      englishCorrectionRejectedDocument = nil
    }
    let document = KeyboardHostContext.documentIdentifier(for: textDocumentProxy)
    guard !prefix.isEmpty else {
      englishTouchBuffer.clear()
      englishSuggestionCorrected = false
      if englishCorrectionsEnabled,
         !isCredentialField,
         EnglishSuggestionPolicy.isAtNextWordBoundary(before: beforeCursor),
         let prevWord = contextWords.prev {
        englishSuggestionStripGeneration &+= 1
        let generation = englishSuggestionStripGeneration
        session.englishNextWords(prevWord: prevWord, prev2Word: contextWords.prev2, limit: 5) { [weak self] items in
          guard let self, generation == englishSuggestionStripGeneration,
                document == KeyboardHostContext.documentIdentifier(for: textDocumentProxy),
                englishWordBeforeCursor.isEmpty else { return }
          updateCandidateStrip(preedit: "", candidates: items, prediction: true)
          if visibleEmailSuffixes.isEmpty && !items.isEmpty {
            englishSuggestionIsNextWord = true
            englishSuggestionDocument = document
          }
        }
      } else {
        updateCandidateStrip(preedit: "", candidates: [])
      }
      return
    }
    // 新词先显示自己的原文，避免异步查询期间留下上一词的可点纠错或旧邮箱后缀；同一词已有的答案可以保留。
    if englishSuggestionPrefix != prefix || englishSuggestionDocument != document {
      englishSuggestionCorrected = false
      updateCandidateStrip(preedit: "", candidates: [prefix])
      if visibleEmailSuffixes.isEmpty {
        englishSuggestionPrefix = prefix
        englishSuggestionDocument = document
      }
    }
    // 纠错在输入线程上算。回来时候选条已被别的路径改过、换了输入框或光标前的词已变，这次结果就作废。
    englishSuggestionStripGeneration &+= 1
    let generation = englishSuggestionStripGeneration
    let touches = englishTouchBuffer.touchesMatching(word: prefix)
    session.englishSuggestions(
      forPrefix: prefix,
      prevWord: contextWords.prev,
      prev2Word: contextWords.prev2,
      touches: touches
    ) { [weak self] suggestions in
      guard let self, generation == englishSuggestionStripGeneration,
            document == KeyboardHostContext.documentIdentifier(for: textDocumentProxy),
            prefix == englishWordBeforeCursor else { return }
      englishSuggestionCorrected = suggestions.corrected
      var mergedEnglish = suggestions.items
      if !englishSuggestionCorrected, mergedEnglish == [prefix],
         let contraction = EnglishTypingAssistPolicy.contractionFallback(for: prefix) {
        englishSuggestionCorrected = true
        mergedEnglish = [prefix, contraction]
      }
      let lexiconMatches = systemLexicon.matches(forInput: prefix)
      if !lexiconMatches.isEmpty {
        let insertAt = mergedEnglish.first == prefix ? 1 : 0
        for item in lexiconMatches.reversed() where !mergedEnglish.contains(item) {
          mergedEnglish.insert(item, at: insertAt)
        }
      }
      visibleLexiconOverrides = [:]
      updateCandidateStrip(preedit: "", candidates: mergedEnglish)
      if visibleEmailSuffixes.isEmpty {
        englishSuggestionPrefix = prefix
        englishSuggestionDocument = document
      }
    }
  }

  private var englishCorrectionsEnabled: Bool {
    !isChineseMode && EnglishSuggestionsPreference.isEnabled && !isCredentialField
      && textDocumentProxy.keyboardType != .URL && textDocumentProxy.keyboardType != .emailAddress
      && textDocumentProxy.autocorrectionType != .no
  }

  @discardableResult
  private func commitEnglishBoundary(_ boundary: String) -> Bool {
    guard englishCorrectionsEnabled, " ,.!?:;".contains(boundary), boundary.count == 1 else { return false }
    let beforeCursor = textDocumentProxy.documentContextBeforeInput ?? ""
    let typed = englishWordBeforeCursor
    guard !typed.isEmpty else { return false }
    let document = KeyboardHostContext.documentIdentifier(for: textDocumentProxy)
    let contextWords = EnglishSuggestionPolicy.precedingWords(before: beforeCursor)
    let touches = englishTouchBuffer.touchesMatching(word: typed)
    let rejected = (typed == englishCorrectionRejectedPrefix
      && englishCorrectionRejectedDocument == document)
      || englishTypingAssist.isAutocorrectSuppressed(typed)
    let items = rejected ? [typed] : session.englishCorrections(
      forPrefix: typed, prevWord: contextWords.prev, prev2Word: contextWords.prev2, touches: touches)
    let lexiconMatch = boundary == " " ? systemLexicon.matches(forInput: typed).first : nil
    let engineCandidate = items.first == typed && items.count == 2 ? items[1] : nil
    let contractionCandidate = (!rejected && engineCandidate == nil)
      ? EnglishTypingAssistPolicy.contractionFallback(for: typed) : nil
    let candidate = lexiconMatch ?? engineCandidate ?? contractionCandidate ?? typed
    guard typed == englishWordBeforeCursor else { return false }
    let replacement = EnglishSuggestionPolicy.replacement(
      typed: typed, candidate: candidate, startedCapitalized: typed.first?.isUppercase ?? false)
    if let replacement {
      for _ in 0..<replacement.deleteCount { deleteOwnBackward() }
    }
    let suffix = boundary == " " ? " " : boundary + " "
    let word = FullWidthInputPolicy.output(replacement?.insert ?? "",
      enabled: fullWidthInput && !typesKorean && !typesCasedLetters)
    insertOwnText(word + suffix)
    englishTouchBuffer.clear()
    if let replacement, !replacement.insert.isEmpty, replacement.insert != typed, !isCredentialField {
      englishTypingAssist.recordAutocorrectApplied(
        typedRaw: typed,
        committedWord: word,
        suffix: suffix,
        document: document
      )
    } else {
      englishTypingAssist.clearAutocorrectUndo()
    }
    englishCorrectionRejectedPrefix = ""
    updateCandidateStrip(preedit: "", candidates: [])
    if boundary == " " {
      refreshEnglishSuggestions()
    }
    return true
  }

  private func useEnglishSuggestion(at index: Int) {
    guard visibleCandidates.indices.contains(index) else { return }
    let document = KeyboardHostContext.documentIdentifier(for: textDocumentProxy)
    if englishSuggestionIsNextWord {
      guard englishWordBeforeCursor.isEmpty, englishSuggestionDocument == document else {
        updateCandidateStrip(preedit: "", candidates: [])
        return
      }
      let predicted = visibleCandidates[index]
      let output = FullWidthInputPolicy.output(predicted,
        enabled: fullWidthInput && !typesKorean && !typesCasedLetters)
      insertOwnText(output + " ")
      englishTouchBuffer.clear()
      englishTypingAssist.recordSingleSpace(
        now: ProcessInfo.processInfo.systemUptime, document: document, autoInserted: true)
      updateAutomaticCapitalization()
      refreshEnglishSuggestions()
      return
    }
    let typed = englishWordBeforeCursor
    guard !typed.isEmpty, typed == englishSuggestionPrefix,
          englishSuggestionDocument == document else {
      updateCandidateStrip(preedit: "", candidates: [])
      return
    }
    let startedCapitalized = typed.first?.isUppercase ?? false
    guard let replacement = EnglishSuggestionPolicy.replacement(
      typed: typed, candidate: visibleCandidates[index], startedCapitalized: startedCapitalized)
    else {
      // 只有展示了纠错时点原文才是拒绝纠错；只有补全时点原文仅收起候选。
      if englishSuggestionCorrected {
        englishCorrectionRejectedPrefix = typed
        englishCorrectionRejectedDocument = document
        englishTypingAssist.markAutocorrectSuppressed(typed)
      }
      englishSuggestionCorrected = false
      updateCandidateStrip(preedit: "", candidates: [])
      return
    }
    for _ in 0..<replacement.deleteCount { deleteOwnBackward() }
    insertDirectText(replacement.insert)
    englishTouchBuffer.clear()
    updateCandidateStrip(preedit: "", candidates: [])
  }

  /// 候选条这时该给的邮箱后缀：没在组字、不在本地模式、候选条没被九键 1 键的常用标点或手写结果占着、不是密码或验证码输入框时，按光标前的文字匹配（`EmailSuffixPolicy`）。上文只在这里读一次、在内存里匹配，不记录、不保存。组字时候选条归 Engine 的候选。
  private func emailSuffixesForStrip(preedit: String) -> [String] {
    guard preedit.isEmpty, !hasComposition, !isInLocalMode, nineKeyQuickSymbols.isEmpty,
          inputScheme != .handwriting || handwritingResults.isEmpty, !isCredentialField else { return [] }
    return EmailSuffixPolicy.match(textBeforeCursor: textDocumentProxy.documentContextBeforeInput)?.suffixes ?? []
  }

  /// 按这时光标前的文字重新决定候选条给不给邮箱后缀；结果变了才重画。后缀不再匹配时，英文模式换回英文建议，中文模式回到空闲。
  private func refreshEmailSuffixes() {
    let next = emailSuffixesForStrip(preedit: visiblePreedit)
    guard next != visibleEmailSuffixes else { return }
    if next.isEmpty && !isChineseMode {
      refreshEnglishSuggestions()
    } else {
      updateCandidateStrip(preedit: "", candidates: [])
    }
  }

  /// 键盘自己经 `textDocumentProxy` 插入或删除文字时，iOS 不回调 `textDidChange`（见 `OwnEditEchoWindow`），而符号面板、中文模式下的符号层按键这类路径上屏之后不再更新候选条。所以每次自己改了文档都在下一轮主线程上重新匹配一次：那时这一键的所有改动和候选条更新都已做完，一轮里的几次改动只匹配一次。
  private func scheduleEmailSuffixRefresh() {
    guard !emailSuffixRefreshScheduled else { return }
    emailSuffixRefreshScheduled = true
    DispatchQueue.main.async { [weak self] in
      guard let self else { return }
      emailSuffixRefreshScheduled = false
      refreshEmailSuffixes()
    }
  }

  /// 补全邮箱后缀：按点下这一刻的上文重新匹配，删掉已经打的域名，上屏完整后缀（不带 `@`，ASCII，不随全角开关变）。上文已经变了、对不上这个后缀时只收起。补全后上文以完整后缀结尾，不再匹配，候选条回到空闲。
  private func useEmailSuffix(at index: Int) {
    let suffix = visibleEmailSuffixes[index]
    let match = EmailSuffixPolicy.match(textBeforeCursor: textDocumentProxy.documentContextBeforeInput)
    if let replacement = EmailSuffixPolicy.replacement(match, suffix: suffix) {
      for _ in 0..<replacement.deleteCount { deleteOwnBackward() }
      insertOwnText(replacement.insert)
    }
    updateCandidateStrip(preedit: "", candidates: [])
  }

  /// A digit past the chips on show while composing. The session answers it with an unhandled diagnostic carrying no preedit, which the path below would take for "no composition" and type the digit into the document mid-word, so it does nothing instead. Not private: the page-size tests pin it.
  static func digitHasNoChip(_ digit: String, chips: Int, composing: Bool) -> Bool {
    guard composing, let number = Int(digit) else { return false }
    return number > chips
  }

  /// 上屏后联想时数字键作为字符交给会话（msime_client.h 的 `View.prediction`）：本页内的数字由运行时选中对应的一条，越过本页的数字照常输入。不是 private：测试会固定它。
  static func digitGoesToSessionDuringPrediction(_ symbol: String, prediction: Bool) -> Bool {
    prediction && symbol.count == 1 && symbol >= "0" && symbol <= "9"
  }

  private func handleSymbol(_ symbol: String, playClick: Bool = true) {
    // 符号的去向看组字、候选条和本地模式，先画完此前异步投递的按键，不按旧画面判断。
    session.flushPendingCharacters()
    flushDeferredInputSnapshot()
    if playClick { playInputClick() }
    if !isChineseMode {
      if session.sharedPreferences?["punctuation_lock"] as? String != "chinese",
         commitEnglishBoundary(symbol) { return }
      if englishCorrectionsEnabled,
         session.sharedPreferences?["punctuation_lock"] as? String != "chinese",
         englishTypingAssist.consumeAutoSpacePullback(
           for: symbol,
           beforeCursor: textDocumentProxy.documentContextBeforeInput,
           document: KeyboardHostContext.documentIdentifier(for: textDocumentProxy)
         ) {
        deleteOwnBackward()
        insertDirectText(symbol)
        refreshEnglishSuggestions()
        return
      }
      // 标点锁定为中文 keeps Chinese marks in English mode too; the shared route decides, as it does in Chinese mode.
      if session.sharedPreferences?["punctuation_lock"] as? String == "chinese",
         let punctuation = Self.lockedEnglishPunctuationInput(
           for: symbol, enumerationCommaBackslash: currentEnumerationCommaBackslash,
           enumerationCommaSlash: currentEnumerationCommaSlash) {
        let preceding = KeyboardPunctuationContext.precedingScalar(textDocumentProxy.documentContextBeforeInput)
        let snapshot = session.handlePunctuationWithContext(punctuation, preceding: preceding)
        if snapshot.isHandled {
          render(snapshot)
          refreshEnglishSuggestions()
          return
        }
      }
      insertDirectText(symbol)
      refreshEnglishSuggestions()
      return
    }

    // Zhuyin spells with the digit row and with , . / ; -, so the symbol panel cannot hand its keys to the Engine: they would type ㄅ or ㄝ or pick a list row. The panel commits the conversion and types the mark itself, as the key draws it: the Chinese face for an ASCII mark that has one while Chinese punctuation is on, the ASCII mark otherwise.
    if typesZhuyin {
      render(session.finishComposition())
      insertDirectText(Self.zhuyinSymbolText(
        symbol, chinesePunctuation: zhuyinWritesChinesePunctuation,
        cornerQuotes: currentCornerQuotes, hollowBrackets: currentHollowBrackets,
        enumerationCommaBackslash: currentEnumerationCommaBackslash,
        enumerationCommaSlash: currentEnumerationCommaSlash))
      return
    }

    // 组字中或本地模式里 Engine 列为拼写的符号是输入，要在数字选候选和标点路由之前作为字符交给会话：U 模式的十六进制数字、网址模式的数字和网址符号、`www` 之后的 `.`。注音在上面单独处理，面板上的键对它不是注音键。
    // 会话不收时（例如粤拼紧跟在 `'` 之后的第二个 `'`）以未处理返回、不带上屏，继续走下面的标点路由，与藏文和 `'` 分支一致。
    if session.engineSpellsWhileComposing(symbol) {
      let spellingSnapshot = session.handleCharacter(symbol)
      if spellingSnapshot.isHandled || spellingSnapshot.commitText?.isEmpty == false {
        render(spellingSnapshot)
        return
      }
    }

    // 韩语、越南语和藏文的数字作为字符交给会话。汉字列表打开时数字 1-9 从当前页选字，以已处理返回并把汉字作为上屏；VNI 数字给正在拼的越南语单词加符号；其余情况下数字结束正在拼的音节或单词，以未处理按键的上屏返回，随后再把数字打进去。藏文的数字保持原样，不转成藏文数字。
    if typesKorean || typesCasedLetters, symbol.count == 1, symbol >= "0", symbol <= "9" {
      let snapshot = session.handleCharacter(symbol)
      render(snapshot)
      if !snapshot.isHandled { insertDirectText(symbol) }
      return
    }

    // 上屏后联想和普通候选一样用数字选：作为字符交给会话，本页内的数字由运行时选中对应的一条并上屏；越过本页的数字以未处理返回，再照常写进文档。不走下面的候选编号：那里「组字中越过词块的数字什么也不做」只属于组字，联想时没有组字可护。
    if Self.digitGoesToSessionDuringPrediction(symbol, prediction: enginePrediction) {
      let snapshot = session.handleCharacter(symbol)
      render(snapshot)
      if !snapshot.isHandled { insertDirectText(symbol) }
      return
    }

    if symbol.count == 1, symbol >= "1", symbol <= "9" {
      // handleCandidateKey numbers from the engine's first candidate, which stops matching the
      // strip as soon as it is showing a later page. Off the first page the digit has to select the
      // absolute index the chip with that number is actually displaying, and a digit with no chip
      // on this page has to do nothing: falling through would hand it to handleCandidateKey and
      // commit a first-page candidate the user cannot see.
      // 候选条上的邮箱后缀不归 Engine，`abc@1` 的数字照常上屏；空闲态输入数字也直接上屏，不走选词路径以免触发「候选已失效」提示。
      let composing = !visiblePreedit.isEmpty || (!visibleCandidates.isEmpty && visibleEmailSuffixes.isEmpty)
      guard composing else {
        insertDirectText(symbol)
        return
      }
      if Self.digitHasNoChip(symbol, chips: min(candidatePageSize, visibleCandidates.count), composing: composing) { return }
      let snapshot = session.handleCandidateKey(symbol)
      if !snapshot.isHandled && snapshot.preedit.isEmpty {
        insertDirectText(symbol)
        return
      }
      render(snapshot)
      return
    }

    // 藏文威利转写的 `'`（achung）、`+`（叠写）、`.`（消歧）、`-` 和 `/`（垂符）作为字符交给会话：Engine 在它们属于拼写时收进原文，`/` 上屏「藏文+།」或单独一个「།」。Engine 不收的（例如没有组字时的 `+`）以未处理返回、不带上屏，再按下面的标点路由照常写出 ASCII 标点。
    if typesTibetan, Self.tibetanSpellingSymbols.contains(symbol) {
      let spellingSnapshot = session.handleCharacter(symbol)
      if spellingSnapshot.isHandled {
        render(spellingSnapshot)
        return
      }
    }

    if symbol == "'" {
      let separatorSnapshot = session.handleCharacter(symbol)
      if separatorSnapshot.isHandled {
        render(separatorSnapshot)
        return
      }
    }

    guard let punctuation = KeyboardPunctuationContext.engineInput(
      for: symbol, japanese: inputScheme.isJapanese, asciiMarks: typesKorean || typesCasedLetters,
      enumerationCommaBackslash: currentEnumerationCommaBackslash,
      enumerationCommaSlash: currentEnumerationCommaSlash) else {
      render(session.finishComposition())
      insertDirectText(symbol)
      return
    }
    let editor = smartPunctuationEditor
    // Pressing the same mark again right after it landed as ASCII means the user wanted the
    // Chinese one after all. The shared layer decides; it declines unless the document still
    // holds exactly what the first press committed.
    let decision = session.smartPunctuationDecision(
      character: punctuation, preceding: precedingCharacter,
      timestampMilliseconds: smartPunctuationNow, editorGeneration: editor,
      repeatSnapshot: armedPunctuationRepeat, spaceSnapshot: nil)
    if let chinese = decision["replace_with"] as? String {
      clearSmartPunctuationArming()
      replacePrecedingCharacter(with: chinese)
      return
    }

    let paired = session.sharedPreferences?["paired_punctuation"] as? Bool ?? true
    // The closing half of a pair the keyboard closed is already to the right of the caret, so its key moves past it rather than writing a second one. Only between compositions: a key pressed mid-spelling commits the spelling with its mark.
    if paired && !hasComposition
      && pairedPunctuation.stepOver(ascii: punctuation, editor: editor, following: textDocumentProxy.documentContextAfterInput) {
      clearSmartPunctuationArming()
      textDocumentProxy.adjustTextPosition(byCharacterOffset: 1)
      noteOwnEdit()
      return
    }

    let preceding = KeyboardPunctuationContext.precedingScalar(documentContextBeforeComposition)
    let snapshot = session.handlePunctuationWithContext(punctuation, preceding: preceding)
    if snapshot.isHandled {
      let (landed, completion) = PairedPunctuationPolicy.punctuationCommit(snapshot, ascii: punctuation, enabled: paired)
      render(landed)
      if let completion { closePair(completion, editor: editor) }
      armSmartPunctuation(punctuation, commit: landed.commitText, editor: editor, autoClosedPair: completion != nil)
      return
    }

    // A symbol the session declines is an automatic commit, and macOS resolves those with
    // finish_composition — the leading candidate. commitRaw committed the raw pinyin letters
    // instead, so typing "nihao" then "@" produced "nihao@" rather than "你好@".
    render(session.finishComposition())
    insertDirectText(punctuation)
    // The mark reached the document by this route too, so the follow-up gestures are about it
    // just the same. What insertDirectText actually wrote is what arms them: full-width input
    // rewrites the mark on the way out, and arming the ASCII the key carries would then describe
    // a character that is not there.
    armSmartPunctuation(
      punctuation,
      commit: FullWidthInputPolicy.output(punctuation, enabled: fullWidthInput),
      editor: editor)
  }

  /// 成对标点自动补全: write the closing mark and put the caret back between the two. The Engine has just committed the opening mark, so nothing is composed and the caret move ends nothing.
  private func closePair(_ completion: PairedPunctuationCompletion, editor: UInt64) {
    insertOwnText(completion.closing)
    if completion.opening == "<" { session.balancePairedPunctuationAfterAutoClose(opening: completion.opening) }
    textDocumentProxy.adjustTextPosition(byCharacterOffset: -1)
    noteOwnEdit()
    pairedPunctuation.push(closing: completion.closing, editor: editor)
  }

  /// Milliseconds on the host's own clock, for the two-second repeat window.
  private var smartPunctuationNow: UInt64 {
    UInt64(Date().timeIntervalSince1970 * 1000)
  }

  /// The editor the gestures belong to. No document identifier means no editor to be sure about,
  /// and 0 never matches a real one, so every armed gesture declines.
  private var smartPunctuationEditor: UInt64 {
    guard let document = KeyboardHostContext.documentIdentifier(for: textDocumentProxy) else {
      return 0
    }
    // The first eight UUID bytes, read directly rather than through hashValue: Swift's hashing is
    // seeded per process, and a value that changes between runs would be a poor thing to compare
    // an armed gesture against. Reserve 0 for "no document".
    let bytes = document.uuid
    let low = [bytes.0, bytes.1, bytes.2, bytes.3, bytes.4, bytes.5, bytes.6, bytes.7]
      .reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
    return low == 0 ? 1 : low
  }

  private var precedingCharacter: String? {
    documentContextBeforeComposition?.unicodeScalars.last.map { String($0) }
  }

  /// The text before the caret, without the letters 行内预编辑 has marked there.
  private var documentContextBeforeComposition: String? {
    InlineCompositionPolicy.contextBefore(textDocumentProxy.documentContextBeforeInput, marked: inlineMarkedText)
  }

  /// Remember what this commit makes possible next.
  ///
  /// Only a commit arms anything: a press that left a composition running has not put a mark in
  /// the document for a follow-up gesture to be about.
  private func armSmartPunctuation(_ ascii: String, commit: String?, editor: UInt64, autoClosedPair: Bool = false) {
    guard let commit, !commit.isEmpty, editor != 0 else {
      clearSmartPunctuationArming()
      return
    }
    let armed = session.smartPunctuationArming(
      ascii: ascii, commit: commit, timestampMilliseconds: smartPunctuationNow,
      // With the closing half already to the right of the caret, a space typed next is inside the pair rather than after a finished mark, so the shared layer does not arm the space conversion.
      editorGeneration: editor, autoClosedPair: autoClosedPair)
    armedPunctuationRepeat = armed["repeat"] as? [String: Any]
    armedSpaceConversion = armed["space"] as? [String: Any]
  }

  private func clearSmartPunctuationArming() {
    armedPunctuationRepeat = nil
    armedSpaceConversion = nil
  }

  /// Rewrite the character before the caret, keeping the host's own edit accounting straight.
  private func replacePrecedingCharacter(with text: String) {
    deleteOwnBackward()
    insertOwnText(text)
  }

  private func synchronizeInputContext() {
    cancelCursorSwipeIfDocumentChanged()
    guard let document = KeyboardHostContext.documentIdentifier(for: textDocumentProxy) else { return }
    applyInputContext(keyboardType: textDocumentProxy.keyboardType ?? .default, documentIdentifier: document)
  }

  // Explicit UIKit-trait boundary also allows layout/state regression tests without a fake engine.
  func applyInputContext(keyboardType: UIKeyboardType, documentIdentifier: UUID) {
    let fieldChanged = inputContext.documentIdentifier != documentIdentifier || inputContext.keyboardType != keyboardType
    let wasNumericOrSymbol = KeyboardInputContext.prefersNumericOrSymbolLayer(inputContext.keyboardType)
    let isNumericOrSymbol = KeyboardInputContext.prefersNumericOrSymbolLayer(keyboardType)
    let language = inputContext.languageOverride(for: keyboardType, document: documentIdentifier,
                                                 isChinese: isChineseMode)
    // 换了输入框：纯数字框自动切到 4×3 数字盘，`.numbersAndPunctuation` 自动切到数字标点层，离开后恢复；同框重复回调不打断用户手动切回字母层。
    defer { if actionRow != nil { updateKeyboardLayoutIfNeeded() } }
    guard let chinese = language else {
      if fieldChanged {
        if isNumericOrSymbol {
          inlineMarkedText = ""
          if !session.dictionarySessionSuspended { render(discardComposition()) }
          showsSymbols = true
          showsMoreSymbols = false
          updateCandidateStrip(preedit: "", candidates: [])
        } else if wasNumericOrSymbol {
          showsSymbols = false
        }
        resetLetterCaseState()
        updateAutomaticCapitalization()
      }
      return
    }
    // textWillChange normally finishes in the old field. If UIKit skipped that boundary, never
    // insert its remaining preedit into the new field while changing the keyboard's presentation.
    // The marked text belonged to the old field too, so there is nothing here to clear.
    inlineMarkedText = ""
    // 会话挂起时（键盘出现之前，或已经收起）没有组字可丢，也没有会话可问；问了只会拿回「尚未准备完成」的诊断画在键盘上。
    if !session.dictionarySessionSuspended { render(discardComposition()) }
    isChineseMode = chinese
    showsSymbols = isNumericOrSymbol
    showsMoreSymbols = false
    letterCaseState = .lowercase
    isAutomaticShift = false
    lastShiftTapTime = nil
    updateLanguageModeButton()
    updateReturnKey()
    updateAutomaticCapitalization()
    updateCandidateStrip(preedit: "", candidates: [])
  }

  private func toggleInputMode(rememberChoice: Bool = true) {
    let previousRequestedHeight = keyboardHeightConstraint?.constant ?? 0
    englishCorrectionRejectedPrefix = ""
    lastEnglishGlideWord = nil
    chineseCommitUndo = nil
    commitLearningUndo.clear()
    nineKeyLastGlideUndo = nil
    activeChineseRawKeys = ""
    activeEngineNextKeyWeights = nil
    reconversionTarget = nil
    if rememberChoice { playInputClick() }
    let snapshot = isChineseMode ? endComposition(at: .modeSwitch) : session.cancel()
    render(snapshot)
    isChineseMode.toggle()
    if rememberChoice && !inputContext.isInLatinField {
      ImeModeMemoryPreference.record(chinese: isChineseMode)
    }
    if isChineseMode && chinesePunctuation != appliedChinesePunctuation {
      setChinesePunctuation(appliedChinesePunctuation)
    }
    letterCaseState = .lowercase
    isAutomaticShift = false
    lastShiftTapTime = nil
    updateLanguageModeButton()
    updateReturnKey()
    updateAutomaticCapitalization()
    topBandCoordinator?.handleRequestedHeightChanged(
      from: previousRequestedHeight,
      to: keyboardHeightConstraint?.constant ?? 0
    )
  }

  /// 全拼 26 键第三排最左固定是 ⇧ 大小写键（与英文一致），点按在当前方案内切换真实大小写/大写锁定，不切换到英文键盘。
  private func handleLetterShift(keyID: String) {
    session.flushPendingCharacters()
    flushDeferredInputSnapshot()
    countKeyPress(keyID)
    toggleLetterCase()
  }

  private func toggleLetterCase() {
    playInputClick()
    isAutomaticShift = false
    let now = ProcessInfo.processInfo.systemUptime
    // 双击只看两次手动点按的间隔，不看第一下之后是什么状态：句首自动大写时第一下关掉大写，第二下照样锁定。锁定时点一下回到小写并清掉计时，紧接着的一下不会又锁上。
    if letterCaseState == .capsLock {
      letterCaseState = .lowercase
      lastShiftTapTime = nil
    } else if let lastShiftTapTime, now - lastShiftTapTime <= 0.35 {
      letterCaseState = .capsLock
      self.lastShiftTapTime = nil
    } else {
      letterCaseState = letterCaseState == .lowercase ? .shifted : .lowercase
      lastShiftTapTime = now
    }
    updateLetterCaseControls()
  }

  /// 失焦、外部光标改动或键盘收起时清除 Shift / 大写锁定与修饰键滑选状态。
  private func resetLetterCaseState() {
    clearModifierSlideHover()
    shiftChordSession.reset()
    if symbolSlideSession.isSlideActive {
      symbolSlideSession.reset()
      if showsSymbols {
        showsSymbols = false
        updateKeyboardLayout()
      }
    } else {
      symbolSlideSession.reset()
    }
    guard letterCaseState != .lowercase || isAutomaticShift || lastShiftTapTime != nil else { return }
    letterCaseState = .lowercase
    isAutomaticShift = false
    lastShiftTapTime = nil
    updateLetterCaseControls()
  }

  private func consumeOneShotShiftAfterCharacter() {
    guard letterCaseState == .shifted else { return }
    if shiftChordSession.noteTypedWhileHeld() { return }
    letterCaseState = .lowercase
    lastShiftTapTime = nil
    updateLetterCaseControls()
  }

  private func shiftChordCaseKind(_ state: LetterCaseState) -> ShiftChordSession.CaseKind {
    switch state {
    case .lowercase: return .lowercase
    case .shifted: return .shifted
    case .capsLock: return .capsLock
    }
  }

  private func letterCaseState(from kind: ShiftChordSession.CaseKind) -> LetterCaseState {
    switch kind {
    case .lowercase: return .lowercase
    case .shifted: return .shifted
    case .capsLock: return .capsLock
    }
  }

  /// 为左右 `⇧` 挂接「双指按住 Shift 连续输入大写」与「单指从 Shift 滑到字母松手自动回小写」。
  private func configureShiftChord(on button: UIButton) {
    guard let key = button as? KeyboardKeyButton else { return }
    key.onModifierSlideBegan = { [weak self] origin in
      guard let self, !self.showsSymbols else { return }
      self.clearModifierSlideHover()
      if let preview = self.shiftChordSession.beginHold(
        initialCase: self.shiftChordCaseKind(self.letterCaseState),
        origin: origin
      ) {
        self.letterCaseState = self.letterCaseState(from: preview)
        self.updateLetterCaseControls()
      }
    }
    key.onModifierSlideMove = { [weak self] windowPoint in
      guard let self, self.shiftChordSession.isHeld else { return false }
      let hovered = self.hoveredModifierSlideLetterKey(at: windowPoint)
      let active = self.shiftChordSession.updateSlide(to: windowPoint, overTargetKey: hovered != nil)
      if active {
        self.setModifierSlideHover(hovered)
      }
      return active
    }
    key.onModifierSlideEnd = { [weak self] windowPoint, cancelled in
      guard let self else { return false }
      let target = windowPoint.flatMap { self.hoveredModifierSlideLetterKey(at: $0) } ?? self.modifierSlideHoveredKey
      self.clearModifierSlideHover()
      let outcome = self.shiftChordSession.finishHold(hasSlideTarget: target != nil, cancelled: cancelled)
      switch outcome {
      case .normalTap(let restore):
        self.letterCaseState = self.letterCaseState(from: restore)
        return false
      case .commitSlideAndRevert:
        if let target {
          self.letterCaseState = .shifted
          target.sendActions(for: .primaryActionTriggered)
        }
        self.letterCaseState = .lowercase
        self.isAutomaticShift = false
        self.lastShiftTapTime = nil
        self.updateLetterCaseControls()
        return true
      case .revertToLowercase:
        self.letterCaseState = .lowercase
        self.isAutomaticShift = false
        self.lastShiftTapTime = nil
        self.updateLetterCaseControls()
        return true
      case .restore(let previous):
        self.letterCaseState = self.letterCaseState(from: previous)
        self.updateLetterCaseControls()
        return true
      }
    }
  }

  /// 为 `123` 键挂接「按住拖出临时切入符号层 → 松手输入符号并自动回字母层」（静止长按仍打开符号面板，轻点仍永久切层）。
  private func configureLayoutToggleSlide(on button: UIButton) {
    guard let key = button as? KeyboardKeyButton else { return }
    key.onModifierSlideBegan = { [weak self] origin in
      guard let self, !self.showsSymbols, !self.hasHandwritingInk else { return }
      self.clearModifierSlideHover()
      self.symbolSlideSession.begin(at: origin)
    }
    key.onModifierSlideMove = { [weak self] windowPoint in
      guard let self, self.symbolSlideSession.isTracking else { return false }
      let active = self.symbolSlideSession.update(to: windowPoint)
      guard active else { return false }
      if !self.showsSymbols {
        self.showsSymbols = true
        self.updateKeyboardLayout()
        self.updateLetterCaseControls()
        self.view.layoutIfNeeded()
      }
      self.setModifierSlideHover(self.hoveredModifierSlideSymbolKey(at: windowPoint))
      return true
    }
    key.onModifierSlideEnd = { [weak self] windowPoint, cancelled in
      guard let self else { return false }
      let target = windowPoint.flatMap { self.hoveredModifierSlideSymbolKey(at: $0) } ?? self.modifierSlideHoveredKey
      self.clearModifierSlideHover()
      let outcome = self.symbolSlideSession.finish(hasTarget: target != nil, cancelled: cancelled)
      switch outcome {
      case .normalTap:
        return false
      case .commitAndReturnToLetters:
        if let target {
          target.sendActions(for: .primaryActionTriggered)
        }
        if self.showsSymbols {
          self.showsSymbols = false
          self.updateKeyboardLayout()
          self.updateLetterCaseControls()
        }
        return true
      case .returnToLettersOnly:
        if self.showsSymbols {
          self.showsSymbols = false
          self.updateKeyboardLayout()
          self.updateLetterCaseControls()
        }
        return true
      }
    }
  }

  private func hoveredModifierSlideLetterKey(at windowPoint: CGPoint) -> KeyboardKeyButton? {
    let candidates = letterButtons.compactMap { entry -> KeyboardKeyButton? in
      guard let key = entry.button as? KeyboardKeyButton,
            !key.isHidden, key.isEnabled, key.alpha > 0.01,
            let superview = key.superview, !superview.isHidden else { return nil }
      return key
    }
    return nearestSlideKey(at: windowPoint, among: candidates)
  }

  private func hoveredModifierSlideSymbolKey(at windowPoint: CGPoint) -> KeyboardKeyButton? {
    var candidates: [KeyboardKeyButton] = []
    var rows: [UIView] = symbolLayerRowViews + symbolRowViews
    if let extra = symbolExtraRowView { rows.append(extra) }
    if !nineKeyContainer.isHidden { rows.append(contentsOf: nineKeyRows) }
    for row in rows where !row.isHidden && row.alpha > 0.01 {
      collectSlideSymbolKeys(in: row, into: &candidates)
    }
    return nearestSlideKey(at: windowPoint, among: candidates)
  }

  private func collectSlideSymbolKeys(in view: UIView, into result: inout [KeyboardKeyButton]) {
    for subview in view.subviews where !subview.isHidden && subview.alpha > 0.01 && subview.isUserInteractionEnabled {
      if let key = subview as? KeyboardKeyButton {
        if key.isEnabled && !key.isFunctionKey && key !== symbolLayerToggle {
          result.append(key)
        }
      } else {
        collectSlideSymbolKeys(in: subview, into: &result)
      }
    }
  }

  private func nearestSlideKey(at point: CGPoint, among candidates: [KeyboardKeyButton]) -> KeyboardKeyButton? {
    guard let root = keyboardRoot else { return nil }
    var best: (key: KeyboardKeyButton, distance: CGFloat)?
    for key in candidates {
      let frame = KeyAreaStackView.layoutFrame(of: key, in: root)
      guard !frame.isEmpty else { continue }
      let distance = KeyGapRouting.distance(from: point, to: frame)
      // 允许 6pt 键缝容差，拖过两键之间时不会闪烁断连。
      guard distance <= 6, distance < (best?.distance ?? .infinity) else { continue }
      best = (key, distance)
    }
    return best?.key
  }

  private func setModifierSlideHover(_ next: KeyboardKeyButton?) {
    guard modifierSlideHoveredKey !== next else { return }
    modifierSlideHoveredKey?.isHighlighted = false
    modifierSlideHoveredKey = next
    next?.isHighlighted = true
  }

  private func clearModifierSlideHover() {
    modifierSlideHoveredKey?.isHighlighted = false
    modifierSlideHoveredKey = nil
  }

  private func updateAutomaticCapitalization() {
    // 越南语用拉丁字母书写，所以单词与英文一样跟随输入框的自动大写。藏文不跟随：威利转写的大写字母是另一种拼写，自动大写会把句首的 `ka` 变成 `Ka`。
    guard !isChineseMode || typesVietnamese else {
      isAutomaticShift = false
      updateLetterCaseControls()
      return
    }
    // 手动按下的单次大写留到下一个字母用掉为止，与 Android、HarmonyOS 一致；否则按下 Shift 后文字一变就会把它冲掉。
    guard letterCaseState != .capsLock, letterCaseState != .shifted || isAutomaticShift else {
      updateLetterCaseControls()
      return
    }

    let mode: EnglishCapitalizationMode
    let capitalization = (englishCorrectionsEnabled || inputContext.keyboardType == .URL || inputContext.keyboardType == .emailAddress)
      ? UITextAutocapitalizationType.none : (textDocumentProxy.autocapitalizationType ?? .sentences)
    switch capitalization {
    case .none:
      mode = .none
    case .words:
      mode = .words
    case .sentences:
      mode = .sentences
    case .allCharacters:
      mode = .allCharacters
    @unknown default:
      mode = .sentences
    }

    isAutomaticShift = EnglishCapitalizationPolicy.shouldShift(
      for: mode,
      contextBeforeInput: textDocumentProxy.documentContextBeforeInput)
    letterCaseState = isAutomaticShift ? .shifted : .lowercase
    // 不清点按计时：两次点按之间文字变化触发一次重新计算，不能让双击失效。
    updateLetterCaseControls()
  }

  private func updateLetterCaseControls() {
    guard !letterButtons.isEmpty else { return }
    let lokeyActive = lokeyStyleActive
    let inputs = LetterCaseInputs(
      chinese: isChineseMode, scheme: inputScheme, state: letterCaseState,
      localMode: currentLocalMode,
      casedLetters: typesCasedLetters, korean: typesKorean,
      swipeSymbols: swipeSymbolsEnabled, shuangpinHints: shuangpinKeyHintsEnabled,
      cornerHints: letterCornerHintsEnabled, lokeyStyle: lokeyActive)
    guard appliedLetterCaseInputs != inputs else { return }
    appliedLetterCaseInputs = inputs
    // 26 键对齐 iOS 原生默认展示小写字母，打开 ⇧ 或大写锁定时切为大写，所见即所输（无论中文或英文模式）。
    let shifted = letterCaseState != .lowercase
    // 只读一次，不要每个键读一次。`isInLocalMode` 看起来像属性，其实是一次完整的 C ABI 往返：Rust 把整个视图（预编辑、每个候选及其编码和释义）序列化成 JSON，Swift 再解析回来。放在下面的循环里调用，每次按键都会做二十七遍。
    let inLocalMode = isInLocalMode
    let usesUppercase = shifted
    let korean = typesKorean
    let koreanShifted = korean && letterCaseState != .lowercase
    for (button, lowercase, hintLabel, cornerLabel) in letterButtons {
      // 角标符号属于所有模式和方案下的 QWERTY 字母键面，与 Android 的 `standardLetters` 一致；韩文字母键面、微软双拼的 `;` 以及 Lokey 极简 26 键均不画任何角标。
      // 非 Lokey 样式下「显示字母键角标」关掉时只藏起这一行，`cornerHint` 照旧交给按键，长按和滑动照样输入它（#10587）。
      let corner = (korean || lokeyActive) ? nil : LetterHintTable.hint(for: lowercase)
      cornerLabel.text = corner
      cornerLabel.isHidden = corner == nil || !letterCornerHintsEnabled
      (button as? KeyboardKeyButton)?.cornerHint = corner
      (button as? KeyboardKeyButton)?.swipesCornerHint = swipeSymbolsEnabled
      (button as? KeyboardKeyButton)?.cornerHintSwipeDirection = swipeSymbolsDirection
      // Korean draws the jamo each key types, with the doubled consonants and extra vowels while Shift is on.
      if korean, let jamo = DubeolsikKeyLayout.keycap(for: lowercase, shifted: koreanShifted) {
        if var configuration = button.configuration {
          configuration.title = jamo
          configuration.contentInsets = .zero
          button.configuration = configuration
        }
        hintLabel.text = nil
        hintLabel.isHidden = true
        button.accessibilityLabel = "字母 \(jamo)"
        button.accessibilityValue = nil
        continue
      }
      // A hint only means something while the key feeds a double-pinyin composition, so English
      // mode drops it even though the scheme underneath is unchanged.
      // 用户在设置里关掉「双拼键位提示」时也不画；下边距和读屏的 accessibilityValue 都跟着 `hint == nil` 收回。
      let hint = isChineseMode && !inLocalMode && shuangpinKeyHintsEnabled
        ? shuangpinKeyHints[lowercase.uppercased()] : nil
      if var configuration = button.configuration {
        configuration.title = usesUppercase ? lowercase.uppercased() : lowercase
        // The hint sits along the bottom edge, so the letter is lifted clear of it instead of
        // staying centred in the whole key.
        configuration.contentInsets = NSDirectionalEdgeInsets(
          top: 0, leading: 0, bottom: hint == nil ? 0 : 11, trailing: 0)
        button.configuration = configuration
      }
      hintLabel.text = hint
      hintLabel.isHidden = hint == nil
      // `;` 键的标签已经说出它在当前方案里的韵母，不再按字母读，也不重复读键位提示。
      if lowercase == ";" {
        button.accessibilityLabel = inputScheme.semicolonFinalKeyAccessibilityLabel
        button.accessibilityValue = nil
        continue
      }
      button.accessibilityLabel =
        shifted
        ? "大写 \(lowercase.uppercased())" : "字母 \(lowercase.uppercased())"
      button.accessibilityValue = hint
    }

    // iPad 键盘第三排两端各有一个 ⇧。
    for button in [shiftButton, rightShiftButton].compactMap({ $0 }) {
      switch letterCaseState {
      case .lowercase:
        button.accessibilityLabel = korean ? "双辅音" : "大写"
        button.accessibilityValue = "关闭"
      case .shifted:
        button.accessibilityLabel = korean ? "双辅音" : "大写"
        button.accessibilityValue = isAutomaticShift ? "自动开启" : "下一字母"
      case .capsLock:
        button.accessibilityLabel = korean ? "双辅音锁定" : "大写锁定"
        button.accessibilityValue = "开启"
      }
      button.accessibilityHint = nil
    }
    styleShiftKeys()
  }

  /// 设计稿的 ⇧ 及其带下划线的大写锁定样式，画法与 Android 的 `styleShiftKey` 一致：关闭时用功能键底色、图标为按键颜色；打开时（单次或锁定）用字母键底色、图标为强调色。皮肤处理会给所有功能键套上关闭时的颜色；它调用的 `updateSchemeButton` 再经 `updateLetterCaseControls` 重新设置这两个键的样式。
  private func styleShiftKeys() {
    let skin = activeSkin
    let lokeyVisual = usesLokeyKeycapStyle
    let on = letterCaseState != .lowercase
    for button in [shiftButton, rightShiftButton].compactMap({ $0 }) {
      guard var configuration = button.configuration else { continue }
      switch letterCaseState {
      case .lowercase: configuration.image = Self.shiftIcon
      case .shifted: configuration.image = Self.shiftFilledIcon
      case .capsLock: configuration.image = Self.capsLockIcon
      }
      configuration.preferredSymbolConfigurationForImage = Self.functionSymbolConfig
      configuration.title = nil
      configuration.titleTextAttributesTransformer = Self.functionLabelTransformer
      // 不留内边距，图标本来就居中。
      configuration.contentInsets = .zero
      if lokeyVisual {
        configuration.background.backgroundColor = on
          ? LokeyVisualStyle.activeShiftFill
          : LokeyVisualStyle.keyFill.resolvedColor(with: traitCollection)
        configuration.baseForegroundColor = on
          ? LokeyVisualStyle.activeShiftForeground
          : LokeyVisualStyle.foreground
      } else {
        configuration.background.backgroundColor = on ? skin.keyBackground : skin.functionKeyBackground
        configuration.baseForegroundColor = on ? skin.accent : skin.keyForeground
      }
      button.configuration = configuration
      decorateKey(button)
    }
  }

  /// 功能键图标对齐官方 iOS 键盘实测尺寸：
  /// - 26 键大写（官方实测 19.6×17.7pt）与删除（官方实测 20.6×16.8pt）：使用 `19pt .regular .medium`（~20.0×17.3pt / 20.3×17.0pt），
  ///   并显式写入 `preferredSymbolConfigurationForImage` 防止 `UIButton.Configuration` 默认放大到 `.large`（~26×22pt）；
  /// - 原生九键删除（按键更宽更高，官方实测 23.4×19.6pt）：使用 `21.5pt .regular .medium`（~22.7×19.3pt）。
  private static let functionIconSide: CGFloat = 20
  static let functionSymbolConfig = UIImage.SymbolConfiguration(pointSize: 19, weight: .regular, scale: .medium)
  static let nineKeyDeleteSymbolConfig = UIImage.SymbolConfiguration(pointSize: 21.5, weight: .regular, scale: .medium)
  private static let shiftIcon: UIImage =
    UIImage(systemName: "shift", withConfiguration: functionSymbolConfig)
    ?? KeyboardIcon.shift.image(pointSize: functionIconSide)
  private static let shiftFilledIcon: UIImage =
    UIImage(systemName: "shift.fill", withConfiguration: functionSymbolConfig)
    ?? KeyboardIcon.shift.image(pointSize: functionIconSide)
  private static let capsLockIcon: UIImage =
    UIImage(systemName: "capslock.fill", withConfiguration: functionSymbolConfig)
    ?? KeyboardIcon.capsLock.image(pointSize: functionIconSide)
  private static let backspaceIcon: UIImage =
    UIImage(systemName: "delete.left", withConfiguration: functionSymbolConfig)
    ?? KeyboardIcon.backspace.image(pointSize: functionIconSide)
  private static let nineKeyBackspaceIcon: UIImage =
    UIImage(systemName: "delete.left", withConfiguration: nineKeyDeleteSymbolConfig)
    ?? KeyboardIcon.backspace.image(pointSize: functionIconSide)
  private static let spaceMicIcon: UIImage =
    UIImage(systemName: "mic", withConfiguration: UIImage.SymbolConfiguration(pointSize: 16, weight: .regular))
    ?? KeyboardIcon.mic.image(pointSize: spaceMicSide)

  private func updateLanguageModeButton() {
    let lokeyVisual = usesLokeyKeycapStyle
    var configuration = UIButton.Configuration.plain()
    configuration.cornerStyle = .fixed
    configuration.title = isChineseMode ? Self.languageKeyTitle(inputScheme) : "英"
    // A function key like 123 in the design (`X('中')`, dc.html L2217); only return is ever emphasized.
    let skin = activeSkin
    let fill = lokeyVisual
      ? LokeyVisualStyle.keyFill.resolvedColor(with: traitCollection)
      : skin.functionKeyBackground
    configuration.baseForegroundColor = lokeyVisual ? LokeyVisualStyle.foreground : skin.keyForeground
    configuration.contentInsets = NSDirectionalEdgeInsets(
      top: 3, leading: 5, bottom: 3, trailing: 5)
    configuration.background.cornerRadius = currentKeyCornerRadius
    configuration.background.backgroundColor = fill
    configuration.titleTextAttributesTransformer = Self.functionLabelTransformer
    bottomLanguageButton?.configuration = configuration
    if let button = bottomLanguageButton { decorateKey(button) }
    bottomLanguageButton?.accessibilityIdentifier = "bottomLanguageKey"
    bottomLanguageButton?.accessibilityLabel =
      isChineseMode ? "切换到英文输入" : "切换到所选输入方案"
    bottomLanguageButton?.accessibilityValue = isChineseMode
      ? Self.languageKeyValue(inputScheme) : "英文输入"
    updateShortcutButtons()
    updateKeyboardLayout()
  }

  /// The face of the 中/英 key while the scheme is on: the language it writes, with Cantonese, Zhuyin and Stroke named apart from Mandarin. Not private: the scheme tests pin it.
  static func languageKeyTitle(_ scheme: ChineseInputScheme) -> String {
    if scheme.isJapanese { return "日" }
    switch scheme {
    case .korean: return "한"
    case .cantonese, .cantoneseShuangpin: return "粤"
    case .zhuyin: return "注"
    case .vietnamese: return "越"
    case .tibetan: return "藏"
    case .stroke: return "笔"
    default: return "中"
    }
  }

  /// The accessibility value of the 中/英 key while the scheme is on.
  static func languageKeyValue(_ scheme: ChineseInputScheme) -> String {
    if scheme.isJapanese { return "日语输入" }
    switch scheme {
    case .korean: return "韩语输入"
    case .cantonese: return "粤语输入"
    case .cantoneseShuangpin: return "粤语双拼输入"
    case .zhuyin: return "注音输入"
    case .vietnamese: return "越南语输入"
    case .tibetan: return "藏文输入"
    case .stroke: return "笔画输入"
    default: return "中文输入"
    }
  }

  /// 空格键画的内容：用皮肤次要文字颜色显示的标签，`mic` 不为 false 时前面带麦克风线框图标。
  struct SpaceKeyFace: Equatable {
    let label: String
    let mic: Bool
  }

  /// 空格键默认不显示任何文字（无论中英文或符号层），仅在开启「长按空格语音输入」时保留麦克风图标；拖动移动光标期间临时提示状态文字。
  static func spaceKeyFace(scheme: ChineseInputScheme, chinese: Bool, symbols: Bool, composing: Bool,
                           voice: Bool) -> SpaceKeyFace {
    if chinese && scheme.isJapanese { return SpaceKeyFace(label: "", mic: false) }
    return SpaceKeyFace(label: "", mic: voice)
  }

  private func updateSpaceKeyTitle() {
    let japaneseTitle = hasComposition ? "変換" : "空白"
    if var configuration = japaneseSpaceButton?.configuration,
       configuration.title != japaneseTitle {
      configuration.title = japaneseTitle
      japaneseSpaceButton?.configuration = configuration
      japaneseSpaceButton?.accessibilityLabel = japaneseTitle
    }
    let face = Self.spaceKeyFace(scheme: inputScheme, chinese: isChineseMode, symbols: showsSymbols, composing: hasComposition,
                                 voice: spaceVoiceEnabled)
    // 数字页的空格只有一个功能键宽，留出完整的图标空间，长按语音手势仍由原按键处理。
    let mic = face.mic && !numberPadShown
    let targetTitle: String? = face.label.isEmpty ? nil : face.label
    let color = activeSkin.secondary
    for space in spaceKeys {
      guard var configuration = space.configuration else { continue }
      let hasMic = configuration.image != nil
      guard configuration.title != targetTitle || hasMic != mic || configuration.baseForegroundColor != color else { continue }
      configuration.title = targetTitle
      configuration.image = mic ? Self.spaceMicIcon : nil
      configuration.imagePlacement = .leading
      configuration.imagePadding = Self.spaceLabelGap
      configuration.contentInsets.leading = Self.spaceLabelGap
      configuration.contentInsets.trailing = Self.spaceLabelGap
      configuration.baseForegroundColor = color
      configuration.titleTextAttributesTransformer = Self.spaceLabelTransformer
      space.configuration = configuration
      space.accessibilityLabel = "空格"
    }
    japaneseKeys?.setComposing(hasComposition)
    if !cursorMovement.isActive && !spaceCandidateSwipe.isActive {
      iosNativeNineKeyView?.setSpaceCursorTitle(nil)
    }
  }

  /// 空格键上的麦克风线框图标，尺寸取 Android 的 `SpaceKeyFace.MIC_DP`。
  private static let spaceMicSide: CGFloat = 22
  /// 空格键上麦克风与短名之间、以及键面两侧的留白，取 Android 的 `SpaceKeyFace.GAP_DP`。
  private static let spaceLabelGap: CGFloat = 4

  /// 空格键的标签：13pt，与字母一样固定字号。
  private static let spaceLabelTransformer = UIConfigurationTextAttributesTransformer { attributes in
    var attributes = attributes
    attributes.font = .systemFont(ofSize: 13)
    return attributes
  }

  private func updateReturnKey() {
    let title: String
    let returnKeyType = textDocumentProxy.returnKeyType ?? .default
    if !isChineseMode {
      switch returnKeyType {
      case .default:
        title = "return"
      case .go:
        title = "go"
      case .google, .search, .yahoo:
        title = "search"
      case .join:
        title = "join"
      case .next:
        title = "next"
      case .route:
        title = "route"
      case .send:
        title = "send"
      case .done:
        title = "done"
      case .emergencyCall:
        title = "emergency"
      case .continue:
        title = "continue"
      @unknown default:
        title = "return"
      }
    } else {
      switch returnKeyType {
      case .default:
        title = "换行"
      case .go:
        title = "前往"
      case .google, .search, .yahoo:
        title = "搜索"
      case .join:
        title = "加入"
      case .next:
        title = "下一项"
      case .route:
        title = "路线"
      case .send:
        title = "发送"
      case .done:
        title = "完成"
      case .emergencyCall:
        title = "紧急呼叫"
      case .continue:
        title = "继续"
      @unknown default:
        title = "换行"
      }
    }

    // 回车上屏正在组的内容而不是执行输入框的动作，所以键面要写明。韩语音节和越南语单词已经是正文：回车上屏它们后仍执行输入框的动作，所以键面保留输入框给的名字，除非音节的汉字列表打开着，那时回车只选汉字。注音转换结果只由回车上屏，与大千键盘一样，所以那里显示确认。藏文也一样：回车只上屏转出的藏文、不加音节点，运行时以已处理返回，不换行，所以显示确认。
    let confirms = hasComposition && (!returnKeepsFieldAction || koreanHanjaListOpen)
    let shownTitle = !confirms ? title : inputScheme.isJapanese ? "確定" : "确认"
    if var configuration = japaneseReturnButton?.configuration {
      let japaneseTitle = hasComposition ? "確定" : "改行"
      if configuration.title != japaneseTitle {
        configuration.title = japaneseTitle
        japaneseReturnButton?.configuration = configuration
        japaneseReturnButton?.accessibilityLabel = japaneseTitle
      }
    }
    // 中文默认回车画图标，英文模式下按 iOS 原生显示 `return`（及对应的英文动作名）；输入框指明了动作的保留文字，那是宿主要求这个键显示的。
    // iOS 原生九键在搜索类输入框（未组字确认态）里与系统原生一致，用放大镜图标替代「搜索」文字。
    let defaultImage = isChineseMode && !confirms && returnKeyType == .default ? Self.returnIcon : nil
    let searchTypes: [UIReturnKeyType] = [.search, .google, .yahoo]
    for enter in returnKeys {
      let enterImage: UIImage?
      if enter === iosNativeNineKeyView?.returnButton, !confirms, searchTypes.contains(returnKeyType) {
        enterImage = Self.searchReturnIcon
      } else {
        enterImage = defaultImage
      }
      let face = enterImage == nil ? shownTitle : nil
      // 每次宿主文字变化都会走到这里，键面没变就不重写配置，免得每次按键都给两个回车键重新布局。确认字样只在组字时出现，所以标题和图标相同时字体变换也相同；Lokey 字号/字重由下方 `styleReturnKey` 统一同步。
      if var configuration = enter.configuration, configuration.title != face || configuration.image !== enterImage {
        configuration.title = face
        configuration.image = enterImage
        configuration.titleTextAttributesTransformer = confirms ? Self.returnConfirmTransformer : Self.returnTitleTransformer
        UIView.performWithoutAnimation {
          enter.configuration = configuration
          enter.layoutIfNeeded()
        }
        appliedReturnFontState = nil
      }
      if enter.accessibilityLabel != shownTitle { enter.accessibilityLabel = shownTitle }
    }
    styleReturnKey()
  }

  private static let returnIconSide: CGFloat = 22
  /// 回车图标对齐 KeyboardKit / iOS 原生 SF Symbols（`return.left`）；模板图，颜色跟按键前景色走。
  private static let returnIcon: UIImage =
    UIImage(systemName: "return.left", withConfiguration: UIImage.SymbolConfiguration(pointSize: 18, weight: .regular))
    ?? KeyboardIcon.returnKey.image(pointSize: returnIconSide)
  /// iOS 原生十键搜索框下的放大镜图标。
  private static let searchReturnIcon: UIImage =
    UIImage(systemName: "magnifyingglass", withConfiguration: UIImage.SymbolConfiguration(pointSize: 20, weight: .regular))
    ?? returnIcon

  /// 组字中显示的确认：16pt semibold。
  private static let returnConfirmTransformer = UIConfigurationTextAttributesTransformer { attributes in
    var attributes = attributes
    attributes.font = .systemFont(ofSize: 16, weight: .semibold)
    return attributes
  }

  /// 输入框的动作词（发送、搜索……），与功能键一致使用 16pt regular。
  private static let returnTitleTransformer = UIConfigurationTextAttributesTransformer { attributes in
    var attributes = attributes
    attributes.font = .systemFont(ofSize: 16, weight: .regular)
    return attributes
  }

  /// Lokey 回车文字键常态/禁用态（搜索、发送、换行、return）：16.5pt regular（`0x1001bf1d4`）。
  private static let lokeyReturnTitleTransformer = UIConfigurationTextAttributesTransformer { attributes in
    var attributes = attributes
    attributes.font = .systemFont(ofSize: LokeyVisualStyle.returnTitleFontSize, weight: .regular)
    return attributes
  }

  /// Lokey 回车文字键蓝色主动作/组字确认态：16.5pt medium（`0x1001bf1d4`）。
  private static let lokeyReturnAccentTransformer = UIConfigurationTextAttributesTransformer { attributes in
    var attributes = attributes
    attributes.font = .systemFont(ofSize: LokeyVisualStyle.returnTitleFontSize, weight: .medium)
    return attributes
  }

  /// Whether Return commits the open composition and then still does the field's action: Korean and Vietnamese, whose runtime answers the commit unhandled.
  private var returnKeepsFieldAction: Bool {
    isChineseMode && (inputScheme.isKorean || inputScheme.isVietnamese)
  }

  /// 原生皮肤在未组字且宿主为 `.default` 换行时回归普通功能键底色，只有主动作或组字「确认」态才着动作蓝；非原生皮肤沿用设计稿全态强调色。
  private func styleReturnKey() {
    let skin = activeSkin
    guard skin.design == nil else { return }
    let lokeyVisual = usesLokeyKeycapStyle
    let returnKeyType = textDocumentProxy.returnKeyType ?? .default
    let autoEnables = textDocumentProxy.enablesReturnKeyAutomatically ?? false
    let hasText = textDocumentProxy.hasText
    let confirms = hasComposition && (!returnKeepsFieldAction || koreanHanjaListOpen)
    let lokeyReturnDisabled = lokeyVisual && !confirms && returnKeyType != .default && autoEnables && !hasText
    let usesAccent = ReturnKeyStylePolicy.usesActionAccent(
      isNativeSkin: skin.isNative || lokeyVisual,
      confirmsComposition: confirms,
      returnKeyType: returnKeyType,
      enablesReturnKeyAutomatically: autoEnables,
      hasText: hasText)
    let accentBackground = lokeyVisual
      ? LokeyVisualStyle.actionBackground.resolvedColor(with: traitCollection)
      : skin.actionBackground
    let accentForeground = lokeyVisual ? LokeyVisualStyle.actionForeground : skin.actionForeground
    let lokeyIdleBackground = (lokeyReturnDisabled ? LokeyVisualStyle.disabledKeyFill : LokeyVisualStyle.keyFill)
      .resolvedColor(with: traitCollection)
    let lokeyIdleForeground = (lokeyReturnDisabled ? LokeyVisualStyle.disabledForeground : LokeyVisualStyle.foreground)
      .resolvedColor(with: traitCollection)
    let foreground = usesAccent
      ? accentForeground
      : (lokeyVisual ? lokeyIdleForeground : skin.keyForeground)
    let fontState = ReturnFontState(lokey: lokeyVisual, accented: usesAccent, confirms: confirms)
    let fontChanged = appliedReturnFontState != fontState
    appliedReturnFontState = fontState
    let targetTransformer = lokeyVisual
      ? (usesAccent ? Self.lokeyReturnAccentTransformer : Self.lokeyReturnTitleTransformer)
      : (confirms ? Self.returnConfirmTransformer : Self.returnTitleTransformer)
    for enter in returnKeys {
      let idleBackground = enter === iosNativeNineKeyView?.returnButton
        ? skin.keyBackground
        : (lokeyVisual ? lokeyIdleBackground : skin.functionKeyBackground)
      let enterBackground = usesAccent ? accentBackground : idleBackground
      let updatesFont = fontChanged && enter !== iosNativeNineKeyView?.returnButton
      guard var configuration = enter.configuration,
            updatesFont || configuration.background.backgroundColor != enterBackground || configuration.baseForegroundColor != foreground
      else { continue }
      configuration.background.backgroundColor = enterBackground
      configuration.baseForegroundColor = foreground
      if updatesFont {
        configuration.titleTextAttributesTransformer = targetTransformer
      }
      if enter === iosNativeNineKeyView?.returnButton {
        configuration.cornerStyle = .fixed
        configuration.background.cornerRadius = skin.design == nil ? IOSNativeNineKeyView.nativeCornerRadius : skin.cornerRadius
      }
      UIView.performWithoutAnimation {
        enter.configuration = configuration
        enter.layoutIfNeeded()
      }
    }
  }

  /// 底行的回车、iPad 第二排字母上的回车（`TabletLetterLayout`）、九键「右侧大回车」和「iOS 原生」的回车；同一时间只显示其中一个，键面相同。
  private var returnKeys: [UIButton] {
    [enterButton, tabletReturnKey, tallReturnKey, iosNativeNineKeyView?.returnButton].compactMap { $0 }
  }

  private func applyLearningPreferences(force: Bool = false, deferPronunciationDiskCheck: Bool = false) {
    let nativeMode: MetasequoiaFrequencyAdjustmentMode
    switch FrequencyAdjustmentPreference.mode {
    case .disabled: nativeMode = .disabled
    case .pin: nativeMode = .pin
    case .halve: nativeMode = .halve
    case .linear: nativeMode = .linear
    case .promote: nativeMode = .promote
    }
    var mode = nativeMode
    var triggerCount = FrequencyAdjustmentPreference.triggerCount
    var linearStep = FrequencyAdjustmentPreference.linearStep
    // The shared PreferencesStore is the canonical source; the App Group copy only stands in until the first document reload.
    if let frequency = session.sharedPreferences?["frequency"] as? [String: Any] {
      switch frequency["mode"] as? String {
      case "pin": mode = .pin
      case "halve": mode = .halve
      case "linear": mode = .linear
      case "promote": mode = .promote
      case "disabled": mode = .disabled
      default: break
      }
      if let value = Self.sharedPreferenceInt(frequency["trigger_count"], range: FrequencyAdjustmentPreference.countRange) {
        triggerCount = value
      }
      if let value = Self.sharedPreferenceInt(frequency["linear_step"], range: FrequencyAdjustmentPreference.countRange) {
        linearStep = value
      }
    }
    let learningEnabled = DictionaryLearningPreference.enabled && !incognito
    let privateSession = privacyGate.privateSession
    let nextState = AppliedLearningState(
      mode: mode, triggerCount: triggerCount, linearStep: linearStep,
      learningEnabled: learningEnabled, privateSession: privateSession)
    if force || appliedLearningState != nextState {
      appliedLearningState = nextState
      _ = session.setFrequencyAdjustmentMode(
        mode, triggerCount: triggerCount, linearStep: linearStep)
      // 隐私模式开着的整段时间里词库不从输入内容学习，不管学习开关怎么设。会话同时标成隐私会话（Android 的 `markPrivateSession`），运行时不记选词位置和上屏效率。
      _ = session.setLearningEnabled(learningEnabled)
      session.setPrivateSession(privateSession)
    }
    let fuzzyRules = FuzzyPinyinPreference.settings(in: session.sharedPreferences)?.bits ?? 0
    if session.fuzzyPinyinRulesApplied != fuzzyRules {
      _ = session.setFuzzyPinyinRules(fuzzyRules)
    }
    applyCandidateGlossLayout(forcePronunciationCheck: force && !deferPronunciationDiskCheck)
  }

  private func currentGlossLines() -> Int {
    Self.stripGlossLines(scheme: inputScheme, fullAccess: hasFullAccess, onlineRoute: translationRoute != .none,
                         offline: offlineGlossLanguages)
      + (pronunciationLineShown ? 1 : 0)
  }

  /// 候选下面要不要为读音单独留一行：开关打开、英文表或主目标语言的读音表在，而且是走释义的方案（`glossesCandidates`）。按设置而不是按读音到没到来留，顶栏高度在打字时不变。
  private var pronunciationLineShown: Bool {
    CandidatePronunciationPreference.enabled && candidatePronunciationTableInstalled && glossesCandidates
  }

  private func refreshPronunciationTable(force: Bool = false) {
    let enabled = CandidatePronunciationPreference.enabled
    let languageCode = CandidateTranslationPreference.primary.code.lowercased()
    let key = PronunciationTableCheckKey(enabled: enabled, languageCode: languageCode)
    if !force && checkedPronunciationTableKey == key { return }
    checkedPronunciationTableKey = key
    let installed = enabled && CandidatePronunciationPreference.tableInstalled(
      resources: session.candidateGlossResources(), stateRoot: MetasequoiaInputSessionBridge.sharedStateDirectory,
      language: languageCode)
    guard installed != candidatePronunciationTableInstalled else { return }
    candidatePronunciationTableInstalled = installed
    invalidateCandidatePronunciations()
  }

  /// 精简版已移除候选读音标注，无需后台探测离线读音词典。
  private func refreshPronunciationTableAsync() {
    if candidatePronunciationTableInstalled {
      candidatePronunciationTableInstalled = false
      invalidateCandidatePronunciations()
      applyCandidateGlossLayout()
    }
  }

  private func invalidateCandidatePronunciations() {
    candidatePronunciationEpoch &+= 1
    candidatePronunciations = [:]
    candidatePronunciationsPending = []
  }

  /// 一个候选查读音用的键：英文候选是它本身，中文候选是画出来的释义，按它的语言读。
  private func pronunciationLookupText(word: String, readingGloss: (language: String, gloss: String?)?) -> String? {
    CandidatePronunciationModel.lookupText(candidate: word, gloss: readingGloss?.gloss,
                                           language: readingGloss?.language ?? "en")
  }

  /// 读音跟着的那一行释义和它的语言（小写代码）：主目标语言那一行；释义关着时为 nil。触屏键盘只画主目标语言一行释义（`CandidateTranslationPreference.secondary` 恒为 nil），`refreshPronunciationTable` 和设置页的「离线外语读音词典」也按主目标语言判断，三处必须是同一种语言。
  private func readingGloss(word: String, offline: String, source: Int, translated: Bool) -> (language: String, gloss: String?)? {
    guard CandidateGlossPreference.enabled, !CandidateTranslationStore.sourceGetsNoGloss(source) else { return nil }
    let language = CandidateTranslationPreference.primary
    return (language.code.lowercased(), gloss(word: word, language: language, offline: offline, translated: translated))
  }

  /// 已缓存的音标；还没查过的文字记进 `missing`，由调用方一并交给 `requestCandidatePronunciations`。
  private func cachedPronunciation(_ text: String?, missing: inout [String]) -> String {
    guard let text else { return "" }
    if let reading = candidatePronunciations[text] { return reading }
    if !candidatePronunciationsPending.contains(text) { missing.append(text) }
    return ""
  }

  /// 在释义工作队列上查还没缓存的音标，回答回到主线程后重画候选条和展开网格。表在本机，查询不联网；失败只是不画音标，不影响输入，也不记录查询的文字。
  private func requestCandidatePronunciations(_ texts: [String]) {
    guard pronunciationLineShown, let resources = session.candidateGlossResources(), !resources.isEmpty else { return }
    var batch: [String] = []
    for text in texts where candidatePronunciations[text] == nil && !candidatePronunciationsPending.contains(text)
      && !batch.contains(text) {
      batch.append(text)
      if batch.count >= CandidatePronunciationModel.maxItems { break }
    }
    guard !batch.isEmpty, let request = try? CandidatePronunciationModel.request(
      keys: batch, supplementaryResources: CandidatePronunciationPreference.supplementaryResources(
        stateRoot: MetasequoiaInputSessionBridge.sharedStateDirectory)) else { return }
    candidatePronunciationsPending.formUnion(batch)
    let epoch = candidatePronunciationEpoch
    candidateGlossQueue.async { [weak self] in
      let readings = (try? MetasequoiaInputSessionBridge.candidatePronunciations(request: request, resources: resources))
        .flatMap { try? CandidatePronunciationModel.decode($0) }
      DispatchQueue.main.async { [weak self] in
        guard let self, self.candidatePronunciationEpoch == epoch else { return }
        self.candidatePronunciationsPending.subtract(batch)
        // 整份失败时不缓存，下一次重画再查；成功时查不到的文字记作 ""，不再重复查。
        guard let readings else { return }
        if self.candidatePronunciations.count + batch.count > CandidatePronunciationModel.maxItems * 8 {
          self.candidatePronunciations = [:]
        }
        for text in batch { self.candidatePronunciations[text] = readings[text] ?? "" }
        guard batch.contains(where: { !(readings[$0] ?? "").isEmpty }) else { return }
        self.renderCandidateStrip()
        if self.candidatePanel != nil { self.refreshCandidatePanelAnnotations() }
      }
    }
  }

  /// Whether the shared gloss path serves this scheme's candidates: Chinese ones, and the Hanja rows of the Korean scheme. Japanese is left out, as the Engine's translation query leaves it out.
  private var glossesCandidates: Bool { inputScheme.writesChinese || inputScheme.isKorean }

  private var offlineGlossLanguages: Set<String> {
    guard let resources = session.candidateGlossResources() else { return [] }
    if let installed = offlineGlossInstalled, installed.resources == resources { return installed.languages }
    let languages = CandidateTranslationPreference.offlineGlossLanguages(resources: resources)
    offlineGlossInstalled = (resources, languages)
    return languages
  }

  /// 当前输入状态是否关闭输入框内未确认拼音（不写入 `markedText`，改为在候选词上方独立拼音行展示）：
  /// 14/18 键，以及非就地组字、非日语、非本地模式的中文输入（含 26 键与九键）均不在宿主输入框内插入未确认拼音。
  private var suppressesInlineComposition: Bool {
    if typesLetterGrid { return true }
    guard isChineseMode, !isInLocalMode, !inputScheme.composesInPlace, !inputScheme.isJapanese else { return false }
    return true
  }

  /// 候选词上方独立拼音行当前应当展示的未确认拼音读音（含滑行实时预览读音）。
  private var topBarComposingReading: String {
    if !activeGlidePreviewWords.isEmpty {
      return activeGlideLivePreview?.reading ?? ""
    }
    guard hasComposition else { return "" }
    return visibleCaretSpelling.map { visiblePhrasePrefix + $0 } ?? visiblePreedit
  }

  /// 当前方案与按键样式是否属于「iOS 原生」九键（仅该模式下在组字时于候选词上方展示可选拼音条）。
  private var usesNativeNineKeyTopSpellingRow: Bool {
    inputScheme == .nineKey && activeKeyLayoutStyle.nineKey == .iosNative
  }

  /// iOS 原生九键当前已点选锁定的拼音合并展示文本（显示在候选拼音栏最左侧的同一个选中气泡内，音节间以 `'` 分词，如 `pin`、`pin'yin`、`w'x`）。
  private var currentNativeNineKeyLockedBubbleText: String {
    guard inputScheme == .nineKey && activeKeyLayoutStyle.nineKey == .iosNative else { return "" }
    let lastChosenIsLetter = lastChosenNineKeySpelling.map { NineKeySpellingCyclePolicy.isLetter($0.spelling) } ?? false
    let isBrowsing = lastChosenNineKeySpelling?.isBrowsing == true
    return NineKeySpellingCyclePolicy.lockedBubbleText(
      phrasePrefix: visiblePhrasePrefix,
      preedit: currentNineKeyPreedit,
      editingText: currentNineKeyEditingText,
      lastChosenIsLetter: lastChosenIsLetter,
      isBrowsing: isBrowsing
    )
  }

  /// iOS 原生九键组字态在上方候选拼音行里展示「最左侧已选拼音合并气泡 + 右侧剩余待选候选拼音」；
  /// 展开候选面板、滑行实时预览、切到数字/符号层、英文模式、快捷标点或显示诊断提示时隐藏内容。
  private var showsNativeNineKeyTopSpellingBar: Bool {
    usesNativeNineKeyTopSpellingRow
      && stripShowsCandidates
      && hasComposition
      && isChineseMode
      && !showsSymbols
      && !isInLocalMode
      && candidatePanel == nil
      && activeGlidePreviewWords.isEmpty
      && visibleDiagnostic == nil
      && nineKeyQuickSymbols.isEmpty
      && (!currentNineKeySpellings.isEmpty || !currentNativeNineKeyLockedBubbleText.isEmpty)
  }

  /// 26 键中文输入（含滑行实时预览）及 iOS 原生九键滑行实时预览态：
  /// 在候选词上方动态展开 `28pt` 拼音预览行展示当前未确认拼音；九键常规打字使用待选拼音条与已选输入框预编辑，不走纯文本预览行。
  private var showsTopBarPinyinPreview: Bool {
    guard !separateReadingRow,
          stripShowsCandidates,
          !nineKeyPanelUsesTopBarSpellings,
          !showsSymbols,
          visibleDiagnostic == nil,
          nineKeyQuickSymbols.isEmpty,
          !showsNativeNineKeyTopSpellingBar,
          !(inputScheme.isMandarinNineKey && !usesNativeNineKeyTopSpellingRow) else {
      return false
    }
    if !activeGlidePreviewWords.isEmpty {
      return (usesNativeNineKeyTopSpellingRow || (isChineseMode && !isInLocalMode && !inputScheme.isJapanese))
        && !(activeGlideLivePreview?.reading.isEmpty ?? true)
    }
    return hasComposition && !inputScheme.isMandarinNineKey && suppressesInlineComposition && !topBarComposingReading.isEmpty
  }

  /// 当前方案与按键样式是否在顶栏常驻预留顶部拼音带空间（`26pt` 拼音行 + `6pt` 行距 = `32pt`，按方案与样式判断，空闲、组字、中英文与 123 切换全程高度恒定、按键不跳动）：
  /// - iOS 原生九键（总裸高 `293pt`，键高保持 `49pt`）；
  /// - 26 键中文方案（全拼、双拼、五笔、粤拼等，总裸高 `294.5pt`，键高保持 `45pt`）；
  /// - 排除已有独立读音行的 14/18 键、已有左侧拼音栏的标准九键、以及就地组字/日语/笔画/手写/藏文方案。
  private var reservesTopPinyinRow: Bool {
    if usesNativeNineKeyTopSpellingRow { return true }
    guard !separateReadingRow,
          !inputScheme.isMandarinNineKey,
          !inputScheme.composesInPlace,
          !inputScheme.isJapanese,
          !inputScheme.isStroke,
          inputScheme != .handwriting,
          !inputScheme.isTibetan else {
      return false
    }
    return true
  }

  /// 候选词上方独立拼音行当前是否实际需要展示内容（空闲、联想与展开面板时隐藏内容与分割线，但 `reservesTopPinyinRow` 模式仍保留 `26pt + 6pt` 占位使按键零跳动）。
  private var showsNativeNineKeyTopSpellingRow: Bool {
    showsNativeNineKeyTopSpellingBar || showsTopBarPinyinPreview
  }

  private var currentTopRowHeight: CGFloat {
    Self.topRowHeight(
      glossLines: glossLineCount, candidateScale: candidateFontScale, preeditScale: preeditFontScale,
      separateReadingRow: separateReadingRow, barScale: candidateBarScale)
    + (reservesTopPinyinRow ? Self.nativeNineKeyTopSpellingReservedHeight(barScale: candidateBarScale) : 0)
  }

  /// 计算指定 `hostTopPadding` 下实际生效的顶部拼音行高度（pt）：
  /// 当 17 pt 顶部带超出候选栏保底（31 pt）的扣减余量时，由常驻拼音行分摊剩余扣减，确保 0 pt 与 17 pt 下总高恒定且独立 `6pt` 行距不缩水。
  private func effectiveNativeTopSpellingRowHeight(forHostTopPadding hostTopPadding: CGFloat) -> CGFloat {
    guard reservesTopPinyinRow else { return 0 }
    let raw = Self.nativeNineKeyTopSpellingRowHeight(barScale: candidateBarScale)
    let nominalBaseTopBar: CGFloat
    let savedTopInset: CGFloat
    if lokeyStyleActive && usesPhoneCompactKeyHeight {
      nominalBaseTopBar = currentLokeyMetrics.baseTopBarHeight
      savedTopInset = 0
    } else if iosNativeNineKeyHeightActive {
      nominalBaseTopBar = Self.topRowHeight(glossLines: 0)
      savedTopInset = hostTopPadding > 0 ? 2 : 0
    } else {
      nominalBaseTopBar = Self.topRowHeight(glossLines: 0)
      savedTopInset = hostTopPadding > 0 ? formFactor.padding(landscape: isLandscape, largeScreen: phonePaddingLargeScreen).top : 0
    }
    let reduction = LokeyLayoutMetrics.topPinyinRowReduction(
      hostTopPadding: hostTopPadding,
      nominalBaseTopBar: nominalBaseTopBar,
      savedTopInset: savedTopInset,
      topPinyinRowHeight: raw
    )
    return max(0, raw - reduction)
  }

  private var currentNativeTopSpellingRowHeight: CGFloat {
    effectiveNativeTopSpellingRowHeight(forHostTopPadding: measuredHostTopPadding)
  }

  /// 顶部候选拼音行与下方候选词行之间当前生效的独立行距（仅预留顶部拼音带且未展开九键顶栏面板时生效）。
  private var currentNativeTopSpellingRowGap: CGFloat {
    (reservesTopPinyinRow && !nineKeyPanelUsesTopBarSpellings)
      ? Self.nativeNineKeyTopSpellingRowGap(barScale: candidateBarScale)
      : 0
  }

  /// 同步顶部拼音行高度、行距及细分割线中线约束，返回是否有任意约束发生变化。
  @discardableResult
  private func syncNativeTopSpellingBandConstraints() -> Bool {
    let activeBand = reservesTopPinyinRow && !nineKeyPanelUsesTopBarSpellings
    let targetSpelling: CGFloat = activeBand ? currentNativeTopSpellingRowHeight : 0
    let targetGap: CGFloat = activeBand ? currentNativeTopSpellingRowGap : 0
    let targetDividerCenter: CGFloat = targetGap * 0.5
    var changed = false
    if let spellingHeight = nativeNineKeyTopSpellingHeightConstraint, abs(spellingHeight.constant - targetSpelling) > 0.01 {
      spellingHeight.constant = targetSpelling
      changed = true
    }
    if let contentGap = nativeNineKeyTopSpellingContentGapConstraint, abs(contentGap.constant - targetGap) > 0.01 {
      contentGap.constant = targetGap
      changed = true
    }
    if let compositionGap = nativeNineKeyTopSpellingCompositionGapConstraint, abs(compositionGap.constant - targetGap) > 0.01 {
      compositionGap.constant = targetGap
      changed = true
    }
    if let dividerCenter = nativeNineKeyTopSpellingDividerCenterConstraint, abs(dividerCenter.constant - targetDividerCenter) > 0.01 {
      dividerCenter.constant = targetDividerCenter
      changed = true
    }
    return changed
  }

  /// 同步顶栏总高度与常驻拼音带高度/行距约束。
  private func syncTopRowAndSpellingHeights() {
    if let topHeight = topRowHeightConstraint, abs(topHeight.constant - shownTopRowHeight) > 0.01 {
      topHeight.constant = shownTopRowHeight
    }
    syncNativeTopSpellingBandConstraints()
  }

  /// 实际画出的顶栏高度：iOS 26/27 竖屏下对 26 键与 9 键等所有模式统一扣减宿主顶部圆角留白（保底 31pt）并保留释义/缩放增量，
  /// 常驻拼音行在候选行触底后继续分摊剩余顶部带扣减量。
  private var shownTopRowHeight: CGFloat {
    let base = currentTopRowHeight
    let standard = Self.topRowHeight(glossLines: 0)
    let topPinyin = reservesTopPinyinRow ? Self.nativeNineKeyTopSpellingRowHeight(barScale: candidateBarScale) : 0
    if lokeyStyleActive && usesPhoneCompactKeyHeight {
      return LokeyLayoutMetrics.effectiveTopRowHeight(
        baseTopRow: base,
        standardTopRow: standard,
        metrics: currentLokeyMetrics,
        hostTopPadding: measuredHostTopPadding,
        topPinyinRowHeight: topPinyin
      )
    }
    let savedTopInset: CGFloat = measuredHostTopPadding > 0
      ? (iosNativeNineKeyHeightActive ? 2 : formFactor.padding(landscape: isLandscape, largeScreen: phonePaddingLargeScreen).top)
      : 0
    return LokeyLayoutMetrics.compactGeneralTopRowHeight(
      baseTopRow: base,
      standardTopRow: standard,
      hostTopPadding: measuredHostTopPadding,
      savedTopInset: savedTopInset,
      topPinyinRowHeight: topPinyin
    )
  }

  /// 读本机的工具栏设置；工具栏和顶栏在下一次 `updateShortcutButtons` 和 `renderCandidateStrip` 时跟着更新。
  private func readToolbarPreferences() {
    toolbarPhrases = TouchToolbarLocalPreference.phrases
    toolbarScheme = TouchToolbarLocalPreference.scheme
    toolbarLanguage = TouchToolbarLocalPreference.language
    toolbarHidden = TouchToolbarLocalPreference.hidden
  }

  /// 释义行数、候选和编码字号以及「候选栏大小」都决定顶栏有多高，所以在这里一起应用。
  private func applyCandidateGlossLayout(forcePronunciationCheck: Bool = false) {
    refreshPronunciationTable(force: forcePronunciationCheck)
    let lines = currentGlossLines()
    let tablet = formFactor == .tablet
    // 「候选栏大小」连同字号一起缩放候选栏（#10137），皮肤显式指定缩放倍数时优先采用皮肤值，切回无覆盖皮肤自动还原全局设置。
    let barScale = activeSkin.design?.candidateBarScale.map { CGFloat($0) }
      ?? CandidateFontPreference.barScale(in: session.sharedPreferences)
    let candidateScale = CandidateFontPreference.candidateScale(in: session.sharedPreferences, tablet: tablet) * barScale
    let preeditScale = CandidateFontPreference.preeditScale(in: session.sharedPreferences, tablet: tablet) * barScale
    let families = CandidateFontPreference.families(in: session.sharedPreferences)
    guard lines != glossLineCount || candidateScale != candidateFontScale
      || preeditScale != preeditFontScale || barScale != candidateBarScale
      || families != candidateFontFamilies else { return }
    candidateFontFamilies = families
    candidateBarScale = barScale
    for constraint in candidateChipHeightConstraints {
      constraint.constant = Self.candidateChipMinimumSize.height * barScale
    }
    glossLineCount = lines
    if preeditScale != preeditFontScale {
      preeditFontScale = preeditScale
      preeditButton.configuration?.titleTextAttributesTransformer = Self.preeditTransformer(scale: preeditScale)
    }
    candidateFontScale = candidateScale
    updateCandidateCanvasMetrics()
    syncTopRowAndSpellingHeights()
    readingRowHeightConstraint?.constant = Self.readingRowHeight(preeditScale: preeditScale, barScale: barScale)
    syncTopBarCompactChrome()
    updatePreferredKeyboardHeight()
    candidateButtonStyleRevision &+= 1
    renderCandidateStrip()
  }

  private static func fontTransformer(
    _ style: UIFont.TextStyle, scale: CGFloat, families: [String] = [], weight: UIFont.Weight = .regular
  ) -> UIConfigurationTextAttributesTransformer {
    UIConfigurationTextAttributesTransformer { attributes in
      var attributes = attributes
      attributes.font = weighted(CandidateFontPreference.font(style, scale: scale, families: families), weight)
      return attributes
    }
  }

  /// 读音行上的拼写：设计稿的 12pt 乘以同步的编码字号比例，字距按设计稿的 .02em。
  static func preeditFont(scale: CGFloat) -> UIFont {
    .systemFont(ofSize: (preeditFontSize * scale).rounded())
  }

  private static func preeditTransformer(scale: CGFloat) -> UIConfigurationTextAttributesTransformer {
    UIConfigurationTextAttributesTransformer { attributes in
      var attributes = attributes
      let font = preeditFont(scale: scale)
      attributes.font = font
      attributes.uiKit.kern = font.pointSize * 0.02
      return attributes
    }
  }

  /// `font` at `weight`, keeping its family, cascade and size; the regular weight returns it untouched.
  static func weighted(_ font: UIFont, _ weight: UIFont.Weight) -> UIFont {
    guard weight != .regular else { return font }
    var traits = font.fontDescriptor.object(forKey: .traits) as? [UIFontDescriptor.TraitKey: Any] ?? [:]
    traits[.weight] = weight
    return UIFont(descriptor: font.fontDescriptor.addingAttributes([.traits: traits]), size: font.pointSize)
  }

  private func applyInputScheme() -> MetasequoiaInputSnapshot {
    switch inputScheme {
    case .nineKey: session.switchToNineKey()
    case .nineKeyShuangpin: session.switchToNineKeyShuangpin()
    case .fourteenKey: session.switchToFourteenKey()
    case .eighteenKey: session.switchToEighteenKey()
    case .ziranma, .microsoft, .shoudao: switchShuangpinLayout(profile: inputScheme.rawValue)
    case .wubi: letterGrid == .fourteenKey ? session.switchToFourteenKeyWubi() : session.switchToWubi()
    case .japanese, .japaneseNineKey: session.switchToJapanese()
    case .korean: session.switchToKorean()
    case .cantonese, .cantoneseShuangpin: session.switchToCantonese()
    case .zhuyin: session.switchToZhuyin()
    case .vietnamese: session.switchToVietnamese()
    case .tibetan: session.switchToTibetan()
    case .stroke: session.switchToStroke()
    case .handwriting: session.switchToHandwriting()
    case .quanpin: session.switch(toShuangpin: usesShuangpin)
    case .shuangpin: switchShuangpinLayout(profile: "xiaohe")
    }
  }

  /// 双拼方案按已应用的布局开 26 键、14 键或 18 键。
  private func switchShuangpinLayout(profile: String) -> MetasequoiaInputSnapshot {
    switch letterGrid {
    case .fourteenKey: session.switchToFourteenKeyShuangpin(profile: profile)
    case .eighteenKey: session.switchToEighteenKeyShuangpin(profile: profile)
    case nil: session.switch(toShuangpinProfile: profile)
    }
  }

  /// 功能菜单的「手写」：切到手写，并记下进入前的方案和中英状态；正在手写时回到记下的那个（#9703）。原先这个图块只进不出，再点一次仍停在手写上，要从方案选择离开。与 Android、鸿蒙的磁贴一样来回切换。
  ///
  /// 英文盖在手写上时键盘画的是英文，这时点图块是要手写：只退出英文，进入前记下的方案仍然有效。
  private func toggleHandwritingScheme() {
    closeKeyboardPicker()
    if isChineseMode && inputScheme == .handwriting {
      let before = schemeBeforeHandwriting
      let back = InputSchemePreference.handwritingReturn(before: before, offered: InputSchemePreference.offeredSchemes)
      let english = back == before && englishBeforeHandwriting
      selectInputScheme(back)
      if english && isChineseMode && inputScheme == back { toggleInputMode() }
      return
    }
    let previous = inputScheme
    let english = !isChineseMode
    // 与在方案选择里选手写的步骤相同。
    if !isChineseMode { toggleInputMode() }
    selectInputScheme(.handwriting)
    if previous != .handwriting && inputScheme == .handwriting {
      schemeBeforeHandwriting = previous
      englishBeforeHandwriting = english
    }
  }

  private func selectInputScheme(_ scheme: ChineseInputScheme, persistShared: Bool = true) {
    guard InputSchemePreference.offeredSchemes.contains(scheme) else { return }
    if scheme == inputScheme {
      // 当前停留在纯数字盘或符号层时，用户从方案面板点选同方案（如「拼音九键」）也应切回该方案字母层并同步分形态皮肤。
      if showsSymbols || showsMoreSymbols {
        let previousRequestedHeight = keyboardHeightConstraint?.constant ?? 0
        showsSymbols = false
        showsMoreSymbols = false
        updateKeyboardLayout()
        updateLetterCaseControls()
        if persistShared {
          topBandCoordinator?.handleRequestedHeightChanged(
            from: previousRequestedHeight,
            to: keyboardHeightConstraint?.constant ?? 0
          )
        }
      }
      return
    }
    let previousRequestedHeight = keyboardHeightConstraint?.constant ?? 0
    let previous = inputScheme
    // 换到别的方案：「手写」图块记下的方案作废，图块自己在这之后重新记。
    schemeBeforeHandwriting = nil
    playInputClick()
    let source = typingSource
    // An open Korean syllable, Zhuyin conversion or Vietnamese word is text the user already wrote, so leaving the scheme commits it; the switch below would otherwise discard it along with the marked text.
    if composesInPlace && hasComposition { render(session.finishComposition(), source: source) }
    handwritingView?.clear()
    inputScheme = scheme
    // 双拼入口必须先写选中标识，接下来的会话切换才会按双拼解释同形粤拼码。
    let savedCantoneseShuangpin = persistShared && scheme == .cantoneseShuangpin
    if savedCantoneseShuangpin && !session.setTouchKeyboardScheme(scheme, enabledSchemes: InputSchemePreference.enabledSchemes) {
      inputScheme = previous
      return
    }
    let snapshot = applyInputScheme()
    InputSchemePreference.scheme = scheme
    if persistShared && !savedCantoneseShuangpin {
      _ = session.setTouchKeyboardScheme(scheme, enabledSchemes: InputSchemePreference.enabledSchemes)
    }
    showsSymbols = false
    updateSchemeButton()
    updateLanguageModeButton()
    render(snapshot, source: source)
    updateShortcutButtons()
    // The Korean scheme reserves a line for the 훈음, so the strip height follows the scheme.
    applyCandidateGlossLayout()
    synchronizeReplyKeyboard()
    if persistShared {
      topBandCoordinator?.handleRequestedHeightChanged(
        from: previousRequestedHeight,
        to: keyboardHeightConstraint?.constant ?? 0
      )
    }
  }

  /// 工具栏「回复」按钮：面板开着就收起回到原键盘，没开就打开。
  private func toggleReplyKeyboard() {
    if replyKeyboardShown { closeReplyKeyboard() } else { openReplyKeyboard() }
  }

  private func openReplyKeyboard() {
    closeKeyboardPicker()
    closeKeyboardService()
    replyKeyboardShown = true
    synchronizeReplyKeyboard()
  }

  private func closeReplyKeyboard() {
    replyKeyboardShown = false
    synchronizeReplyKeyboard()
  }

  private func synchronizeReplyKeyboard() {
    guard replyKeyboardShown else {
      replyModel.resetResults()
      dismissReplyPanel()
      return
    }
    guard replyPanel == nil else { return }
    let panel = UIHostingController(rootView: ReplyKeyboardView(model: replyModel,
      paste: { [weak self] in
        guard let self else { return }
        guard hasFullAccess else { replyModel.status = "粘贴与 AI 需要允许完全访问"; return }
        replyModel.setText(UIPasteboard.general.string ?? "")
      }, generate: { [weak self] style in self?.generateReply(style: style) }))
    replyPanel = panel
    addChild(panel)
    panel.view.accessibilityIdentifier = "replyKeyboard"
    // 不是模态的：上方的工具栏仍可操作，它的品牌键会关掉面板。
    panel.view.accessibilityViewIsModal = false
    panel.view.translatesAutoresizingMaskIntoConstraints = false
    view.addSubview(panel.view)
    NSLayoutConstraint.activate([
      panel.view.leadingAnchor.constraint(equalTo: keyboardFrameGuide.leadingAnchor),
      panel.view.trailingAnchor.constraint(equalTo: keyboardFrameGuide.trailingAnchor),
      panel.view.topAnchor.constraint(equalTo: compositionContainer?.bottomAnchor ?? keyboardFrameGuide.topAnchor),
      panel.view.bottomAnchor.constraint(equalTo: keyboardFrameGuide.bottomAnchor)
    ])
    panel.didMove(toParent: self)
    // 回复面板盖住按键期间隐藏按键行，VoiceOver 和触摸都不会落到面板下面的按键上。
    setKeyRowsCovered(true)
    UIAccessibility.post(notification: .layoutChanged, argument: panel.view)
    updateShortcutButtons()
  }

  private func dismissReplyPanel() {
    guard let panel = replyPanel else { return }
    panel.willMove(toParent: nil)
    panel.view.removeFromSuperview()
    panel.removeFromParent()
    replyPanel = nil
    // 键区面板会替换回复面板，它自己会再次盖住按键；只有没有键区面板接手时才恢复按键行。
    if keyAreaPanel == nil { setKeyRowsCovered(false) }
    updateShortcutButtons()
  }

  private func generateReply(style: String) {
    guard hasFullAccess else { replyModel.status = "请在系统键盘设置中允许完全访问"; return }
    guard let configuration = KeyboardAIService.configuration() else {
      replyModel.status = "请在iBoard App → AI 设置中保存键盘 AI 配置"; return
    }
    guard !hasComposition, let document = KeyboardHostContext.documentIdentifier(for: textDocumentProxy) else {
      replyModel.status = "请先完成输入，再选择回复方式"; return
    }
    let context = KeyboardDocumentContext(document: document,
      before: textDocumentProxy.documentContextBeforeInput, selected: textDocumentProxy.selectedText,
      after: textDocumentProxy.documentContextAfterInput)
    let matches: () -> Bool = { [weak self] in
      guard let self, hasFullAccess, replyKeyboardShown,
            KeyboardAIService.configuration() == configuration else { return false }
      return context.matches(document: KeyboardHostContext.documentIdentifier(for: textDocumentProxy),
        before: textDocumentProxy.documentContextBeforeInput, selected: textDocumentProxy.selectedText,
        after: textDocumentProxy.documentContextAfterInput)
    }
    playInputClick()
    replyModel.generate(style: style, request: { text, prompt in
      guard matches() else { throw ServiceFailure(message: "输入位置已变化，请重试") }
      var requestConfiguration = configuration
      requestConfiguration.prompt = prompt
      let result = try await CustomServiceClient.request(kind: .ai, configuration: requestConfiguration,
        text: text, token: KeyboardAIService.token(for: configuration))
      guard matches() else { throw ServiceFailure(message: "输入位置已变化，请重试") }
      return result
    }, insert: { [weak self] result in
      guard let self, matches() else { return false }
      insertOwnText(result, source: .reply)
      // 面板贴满键区，会挡住刚插入的文字和能修改它的退格键——留在屏幕上的唯一删除键改的是粘贴进来的原文。面板自己的状态已经提示去聊天应用里确认，所以插入后它像其他选择器一样收起，回到原来的键盘；工具栏的「回复」按钮能再打开它，粘贴的原文仍保留在模型里。
      closeReplyKeyboard()
      return true
    })
  }

  private func showKeyboardAI() {
    guard hasFullAccess else { showDiagnostic("AI 需要开启键盘的“允许完全访问”。"); return }
    guard let configuration = KeyboardAIService.configuration() else {
      showDiagnostic("请在iBoard App 的 AI 设置中启用键盘 AI 并保存配置。"); return
    }
    guard !hasComposition, let document = KeyboardHostContext.documentIdentifier(for: textDocumentProxy),
          let selected = textDocumentProxy.selectedText, !selected.isEmpty, selected.count <= 10_000 else {
      showDiagnostic("请先完成输入，再选中要润色的文字（最多一万字）。"); return
    }
    closeKeyboardPicker()
    closeKeyboardService()
    let selection = KeyboardDocumentContext(document: document, before: textDocumentProxy.documentContextBeforeInput,
                                         selected: selected, after: textDocumentProxy.documentContextAfterInput)
    let matches: () -> Bool = { [weak self] in
      guard let self, hasFullAccess, servicePanel != nil else { return false }
      return selection.matches(document: KeyboardHostContext.documentIdentifier(for: textDocumentProxy),
        before: textDocumentProxy.documentContextBeforeInput, selected: textDocumentProxy.selectedText,
        after: textDocumentProxy.documentContextAfterInput)
    }
    let panel = UIHostingController(rootView: KeyboardAIView(text: selected, configuration: configuration,
      canSend: matches, insert: { [weak self] result in
        guard let self, matches(), KeyboardAIService.configuration() == configuration else { return false }
        insertOwnText(result, source: .ai)
        return true
      }, close: { [weak self] in self?.closeKeyboardService() }))
    attachServicePanel(panel)
  }

  private func showKeyboardVoice() {
    guard hasFullAccess else { showDiagnostic("语音结果需要开启键盘的“允许完全访问”。"); return }
    guard !hasComposition, !isInLocalMode else { showDiagnostic("请先完成当前输入，再插入语音结果。"); return }
    do {
      let store = VoiceTextHandoffStore()
      let entry = try store.read()
      let document = KeyboardHostContext.documentIdentifier(for: textDocumentProxy)
      let context = document.map { KeyboardDocumentContext(document: $0,
        before: textDocumentProxy.documentContextBeforeInput, selected: textDocumentProxy.selectedText,
        after: textDocumentProxy.documentContextAfterInput) }
      closeKeyboardPicker()
      closeKeyboardService()
      let panel = UIHostingController(rootView: KeyboardVoiceView(entry: entry, insert: { [weak self] in
        guard let self, hasFullAccess, servicePanel != nil, let context, let entry,
              context.matches(document: KeyboardHostContext.documentIdentifier(for: textDocumentProxy),
                before: textDocumentProxy.documentContextBeforeInput, selected: textDocumentProxy.selectedText,
                after: textDocumentProxy.documentContextAfterInput) else {
          throw ServiceFailure(message: "输入位置已变化，请关闭后重新打开语音结果。")
        }
        let text = try store.consume(entry.id)
        insertOwnText(text, source: .voice)
      }, close: { [weak self] in self?.closeKeyboardService() }, record: { [weak self] in
        guard let self else { return }
        closeKeyboardService()
        KeyboardAppLauncher.open(KeyboardAppLauncher.voiceURL, from: self)
      }))
      panel.overrideUserInterfaceStyle = KeyboardAppearancePreference.style(KeyboardAppearancePreference.voiceKey, in: session.sharedPreferences)
      attachServicePanel(panel)
    } catch { showDiagnostic(error.localizedDescription) }
  }

  @objc private func handleSpaceVoiceHold(_ hold: UILongPressGestureRecognizer) {
    if hold.state == .began {
      // 路由在按下时固定，跳到主 App 后也不把同一次长按转成光标拖动。
      spaceHoldMovesCursor = !spaceVoiceEnabled
      if !spaceHoldMovesCursor {
        countKeyPress(TypingKeyID.space)
        playInputClick(.space)
        startVoiceFromSpace(held: true, originY: hold.location(in: view).y)
      }
    }
    if spaceHoldMovesCursor {
      let location = hold.location(in: view)
      handleSpaceCursorMovement(hold.state, at: location.x, verticalPosition: location.y,
                                velocity: 0, space: hold.view as? UIButton)
    } else if let dictation = voiceDictation, let originY = voiceHoldOriginY {
      // 按住说话：松开结束，上滑超过键盘高度的四分之一后松开取消（Android 的 `VoiceHoldPolicy`）。
      switch hold.state {
      case .changed:
        voicePanel?.setCancelling(Self.voiceHoldCancels(originY: originY, y: hold.location(in: view).y,
                                                        height: view.bounds.height))
      case .ended:
        voiceHoldOriginY = nil
        if voicePanel?.isCancelling == true { closeKeyboardPicker() } else { dictation.finish() }
      case .cancelled, .failed:
        closeKeyboardPicker()
      default:
        break
      }
    }
    if [.ended, .cancelled, .failed].contains(hold.state) { spaceHoldMovesCursor = false }
  }

  /// 对应 Android 的 `VoiceHoldPolicy.CANCEL_ZONE_FRACTION`。
  static let voiceCancelFraction: CGFloat = 0.25

  /// 按住说话时手指从按下处上滑超过键盘高度的四分之一就进入取消区。
  static func voiceHoldCancels(originY: CGFloat, y: CGFloat, height: CGFloat) -> Bool {
    originY - y > height * voiceCancelFraction
  }

  /// 长按空格说话。键盘扩展不能录音，录音识别由后台的主 App 做（`VoiceSessionService`）：会话开着时在键区显示聆听界面并开始听写，结果回来直接上屏；会话还没开或已经过期时打开 App 开启它，用户回来再按住空格。`held` 为假时由工具栏、功能菜单或读屏操作开始听写，点「说完了」结束；App 用本地模型识别时还会在出字后停顿「本地停顿时间」那么久自己结束（#10310）。
  private func startVoiceFromSpace(held: Bool, originY: CGFloat? = nil) {
    guard hasFullAccess else {
      showDiagnostic("语音输入需要开启键盘的“允许完全访问”。")
      renderCandidateStrip()
      return
    }
    guard voiceInsertionReady else { return }
    closeKeyboardService()
    closeKeyboardPicker()
    let dictation = KeyboardVoiceDictation()
    guard dictation.sessionAvailable else {
      openVoiceSession()
      return
    }
    voiceDictationContext = KeyboardHostContext.documentIdentifier(for: textDocumentProxy).map {
      KeyboardDocumentContext(document: $0, before: textDocumentProxy.documentContextBeforeInput,
                              selected: textDocumentProxy.selectedText, after: textDocumentProxy.documentContextAfterInput)
    }
    voiceDictationPunctuation = VoicePunctuation.mode(session.sharedPreferences ?? MetasequoiaInputSessionBridge.loadSharedPreferences())
    voiceHoldOriginY = held ? originY : nil
    let panel = KeyboardVoicePanelView(dictationHeld: held, skin: KeyboardTheme.current)
    panel.onCancel = { [weak self] in self?.closeKeyboardPicker() }
    panel.onFinish = { [weak self] in self?.voiceDictation?.finish() }
    dictation.onEvent = { [weak self] event in self?.handleVoiceDictation(event) }
    voiceDictation = dictation
    voicePanel = panel
    // 按着的手指属于空格键，面板盖住键区时不能让这一行停止接收触摸，否则松开和上滑都收不到。
    installPanel(panel, keepsKeyTouches: held)
    dictation.start(held: held)
  }

  /// 打开 App 的语音会话页。打不开时说明原因，不让长按空格看起来毫无反应。
  private func openVoiceSession() {
    KeyboardAppLauncher.open(KeyboardAppLauncher.voiceSessionURL, from: self) { [weak self] opened in
      guard !opened else { return }
      DispatchQueue.main.async {
        self?.showDiagnostic("未能打开 iBoard，请手动打开iBoard App 开启语音。")
        self?.renderCandidateStrip()
      }
    }
  }

  private func handleVoiceDictation(_ event: KeyboardVoiceDictation.Event) {
    switch event {
    case .listening(let text):
      voicePanel?.showListening(text)
    case .level(let level):
      voicePanel?.setLevel(level)
    case .endsOnPause:
      voicePanel?.showEndsOnPause()
    case .recognizing(let text, let message):
      voicePanel?.showRecognizing(text: text, message: message)
    case .finished(let text):
      let context = voiceDictationContext
      let punctuation = voiceDictationPunctuation
      endVoiceDictation()
      insertVoiceResult(text, context: context, punctuation: punctuation)
    case .failed(let message, let reopensSession):
      endVoiceDictation()
      showDiagnostic(message)
      renderCandidateStrip()
      if reopensSession { openVoiceSession() }
    }
  }

  /// 听写已经结束：收起面板，不再向 App 发取消。
  private func endVoiceDictation() {
    voiceDictation = nil
    voiceDictationContext = nil
    voiceDictationPunctuation = VoicePunctuation.auto
    voiceHoldOriginY = nil
    closeKeyboardPicker()
  }

  /// 输入位置还和听写开始时一样就直接上屏；变了就把结果留在语音交接里，可以在功能菜单的「语音结果」里插入（Android 留在语音结果面板里）。所有识别服务和 App 里的润色都在这之前结束，语音标点在这里处理一次，直接上屏的和存进语音交接的都是处理后的文字，领取语音结果时不再处理；只剩标点时与 Android 一样提示没有识别到文字。
  private func insertVoiceResult(_ recognized: String, context: KeyboardDocumentContext?, punctuation: String) {
    guard let text = VoicePunctuation.finalText(recognized, mode: punctuation) else {
      showDiagnostic("没有识别到文字")
      renderCandidateStrip()
      return
    }
    guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
      showDiagnostic("没有听到内容，请靠近麦克风再试。")
      renderCandidateStrip()
      return
    }
    if hasFullAccess, voiceInsertionReady, let context,
       context.matches(document: KeyboardHostContext.documentIdentifier(for: textDocumentProxy),
                       before: textDocumentProxy.documentContextBeforeInput, selected: textDocumentProxy.selectedText,
                       after: textDocumentProxy.documentContextAfterInput) {
      insertOwnText(text, source: .voice)
      return
    }
    do {
      try VoiceTextHandoffStore().save(text)
      showDiagnostic("输入位置已变化，结果已保留，可在功能菜单的“语音结果”里插入。")
    } catch {
      showDiagnostic(error.localizedDescription)
    }
    renderCandidateStrip()
  }

  /// 把 AI 润色、语音结果这类服务面板盖在整块键盘上：钉在键盘外框（`keyboardFrameGuide`）上，键盘调整收窄、平移或抬高之后与工具栏和按键一起收窄，不铺到两侧和底下空出来的地方。
  private func attachServicePanel(_ panel: UIViewController) {
    servicePanel = panel
    addChild(panel)
    panel.view.translatesAutoresizingMaskIntoConstraints = false
    view.addSubview(panel.view)
    NSLayoutConstraint.activate([
      panel.view.leadingAnchor.constraint(equalTo: keyboardFrameGuide.leadingAnchor),
      panel.view.trailingAnchor.constraint(equalTo: keyboardFrameGuide.trailingAnchor),
      panel.view.topAnchor.constraint(equalTo: keyboardFrameGuide.topAnchor),
      panel.view.bottomAnchor.constraint(equalTo: keyboardFrameGuide.bottomAnchor),
    ])
    panel.didMove(toParent: self)
  }

  private func closeKeyboardService() {
    guard let panel = servicePanel else { return }
    servicePanel = nil
    panel.willMove(toParent: nil)
    panel.view.removeFromSuperview()
    panel.removeFromParent()
  }

  private func synchronizePersonalDictionary(force: Bool, fullAccess: Bool? = nil) {
    guard !hasComposition, !isInLocalMode, !synchronizingPersonalDictionary,
          fullAccess ?? hasFullAccess else { return }
    let store = PersonalDictionaryStore()
    // 这一轮有编辑写进了 Engine：结束后让词库同步记下来，包括后面一步失败的情况。
    var applied = false
    defer { if applied { recordDictionaryChange() } }
    do {
      let state = try store.read()
      guard force || state.needsKeyboardSynchronization || store.listingIsStale() else { return }
      synchronizingPersonalDictionary = true
      defer { synchronizingPersonalDictionary = false }
      try store.synchronize(apply: { request in
        try session.applyPersonalPrevious(request.previous?.bridgeValue, replacement: request.replacement?.bridgeValue,
                                          requestID: request.id)
        applied = true
      }, page: { request in
        try PersonalWordPage(bridgeResult: session.personalEntries(atOffset: UInt(request.offset), kind: request.kind,
                                                                   query: request.query))
      }, export: { request in
        try self.session.personalExport(kind: request.kind, format: request.format)
      })
    } catch PersonalDictionaryStore.StoreError.busy {
      // Another process owns this short transaction; the timer retries without interrupting typing.
    } catch {
      showDiagnostic(error.localizedDescription)
    }
  }

  /// 「我的词条」刚在键盘里变了（应用了 App 排队的编辑、候选栏删除了词条）。只在主线程拿会话准备好的选项，记录在后台做。
  private func recordDictionaryChange() {
    dictionarySync.recordLocalChange(options: try? session.dictionaryStateVersionOptions(), fullAccess: hasFullAccess,
                                     deviceName: IOSCloudClipboardDriver.deviceName(UIDevice.current))
  }

  private func synchronizeInputSchemePreference() {
    guard !hasComposition else { return }
    let sharedValue = InputSchemePreference.scheme
    guard sharedValue != inputScheme else { return }
    let source = typingSource
    inputScheme = sharedValue
    let snapshot = applyInputScheme()
    updateSchemeButton()
    updateLanguageModeButton()
    render(snapshot, source: source)
    applyCandidateGlossLayout()
    synchronizeReplyKeyboard()
  }

  // Reads the same table the writer uses, so a scheme can never be persisted under a spelling this
  // side then fails to recognise.
  private static func sharedInputScheme(_ value: String) -> ChineseInputScheme? {
    ChineseInputScheme.scheme(sharedIdentifier: value)
  }

  /// Apply settings written by the Tauri iOS host to the native keyboard's
  /// legacy App Group preferences. Scheme changes are intentionally deferred
  /// while composing so a settings reload cannot interrupt Engine state.
  private func synchronizeSharedTouchPreferences() -> Bool {
    guard let preferences = session.sharedPreferences else { return false }
    let previousRequestedHeight = keyboardHeightConstraint?.constant ?? 0
    TouchShuangpinLayoutPreference.mirror(preferences)
    TouchWubiLayoutPreference.mirror(preferences)
    let previousTranslationSettings = InputHabitPreference.mirrored
    // The Tauri host stores learning and frequency settings in the canonical
    // PreferencesStore. Keep the legacy App Group values in sync because the
    // keyboard's native settings and compatibility paths still read them.
    if let learning = preferences["learning"] as? Bool,
       learning != DictionaryLearningPreference.enabled {
      KeyboardFeedbackPreference.defaults.set(learning, forKey: DictionaryLearningPreference.key)
    }
    if let frequency = preferences["frequency"] as? [String: Any] {
      if let rawMode = frequency["mode"] as? String,
         let mode = FrequencyAdjustmentMode(rawValue: rawMode) {
        FrequencyAdjustmentPreference.mode = mode
      }
      // Ignore values outside the shared range rather than replacing a valid setting with a clamped surprise value.
      if let triggerCount = Self.sharedPreferenceInt(frequency["trigger_count"],
                                                      range: FrequencyAdjustmentPreference.countRange) {
        FrequencyAdjustmentPreference.triggerCount = triggerCount
      }
      if let linearStep = Self.sharedPreferenceInt(frequency["linear_step"],
                                                   range: FrequencyAdjustmentPreference.countRange) {
        FrequencyAdjustmentPreference.linearStep = linearStep
      }
    }
    if let glossEnabled = preferences["candidate_english_gloss"] as? Bool,
       glossEnabled != CandidateGlossPreference.enabled {
      CandidateGlossPreference.enabled = glossEnabled
      candidateGlossEpoch &+= 1
      candidateGlossRequestedGeneration = nil
      visibleCandidateGlosses = []
      candidateTargetGlosses = [:]
    }
    if let translationsEnabled = preferences["candidate_translations"] as? Bool {
      CandidateTranslationPreference.onlineEnabled = translationsEnabled
    }
    // 缺键按关闭，与共享默认相同；变了的话候选栏布局（`applyCandidateGlossLayout`）重查音标表、重算顶栏高度。
    let pronunciationEnabled = preferences[CandidatePronunciationPreference.sharedKey] as? Bool ?? false
    if pronunciationEnabled != CandidatePronunciationPreference.enabled {
      CandidatePronunciationPreference.enabled = pronunciationEnabled
      invalidateCandidatePronunciations()
    }
    // 缺键按「仅当前高亮」，与会话读到的范围一致（`InputHabitPreference.settings`）。
    CandidateTranslationPreference.translationScope = CandidateTranslationScope(
      sharedValue: preferences[InputHabitPreference.translationScopeKey])
    // 五笔版本由会话直接从文档读取；这里只更新方案名和方案卡片角标读的 App Group 镜像。
    WubiProfilePreference.mirror(preferences)
    if let traditional = preferences["traditional_chinese_output"] as? Bool,
       traditional != ChineseOutputPreference.usesTraditional {
      ChineseOutputPreference.usesTraditional = traditional
    }
    if let target = preferences["translation_target_language"] as? String,
       let index = CandidateTranslationPreference.languages.firstIndex(where: { $0.code == target.uppercased() }) {
      CandidateTranslationPreference.primaryIndex = index
    }
    if let secondary = preferences["translation_secondary_language"] as? String {
      let index = CandidateTranslationPreference.languages.firstIndex {
        $0.code == secondary.uppercased()
      } ?? -1
      CandidateTranslationPreference.secondaryIndex = index
    } else if preferences.keys.contains("translation_secondary_language") {
      CandidateTranslationPreference.secondaryIndex = -1
    }
    let nextTranslationSettings = InputHabitPreference.settings(in: preferences,
                                                                 fallback: previousTranslationSettings)
    let translationSettingsChanged = InputHabitPreference.translationDisplaySettingsChanged(
      previousTranslationSettings, nextTranslationSettings)
    let languageChanged = previousTranslationSettings.primaryLanguage != nextTranslationSettings.primaryLanguage
      || previousTranslationSettings.secondaryLanguage != nextTranslationSettings.secondaryLanguage
    if languageChanged {
      candidateGlossEpoch &+= 1
      candidateGlossRequestedGeneration = nil
      candidateTargetGlosses = [:]
    }
    GlobalThemePreference.mirror(preferences)
    let previousTheme = KeyboardTheme.current
    let skinChanged = KeyboardTheme.reload(preferences, dark: drawsDark) != previousTheme
    // 高度也抄进 App Group：原先只抄键距、行距和语音入口，高度只进了这个控制器，于是布局面板打开时显示、提交时写回的都是 App Group 里可能过时的高度。
    KeyboardLayoutPreference.mirrorGeometry(preferences)
    // 键盘调整开着时保留正在预览的高度：重读多半是键盘出现时发出、晚到的那一次，不是用户要的改动；离开调整时预览会存下，覆盖文档里的值。
    if adjustOverlay == nil,
       let adjustment = KeyboardLayoutPreference.sharedHeightAdjustment(preferences["touch_keyboard_height_adjustment"]) {
      sharedKeyboardHeightAdjustment = CGFloat(adjustment)
    }
    KeyboardLayoutPreference.shuangpinKeyHints = KeyboardLayoutPreference.sharedShuangpinKeyHints(in: preferences)
    if shuangpinKeyHintsEnabled != KeyboardLayoutPreference.shuangpinKeyHints {
      shuangpinKeyHintsEnabled = KeyboardLayoutPreference.shuangpinKeyHints
      updateLetterCaseControls()
    }
    // 「九键滑动输入数字」不改键面，下一次触摸判定时就用新值，不用重画。
    NineKeySwipeDigits.mirror(preferences)
    nineKeySwipeDigits = NineKeySwipeDigits(in: preferences)
    // 「按键布局」：样式或数字行变了，下面的 `updateKeyboardLayoutIfNeeded` 当场重排底行和数字行。只动键面，不碰会话，正在组的字照常继续。
    TouchKeyLayoutStyle.mirror(preferences)
    keyLayoutStyle = TouchKeyLayoutStyle(in: preferences)
    // 「大屏单手时侧边显示数字键盘」：变了当场重排单手那一行（`applyOneHanded` 只在排法变了时才动），同样不碰会话。
    oneHandedSidePanel = TouchOneHandedSidePanel(in: preferences)
    applyOneHanded()

    var selectedScheme: ChineseInputScheme?
    if let schemes = preferences["touch_keyboard_schemes"] as? [String: Any] {
      let enabled = (schemes["enabled"] as? [String] ?? []).compactMap(Self.sharedInputScheme)
      if !enabled.isEmpty { InputSchemePreference.enabledSchemes = enabled }
      selectedScheme = (schemes["selected"] as? String).flatMap(Self.sharedInputScheme)
    }
    if !hasComposition, let selectedScheme, InputSchemePreference.offeredSchemes.contains(selectedScheme) {
      selectInputScheme(selectedScheme, persistShared: false)
    }
    synchronizeShuangpinLayoutPreference()
    if inputScheme == .nineKeyShuangpin {
      nineKeyShuangpinLayout = try? .current(in: preferences)
    }
    if skinChanged { applyKeyboardSkin() }
    applyLayoutPreferences()
    updateKeyboardLayoutIfNeeded()
    updateShortcutButtons()
    updatePreferredKeyboardHeight()
    topBandCoordinator?.handleRequestedHeightChanged(
      from: previousRequestedHeight,
      to: keyboardHeightConstraint?.constant ?? 0
    )
    scheduleCandidateGlosses()
    renderCandidateStrip()
    return translationSettingsChanged
  }

  /// 组字结束后再切布局，与 Host API 延迟应用设置的时机一致；相同方案的 26/14 切换也要重画。双拼和五笔的布局各自保存，只有当前方案的网格变了才重新切会话。
  private func synchronizeShuangpinLayoutPreference() {
    guard !hasComposition, let preferences = session.sharedPreferences else { return }
    let nextShuangpin = TouchShuangpinLayoutPreference.layout(in: preferences)
    let nextWubi = TouchWubiLayoutPreference.layout(in: preferences)
    guard nextShuangpin != shuangpinLayout || nextWubi != wubiLayout else { return }
    let previousGrid = letterGrid
    shuangpinLayout = nextShuangpin
    wubiLayout = nextWubi
    if letterGrid != previousGrid {
      let source = typingSource
      render(applyInputScheme(), source: source)
      synchronizeReplyKeyboard()
    }
  }

  static func sharedPreferenceInt(_ value: Any?, range: ClosedRange<Int> = 1...6) -> Int? {
    guard let integer = SharedNumber.strictInt(value),
          range.contains(integer) else { return nil }
    return integer
  }

  // The output script may change in the host app while the keyboard is loaded, so it is re-read on
  // every appearance. Unlike the input scheme it never touches the session, so an active composition
  // only needs its visible candidates redrawn.
  private func synchronizeChineseOutputPreference() {
    let sharedValue = ChineseOutputPreference.usesTraditional
    guard sharedValue != usesTraditionalOutput else { return }

    usesTraditionalOutput = sharedValue
    renderCandidateStrip()
  }

  /// 候选行的展开控件：一条 1×22 细线，后面是按键前景色的 40pt 箭头，候选网格打开时箭头翻转。
  private func configureExpandButton() {
    var configuration = UIButton.Configuration.plain()
    configuration.image = KeyboardIcon.candidateExpand.image(pointSize: Self.expandIconSide)
    configuration.baseForegroundColor = KeyboardTheme.current.secondary
    configuration.contentInsets = .zero
    expandCandidatesButton.configuration = configuration
    expandCandidatesButton.accessibilityLabel = "展开全部候选"
    expandCandidatesButton.accessibilityIdentifier = "expandCandidates"
    expandCandidatesButton.isHidden = true
    let side = Self.expandButtonSide
    expandCandidatesButton.widthAnchor.constraint(equalToConstant: side).isActive = true
    topStripModeTransitionController.installExpandButtonHighlightIfNeeded(on: expandCandidatesButton)
    var closeConfiguration = configuration
    closeConfiguration.image = KeyboardIcon.candidateClose.image(pointSize: Self.expandIconSide)
    closePredictionButton.configuration = closeConfiguration
    closePredictionButton.accessibilityLabel = "关闭联想"
    closePredictionButton.accessibilityIdentifier = "closePrediction"
    closePredictionButton.isHidden = true
    closePredictionButton.widthAnchor.constraint(equalToConstant: side).isActive = true
    expandDivider.isUserInteractionEnabled = false
    expandDivider.isAccessibilityElement = false
    expandDivider.accessibilityIdentifier = "expandCandidatesDivider"
    expandDivider.backgroundColor = KeyboardTheme.current.hairline
    expandDivider.isHidden = true
    NSLayoutConstraint.activate([
      expandDivider.widthAnchor.constraint(equalToConstant: 1),
      expandDivider.heightAnchor.constraint(equalToConstant: 22),
    ])
  }

  static let expandButtonSide: CGFloat = 40
  private static let expandIconSide: CGFloat = 20

  /// 展开箭头：打开候选网格，已打开时关掉。
  private func toggleCandidatePanel() {
    if candidatePanel != nil {
      closeKeyboardPicker()
    } else {
      showCandidatePanel()
    }
  }

  /// 候选栏下滑交互式渐显展开候选网格（含满行程后橡皮筋阻尼与释放初速度继承），已展开时上滑收起。
  @objc private func handleCandidateStripVerticalSwipe(_ recognizer: CandidateStripVerticalSwipeRecognizer) {
    switch recognizer.recognizedDirection {
    case .down:
      switch recognizer.state {
      case .began:
        guard candidatePanel == nil, !expandCandidatesButton.isHidden else { return }
        showCandidatePanel(interactive: true)
        if let panel = candidatePanel {
          let dragDistance = max(90, panel.bounds.height * 0.45)
          let progress = CandidatePanelTransitionController.applyInteractivePull(
            to: panel,
            translationY: recognizer.translationY,
            dragDistance: dragDistance
          )
          setKeyRowsInteractiveExpandProgress(progress)
          expandCandidatesButton.transform = CGAffineTransform(rotationAngle: .pi * progress)
        }
      case .changed:
        guard let panel = candidatePanel else { return }
        let dragDistance = max(90, panel.bounds.height * 0.45)
        let progress = CandidatePanelTransitionController.applyInteractivePull(
          to: panel,
          translationY: recognizer.translationY,
          dragDistance: dragDistance
        )
        setKeyRowsInteractiveExpandProgress(progress)
        expandCandidatesButton.transform = CGAffineTransform(rotationAngle: .pi * progress)
      case .ended, .cancelled:
        guard let panel = candidatePanel else {
          // UIKit 中 `.recognized` 与 `.ended` 原始值相同：快滑直接松手或非交互识别器落到这里时直接展开面板。
          if recognizer.state == .ended, !expandCandidatesButton.isHidden {
            showCandidatePanel()
          }
          return
        }
        let dragDistance = max(90, panel.bounds.height * 0.45)
        let progress = min(1, max(0, recognizer.translationY / dragDistance))
        let shouldOpen = recognizer.state == .ended && (progress >= 0.22 || recognizer.velocityY >= 200)
        if shouldOpen {
          let remaining = max(0, dragDistance - recognizer.translationY)
          CandidatePanelTransitionController.animateInteractiveRelease(
            opening: true,
            velocityY: recognizer.velocityY,
            remainingDistance: remaining,
            animations: {
              self.setKeyRowsExitState(hidden: true)
              self.updateExpandRotation()
              panel.commitExpandTransition()
            },
            completion: { _ in
              panel.finishExpandTransition()
            }
          )
        } else {
          CandidatePanelTransitionController.animateInteractiveRelease(
            opening: false,
            velocityY: 0,
            remainingDistance: recognizer.translationY,
            animations: {
              panel.applyInteractiveExpandProgress(0)
              self.setKeyRowsExitState(hidden: false)
              self.expandCandidatesButton.transform = .identity
            },
            completion: { _ in
              guard self.candidatePanel === panel else { return }
              self.closeCandidatePanel(animated: false)
              self.setKeyRowsCovered(false)
            }
          )
        }
      default:
        break
      }
    case .up:
      guard recognizer.state == .recognized, candidatePanel != nil else { return }
      closeKeyboardPicker()
    case nil:
      break
    }
  }

  /// 候选网格关闭时箭头朝下，打开时立即朝上。
  private func updateExpandRotation() {
    let transform: CGAffineTransform = candidatePanel != nil ? CGAffineTransform(rotationAngle: .pi) : .identity
    expandCandidatesButton.accessibilityLabel = candidatePanel != nil ? "收起候选" : "展开全部候选"
    guard expandCandidatesButton.transform != transform else { return }
    expandCandidatesButton.transform = transform
  }

  private func showCandidatePanel(interactive: Bool = false) {
    session.flushPendingCharacters()
    flushDeferredInputSnapshot()
    closeKeyboardService()
    closeKeyboardPicker(animateCandidatePanel: false)
    playInputClick()
    do {
      view.layoutIfNeeded()
      let columns = opensNineKeyPanel ? makeNineKeyPanelColumns() : nil
      let movesSpellingsToStrip = columns != nil && inputScheme.isMandarinNineKey
      let keptOffsets: Set<Int> = movesSpellingsToStrip ? [] : visibleStripOffsetsForExpandedPanel()
      let allCandidates = try session.allCandidates()
      let fullSnapshot = try CandidatePanelSnapshot.decode(allCandidates)
      guard !fullSnapshot.entries.isEmpty else { return }
      let snapshot = filteredPanelSnapshot(from: fullSnapshot, keptOffsets: keptOffsets)
      let panel = KeyboardCandidatePanelView(
        candidates: candidatePanelTexts(snapshot), preedit: snapshot.preedit,
        annotations: candidatePanelAnnotations(snapshot),
        markers: candidatePanelMarkers(snapshot),
        aiPlaceholders: candidatePanelAIPlaceholders(snapshot),
        confidentCorrections: candidatePanelConfidentCorrections(snapshot),
        candidateScale: candidateFontScale, preeditScale: preeditFontScale, candidateFamilies: candidateFontFamilies,
        selectedIndex: selectedPanelIndex(in: snapshot),
        showsHeader: false, palette: candidatePalette, canvas: candidateCanvasSkin,
        display: { $0 },
        onLongPress: { [weak self] index in self?.showPanelGlossCard(at: index) },
        onSelect: { [weak self] index in
          guard let self, let snapshot = candidatePanelSnapshot, snapshot.entries.indices.contains(index) else { return }
          selectPanelCandidate(generation: snapshot.generation, globalIndex: snapshot.entries[index].index)
        },
        onClose: { [weak self] in self?.closeKeyboardPicker() },
        columns: columns.map { ($0.leading, $0.trailing) })
      candidatePanel = panel
      refreshDecorationWords()
      candidatePanelFullSnapshot = fullSnapshot
      candidatePanelSnapshot = snapshot
      nineKeyPanelColumns = columns
      expandedStripKeptOffsets = keptOffsets
      applyExpandedStripVisibility(keptOffsets: keptOffsets)
      let animateExpand = shouldAnimateCandidatePanel
      // 九键三栏面板和普通候选网格一样装在键区：上面的候选栏和读音留着，用户看得到选拼音、筛选之后读音和首选怎么变。
      installPanel(panel, animated: animateExpand)
      updateNineKeyPanelColumns()
      if interactive {
        view.layoutIfNeeded()
        UIView.performWithoutAnimation {
          self.syncCandidateSelectionPillGeometry(allowWhileMorphing: true)
          panel.applyInteractiveExpandProgress(0)
          setKeyRowsInteractiveExpandProgress(0)
        }
      } else if animateExpand {
        // 先完成一次几何布局与选中胶囊同步，再用单次统一弹簧动画驱动面板与键区景深，对齐 Y 键盘展开节奏。
        view.layoutIfNeeded()
        UIView.performWithoutAnimation {
          self.syncCandidateSelectionPillGeometry(allowWhileMorphing: true)
          panel.prepareExpandTransition()
        }
        animateCandidatePanelTransition(animations: {
          self.setKeyRowsExitState(hidden: true)
          self.updateExpandRotation()
          panel.commitExpandTransition()
        }, completion: { _ in
          panel.finishExpandTransition()
        })
      } else {
        view.layoutIfNeeded()
        UIView.performWithoutAnimation {
          self.syncCandidateSelectionPillGeometry(allowWhileMorphing: true)
        }
        updateExpandRotation()
      }
      // 收起时候选条只查了自己那一页的释义，网格里其余候选的释义在打开时补查，用的就是上面刚读出的这份完整列表。
      if visibleEmailSuffixes.isEmpty {
        candidateGlossTimer?.invalidate()
        candidateGlossTimer = nil
        requestCandidateGlosses(allCandidates: allCandidates)
      }
    } catch {
      showDiagnostic("候选列表暂不可用")
    }
  }

  /// 面板里点中一个候选。只选掉前面一段、组字还在时面板留着，换上剩下组字的全部候选，用户接着在面板里往下选（#9193，规则在 `CandidatePanelSelectionPolicy`）；整句上屏、组字清空或引擎拒绝了这次选择就收起，组字还在的话照旧清掉九键筛选。九键面板开着笔画筛选时顺带清掉笔画：它比的是刚被选掉的那个字。
  ///
  /// 先选再决定收不收：先收起面板再清筛选会换一代候选，这次选择就成了过期的。画这次快照时 `candidatePanelFollowsSelection` 让普通网格也按新的一代原地重建，不在换代时先收起。
  private func selectPanelCandidate(generation: UInt64, globalIndex: UInt64) {
    playInputClick()
    applyPanelAwareSelection {
      session.selectAnyCandidate(generation: generation, globalIndex: globalIndex)
    }
  }

  private func applyPanelAwareSelection(_ select: () -> MetasequoiaInputSnapshot) {
    let wasPanelOpen = candidatePanel != nil
    let nineKeyPanel = nineKeyPanelColumns != nil
    let snapshot = select()
    candidatePanelFollowsSelection = wasPanelOpen
    render(snapshot)
    candidatePanelFollowsSelection = false
    guard wasPanelOpen else { return }
    guard candidatePanel != nil,
          CandidatePanelSelectionPolicy.keepsOpen(handled: snapshot.isHandled, editingText: snapshot.editingText) else {
      closeKeyboardPicker()
      return
    }
    if nineKeyPanel, nineKeyPanelColumns != nil,
       let strokes = CandidatePanelSelectionPolicy.strokesAfterPartialSelection(currentNineKeyStrokes) {
      setNineKeyFilter(singleCharacter: currentNineKeySingleCharacter, strokes: strokes)
    }
  }

  /// 全拼九键、拼音的 14 键或 18 键正在组字时，展开的是三栏的九键面板（单字和笔画筛选照常可用）；其他方案、五笔 14 键（引擎不给它拼音选择和筛选）、注音九键和本地模式使用铺满键区的候选网格，由顶部箭头收起。
  private var opensNineKeyPanel: Bool {
    (inputScheme.isMandarinNineKey || (usesLetterGrid && inputScheme != .wubi))
      && isChineseMode && hasComposition && !isInLocalMode
  }

  /// 面板格子上的字：打开和换代重建都按繁体输出偏好转换，换代后不能退回引擎原文（部分选词后普通网格也走换代重建，#9193）。
  private func candidatePanelTexts(_ snapshot: CandidatePanelSnapshot) -> [String] {
    snapshot.entries.map { chineseOutput($0.text, source: $0.source) }
  }

  private func candidatePanelAnnotations(_ snapshot: CandidatePanelSnapshot) -> [KeyboardCandidateAnnotation] {
    var missing: [String] = []
    defer { if !missing.isEmpty { requestCandidatePronunciations(missing) } }
    return snapshot.entries.map {
      candidatePanelAnnotation(code: $0.code, gloss: $0.translation, word: $0.text, engine: $0.annotation,
                               source: $0.source, highlighted: $0.highlighted, typed: snapshot.preedit,
                               missingPronunciations: &missing)
    }
  }

  private func candidatePanelMarkers(_ snapshot: CandidatePanelSnapshot) -> [[CandidateMarker]] {
    snapshot.entries.map { CandidateMarker.markers(source: $0.source, fixedPosition: $0.fixedPosition) }
  }

  /// 打开候选面板时，找出当前在候选栏视口内完整可见的候选下标；若首词超出宽度，至少保留第 0 个。
  private func visibleStripOffsetsForExpandedPanel() -> Set<Int> {
    let count = visibleEmailSuffixes.isEmpty ? min(visibleCandidates.count, candidatePageSize) : visibleEmailSuffixes.count
    guard count > 0 else { return [] }
    let viewport = candidateScrollView.bounds
    guard viewport.width > 0 else { return [0] }
    var kept: [Int] = []
    var firstOverlapping: Int?
    for offset in 0..<count where candidateStrip.buttons.indices.contains(offset) {
      let button = candidateStrip.buttons[offset]
      guard !button.isHidden else { continue }
      let rect = button.convert(button.bounds, to: candidateScrollView)
      guard rect.width > 0 else { continue }
      if firstOverlapping == nil, rect.maxX > viewport.minX + 1, rect.minX < viewport.maxX - 1 {
        firstOverlapping = offset
      }
      if rect.minX >= viewport.minX - 1, rect.maxX <= viewport.maxX + 1 {
        kept.append(offset)
      }
    }
    if kept.isEmpty {
      kept = [firstOverlapping ?? 0]
    }
    var result = Set(kept)
    // 系统自定义短语不在引擎 `allCandidates()` 内，展开候选面板时保留在候选条上以免消失。
    for offset in visibleLexiconOverrides.keys where offset < count {
      result.insert(offset)
    }
    return result
  }

  private func applyExpandedStripVisibility(keptOffsets: Set<Int>?) {
    let pageCount = visibleEmailSuffixes.isEmpty ? min(visibleCandidates.count, candidatePageSize) : visibleEmailSuffixes.count
    for offset in 0..<candidateStrip.buttons.count {
      let visible: Bool
      if offset >= pageCount {
        visible = false
      } else if let keptOffsets {
        visible = keptOffsets.contains(offset)
      } else {
        visible = true
      }
      candidateStrip.setHidden(!visible, at: offset)
    }
    candidateScrollView.isScrollEnabled = keptOffsets == nil
    if keptOffsets != nil, candidateScrollView.contentOffset != .zero {
      candidateScrollView.setContentOffset(.zero, animated: false)
    }
    syncCandidateSelectionPillGeometry(allowWhileMorphing: true)
  }

  private func keptPanelGlobalIndices(for snapshot: CandidatePanelSnapshot, keptOffsets: Set<Int>) -> Set<UInt64> {
    Set(keptOffsets.compactMap { offset in
      if visibleCandidateIdentities.indices.contains(offset), let identity = visibleCandidateIdentities[offset],
         identity.generation == snapshot.generation {
        return identity.index
      }
      guard visibleCandidateEngineIndices.indices.contains(offset),
            visibleCandidateEngineIndices[offset] >= 0 else { return nil }
      return UInt64(visibleCandidateEngineIndices[offset])
    })
  }

  private func filteredPanelSnapshot(from snapshot: CandidatePanelSnapshot, keptOffsets: Set<Int>) -> CandidatePanelSnapshot {
    let hidden = keptPanelGlobalIndices(for: snapshot, keptOffsets: keptOffsets)
    let remaining = snapshot.entries.filter { !hidden.contains($0.index) }
    return CandidatePanelSnapshot(generation: snapshot.generation, preedit: snapshot.preedit, entries: remaining)
  }

  private func selectedPanelIndex(in snapshot: CandidatePanelSnapshot) -> Int {
    snapshot.entries.firstIndex(where: \.highlighted) ?? -1
  }

  /// 网格里哪些格子是在线占位行，和候选条一样画成次要色。
  private func candidatePanelAIPlaceholders(_ snapshot: CandidatePanelSnapshot) -> Set<Int> {
    Set(snapshot.entries.indices.filter {
      snapshot.entries[$0].source == CandidateMarker.aiPendingSource ||
      snapshot.entries[$0].source == CandidateMarker.cloudPendingSource
    })
  }

  /// 网格里哪些格子是坐了首选的双拼纠错，和候选条一样用强调色画、读屏念「已纠正」。
  private func candidatePanelConfidentCorrections(_ snapshot: CandidatePanelSnapshot) -> Set<Int> {
    Set(snapshot.entries.indices.filter { snapshot.entries[$0].confidentCorrection })
  }

  private func makeNineKeyPanelColumns() -> KeyboardNineKeyPanelColumns {
    let columns = KeyboardNineKeyPanelColumns(
      cyclesSpellings: inputScheme.isMandarinNineKey,
      makeKey: { [unowned self] title, label, action in
        makeKey(title: title, accessibilityLabel: label, function: true, action: action)
      })
    columns.onAction = { [weak self] action in self?.handleNineKeyPanelAction(action) }
    if let cycleButton = columns.cycleSpellingButton {
      installNineKeySpellingPan(on: cycleButton)
    }
    return columns
  }

  /// 全拼九键展开候选面板时，把「选拼音」放到顶部候选栏、把全部候选词放到下方候选面板；14/18 键已在读音行常驻拼音条，保持原面板结构。
  private var nineKeyPanelUsesTopBarSpellings: Bool {
    candidatePanel != nil && nineKeyPanelColumns != nil && inputScheme.isMandarinNineKey
  }

  private func updateNineKeyPanelColumns() {
    let usesTopBarSpellings = nineKeyPanelUsesTopBarSpellings
    candidatePanel?.setLeadingColumnHidden(usesTopBarSpellings && !nineKeyPanelStrokeMode)
    nineKeyPanelColumns?.update(
      spellings: usesTopBarSpellings ? [] : currentNineKeySpellings,
      strokeMode: nineKeyPanelStrokeMode, strokes: currentNineKeyStrokes,
      singleCharacter: currentNineKeySingleCharacter,
      // 不知道有没有词库时（测试宿主以外没有 EngineResources 的 bundle）照常提供，Engine 会报词库不可用。
      strokesAvailable: InputSchemePreference.installedLanguageSchemes?.contains(.stroke) ?? true)
    updateNineKeyStripSpellingBar()
  }

  /// iOS 原生九键顶栏与展开面板顶栏展示的候选拼音项：
  /// 单键态只展示小写首字母，多键态仅展示长度不超过当前未锁定按键数的可组合音节（无组合音节时回退小写首字母）；非原生九键保持引擎原列表。
  private var visibleTopBarNineKeySpellings: [NineKeySpellingCyclePolicy.DisplayedItem] {
    if inputScheme == .nineKey && activeKeyLayoutStyle.nineKey == .iosNative {
      let lastChosenIsLetter = lastChosenNineKeySpelling.map { NineKeySpellingCyclePolicy.isLetter($0.spelling) } ?? false
      return NineKeySpellingCyclePolicy.nativeDisplayedItems(
        from: currentNineKeySpellings,
        preedit: currentNineKeyPreedit,
        editingText: currentNineKeyEditingText,
        lastChosenIsLetter: lastChosenIsLetter,
        isBrowsing: lastChosenNineKeySpelling?.isBrowsing == true,
        browsingSingleDigit: lastChosenNineKeySpelling?.isSingleDigit)
    }
    return currentNineKeySpellings.enumerated().map {
      NineKeySpellingCyclePolicy.DisplayedItem(title: $0.element, raw: $0.element, engineIndex: $0.offset)
    }
  }

  /// 同步顶部候选栏里「普通候选条 / 展开面板横向选拼音条 / 原生九键上方候选拼音条 / 占位空白」的显示与动态顶栏高度。
  @discardableResult
  private func updateNineKeyStripSpellingBar() -> Bool {
    let skin = activeSkin
    let showsGlidePreview = !activeGlidePreviewWords.isEmpty
    let usesTopBarSpellings = !showsGlidePreview && nineKeyPanelUsesTopBarSpellings
    let lockedBubbleText = currentNativeNineKeyLockedBubbleText
    let lastChosenIsLetter = lastChosenNineKeySpelling.map { NineKeySpellingCyclePolicy.isLetter($0.spelling) } ?? false
    let isBrowsing = lastChosenNineKeySpelling?.isBrowsing == true
    let hasPendingSpelling = NineKeySpellingCyclePolicy.hasPendingSpellingSelection(
      preedit: currentNineKeyPreedit,
      editingText: currentNineKeyEditingText,
      lastChosenIsLetter: lastChosenIsLetter,
      isBrowsing: isBrowsing
    )
    let hidesRightChoices = !lockedBubbleText.isEmpty && !hasPendingSpelling && !isBrowsing
    let showPanelSpellings = usesTopBarSpellings
      && !nineKeyPanelStrokeMode
      && visibleDiagnostic == nil
      && (!currentNineKeySpellings.isEmpty || !lockedBubbleText.isEmpty)
    let showNativeTopSpellings = showsNativeNineKeyTopSpellingBar
    let displayedItems: [NineKeySpellingCyclePolicy.DisplayedItem] = ((showPanelSpellings || showNativeTopSpellings) && !hidesRightChoices)
      ? visibleTopBarNineKeySpellings
      : []
    let rawSelectedIndex: Int? = ((showPanelSpellings || showNativeTopSpellings) && !hidesRightChoices)
      ? NineKeySpellingCyclePolicy.selectedIndex(
          in: currentNineKeySpellings,
          preedit: currentNineKeyPreedit,
          reading: currentNineKeyReading,
          lastChosen: lastChosenNineKeySpelling.map { ($0.spelling, $0.spellings, $0.isBrowsing) })
      : nil
    let selectedSpellingIndex = NineKeySpellingCyclePolicy.displayedSelectedIndex(
      in: displayedItems,
      rawSelectedIndex: rawSelectedIndex,
      rawSpellings: currentNineKeySpellings)
    let bubblePrefixArg = lockedBubbleText.isEmpty ? nil : lockedBubbleText

    let showTopBarPinyinPreview = showsTopBarPinyinPreview
    let showNativeTopBar = showNativeTopSpellings || showTopBarPinyinPreview
    if showTopBarPinyinPreview {
      nativeNineKeyTopSpellingBar.showPreviewReading(
        topBarComposingReading,
        skin: skin,
        palette: candidatePalette)
      let usesDesktopPalette = candidatePalette.map { !$0.usesKeyboardStyle } ?? false
      nativeNineKeyTopSpellingDivider.backgroundColor = usesDesktopPalette
        ? (candidatePalette?.border ?? skin.hairline)
        : skin.keyForeground.withAlphaComponent(0.10)
    } else if showNativeTopSpellings {
      nativeNineKeyTopSpellingBar.update(
        items: displayedItems,
        selectedIndex: selectedSpellingIndex,
        readingPrefix: bubblePrefixArg,
        skin: skin,
        palette: candidatePalette,
        canvasLoaded: candidateCanvasSkin?.panelLoaded == true,
        selectionConfig: effectiveSpellingSelectionConfig)
      let usesDesktopPalette = candidatePalette.map { !$0.usesKeyboardStyle } ?? false
      nativeNineKeyTopSpellingDivider.backgroundColor = usesDesktopPalette
        ? (candidatePalette?.border ?? skin.hairline)
        : skin.keyForeground.withAlphaComponent(0.10)
    } else {
      nativeNineKeyTopSpellingBar.clearPreviewReading()
    }
    if nativeNineKeyTopSpellingBar.isHidden == showNativeTopBar {
      nativeNineKeyTopSpellingBar.isHidden = !showNativeTopBar
    }
    if nativeNineKeyTopSpellingDivider.isHidden == showNativeTopBar {
      nativeNineKeyTopSpellingDivider.isHidden = !showNativeTopBar
    }
    let topSpellingHeightChanged = syncNativeTopSpellingBandConstraints()
    let targetTopRowHeight = shownTopRowHeight
    let topRowHeightChanged = topRowHeightConstraint?.constant != targetTopRowHeight || topSpellingHeightChanged
    if topRowHeightChanged {
      topRowHeightConstraint?.constant = targetTopRowHeight
      syncTopBarCompactChrome()
      updatePreferredKeyboardHeight()
      updateCandidateCanvasMetrics()
    }

    if showPanelSpellings {
      nineKeyStripSpellingBar.update(
        items: displayedItems,
        selectedIndex: selectedSpellingIndex,
        readingPrefix: bubblePrefixArg,
        skin: skin,
        palette: candidatePalette,
        canvasLoaded: candidateCanvasSkin?.panelLoaded == true,
        selectionConfig: effectiveSpellingSelectionConfig)
    }
    if nineKeyStripSpellingBar.isHidden == showPanelSpellings {
      nineKeyStripSpellingBar.isHidden = !showPanelSpellings
    }
    let hideCandidateScroll = (!showsGlidePreview && visibleCandidates.isEmpty)
      || (!showsGlidePreview && visibleDiagnostic != nil)
      || usesTopBarSpellings
    if candidateScrollView.isHidden != hideCandidateScroll {
      candidateScrollView.isHidden = hideCandidateScroll
    }
    let hideSpacer = !hideCandidateScroll || showPanelSpellings || (!showsGlidePreview && visibleDiagnostic != nil)
    if candidateEmptySpacer.isHidden != hideSpacer {
      candidateEmptySpacer.isHidden = hideSpacer
    }
    return topRowHeightChanged
  }

  /// 九键点击「选拼音」：多音节时确认锁定当前高亮（或首段）候选拼音并切到剩余音节；单音节不误锁，交由左右滑动原地切换。
  private func confirmMultiSyllableNineKeySpelling() {
    guard hasComposition, !currentNineKeySpellings.isEmpty else { return }
    let displayedItems = visibleTopBarNineKeySpellings
    guard !displayedItems.isEmpty else { return }
    let lastChosenIsLetter = lastChosenNineKeySpelling.map { NineKeySpellingCyclePolicy.isLetter($0.spelling) } ?? false
    let isBrowsing = lastChosenNineKeySpelling?.isBrowsing == true
    let lockedSegments = NineKeySpellingCyclePolicy.lockedSegments(
      preedit: currentNineKeyPreedit,
      editingText: currentNineKeyEditingText,
      lastChosenIsLetter: lastChosenIsLetter,
      isBrowsing: isBrowsing
    )
    let unlockedDigits = NineKeySpellingCyclePolicy.unlockedDigitCount(
      preedit: currentNineKeyPreedit,
      editingText: currentNineKeyEditingText,
      lastChosenIsLetter: lastChosenIsLetter,
      isBrowsing: isBrowsing
    )
    let lastChosen = lastChosenNineKeySpelling.map { ($0.spelling, $0.spellings, $0.isBrowsing) }
    let rawSelected = NineKeySpellingCyclePolicy.selectedIndex(
      in: currentNineKeySpellings,
      preedit: currentNineKeyPreedit,
      reading: currentNineKeyReading,
      lastChosen: lastChosen)
    let currentDisplayed = NineKeySpellingCyclePolicy.displayedSelectedIndex(
      in: displayedItems,
      rawSelectedIndex: rawSelected,
      rawSpellings: currentNineKeySpellings)
    guard let target = SpaceCandidateSwipePolicy.confirmMultiSyllableSpellingTarget(
      in: displayedItems,
      currentDisplayed: currentDisplayed,
      unlockedDigits: unlockedDigits,
      lockedSegmentCount: lockedSegments.count,
      reading: currentNineKeyReading
    ) else { return }
    chooseVisibleNineKeySpelling(at: UInt(target.engineIndex))
  }

  /// 九键面板两栏里的按键。选拼音、退格、筛选都会让 Engine 换一代候选，`refreshCandidatePanelAnnotations` 按新的一代重建面板，面板不关。
  private func handleNineKeyPanelAction(_ action: KeyboardNineKeyPanelColumns.Action) {
    switch action {
    case .spelling(let index):
      playInputClick()
      chooseVisibleNineKeySpelling(at: UInt(index))
    case .stroke(let key):
      playInputClick()
      setNineKeyFilter(singleCharacter: currentNineKeySingleCharacter, strokes: currentNineKeyStrokes + key)
    case .back:
      playInputClick()
      closeKeyboardPicker()
    case .cycleSpelling:
      playInputClick()
      if nineKeyPanelStrokeMode {
        nineKeyPanelStrokeMode = false
        if !currentNineKeyStrokes.isEmpty {
          setNineKeyFilter(singleCharacter: currentNineKeySingleCharacter, strokes: "")
        } else {
          updateNineKeyPanelColumns()
        }
        return
      }
      confirmMultiSyllableNineKeySpelling()
    case .delete:
      // 笔画模式下先删笔画，删完了才删拼音。
      if nineKeyPanelStrokeMode && !currentNineKeyStrokes.isEmpty {
        playInputClick(.backspace)
        setNineKeyFilter(singleCharacter: currentNineKeySingleCharacter,
                         strokes: String(currentNineKeyStrokes.dropLast()))
      } else {
        handleBackspace()
      }
    case .clear:
      playInputClick()
      render(discardComposition())
    case .toggleStrokes:
      playInputClick()
      nineKeyPanelStrokeMode.toggle()
      // 回到拼音时把笔画筛选一起去掉，否则左栏已经看不见笔画，候选却还按它筛。
      if !nineKeyPanelStrokeMode && !currentNineKeyStrokes.isEmpty {
        setNineKeyFilter(singleCharacter: currentNineKeySingleCharacter, strokes: "")
      } else {
        updateNineKeyPanelColumns()
      }
    case .toggleSingleCharacter:
      playInputClick()
      setNineKeyFilter(singleCharacter: !currentNineKeySingleCharacter, strokes: currentNineKeyStrokes)
    }
  }

  private func setNineKeyFilter(singleCharacter: Bool, strokes: String) {
    let snapshot = session.setNineKeyFilter(singleCharacter: singleCharacter, strokes: strokes)
    render(snapshot)
    // Engine 用诊断码报笔画词库不可用，换成用户看得懂的话。
    if snapshot.diagnosticText?.contains("LANGUAGE_DICTIONARY_UNAVAILABLE") == true {
      showDiagnostic("笔画词库不可用")
      renderCandidateStrip()
    }
  }

  /// 组字还在、筛选还开着时把单字和笔画筛选都关掉：面板收起之后看不到筛选状态，候选不该还被筛着。
  private func clearNineKeyFilter() {
    guard hasComposition, currentNineKeySingleCharacter || !currentNineKeyStrokes.isEmpty else { return }
    render(session.setNineKeyFilter(singleCharacter: false, strokes: ""))
  }

  /// 键区里的按键行由 `closeKeyboardPicker` 末尾随 `keyAreaPanel` 一起恢复，这里以 `0.162s` 实景快收面板并同步驱动键区弹簧复位。
  private func closeCandidatePanel(clearingNineKeyFilter: Bool = true, animated: Bool = true) {
    guard let panel = candidatePanel else {
      if !animated { candidatePanelTransitionController.cancelActiveClose() }
      return
    }
    let shouldAnimateClose = animated && shouldAnimateCandidatePanel && !panel.bounds.isEmpty
    candidatePanel = nil
    candidatePanelFullSnapshot = nil
    candidatePanelSnapshot = nil
    let hadStripFilter = expandedStripKeptOffsets != nil
    expandedStripKeptOffsets = nil
    candidateScrollView.isScrollEnabled = true
    let wasNineKeyPanel = nineKeyPanelColumns != nil
    nineKeyPanelColumns = nil
    nineKeyPanelStrokeMode = false
    if !hasComposition { lastChosenNineKeySpelling = nil }
    if hadStripFilter || wasNineKeyPanel {
      renderCandidateStrip()
    } else {
      updateNineKeyStripSpellingBar()
    }
    candidatePanelTransitionController.closeLivePanel(
      panel,
      animated: shouldAnimateClose,
      alongsideKeyRestore: {
        if shouldAnimateClose {
          self.animateCandidatePanelTransition(animations: {
            self.setKeyRowsExitState(hidden: false)
            self.updateExpandRotation()
          })
        } else {
          self.updateExpandRotation()
        }
      }
    )
    UIAccessibility.post(notification: .layoutChanged, argument: expandCandidatesButton)
    if wasNineKeyPanel && clearingNineKeyFilter { clearNineKeyFilter() }
  }

  /// 仅同步展开控件模型显隐（在候选栈布局前无动画执行，避免右侧 `⌄` / `×` 滞后改宽触发同帧二次重排）。
  @discardableResult
  private func syncExpandControlVisibility() -> Bool {
    let expandHidden: Bool
    let closeHidden: Bool
    let dividerHidden: Bool
    if activeGlideLivePreview != nil {
      expandHidden = true
      closeHidden = true
      dividerHidden = true
    } else {
      // 只要组字有候选就提供，与设计稿一致。网格列出会话的完整结果，所以会话不持有的列表不提供这个控件：英文联想和手写识别结果。
      // 上屏后联想没有组字，但候选同样是会话的，展开键和关闭键按用户在「联想栏按键」里选的样式出现（`NextWordPredictionButtons`）。
      let prediction = visibleCandidatesArePrediction && visibleDiagnostic == nil
      let buttons = prediction ? NextWordPredictionButtons.style(in: session.sharedPreferences) : .expandOnly
      expandHidden = !(hasComposition || prediction) || visibleCandidates.isEmpty || visibleDiagnostic != nil
        || !buttons.allowsExpand(prediction: prediction)
      closeHidden = !buttons.showsClose(prediction: prediction)
      dividerHidden = expandHidden && closeHidden
    }
    var changed = false
    if expandCandidatesButton.isHidden != expandHidden {
      expandCandidatesButton.isHidden = expandHidden
      changed = true
    }
    if closePredictionButton.isHidden != closeHidden {
      closePredictionButton.isHidden = closeHidden
      changed = true
    }
    if expandDivider.isHidden != dividerHidden {
      expandDivider.isHidden = dividerHidden
      changed = true
    }
    return changed
  }

  /// 在候选行完成几何布局后同步展开按钮高亮底衬并按需触发首次显现弹簧。
  private func finalizeExpandControlAppearance() {
    if activeGlideLivePreview == nil {
      let skin = activeSkin
      topStripModeTransitionController.syncExpandButtonHighlightGeometry(
        on: expandCandidatesButton,
        tintColor: candidatePalette?.secondary ?? skin.secondary
      )
    }
    topStripModeTransitionController.animateExpandControlsVisibilityIfNeeded(
      expandButton: expandCandidatesButton,
      closeButton: closePredictionButton,
      divider: expandDivider,
      style: candidateTransitionStyle
    )
  }

  /// 联想候选栏上的关闭键：送取消清掉上屏后联想。引擎对联想的取消报已处理，不上屏、不往文档写任何字符（空格会选中高亮的一条），已上屏的词序照旧保留；候选清空后候选条换回工具栏。候选网格开着时先收起，再取消。
  private func dismissPrediction() {
    playInputClick()
    guard enginePrediction else {
      renderCandidateStrip()
      return
    }
    if candidatePanel != nil { closeKeyboardPicker() }
    render(session.cancel())
  }

  // The engine's local input modes open on a capital carried with a shift-only modifier, which this
  // keyboard has no key for. While nothing is being composed the strip's own name is dead space, so
  // it doubles as the way in; during a composition it goes back to showing the preedit and the menu
  // is withdrawn, because a mode cannot open on top of a composition anyway.
  // `key` is the mode's field in the shared `local_modes` preference.
  private static let localInputModes = [
    (trigger: "U", title: "Unicode 码点", key: "unicode"),
    (trigger: "T", title: "日期时间", key: "date_time"),
    (trigger: "J", title: "超级简拼", key: "super_jianpin"),
    (trigger: "K", title: "快捷短语", key: "quick_phrase"),
    (trigger: "Y", title: "英文补全", key: "temporary_english"),
    (trigger: "E", title: "表情", key: "emoji"),
    (trigger: "M", title: "颜文字", key: "kaomoji"),
    (trigger: "R", title: "临时日语", key: "temporary_japanese"),
    (trigger: "C", title: "拆字", key: "chaizi"),
    // 「/ 指令」不是 Shift 加字母：中文标点下没有输入时按 / 打开，`openLocalInputMode` 把它当标点交给会话。指令表插件在这里起作用。
    (trigger: "/", title: "指令", key: "command"),
  ]

  /// 默认关闭的模式，与 client-core 的 `LocalModePreferences` 相同：文档里没写时 / 指令是关的，其余是开的。
  static let localInputModesOffByDefault: Set<String> = ["command"]

  /// The modes the settings app leaves on. The Engine refuses to open a mode turned off there, so offering one would be a menu entry that does nothing.
  private var enabledLocalInputModes: [(trigger: String, title: String, key: String)] {
    Self.enabledLocalInputModes(in: session.sharedPreferences)
  }

  /// 文档里开着的本地输入模式，按菜单顺序。不是 private：测试会固定它。
  static func enabledLocalInputModes(in preferences: [String: Any]?) -> [(trigger: String, title: String, key: String)] {
    let stored = preferences?["local_modes"] as? [String: Any] ?? [:]
    return localInputModes.filter { stored[$0.key] as? Bool ?? !localInputModesOffByDefault.contains($0.key) }
  }

  private func updatePreeditButton() {
    if let preview = activeGlideLivePreview {
      let drawnTitle = separateReadingRow ? preview.reading : ""
      if var configuration = preeditButton.configuration {
        configuration.title = drawnTitle
        configuration.image = nil
        preeditButton.configuration = configuration
      }
      let collapsed = drawnTitle.isEmpty && !separateReadingRow
      inlineReadingCollapse?.isActive = collapsed
      if preeditButton.isHidden != collapsed { preeditButton.isHidden = collapsed }
      if appliedPreeditMenuKey != "none" {
        appliedPreeditMenuKey = "none"
        preeditButton.menu = nil
        preeditButton.showsMenuAsPrimaryAction = false
      }
      preeditButton.accessibilityLabel = preview.reading
      preeditButton.accessibilityValue = preview.reading
      preeditButton.accessibilityHint = nil
      preeditButton.accessibilityTraits = .staticText
      return
    }
    let idle = visiblePreedit.isEmpty
    let modeName = Self.localInputModes.first { $0.trigger == localModeTrigger }?.title
    let title = isInLocalMode && visiblePreedit == localModeTrigger
      ? (modeName ?? visiblePreedit)
      : (idle ? (isChineseMode ? "iBoard" : "英文输入") : visiblePreedit)
    // 未确认拼音已改在候选词上方独立拼音行或宿主输入框中展示，候选栏左侧不再重复占位，也不在左上角保留编辑笔图标；14/18 键在单独的 `separateReadingRow` 上展示读音。
    let showsTopPinyinRow = showsNativeNineKeyTopSpellingRow
      || (usesNativeNineKeyTopSpellingRow && hasComposition && isChineseMode && !isInLocalMode)
    let style: CandidatePreeditStyle = separateReadingRow ? .pinyin : .empty
    let drawnTitle = showsTopPinyinRow
      ? ""
      : (idle || title != visiblePreedit || !inputScheme.hasSpellingCaret
          ? title
          : visibleCaretSpelling.map { visiblePhrasePrefix + $0 } ?? style.title(
            composition: visiblePreedit, phrasePrefix: visiblePhrasePrefix,
            localModeName: isInLocalMode ? modeName : nil))
    if var configuration = preeditButton.configuration {
      configuration.title = drawnTitle
      configuration.image = nil
      preeditButton.configuration = configuration
    }
    // 读音并入候选行时，没有在组的内容或标题为空时这一段收成零宽，让候选直接贴左边对齐；单独一行时仍保留读音行与空闲本地输入菜单。
    let collapsed = (idle || drawnTitle.isEmpty) && !separateReadingRow
    inlineReadingCollapse?.isActive = collapsed
    if preeditButton.isHidden != collapsed { preeditButton.isHidden = collapsed }

    let modes = idle && supportsLocalTools ? enabledLocalInputModes : []
    let offersModes = idle && supportsLocalTools && !modes.isEmpty
    let menuKey = offersModes ? "local|" + modes.map { "\($0.trigger):\($0.key)" }.joined(separator: ",") : "none"
    if appliedPreeditMenuKey != menuKey {
      appliedPreeditMenuKey = menuKey
      preeditButton.menu = offersModes
        ? UIMenu(
          title: "本地输入",
          children: modes.map { mode in
            UIAction(title: mode.title) { [weak self] _ in
              self?.openLocalInputMode(mode.trigger)
            }
          })
        : nil
      preeditButton.showsMenuAsPrimaryAction = offersModes
    }
    preeditButton.accessibilityLabel = offersModes ? "本地输入模式" : title
    preeditButton.accessibilityValue = offersModes ? nil : title
    preeditButton.accessibilityHint = nil
    preeditButton.accessibilityTraits = offersModes ? .button : .staticText
  }

  func openLocalInputMode(_ trigger: String) {
    playInputClick()
    // / 指令要中文标点、没有输入；英文标点下按 / 只会写出一个斜杠，所以先问会话 `/` 此刻能不能打开它。
    if trigger == "/" && !session.slashOpensCommandMode() {
      showDiagnostic("切到中文标点后才能打开指令（/ 模式）")
      renderCandidateStrip()
      return
    }
    localModeTrigger = trigger
    showsSymbols = false
    render(trigger == "/" ? session.handlePunctuation("/") : session.openLocalMode(trigger))
  }

  private func chineseOutput(_ text: String, source: Int? = nil) -> String {
    if source == 18 { return text }
    if !inputScheme.writesChinese || localModeTrigger == "R" { return text }
    return ChineseTextConversion.outputString(text, traditional: usesTraditionalOutput)
  }

  /// 重取双拼键面提示表。提示表不在 `LetterCaseInputs` 里，只换表的话下一次 `updateLetterCaseControls` 会当作没变而不重画，所以表变了就作废上次的输入；重画留给调用方。
  ///
  /// The hints come from the engine's own profile for the scheme the session is running, so they are refreshed wherever the scheme is, and cannot drift from what the keys actually produce. 粤语双拼与普通粤拼是同一个引擎方案，只有键盘知道选的是哪一个；普通粤拼完整拼写，不画提示。
  private func refreshShuangpinKeyHints() {
    let hints = inputScheme == .cantoneseShuangpin
      ? session.cantoneseShuangpinKeyHints() : session.shuangpinKeyHints()
    guard hints != shuangpinKeyHints else { return }
    shuangpinKeyHints = hints
    appliedLetterCaseInputs = nil
  }

  private func updateSchemeButton() {
    refreshShuangpinKeyHints()
    nineKeyShuangpinLayout = inputScheme == .nineKeyShuangpin ? try? .current(in: session.sharedPreferences) : nil
    updateLetterCaseControls()

    // 输入方式画设计稿的键盘线框图标；方案本身作为按钮的值朗读，并在它打开的选择器里显示。
    schemeButton.apply(skin: activeSkin)
    schemeButton.accessibilityIdentifier = "schemeButton"
    schemeButton.accessibilityLabel = "选择输入方案"
    schemeButton.accessibilityValue = inputScheme.title
    updateKeyboardLayout()
  }

  private func toggleLayout() {
    let previousRequestedHeight = keyboardHeightConstraint?.constant ?? 0
    playInputClick()
    showsSymbols.toggle()
    updateKeyboardLayout()
    // 全拼的分词键只在字母层成立；数字页上的输入会把它按符号层重画成 ⇧，回到字母层时要按字母层重画。
    updateLetterCaseControls()
    topBandCoordinator?.handleRequestedHeightChanged(
      from: previousRequestedHeight,
      to: keyboardHeightConstraint?.constant ?? 0
    )
  }

  private var usesCustomQuickPunctuation: Bool {
    isChineseMode && !isInLocalMode && !inputScheme.writesAsciiPunctuation && !writesJapaneseComma
      && KeyboardLayoutPreference.quickPunctuationSymbols != KeyboardLayoutPreference.defaultQuickPunctuationSymbols
  }

  private var quickPunctuationSymbols: [String] {
    // Korean and Vietnamese write half-width ASCII marks, the same menu English offers.
    guard isChineseMode, !isInLocalMode, !inputScheme.writesAsciiPunctuation else { return [",", ".", "?", "!", ":", ";", "@"] }
    if inputScheme.isJapanese { return ["、", "。", "？", "！", "「", "」", "・"] }
    return KeyboardLayoutPreference.quickPunctuationSymbols
  }

  private func updateLetterRowInsets() {
    let layout = KeyboardLayoutPreference.geometry
    let keySpacing = effectiveKeySpacing
    let keysWidth = KeyboardOneHandLayout.keysWidth(
      available: keyRowWidth, mode: appliedOneHanded ?? .off, formFactor: formFactor)
    if letterRowViews.count > 1, let row = letterRowViews[1] as? UIStackView {
      // 手机的中间一排在居中且不显示 `;` 时，左右各缩进 `0.5 * pitch`，使 9 键与首排 10 键严格等宽；
      // `;` 显示时用它填上空位；iPad 的中间一排缩进 2.5% 开始，以回车结尾（`TabletLetterLayout`）。
      let margins: UIEdgeInsets
      if keyFaceFormFactor == .tablet {
        margins = UIEdgeInsets(top: 0, left: keysWidth * TabletLetterLayout.middleRowLeadingInset, bottom: 0, right: 0)
      } else {
        let inset: CGFloat = layout.centeredLetters && !showsSemicolonKey && keysWidth > 0
          ? (lokeyStyleActive
             ? LokeyLayoutMetrics.middleRowHorizontalInset(keysWidth: keysWidth, keySpacing: keySpacing)
             : KeyboardFormFactor.phoneMiddleRowHorizontalInset(keysWidth: keysWidth, keySpacing: keySpacing))
          : 0
        margins = UIEdgeInsets(top: 0, left: inset, bottom: 0, right: inset)
      }
      if row.layoutMargins != margins || !row.isLayoutMarginsRelativeArrangement {
        row.isLayoutMarginsRelativeArrangement = true
        row.layoutMargins = margins
        if row.bounds.width > 0 { row.layoutIfNeeded() }
      }
    }
    if letterRowViews.count > 2, let thirdRow = letterRowViews[2] as? UIStackView,
       let shift = shiftButton, let mButton = phoneThirdRowLastLetter {
      // 手机非分离式 26 键第三排让 `⇧`/`⌫` 取自 `phoneThirdRowEdgeLayout`（Lokey 样式下为 `max(keyW*1.348, 42)` 并留约 14.9pt 宽缓冲），
      // 使 `Z..M` 精准落入与 `S..K` 对齐的 7 格中央并保持全盘 26 字母完全等宽；平板与分离式键盘恢复默认键距。
      let useAlignedEdges = keyFaceFormFactor == .phone && !splitKeyboardShown && keysWidth > 9 * keySpacing
      let targetWidth: CGFloat
      let targetGap: CGFloat
      if useAlignedEdges {
        let edge = lokeyStyleActive
          ? LokeyLayoutMetrics.thirdRowEdgeLayout(keysWidth: keysWidth, keySpacing: keySpacing)
          : KeyboardFormFactor.phoneThirdRowEdgeLayout(keysWidth: keysWidth, keySpacing: keySpacing)
        targetWidth = edge.width
        targetGap = edge.gap
      } else {
        targetWidth = Self.phoneLetterEdgeWidth
        targetGap = UIStackView.spacingUseDefault
      }
      var changed = false
      if let shiftWidth = phoneShiftWidth, abs(shiftWidth.constant - targetWidth) > 0.01 {
        shiftWidth.constant = targetWidth
        changed = true
      }
      if let deleteWidth = phoneDeleteWidth, abs(deleteWidth.constant - targetWidth) > 0.01 {
        deleteWidth.constant = targetWidth
        changed = true
      }
      func applyCustomSpacing(_ view: UIView) {
        let current = thirdRow.customSpacing(after: view)
        let same = targetGap == UIStackView.spacingUseDefault
          ? current == UIStackView.spacingUseDefault
          : current != UIStackView.spacingUseDefault && abs(current - targetGap) <= 0.01
        if !same {
          thirdRow.setCustomSpacing(targetGap, after: view)
          changed = true
        }
      }
      applyCustomSpacing(shift)
      applyCustomSpacing(mButton)
      if changed, thirdRow.bounds.width > 0 { thirdRow.layoutIfNeeded() }
    }
    updateSymbolLayerLokeyGeometry()
    updateLokeyActionWidthConstants()
  }

  private func applyLayoutPreferences() {
    guard actionRow != nil else { return }
    let layout = KeyboardLayoutPreference.geometry
    let keySpacing = effectiveKeySpacing
    let rowSpacing = keyRowSpacing
    let nativeNineRowSpacing = effectiveIOSNativeNineKeyRowSpacing
    iosNativeNineKeyView?.applySpacing(row: nativeNineRowSpacing, key: keySpacing)
    updateLetterRowInsets()
    guard appliedLayout != layout || appliedEffectiveRowSpacing != rowSpacing
      || appliedEffectiveKeySpacing != keySpacing
      || appliedNativeNineRowSpacing != nativeNineRowSpacing else { return }
    appliedLayout = layout
    appliedEffectiveRowSpacing = rowSpacing
    appliedEffectiveKeySpacing = keySpacing
    appliedNativeNineRowSpacing = nativeNineRowSpacing
    keyboardRoot?.spacing = rowSpacing
    keyColumn.spacing = keyColumnSpacing
    actionRow.spacing = keySpacing
    nineGrid?.spacing = rowSpacing
    nineControls?.spacing = rowSpacing
    numberPadSidebar.spacing = rowSpacing
    numberPadOperators.spacing = rowSpacing
    // 侧边数字键盘的行距和键距与九宫格相同，三行才逐行对得齐。
    oneHandSidePadGrid.spacing = rowSpacing
    oneHandSidePadStack.spacing = rowSpacing
    strokeKeys?.applySpacing(row: rowSpacing, key: keySpacing)
    iosNativeNineKeyView?.applySpacing(row: nativeNineRowSpacing, key: keySpacing)
    nineKeyHeight.constant = rowSpacing * 2
    japaneseHeight?.constant = Self.japaneseKeyBlockHeight
    // 分几步拼出来：写成一个长的 + 表达式时，CI 上的编译器会在类型推断上超时。
    var keyRows: [UIView] = letterRowViews
    if let numberRowView { keyRows.append(numberRowView) }
    if let symbolExtraRowView { keyRows.append(symbolExtraRowView) }
    keyRows += zhuyinRowViews
    keyRows += fourteenKeyRowViews
    keyRows += eighteenKeyRowViews
    keyRows += symbolRowViews
    keyRows += symbolLayerRowViews as [UIView]
    keyRows += nineKeyRows
    keyRows += oneHandSidePadRows as [UIView]
    for row in keyRows {
      (row as? UIStackView)?.spacing = keySpacing
    }
    actionRow.spacing = keySpacing
    for width in splitGapWidths { width.constant = -2 * layout.keySpacing }
    nineKeyContainer.spacing = keySpacing
    if let old = nineSidebarWidth, let sidebar = old.firstItem as? UIView {
      old.isActive = false
      nineSidebarWidth = sidebar.widthAnchor.constraint(equalTo: nineKeyContainer.widthAnchor, multiplier: layout.sidebarRatio)
      nineSidebarWidth?.isActive = true
    }
    standardActionWidths[0].constant = 48.4
    standardActionWidths[1].constant = 44
    standardActionWidths[2].constant = 59.4
    quickPunctuationWidth?.constant = 44
    updateShortcutButtons()
    // 行距计入键盘高度，而不是从按键高度里扣出来。
    updatePreferredKeyboardHeight()
  }

  /// `updateKeyboardLayout` 的全部依赖；任一状态变化都必须使布局缓存失效。
  /// 工具栏表情入口也决定数字页底行的按钮，不能只记录几何与输入方案。
  private struct KeyboardLayoutInputs: Equatable {
    let chinese: Bool
    let scheme: ChineseInputScheme
    /// 正在画的字母网格；同一双拼方案在 14 键和 18 键之间切换也要重新布局。
    let letterGrid: LetterKeyGrid?
    let localMode: String
    let symbols: Bool
    let moreSymbols: Bool
    let toolbarEmojiAvailable: Bool
    let globe: Bool
    let geometry: KeyboardGeometry
    let formFactor: KeyboardFormFactor
    /// 键面按哪种形态画（iPad 单手时是手机的），见 `keyFaceFormFactor`。
    let keyFace: KeyboardFormFactor
    let fullKeys: Bool
    let split: Bool
    /// 「按键布局」的样式与数字行，以及数字行此刻放不放得下（手机横屏不画）；屏幕方向或尺寸档位变化时同步刷新边距、排距与底行占比。
    let keyStyle: TouchKeyLayoutStyle
    let numberRowFits: Bool
    let landscape: Bool
    let largeScreen: Bool
    /// Lokey 屏幕分档变化时刷新对应档位的边距、键距、排距、圆角与高度。
    let lokeyProfile: LokeyScreenProfile
    /// 网址或邮箱语境会调整底行独立句点与常用标点键面。
    let urlOrEmailContext: UIKeyboardType
    /// 数字类输入框具体语境（`.numberPad` / `.decimalPad` / `.asciiCapableNumberPad` / `.phonePad` / `.numbersAndPunctuation`），便于不同数字键盘之间直接切换焦点时实时刷新左下角与副标。
    let numericPadContext: UIKeyboardType
  }

  /// 字母键面只有在这些输入变化时才需要重写。候选变化不会影响键面，连续打字时可以复用上一次配置。
  private struct LetterCaseInputs: Equatable {
    let chinese: Bool
    let scheme: ChineseInputScheme
    let state: LetterCaseState
    let localMode: String
    let casedLetters: Bool
    let korean: Bool
    let swipeSymbols: Bool
    let shuangpinHints: Bool
    let cornerHints: Bool
    let lokeyStyle: Bool
  }

  private struct SpellingStripInputs: Equatable {
    let spellings: [String]
    let inReadingRow: Bool
  }

  private var layoutInputs: KeyboardLayoutInputs {
    KeyboardLayoutInputs(
      chinese: isChineseMode, scheme: inputScheme, letterGrid: typesLetterGrid ? letterGrid : nil, localMode: currentLocalMode,
      symbols: showsSymbols, moreSymbols: showsMoreSymbols,
      toolbarEmojiAvailable: toolbarEmojiAvailable, globe: needsInputModeSwitchKey,
      geometry: KeyboardLayoutPreference.geometry,
      formFactor: formFactor, keyFace: keyFaceFormFactor, fullKeys: KeyboardLayoutPreference.tabletFullKeys,
      split: wantsSplitKeyboard, keyStyle: activeKeyLayoutStyle, numberRowFits: numberRowFits,
      landscape: isLandscape, largeScreen: phonePaddingLargeScreen,
      lokeyProfile: currentLokeyProfile,
      urlOrEmailContext: KeyboardContextBottomPolicy.showsIndependentPeriodKey(keyboardType: inputContext.keyboardType) ? inputContext.keyboardType : .default,
      numericPadContext: KeyboardInputContext.prefersNumericOrSymbolLayer(inputContext.keyboardType) ? inputContext.keyboardType : .default)
  }

  private var toolbarEmojiAvailable: Bool {
    !toolbarHidden && TouchToolbarPreference(in: session.sharedPreferences).emoji
  }

  /// 键盘此刻是否横屏。有窗口场景时按它的界面方向；没有时（例如测试里还没进窗口的控制器）退回到竖直 size class：手机横屏是 compact，iPad 两个方向都是 regular，于是按竖屏处理，不会误画分离式键盘。测试用 `traitOverrides` 把它设成 compact 来模拟 iPad 横屏。
  private var isLandscape: Bool {
    view.window?.windowScene?.interfaceOrientation.isLandscape ?? (traitCollection.verticalSizeClass == .compact)
  }

  /// 此刻该不该画横屏分离式键盘：iPad（平板形态、横屏、iPad 的开关打开）或 iPhone（横屏、屏幕够宽、iPhone 的开关打开，`KeyboardSplitLayout.phoneIsActive`），而且当前显示的是会分开的字母布局。开关放在最后读，竖屏不读 App Group。
  private var wantsSplitKeyboard: Bool {
    guard !numberPadShown, !typesLetterGrid else { return false }
    let formFactor = formFactor
    let landscape = isLandscape
    let active = KeyboardSplitLayout.isActive(
      formFactor: formFactor, landscape: landscape, enabled: KeyboardLayoutPreference.tabletSplit)
      || KeyboardSplitLayout.phoneIsActive(
        idiom: traitCollection.userInterfaceIdiom, formFactor: formFactor, landscape: landscape,
        rowWidth: keyRowWidth,
        keySpacing: CGFloat(KeyboardLayoutPreference.keySpacing), enabled: KeyboardLayoutPreference.phoneLandscapeSplit)
    guard active else { return false }
    return KeyboardSplitLayout.splitsLayout(scheme: inputScheme, chinese: isChineseMode, localMode: isInLocalMode)
  }

  /// 旋转、台前调度改窗口大小、停靠与浮动切换，或者键盘再次出现时读到新的开关值，都可能让分离与否变化；只有真的变了才重新布局。
  private func updateSplitKeyboardIfNeeded() {
    guard actionRow != nil, wantsSplitKeyboard != splitKeyboardShown else { return }
    updateKeyboardLayout()
  }

  /// Rebuild the keyboard only when something it depends on moved.
  ///
  /// This used to run on every keystroke, from `updateSpellingStrip`. Laying the whole keyboard
  /// out costs the same whether or not anything changed, and between two letters of the same word
  /// nothing does.
  private func updateKeyboardLayoutIfNeeded() {
    updateNineKeySidebar()
    let inputs = layoutInputs
    guard appliedLayoutInputs != inputs else { return }
    appliedLayoutInputs = inputs
    updateKeyboardLayout()
  }

  /// 拼音与标点只交换侧栏内容，不改变网格和底行约束。字母层用自定义符号表时标点列换成 `customSidebarScroll`，组字时同样被拼音盖住。
  private func updateNineKeySidebar() {
    let hasSpellings = sidebarCarriesSpellings
    let numberPad = numberPadShown
    let custom = !builtLetterSidebar.isEmpty
    spellingScrollView.isHidden = !hasSpellings
    punctuationStack.isHidden = hasSpellings || numberPad || custom
    if customSidebarScroll.isHidden != (hasSpellings || numberPad || !custom) {
      customSidebarScroll.isHidden = hasSpellings || numberPad || !custom
    }
    numberPadSidebar.isHidden = !numberPad
  }

  private func updateSymbolKeyFaces() {
    // Chinese punctuation only appears in Chinese mode. Local utilities and dedicated English input send the literal ASCII key value, so their labels must follow their insertion path. Korean and Vietnamese write ASCII marks too. Zhuyin's panel writes its marks itself, by the punctuation switch, so its faces follow that switch too.
    let sendsChinesePunctuation = isChineseMode && !isInLocalMode && !inputScheme.writesAsciiPunctuation
      && (!typesZhuyin || zhuyinWritesChinesePunctuation)
    // 不在手机 26 键底行时，， 键是快捷标点键，键面是第一个快捷标点（`updateKeyboardLayout`）。
    // 日语的逗号写作 、，手机底行的逗号键就画 、，按下也发 、。
    let japaneseComma = writesJapaneseComma
    let contextPunctuation = KeyboardContextBottomPolicy.quickPunctuationFace(
      keyboardType: inputContext.keyboardType,
      customQuickPunctuation: usesCustomQuickPunctuation) != nil
    let contextPeriod = KeyboardContextBottomPolicy.showsIndependentPeriodKey(keyboardType: inputContext.keyboardType)
    for face in symbolKeyFaces {
      if face.key === quickPunctuationButton {
        guard !contextPunctuation, (phoneBottomRowShown || nineKeyPunctuationRowShown) && !usesCustomQuickPunctuation else { continue }
      }
      if face.key === periodKey, contextPeriod { continue }
      let styled = Self.chineseSymbolFace(
        face.ascii, cornerQuotes: currentCornerQuotes, hollowBrackets: currentHollowBrackets,
        enumerationCommaBackslash: currentEnumerationCommaBackslash,
        enumerationCommaSlash: currentEnumerationCommaSlash) ?? face.chinese
      let chinese = japaneseComma && face.key === quickPunctuationButton ? "、" : styled
      let title = sendsChinesePunctuation ? chinese : face.ascii
      guard face.key.configuration?.title != title || face.key.accessibilityLabel != "符号 \(title)" else { continue }
      face.key.configuration?.title = title
      face.key.accessibilityLabel = "符号 \(title)"
    }
    // 26 键的 ， 长按输入的句号跟随句号键面；手写底行的 ， 长按输入的是 ？，不在这里改。
    if let key = quickPunctuationButton as? KeyboardKeyButton, key.cornerHint != nil, !isHandwritingVisible {
      key.cornerHint = periodKey.configuration?.title ?? "."
    }
    // 藏文方案下 `=` 键显示它实际发出的 `+`。
    if let key = tibetanPlusKey {
      let title = Self.symbolRowKey("=", tibetan: typesTibetan)
      if key.configuration?.title != title {
        key.configuration?.title = title
        key.accessibilityLabel = "符号 \(title)"
      }
    }
  }

  /// 大千注音、14 键和 18 键的各排第一次要画时才建，建好后一直留着。首次出现的键盘原来把每种方案的键都建好再藏起来，两百多个按键里这三种占了将近八十个，挡在第一帧前面，而大多数人从来不用它们。
  ///
  /// 在 `updateKeyboardLayout` 的最前面调用，后面的键距、iPad 宽度和显隐都照常落到新建的行上。
  private func ensureAlternateLetterRows() {
    guard actionRow != nil, isChineseMode, !isInLocalMode, !showsSymbols else { return }
    if inputScheme.isZhuyin && zhuyinRowViews.isEmpty {
      zhuyinRowViews = ZhuyinKeyLayout.rows.enumerated().map { index, row in
        makeZhuyinRow(row, includesDelete: index == ZhuyinKeyLayout.rows.count - 1)
      }
      insertAlternateLetterRows(zhuyinRowViews, before: fourteenKeyRowViews.first ?? eighteenKeyRowViews.first ?? nineKeyContainer)
    }
    switch letterGrid {
    case .fourteenKey where fourteenKeyRowViews.isEmpty:
      fourteenKeyRowViews = FourteenKeyLayout.rows.enumerated().map { index, row in
        makeLetterGridRow(row, grid: .fourteenKey, includesEdges: index == FourteenKeyLayout.rows.count - 1)
      }
      insertAlternateLetterRows(fourteenKeyRowViews, before: eighteenKeyRowViews.first ?? nineKeyContainer)
    case .eighteenKey where eighteenKeyRowViews.isEmpty:
      eighteenKeyRowViews = EighteenKeyLayout.rows.enumerated().map { index, row in
        makeLetterGridRow(row, grid: .eighteenKey, includesEdges: index == EighteenKeyLayout.rows.count - 1)
      }
      insertAlternateLetterRows(eighteenKeyRowViews, before: nineKeyContainer)
    default: break
    }
  }

  /// 把后建的几排按原来的顺序插进按键列（字母行之后、九键外框之前），先藏着，并补上原来在 `installKeyboard` 里给的东西：与底行等高的约束（`updateKeyboardLayout` 末尾按显隐启用）和当前键距（`applyLayoutPreferences` 只在几何变化时才重设）。
  private func insertAlternateLetterRows(_ rows: [UIView], before anchor: UIView) {
    var index = keyColumn.arrangedSubviews.firstIndex(of: anchor) ?? keyColumn.arrangedSubviews.count
    let keySpacing = effectiveKeySpacing
    for row in rows {
      row.isHidden = true
      (row as? UIStackView)?.spacing = keySpacing
      keyColumn.insertArrangedSubview(row, at: index)
      index += 1
      standardRowHeights.append((row, row.heightAnchor.constraint(equalTo: actionRow.heightAnchor)))
    }
    // `decorateKey` 建键时按键还不在窗口里，动态的阴影色按默认外观解析；首屏建的键由 `viewWillAppear` 的 `applyKeyboardSkin` 在窗口里重新解析，键盘开着时才建的行在这里补上。
    let skin = KeyboardTheme.current
    guard view.window != nil, skin.design == nil else { return }
    for case let button as UIButton in rows.flatMap(\.subviews) {
      button.layer.shadowColor = skin.shadowColor.resolvedColor(with: button.traitCollection).cgColor
    }
  }

  private func updateKeyboardLayout() {
    let nextVisualMode = currentKeyboardLayoutVisualMode()
    let shouldAnimateSwitch = view.window != nil
      && isPresented
      && lastLayoutVisualMode != nil
      && lastLayoutVisualMode != nextVisualMode
      && keyColumnContainer.bounds.width > 1
      && keyColumnContainer.bounds.height > 1
    if shouldAnimateSwitch {
      layoutTransitionAnimator.performTransition(in: view, targetView: keyColumnContainer) {
        applyKeyboardLayoutBody()
      }
    } else {
      UIView.performWithoutAnimation {
        applyKeyboardLayoutBody()
      }
    }
    lastLayoutVisualMode = nextVisualMode
    // 任意布局/方案/中英/数字盘切换完成后，若当前布局解析出的分形态皮肤或九键视图主题已变化，立即补刷避免切入九键保留旧外观。
    if !isApplyingKeyboardSkin {
      let targetSkin = activeSkin
      let targetLokey = usesLokeyKeycapStyle
      if appliedKeySkin != targetSkin || appliedLokeyKeycapStyle != targetLokey {
        applyKeyboardSkin(onlyIfChanged: true)
      } else if let nativeNineKey = iosNativeNineKeyView, !nativeNineKey.isHidden,
                nativeNineKey.needsThemeRefresh(for: targetSkin, traits: traitCollection) {
        nativeNineKey.applyTheme(targetSkin)
        styleReturnKey()
      }
    }
  }

  /// 计算当前主键盘布局的视觉模式签名，用于判断是否需要触发布局切换动画。
  private func currentKeyboardLayoutVisualMode() -> KeyboardLayoutVisualMode {
    let kana = isChineseMode && inputScheme == .japaneseNineKey && !isInLocalMode && !showsSymbols
    if kana { return .kana }
    let writes = isChineseMode && inputScheme == .handwriting && !showsSymbols && !isInLocalMode
    if writes { return .handwriting }
    let dachen = isChineseMode && inputScheme.isZhuyin && !isInLocalMode
    if dachen && !showsSymbols { return .zhuyin }
    let strokes = isChineseMode && inputScheme.isStroke && !isInLocalMode
    if strokes && !showsSymbols { return .stroke }
    let fourteenKey = typesLetterGrid && !showsSymbols
    if fourteenKey {
      return letterGrid == .eighteenKey ? .eighteenKey : .fourteenKey
    }
    let numberPad = numberPadShown
    if numberPad { return .numberPad }
    let nineKey = isChineseMode && inputScheme.isMandarinNineKey && !isInLocalMode
    let nineKeyFrame = (nineKey && !showsSymbols) || (strokes && !showsSymbols) || numberPad
    if nineKeyFrame {
      let iosNative = inputScheme == .nineKey && activeKeyLayoutStyle.nineKey == .iosNative
      return iosNative ? .iosNativeNineKey : .nineKey
    }
    if Self.drawsSymbolLayer(symbols: showsSymbols, numberPad: numberPad, dachen: dachen) {
      return .symbolLayer
    }
    if showsSymbols {
      return .legacySymbols
    }
    return .letterRows
  }

  private func applyKeyboardLayoutBody() {
    ensureAlternateLetterRows()
    // 分离与否先定下来：iPad 画横屏分离式键盘时单手让位，单手又决定下面各处按哪种键面画（`keyFaceFormFactor`）。是否分离只看方案、层和设备形态，不看键面。
    splitKeyboardShown = wantsSplitKeyboard
    applyLayoutPreferences()
    applyKeyboardMetrics()
    applyOneHanded()
    standardRowHeights.forEach { $0.1.isActive = false }
    microsoftFinalKey?.isHidden = !showsSemicolonKey
    // 假名九键的键面（`kanaFace`）只在字母层画假名网格（`kana`）；123 和别的键面一样打开数字九宫格，#+= 是设计稿的符号层，两者都用底行，假名网格自己的数字层不再出现。
    let kanaFace = isChineseMode && inputScheme == .japaneseNineKey && !isInLocalMode
    let kana = kanaFace && !showsSymbols
    if kana { ensureJapaneseNineKeyLayout() }
    japaneseKeys?.isHidden = !kana
    japaneseHeight?.constant = Self.japaneseKeyBlockHeight
    japaneseHeight?.isActive = kana
    japaneseKeys?.applyLayout()
    actionRow?.isHidden = kana
    japaneseGlobeButton?.isHidden = !needsInputModeSwitchKey
    japaneseKeys?.setModeColumnFull(needsInputModeSwitchKey)
    let nineKey = isChineseMode && inputScheme.isMandarinNineKey && !isInLocalMode
    let writes = isChineseMode && inputScheme == .handwriting && !showsSymbols && !isInLocalMode
    if writes { ensureHandwritingView() }
    if !writes && isHandwritingVisible { handwritingView?.deactivate() }
    handwritingView?.isHidden = !writes
    if writes { handwritingView?.activate() }
    handwritingActionHeight?.isActive = writes
    // 大千把数字行和四个标点键都用作注音键，所以注音在字母层画自己的四排，代替字母行和数字行；123 与别的键面一样打开数字九宫格，#+= 是原来每排十键的共享符号行（`symbolRowViews`），不是设计稿的符号层。
    let dachen = isChineseMode && inputScheme.isZhuyin && !isInLocalMode
    zhuyinRowViews.forEach { $0.isHidden = !dachen || showsSymbols }
    // 笔画字母层沿用九键外框，数字入口与其他中文方案共用数字九宫格。
    let strokes = isChineseMode && inputScheme.isStroke && !isInLocalMode
    let strokePad = strokes && !showsSymbols
    // 全拼和双拼 14 键、18 键只在字母层画自己的三排键，数字入口共用九宫格。
    let fourteenKey = typesLetterGrid
    let fourteenKeyRows = fourteenKey && !showsSymbols
    let shownGrid = fourteenKeyRows ? letterGrid : nil
    for row in fourteenKeyRowViews where row.isHidden == (shownGrid == .fourteenKey) { row.isHidden = shownGrid != .fourteenKey }
    for row in eighteenKeyRowViews where row.isHidden == (shownGrid == .eighteenKey) { row.isHidden = shownGrid != .eighteenKey }
    updateFourteenKeySeparator()
    let semicolon = fourteenKey && inputScheme == .microsoft
    for (button, key) in letterGridButtons {
      button.configuration?.title = key.face(semicolon: semicolon)
      button.accessibilityLabel = key.accessibilityLabel(semicolon: semicolon)
    }
    let numberPad = numberPadShown
    let nineKeyFrame = (nineKey && !showsSymbols) || strokePad || numberPad
    let symbolLayer = Self.drawsSymbolLayer(symbols: showsSymbols, numberPad: numberPad, dachen: dachen)
    let letterRowsShown = !(showsSymbols || nineKeyFrame || writes || kana || dachen || fourteenKey)
    letterRowViews.forEach { $0.isHidden = !letterRowsShown }
    keyColumn.spacing = keyColumnSpacing
    oneHandSidePadStack.spacing = keyRowSpacing
    applyTabletLetterKeys()
    let fullKeys = keyFaceFormFactor.canShowFullKeys && KeyboardLayoutPreference.tabletFullKeys
    // 「数字行与 Tab 键」的数字行按键盘形态取：iPad 单手时键面是手机的、不画 Tab，1 到 0 这一排照画，排数与双手时相同，单手开关不改键盘高度。
    let fullKeyNumberRow = formFactor.canShowFullKeys && KeyboardLayoutPreference.tabletFullKeys
    let sourceHandwriting = isChineseMode && inputScheme == .handwriting && !isInLocalMode
    // 「按键布局」的顶部数字行（`touch_number_row`）：26 键、14 键和 18 键的字母层上方一排 1 到 0，手机横屏不画；这些键面的数字和符号页用补充行保持同样的五排高度，切层时键盘不跳。iPad 没开「数字行与 Tab 键」时与手机一样按它画，与 Android、HarmonyOS 的平板相同；开着时 iPad 全尺寸 26 键画自己的数字行和 Tab，14 键和 18 键仍按它画。
    let touchNumberRow = keyLayoutStyle.numberRow && numberRowFits
    let numberRowShown = !showsSymbols
      && ((letterRowsShown && (fullKeyNumberRow || touchNumberRow)) || (fourteenKeyRows && touchNumberRow))
    if numberRowShown { ensureNumberRow() }
    if numberRowView?.isHidden == numberRowShown { numberRowView?.isHidden = !numberRowShown }
    let extraRowShown = showsSymbols && !nineKey && !sourceHandwriting && !kanaFace && !dachen && !strokes
      && (fourteenKey ? touchNumberRow : fullKeyNumberRow || touchNumberRow)
    if extraRowShown { ensureSymbolExtraRow() }
    if symbolExtraRowView?.isHidden == extraRowShown { symbolExtraRowView?.isHidden = !extraRowShown }
    let legacySymbolRowsShown = showsSymbols && !kana && !nineKeyFrame && !symbolLayer
    if legacySymbolRowsShown { ensureSymbolRows() }
    if symbolLayer { ensureSymbolLayerRows() }
    // 26 键的上下留白和多出的排间距看字母行是否显示，等这一趟各行的显隐都定下来再设。
    applyPhoneLetterVerticalPadding()
    tabKey?.isHidden = !fullKeys
    let rowPunctuation = keyFaceFormFactor.showsLetterRowPunctuation
    for key in letterRowPunctuationKeys where key.isHidden == rowPunctuation { key.isHidden = !rowPunctuation }
    // 横屏分离式键盘：每排的中缝和右半的第二个空格一起显示或隐藏。九键、笔画、假名、大千和手写不分（wantsSplitKeyboard），它们的符号页也跟着不分。
    let split = splitKeyboardShown
    let tabletFace = keyFaceFormFactor == .tablet
    for gap in splitGaps {
      let shown = split && !(gap === tabletOnlySplitGap && !tabletFace) && !(gap === phoneOnlySplitGap && tabletFace)
      if gap.isHidden == shown { gap.isHidden = !shown }
    }
    if splitSpaceButton?.isHidden == split { splitSpaceButton?.isHidden = !split }
    // 数字页复用三列网格，原方案与 Engine 的组码布局不变；改排 iOS 原生的 4×3：左栏和右列整体隐藏，
    // 底行换成原生的 返回 |（🌐）| 0 | ⌫（`TouchBottomRowLayout.numberPadNative`），三排网格加底行正好四排等高。
    let nineKeyDigits = numberPad
    // 「iOS 原生」十键样式：同时承载拼音九键字母层与非纯数字框的 5×4 数字层；
    // 纯数字框仅在数字层（`numberPad == true`）呈现 4×3 拨号数字盘，切回九键字母层时必须保持 `IOSNativeNineKeyView`，避免退回传统大按钮九键并跳高 21pt。
    let iosNativeNineKey = nineKeyFrame && isChineseMode && !isInLocalMode
      && inputScheme == .nineKey && activeKeyLayoutStyle.nineKey == .iosNative
      && !(numberPad && KeyboardInputContext.prefersNumericPad(inputContext.keyboardType))
    if iosNativeNineKey {
      ensureIOSNativeNineKeyLayout()
    } else if nineKeyFrame {
      ensureNineKeyLayout()
    }
    iosNativeNineKeyView?.isHidden = !iosNativeNineKey
    iosNativeNineKeyView?.setNumericMode(numberPad)
    iosNativeNineKeyView?.setGlobeShown(needsInputModeSwitchKey)
    iosNativeNineKeyView?.updateState(composing: hasComposition, spellings: currentNineKeySpellings)
    updateNineKeyStripSpellingBar()
    nineKeyContainer.isHidden = !nineKeyFrame || iosNativeNineKey
    if nineKeyLayoutInstalled {
      nineGrid?.isHidden = strokePad
      strokeKeys?.isHidden = !strokePad
      nineKeyRows.forEach { $0.isHidden = !nineKeyFrame || strokePad || iosNativeNineKey }
      applyNineKeyDigitLayer(nineKeyDigits)
      if let sidebar = nineKeySidebarView { sidebar.isHidden = numberPad }
      if let controls = nineControls { controls.isHidden = numberPad }
    }
    // 九键「右侧大回车」：拼音九键、九键双拼和笔画自己的字母层；数字层改排原生网格后不再有回车列。
    let tallReturn = nineKeyFrame && !numberPad && !iosNativeNineKey && (nineKey || strokes) && activeKeyLayoutStyle.nineKey == .tallReturn
    if nineKeyLayoutInstalled {
      applyNineKeyTallReturn(tallReturn)
      applyNineKeyClosingCovered(tallReturn)
    }
    // 「符」与「123」互换过的字母层底行：中文 26 键只有逗号句号在空格两侧样式带 符，非中文 26 键方案仍带 符 时亦适用；英文 26 键已去掉 符，不受影响。
    let letterFaceSymbolFirst = keyFaceFormFactor == .phone && activeKeyLayoutStyle.symbolFirst
      && isChineseMode
      && !nineKey && !strokes && !fourteenKey && !sourceHandwriting && !kanaFace && !dachen
      && (!drawsChineseTwentySixKey || activeKeyLayoutStyle.twentySixKey == .commaPeriod)
    // 同一条规则用在 #+= 层：这一层的返回键排在字母层 123 那一格（😀 或 符号 | 返回）。
    let symbolLayerSymbolFirst = symbolLayer && letterFaceSymbolFirst
    if nineKeyLayoutInstalled {
      updateNineKeyMiddleKey()
      applySidebarSymbols(activeKeyLayoutStyle)
      updateNineKeySidebar()
    }
    if actionRow != nil {
      if actionRow.isHidden != iosNativeNineKey { actionRow.isHidden = iosNativeNineKey }
      let phoneRow = Self.usesPhoneBottomRow(formFactor: keyFaceFormFactor, nineKeyFrame: nineKeyFrame, handwriting: writes,
                                             kana: kana, fourteenKey: fourteenKeyRows)
      let tabletRow = Self.usesTabletBottomRow(formFactor: keyFaceFormFactor, letterRows: letterRowsShown)
      let style: ActionRowStyle = symbolLayer ? .symbolLayer : nineKeyFrame ? .nineKey : tabletRow ? .tablet : phoneRow ? .phone : .standard
      phoneBottomRowShown = style == .phone
      nineKeyHeight.isActive = nineKeyFrame && !iosNativeNineKey
      let showsLanguage = KeyboardLayoutPreference.geometry.showsBottomLanguage
      let styledRow = styledBottomRow(style: style, letterRows: letterRowsShown, letterGrid: fourteenKeyRows,
                                      numberPad: numberPad, tallReturn: tallReturn, language: showsLanguage)
      // 「中/英键放在空格左边」（`touch_language_key_side`）：手机底行（26 键一族、14/18 键、大千、手写）和九键外框（字母层、数字层、借来的数字九宫格、右侧大回车）在其余排法之后把中/英排到空格左边；iPad 全尺寸底行、123 / #+= 层不动，隐藏了中/英键时不起作用。
      let languageLeft = activeKeyLayoutStyle.languageKeySide == .left && showsLanguage && (style == .phone || style == .nineKey)
      let styledSlots = Set(styledRow?.map(\.slot) ?? [])
      // 数字层改排原生底排后左栏整体隐藏，栏里的 符 一并标记隐藏并停用其等高约束；字母层的 符 照常显示。
      let sidebarSymbols = !numberPad
      if numberPadSymbolsKey?.isHidden == sidebarSymbols { numberPadSymbolsKey?.isHidden = !sidebarSymbols }
      if numberPadSymbolsHeight?.isActive != sidebarSymbols { numberPadSymbolsHeight?.isActive = sidebarSymbols }
      nineKeyPunctuationRowShown = style == .nineKey && styledSlots.contains(.comma)
      arrangeActionRow(style, commaSecondary: style == .phone && letterRowsShown, numberPad: numberPad, styled: styledRow,
                       tallReturn: tallReturn, symbolFirst: symbolLayer ? symbolLayerSymbolFirst : activeKeyLayoutStyle.symbolFirst,
                       languageLeft: languageLeft)
      NSLayoutConstraint.deactivate(activeStyledActionWidths)
      activeStyledActionWidths = []
      NSLayoutConstraint.deactivate(lokeyActionWidthConstraints.map(\.constraint))
      lokeyActionWidthConstraints = []
      NSLayoutConstraint.deactivate(standardActionWidths + nineKeyActionWidths + phoneActionWidths + layerActionWidths
        + tabletActionWidths + phoneExpandedSpaceWidths + nineKeyExpandedSpaceWidths
        + phoneEnglishActionWidths + phoneEnglishExpandedSpaceWidths
        + handwritingActionWidths + handwritingExpandedSpaceWidths
        + tabletExpandedSpaceWidths + tabletSplitExpandedSpaceWidths)
      // iPad 的 26 键底行在回车的位置放第二个 123 和 ⌄，回车在 iPad 上排到第二排字母末尾。
      if tabletLayerButton.isHidden != (style != .tablet) { tabletLayerButton.isHidden = style != .tablet }
      if dismissKeyButton.isHidden != (style != .tablet) { dismissKeyButton.isHidden = style != .tablet }
      // 「右侧大回车」的回车是右列伸下来的那个键（`tallReturnKey`），底行在原来回车的位置留出同宽的空格（`tallReturnSlot`）。
      // 原生数字底排没有回车，回车和「右侧大回车」留出的空格一并隐藏。
      let rowReturnHidden = style == .tablet || tallReturn || numberPad
      if enterButton?.isHidden != rowReturnHidden { enterButton?.isHidden = rowReturnHidden }
      if tallReturnSlot.isHidden == tallReturn { tallReturnSlot.isHidden = !tallReturn }
      symbolDeleteWidth?.isActive = false
      quickPunctuationWidth?.isActive = false
      globeWidthConstraint?.isActive = false
      bottomLanguageWidth?.isActive = false
      actionGlobeButton.isHidden = !needsInputModeSwitchKey
      if needsInputModeSwitchKey && style == .standard {
        globeWidthConstraint = actionGlobeButton.widthAnchor.constraint(equalToConstant: 44)
        globeWidthConstraint?.isActive = true
      }
      let layout = KeyboardLayoutPreference.geometry
      // 符：数字页在顶部有表情入口时的符号键、#+= 层的符号键、假名标点菜单、字母行上的可选键，以及拼音网格和笔画键底行最左边的键，九键上打开符号面板只走它（网格的 @# 键把常用标点放进候选条）。
      // 手机 26 键在 123 之后放 符，空格右边放逗号；14 键第三排自带 符，手写不画字母行，都不加。
      let phoneLetterSymbols = style == .phone && letterRowsShown
      nineKeySymbolsButton.isHidden = !(kana || (symbolLayer ? (showsMoreSymbols || toolbarEmojiAvailable)
        : nineKeyFrame ? !showsSymbols : !showsSymbols && (layout.showsFullKeyboardSymbols || phoneLetterSymbols)))
      let symbolsTitle = symbolLayer ? "符号" : "符"
      if nineKeySymbolsButton.configuration?.title != symbolsTitle {
        nineKeySymbolsButton.configuration?.title = symbolsTitle
        nineKeySymbolsButton.configuration?.titleTextAttributesTransformer = symbolLayer ? Self.functionLabelTransformer : Self.keyLabelTransformer
      }
      fullSymbolsWidth?.isActive = !nineKeySymbolsButton.isHidden && (style == .standard || style == .tablet)
      layerEmojiButton.isHidden = !(symbolLayer && !showsMoreSymbols && !toolbarEmojiAvailable)
      // 26 键「长空格」的 123 / #+= 层：表情或符号入口那一格换成逗号，符号面板从长按 123 打开。
      let layerComma = symbolLayer && longSpaceActive
      if layerComma {
        nineKeySymbolsButton.isHidden = true
        layerEmojiButton.isHidden = true
      }
      if layerCommaButton.isHidden == layerComma { layerCommaButton.isHidden = !layerComma }
      if let key = layerCommaButton as? KeyboardKeyButton {
        let face = symbolLayerIsChinese ? "，" : ","
        if layerComma && key.configuration?.title != face {
          key.configuration?.title = face
          key.accessibilityLabel = "符号 \(face)"
        }
        key.cornerHint = layerComma ? (symbolLayerIsChinese ? "。" : ".") : nil
      }
      nineKeyZeroButton.isHidden = style != .nineKey || (!showsSymbols && inputScheme != .nineKeyShuangpin)
      let hidesLanguage = !layout.showsBottomLanguage
      bottomLanguageButton?.isHidden = style == .symbolLayer || numberPad || hidesLanguage
      // 原生数字底排没有空格。
      if spaceButton?.isHidden != numberPad { spaceButton?.isHidden = numberPad }
      bottomLanguageWidth?.isActive = style == .standard && !hidesLanguage
      // iPad 的 26 键从第三排字母输入 ，。，所以它的底行没有自己的 ，。
      // 手机 26 键独立逗号，长按输入句号；14 键和手写保留两个标点键。
      quickPunctuationButton.isHidden = nineKeyFrame || showsSymbols || kana || style == .tablet
      quickPunctuationWidth?.isActive = !quickPunctuationButton.isHidden && style == .standard
      // 英文 26 键或网址/邮箱输入框在空格左边放独立句点、右边是逗号（普通中文 26 键仍只有逗号，长按输入句号）。
      let contextPeriod = KeyboardContextBottomPolicy.showsIndependentPeriodKey(keyboardType: inputContext.keyboardType)
      let englishPeriod = phoneLetterSymbols && !isChineseMode
      periodKey.isHidden = style != .phone || showsSymbols || (phoneLetterSymbols && !englishPeriod && !contextPeriod)
      if contextPeriod && !periodKey.isHidden {
        periodKey.configuration?.title = "."
        periodKey.accessibilityLabel = "符号 ."
      }
      let punctuation = quickPunctuationSymbols
      if let contextFace = KeyboardContextBottomPolicy.quickPunctuationFace(
        keyboardType: inputContext.keyboardType,
        customQuickPunctuation: usesCustomQuickPunctuation) {
        quickPunctuationButton.configuration?.title = contextFace
        quickPunctuationButton.accessibilityLabel = "符号 \(contextFace)"
        quickPunctuationButton.accessibilityValue = contextFace
      } else if (phoneRow || nineKeyPunctuationRowShown) && !usesCustomQuickPunctuation {
        // 手机底行按当前标点模式更新键面。
        quickPunctuationButton.accessibilityValue = nil
      } else {
        quickPunctuationButton.configuration?.title = punctuation[0]
        quickPunctuationButton.accessibilityLabel = "常用标点"
        quickPunctuationButton.accessibilityValue = punctuation[0]
      }
      // 手写底行：「重写」和 ⌫ 排在 中 与回车之间；， 长按输入 ？、。 长按输入 ！，代替原来书写区左侧的两个键。自定义了常用标点时 ， 仍按那份菜单。
      let handwritingRow = style == .phone && writes
      let handwritingQuestion = handwritingRow && !usesCustomQuickPunctuation
      if handwritingRewriteButton.isHidden == handwritingRow { handwritingRewriteButton.isHidden = !handwritingRow }
      if handwritingDeleteButton.isHidden == handwritingRow { handwritingDeleteButton.isHidden = !handwritingRow }
      handwritingCommaHint.isHidden = !handwritingQuestion
      handwritingPeriodHint.isHidden = !handwritingRow
      // 常用标点已迁移为 `KeyActionCalloutView` 长按横滑直选，不再挂载系统 `UIMenu`。
      let commaCarriesPeriod = phoneLetterSymbols && !styledSlots.contains(.period) && !contextPeriod
      let commaHoldsPeriod = commaCarriesPeriod && !usesCustomQuickPunctuation
      // 「长空格」的字母层底行没有句号键（26 键、14 键与 18 键），与 Android 的 `commaSwipesPeriod` 一样逗号上滑或下滑输入句号（Android #10087：只认下滑时，照字母键滑动输入符号的默认方向上滑什么也不出），自定义了常用标点也一样。长按仍按上面的规则：26 键默认标点时是句号，14 键、18 键和自定义了常用标点时打开常用标点气泡。
      let longSpaceComma = style == .phone && ((letterRowsShown && longSpaceActive && !styledSlots.contains(.period))
        || (fourteenKeyRows && activeKeyLayoutStyle.fourteenKey == .longSpace))
      quickPunctuationButton.menu = nil
      if let key = quickPunctuationButton as? KeyboardKeyButton {
        if handwritingQuestion {
          key.cornerHint = Self.chineseSymbolFaces["?"]
          key.onCornerHint = { [weak self] _ in
            self?.countKeyPress(TypingKeyID.quickPunctuation)
            self?.handleSymbol("?")
          }
          key.accessibilityHint = "轻点输入逗号，长按输入问号"
          key.holdsCornerHint = true
        } else {
          let typesPeriod = commaHoldsPeriod || longSpaceComma
          key.cornerHint = typesPeriod ? (periodKey.configuration?.title ?? ".") : nil
          key.onCornerHint = typesPeriod ? { [weak self] _ in
            self?.countKeyPress(TypingKeyID.quickPunctuation)
            self?.handleSymbol(".")
          } : nil
          // 只靠滑动输入句号时，按住留给常用标点菜单。
          key.holdsCornerHint = commaHoldsPeriod
          key.accessibilityHint = longSpaceComma
            ? (commaHoldsPeriod ? "轻点输入逗号，上滑、下滑或长按输入句号" : "轻点输入，上滑或下滑输入句号，长按选择常用标点")
            : commaHoldsPeriod ? "轻点输入逗号，长按输入句号" : "轻点输入，长按选择常用标点"
        }
        key.swipesCornerHint = longSpaceComma
        key.cornerHintSwipesEitherWay = true
      }
      if let key = periodKey as? KeyboardKeyButton {
        key.cornerHint = handwritingRow ? Self.chineseSymbolFaces["!"] : nil
        key.swipesCornerHint = false
        key.onCornerHint = handwritingRow ? { [weak self] _ in
          self?.countKeyPress(TypingKeyID.character("."))
          self?.handleSymbol("!")
        } : nil
        key.accessibilityHint = handwritingRow ? "轻点输入句号，长按输入叹号" : nil
      }
      // 底行的 ⌫ 给大千 #+= 页的每排十键共享符号行和数字层的原生底排用；设计稿的 #+= 层和九键字母外框在各自的行里带 ⌫。
      actionDeleteButton.isHidden = !showsSymbols || kana || symbolLayer || (nineKeyFrame && !numberPad)
      symbolDeleteWidth?.isActive = !actionDeleteButton.isHidden && style == .standard
      // 「按键布局」的非标准样式：样式会增减的几个键按 `TouchBottomRowLayout` 显示或隐藏，宽度也按它约束。
      if let styledRow {
        let optionalKeys: [(TouchBottomRowLayout.Slot, UIButton?)] = [
          (.symbols, nineKeySymbolsButton), (.emoji, layerEmojiButton), (.comma, quickPunctuationButton),
          (.period, periodKey), (.zero, nineKeyZeroButton), (.language, bottomLanguageButton),
        ]
        for (slot, key) in optionalKeys where key?.isHidden == styledSlots.contains(slot) {
          key?.isHidden = !styledSlots.contains(slot)
        }
        let usesExactLokeyRow = lokeyStyleActive && !numberPad && !split && !styledSlots.contains(.comma) && !styledSlots.contains(.period)
          && !styledSlots.contains(.symbols)
        if usesExactLokeyRow {
          lokeyActionWidthConstraints = buildLokeyActionWidths(styledRow)
          NSLayoutConstraint.activate(lokeyActionWidthConstraints.map(\.constraint))
        } else {
          activeStyledActionWidths = tallReturn ? tallReturnActionWidths(styledRow, digits: numberPad) : styledActionWidths(styledRow)
          NSLayoutConstraint.activate(activeStyledActionWidths)
        }
      } else {
        switch style {
        case .phone:
          NSLayoutConstraint.activate(handwritingRow
            ? (hidesLanguage ? handwritingExpandedSpaceWidths : handwritingActionWidths)
            : (englishPeriod || (phoneLetterSymbols && contextPeriod)) ? (hidesLanguage ? phoneEnglishExpandedSpaceWidths : phoneEnglishActionWidths)
            : (hidesLanguage ? phoneExpandedSpaceWidths : phoneActionWidths))
        case .nineKey:
          // 数字层有样式表（原生底排），宽度走 styledActionWidths；这一支只服务九键字母层。
          NSLayoutConstraint.activate(hidesLanguage ? nineKeyExpandedSpaceWidths : nineKeyActionWidths)
        case .symbolLayer: NSLayoutConstraint.activate(layerActionWidths)
        case .standard: NSLayoutConstraint.activate(standardActionWidths)
        case .tablet: NSLayoutConstraint.activate(hidesLanguage
          ? (split ? tabletSplitExpandedSpaceWidths : tabletExpandedSpaceWidths) : tabletActionWidths)
        }
      }
    }
    symbolRowViews.forEach { $0.isHidden = !legacySymbolRowsShown }
    symbolLayerRowViews.forEach { $0.isHidden = !symbolLayer }
    if symbolLayer || symbolExtraRowView?.isHidden == false { updateSymbolLayerFaces() }
    updateSymbolKeyFaces()
    for (row, height) in standardRowHeights { height.isActive = !row.isHidden }
    // 数字九宫格回到字母的键印进入前那块键盘的名字（`numberPadReturnTitle`）：从其他键面借来的数字九宫格与拼音九键一族自己的数字层（「九键」）同一条规则。#+= 页保持原来的字样（`moreSymbolsReturnTitle`），大千 #+= 页的这个键回到数字九宫格、印 123。
    let borrowedNumberPad = numberPad && !nineKey
    let decimalCorner = numberPad && inputContext.keyboardType == .decimalPad
    let phoneCorner = numberPad && inputContext.keyboardType == .phonePad
    if var configuration = layoutToggleButton?.configuration {
      if decimalCorner {
        configuration.title = "."
      } else if phoneCorner {
        configuration.title = "+*#"
      } else {
        configuration.title = numberPad
          ? Self.numberPadReturnTitle(scheme: inputScheme, chinese: isChineseMode, localMode: isInLocalMode,
                                      letterGrid: typesLetterGrid ? letterGrid : nil)
          : showsSymbols ? Self.moreSymbolsReturnTitle(scheme: inputScheme, chinese: isChineseMode, localMode: isInLocalMode,
                                                       letterGrid: typesLetterGrid ? letterGrid : nil)
          : "123"
      }
      layoutToggleButton?.configuration = configuration
    }
    if let delete = actionDeleteButton, var cfg = delete.configuration {
      let targetConfig = numberPad ? Self.nineKeyDeleteSymbolConfig : Self.functionSymbolConfig
      if cfg.preferredSymbolConfigurationForImage != targetConfig {
        cfg.image = numberPad ? Self.nineKeyBackspaceIcon : Self.backspaceIcon
        cfg.preferredSymbolConfigurationForImage = targetConfig
        delete.configuration = cfg
      }
    }
    // 右列第三格的结束标点跟着语言换键面，按下写出的就是键面（`nineKeyClosingFace`）。
    let closingFace = nineKeyClosingFace
    if let closing = nineKeyClosingButton, closing.configuration?.title != closingFace {
      closing.configuration?.title = closingFace
      closing.accessibilityLabel = "符号 \(closingFace)"
    }
    layoutToggleButton?.accessibilityLabel = decimalCorner ? "小数点"
      : phoneCorner ? "星号井号与加号"
      : dachenMoreSymbolsShown ? SymbolLayerLayout.toggleLabel(more: true)
      : symbolLayer || borrowedNumberPad
      ? (strokes ? "切换到笔画" : "切换到字母键盘") : showsSymbols ? "切换到字母" : "切换到数字和符号"
    // The kana layout keeps this key on its own Japanese punctuation menu rather than the symbol
    // panel, which carries no kana marks. Everywhere else the key opens the panel, so the menu has
    // to be taken back off or a stale one would keep answering the tap.
    if kana {
      // The menu is the key's primary action here, so its tap action never runs: the choice stands for the one press of 符.
      nineKeySymbolsButton?.menu = UIMenu(children: quickPunctuationSymbols.map { symbol in
        UIAction(title: symbol) { [weak self] _ in
          self?.countKeyPress(TypingKeyID.symbol)
          self?.handleSymbol(symbol)
        }
      })
      nineKeySymbolsButton?.showsMenuAsPrimaryAction = true
    } else {
      nineKeySymbolsButton?.menu = nil
      nineKeySymbolsButton?.showsMenuAsPrimaryAction = false
    }
    updateSpaceKeyTitle()
    updateLetterCaseControls()
    applyKeyboardMetrics()
    applyLayoutPreferences()
    updateLokeyKeyCornerRadiusIfNeeded()
    if let topHeight = topRowHeightConstraint, abs(topHeight.constant - shownTopRowHeight) > 0.01 {
      topHeight.constant = shownTopRowHeight
    }
    syncTopBarCompactChrome()
    updatePreferredKeyboardHeight()
  }

  /// 「按键布局」选了非标准样式、当前底行正是它作用的那一行时，按 `TouchBottomRowLayout` 排出的键；标准样式和其他底行为 nil，照原来的约束画，默认底行因此与以前完全相同。中/英键放在空格左边时表最后再过一遍 `TouchBottomRowLayout.languageBeforeSpace`；为 nil 的那些行由 `arrangeActionRow` 对按键视图套同一条规则，宽度约束不看次序，仍是原来那一组。26 键样式只作用于手机的中文 26 键字母层（`drawsChineseTwentySixKey`），14 键样式作用于 14 键和 18 键字母层，九键样式作用于拼音九键、九键双拼和笔画的字母层（「右侧大回车」`tallReturn` 换成自己的外框）。数字层不论来源和样式都按 `TouchBottomRowLayout.numberPadNative` 排 iOS 原生的底排。密码框和只收数字的框按标准样式画（`activeKeyLayoutStyle`）。
  private func styledBottomRow(style: ActionRowStyle, letterRows: Bool, letterGrid: Bool, numberPad: Bool,
                               tallReturn: Bool, language: Bool) -> [TouchBottomRowLayout.Key]? {
    let row = styleTableRow(style: style, letterRows: letterRows, letterGrid: letterGrid, numberPad: numberPad,
                            tallReturn: tallReturn, language: language)
    guard let row, activeKeyLayoutStyle.languageKeySide == .left else { return row }
    return TouchBottomRowLayout.languageBeforeSpace(row)
  }

  /// 样式本身（连同「符」与「123」互换）排出的表，还没管中/英在哪一边。
  private func styleTableRow(style: ActionRowStyle, letterRows: Bool, letterGrid: Bool, numberPad: Bool,
                             tallReturn: Bool, language: Bool) -> [TouchBottomRowLayout.Key]? {
    let globe = needsInputModeSwitchKey
    let keyStyle = activeKeyLayoutStyle
    switch style {
    case .phone where letterRows && !isChineseMode:
      if lokeyStyleActive {
        return applyUrlOrEmailContext(to: TouchBottomRowLayout.twentySixKey(
          .lokey, globe: globe, language: language, landscape: isLandscape))
      }
      return applyUrlOrEmailContext(to: TouchBottomRowLayout.englishTwentySixKey(
        globe: globe, language: language, landscape: isLandscape))
    case .phone where letterRows && drawsChineseTwentySixKey:
      let keys = TouchBottomRowLayout.twentySixKey(keyStyle.twentySixKey, globe: globe, language: language,
                                                   landscape: isLandscape)
      return applyUrlOrEmailContext(to: keyStyle.symbolFirst ? TouchBottomRowLayout.symbolFirst(keys) : keys)
    case .symbolLayer where lokeyStyleActive:
      // iOS 原生（Lokey 几何）样式在 123 / #+= 层保持与字母层像素一致的对称底行（拼音 | [🌐] | 中/英 | 空格 | 换行）。
      return TouchBottomRowLayout.twentySixKey(.lokey, globe: globe, language: language, landscape: isLandscape)
    case .phone where letterGrid && keyStyle.fourteenKey != .standard:
      return TouchBottomRowLayout.letterGrid(keyStyle.fourteenKey, globe: globe, language: language)
    case .nineKey where numberPad:
      // 数字层（拼音九键一族、笔画自己的，以及从别的键面借来的数字九宫格）一律排 iOS 原生底排。
      return TouchBottomRowLayout.numberPadNative(globe: globe)
    case .nineKey where tallReturn:
      return TouchBottomRowLayout.nineKeyTallReturn(globe: globe, zero: !numberPad && inputScheme == .nineKeyShuangpin,
                                                    language: language)
    case .nineKey where !numberPad && keyStyle.nineKey != .standard:
      return TouchBottomRowLayout.nineKey(keyStyle.nineKey, globe: globe, zero: inputScheme == .nineKeyShuangpin,
                                          language: language)
    default:
      return nil
    }
  }

  /// 网址或邮箱输入框下为手机 26 键样式表补入上下文标点（`/` 或 `@`）与独立 `.`，保持排布与宽度约束一致。
  private func applyUrlOrEmailContext(to keys: [TouchBottomRowLayout.Key]) -> [TouchBottomRowLayout.Key] {
    guard KeyboardContextBottomPolicy.showsIndependentPeriodKey(keyboardType: inputContext.keyboardType) else {
      return keys
    }
    let includesContextPunctuation = KeyboardContextBottomPolicy.quickPunctuationFace(
      keyboardType: inputContext.keyboardType,
      customQuickPunctuation: usesCustomQuickPunctuation) != nil
    return TouchBottomRowLayout.withUrlOrEmailContext(keys, includeContextPunctuation: includesContextPunctuation)
  }

  /// `TouchBottomRowLayout` 的一格在底行里是哪个键。「右侧大回车」的回车格在底行里是给右列伸下来的回车留出的空格（`tallReturnSlot`）。
  private func actionRowKey(_ slot: TouchBottomRowLayout.Slot, tallReturn: Bool = false) -> UIView? {
    if tallReturn && slot == .returnKey { return tallReturnSlot }
    return switch slot {
    case .symbols: nineKeySymbolsButton
    case .layer: layoutToggleButton
    case .globe: actionGlobeButton
    case .emoji: layerEmojiButton
    case .comma: quickPunctuationButton
    case .space: spaceButton
    case .period: periodKey
    case .zero: nineKeyZeroButton
    case .language: bottomLanguageButton
    case .returnKey: enterButton
    case .delete: actionDeleteButton
    }
  }

  /// 「右侧大回车」底行的宽度约束：符 与左侧符号栏同宽，回车那一格与右列同宽；中间的 123、地球键、中/英（和九键双拼的 0、数字层的空格）与同一地球键和中/英状态下拼音九键标准底行的键绝对等宽。标准底行是 stack view 先从行宽里扣掉它的键距、剩下的按份额分，所以这里同样以整行宽度为基准：宽度 = (行宽 − 标准底行的键距总和) × 份额 / 标准底行总份额（带地球键时是 10.15 份，`nineKeyRowWeight(globe:)`），写成 行宽 × 份额占比 − 键距总和 × 份额占比。不扣键距时这些键比标准底行宽出键距总和乘份额占比，键距 6pt 时 123 宽约 3pt。空格（数字层是 0）不加约束，占九宫格剩下的宽度，于是中间几格正好与九宫格左右对齐。表里只有此刻显示的键（地球键、0、中/英 随宿主和设置进出这一行），所以这些约束都是 required：分离式键盘那个隐藏的第二个空格以 999 跟空格等宽，中间的键若也是 999，两者打平，空格和 中/英 的宽度就没有唯一解。按行和键距缓存。
  private func tallReturnActionWidths(_ row: [TouchBottomRowLayout.Key], digits: Bool) -> [NSLayoutConstraint] {
    let cacheKey = TallReturnWidthsKey(row: row, spacing: actionRow.spacing)
    if let cached = tallReturnActionWidthCache[cacheKey] { return cached }
    guard let sidebar = nineSidebarWidth?.firstItem as? UIView, let controls = nineControls else { return [] }
    let fill: TouchBottomRowLayout.Slot = digits ? .zero : .space
    let globe = row.contains { $0.slot == .globe }
    let standardWeight = TouchBottomRowLayout.nineKeyRowWeight(globe: globe)
    let standardGaps = CGFloat(TouchBottomRowLayout.nineKeyStandardKeyCount(
      globe: globe, language: row.contains { $0.slot == .language }) - 1) * actionRow.spacing
    let constraints = row.compactMap { key -> NSLayoutConstraint? in
      guard key.slot != fill, let view = actionRowKey(key.slot, tallReturn: true) else { return nil }
      let constraint: NSLayoutConstraint
      switch key.slot {
      case .symbols: constraint = view.widthAnchor.constraint(equalTo: sidebar.widthAnchor)
      case .returnKey: constraint = view.widthAnchor.constraint(equalTo: controls.widthAnchor)
      default:
        let share = key.weight / standardWeight
        constraint = view.widthAnchor.constraint(equalTo: actionRow.widthAnchor, multiplier: share, constant: -standardGaps * share)
      }
      return constraint
    }
    tallReturnActionWidthCache[cacheKey] = constraints
    return constraints
  }

  /// 一行非标准样式的宽度约束：每个键相对空格键的份额，与原来的底行一样以空格为基准；数字键盘「空格在右列」的底行没有空格，改以 0 为基准。时有时无的键略低于 required，换样式时先隐藏的键让 stack view 的零宽约束胜出。按行缓存，同一样式来回切换不再新建约束。
  private func styledActionWidths(_ row: [TouchBottomRowLayout.Key]) -> [NSLayoutConstraint] {
    if let cached = styledActionWidthCache[row] { return cached }
    guard let anchorKey = row.first(where: { $0.slot == .space }) ?? row.first(where: { $0.slot == .zero }),
          let anchor = actionRowKey(anchorKey.slot) else { return [] }
    let constraints = row.compactMap { key -> NSLayoutConstraint? in
      guard key.slot != anchorKey.slot, let view = actionRowKey(key.slot) else { return nil }
      let constraint = view.widthAnchor.constraint(equalTo: anchor.widthAnchor, multiplier: key.weight / anchorKey.weight)
      if ![.layer, .language, .returnKey].contains(key.slot) { constraint.priority = .init(999) }
      return constraint
    }
    styledActionWidthCache[row] = constraints
    return constraints
  }

  /// 底行是否为设计稿的手机底行（123 | ， | space | 。 | 中 | return；手写在 中 与 return 之间多出「重写」和 ⌫，空格让窄）：手机键盘显示字母、大千注音各排或大千 #+= 页的共享符号行时是，任一设备形态上的手写板和全拼 14 键也是，与 Android 的 designEntries 给手写和 14 键共用底行一致（iPad 26 键底行的回车在第二排字母上，14 键没有那个位置）。九键外框和假名键保留自己的底行，123 / #+= 层自带一行（`ActionRowStyle.symbolLayer`），iPad 的字母也有自己的（`usesTabletBottomRow`）。
  static func usesPhoneBottomRow(formFactor: KeyboardFormFactor, nineKeyFrame: Bool, handwriting: Bool, kana: Bool,
                                 fourteenKey: Bool = false) -> Bool {
    !nineKeyFrame && !kana && (handwriting || fourteenKey || formFactor == .phone)
  }

  /// 底行是否为 iPad 的 26 键底行（123 | 中 | space | 123 | ⌄，`TabletLetterLayout`）：平板键盘显示字母行时才是，因为这一行的回车在第二排字母上。
  static func usesTabletBottomRow(formFactor: KeyboardFormFactor, letterRows: Bool) -> Bool {
    formFactor == .tablet && letterRows
  }

  /// 按当前键面形态（`keyFaceFormFactor`），在字母行里显示 iPad 键盘的 ⌫、回车和第二个 ⇧，或者手机的 ⌫ 和 44pt 的 ⇧。
  private func applyTabletLetterKeys() {
    let tablet = keyFaceFormFactor == .tablet
    for key in [tabletDeleteKey, tabletReturnKey, rightShiftButton].compactMap({ $0 }) where key.isHidden == tablet {
      key.isHidden = !tablet
    }
    if let delete = letterDeleteKey, delete.isHidden != tablet { delete.isHidden = tablet }
    // 先停用当前生效的那个宽度约束，两个约束不会同时生效。
    if tablet {
      phoneShiftWidth?.isActive = false
      tabletShiftWidth?.isActive = true
    } else {
      tabletShiftWidth?.isActive = false
      phoneShiftWidth?.isActive = true
    }
    // 14 键第三排两端的分词键和 ⌫ 跟着 26 键的 ⇧ 换宽度。
    for width in fourteenKeyEdgeWidths {
      if tablet {
        width.phone.isActive = false
        width.tablet.isActive = true
      } else {
        width.tablet.isActive = false
        width.phone.isActive = true
      }
    }
    updateLetterRowInsets()
  }

  /// 屏幕上当前界面画哪种底行。
  private enum ActionRowStyle {
    /// 手机底行：26 键是 123 | 符 | space | ， | 中 | return，逗号长按输入句号；英文 26 键在空格左边多一个句点（123 | 符 | . | space | , | 中 | return）；14 键和手写保留独立逗号句号。中/英 紧挨回车左边；「中/英键放在空格左边」时排到空格和贴着空格的标点左边。
    case phone
    /// 九键外框：符 | 123 | space | 中 | return。数字层改排 iOS 原生底排（`TouchBottomRowLayout.numberPadNative`），由样式表画出。
    case nineKey
    /// 123 / #+= 层：拼音或 ABC | 表情或符号 | space | return。
    case symbolLayer
    /// iPad 26 键底行：123 | 中 | space | 123 | ⌄。
    case tablet
    /// iPad 上大千各排下面的底行，弹性空格键两侧是固定宽度的键。
    case standard
  }

  /// 按布局画出的顺序排列底行的键。按键是重新插入而不是从行里移除，所以它们的宽度约束一直保持安装；每种顺序都列出全部按键，隐藏的放在最后。
  /// `symbolFirst`（`touch_twenty_six_symbol_first`）把手机 26 键底行的 符 排到 123 左边，在 123 / #+= 层（`.symbolLayer`）上把返回键排到 😀 或 符号 后面，调用方只在字母层底行确实互换时传真。`languageLeft`（`touch_language_key_side` 为 `left`，调用方只在手机底行和九键外框、中/英显示着时传真）让没有表的那几种排法也照 `TouchBottomRowLayout.languageBeforeSpace` 把中/英排到空格左边：中缝和第二个空格算作空格，隐藏着的逗号、句号、0 也算在这一串里（它们不占宽度，越过它们不改变看得见的次序）；有表的行已经在表里排好。
  private func arrangeActionRow(_ style: ActionRowStyle, commaSecondary: Bool, numberPad: Bool,
                                styled: [TouchBottomRowLayout.Key]? = nil, tallReturn: Bool = false,
                                symbolFirst: Bool = false,
                                languageLeft: Bool = false) {
    guard let toggle = layoutToggleButton, let language = bottomLanguageButton, let gap = actionSplitGap,
          let space = spaceButton, let splitSpace = splitSpaceButton, let enter = enterButton else { return }
    let symbols: UIView = nineKeySymbolsButton, globe: UIView = actionGlobeButton, delete: UIView = actionDeleteButton
    let comma: UIView = quickPunctuationButton, period: UIView = periodKey
    let emoji: UIView = layerEmojiButton, zero: UIView = nineKeyZeroButton
    let tabletLayer: UIView = tabletLayerButton, dismiss: UIView = dismissKeyButton
    // 手写底行的「重写」和 ⌫ 排在 中 与回车之间（只在手写时显示）；其他排法里它们隐藏，放在最后。
    let rewrite: UIView = handwritingRewriteButton, handwritingDelete: UIView = handwritingDeleteButton
    // 「长空格」的 123 层逗号只在符号层底行显示，其他排法里隐藏着排在最后。
    let layerComma: UIView = layerCommaButton
    // 「右侧大回车」在底行回车的位置留的空格，其他排法里隐藏着排在最后。
    let tallSlot: UIView = tallReturnSlot
    var order: [UIView]
    if let styled {
      // 非标准样式：表里的键依次排开，分离用的中缝和第二个空格紧跟空格，其余键隐藏着排在后面。
      order = []
      for key in styled {
        guard let view = actionRowKey(key.slot, tallReturn: tallReturn) else { continue }
        order.append(view)
        if key.slot == .space { order += [gap, splitSpace] }
      }
      let all: [UIView] = [symbols, toggle, globe, delete, emoji, comma, space, gap, splitSpace, period, zero, language,
                           rewrite, handwritingDelete, enter, tabletLayer, dismiss, layerComma, tallSlot]
      order += all.filter { view in !order.contains { $0 === view } }
    } else {
      switch style {
      case .phone:
        order = commaSecondary
          ? (symbolFirst
            ? [symbols, toggle, globe, period, space, gap, splitSpace, comma, language, enter, delete, emoji, zero, tabletLayer, dismiss, rewrite, handwritingDelete]
            : [toggle, globe, symbols, period, space, gap, splitSpace, comma, language, enter, delete, emoji, zero, tabletLayer, dismiss, rewrite, handwritingDelete])
          : [symbols, toggle, globe, delete, comma, space, gap, splitSpace, period, language, rewrite, handwritingDelete, enter, emoji, zero, tabletLayer, dismiss]
      case .nineKey:
        // 数字层有样式表（原生底排），走上面的 styled 分支；这一支只画九键字母层。
        order = [symbols, toggle, globe, space, gap, splitSpace, zero, language, enter, delete, comma, period, emoji, tabletLayer, dismiss, rewrite, handwritingDelete]
      case .symbolLayer:
        // 互换后 😀 或 符号 排在返回键前面，返回键落在字母层 123 那一格；😀、符号、逗号三者只显示一个。
        order = symbolFirst
          ? [emoji, symbols, layerComma, toggle, globe, space, gap, splitSpace, enter, language, delete, comma, period, zero, tabletLayer, dismiss, rewrite, handwritingDelete]
          : [toggle, emoji, symbols, layerComma, globe, space, gap, splitSpace, enter, language, delete, comma, period, zero, tabletLayer, dismiss, rewrite, handwritingDelete]
      case .tablet:
        order = [symbols, toggle, language, globe, space, gap, splitSpace, tabletLayer, dismiss, delete, comma, period, enter, emoji, zero, rewrite, handwritingDelete]
      case .standard:
        order = [symbols, toggle, globe, delete, comma, space, gap, splitSpace, period, language, enter, emoji, zero, tabletLayer, dismiss, rewrite, handwritingDelete]
      }
      if style != .symbolLayer { order.append(layerComma) }
      order.append(tallSlot)
      if languageLeft {
        order = TouchBottomRowLayout.languageBeforeSpace(order) { view -> TouchBottomRowLayout.Slot? in
          if view === space || view === gap || view === splitSpace { return .space }
          if view === zero { return .zero }
          if view === comma { return .comma }
          if view === period { return .period }
          return view === language ? .language : nil
        }
      }
    }
    guard actionRow.arrangedSubviews != order else { return }
    for (index, key) in order.enumerated() where actionRow.arrangedSubviews.firstIndex(of: key) != index {
      actionRow.removeArrangedSubview(key)
      actionRow.insertArrangedSubview(key, at: index)
    }
  }

  /// Whether Tab turns to more candidates while composing, the shared `navigation.tab` (Windows `paging_tab`, on by default).
  nonisolated static func tabShowsMoreCandidates(_ preferences: [String: Any]?) -> Bool {
    KeyboardLayoutPreference.tabShowsMoreCandidates(preferences)
  }

  /// The Engine's `CandidateSource::Fallback`, as it appears in a view candidate's `source`.
  nonisolated static let candidateSourceFallback = 9

  /// Whether Japanese Space arms or steps a conversion. A lone Fallback row is the raw composition the Engine shows when there is nothing to convert (a bare Shift+R prefix, or romaji it cannot read); Windows commits it on the first Space, so Space takes the normal commit path instead.
  nonisolated static func japaneseSpaceConverts(candidateCount: Int, firstSource: Int) -> Bool {
    guard candidateCount > 0 else { return false }
    return !(candidateCount == 1 && firstSource == candidateSourceFallback)
  }

  /// Tab on the full-size iPad keyboard. On the desktop Tab turns the candidate page; the strip here has no pages to turn, only the full candidate panel behind it, so with candidates showing Tab opens that. Otherwise it ends any composition and types a tab, as an unhandled key does.
  private func handleTab() {
    session.flushPendingCharacters()
    flushDeferredInputSnapshot()
    // 邮箱后缀不在会话的候选列表里，Tab 不为它们打开候选面板。
    let composing = isChineseMode && (!visiblePreedit.isEmpty || (!visibleCandidates.isEmpty && visibleEmailSuffixes.isEmpty))
    if composing, !visibleCandidates.isEmpty, Self.tabShowsMoreCandidates(session.sharedPreferences) {
      showCandidatePanel()
      return
    }
    playInputClick()
    if composing { render(session.finishComposition()) }
    insertOwnText("\t")
    if !isChineseMode { refreshEnglishSuggestions() }
  }

  /// 组字能否按音节编辑：有组字、中文模式，且方案用字母写的拼音（全拼 26 键与双拼；九键、14/18 键网格的组码有歧义，五笔等不是音节，都除外）。单次 ⌫ 的「按音节回删」开关和长按连删共用这道门槛。
  private var editsCompositionBySyllable: Bool {
    hasComposition && isChineseMode && inputScheme.editsBySyllable && !typesLetterGrid
  }

  private func handleBackspace() {
    clearUndoDeleteShortcut()
    let hadBrowsedNineKeySpelling = lastChosenNineKeySpelling != nil
    lastChosenNineKeySpelling = nil
    if !hasComposition { spaceHighlightedCandidateIndex = nil }
    session.flushPendingCharacters()
    flushDeferredInputSnapshot()
    if hasHandwritingInk { handwritingView?.canvas.undo(); return }
    let glideAtCaret = glideOriginTracker.isGlideBeforeCaret(
      caretLetterOffset: GlideCompositionOriginTracker.caretLetterOffset(in: visibleCaretSpelling)
    )
    let usesSyllableBackspace = GlideCompositionOriginTracker.shouldUseSyllableBackspace(
      enabled: TouchBackspaceSyllablePreference.isEnabled,
      glideOnly: TouchBackspaceSyllablePreference.glideOnly,
      editsBySyllable: editsCompositionBySyllable,
      glideAtCaret: glideAtCaret
    )
    // 26 键中文滑行组字走逐字/按音节回删；纯英文滑行刚上屏整词紧接着轻点 ⌫ 时一次删掉整个滑行英文词（含智能前置空格）。
    let pendingEnglishGlideUndo: String? = !isChineseMode
      ? glideUndoTracker.consumeCommittedUndo(
        beforeCursor: textDocumentProxy.documentContextBeforeInput,
        document: KeyboardHostContext.documentIdentifier(for: textDocumentProxy))
      : nil
    glideUndoTracker.clearAll()
    lastEnglishGlideWord = nil
    playInputClick(.backspace)
    if !nineKeyQuickSymbols.isEmpty && !hasComposition {
      clearNineKeyQuickSymbols(refreshStrip: true)
      return
    }
    // Deleting document text may take the opening half of a pair with it; a backspace inside a spelling only edits the spelling.
    if !hasComposition { pairedPunctuation.clear() }
    dynamicHitboxRevertTracker.noteBackspace(now: ProcessInfo.processInfo.systemUptime)
    if !isChineseMode {
      nineKeyLastGlideUndo = nil
      if let undone = pendingEnglishGlideUndo {
        for _ in 0..<undone.count { deleteOwnBackward() }
        updateAutomaticCapitalization()
        refreshEnglishSuggestions()
        return
      }
      let document = KeyboardHostContext.documentIdentifier(for: textDocumentProxy)
      if let autocorrectUndo = englishTypingAssist.consumeAutocorrectUndo(
        beforeCursor: textDocumentProxy.documentContextBeforeInput,
        document: document
      ) {
        for _ in 0..<autocorrectUndo.deleteCount { deleteOwnBackward() }
        insertOwnText(autocorrectUndo.restoreText)
        englishCorrectionRejectedPrefix = autocorrectUndo.restoreText
        englishCorrectionRejectedDocument = document
        englishSuggestionPrefix = autocorrectUndo.restoreText
        englishSuggestionDocument = document
        englishSuggestionCorrected = false
        updateAutomaticCapitalization()
        updateCandidateStrip(preedit: "", candidates: [autocorrectUndo.restoreText, autocorrectUndo.alternativeCandidate])
        return
      }
      if englishTypingAssist.consumeDoubleSpacePeriodUndo(
        beforeCursor: textDocumentProxy.documentContextBeforeInput,
        document: document
      ) {
        deleteOwnBackward()
        deleteOwnBackward()
        insertOwnText(" ")
        updateAutomaticCapitalization()
        refreshEnglishSuggestions()
        return
      }
      englishTouchBuffer.popLast()
      deleteOwnBackward()
      refreshEnglishSuggestions()
      return
    }
    if hasComposition,
       inputScheme == .nineKey,
       !hadBrowsedNineKeySpelling,
       let glideUndo = nineKeyLastGlideUndo {
      nineKeyLastGlideUndo = nil
      if let strokeId = activeNineKeyTraceStrokeId {
        activeNineKeyTraceStrokeId = nil
        NineKeyGlideTraceRecorder.shared.recordOutcome(strokeId: strokeId, action: "rejected")
      }
      if glideUndo.expectedEditingText == currentNineKeyEditingText {
        // 优先走引擎原子按笔退格（单次 FFI 弹出最后一笔、记入避重并保留前序多笔词网格笔段）；
        // 退完仍有剩余笔段时刷新 `nineKeyLastGlideUndo`，支持连续单按 ⌫ 逐笔撤完。
        let popped = session.segmentBackspace()
        if popped.isHandled {
          render(popped)
          if !popped.editingText.isEmpty {
            nineKeyLastGlideUndo = NineKeyGlideUndoRecord.make(
              digitsBefore: "",
              editingTextAfter: popped.editingText
            )
          }
          return
        }
        if glideUndo.addedDigits >= 2 {
          if !glideUndo.hadPrefix {
            render(session.cancel())
            return
          }
          var restored = session.handleBackspace()
          for _ in 1..<glideUndo.addedDigits {
            restored = session.handleBackspace()
          }
          if restored.preedit.hasSuffix("'") {
            restored = session.handleBackspace()
          }
          render(restored)
          return
        }
      }
    } else if !hadBrowsedNineKeySpelling {
      nineKeyLastGlideUndo = nil
    }
    chineseCommitUndo = nil
    // 九键组字回删严格遵循「按音节回删」与「仅滑行输入生效」开关：
    // - 开启按音节回删且命中规则（非仅滑行，或当前光标前来自滑行）：走 `segmentBackspace()`（已确认候选拼音优先取消，未确认段按音节整段删除）；
    // - 关闭或「仅滑行输入生效」下逐键点按：走 `handleBackspace()`（已确认候选拼音仍优先取消供重选，未确认按键逐键删除）。
    let usesNineKeySyllableBackspace = hasComposition
      && isChineseMode
      && !isInLocalMode
      && inputScheme == .nineKey
      && GlideCompositionOriginTracker.shouldUseSyllableBackspace(
        enabled: TouchBackspaceSyllablePreference.isEnabled,
        glideOnly: TouchBackspaceSyllablePreference.glideOnly,
        editsBySyllable: true,
        glideAtCaret: glideAtCaret
      )
    let snapshot = (usesSyllableBackspace || usesNineKeySyllableBackspace)
      ? session.segmentBackspace()
      : session.handleBackspace()
    if !snapshot.isHandled {
      undoCommittedLearningIfDeleting()
      deleteOwnBackward()
      syncSurroundingContext()
    }
    render(snapshot)
  }

  /// 误上屏后紧接着回删正文时，通知引擎撤销该次上屏的新造词、调频与个人计数（不留墓碑）。
  private func undoCommittedLearningIfDeleting(deletesWholeChunk: Bool = false) {
    guard isChineseMode else {
      commitLearningUndo.clear()
      return
    }
    if let undone = commitLearningUndo.consumeBeforeBackspace(
      beforeCursor: textDocumentProxy.documentContextBeforeInput,
      document: KeyboardHostContext.documentIdentifier(for: textDocumentProxy),
      now: ProcessInfo.processInfo.systemUptime,
      deletesWholeChunk: deletesWholeChunk
    ) {
      _ = session.undoLastLearning(expectedText: undone)
    }
  }

  /// Touch down counts the press once; the repeat a held key starts is the same press.
  @objc private func beginBackspacePress() {
    countKeyPress(TypingKeyID.backspace)
    cancelBackspacePress()
    didRepeatBackspace = false
    backspaceRepeatSteps = 0
    scheduleBackspaceRepeat(after: BackspaceRepeatPolicy.initialDelay)
  }

  private func scheduleBackspaceRepeat(after delay: TimeInterval) {
    let timer = Timer(
      timeInterval: delay,
      target: self,
      selector: #selector(repeatBackspace),
      userInfo: nil,
      repeats: false)
    RunLoop.main.add(timer, forMode: .common)
    backspaceRepeatTimer = timer
  }

  @objc private func finishBackspacePress() {
    let repeated = didRepeatBackspace
    cancelBackspacePress()
    if !repeated {
      handleBackspace()
    }
  }

  @objc private func cancelBackspacePress() {
    backspaceRepeatTimer?.invalidate()
    backspaceRepeatTimer = nil
    didRepeatBackspace = false
    backspaceRepeatSteps = 0
  }

  @objc private func repeatBackspace() {
    let repeatStartedAt = CACurrentMediaTime()
    glideUndoTracker.clearAll()
    chineseCommitUndo = nil
    nineKeyLastGlideUndo = nil
    activeChineseRawKeys = ""
    activeEngineNextKeyWeights = nil
    englishTypingAssist.clearAll()
    lastChosenNineKeySpelling = nil
    clearNineKeyQuickSymbols(refreshStrip: true)
    backspaceRepeatSteps += 1
    // 手写板上按住 ⌫ 一笔一笔撤回笔迹，笔迹撤完这次按住就结束，不会接着删文档里已经上屏的文字；要删文字得再按一次。
    if hasHandwritingInk {
      didRepeatBackspace = true
      handleBackspace()
      if !hasHandwritingInk {
        backspaceRepeatTimer?.invalidate()
        backspaceRepeatTimer = nil
      } else {
        let target = BackspaceRepeatPolicy.interval(forStep: backspaceRepeatSteps)
        scheduleBackspaceRepeat(after: BackspaceRepeatPolicy.compensatedDelay(
          targetInterval: target, hostElapsed: CACurrentMediaTime() - repeatStartedAt))
      }
      return
    }
    // Holding backspace in a spelling takes it apart a syllable at a time, as Ctrl+Backspace does in the Windows composition, so a long spelling can be cut back to the syllable that went wrong instead of being thrown away whole. The hold ends with the composition: the repeat never carries on into text that is already in the document. Nine-key, wubi and the other schemes without lettered syllables keep the hold that clears the whole composition below.
    // A Korean syllable, a Zhuyin conversion and a Vietnamese word are text already, so a held backspace takes them apart a key at a time and carries on into the document, as the system keyboards for those languages do.
    if composesInPlace {
      didRepeatBackspace = true
      handleBackspace()
      let target = BackspaceRepeatPolicy.interval(forStep: backspaceRepeatSteps)
      scheduleBackspaceRepeat(after: BackspaceRepeatPolicy.compensatedDelay(
        targetInterval: target, hostElapsed: CACurrentMediaTime() - repeatStartedAt))
      return
    }
    if editsCompositionBySyllable {
      didRepeatBackspace = true
      playInputClick(.backspace)
      render(session.segmentBackspace())
      if !hasComposition {
        backspaceRepeatTimer?.invalidate()
        backspaceRepeatTimer = nil
      } else {
        let target = BackspaceRepeatPolicy.interval(forStep: backspaceRepeatSteps)
        scheduleBackspaceRepeat(after: BackspaceRepeatPolicy.compensatedDelay(
          targetInterval: target, hostElapsed: CACurrentMediaTime() - repeatStartedAt))
      }
      return
    }
    if !didRepeatBackspace && hasComposition {
      backspaceRepeatTimer?.invalidate()
      backspaceRepeatTimer = nil
      didRepeatBackspace = true
      playInputClick(.backspace)
      render(session.cancel())
      return
    }
    didRepeatBackspace = true
    let deletesWord = BackspaceRepeatPolicy.deletesWord(
      step: backspaceRepeatSteps,
      hasComposition: hasComposition,
      composesInPlace: composesInPlace,
      isChineseMode: isChineseMode,
      hasInk: hasHandwritingInk
    )
    if deletesWord {
      deleteWordBackward()
    } else {
      handleBackspace()
    }
    let target = BackspaceRepeatPolicy.interval(forStep: backspaceRepeatSteps, deletesWord: deletesWord)
    scheduleBackspaceRepeat(after: BackspaceRepeatPolicy.compensatedDelay(
      targetInterval: target, hostElapsed: CACurrentMediaTime() - repeatStartedAt))
  }

  private func deleteWordBackward() {
    clearUndoDeleteShortcut()
    playInputClick(.backspace)
    pairedPunctuation.clear()
    undoCommittedLearningIfDeleting(deletesWholeChunk: true)
    let count = BackspaceRepeatPolicy.wordDeleteCount(beforeCursor: textDocumentProxy.documentContextBeforeInput)
    for _ in 0..<count {
      textDocumentProxy.deleteBackward()
    }
    noteOwnEdit()
    refreshEnglishSuggestions()
  }

  /// 退格键左滑删除手势：组字中一次清掉整段组字，非组字时按距离渐进升级删除粒度（词/短句 → 整句 → 整行），
  /// 支持右拉刹车停删并在工具栏露出「撤销删除」胶囊。
  @objc private func handleBackspaceSwipePan(_ pan: UIPanGestureRecognizer) {
    let translationX = pan.translation(in: view).x
    switch pan.state {
    case .began:
      cancelBackspacePress()
      clearUndoDeleteShortcut()
      let document = KeyboardHostContext.documentIdentifier(for: textDocumentProxy)
      backspaceSwipeSession.begin(at: translationX, document: document)
    case .changed:
      let blocks = backspaceSwipeSession.advanceBlocks(to: translationX)
      for block in blocks {
        performBackspaceSwipeDeleteStep(granularity: block)
      }
    case .ended:
      if backspaceSwipeSession.shouldTriggerFlickOnEnd(at: translationX, velocityX: pan.velocity(in: view).x) {
        performBackspaceSwipeDeleteStep(granularity: .word)
      }
      let record = backspaceSwipeSession.finish(allowsUndoRecord: !isCredentialField)
      if let record {
        showUndoDeleteShortcut(record)
      }
    case .cancelled, .failed:
      let record = backspaceSwipeSession.finish(allowsUndoRecord: !isCredentialField)
      if let record {
        showUndoDeleteShortcut(record)
      }
    default:
      break
    }
  }

  private func performBackspaceSwipeDeleteStep(granularity: BackspaceSwipeDeleteBlock = .word) {
    glideUndoTracker.clearAll()
    lastEnglishGlideWord = nil
    nineKeyLastGlideUndo = nil
    englishTypingAssist.clearAll()
    lastChosenNineKeySpelling = nil
    clearNineKeyQuickSymbols(refreshStrip: true)
    session.flushPendingCharacters()
    flushDeferredInputSnapshot()
    if hasComposition {
      backspaceSwipeSession.markClearedComposition()
      emitSpecialKeyFeedback(soundClass: .backspace, hapticEvent: .swipeDelete)
      render(discardComposition())
      return
    }
    guard let chunk = BackspaceSwipeDeletePolicy.chunkToDelete(
      beforeCursor: textDocumentProxy.documentContextBeforeInput,
      granularity: granularity
    ), !chunk.isEmpty else { return }
    pairedPunctuation.clear()
    undoCommittedLearningIfDeleting(deletesWholeChunk: true)
    showInlineComposition("")
    for _ in 0..<chunk.count {
      textDocumentProxy.deleteBackward()
    }
    noteOwnEdit()
    backspaceSwipeSession.recordDeletedChunk(chunk)
    emitSpecialKeyFeedback(soundClass: .backspace, hapticEvent: .swipeDelete)
    if !isChineseMode {
      refreshEnglishSuggestions()
    }
  }

  private func showUndoDeleteShortcut(_ record: BackspaceUndoRecord) {
    undoDeleteRecord = record
    undoDeleteShortcut.configure(record: record)
    undoDeleteShortcut.isHidden = false
    quickPasteShortcut.isHidden = true
  }

  private func clearUndoDeleteShortcut() {
    guard undoDeleteRecord != nil else { return }
    undoDeleteRecord = nil
    undoDeleteShortcut.isHidden = true
    undoDeleteShortcut.configure(record: nil)
    refreshQuickPasteShortcut()
  }

  private func performUndoDelete() {
    guard let record = undoDeleteRecord else { return }
    clearUndoDeleteShortcut()
    emitSpecialKeyFeedback(soundClass: .standard, hapticEvent: .undo)
    insertOwnText(record.deletedText)
    if !isChineseMode {
      refreshEnglishSuggestions()
    }
  }

  /// 退格左滑删除与撤销按钮的组合声振反馈：声音按 `KeySoundPackPolicy`，震动走专属 CoreHaptics 脉冲（不支持时回退原生反馈）。
  private func emitSpecialKeyFeedback(soundClass: KeySoundClass, hapticEvent: KeyboardHapticsEngine.EventKind) {
    if let wantedKeySoundPack, keySounds.loaded == nil {
      keySounds.want(wantedKeySoundPack)
    }
    let secure = (soundClass != .standard || keySounds.loaded?.isMelody == true) && isCredentialField
    let playback = KeySoundPackPolicy.playback(
      soundEnabled: soundEnabled, wanted: wantedKeySoundPack, loaded: keySounds.loaded,
      keyClass: soundClass, secure: secure)
    switch playback {
    case .silent: break
    case .system: UIDevice.current.playInputClick()
    case .sample:
      if !keySounds.play(keyClass: soundClass, secure: secure, tuning: keySoundTuning) {
        UIDevice.current.playInputClick()
      }
    }
    if hapticsEnabled {
      let profile = hapticProfile
      if !hapticsEngine.play(profile: profile, event: hapticEvent) {
        triggerFallbackImpact(profile: profile)
      }
    }
  }

  // Space means "commit the leading candidate". The strip no longer pages, so the leading chip is
  // always the engine's first and commitCandidate is that candidate. It also reports itself
  // unhandled when there is nothing to commit, which is what tells the caller to insert its space.
  // Return and the language switch end the whole composition through CompositionBoundaryPolicy instead.
  private func commitVisibleCandidate() -> MetasequoiaInputSnapshot {
    return session.commitCandidate()
  }

  func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
    let anySwipeSelectionActive = spaceCandidateSwipe.isActive || nineKeySpellingSwipe.isActive
    if gestureRecognizer.name == "backspaceSwipeDelete", let pan = gestureRecognizer as? UIPanGestureRecognizer {
      guard !cursorMovement.isActive, !anySwipeSelectionActive, !didRepeatBackspace,
            !hasHandwritingInk else { return false }
      return BackspaceSwipeDeletePolicy.shouldBegin(velocity: pan.velocity(in: view))
    }
    if gestureRecognizer.name == "keyboardCursorPan", let pan = gestureRecognizer as? UIPanGestureRecognizer {
      let velocity = pan.velocity(in: view)
      return cursorSwipeAllowed && !cursorMovement.isActive && !anySwipeSelectionActive
        && velocity.x.isFinite && velocity.y.isFinite && abs(velocity.x) > abs(velocity.y)
    }
    if gestureRecognizer.name == "boardSwipeDismissPan", let pan = gestureRecognizer as? UIPanGestureRecognizer {
      guard nineKeyHoldPopup == nil, !shiftChordSession.isHeld, !symbolSlideSession.isTracking,
            !anySwipeSelectionActive else { return false }
      return BoardSwipeDismissPolicy.shouldBegin(
        velocity: pan.velocity(in: view),
        enabled: boardSwipeDismissEnabled,
        hasComposition: hasComposition,
        isGliding: glideActive,
        isMovingCursor: cursorMovement.isActive,
        isInLocalMode: isInLocalMode,
        hasHandwritingInk: hasHandwritingInk
      )
    }
    if gestureRecognizer.name == "spaceVoiceHold" {
      return (spaceVoiceArmed || (!spaceVoiceEnabled && !hasHandwritingInk))
        && !cursorMovement.isActive && !anySwipeSelectionActive
    }
    if gestureRecognizer.name == "layoutToggleSymbolsHold" {
      return !showsSymbols || (numberPadShown && (inputContext.keyboardType == .decimalPad || inputContext.keyboardType == .phonePad))
    }
    if gestureRecognizer is EighteenKeySwipeGestureRecognizer { return typesEighteenKeyShuangpin && !showsSymbols }
    if gestureRecognizer.name == "nineKeyDigitHold" { return !showsSymbols && !glideActive && !anySwipeSelectionActive }
    if gestureRecognizer.name == "nineKeySpellingPan", let pan = gestureRecognizer as? UIPanGestureRecognizer {
      guard !cursorMovement.isActive, !anySwipeSelectionActive,
            !glideActive, canSwipeNineKeySpelling else { return false }
      let velocity = pan.velocity(in: view)
      return velocity.x.isFinite && velocity.y.isFinite && abs(velocity.x) > abs(velocity.y)
    }
    guard gestureRecognizer.name == "spaceCursorPan", let pan = gestureRecognizer as? UIPanGestureRecognizer else { return true }
    let velocity = pan.velocity(in: view)
    return !cursorMovement.isActive && !anySwipeSelectionActive
      && velocity.x.isFinite && velocity.y.isFinite && abs(velocity.x) > abs(velocity.y)
  }

  func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive event: UIEvent) -> Bool {
    guard gestureRecognizer.name == "keyboardCursorPan", let touches = event.allTouches else { return true }
    let active = touches.filter { $0.phase != .ended && $0.phase != .cancelled }
    // 事件回调先于起点过滤，空格等功能键的第二指也必须参与单指裁决。
    if active.count > 1 {
      cursorSwipeHadMultipleTouches = true
      endKeyboardCursorSwipe(cancelGesture: false)
      gestureRecognizer.isEnabled = false
      gestureRecognizer.isEnabled = cursorSwipeEnabled
      return false
    }
    // 只有新的单指序列才能解锁；第二指抬起后，旧首指继续移动仍不能开始横滑。
    if active.count == 1, active.first?.phase == .began { cursorSwipeHadMultipleTouches = false }
    return true
  }

  func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
    if gestureRecognizer === candidateStripExpandSwipe {
      guard !expandCandidatesButton.isHidden, let touched = touch.view else { return false }
      return !touched.isDescendant(of: closePredictionButton)
        && !touched.isDescendant(of: exitLocalModeButton)
        && !touched.isDescendant(of: hanjaButton)
    }
    if gestureRecognizer.name == "boardSwipeDismissPan" {
      guard boardSwipeDismissEnabled, !hasComposition, !glideActive, !cursorMovement.isActive,
            !hasHandwritingInk, !replyKeyboardShown,
            nineKeyHoldPopup == nil, !shiftChordSession.isHeld, !symbolSlideSession.isTracking,
            let root = keyboardRoot as? KeyAreaStackView,
            let touched = touch.view, touched.isDescendant(of: root),
            !root.gapRoutingExclusions.contains(where: { touched.isDescendant(of: $0) }),
            !(japaneseKeys.map { touched.isDescendant(of: $0) } ?? false) else { return false }
      var node: UIView? = touched
      while let current = node, current !== root {
        if current is UIScrollView { return false }
        if let key = current as? KeyboardKeyButton {
          // 开启下滑角标或滑行输入武装时，避让可触发对应手势的字母/九键，防止抢走垂直滑行或下滑符号。
          if glideTypingArmed && !key.isFunctionKey && !spaceKeys.contains(where: { $0 === key }) {
            return false
          }
          if swipeSymbolsEnabled && swipeSymbolsDirection == .down && key.cornerHint != nil {
            return false
          }
          if key.nineKeySwipeDigit != nil && NineKeySwipeDigits.mirrored != .off {
            return false
          }
          break
        }
        node = current.superview
      }
      return true
    }
    guard gestureRecognizer.name == "keyboardCursorPan" else { return true }
    guard cursorSwipeEnabled, let root = keyboardRoot as? KeyAreaStackView,
          let touched = touch.view, touched.isDescendant(of: root),
          !(japaneseKeys.map { touched.isDescendant(of: $0) } ?? false),
          // iPad 单手的侧边数字键盘不挂横滑光标，那里的横滑照常是按键。
          !touched.isDescendant(of: oneHandSidePad),
          !root.gapRoutingExclusions.contains(where: { touched.isDescendant(of: $0) }) else { return false }
    var node: UIView? = touched
    while let current = node, current !== root {
      if let key = current as? KeyboardKeyButton {
        guard !key.isFunctionKey, !spaceKeys.contains(where: { $0 === key }) else { return false }
        // 18 键双拼两个字母的键自己接横滑选字母，不再移动光标。
        if typesEighteenKeyShuangpin && key.gestureRecognizers?.contains(where: { $0 is EighteenKeySwipeGestureRecognizer }) == true {
          return false
        }
        // 九键全拼字母层的 1 打开标点，数字层和双拼的 1 才输入字符。
        return showsSymbols || inputScheme == .nineKeyShuangpin
          || !nineKeyGridKeys.contains(where: { $0.button === key && $0.digit == 1 })
      }
      node = current.superview
    }
    return false
  }

  func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                         shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
    guard gestureRecognizer === candidateStripExpandSwipe else { return false }
    return otherGestureRecognizer === candidateScrollView.panGestureRecognizer
      || otherGestureRecognizer === readingSpellingScrollView.panGestureRecognizer
      || otherGestureRecognizer === nineKeyStripSpellingBar.scrollView.panGestureRecognizer
      || otherGestureRecognizer === nativeNineKeyTopSpellingBar.scrollView.panGestureRecognizer
  }

  private func moveCompositionCaret(by offset: Int, bySegment: Bool = false) {
    guard offset != 0 else { return }
    glideUndoTracker.clearActiveGlideComposition()
    nineKeyLastGlideUndo = nil
    var snapshot: MetasequoiaInputSnapshot?
    for _ in 0..<min(abs(offset), 64) {
      if bySegment {
        snapshot = offset < 0 ? session.moveCaretLeftBySegment() : session.moveCaretRightBySegment()
      } else {
        snapshot = offset < 0 ? session.moveCaretLeft() : session.moveCaretRight()
      }
    }
    if let snapshot { render(snapshot) }
  }

  private func moveCursor(by offset: Int) {
    guard offset != 0 else { return }
    clearUndoDeleteShortcut()
    glideUndoTracker.clearAll()
    lastEnglishGlideWord = nil
    nineKeyLastGlideUndo = nil
    englishTypingAssist.clearAll()
    lastChosenNineKeySpelling = nil
    clearNineKeyQuickSymbols(refreshStrip: true)
    guard let document = KeyboardHostContext.documentIdentifier(for: textDocumentProxy) else { return }
    if hasComposition { render(session.finishComposition()) }
    guard KeyboardHostContext.documentIdentifier(for: textDocumentProxy) == document else { return }
    pairedPunctuation.clear()
    textDocumentProxy.adjustTextPosition(byCharacterOffset: offset)
    noteOwnEdit()
  }

  /// 当前候选栏实际可见词数，与 `renderCandidateStrip` 展示切片保持一致。
  private var activeStripCandidateCount: Int {
    guard activeGlideLivePreview == nil else { return 0 }
    if !visibleEmailSuffixes.isEmpty { return visibleEmailSuffixes.count }
    if !nineKeyQuickSymbols.isEmpty { return nineKeyQuickSymbols.count }
    return min(visibleCandidates.count, candidatePageSize)
  }

  /// 当前布局是否支持「左右滑动空格切换候选词」（覆盖 26 键中/英与九键，不含手写/日/韩/注音/14/18 键）。
  private var supportsSpaceCandidateSwipeLayout: Bool {
    guard !hasHandwritingInk, !replyKeyboardShown, !usesLetterGrid,
          !typesZhuyin, !typesKorean, !inputScheme.isJapanese else { return false }
    if !isChineseMode { return !showsSymbols }
    if inputScheme.isMandarinNineKey {
      if let native = iosNativeNineKeyView, !native.isHidden {
        return !native.isNumericMode || !nineKeyQuickSymbols.isEmpty
      }
      return !showsSymbols || !nineKeyQuickSymbols.isEmpty
    }
    return !showsSymbols && inputScheme != .handwriting && inputScheme != .stroke
  }

  private var canStartSpaceCandidateSwipe: Bool {
    SpaceCandidateSwipePolicy.canSwipeSpaceCandidates(
      enabled: spaceSwipeCandidateEnabled,
      supportsLayout: supportsSpaceCandidateSwipeLayout,
      panelOpen: candidatePanel != nil,
      candidateCount: activeStripCandidateCount
    )
  }

  private var canSwipeNineKeySpelling: Bool {
    if !nineKeyQuickSymbols.isEmpty { return nineKeyQuickSymbols.count >= 2 }
    guard hasComposition, inputScheme.isMandarinNineKey, !nineKeyPanelStrokeMode else { return false }
    if let native = iosNativeNineKeyView, !native.isHidden, native.isNumericMode { return false }
    return !visibleTopBarNineKeySpellings.isEmpty
  }

  private func installNineKeySpellingPan(on button: UIButton) {
    let pan = UIPanGestureRecognizer(target: self, action: #selector(handleNineKeySpellingPan(_:)))
    pan.name = "nineKeySpellingPan"
    pan.maximumNumberOfTouches = 1
    pan.cancelsTouchesInView = true
    pan.delegate = self
    button.addGestureRecognizer(pan)
  }

  private func scrollHighlightedCandidateIntoView(at index: Int) {
    guard candidateStrip.buttons.indices.contains(index) else { return }
    let targetButton = candidateStrip.buttons[index]
    guard !targetButton.isHidden,
          candidateScrollView.bounds.width > 0,
          candidateScrollView.contentSize.width > candidateScrollView.bounds.width else { return }
    let targetRect = targetButton.convert(targetButton.bounds, to: candidateScrollView)
      .insetBy(dx: -16, dy: 0)
    candidateScrollView.scrollRectToVisible(targetRect, animated: true)
  }

  private func setSpaceCandidateSwipeVisuals(active: Bool, space: UIButton?) {
    if let native = iosNativeNineKeyView, space === native.spaceButton {
      native.setSpaceCursorTitle(active ? "选候选词" : nil)
    } else if active, let space, var configuration = space.configuration {
      configuration.title = "选候选词"
      configuration.image = nil
      space.configuration = configuration
    }
    (space as? KeyboardKeyButton)?.isCursorTrackpadActive = active
    if !active {
      updateSpaceKeyTitle()
    }
  }

  private func cancelSpaceCandidateSwipe(clearSelection: Bool) {
    if spaceCandidateSwipe.isActive {
      let button = spaceCandidateSwipeButton
      spaceCandidateSwipe.cancel()
      spaceCandidateSwipeButton = nil
      setSpaceCandidateSwipeVisuals(active: false, space: button)
    }
    if clearSelection {
      spaceHighlightedCandidateIndex = nil
    }
  }

  private func cancelNineKeySpellingSwipe() {
    guard nineKeySpellingSwipe.isActive else { return }
    let button = activeSpellingSwipeButton
    nineKeySpellingSwipe.cancel()
    activeSpellingSwipeButton = nil
    (button as? KeyboardKeyButton)?.isCursorTrackpadActive = false
    if let native = iosNativeNineKeyView, button === native.spellingToggleButton {
      native.setSpellingSwipeTitle(nil)
    } else if let button, var configuration = button.configuration {
      configuration.title = "选拼音"
      button.configuration = configuration
    }
  }

  private func triggerSwipeStepHaptic(isStart: Bool) {
    guard hapticsEnabled else { return }
    if isStart {
      cursorSelectionFeedback.prepare()
      let profile = hapticProfile
      if !hapticsEngine.play(profile: profile, event: .glideStart) {
        triggerFallbackImpact(profile: profile)
      }
    } else if !hapticsEngine.play(profile: hapticProfile, event: .cursorTick) {
      cursorSelectionFeedback.selectionChanged()
    }
  }

  @objc private func handleSpacePan(_ pan: UIPanGestureRecognizer) {
    let translation = pan.translation(in: view)
    let position = translation.x
    let space = pan.view as? UIButton
    if spaceCandidateSwipe.isActive || (pan.state == .began && canStartSpaceCandidateSwipe) {
      handleSpaceCandidateSwipe(pan.state, at: position, space: space)
      return
    }
    handleSpaceCursorMovement(
      pan.state,
      at: position,
      verticalPosition: translation.y,
      velocity: pan.velocity(in: view).x,
      space: space
    )
  }

  private func handleSpaceCandidateSwipe(_ state: UIGestureRecognizer.State, at position: CGFloat, space: UIButton?) {
    switch state {
    case .began:
      spaceCandidateSwipe.begin(at: position, sensitivity: spaceCursorSensitivity)
      spaceCandidateSwipeButton = space
      setSpaceCandidateSwipeVisuals(active: true, space: space)
      triggerSwipeStepHaptic(isStart: true)
    case .changed:
      let steps = spaceCandidateSwipe.advance(to: position)
      guard steps != 0 else { return }
      if !nineKeyQuickSymbols.isEmpty {
        let current = nineKeyQuickSymbols.indices.contains(nineKeyQuickSymbolIndex) ? nineKeyQuickSymbolIndex : 0
        guard let next = SpaceCandidateSwipePolicy.steppedCandidateIndex(
          current: current, delta: steps, count: nineKeyQuickSymbols.count),
          next != current else { return }
        nineKeyQuickSymbolIndex = next
        renderCandidateStrip()
        scrollHighlightedCandidateIntoView(at: next)
        triggerSwipeStepHaptic(isStart: false)
        return
      }
      let count = activeStripCandidateCount
      guard count > 0 else {
        cancelSpaceCandidateSwipe(clearSelection: true)
        return
      }
      let previous = spaceHighlightedCandidateIndex ?? 0
      guard let next = SpaceCandidateSwipePolicy.steppedCandidateIndex(
        current: spaceHighlightedCandidateIndex, delta: steps, count: count),
        next != previous else { return }
      spaceHighlightedCandidateIndex = next
      renderCandidateStrip()
      scrollHighlightedCandidateIntoView(at: next)
      triggerSwipeStepHaptic(isStart: false)
    case .ended, .cancelled, .failed:
      // 松手保持当前高亮候选，等待用户轻点空格确认上屏。
      cancelSpaceCandidateSwipe(clearSelection: false)
    default: break
    }
  }

  @objc private func handleNineKeySpellingPan(_ pan: UIPanGestureRecognizer) {
    let position = pan.translation(in: view).x
    let button = pan.view as? UIButton
    switch pan.state {
    case .began:
      nineKeySpellingSwipe.begin(at: position, sensitivity: spaceCursorSensitivity)
      activeSpellingSwipeButton = button
      (button as? KeyboardKeyButton)?.isCursorTrackpadActive = true
      triggerSwipeStepHaptic(isStart: true)
    case .changed:
      let steps = nineKeySpellingSwipe.advance(to: position)
      guard steps != 0 else { return }
      if !nineKeyQuickSymbols.isEmpty {
        let current = nineKeyQuickSymbols.indices.contains(nineKeyQuickSymbolIndex) ? nineKeyQuickSymbolIndex : 0
        guard let next = SpaceCandidateSwipePolicy.steppedCandidateIndex(
          current: current, delta: steps, count: nineKeyQuickSymbols.count),
          next != current else { return }
        nineKeyQuickSymbolIndex = next
        renderCandidateStrip()
        scrollHighlightedCandidateIntoView(at: next)
        triggerSwipeStepHaptic(isStart: false)
        return
      }
      if let selectedTitle = stepNineKeySpelling(by: steps) {
        if let native = iosNativeNineKeyView, button === native.spellingToggleButton {
          native.setSpellingSwipeTitle(selectedTitle)
        } else if let button, var configuration = button.configuration {
          configuration.title = selectedTitle
          button.configuration = configuration
        }
        triggerSwipeStepHaptic(isStart: false)
      }
    case .ended, .cancelled, .failed:
      cancelNineKeySpellingSwipe()
    default: break
    }
  }

  /// 按横向步进在当前九键候选拼音列表里左右切换（原地浏览，不提前锁定跳段）；返回切换后的显示拼音文本。
  @discardableResult
  private func stepNineKeySpelling(by delta: Int) -> String? {
    guard hasComposition, !currentNineKeySpellings.isEmpty, delta != 0 else { return nil }
    let displayedItems = visibleTopBarNineKeySpellings
    guard !displayedItems.isEmpty else { return nil }
    let lastChosen = lastChosenNineKeySpelling.map { ($0.spelling, $0.spellings, $0.isBrowsing) }
    let rawSelected = NineKeySpellingCyclePolicy.selectedIndex(
      in: currentNineKeySpellings,
      preedit: currentNineKeyPreedit,
      reading: currentNineKeyReading,
      lastChosen: lastChosen)
    let currentDisplayed = NineKeySpellingCyclePolicy.displayedSelectedIndex(
      in: displayedItems,
      rawSelectedIndex: rawSelected,
      rawSpellings: currentNineKeySpellings)
    guard let nextDisplayed = SpaceCandidateSwipePolicy.steppedSpellingIndex(
      current: currentDisplayed, delta: delta, count: displayedItems.count),
      nextDisplayed != currentDisplayed,
      displayedItems.indices.contains(nextDisplayed) else { return nil }
    browseVisibleNineKeySpelling(at: UInt(displayedItems[nextDisplayed].engineIndex))
    return displayedItems[nextDisplayed].title
  }

  /// 拖动和长按共用步进、文档身份检查与结束清理，慢速编辑始终按字母移动拼音光标；文档光标态支持温和的 2D 纵向换行移动。
  private func handleSpaceCursorMovement(_ state: UIGestureRecognizer.State, at position: CGFloat,
                                         verticalPosition: CGFloat? = nil,
                                         velocity: CGFloat, space: UIButton?) {
    guard let document = KeyboardHostContext.documentIdentifier(for: textDocumentProxy) else {
      cursorMovement.cancel()
      cursorVerticalStepper.cancel()
      setSpaceCursorDimmed(false)
      updateSpaceKeyTitle()
      return
    }
    switch state {
    case .began:
      cursorMovement.begin(at: position, document: document, sensitivity: spaceCursorSensitivity)
      // While spelling, the drag edits the spelling: the caret walks through the pinyin as ← / → do in the Windows composition, and typing or backspace then acts there. A Japanese reading keeps ending the composition, because its conversion owns the space key.
      // A Korean syllable, a Zhuyin conversion and a Vietnamese word have no caret inside them either, so the drag finishes them and moves the document caret.
      // 14 键、18 键（全拼、双拼、五笔）的拼写是各组的组码字母（`editing_text`），读音行显示的是引擎给的读音，光标走进组码会把读音换成 `bug|ao` 这样的组码，所以与 Android 一样先结束组字（上屏首选），再移动文档光标。
      spaceDragEditsComposition = hasComposition && inputScheme.hasSpellingCaret && !typesLetterGrid
      if hasComposition && !spaceDragEditsComposition { render(session.finishComposition()) }
      if !spaceDragEditsComposition, let verticalPosition {
        cursorVerticalStepper.begin(at: verticalPosition, document: document, sensitivity: spaceCursorSensitivity)
      } else {
        cursorVerticalStepper.cancel()
      }
      // 分离式键盘有两个空格，只给正在拖的那个换标题；结束时 updateSpaceKeyTitle 把两个及原生九键空格都还原。
      // 拖动时的标签单独显示、不带麦克风，与 Android 的临时空格标签一致。
      let cursorTitle = spaceDragEditsComposition ? "移动拼音光标" : "移动光标"
      if let native = iosNativeNineKeyView, space === native.spaceButton {
        native.setSpaceCursorTitle(cursorTitle)
      } else if let space, var configuration = space.configuration {
        configuration.title = cursorTitle
        configuration.image = nil
        space.configuration = configuration
      }
      setSpaceCursorDimmed(true, activeSpace: space as? KeyboardKeyButton)
      if hapticsEnabled {
        cursorSelectionFeedback.prepare()
        let profile = hapticProfile
        if !hapticsEngine.play(profile: profile, event: .glideStart) {
          triggerFallbackImpact(profile: profile)
        }
      }
    case .changed:
      let steps = cursorMovement.advance(to: position, document: document)
      var movedAny = steps != 0
      if spaceDragEditsComposition && hasComposition {
        moveCompositionCaret(
          by: steps,
          bySegment: inputScheme.editsBySyllable && SpaceCursorMovement.movesBySegment(velocity: velocity))
      } else {
        moveCursor(by: steps)
        if let verticalPosition {
          let vSteps = cursorVerticalStepper.advance(to: verticalPosition, document: document)
          if vSteps != 0 {
            moveCursorVertically(byLines: vSteps)
            movedAny = true
          }
        }
      }
      if movedAny && hapticsEnabled {
        if !hapticsEngine.play(profile: hapticProfile, event: .cursorTick) {
          cursorSelectionFeedback.selectionChanged()
        }
      }
      if !cursorMovement.isActive {
        cursorVerticalStepper.cancel()
        setSpaceCursorDimmed(false)
        updateSpaceKeyTitle()
      }
    case .ended, .cancelled, .failed:
      cursorMovement.cancel()
      cursorVerticalStepper.cancel()
      setSpaceCursorDimmed(false)
      updateSpaceKeyTitle()
    default: break
    }
  }

  /// 按 `TextCursorEditingPolicy` 逐行上下移动文档光标（正数向下、负数向上）。
  private func moveCursorVertically(byLines lines: Int) {
    guard lines != 0 else { return }
    let stepCount = min(abs(lines), 6)
    let downward = lines > 0
    for _ in 0..<stepCount {
      let before = textDocumentProxy.documentContextBeforeInput ?? ""
      let after = textDocumentProxy.documentContextAfterInput ?? ""
      let offset = downward
        ? TextCursorEditingPolicy.moveDownOffset(beforeCursor: before, afterCursor: after)
        : TextCursorEditingPolicy.moveUpOffset(beforeCursor: before)
      guard offset != 0 else { break }
      moveCursor(by: offset)
    }
  }

  /// 空格轨道板拖动期间适度淡出周围按键并施加轻柔压陷缩放，仅保留正在拖动的空格视觉聚焦与轨道板锁定态（覆盖 26 键、传统九键与原生九键等全部键面）。
  private func setSpaceCursorDimmed(_ dimmed: Bool, activeSpace: KeyboardKeyButton? = nil) {
    let nativeSpace = iosNativeNineKeyView?.spaceButton as? KeyboardKeyButton
    let fallbackSpace: KeyboardKeyButton? = (iosNativeNineKeyView?.isHidden == false)
      ? (nativeSpace ?? (spaceButton as? KeyboardKeyButton))
      : (spaceButton as? KeyboardKeyButton)
    let targetSpace = dimmed ? (activeSpace ?? fallbackSpace) : nil
    let allSpaces = spaceKeys.compactMap({ $0 as? KeyboardKeyButton }) + [nativeSpace].compactMap { $0 }
    for key in allSpaces {
      key.isCursorTrackpadActive = dimmed && (key === targetSpace)
    }
    guard spaceCursorDimmed != dimmed else { return }
    spaceCursorDimmed = dimmed
    let targetAlpha: CGFloat = dimmed ? 0.28 : 1
    let targetTransform: CGAffineTransform = (dimmed && !UIAccessibility.isReduceMotionEnabled)
      ? CGAffineTransform(scaleX: 0.985, y: 0.985)
      : .identity
    let rows: [UIView] = ([numberRowView, symbolExtraRowView, nineKeyContainer] as [UIView?]).compactMap { $0 }
      + letterRowViews + symbolRowViews + symbolLayerRowViews
      + fourteenKeyRowViews + eighteenKeyRowViews + zhuyinRowViews
    let actionSiblings = (actionRow?.arrangedSubviews ?? []).filter { $0 !== spaceButton && $0 !== splitSpaceButton }
    let nativeNineKeySiblings = iosNativeNineKeyView?.spaceCursorDimmedViews ?? []
    UIView.animate(withDuration: 0.12, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction]) {
      for view in rows + actionSiblings + nativeNineKeySiblings {
        view.alpha = targetAlpha
        view.transform = targetTransform
      }
    }
  }

  /// 挂接个人触点偏移在线学习器、命中容差档位与 26 键语言模型驱动动态热区到键区根视图。
  private func configureTouchHitTuning(on root: KeyAreaStackView) {
    root.touchTargetTolerance = touchTargetTolerance
    root.virtualKeyOffset = { [weak self] control, frame in
      guard let self, self.adaptiveTouchOffsetEnabled,
            !self.isCredentialField, !self.isVoiceOverRunning(),
            let key = self.learnedTouchOffsetKey(for: control) else { return .zero }
      return self.touchOffsetTrainer.offset(forKey: key, keyFrame: frame, posture: self.currentTouchPosture)
    }
    root.dynamicHitboxWeights = { [weak self] in
      guard let self, !self.isCredentialField, !self.isVoiceOverRunning(),
            !self.showsSymbols, !self.isInLocalMode, !self.replyKeyboardShown,
            !self.usesLetterGrid else { return nil }
      if self.isChineseMode {
        if self.inputScheme == .quanpin {
          return DynamicKeyHitboxPredictor.blend(
            engineWeights: self.activeEngineNextKeyWeights,
            fallbackWeights: DynamicKeyHitboxPredictor.quanpinWeights(for: self.activeChineseRawKeys)
          )
        }
        if self.typesShuangpinLetters {
          return DynamicKeyHitboxPredictor.blend(
            engineWeights: self.activeEngineNextKeyWeights,
            fallbackWeights: DynamicKeyHitboxPredictor.shuangpinWeights(for: self.activeChineseRawKeys)
          )
        }
        return nil
      }
      let completions = self.visibleCandidatesArePrediction ? [] : self.visibleCandidates
      return DynamicKeyHitboxPredictor.englishWeights(for: self.englishWordBeforeCursor, completions: completions)
    }
    root.dynamicHitboxLetterIndex = { [weak self] control in
      guard let self,
            let entry = self.letterButtons.first(where: { $0.button === control }),
            let scalar = entry.lowercase.unicodeScalars.first,
            scalar.value >= 97, scalar.value <= 122 else { return nil }
      return Int(scalar.value - 97)
    }
    root.dynamicHitboxLetterButtons = { [weak self] in
      self?.letterButtons.map(\.button) ?? []
    }
    root.dynamicHitboxPairPenalty = { [weak self] orig, remapped in
      self?.dynamicHitboxRevertTracker.penalty(original: orig, remapped: remapped) ?? 0
    }
    root.onDynamicHitboxRemap = { [weak self] orig, remapped in
      self?.dynamicHitboxRevertTracker.recordRemap(
        original: orig,
        remapped: remapped,
        now: ProcessInfo.processInfo.systemUptime
      )
    }
  }

  private func learnedTouchOffsetKey(for control: UIControl) -> String? {
    if control === microsoftFinalKey { return ";" }
    if let entry = letterButtons.first(where: { $0.button === control }) {
      return entry.lowercase
    }
    if isChineseMode, inputScheme == .nineKey, !showsSymbols, !isInLocalMode {
      if let native = iosNativeNineKeyView, !native.isHidden {
        guard !native.isNumericMode else { return nil }
        for digit in 2...9 where native.digitButtons[digit] === control {
          return String(digit)
        }
        return nil
      }
      if !nineKeyContainer.isHidden, !(nineGrid?.isHidden ?? true),
         let entry = nineKeyGridKeys.first(where: { (2...9).contains($0.digit) && $0.button === control }) {
        return String(entry.digit)
      }
    }
    return nil
  }

  /// 按当前可见九键视图查找 `2..9` 对应的数字按钮，供九键点按偏心校准复用。
  private func nineKeyTapDigitButton(for character: String) -> UIButton? {
    guard character.count == 1, let digit = Int(character), (2...9).contains(digit) else { return nil }
    if let native = iosNativeNineKeyView, !native.isHidden {
      return native.isNumericMode ? nil : native.digitButtons[digit]
    }
    guard !nineKeyContainer.isHidden, !(nineGrid?.isHidden ?? true) else { return nil }
    return nineKeyGridKeys.first(where: { $0.digit == digit })?.button
  }

  /// 记录真实手指落点偏差（脱敏相对均值），并返回扣除系统偏心后的补偿落点供空间纠错引擎使用。
  private func recordAndCompensateTouchOffset(
    character: String,
    touchDown: CGPoint,
    isRealTouch: Bool
  ) -> CGPoint {
    let keyButton: UIButton? = character == ";"
      ? microsoftFinalKey
      : (letterButtons.first(where: { $0.lowercase == character })?.button ?? nineKeyTapDigitButton(for: character))
    guard adaptiveTouchOffsetEnabled, !isCredentialField, !isVoiceOverRunning(),
          let root = keyboardRoot as? KeyAreaStackView,
          let keyButton else {
      return touchDown
    }
    let keyFrame = KeyAreaStackView.layoutFrame(of: keyButton, in: root)
    guard !keyFrame.isEmpty else { return touchDown }
    let posture = currentTouchPosture
    let compensated = touchOffsetTrainer.compensatedTouchPoint(
      touchDown, forKey: character, keyFrame: keyFrame, posture: posture)
    if isRealTouch {
      touchOffsetTrainer.record(key: character, touchPoint: touchDown, keyFrame: keyFrame, posture: posture)
    }
    return compensated
  }

  /// 计算落点相对于所按英文键中心的归一化偏移 `(dx, dy)`，供引擎英文邻键空间纠错使用。
  private func normalizedEnglishKeyTouchOffset(character: String, touchDown: CGPoint) -> (Float, Float)? {
    let lower = character.lowercased()
    guard let root = keyboardRoot as? KeyAreaStackView,
          let keyButton = letterButtons.first(where: { $0.lowercase == lower })?.button else {
      return nil
    }
    let keyFrame = KeyAreaStackView.layoutFrame(of: keyButton, in: root)
    guard keyFrame.width > 1, keyFrame.height > 1 else { return nil }
    let dx = max(-0.75, min(0.75, Float((touchDown.x - keyFrame.midX) / keyFrame.width)))
    let dy = max(-0.75, min(0.75, Float((touchDown.y - keyFrame.midY) / keyFrame.height)))
    return (dx, dy)
  }

  /// 键盘区快速下滑收起键盘手势回调。
  @objc private func handleBoardSwipeDismissPan(_ pan: UIPanGestureRecognizer) {
    let translation = pan.translation(in: view)
    let velocity = pan.velocity(in: view)
    let downwardCornerActive = swipeSymbolsEnabled && swipeSymbolsDirection == .down
    switch pan.state {
    case .began:
      boardSwipeDismissTriggered = false
    case .changed, .ended:
      guard !boardSwipeDismissTriggered else { return }
      if BoardSwipeDismissPolicy.shouldDismiss(
        translation: translation,
        velocity: velocity,
        downwardCornerSwipeActive: downwardCornerActive
      ) {
        boardSwipeDismissTriggered = true
        if hapticsEnabled {
          let profile = hapticProfile
          if !hapticsEngine.play(profile: profile, event: .glideStart) {
            triggerFallbackImpact(profile: profile)
          }
        }
        dismissKeyboard()
      }
    case .cancelled, .failed:
      boardSwipeDismissTriggered = false
    default:
      break
    }
  }

  private func handleSpace() {
    session.flushPendingCharacters()
    flushDeferredInputSnapshot()
    if hasHandwritingInk { _ = handwritingView?.commitFirst(); return }
    playInputClick(.space)
    if !nineKeyQuickSymbols.isEmpty {
      clearSmartPunctuationArming()
      let index = nineKeyQuickSymbols.indices.contains(nineKeyQuickSymbolIndex) ? nineKeyQuickSymbolIndex : 0
      commitNineKeyQuickSymbol(at: index, playClick: false)
      return
    }
    // A space right after a committed Chinese mark rewrites it as ASCII and is swallowed: the
    // user is correcting the mark they just typed, not typing a mark and then a space. Checked
    // before anything else claims the key, and before the English branch, because the mark it
    // corrects was committed while the keyboard was in Chinese.
    let conversion = session.smartPunctuationDecision(
      character: " ", preceding: precedingCharacter,
      timestampMilliseconds: smartPunctuationNow, editorGeneration: smartPunctuationEditor,
      repeatSnapshot: nil, spaceSnapshot: armedSpaceConversion)
    if let ascii = conversion["space_ascii"]
        .flatMap({ MetasequoiaInputSessionBridge.strictUInt64($0) })
        .flatMap(UInt8.init(exactly:)),
       let scalar = UnicodeScalar(UInt32(ascii)) {
      clearSmartPunctuationArming()
      replacePrecedingCharacter(with: String(Character(scalar)))
      return
    }
    clearSmartPunctuationArming()
    // 用户刚通过左右滑空格主动选中某候选词（含组字候选、中/英联想候选、邮箱后缀）时，轻点空格即确认上屏该高亮项。
    if let highlighted = spaceHighlightedCandidateIndex {
      spaceHighlightedCandidateIndex = nil
      if highlighted < activeStripCandidateCount, visibleCandidates.indices.contains(highlighted) {
        selectCandidate(at: highlighted)
        return
      }
    }
    if !isChineseMode {
      let document = KeyboardHostContext.documentIdentifier(for: textDocumentProxy)
      let now = ProcessInfo.processInfo.systemUptime
      if englishCorrectionsEnabled,
         englishTypingAssist.shouldTriggerDoubleSpacePeriod(
           now: now,
           beforeCursor: textDocumentProxy.documentContextBeforeInput,
           document: document
         ) {
        deleteOwnBackward()
        insertOwnText(". ")
        englishTypingAssist.recordDoubleSpacePeriodApplied(document: document)
        updateAutomaticCapitalization()
        refreshEnglishSuggestions()
        return
      }
      if commitEnglishBoundary(" ") {
        englishTypingAssist.recordSingleSpace(now: now, document: document, autoInserted: true)
        return
      }
      insertDirectText(" ")
      englishTypingAssist.recordSingleSpace(now: now, document: document, autoInserted: false)
      refreshEnglishSuggestions()
      return
    }
    if inputScheme.isJapanese && hasComposition
        && Self.japaneseSpaceConverts(candidateCount: visibleCandidates.count,
                                      firstSource: visibleCandidateSources.first ?? -1) {
      let next = (japaneseConversionIndex.map { $0 + 1 } ?? 0) % visibleCandidates.count
      japaneseConversionIndex = next
      renderCandidateStrip()
      updateSpaceKeyTitle()
      updateReturnKey()
      return
    }
    // In Zhuyin Space is a key of the spelling while the list is closed: tone 1 on a pending syllable, or the key that opens the list. With the list open it picks the highlighted row below, like any list.
    if typesZhuyin && hasComposition && !zhuyinListOpen {
      let snapshot = session.handleCharacter(" ")
      render(snapshot)
      if !snapshot.isHandled { insertDirectText(" ") }
      return
    }
    // 中文上屏后纯联想态（无组字）按空格与英文保持一致：收起联想条并直接插入空格，不选中首位联想词。
    if (enginePrediction || visibleCandidatesArePrediction) && !hasComposition {
      if enginePrediction {
        render(session.cancel())
      } else {
        updateCandidateStrip(preedit: "", candidates: [])
      }
      insertDirectText(" ")
      return
    }
    let snapshot = commitVisibleCandidate()
    // An unhandled Space can still carry a commit: the Korean syllable it ended. That goes in first and the space after it.
    render(snapshot)
    if !snapshot.isHandled {
      insertDirectText(" ")
    }
  }

  // Gated the same way as handleSpace: a Return that commits a composition has done its job, and
  // the newline is only the key's own character. Inserting it unconditionally appended a stray
  // newline after every committed word, and in a field whose return key is 发送 or 完成 it also
  // fired that field's primary action. macOS swallows Return during a composition for this reason.
  private func handleReturn() {
    session.flushPendingCharacters()
    flushDeferredInputSnapshot()
    if hasHandwritingInk { _ = handwritingView?.commitFirst(); return }
    playInputClick(.enter)
    if !nineKeyQuickSymbols.isEmpty && !hasComposition {
      clearNineKeyQuickSymbols(refreshStrip: true)
    }
    if inputScheme.isJapanese && hasComposition {
      let index = japaneseConversionIndex
      japaneseConversionIndex = nil
      render(index.flatMap { visibleCandidateEngineIndices.indices.contains($0) ?
        session.selectCandidate(at: UInt(visibleCandidateEngineIndices[$0])) : nil }
        ?? session.commitReading())
      return
    }
    let snapshot = endComposition(at: .returnKey)
    // 未处理的回车仍可能带着上屏内容：它结束的韩语音节或越南语单词。先写入上屏内容，再换行。从打开的列表里选的汉字、注音转换结果和藏文音节以已处理返回，不换行。
    render(snapshot)
    if !snapshot.isHandled {
      pairedPunctuation.clear()
      insertOwnText("\n")
    }
  }

  /// Ends an open composition the way `boundary` calls for. An idle session still gets finishComposition, which reports itself unhandled so the caller knows nothing was committed.
  private func endComposition(at boundary: CompositionBoundary) -> MetasequoiaInputSnapshot {
    switch CompositionBoundaryPolicy.action(composing: hasComposition, scheme: inputScheme, boundary: boundary,
                                            koreanHanjaListOpen: koreanHanjaListOpen,
                                            requiresCandidateSelection: requiresCandidateSelection,
                                            hasCandidates: !visibleCandidates.isEmpty) {
    case .commitRaw: session.commitRaw()
    case .commitCandidate: session.commitCandidate()
    case .finishComposition, .none: session.finishComposition()
    }
  }

  @objc private func handleInputModeButton(_ sender: UIButton, event: UIEvent) {
    if event.allTouches?.contains(where: { touch in touch.phase == .began }) == true {
      countKeyPress(TypingKeyID.globe)
      render(endComposition(at: .modeSwitch))
    }
    handleInputModeList(from: sender, with: event)
  }

  /// 键盘每次经 `textDocumentProxy` 改动文档之后都记一笔，`textWillChange` 据此认出自己的回声。
  private func noteOwnEdit() {
    ownEditEcho.recordOwnEdit(at: ProcessInfo.processInfo.systemUptime)
    scheduleEmailSuffixRefresh()
  }

  private var typingSource: TypingSource {
    if localModeTrigger == "R" || (isChineseMode && inputScheme.isJapanese) { return .japanese }
    if localModeTrigger != nil { return .local }
    if !isChineseMode { return .english }
    if inputScheme == .nineKeyShuangpin { return .nineKey }
    if inputScheme == .cantoneseShuangpin { return .cantonese }
    return TypingSource(rawValue: inputScheme.rawValue) ?? .unknown
  }

  /// 运行时提交替换行内预编辑；显式定位在同一次临时标记里指定选区，再取消标记提交完整正文。`continuesComposition` 表示同一次渲染随后还要标记剩下的组字（部分选词）。
  private func insertOwnText(_ text: String, source: TypingSource? = nil, replacingComposition: Bool = false,
                             cursorSuffix: String? = nil, continuesComposition: Bool = false) {
    clearUndoDeleteShortcut()
    glideUndoTracker.clearAll()
    lastEnglishGlideWord = nil
    nineKeyLastGlideUndo = nil
    englishTypingAssist.clearAll()
    lastChosenNineKeySpelling = nil
    clearNineKeyQuickSymbols(refreshStrip: true)
    let isSensitiveOrStructuredField =
      textDocumentProxy.isSecureTextEntry == true
      || [.URL, .emailAddress, .webSearch, .numberPad, .decimalPad, .asciiCapableNumberPad, .phonePad]
        .contains(inputContext.keyboardType)
      || [.password, .newPassword, .oneTimeCode, .username, .emailAddress, .URL]
        .contains(textDocumentProxy.textContentType ?? .init(rawValue: ""))
    let outputText = cursorSuffix == nil
      ? PanguSpacingPolicy.apply(
        inserting: text,
        beforeCursor: textDocumentProxy.documentContextBeforeInput,
        inlineMarkedText: replacingComposition ? inlineMarkedText : "",
        enabled: KeyboardLayoutPreference.autoSpaceCjkLatin,
        isSensitiveOrStructuredField: isSensitiveOrStructuredField
      )
      : text
    let cursor = cursorSuffix.flatMap { suffix -> Int? in
      guard !suffix.isEmpty, outputText.utf16.suffix(suffix.utf16.count).elementsEqual(suffix.utf16) else { return nil }
      return outputText.utf16.count - suffix.utf16.count
    }
    if replacingComposition && (!inlineMarkedText.isEmpty || cursor != nil) {
      // 正文与 UTF-16 选区一起交给 UIKit，避免方向移动在 emoji、组合字符或双向文本里猜错单位。
      inlineMarkedText = ""
      if cursor == nil && continuesComposition {
        // 部分选词：直接提交替换标记区；先重标记再 unmark、紧接着又标记剩余组字的跨进程调用，会让剩余组字覆盖已选汉字（#10284）。
        textDocumentProxy.insertText(outputText)
      } else {
        // 组字到此结束时用「改标记再取消标记」上屏，不用 insertText：系统文本框的 insertText 会替换标记文本，自绘输入框（如 Flutter 的 FlutterTextInputView）的 insertText 只替换当前选区，而选区是标记末尾的光标，拼音会留在原处、汉字插在后面（#10873）。
        if cursor != nil { pairedPunctuation.clear() }
        textDocumentProxy.setMarkedText(outputText, selectedRange: NSRange(location: cursor ?? outputText.utf16.count, length: 0))
        textDocumentProxy.unmarkText()
      }
      noteOwnEdit()
    } else {
      showInlineComposition("")
      textDocumentProxy.insertText(outputText)
      noteOwnEdit()
    }
    recordTypingStatistics(text, source: source ?? typingSource)
  }

  /// 韩语、越南语和藏文不论全角开关如何都写半角 ASCII，与运行时对它们上屏内容的处理一致。
  private func insertDirectText(_ text: String, source: TypingSource? = nil) {
    insertOwnText(FullWidthInputPolicy.output(text, enabled: fullWidthInput && !typesKorean && !typesCasedLetters), source: source)
  }

  /// The runtime converts what it commits and the keyboard converts what it inserts itself, so both are told together.
  private func setFullWidthInput(_ enabled: Bool) {
    fullWidthInput = enabled
    session.setCharacterWidth(fullwidth: enabled)
  }

  private static func sharedChinesePunctuation(_ preferences: [String: Any]?) -> Bool {
    preferences?["chinese_punctuation"] as? Bool ?? true
  }

  private func setChinesePunctuation(_ enabled: Bool) {
    chinesePunctuation = enabled
    session.setChinesePunctuation(enabled)
    // The Zhuyin panel's faces follow the switch, and it can flip while the panel is on screen.
    if typesZhuyin { updateSymbolKeyFaces() }
  }

  /// iOS 端已移除 AI 功能，始终清空运行时 AI 凭据。
  private func synchronizeAICredential() {
    session.setAICredential(nil)
  }

  /// 精简版完全离线运行，不发起在线候选请求。
  private func synchronizeOnlineCandidatePreference() {
    onlineCandidatesEnabled = false
    onlineCandidates.cancel()
  }

  /// A value changed in the settings app replaces the card's switch; a document that only changed something else leaves it.
  private func synchronizeChinesePunctuation() {
    let shared = Self.sharedChinesePunctuation(session.sharedPreferences)
    defer { appliedChinesePunctuation = shared }
    guard shared != appliedChinesePunctuation else { return }
    setChinesePunctuation(shared)
  }

  /// A width changed in the settings app replaces the card's switch; a document that only changed something else leaves it.
  private func synchronizeCharacterWidth() {
    let width = CharacterWidthPreference.value(in: session.sharedPreferences)
    defer { appliedCharacterWidth = width }
    guard CharacterWidthPreference.overridesToggle(previous: appliedCharacterWidth, next: width) else { return }
    setFullWidthInput(width == CharacterWidthPreference.fullwidth)
  }

  // Swallowing this left the settings screen showing zeros with nothing to explain them, which is how it reached a bug report rather than the person typing. The reason does not change between keystrokes and a banner on each one would bury the composition, so it is said once per session.
  // The shared store holds commits in this process and rewrites and fsyncs the file only once 30 seconds have passed since its last write (or on `flushTypingStatistics`), but that write, and the first read of the file, still happen inside a call, so it runs off main on a serial queue.
  /// 精简版已移除打字统计与按键热力落盘。
  private func recordTypingStatistics(_ text: String, source: TypingSource) {}

  private func startCountingKeyPresses() {
    keyPressFlushTimer?.invalidate()
    keyPressFlushTimer = nil
    countsKeyPresses = false
    _ = keyPresses.drain()
  }

  /// Fields that hold a password or a one-time code, whose key presses are never counted.
  private static let credentialContentTypes: Set<UITextContentType> = [.password, .newPassword, .oneTimeCode]

  /// A secure field, or one marked only by its content type as a password or one-time code. Key presses there are not counted and the cloud clipboard is neither shown nor inserted.
  static func isCredentialField(secure: Bool?, contentType: UITextContentType?) -> Bool {
    if secure == true { return true }
    if let contentType, credentialContentTypes.contains(contentType) { return true }
    return false
  }
  private var isCredentialField: Bool {
    Self.isCredentialField(secure: textDocumentProxy.isSecureTextEntry, contentType: textDocumentProxy.textContentType ?? nil)
  }

  /// One press of a soft key, by its id in `TypingKeyID`; `nil` is a key with no id, which is not counted. Secure and credential fields are skipped as well: iOS normally swaps in the system keyboard for secure ones, and a host that does not, or that marks a field only by its content type, still gets nothing recorded.
  private func countKeyPress(_ id: String?) {
    guard let id, countsKeyPresses, hasFullAccess, privacyGate.allows(.keys) else { return }
    for batch in keyPresses.record(id, day: TypingStatistics.dayKey(Date())) { writeKeyPresses(batch) }
  }

  @objc private func flushKeyPresses() {
    if let batch = keyPresses.drain() { writeKeyPresses(batch) }
  }

  /// 按键批次和攒着的上屏一起写出：30 秒定时器、键盘收起和宿主退到后台（扩展可能不经 viewWillDisappear 就被结束）都走这里。
  @objc private func flushStatistics() {
    flushKeyPresses()
    flushTypingStatistics()
  }

  /// 共享层的 `record` 把上屏攒在本进程里，距上次写文件满 30 秒的下一次上屏才写，停下不打字时最后一批会一直留在内存里，进程被杀就丢了，设置页也看不到。所以键盘收起、换输入框、宿主退到后台和每 30 秒的定时器在这里要它写出。排在统计队列上，跟在之前交出去的 record 后面；没有攒着的上屏时共享层不碰磁盘。flush 失败只记进诊断日志，不打扰正在打字的人。
  private func flushTypingStatistics() {
    guard typingStatisticsUnflushed else { return }
    typingStatisticsUnflushed = false
    statisticsQueue.async {
      do { try TypingStatisticsStore().flush() } catch { DiagnosticLog.shared.write("statistics_flush_failed") }
    }
  }

  private func writeKeyPresses(_ batch: TypingKeyBatch) {
    statisticsQueue.async { [weak self] in
      do {
        let recorded = try TypingStatisticsStore().recordKeys(batch.keys, day: batch.day)
        // Nothing taken means statistics were turned off since the keyboard last asked.
        guard recorded == 0 else { return }
        DispatchQueue.main.async { [weak self] in
          guard let self else { return }
          countsKeyPresses = false
          _ = keyPresses.drain()
        }
      } catch {
        let message = error.localizedDescription
        DispatchQueue.main.async { [weak self] in
          guard let self, !self.reportedStatisticsFailure else { return }
          self.reportedStatisticsFailure = true
          self.showDiagnostic("统计未能写入：\(message)")
        }
      }
    }
  }

  private func deleteOwnBackward() {
    showInlineComposition("")
    textDocumentProxy.deleteBackward()
    noteOwnEdit()
  }

  /// Bring the host's marked text in line with `text`; an empty `text` takes it out.
  private func showInlineComposition(_ text: String) {
    guard let edit = InlineCompositionPolicy.edit(showing: inlineMarkedText, next: text) else { return }
    inlineMarkedText = text
    switch edit {
    case .mark(let marked):
      textDocumentProxy.setMarkedText(marked, selectedRange: NSRange(location: (marked as NSString).length, length: 0))
    case .clear:
      textDocumentProxy.setMarkedText("", selectedRange: NSRange(location: 0, length: 0))
      textDocumentProxy.unmarkText()
    }
    noteOwnEdit()
  }

  func render(_ snapshot: MetasequoiaInputSnapshot, source originalSource: TypingSource? = nil,
              appendingLiteral: String? = nil,
              compositionOrigin: GlideCompositionOriginTracker.Origin? = nil) {
    // 若先前抬手保留的实时预览态尚未清掉（例如用户在异步解码落地前抢先敲了键），在此同帧清掉并直接交由本次快照的正式候选接管。
    if !glideActive, activeGlideLivePreview != nil {
      clearGlideLivePreviewState()
    }
    // 控制命令已产生更新快照时，之前异步按键的候选帧不能再覆盖选词、删除或模式切换后的状态。
    deferredInputSnapshot = nil
    candidateRevision &+= 1
    // 下面的 `updateCandidateStrip` 用这次快照的候选盖掉 1 键放进来的常用标点。
    nineKeyQuickSymbols = []
    nineKeyQuickSymbolIndex = 0
    let source = originalSource ?? typingSource
    // 看这次快照是否还在本地模式，不能看 `isInLocalMode`：它此刻还是上一个快照的值，刚从菜单打开模式时是 none，会把刚设好的触发字母清掉，候选栏标题就只剩字母、打字统计也不再记作本地模式。
    if localModeTrigger != nil && !snapshot.isInLocalMode {
      localModeTrigger = nil
      showsSymbols = false
    }
    currentLocalMode = snapshot.localMode
    // 样式在偏好改动后空闲重建时才变；变了就重画受影响的键面。
    if currentCornerQuotes != snapshot.cornerQuotes || currentHollowBrackets != snapshot.hollowBrackets
      || currentEnumerationCommaBackslash != snapshot.enumerationCommaBackslash
      || currentEnumerationCommaSlash != snapshot.enumerationCommaSlash {
      currentCornerQuotes = snapshot.cornerQuotes
      currentHollowBrackets = snapshot.hollowBrackets
      currentEnumerationCommaBackslash = snapshot.enumerationCommaBackslash
      currentEnumerationCommaSlash = snapshot.enumerationCommaSlash
      updateSymbolKeyFaces()
      if !symbolLayerKeys.isEmpty { updateSymbolLayerFaces() }
    }
    currentNineKeySpellings = snapshot.nineKeySpellings
    currentNineKeyPreedit = snapshot.preedit
    currentNineKeyEditingText = snapshot.editingText
    currentNineKeyReading = snapshot.nineKeyReading
    if snapshot.editingText.isEmpty
      || lastChosenNineKeySpelling?.spellings != snapshot.nineKeySpellings
      || lastChosenNineKeySpelling?.preedit != snapshot.preedit {
      lastChosenNineKeySpelling = nil
    }
    currentNineKeySingleCharacter = snapshot.nineKeySingleCharacter
    currentNineKeyStrokes = snapshot.nineKeyStrokes
    updateLetterCaseControls()
    let committingFromGlide = glideUndoTracker.hasActiveGlideComposition && snapshot.commitText != nil
    if snapshot.commitText != nil || appendingLiteral != nil {
      let commit = snapshot.commitText.map { source == .japanese || !snapshot.scriptConversion ? $0 : chineseOutput($0) } ?? ""
      let suffix = snapshot.commitCursorSuffix.map {
        (source == .japanese || !snapshot.scriptConversion ? $0 : chineseOutput($0)) + (appendingLiteral ?? "")
      }
      let writtenText = commit + (appendingLiteral ?? "")
      // 原组字和数字作为同一次文档替换提交；先撤标记再插数字会读到尚未更新的选区，数字可能跑到拼音前面。
      insertOwnText(writtenText, source: source,
                    replacingComposition: snapshot.commitText != nil, cursorSuffix: suffix,
                    continuesComposition: !snapshot.preedit.isEmpty)
      if snapshot.commitText != nil, let strokeId = activeNineKeyTraceStrokeId {
        activeNineKeyTraceStrokeId = nil
        NineKeyGlideTraceRecorder.shared.recordOutcome(strokeId: strokeId, action: "committed", word: writtenText)
      }
      if snapshot.commitText != nil {
        session.invalidateSurroundingContextCache()
      }
      if committingFromGlide {
        glideUndoTracker.markGlideDecoded()
        glideUndoTracker.recordCommittedIfFromGlide(
          text: writtenText,
          stillComposing: !snapshot.preedit.isEmpty,
          document: KeyboardHostContext.documentIdentifier(for: textDocumentProxy))
      }
      // 确认候选词上屏后不再记录回退重组字快照，按删除键直接删除输入框正文。
      chineseCommitUndo = nil
      if let engineCommit = snapshot.commitText, !engineCommit.isEmpty,
         snapshot.preedit.isEmpty, isChineseMode, source != .japanese {
        commitLearningUndo.record(
          committedWordInDocument: commit,
          trailingLiteral: appendingLiteral ?? "",
          engineCommittedText: engineCommit,
          document: KeyboardHostContext.documentIdentifier(for: textDocumentProxy),
          now: ProcessInfo.processInfo.systemUptime)
      } else if !snapshot.preedit.isEmpty {
        commitLearningUndo.clear()
      }
    }
    let wasComposing = renderedComposition
    let wasKoreanHanjaListOpen = koreanHanjaListOpen
    hasComposition = !snapshot.preedit.isEmpty
    if hasComposition || snapshot.commitText != nil {
      reconversionTarget = nil
    }
    if !hasComposition {
      if !committingFromGlide { glideUndoTracker.clearActiveGlideComposition() }
      glideOriginTracker.clear()
      nineKeyLastGlideUndo = nil
      if compositionOrigin != .glide, let strokeId = activeNineKeyTraceStrokeId {
        activeNineKeyTraceStrokeId = nil
        NineKeyGlideTraceRecorder.shared.recordOutcome(strokeId: strokeId, action: "cleared")
      }
      activeChineseRawKeys = ""
    } else {
      chineseCommitUndo = nil
      commitLearningUndo.clear()
      if isChineseMode {
        if inputScheme == .nineKey {
          let raw = snapshot.editingText.isEmpty ? snapshot.preedit : snapshot.editingText
          activeChineseRawKeys = String(raw.filter { $0 >= "2" && $0 <= "9" })
        } else if inputScheme == .quanpin {
          let raw = snapshot.editingText.isEmpty ? snapshot.preedit : snapshot.editingText
          activeChineseRawKeys = String(raw.lowercased().filter { $0 >= "a" && $0 <= "z" })
        } else {
          activeChineseRawKeys = ""
        }
      } else {
        activeChineseRawKeys = ""
      }
      let originText = snapshot.editingText.isEmpty ? snapshot.preedit : snapshot.editingText
      glideOriginTracker.reconcile(editingText: originText, newOrigin: compositionOrigin)
    }
    if isChineseMode && (inputScheme == .quanpin || typesShuangpinLetters) {
      activeEngineNextKeyWeights = snapshot.nextKeyWeights
    } else {
      activeEngineNextKeyWeights = nil
    }
    requiresCandidateSelection = snapshot.requiresCandidateSelection
    enginePrediction = snapshot.isPrediction
    if hasComposition != wasComposing { updateFourteenKeySeparator() }
    // 菜单与工具栏共用顶栏，组字时顶栏会变成候选条；菜单打开时到来的组字（手写或回复结果）会把菜单关掉。
    if hasComposition && morePicker != nil { closeKeyboardPicker() }
    strokeKeys?.setComposing(hasComposition)
    if !hasComposition || snapshot.commitText != nil { japaneseConversionIndex = nil }
    if inputScheme.isJapanese {
      updateSpaceKeyTitle()
      updateReturnKey()
    } else if hasComposition != wasComposing {
      // With inline preedit off nothing reaches the field, so textDidChange never fires; return switches to 确认 and the accent here, when a composition starts or ends (dc.html L2217).
      updateReturnKey()
    }
    if !hasComposition { applyLearningPreferences() }
    showDiagnostic(snapshot.diagnosticText)
    // 已选的那一段领在读音前面，与来源把 word_for_creating_word 拼在读音前面是同一件事。拼写以「拼音分词」作为标记文本写进编辑框；候选条只在全拼 14 键的读音行、已选的那一段和本地模式名里画它（`updatePreeditButton`）。
    // 全拼九键的 `preedit` 是数字、14 键的是组码字母，读音行显示 Engine 给的拼音读音（`ning'bai`；首选是英文词时是这个词的字母）；没有读音时才退回 `preedit`。
    let shownPreedit = !snapshot.nineKeyReading.isEmpty ? snapshot.nineKeyReading
      : inputScheme.isJapanese && !snapshot.reading.isEmpty ? snapshot.reading : snapshot.preedit
    let composing = snapshot.phrasePrefix + shownPreedit
    visiblePhrasePrefix = snapshot.phrasePrefix
    // The `editing_text` of an in-place scheme is the keys of what it composes, not a spelling with a caret to move.
    // 五笔 14 键的 `editing_text` 是各组的代表字母（QW QW 是 `qq`），不是用户打的码，读音行和拼写菜单都不显示它；它只用来给其余候选比对编码提示（`wubiCodeHint`）。
    let wubiGrid = typesWubiGrid
    visibleWubiGridKeys = wubiGrid ? snapshot.editingText : ""
    let spellingCaret = inputScheme.hasSpellingCaret && !wubiGrid
    visibleCaretSpelling = spellingCaret ? snapshot.editingTextWithCaret : nil
    let japaneseReading = inputScheme.isJapanese && !snapshot.reading.isEmpty ? snapshot.reading : nil
    // 26 键、九键及 14/18 键的中文输入不在宿主输入框内写入未确认拼音（`markedText`）；
    // 九键已选拼音留在候选拼音栏最左侧的同一个选中气泡内，待选词确认后直接上屏汉字；
    // 英文模式、本地输入模式、日语与就地组字（韩语/注音/越南语）仍按原规则写入 `markedText`。
    showInlineComposition(hasComposition && !suppressesInlineComposition
      ? InlineCompositionPolicy.markedText(
        inPlace: isChineseMode && inputScheme.composesInPlace, style: .pinyin,
        drawsKeysAsGlyphs: isChineseMode && inputScheme.drawsKeysAsGlyphs, phrasePrefix: snapshot.phrasePrefix, preedit: shownPreedit,
        editingText: snapshot.editingText, japaneseReading: japaneseReading)
      : "")
    visibleInputGeneration = snapshot.generation
    var visibleIndices = CandidateMarker.visibleIndices(sources: snapshot.candidateSources)
    visibleCandidateIdentities = visibleIndices.map {
      snapshot.candidateIdentities.indices.contains($0) ? snapshot.candidateIdentities[$0] : nil
    }
    func visibleValues<T>(_ values: [T]) -> [T] {
      visibleIndices.compactMap { values.indices.contains($0) ? values[$0] : nil }
    }
    var mergedCandidates = visibleValues(snapshot.candidates)
    var mergedCodes = visibleValues(snapshot.candidateCodes)
    var mergedGlosses = visibleValues(snapshot.candidateGlosses)
    var mergedAnnotations = visibleValues(snapshot.candidateAnnotations)
    var mergedSources = visibleValues(snapshot.candidateSources)
    var mergedFixedPositions = visibleValues(snapshot.candidateFixedPositions)
    var mergedHighlighted = visibleValues(snapshot.candidateHighlighted)
    var mergedConfident = visibleValues(snapshot.candidateConfidentCorrections)
    var mergedCorrected = visibleValues(snapshot.candidateCorrected)
    var lexiconOverrides: [Int: String] = [:]
    if hasComposition && !snapshot.isPrediction {
      let lexiconMatches = systemLexicon.matches(forInput: snapshot.editingText, preedit: shownPreedit)
      if !lexiconMatches.isEmpty {
        let insertBase = mergedCandidates.isEmpty ? 0 : 1
        var offset = 0
        for item in lexiconMatches where !mergedCandidates.contains(item) {
          let idx = insertBase + offset
          mergedCandidates.insert(item, at: idx)
          if !mergedCodes.isEmpty || idx <= mergedCodes.count {
            mergedCodes.insert("", at: min(idx, mergedCodes.count))
          }
          if !mergedGlosses.isEmpty || idx <= mergedGlosses.count {
            mergedGlosses.insert("", at: min(idx, mergedGlosses.count))
          }
          if !mergedAnnotations.isEmpty || idx <= mergedAnnotations.count {
            mergedAnnotations.insert("", at: min(idx, mergedAnnotations.count))
          }
          mergedSources.insert(0, at: min(idx, mergedSources.count))
          mergedFixedPositions.insert(0, at: min(idx, mergedFixedPositions.count))
          mergedHighlighted.insert(false, at: min(idx, mergedHighlighted.count))
          mergedConfident.insert(false, at: min(idx, mergedConfident.count))
          mergedCorrected.insert(false, at: min(idx, mergedCorrected.count))
          visibleIndices.insert(-1, at: min(idx, visibleIndices.count))
          visibleCandidateIdentities.insert(nil, at: min(idx, visibleCandidateIdentities.count))
          offset += 1
        }
        // 记录最终插入位置上的系统短语文本，点选时直接上屏并取消组字。
        for i in insertBase..<(insertBase + offset) {
          lexiconOverrides[i] = mergedCandidates[i]
        }
      }
    }
    visibleLexiconOverrides = lexiconOverrides
    updateCandidateStrip(
                         preedit: composing,
                         candidates: mergedCandidates,
                         candidateCodes: mergedCodes,
                         candidateGlosses: mergedGlosses,
                         candidateAnnotations: mergedAnnotations,
                         candidateSources: mergedSources,
                         candidateFixedPositions: mergedFixedPositions,
                         candidateHighlighted: mergedHighlighted,
                         candidateConfidentCorrections: mergedConfident,
                         candidateCorrected: mergedCorrected,
                         candidatePageCount: snapshot.candidatePageCount,
                         candidateEngineIndices: visibleIndices,
                         answeredByPinyinFallback: snapshot.answeredByPinyinFallback,
                         prediction: snapshot.isPrediction)
    // The Hanja list opens and closes while the syllable keeps composing, and Return chooses a Hanja only while it is open.
    if !inputScheme.isJapanese && koreanHanjaListOpen != wasKoreanHanjaListOpen { updateReturnKey() }
    refreshCandidatePanelAnnotations()
    updateSpellingStrip()
    scheduleCandidateGlosses()
    if onlineCandidatesEnabled {
      onlineCandidates.refresh(allowed: hasFullAccess && hasComposition && !isInLocalMode)
    }
    if !hasComposition {
      releaseDeferredEngineCache()
      if wasComposing { synchronizeShuangpinLayoutPreference() }
    }
  }

  // A diagnostic means the key was handled but something behind it failed, so input keeps working
  // and the message is transient. It replaces the candidate strip, which is empty in exactly the
  // cases that produce one, and clears itself on the next key or after a few seconds.
  private func showDiagnostic(_ diagnostic: String?) {
    diagnosticDismissTimer?.invalidate()
    diagnosticDismissTimer = nil
    visibleDiagnostic = diagnostic
    guard diagnostic != nil else { return }

    let timer = Timer(timeInterval: 4, repeats: false) { [weak self] _ in
      MainActor.assumeIsolated {
        guard let self else { return }
        self.visibleDiagnostic = nil
        self.diagnosticDismissTimer = nil
        self.renderCandidateStrip()
      }
    }
    RunLoop.main.add(timer, forMode: .common)
    diagnosticDismissTimer = timer
  }

  private func chooseVisibleNineKeySpelling(at index: UInt) {
    session.flushPendingCharacters()
    flushDeferredInputSnapshot()
    nineKeyLastGlideUndo = nil
    let idx = Int(index)
    let chosen = currentNineKeySpellings.indices.contains(idx) ? currentNineKeySpellings[idx] : nil
    let previousSpellings = currentNineKeySpellings
    let wasSingleDigit = NineKeySpellingCyclePolicy.isSingleUnlockedDigit(
      preedit: currentNineKeyPreedit,
      editingText: currentNineKeyEditingText,
      isBrowsing: lastChosenNineKeySpelling?.isBrowsing == true,
      browsingSingleDigit: lastChosenNineKeySpelling?.isSingleDigit)
    let snapshot: MetasequoiaInputSnapshot
    if let generation = visibleInputGeneration {
      snapshot = session.chooseNineKeySpelling(generation: generation, at: index)
    } else {
      snapshot = session.chooseNineKeySpelling(at: index)
    }
    if snapshot.isHandled {
      if let strokeId = activeNineKeyTraceStrokeId {
        NineKeyGlideTraceRecorder.shared.recordOutcome(
          strokeId: strokeId, action: "spelling", index: idx, spelling: chosen, preedit: snapshot.preedit)
      }
      let hasUnlockedDigits = snapshot.preedit.utf8.contains { (48...57).contains($0) }
      let firstDigitPartStartsWithChosen: Bool = {
        guard let chosen else { return false }
        let lowered = chosen.lowercased()
        if snapshot.editingText.count == 1 && snapshot.preedit == lowered { return true }
        let firstDigitPart = snapshot.preedit
          .split(separator: "'")
          .first { $0.utf8.contains { (48...57).contains($0) } }
        return firstDigitPart?.hasPrefix(lowered) == true
      }()
      if let chosen,
         snapshot.nineKeySpellings == previousSpellings
           || (NineKeySpellingCyclePolicy.isLetter(chosen)
             && snapshot.nineKeySpellings.contains(chosen)
             && (!hasUnlockedDigits || firstDigitPartStartsWithChosen)) {
        lastChosenNineKeySpelling = (chosen, snapshot.nineKeySpellings, snapshot.preedit, false, wasSingleDigit)
      } else {
        lastChosenNineKeySpelling = nil
      }
    }
    render(snapshot)
  }

  /// 九键展开栏「选拼音」循环切换：走引擎原地浏览接口，多音节或短音节下不提前锁定跳段。
  private func browseVisibleNineKeySpelling(at index: UInt) {
    session.flushPendingCharacters()
    flushDeferredInputSnapshot()
    let idx = Int(index)
    let chosen = currentNineKeySpellings.indices.contains(idx) ? currentNineKeySpellings[idx] : nil
    let previousSpellings = currentNineKeySpellings
    let wasSingleDigit = NineKeySpellingCyclePolicy.isSingleUnlockedDigit(
      preedit: currentNineKeyPreedit,
      editingText: currentNineKeyEditingText,
      isBrowsing: lastChosenNineKeySpelling?.isBrowsing == true,
      browsingSingleDigit: lastChosenNineKeySpelling?.isSingleDigit)
    let snapshot: MetasequoiaInputSnapshot
    if let generation = visibleInputGeneration {
      snapshot = session.browseNineKeySpelling(generation: generation, at: index)
    } else {
      snapshot = session.browseNineKeySpelling(at: index)
    }
    if snapshot.isHandled {
      if let strokeId = activeNineKeyTraceStrokeId {
        NineKeyGlideTraceRecorder.shared.recordOutcome(
          strokeId: strokeId, action: "spelling", index: idx, spelling: chosen, preedit: snapshot.preedit)
      }
      if let chosen, snapshot.nineKeySpellings == previousSpellings {
        lastChosenNineKeySpelling = (chosen, previousSpellings, snapshot.preedit, true, wasSingleDigit)
      } else {
        lastChosenNineKeySpelling = nil
      }
    }
    render(snapshot)
  }

  private func updateCandidateStrip(preedit: String, candidates: [String],
                                    candidateCodes: [String] = [], candidateGlosses: [String] = [],
                                    candidateAnnotations: [String] = [], candidateSources: [Int] = [],
                                    candidateFixedPositions: [Int] = [], candidateHighlighted: [Bool] = [],
                                    candidateConfidentCorrections: [Bool] = [],
                                    candidateCorrected: [Bool] = [],
                                    candidatePageCount: Int = 0,
                                    candidateEngineIndices: [Int]? = nil,
                                    answeredByPinyinFallback: Bool = false, prediction: Bool = false) {
    // 光标前打到 `xxx@` 时邮箱后缀占候选条，排在英文建议之前，与 Android 一样；它们不是 Engine 的候选，不带编码、释义和来源。
    // 还在输入线程上算的英文建议不能再盖掉这次的内容。
    englishSuggestionStripGeneration &+= 1
    englishSuggestionPrefix = ""
    englishSuggestionDocument = nil
    englishSuggestionIsNextWord = false
    let emailSuffixes = emailSuffixesForStrip(preedit: preedit)
    visibleEmailSuffixes = emailSuffixes
    let showsEmailSuffixes = !emailSuffixes.isEmpty
    let candidates = showsEmailSuffixes ? emailSuffixes : candidates
    if visibleCandidates != candidates {
      candidateGlossRequestedGeneration = nil
    }
    let hasOnlineSourceChange = candidateSources != visibleCandidateSources && (
      candidateSources.contains(CandidateMarker.cloudSource)
      || candidateSources.contains(CandidateMarker.aiSource)
      || visibleCandidateSources.contains(CandidateMarker.cloudPendingSource)
      || visibleCandidateSources.contains(CandidateMarker.aiPendingSource)
    )
    pendingLateCandidateRefresh = !showsEmailSuffixes
      && !preedit.isEmpty
      && preedit == visiblePreedit
      && !visibleCandidates.isEmpty
      && !candidates.isEmpty
      && hasOnlineSourceChange
    visiblePreedit = preedit
    visibleCandidates = candidates
    visibleCandidateCodes = showsEmailSuffixes ? [] : candidateCodes
    visibleCandidateGlosses = showsEmailSuffixes ? [] : candidateGlosses
    visibleCandidateAnnotations = showsEmailSuffixes ? [] : candidateAnnotations
    visibleCandidateSources = showsEmailSuffixes ? [] : candidateSources
    visibleCandidateFixedPositions = showsEmailSuffixes ? [] : candidateFixedPositions
    visibleCandidateHighlighted = showsEmailSuffixes ? [] : candidateHighlighted
    visibleCandidateConfidentCorrections = showsEmailSuffixes ? [] : candidateConfidentCorrections
    visibleCandidateCorrected = showsEmailSuffixes ? [] : candidateCorrected
    if showsEmailSuffixes || candidates.isEmpty {
      visibleCandidateEngineIndices = []
    } else if let candidateEngineIndices, candidateEngineIndices.count == candidates.count {
      visibleCandidateEngineIndices = candidateEngineIndices
    } else if candidateSources.isEmpty && visibleCandidateEngineIndices.count == candidates.count {
      // 光标变化只重算邮箱后缀，保留当前 Engine 候选的索引映射。
    } else {
      visibleCandidateEngineIndices = Array(candidates.indices)
    }
    visibleCandidatePageCount = showsEmailSuffixes ? 0 : candidatePageCount
    visibleCandidatesAnsweredByPinyinFallback = showsEmailSuffixes ? false : answeredByPinyinFallback
    visibleCandidatesArePrediction = prediction && !showsEmailSuffixes && !candidates.isEmpty
    spaceHighlightedCandidateIndex = nil
    if spaceCandidateSwipe.isActive && activeStripCandidateCount < 2 {
      cancelSpaceCandidateSwipe(clearSelection: true)
    }
    requestCandidateTranslations()
    // Any new candidate list is a different composition or a different set of matches, so the page
    // it was showing no longer describes anything.
    // A horizontal offset belongs to the previous matches, just like the page index.
    // Cancel deceleration as well so it cannot hide the new leading candidate.
    pendingPreviousStripSnapshot = candidateTransitionAnimator.captureStripSnapshot(
      buttons: candidateStrip.buttons,
      pill: candidateSelectionPill,
      selectedIndex: activeCandidateSelectionIndex,
      in: candidateScrollView
    )
    if candidateScrollView.contentOffset != .zero {
      candidateScrollView.setContentOffset(.zero, animated: false)
    }
    if candidatePanel != nil { expandedStripKeptOffsets = nil }
    renderCandidateStrip()
    if candidatePanel != nil, !candidates.isEmpty {
      let keptOffsets: Set<Int>
      if nineKeyPanelUsesTopBarSpellings {
        keptOffsets = []
      } else {
        view.layoutIfNeeded()
        keptOffsets = visibleStripOffsetsForExpandedPanel()
      }
      expandedStripKeptOffsets = keptOffsets
      applyExpandedStripVisibility(keptOffsets: keptOffsets)
    }
  }

  /// 展开网格仍使用普通当前页；独立来源标注不包含固定位置图钉或原文后缀。
  private func refreshDecorationWords() {
    let hasOverlay = candidateCanvasSkin?.banner?.candidate != nil
    let hosts: [CandidateCanvasHostView?] = [compositionContainer, candidatePanel]
    guard hasOverlay, visibleDiagnostic == nil else {
      for host in hosts where host?.decorationWords.isEmpty == false {
        host?.decorationWords = []
      }
      return
    }
    let previewWords = activeGlidePreviewWords
    let showsGlidePreview = !previewWords.isEmpty
    let page = showsGlidePreview
      ? previewWords
      : (!visibleEmailSuffixes.isEmpty
          ? visibleEmailSuffixes
          : (!nineKeyQuickSymbols.isEmpty ? nineKeyQuickSymbols : Array(visibleCandidates.prefix(candidatePageSize))))
    let activeQuickSymbolIndex = (!showsGlidePreview && visibleEmailSuffixes.isEmpty && !nineKeyQuickSymbols.isEmpty)
      ? (nineKeyQuickSymbols.indices.contains(nineKeyQuickSymbolIndex) ? nineKeyQuickSymbolIndex : 0)
      : nil
    let activeSpaceHighlightedIndex = (!showsGlidePreview && activeQuickSymbolIndex == nil)
      ? spaceHighlightedCandidateIndex.flatMap { page.indices.contains($0) ? $0 : nil }
      : nil
    let words: [ExternalCandidateSkin.Canvas.Word] = page.enumerated().map { index, text in
      if showsGlidePreview {
        return ExternalCandidateSkin.Canvas.Word(text: chineseOutput(text, source: -1), badge: "", highlighted: index == 0)
      }
      let source = visibleCandidateSources.indices.contains(index) ? visibleCandidateSources[index] : -1
      let badge = source == CandidateMarker.cloudSource ? "☁️" : source == CandidateMarker.aiSource ? "🤖" : ""
      let highlighted = activeQuickSymbolIndex.map { $0 == index }
        ?? activeSpaceHighlightedIndex.map { $0 == index }
        ?? japaneseConversionIndex.map { $0 == index }
        ?? (visibleCandidateHighlighted.indices.contains(index) && visibleCandidateHighlighted[index])
      return ExternalCandidateSkin.Canvas.Word(text: chineseOutput(text, source: source), badge: badge, highlighted: highlighted)
    }
    for host in hosts {
      host?.decorationWords = words
      host?.decorationFontFamilies = candidateFontFamilies
    }
  }

  private func renderCandidateStrip() {
    isRenderingCandidateStrip = true
    defer { isRenderingCandidateStrip = false }
    let previousStripSnapshot = pendingPreviousStripSnapshot
      ?? candidateTransitionAnimator.captureStripSnapshot(
        buttons: candidateStrip.buttons,
        pill: candidateSelectionPill,
        selectedIndex: activeCandidateSelectionIndex,
        in: candidateScrollView
      )
    pendingPreviousStripSnapshot = nil
    let isLateRefresh = pendingLateCandidateRefresh
    pendingLateCandidateRefresh = false
    let previewWords = activeGlidePreviewWords
    let showsGlidePreview = !previewWords.isEmpty
    let wasShowingCandidates = stripShowsCandidates
    let showsCandidates = showsGlidePreview || isInLocalMode || !visiblePreedit.isEmpty || !visibleCandidates.isEmpty || visibleDiagnostic != nil
    let stripBecameVisible = !wasShowingCandidates && showsCandidates
    let skin = activeSkin
    stripShowsCandidates = showsCandidates
    compositionContainer?.backgroundColor = currentStripBackground(skin)
    compositionContainer?.canvasVisible = showsCandidates && candidateCanvasActive
    syncTopStripVisibility(previousStripSnapshot: previousStripSnapshot)
    var topRowHeightChanged = false
    var expandVisibilityChanged = false
    var diagnosticVisibilityChanged = false
    UIView.performWithoutAnimation {
      exitLocalModeButton.isHidden = showsGlidePreview || !isInLocalMode
      updateHanjaButton()
      updatePreeditButton()
      // 先同步原生九键顶栏拼音行显隐/高度、右侧展开控件与提示标签显隐，再先把顶栏与候选行容器排到真实宽度，确保后续释义列宽与词块排版直接拿到最终视口宽度。
      topRowHeightChanged = updateNineKeyStripSpellingBar()
      expandVisibilityChanged = syncExpandControlVisibility()
      diagnosticLabel.text = showsGlidePreview ? nil : visibleDiagnostic
      diagnosticLabel.accessibilityLabel = showsGlidePreview ? nil : visibleDiagnostic.map { "提示：\($0)" }
      let hideDiagnostic = showsGlidePreview || visibleDiagnostic == nil
      if diagnosticLabel.isHidden != hideDiagnostic {
        diagnosticLabel.isHidden = hideDiagnostic
        diagnosticVisibilityChanged = true
      }
      if showsCandidates {
        if let container = compositionContainer {
          if container.bounds.width <= 0, let superview = container.superview, superview.bounds.width > 0 {
            superview.layoutIfNeeded()
          }
          if container.bounds.width > 0 {
            container.layoutIfNeeded()
          }
        }
        if let content = candidateContent, content.bounds.width > 0 {
          content.layoutIfNeeded()
        }
      }
    }
    // 邮箱后缀不分页：二十个全排在候选条上横向滚动，与 Android 一样。
    refreshDecorationWords()
    let page = showsGlidePreview
      ? previewWords
      : (!visibleEmailSuffixes.isEmpty
          ? visibleEmailSuffixes
          : (!nineKeyQuickSymbols.isEmpty ? nineKeyQuickSymbols : Array(visibleCandidates.prefix(candidatePageSize))))
    let activeQuickSymbolIndex = (!showsGlidePreview && visibleEmailSuffixes.isEmpty && !nineKeyQuickSymbols.isEmpty)
      ? (nineKeyQuickSymbols.indices.contains(nineKeyQuickSymbolIndex) ? nineKeyQuickSymbolIndex : 0)
      : nil
    let activeSpaceHighlightedIndex = (!showsGlidePreview && activeQuickSymbolIndex == nil)
      ? spaceHighlightedCandidateIndex.flatMap { page.indices.contains($0) ? $0 : nil }
      : nil
    let selectedOffset: Int? = page.isEmpty ? nil : (activeQuickSymbolIndex ?? activeSpaceHighlightedIndex ?? 0)
    if showsGlidePreview, candidateScrollView.contentOffset != .zero {
      candidateScrollView.setContentOffset(.zero, animated: false)
    }
    UIView.performWithoutAnimation {
      while candidateStrip.buttons.count < page.count {
        let index = candidateStrip.buttons.count
        candidateStrip.add(makeCandidateButton(index: index))
        candidateButtonInputs.append(nil)
      }
    }
    while candidateButtonInputs.count < candidateStrip.buttons.count { candidateButtonInputs.append(nil) }
    var missingPronunciations: [String] = []
    defer { if !showsGlidePreview, !missingPronunciations.isEmpty { requestCandidatePronunciations(missingPronunciations) } }
    var updatedAnyChip = false
    var visibilityChanged = false
    for (offset, chip) in candidateStrip.buttons.enumerated() {
      let hidden = offset >= page.count || (!showsGlidePreview && (expandedStripKeptOffsets.map { !$0.contains(offset) } ?? false))
      if chip.isHidden != hidden { visibilityChanged = true }
      UIView.performWithoutAnimation {
        candidateStrip.setHidden(hidden, at: offset)
      }
      guard offset < page.count else {
        candidateButtonInputs[offset] = nil
        continue
      }
      defer {
        UIView.performWithoutAnimation {
          CandidateStripSizing.apply(to: chip, word: page[offset], viewport: candidateScrollView,
                                     enabled: bilingualGlideEnabled && glideTypingArmed, hasAlternatives: page.count > 1,
                                     spacing: candidateStack.spacing)
        }
      }
      if showsGlidePreview {
        // 滑行实时预览直接复用正式候选栏词块样式与胶囊高亮；`source: -2` 用于区分预览态与抬手后的正式候选，确保交接后无障碍标签和注释完整更新。
        let inputs = CandidateButtonInputs(
          candidate: page[offset], hint: "", hintSpoken: nil, reading: nil, glosses: [], pronunciation: nil, markers: [],
          number: offset + 1, selected: offset == 0, converting: false, aiPlaceholder: false, source: -2, confidentCorrection: false,
          styleRevision: candidateButtonStyleRevision)
        if candidateButtonInputs[offset] != inputs {
          updateCandidateButton(chip, candidate: page[offset], hint: "", glosses: [], number: offset + 1, selected: offset == 0, converting: false, source: -1, skin: skin)
          chip.accessibilityLabel = "滑行预览候选 \(offset + 1)：\(page[offset])"
          candidateButtonInputs[offset] = inputs
          updatedAnyChip = true
        }
        continue
      }
      if !visibleEmailSuffixes.isEmpty {
        // 样式与英文建议的词块相同，只是读作邮箱后缀。
        let isSelectedEmail = (selectedOffset ?? 0) == offset
        let inputs = CandidateButtonInputs(
          candidate: page[offset], hint: "", hintSpoken: nil, reading: nil, glosses: [], pronunciation: nil, markers: [],
          number: offset + 1, selected: isSelectedEmail, converting: false, aiPlaceholder: false, source: -1, confidentCorrection: false,
          styleRevision: candidateButtonStyleRevision)
        if candidateButtonInputs[offset] != inputs {
          updateCandidateButton(chip, candidate: page[offset], hint: "", glosses: [], number: offset + 1, selected: isSelectedEmail, converting: false, source: -1, skin: skin)
          chip.accessibilityLabel = "邮箱后缀 \(offset + 1)：\(page[offset])"
          candidateButtonInputs[offset] = inputs
          updatedAnyChip = true
        }
        continue
      }
      // A Korean Hanja's 훈음 goes on the first line under it rather than after it, so it is not read as part of the candidate.
      let annotation = candidateAnnotation(at: offset)
      let hint = typesKorean ? "" : annotation.text
      let hintSpoken = readsChaizi ? annotation.accessibilityDescription : nil
      let reading = typesKorean ? annotation.text : nil
      let glosses = candidateGlosses(at: offset)
      let pronunciation = candidatePronunciationLine(at: offset, missing: &missingPronunciations)
      let markers = candidateMarkers(at: offset)
      let aiPlaceholder = visibleCandidateSources.indices.contains(offset)
        && (visibleCandidateSources[offset] == CandidateMarker.aiPendingSource
          || visibleCandidateSources[offset] == CandidateMarker.cloudPendingSource)
      let candidateSource = visibleCandidateSources.indices.contains(offset) ? visibleCandidateSources[offset] : -1
      let confidentCorrection = visibleCandidateConfidentCorrections.indices.contains(offset)
        && visibleCandidateConfidentCorrections[offset]
      let isSelectedChip = (selectedOffset ?? 0) == offset
      let inputs = CandidateButtonInputs(
        candidate: page[offset], hint: hint, hintSpoken: hintSpoken, reading: reading, glosses: glosses,
        pronunciation: pronunciation,
        markers: markers, number: offset + 1, selected: isSelectedChip, converting: japaneseConversionIndex == offset,
        aiPlaceholder: aiPlaceholder, source: candidateSource, confidentCorrection: confidentCorrection,
        styleRevision: candidateButtonStyleRevision)
      guard candidateButtonInputs[offset] != inputs else { continue }
      updateCandidateButton(
        chip, candidate: page[offset], hint: hint, hintSpoken: hintSpoken, reading: reading,
        glosses: glosses, pronunciation: pronunciation, markers: markers, number: offset + 1,
        selected: isSelectedChip,
        converting: japaneseConversionIndex == offset,
        aiPlaceholder: aiPlaceholder, source: candidateSource, confidentCorrection: confidentCorrection,
        skin: skin)
      candidateButtonInputs[offset] = inputs
      updatedAnyChip = true
    }
    let selectionChanged = activeCandidateSelectionIndex != selectedOffset
    activeCandidateSelectionIndex = selectedOffset
    let selectionNeedsVisibleMarker = !(candidatePalette?.usesKeyboardStyle ?? true) || candidateSelectionConfig.style.showsMarker
    if (showsCandidates && !page.isEmpty)
      || updatedAnyChip || visibilityChanged || selectionChanged || topRowHeightChanged
      || expandVisibilityChanged || diagnosticVisibilityChanged || stripBecameVisible
      || (selectedOffset != nil && selectionNeedsVisibleMarker && candidateSelectionPill.isHidden) {
      UIView.performWithoutAnimation {
        // 严格按「顶栏容器 -> 候选行栈 -> 滚动视口 -> 词块栈」自顶向下完成双拍几何收敛：
        // 第一拍由 scrollView 根据新显隐的按钮更新 contentLayoutGuide 与 candidateStack 总宽，
        // 第二拍让 candidateStack 在真实总宽下将所有词块容器与按钮一次性排到最终水平落点，
        // 杜绝首拍采样到 `x = 0` 挤缩旧坐标、次拍再产生自左向右伪平移。
        if let container = compositionContainer, container.bounds.width > 0 {
          container.layoutIfNeeded()
        }
        if let content = candidateContent, content.bounds.width > 0 {
          content.layoutIfNeeded()
        }
        if candidateScrollView.bounds.width > 0 {
          candidateScrollView.layoutIfNeeded()
        }
        candidateStack.layoutIfNeeded()
        if candidateScrollView.bounds.width > 0 {
          candidateScrollView.layoutIfNeeded()
        }
        candidateStack.layoutIfNeeded()
      }
    }
    if candidateScrollView.bounds.width > 0 {
      appliedCandidateColumnWidth = candidateColumnWidth()
    }
    let selectedConverting = !showsGlidePreview && visibleEmailSuffixes.isEmpty
      && selectedOffset.map { japaneseConversionIndex == $0 } ?? false
    activeCandidateSelectionConverting = selectedConverting
    let pillStyle = currentSelectionPillStyle(converting: selectedConverting, skin: skin)
    UIView.performWithoutAnimation {
      candidateSelectionPill.apply(pillStyle, traits: traitCollection)
    }
    let stripVisibleForTransition = showsCandidates && !candidateScrollView.isHidden
    let transitionSuppressed = !showsGlidePreview && (expandedStripKeptOffsets != nil || candidatePanel != nil)
    let deferPillFrameForMorph = candidateTransitionAnimator.shouldDeferPillFrameForActiveMorph(
      pill: candidateSelectionPill,
      style: candidateTransitionStyle,
      stripVisible: stripVisibleForTransition,
      suppressed: transitionSuppressed
    )
    let targetPillFrame = resolvedSelectionPillTargetFrame()
    if let targetPillFrame {
      UIView.performWithoutAnimation {
        candidateSelectionPill.isHidden = false
        if !deferPillFrameForMorph && candidateSelectionPill.frame != targetPillFrame {
          candidateSelectionPill.frame = targetPillFrame
          candidateSelectionPill.layoutIfNeeded()
        }
      }
    } else {
      candidateSelectionPill.isHidden = true
    }
    syncCandidateDividers(pillFrame: targetPillFrame)
    candidateTransitionAnimator.animateIfNeeded(
      words: page,
      buttons: candidateStrip.buttons,
      scrollView: candidateScrollView,
      style: candidateTransitionStyle,
      stripVisible: stripVisibleForTransition,
      suppressed: transitionSuppressed,
      isGlidePreview: showsGlidePreview,
      isLateRefresh: !showsGlidePreview && isLateRefresh,
      selectionPill: candidateSelectionPill,
      selectedIndex: selectedOffset,
      previousStripSnapshot: previousStripSnapshot,
      targetPillFrame: targetPillFrame
    )
    finalizeExpandControlAppearance()
    candidateScrollView.isScrollEnabled = !showsGlidePreview && expandedStripKeptOffsets == nil
    if candidateCanvasSkin != nil { updateCandidateCanvasMetrics() }
    if !showsGlidePreview { refreshGlossCard() }
  }

  /// 漢 shows while a Korean syllable composes, its list open or not, so a lone jamo is left to the Engine, which declines it, and the keyboard needs no jamo table. The tinted face says the list is open.
  private func updateHanjaButton() {
    let offersHanja = activeGlideLivePreview == nil && typesKorean && hasComposition
    let listOpen = koreanHanjaListOpen
    hanjaButton.isHidden = !offersHanja
    guard offersHanja, var configuration = hanjaButton.configuration else { return }
    let accent = candidatePalette?.accent ?? activeSkin.accent
    configuration.baseForegroundColor = accent
    configuration.background.backgroundColor = listOpen ? accent.withAlphaComponent(0.22) : .clear
    hanjaButton.configuration = configuration
    hanjaButton.accessibilityLabel = listOpen ? "关闭汉字列表" : "转换为汉字"
    hanjaButton.accessibilityTraits = listOpen ? [.button, .selected] : .button
  }

  /// The 漢 button: MSIME_CONVERT_HANJA lists the Hanja of the composing syllable, or closes the open list and keeps the syllable composing. A lone jamo has no Hanja and the Engine leaves it alone, so the strip says why nothing opened.
  private func convertKoreanSyllableToHanja() {
    guard typesKorean, hasComposition else { return }
    playInputClick()
    let snapshot = session.convertHanja()
    render(snapshot)
    if !snapshot.isHandled {
      showDiagnostic("单个字母没有对应的汉字")
      renderCandidateStrip()
    }
  }

  private func candidateMarkers(at index: Int) -> [CandidateMarker] {
    CandidateMarker.markers(
      source: visibleCandidateSources.indices.contains(index) ? visibleCandidateSources[index] : 0,
      fixedPosition: visibleCandidateFixedPositions.indices.contains(index) ? visibleCandidateFixedPositions[index] : 0)
  }

  private func candidateAnnotation(at index: Int) -> KeyboardCandidateAnnotation {
    let code = visibleCandidateCodes.indices.contains(index) ? visibleCandidateCodes[index] : ""
    let engine = visibleCandidateAnnotations.indices.contains(index) ? visibleCandidateAnnotations[index] : ""
    let corrected = visibleCandidateCorrected.indices.contains(index) && visibleCandidateCorrected[index]
    let (hint, description) = codeHint(code: code, engine: engine, typed: visiblePreedit,
                                     candidate: visibleCandidates[index], corrected: corrected)
    return hint.isEmpty ? .none : KeyboardCandidateAnnotation(text: hint, accessibilityDescription: description)
  }

  /// 候选词旁边的提示后缀：保留五笔剩余编码、五笔反查、韩语训音、拆字读音与显式辅助码（`(...)`）；
  /// 全拼/双拼的拼写纠错原始字母串（如 `adn`）在手机候选栏隐藏，避免与顶栏重复展示并挤占候选宽度。
  private func codeHint(code: String, engine: String, typed: String, candidate: String, corrected: Bool = false) -> (String, String) {
    let engine = BilingualCandidateCaptionPolicy.annotation(engine, candidate: candidate,
      enabled: bilingualGlideEnabled && inputScheme == .quanpin)
    let wubi = wubiCodeHint(code: code, typed: typed)
    if !wubi.isEmpty { return (wubi, "还需输入 \(wubi)") }
    // A Hanja carries its 훈음 (meaning and reading) as the Engine's annotation; its code is only the key letters, which is not drawn (msime_client.h).
    if typesKorean { return engine.isEmpty ? ("", "") : (engine, "训音 \(engine)") }
    // 拆字模式里 Engine 的注释是这个字的带调读音（焱 → yàn），找到不会读的字后正要看它，所以不论方案都画，九键进入本地模式后也一样；读音不带括号，原样显示。
    if readsChaizi { return engine.isEmpty ? ("", "") : (engine, "读音 \(engine)") }
    // 全拼、双拼以及五笔候选都可能在这里携带展示注释：前两者是辅助码或纠错提示，五笔是词条反查编码。
    guard !engine.isEmpty, !isInLocalMode,
          inputScheme == .quanpin || usesShuangpin || inputScheme == .wubi else { return ("", "") }
    let isBracketed = engine.hasPrefix("(") && engine.hasSuffix(")") && engine.count > 2
    let bare = isBracketed ? String(engine.dropFirst().dropLast()) : engine
    // 隐藏全拼/双拼拼写纠错带来的原始按键后缀（如 `adn`），保留带括号的辅助码（如 `(mY)`）与五笔反查码。
    if inputScheme == .quanpin || usesShuangpin {
      let normalizedTyped = typed.filter { $0.isLetter }.lowercased()
      let matchesTypedPrefix = !normalizedTyped.isEmpty && normalizedTyped.hasPrefix(bare.lowercased())
      if (corrected && (!isBracketed || matchesTypedPrefix)) || (!isBracketed && matchesTypedPrefix) {
        return ("", "")
      }
    }
    return (bare, "编码提示 \(bare)")
  }

  /// 候选条第 `index` 个候选下面的音标行：不显示音标时为 nil；显示时音标还没到或这个词查不到就是空串，那一行照样留着，词块高度不变。
  private func candidatePronunciationLine(at index: Int, missing: inout [String]) -> String? {
    guard pronunciationLineShown else { return nil }
    guard visibleCandidates.indices.contains(index) else { return "" }
    let word = visibleCandidates[index]
    // 英文建议这类不是会话视图的候选没有来源，也没有释义，只按词本身查。
    let hasSource = visibleCandidateSources.indices.contains(index)
    let source = hasSource ? visibleCandidateSources[index] : -1
    guard !CandidateTranslationStore.sourceGetsNoGloss(source) else { return "" }
    let reading = hasSource ? readingGloss(
      word: word, offline: visibleCandidateGlosses.indices.contains(index) ? visibleCandidateGlosses[index] : "",
      source: source, translated: drawsCandidateTranslation(at: index)) : nil
    return cachedPronunciation(pronunciationLookupText(word: word, readingGloss: reading), missing: &missing)
  }

  /// The gloss and translation lines under a strip candidate. A Korean Hanja's 훈음 is not one of them: it is drawn above them by the strip and never offered for insertion.
  private func candidateGlosses(at index: Int) -> [String] {
    guard CandidateGlossPreference.enabled, visibleCandidates.indices.contains(index),
          CandidateTranslationStore.allowsGloss(sources: visibleCandidateSources, at: index) else { return [] }
    let word = visibleCandidates[index]
    var languages = [CandidateTranslationPreference.primary]
    if let secondary = CandidateTranslationPreference.secondary { languages.append(secondary) }
    let translated = drawsCandidateTranslation(at: index)
    // 「仅当前高亮」时其他候选没有候选词翻译，那一行照旧留着（占位或离线释义），候选条高度和词块排版不变。
    return languages
      .filter {
        Self.canFillGloss($0, fullAccess: hasFullAccess, onlineRoute: translationRoute != .none,
                          offline: offlineGlossLanguages)
      }
      .map {
        gloss(word: word, language: $0,
              offline: visibleCandidateGlosses.indices.contains(index) ? visibleCandidateGlosses[index] : "",
              translated: translated)
          ?? Self.pendingGlossPlaceholder
      }
  }

  /// 候选条第 `index` 个候选画不画宿主缓存里的候选词翻译：「仅当前高亮」生效时只有视图里高亮的那一个画。英文离线释义来自视图的 `translation`，范围已由会话按同一规则给好。
  private func drawsCandidateTranslation(at index: Int) -> Bool {
    CandidateTranslationPreference.drawsTranslation(
      at: index, highlighted: visibleCandidateHighlighted, scoped: CandidateTranslationPreference.scopedToHighlight)
  }

  static let pendingGlossPlaceholder = " "

  /// 展开面板和它的长按菜单里一个候选的释义行。`highlighted` 是这个候选是不是会话当前高亮的那一个：「仅当前高亮」生效时只有它带候选词翻译。
  private func glosses(word: String, offline: String, source: Int, highlighted: Bool) -> [String] {
    guard !CandidateTranslationStore.sourceGetsNoGloss(source) else { return [] }
    let translated = !CandidateTranslationPreference.scopedToHighlight || highlighted
    var lines: [String] = []
    if let value = gloss(word: word, language: CandidateTranslationPreference.primary, offline: offline,
                         translated: translated) { lines.append(value) }
    if let secondary = CandidateTranslationPreference.secondary,
       let value = gloss(word: word, language: secondary, offline: "", translated: translated) { lines.append(value) }
    return lines
  }

  private func gloss(word: String, language: CandidateTranslationLanguage, at index: Int) -> String? {
    guard CandidateTranslationStore.allowsGloss(sources: visibleCandidateSources, at: index) else { return nil }
    return gloss(word: word, language: language,
                 offline: visibleCandidateGlosses.indices.contains(index) ? visibleCandidateGlosses[index] : "",
                 translated: drawsCandidateTranslation(at: index))
  }

  /// `translated` 为假时不取宿主缓存里的候选词翻译（在线、账号、AI 翻译），只画离线释义：「仅当前高亮」时不是高亮的候选就是这样。
  private func gloss(word: String, language: CandidateTranslationLanguage, offline: String, translated: Bool) -> String? {
    glossEntry(word: word, language: language, offline: offline, translated: translated)?.text
  }

  /// 同 `gloss`，另外说明这条是不是离线释义：释义卡片据此写来源。
  private func glossEntry(word: String, language: CandidateTranslationLanguage, offline: String,
                          translated: Bool) -> (text: String, offline: Bool)? {
    func visible(_ value: String?) -> String? {
      BilingualCandidateCaptionPolicy.gloss(value, candidate: word, target: language.code,
        enabled: bilingualGlideEnabled && inputScheme == .quanpin)
    }
    if !CandidateTranslationPreference.needsNetwork(language), glossesCandidates,
       !offline.isEmpty, offline != word, let offline = visible(offline) { return (offline, true) }
    let target = visible(!glossesCandidates ? nil : candidateTargetGlosses[language.code]?[word])
    let online = translated && CandidateTranslationPreference.onlineEnabled
      ? visible(translations.gloss(word: word, code: language.code)) : nil
    guard let chosen = Self.preferredGloss(offline: target, online: online, route: translationRoute) else { return nil }
    return (chosen, chosen == target)
  }

  /// A non-English gloss, as on macOS: a service of the user's own outranks the offline dictionary, which outranks the 水杉 account.
  static func preferredGloss(offline: String?, online: String?, route: TranslationRoute) -> String? {
    switch route {
    case .account, .none: return offline ?? online
    case .niutrans, .tencent, .custom, .ai: return online ?? offline
    }
  }

  private func candidatePanelAnnotation(code: String, gloss: String, word: String, engine: String,
                                        source: Int, highlighted: Bool, typed: String,
                                        missingPronunciations: inout [String]) -> KeyboardCandidateAnnotation {
    let (hint, hintDescription) = codeHint(code: code, engine: engine, typed: typed, candidate: word)
    let lines = glosses(word: word, offline: gloss, source: source, highlighted: highlighted)
    // 展开网格的格子按内容定高，音标到了才多一行，不预留。
    var pronunciation = ""
    if pronunciationLineShown, !CandidateTranslationStore.sourceGetsNoGloss(source) {
      let translated = !CandidateTranslationPreference.scopedToHighlight || highlighted
      let reading = readingGloss(word: word, offline: gloss, source: source, translated: translated)
      pronunciation = cachedPronunciation(pronunciationLookupText(word: word, readingGloss: reading),
                                          missing: &missingPronunciations)
    }
    let text = ([hint] + lines + [pronunciation]).filter { !$0.isEmpty }.joined(separator: "\n")
    guard !text.isEmpty else { return .none }
    let description = ([hintDescription, lines.isEmpty ? "" : "英文释义：\(lines.joined(separator: "，"))",
                        pronunciation.isEmpty ? "" : CandidatePronunciationModel.accessibilityLabel(pronunciation)])
      .filter { !$0.isEmpty }.joined(separator: "，")
    return KeyboardCandidateAnnotation(text: text, accessibilityDescription: description)
  }

  private func synchronizeTranslationRoute() -> Bool {
    var route = TranslationProviderPreference.route(in: session.sharedPreferences)
    if case let .ai(provider, endpoint, model, _) = route,
       let token = KeyboardAIService.translationToken(endpoint: endpoint) {
      route = .ai(provider: provider, endpoint: endpoint, model: model, token: token)
    }
    translationRouteGeneration &+= 1
    let generation = translationRouteGeneration
    if route == .account {
      // Forget the previous login before the asynchronous keychain read. The keyboard may
      // render between this call and its completion, so no old account gloss may survive here.
      translationAccountScope = nil
      let changed = applyTranslationRoute(route, scope: "account|pending=\(generation)")
      synchronizeAccountTranslationIdentity(generation: generation)
      return changed
    }

    translationAccountIdentityTask?.cancel()
    translationAccountIdentityTask = nil
    translationAccountScope = nil
    return applyTranslationRoute(route, scope: route.cacheScope)
  }

  private func applyTranslationRoute(_ route: TranslationRoute, scope: String) -> Bool {
    guard route != translationRoute || scope != translations.scope else { return false }
    translationRoute = route
    translations.use(route == .account ? BackendCandidateTranslationService() : ProviderCandidateTranslationService(route: route),
                     scope: scope)
    DiagnosticLog.shared.write("translation_route provider=\(route.provider?.rawValue ?? "none")")
    // Rows reserved for network-only languages follow whether any service is chosen.
    applyCandidateGlossLayout()
    return true
  }

  private func synchronizeAccountTranslationIdentity(generation: Int) {
    translationAccountIdentityTask?.cancel()
    translationAccountIdentityTask = Task { [weak self] in
      let identity = try? await BackendAccountSession.shared.login()
      guard !Task.isCancelled, let self,
            self.translationRouteGeneration == generation,
            self.translationRoute == .account else { return }
      let scope = identity.map { TranslationRoute.accountCacheScope(sessionID: $0.sessionID) }
        ?? "account|anonymous"
      self.translationAccountScope = scope
      guard self.applyTranslationRoute(.account, scope: scope) else { return }
      // A scope change clears the old cache. Refresh the visible strip immediately so an old
      // account gloss cannot remain painted while the new request is in flight.
      self.renderCandidateStrip()
      self.requestCandidateTranslations()
    }
  }

  private func requestCandidateTranslations() {
    translations.cancel()
  }

  private func wubiCodeHint(code: String, typed: String) -> String {
    guard inputScheme == .wubi, !isInLocalMode,
          WubiCodeHintPreference.isEnabled(in: session.sharedPreferences) else { return "" }
    // 五笔 14 键的读音只是首选编码的前几位；其余候选的编码前几位逐位落在已按的键上时，按它自己打过的那几位提示剩下的编码，与 26 键一样每个候选都有提示。
    let typed = typesWubiGrid ? FourteenKeyLayout.typedPrefix(of: code, keys: visibleWubiGridKeys) ?? typed : typed
    return WubiCodeHintPreference.hint(
      code: code, typed: typed,
      answeredByPinyinFallback: visibleCandidatesAnsweredByPinyinFallback)
  }

  private func refreshCandidatePanelAnnotations() {
    guard let panel = candidatePanel, let currentFull = candidatePanelFullSnapshot ?? candidatePanelSnapshot else { return }
    guard let value = try? session.allCandidates(),
          let fullSnapshot = try? CandidatePanelSnapshot.decode(value) else {
      closeKeyboardPicker()
      return
    }
    let keptOffsets = nineKeyPanelUsesTopBarSpellings ? [] : (expandedStripKeptOffsets ?? visibleStripOffsetsForExpandedPanel())
    let snapshot = filteredPanelSnapshot(from: fullSnapshot, keptOffsets: keptOffsets)
    guard fullSnapshot.generation == currentFull.generation else {
      // AI 回答到达时也会换一代，但最多只有 AI 行变了（第一条插在第一页最后一格，多出来的接在末尾；回答的词都已在列表里时一行都没变）：面板留着、原地换上新的一代，不跳回开头。原来这里一换代就收起普通的候选网格，用户刚展开完整列表，AI 的结果一到它就没了（#6888）。
      if hasComposition, fullSnapshot.onlyTheAISeatChanged(since: currentFull) {
        candidatePanelFullSnapshot = fullSnapshot
        candidatePanelSnapshot = snapshot
        panel.reload(candidates: candidatePanelTexts(snapshot), annotations: candidatePanelAnnotations(snapshot),
                     markers: candidatePanelMarkers(snapshot), aiPlaceholders: candidatePanelAIPlaceholders(snapshot),
                     confidentCorrections: candidatePanelConfidentCorrections(snapshot),
                     selectedIndex: selectedPanelIndex(in: snapshot), keepingScrollPosition: true)
        updateNineKeyPanelColumns()
        refreshGlossCard(panelSnapshot: snapshot)
        return
      }
      // 九键面板里选拼音、退格和筛选都会换一代候选，面板留着、按新的一代重建，组字结束才收起。面板里刚选了候选时普通网格也一样（`selectPanelCandidate`）；其他换代照旧收起普通网格。
      guard nineKeyPanelColumns != nil || candidatePanelFollowsSelection, hasComposition else {
        closeKeyboardPicker()
        return
      }
      candidatePanelFullSnapshot = fullSnapshot
      candidatePanelSnapshot = snapshot
      panel.reload(candidates: candidatePanelTexts(snapshot), annotations: candidatePanelAnnotations(snapshot),
                   markers: candidatePanelMarkers(snapshot), aiPlaceholders: candidatePanelAIPlaceholders(snapshot),
                   confidentCorrections: candidatePanelConfidentCorrections(snapshot),
                   selectedIndex: selectedPanelIndex(in: snapshot))
      updateNineKeyPanelColumns()
      return
    }
    candidatePanelFullSnapshot = fullSnapshot
    candidatePanelSnapshot = snapshot
    panel.updateAnnotations(candidatePanelAnnotations(snapshot))
    updateNineKeyPanelColumns()
    refreshGlossCard(panelSnapshot: snapshot)
  }

  /// Candidate gloss lookup is session-free disk work. Copy the complete candidate generation on
  /// the keyboard thread, then resolve it off-thread and apply only if the same composition is
  /// still visible. A failed or missing dictionary is intentionally silent.
  private func scheduleCandidateGlosses() {
    let hadVisibleGlosses = visibleCandidateGlosses.contains(where: { !$0.isEmpty }) || !candidateTargetGlosses.isEmpty
    if candidateGlossRequestedGeneration != nil || hadVisibleGlosses {
      candidateGlossEpoch &+= 1
      candidateGlossRequestedGeneration = nil
      visibleCandidateGlosses = []
      candidateTargetGlosses = [:]
      if hadVisibleGlosses { renderCandidateStrip() }
    }
    refreshCandidatePanelAnnotations()
    candidateGlossTimer?.invalidate()
    candidateGlossTimer = nil
  }

  /// `allCandidates` is the whole list the candidate grid just read, so opening the grid does not read it a second time.
  private func requestCandidateGlosses(allCandidates prefetched: [String: Any]? = nil) {
    guard CandidateGlossPreference.enabled, glossesCandidates,
          !isInLocalMode, !visibleCandidates.isEmpty,
          let resources = session.candidateGlossResources(), !resources.isEmpty else { return }
    do {
      let generation: UInt64
      let candidates: [[String: Any]]
      let fullList: Bool
      // While the grid is closed only the strip's page is on screen, so only that page is asked for, straight from the rendered view. Reading the whole list costs in proportion to it: `yi` answers with hundreds, and that one call measured 3.5ms on the main thread - more than the whole rest of a keystroke - before the lookup, two more encodes of every row and the full view `applyTranslations` returns. The grid asks for the whole list when it opens (`showCandidatePanel`) and on every pause while it is open. A strip that is not the session's view (no sources, e.g. English suggestions or nine-key symbols) still reads the whole list as before.
      if prefetched == nil, candidatePanel == nil, let visible = visibleInputGeneration,
         visibleCandidateSources.count == visibleCandidates.count, visibleCandidateSources.allSatisfy({ $0 >= 0 }) {
        if candidateGlossRequestedGeneration == visible { return }
        generation = visible
        candidates = zip(visibleCandidates, visibleCandidateSources).map { text, source -> [String: Any] in
          ["text": text, "source": NSNumber(value: source)]
        }
        fullList = false
      } else {
        let allCandidates = try prefetched ?? session.allCandidates()
        guard let value = allCandidates["generation"] as? NSNumber else { return }
        guard let listGeneration = CandidateGlossModel.integerValue(value, maximum: UInt64.max) else { return }
        if candidateGlossRequestedGeneration == listGeneration && candidateGlossRequestedFullList { return }
        guard let rows = allCandidates["candidates"] as? [[String: Any]] else { return }
        generation = listGeneration
        candidates = rows
        fullList = true
      }
      let request = try CandidateGlossModel.request(generation: generation, candidates: candidates)
      candidateGlossRequestedGeneration = generation
      candidateGlossRequestedFullList = fullList
      let targetEpoch = candidateGlossEpoch
      let targetResources = resources
      let queue = candidateGlossQueue
      let applyOnMain: (UInt64, Data) -> Void = { [weak self] responseGeneration, translations in
        guard translations != Data("[]".utf8) else { return }
        DispatchQueue.main.async { [weak self] in
          guard let self, self.candidateGlossEpoch == targetEpoch,
                CandidateGlossPreference.enabled,
                self.candidateGlossRequestedGeneration == responseGeneration else { return }
          do {
            let applied = try self.session.applyTranslations(
              generation: responseGeneration, translations: translations)
            guard applied["applied"] as? Bool == true else { return }
            let snapshot = try self.session.snapshot(from: applied)
            self.render(snapshot)
          } catch {
            // Optional display metadata must never interrupt input.
          }
        }
      }
      queue.async {
        do {
          let response = try MetasequoiaInputSessionBridge.candidateGlosses(
            request: request, resources: targetResources)
          let decoded = try CandidateGlossModel.decode(response)
          guard decoded.generation == generation else { return }
          applyOnMain(decoded.generation, decoded.translations)
        } catch {
          // Optional display metadata must never interrupt input.
        }
      }
      requestCandidateTargetGlosses(generation: generation, candidates: candidates, resources: resources)
    } catch {
      // Optional display metadata must never interrupt input.
    }
  }

  /// The non-English targets with an installed offline dictionary, each asked on the same queue as English. These do not go through `applyTranslations`: the session keeps one gloss per candidate, and that one is English.
  private func requestCandidateTargetGlosses(generation: UInt64, candidates: [[String: Any]], resources: String) {
    var languages = [CandidateTranslationPreference.primary]
    if let secondary = CandidateTranslationPreference.secondary { languages.append(secondary) }
    let installed = offlineGlossLanguages
    let targetEpoch = candidateGlossEpoch
    for code in languages.map(\.code) where installed.contains(code) {
      guard let request = try? CandidateGlossModel.request(generation: generation, candidates: candidates,
                                                          targetLanguage: code) else { continue }
      candidateGlossQueue.async { [weak self] in
        guard let response = try? MetasequoiaInputSessionBridge.candidateGlosses(request: request, resources: resources),
              let decoded = try? CandidateGlossModel.decode(response), decoded.generation == generation,
              let entries = try? JSONSerialization.jsonObject(with: decoded.translations) as? [[String: Any]]
        else { return }
        // 每条还带着 `gloss: true`（交给会话时用），这里只取文字和释义。
        var glosses: [String: String] = [:]
        for entry in entries {
          if let text = entry["text"] as? String, let translation = entry["translation"] as? String {
            glosses[text] = translation
          }
        }
        DispatchQueue.main.async { [weak self] in
          guard let self, self.candidateGlossEpoch == targetEpoch, CandidateGlossPreference.enabled,
                self.candidateGlossRequestedGeneration == generation else { return }
          self.candidateTargetGlosses[code] = glosses
          self.renderCandidateStrip()
          self.refreshCandidatePanelAnnotations()
        }
      }
    }
  }

  /// 展开候选面板头部的品牌图标：与工具栏左上角一致使用 SF Symbol `command`。
  static func brandMark(side: CGFloat) -> UIImage {
    let config = UIImage.SymbolConfiguration(pointSize: side * 0.9, weight: .medium)
    if let symbol = UIImage(systemName: KeyboardBrandMarkButton.symbolName, withConfiguration: config)?
      .withTintColor(KeyboardTheme.current.secondary, renderingMode: .alwaysOriginal) {
      return symbol
    }
    return UIGraphicsImageRenderer(size: CGSize(width: side, height: side)).image { _ in
      MSIMELogo.draw(in: CGRect(x: 0, y: 0, width: side, height: side))
    }.withRenderingMode(.alwaysOriginal)
  }

  // A touch keyboard has no number row to answer with, so the ordinal is spoken rather than drawn;
  // the index is the engine position the chip selects. The expand panel already showed bare text.
  /// 候选词块的内边距：两侧各 11，与设计稿的词块一致。
  static let candidateChipInsets = NSDirectionalEdgeInsets(top: 4, leading: 11, bottom: 4, trailing: 11)
  /// iOS 26/27 紧凑单行顶栏下的候选词块内边距：保持整格从 `y = 0` 可点，同时文字光学上移 2pt，与工具栏图标对齐。
  static let compactCandidateChipInsets = NSDirectionalEdgeInsets(top: 2, leading: 11, bottom: 6, trailing: 11)
  /// 词块的最小尺寸，让单字候选也足够好点。
  static let candidateChipMinimumSize = CGSize(width: 30, height: 34)
  static let candidateChipRadius: CGFloat = 9
  /// 默认候选字号下的候选文字，由 `candidate_font_size` 缩放。
  static let candidateChipFontSize: CGFloat = 18
  /// 候选下面的释义行和翻译行。
  static let candidateGlossFontSize: CGFloat = 10

  /// 候选字体：iOS 统一使用系统字体，仅按同步字号比例缩放，不跟随动态字体。
  static func candidateChipFont(scale: CGFloat, families: [String], weight: UIFont.Weight = .regular) -> UIFont {
    _ = families
    let size = (candidateChipFontSize * scale).rounded()
    return .systemFont(ofSize: size, weight: weight)
  }

  private func makeCandidateButton(index: Int) -> KeyboardKeyButton {
    var configuration = UIButton.Configuration.plain()
    configuration.titleLineBreakMode = .byTruncatingTail
    configuration.baseForegroundColor = activeSkin.keyForeground
    configuration.contentInsets = Self.candidateChipInsets
    // 只有首个词块（空格会上屏的那个）带底色（`updateCandidateButton`）；其余直接放在键盘背景上。
    configuration.background.backgroundColor = .clear
    configuration.background.strokeWidth = 0
    configuration.background.cornerRadius = Self.candidateChipRadius

    let button = KeyboardKeyButton(
      configuration: configuration,
      primaryAction: UIAction { [weak self] _ in
        guard let self else { return }
        self.playInputClick()
        self.selectCandidate(at: index)
      })
    // 词块按住时立即变淡，松手立即恢复。
    button.animatesPressFeedback = false
    button.pressFeedback = .opacity(0.6)
    button.setContentCompressionResistancePriority(.required, for: .horizontal)
    let minimumWidth = button.widthAnchor.constraint(greaterThanOrEqualToConstant: Self.candidateChipMinimumSize.width)
    // 保留可让步的触控下限；隐藏时由 CandidateStripRow 断开右边界，栈只把容器设为零宽。
    minimumWidth.priority = .init(999)
    // 高度下限随「候选栏大小」缩放（#10137）：它和候选内容贴住面板底边的约束同为 999，下限不缩放时，矮于 34pt 的候选栏里两者冲突，Auto Layout 可能撑高候选内容、压到按键上。宽度是触控下限，不缩放。
    let minimumHeight = button.heightAnchor.constraint(
      greaterThanOrEqualToConstant: effectiveCandidateChipMinimumHeight)
    minimumHeight.priority = .init(999)
    candidateChipHeightConstraints.append(minimumHeight)
    NSLayoutConstraint.activate([minimumWidth, minimumHeight])
    button.accessibilityIdentifier = "candidate-\(index + 1)"
    // 长按打开释义卡片（#10915）；原来长按菜单里的操作收进卡片的「更多操作」。
    let hold = UILongPressGestureRecognizer(target: self, action: #selector(handleCandidateHold(_:)))
    hold.minimumPressDuration = 0.5
    button.addGestureRecognizer(hold)
    button.accessibilityCustomActions = [
      UIAccessibilityCustomAction(name: "查看释义") { [weak self] _ in
        self?.showGlossCard(at: index) ?? false
      },
    ]
    // Key feedback without a key surface: a candidate is text, not a key.
    button.addTarget(self, action: #selector(prepareKeyFeedback), for: .touchDown)
    return button
  }

  @objc private func handleCandidateHold(_ hold: UILongPressGestureRecognizer) {
    guard activeGlideLivePreview == nil else { return }
    guard hold.state == .began, let chip = hold.view,
          let index = candidateStrip.buttons.firstIndex(where: { $0 === chip }) else { return }
    showGlossCard(at: index)
  }

  private func selectCandidate(at index: Int) {
    guard activeGlideLivePreview == nil else { return }
    guard visibleCandidates.indices.contains(index) else { return }
    spaceHighlightedCandidateIndex = nil
    if visibleEmailSuffixes.indices.contains(index) {
      useEmailSuffix(at: index)
      return
    }
    if nineKeyQuickSymbols.indices.contains(index) {
      commitNineKeyQuickSymbol(at: index, playClick: false)
      return
    }
    if inputScheme == .handwriting, !handwritingResults.isEmpty {
      if handwritingView?.use(at: index) == true { handwritingResults = [] }
      return
    }
    if let target = reconversionTarget {
      let replacement = visibleCandidates[index]
      let doc = KeyboardHostContext.documentIdentifier(for: textDocumentProxy)
      reconversionTarget = nil
      reconversionGeneration &+= 1
      if doc == target.document, textDocumentProxy.selectedText == target.original {
        insertDirectText(replacement)
      }
      updateCandidateStrip(preedit: "", candidates: [])
      return
    }
    if !isChineseMode {
      if useEnglishGlideCandidate(at: index) { return }
      useEnglishSuggestion(at: index)
      return
    }
    if let lexiconText = visibleLexiconOverrides[index] {
      render(session.cancel())
      insertDirectText(lexiconText)
      return
    }
    guard visibleCandidateEngineIndices.indices.contains(index) else { return }
    if let strokeId = activeNineKeyTraceStrokeId {
      activeNineKeyTraceStrokeId = nil
      NineKeyGlideTraceRecorder.shared.recordOutcome(
        strokeId: strokeId, action: "selected", index: index, word: visibleCandidates[index])
    }
    applyPanelAwareSelection {
      if visibleCandidateIdentities.indices.contains(index), let identity = visibleCandidateIdentities[index] {
        return session.selectCandidate(generation: identity.generation, globalIndex: identity.index)
      }
      return session.selectCandidate(at: UInt(visibleCandidateEngineIndices[index]))
    }
    session.refreshGlideCalibrationOffsetsAsync(landscape: isLandscape)
  }

  private func candidateColumnWidth() -> CGFloat {
    KeyboardKeyButton.glossColumnWidth(
      visible: candidateScrollView.bounds.width, spacing: candidateStack.spacing,
      insets: Self.candidateChipInsets)
  }

  /// 复用构造释义行时已经算好的内容宽度，避免再次转换富文本并测量首行。
  ///
  /// 皮肤的 `item_min_width` 不用在这里：它是桌面候选窗的格宽（`base = "microsoft"` 出厂 3.5em），套到手机和 iPad 的候选条上，候选字号 24 时每个词块至少 84pt，「的」「㎥」这样一个字宽的候选也撑成一大格，一屏只剩三个多候选。词块只按内容取宽，下限是 `candidateChipMinimumSize` 的触控宽度，与 Android、鸿蒙的触屏候选条一致。
  private func pinCandidateWidth(of button: KeyboardKeyButton, contentWidth: CGFloat?) {
    let existing = button.constraints.first { $0.identifier == "candidateChipWidth" }
    guard let contentWidth else {
      if existing?.isActive == true { existing?.isActive = false }
      return
    }
    let insets = button.configuration?.contentInsets ?? .zero
    let width = ceil(contentWidth + insets.leading + insets.trailing)
    if let existing {
      guard !existing.isActive || abs(existing.constant - width) > 0.5 else { return }
      existing.constant = width
      existing.isActive = true
    } else {
      let constraint = button.widthAnchor.constraint(equalToConstant: width)
      constraint.identifier = "candidateChipWidth"
      constraint.priority = .init(999)
      constraint.isActive = true
    }
  }

  /// 计算独立选中框（`candidateSelectionPill`）的填充、圆角、描边与桌面主题竖条配置。
  private func currentSelectionPillStyle(converting: Bool, skin: KeyboardTheme) -> CandidateSelectionPillView.Style {
    if let palette = candidatePalette, !palette.usesKeyboardStyle {
      return CandidateSelectionPillView.Style(
        backgroundColor: converting ? palette.selected.withAlphaComponent(0.35)
          : (candidateCanvasSkin?.panelLoaded != true ? palette.hover : palette.selected),
        cornerRadius: candidatePalette?.layout?.itemRadius ?? candidateCanvasSkin?.itemCornerRadius ?? 9,
        borderWidth: palette.layout?.borderWidth ?? 1,
        borderColor: palette.border,
        barColor: palette.showSelectedBar ? (palette.selectedBar ?? palette.accent) : nil,
        barLayout: palette.layout,
        barFontSize: Self.candidateChipFontSize * candidateFontScale
      )
    }
    return CandidateSelectionRenderer.pillStyle(
      config: candidateSelectionConfig,
      converting: converting,
      skin: skin,
      fontSize: Self.candidateChipFontSize * candidateFontScale
    )
  }

  /// 计算选中词块对应的标识矩形；键盘配色模式下委托 `CandidateSelectionRenderer` 按首位候选标识参数计算，桌面主题模式沿用按钮外框。
  private func selectionPillFrame(for button: KeyboardKeyButton, rawFrame: CGRect, converting: Bool) -> CGRect? {
    guard (candidatePalette?.usesKeyboardStyle ?? true) else {
      return rawFrame
    }
    let visibleBarHeight = candidateScrollView.bounds.height > 1 ? candidateScrollView.bounds.height : rawFrame.height
    // 无释义单行候选条下（无论上方是否展开拼音行），统一还原宿主顶部留白并对齐到 26 键基准栏高，
    // 保证九键与 26 键在默认尺寸下的选中胶囊高度与比例完全一致（默认约 29pt）。
    let barHeight: CGFloat
    if glossLineCount == 0 {
      let restored = measuredHostTopPadding > 0
        ? visibleBarHeight + measuredHostTopPadding
        : visibleBarHeight
      let unifiedBaseline = LokeyGridMetrics.forProfile(.maxPortrait).baseTopBarHeight * candidateBarScale
      let singleLineCeiling = max(
        Self.candidateRowHeight(candidateScale: candidateFontScale, barScale: candidateBarScale),
        unifiedBaseline
      )
      barHeight = min(max(restored, unifiedBaseline), singleLineCeiling)
    } else {
      barHeight = visibleBarHeight
    }
    let fallbackFont = Self.candidateChipFont(scale: candidateFontScale, families: candidateFontFamilies, weight: .semibold)
    return CandidateSelectionRenderer.pillFrame(
      config: candidateSelectionConfig,
      converting: converting,
      button: button,
      rawFrame: rawFrame,
      barHeight: barHeight,
      glossLineCount: glossLineCount,
      compactTopBar: usesCompactSingleLineTopBar,
      fallbackFont: fallbackFont
    )
  }

  /// 计算当前选中词块在 `candidateScrollView` 内对应的独立选中框目标矩形。
  private func resolvedSelectionPillTargetFrame() -> CGRect? {
    guard let selectedIndex = activeCandidateSelectionIndex,
          stripShowsCandidates,
          !candidateScrollView.isHidden,
          candidateStrip.buttons.indices.contains(selectedIndex) else {
      return nil
    }
    let selectedButton = candidateStrip.buttons[selectedIndex]
    guard !selectedButton.isHidden else { return nil }
    let rawFrame = selectedButton.convert(selectedButton.bounds, to: candidateScrollView)
    guard rawFrame.width > 0.5, rawFrame.height > 0.5 else { return nil }
    return selectionPillFrame(for: selectedButton, rawFrame: rawFrame, converting: activeCandidateSelectionConverting)
  }

  /// 将独立选中框几何同步到当前选中词块在 `candidateScrollView` 内的精确位置与尺寸。
  private func syncCandidateSelectionPillGeometry(allowWhileMorphing: Bool) {
    guard let targetFrame = resolvedSelectionPillTargetFrame() else {
      candidateSelectionPill.isHidden = true
      syncCandidateDividers(pillFrame: nil)
      return
    }
    if !allowWhileMorphing && candidateTransitionAnimator.isMorphingSelectionPill(candidateSelectionPill, toward: targetFrame) {
      return
    }
    UIView.performWithoutAnimation {
      candidateSelectionPill.isHidden = false
      if candidateSelectionPill.frame != targetFrame {
        candidateSelectionPill.frame = targetFrame
        candidateSelectionPill.layoutIfNeeded()
      }
    }
    syncCandidateDividers(pillFrame: targetFrame)
  }

  /// 将相邻候选词之间的隔断（无 / 竖线 / 圆点）同步到当前可见词块位置。
  private func syncCandidateDividers(pillFrame: CGRect?) {
    let usesKeyboardStyle = candidatePalette?.usesKeyboardStyle ?? true
    let dividerStyle: CandidateDividerStyle = (usesKeyboardStyle && stripShowsCandidates && !candidateScrollView.isHidden)
      ? candidateSelectionConfig.dividerStyle
      : .none
    let hidesAdjacent = candidateSelectionConfig.style == .capsule || candidateSelectionConfig.style == .outline
    let dividerColor = candidatePalette?.text ?? activeSkin.keyForeground
    let opticalOffset: CGFloat = (usesCompactSingleLineTopBar && glossLineCount == 0)
      ? LokeyLayoutMetrics.compactTopBarOpticalOffset
      : 0
    candidateStrip.syncDividers(
      in: candidateScrollView,
      style: dividerStyle,
      selectedIndex: activeCandidateSelectionIndex,
      pillFrame: pillFrame,
      hidesAdjacentToSelection: hidesAdjacent,
      color: dividerColor,
      opticalOffset: opticalOffset
    )
  }

  private func updateCandidateButton(
    _ button: KeyboardKeyButton, candidate: String, hint: String, hintSpoken: String? = nil, reading: String? = nil, glosses: [String],
    pronunciation: String? = nil,
    markers: [CandidateMarker] = [], number: Int, selected isPrimarySelected: Bool? = nil, converting: Bool, aiPlaceholder: Bool = false, source: Int = -1,
    confidentCorrection: Bool = false, skin: KeyboardTheme? = nil
  ) {
    let skin = skin ?? activeSkin
    let display = chineseOutput(candidate, source: source)
    guard var configuration = button.configuration else { return }
    let primarySelected = isPrimarySelected ?? (number == 1)
    let annotationColor = (primarySelected || converting ? candidatePalette?.selectedTranslation : nil) ?? candidatePalette?.secondary ?? skin.secondary
    if let palette = candidatePalette, !palette.usesKeyboardStyle {
      // 首选词块的选中底色、描边与左侧竖条交由下层独立浮层 `candidateSelectionPill` 承接，按钮本身保持透明，避免与形变/淡入动画耦合。
      configuration.background.customView = nil
      configuration.background.backgroundColor = primarySelected ? .clear
        : converting ? palette.selected.withAlphaComponent(0.35)
        : candidateCanvasSkin?.panelLoaded != true ? palette.surface : .clear
      configuration.background.cornerRadius = candidatePalette?.layout?.itemRadius ?? candidateCanvasSkin?.itemCornerRadius ?? 9
      configuration.background.strokeWidth = primarySelected ? 0 : (palette.layout?.borderWidth ?? 1)
      configuration.background.strokeColor = primarySelected ? nil : palette.border
      configuration.baseForegroundColor = palette.text
      button.layer.shadowOpacity = 0
    } else {
      // 首选选中底块/胶囊由下层独立 `candidateSelectionPill` 绘制；非首选词块仅在日语转换中带辅助高亮，其余直接落在键盘上。
      configuration.background.customView = nil
      configuration.background.backgroundColor = (!primarySelected && converting) ? skin.accent.withAlphaComponent(0.22) : .clear
      configuration.background.cornerRadius = CandidateSelectionConfiguration.defaultCornerRadius
      configuration.background.strokeWidth = 0
      configuration.background.strokeColor = nil
      button.layer.shadowOpacity = 0
    }
    let annotation = hint
    // A Korean Hanja's 훈음 leads the lines under it, ahead of any gloss; one with none keeps the line so the glosses stay aligned across chips.
    // 英文音标在释义下面单独一行（与 macOS、Android 相同）；还没到或查不到时留一个占位，行数不变。
    let lines = (reading.map { [$0.isEmpty ? Self.pendingGlossPlaceholder : $0] } ?? []) + glosses
      + (pronunciation.map { [$0.isEmpty ? Self.pendingGlossPlaceholder : $0] } ?? [])
    // 键盘自己的配色下，当前首选（空格会上屏的那个）就是选中项：用皮肤的 `candidateAccent`、600 字重，其余候选用按键文字色、400 字重（dc.html `mobCands`）。浅色跟随系统时 `candidateAccent` 是加深到 WCAG AA 的强调色，其余皮肤就是强调色。桌面调色板改用选中底色标出首选。
    let selected = (candidatePalette?.usesKeyboardStyle ?? true) && primarySelected
    let weight: UIFont.Weight = selected ? .semibold : .regular
    // A pinned word takes the accent colour, as it does in the Windows candidate window; chips are reused, so every other word is set back.
    let pinned = markers.contains(where: \.pinned)
    // 坐了首选的双拼纠错（`confident_correction`）同样用强调色画字；键盘自己的配色里首选本来就用 `candidateAccent` 画字，所以它的纠错注释（纠错前的拼写）和释义行也改用这个颜色，不画次要色，和没坐首选的纠错区分开。桌面调色板下首个词块画在选中底色上，调色板给了那里的颜色就照用（字用选中文字色，注释用选中翻译色、其次选中文字色），都没给才用强调色：微信外观的选中底色就是强调色，强调色的字会看不见。展开网格是同一条规则（`KeyboardCandidatePanelView.makeChip`）。
    // 当前首选词块用皮肤的 `candidateAccent`（浅色季节配色加深到 AA），其余位置的固定词仍用强调色。
    let accent = candidatePalette?.accent ?? (primarySelected ? skin.candidateAccent : skin.accent)
    let onSelectedFill = candidatePalette != nil && primarySelected
    let captionColor = confidentCorrection
      ? (onSelectedFill ? candidatePalette?.selectedTranslation ?? candidatePalette?.selectedText : nil) ?? accent : annotationColor
    configuration.baseForegroundColor = CandidateSelectionRenderer.foregroundColor(
      config: candidateSelectionConfig,
      skin: skin,
      palette: candidatePalette,
      primarySelected: primarySelected,
      pinned: pinned,
      confidentCorrection: confidentCorrection
    )
    // 在线占位行画成次要色，和真候选区分开（#6888）。
    if aiPlaceholder { configuration.baseForegroundColor = annotationColor }
    // The 훈음 is drawn whole, like an inline hint was, so the chip widens to it rather than cutting it to the gloss column; the glosses under it fit that width.
    var contentWidth: CGFloat?
    let candidateFont = Self.candidateChipFont(scale: candidateFontScale, families: candidateFontFamilies, weight: weight)
    if annotation.isEmpty && lines.isEmpty && markers.isEmpty {
      configuration.titleLineBreakMode = .byTruncatingTail
      configuration.attributedTitle = nil
      configuration.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { attributes in
        var attributes = attributes
        attributes.font = candidateFont
        return attributes
      }
      configuration.title = display
    } else {
      configuration.titleLineBreakMode = .byWordWrapping
      // The runs below carry their own fonts; a transformer would flatten the gloss lines to the candidate size.
      configuration.titleTextAttributesTransformer = nil
      let paragraph = NSMutableParagraphStyle()
      paragraph.alignment = .natural
      paragraph.lineBreakMode = .byTruncatingTail
      var title = AttributedString(display, attributes: AttributeContainer([
        .font: candidateFont,
        .paragraphStyle: paragraph,
      ]))
      title += Self.markerRun(markers, color: annotationColor, scale: candidateFontScale)
      if !annotation.isEmpty {
        title += AttributedString(" " + annotation, attributes: AttributeContainer([
          .font: CandidateFontPreference.font(.caption1, scale: candidateFontScale), .paragraphStyle: paragraph,
          .foregroundColor: captionColor,
        ]))
      }
      if !lines.isEmpty {
        let caption = UIFont.systemFont(ofSize: Self.candidateGlossFontSize)
        let readingWidth = reading.map { ceil(($0 as NSString).size(withAttributes: [.font: caption]).width) } ?? 0
        let glossWidth = lines.map { ceil(($0 as NSString).size(withAttributes: [.font: caption]).width) }.max() ?? 0
        let content = KeyboardKeyButton.chipContentWidth(
          titleLine: max(NSAttributedString(title).size().width, readingWidth), glossLine: glossWidth,
          glossLines: lines.count, column: candidateColumnWidth())
        contentWidth = content
        for gloss in lines {
          let fitted = KeyboardKeyButton.fittedGloss(gloss, font: caption, width: content)
          title += AttributedString("\n" + fitted.text, attributes: AttributeContainer([
            .font: fitted.font, .paragraphStyle: paragraph,
            .foregroundColor: captionColor,
          ]))
        }
      }
      configuration.attributedTitle = title
    }
    let defaultInsets = (usesCompactSingleLineTopBar && lines.isEmpty)
      ? Self.compactCandidateChipInsets
      : Self.candidateChipInsets
    configuration.contentInsets = candidatePalette?.layout?.chipInsets(fontSize: candidateFont.pointSize, fallback: defaultInsets) ?? defaultInsets
    // 被手指按过的词块，UIKit 之后再套用 configuration 会给标题挂 0.25s 的淡入淡出（`CATransition` fade），同一个位置上新旧两个词叠着渐变。候选按 #10330 立即呈现，换字放在不带动画的块里做完，外层 `renderCandidateStrip` 统一触发一次 `candidateStack.layoutIfNeeded()` 消除逐钮同步布局。
    UIView.performWithoutAnimation {
      button.configuration = configuration
      button.titleLineCount = 1 + lines.count
      pinCandidateWidth(of: button, contentWidth: contentWidth)
    }
    button.accessibilityTraits = (primarySelected && (!nineKeyQuickSymbols.isEmpty || spaceHighlightedCandidateIndex != nil))
      ? [.button, .selected]
      : [.button]
    // `hintSpoken` 是注释另有读法时的朗读文字，比如拆字的读音不是还要输入的键。
    button.accessibilityLabel = annotation.isEmpty
      ? "候选词 \(number)：\(display)"
      : "候选词 \(number)：\(display)，\(hintSpoken ?? "还需输入 \(annotation)")"
    // A Korean Hanja's 훈음 is its meaning and reading, not keys still to type.
    if let reading, !reading.isEmpty { button.accessibilityLabel? += "，训音 \(reading)" }
    for marker in markers { button.accessibilityLabel? += "，\(marker.spoken)" }
    let spoken = glosses.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
    if !spoken.isEmpty {
      button.accessibilityLabel? += "，释义 " + spoken.joined(separator: "，")
    }
    if let pronunciation, !pronunciation.isEmpty { button.accessibilityLabel? += "，\(CandidatePronunciationModel.accessibilityLabel(pronunciation))" }
    if confidentCorrection { button.accessibilityLabel? += KeyboardCandidateAnnotation.confidentCorrectionSpoken }
    // A Hanja's long press offers nothing (candidateMenuElements(at:)), so its glosses are read but not offered for insertion.
    button.accessibilityHint = spoken.isEmpty || reading != nil ? nil : "轻点输入，长按查看释义"
    if aiPlaceholder {
      button.accessibilityLabel = CandidateMarker.pendingSpoken(candidate, markers: markers)
      button.accessibilityHint = nil
    }
  }

  /// The markers as symbol attachments after the word, at the annotation's size and colour so they read as a suffix rather than as part of the candidate.
  static func markerRun(_ markers: [CandidateMarker], color: UIColor, scale: CGFloat) -> AttributedString {
    let font = CandidateFontPreference.font(.caption1, scale: scale)
    var run = AttributedString()
    for marker in markers where !marker.symbol.isEmpty {
      guard let image = UIImage(systemName: marker.symbol, withConfiguration: UIImage.SymbolConfiguration(font: font))?
        .withTintColor(color, renderingMode: .alwaysOriginal) else { continue }
      run += AttributedString(" ")
      run += AttributedString(NSAttributedString(attachment: NSTextAttachment(image: image)))
    }
    return run
  }

  // MARK: - 释义卡片（#10915）

  /// 长按候选条第 `index` 个候选：打开释义卡片。条件与原来的长按菜单相同：写中文的方案、不在本地模式、候选条上不是邮箱后缀；其余情况（英文建议、韩文汉字、日文）长按照旧什么也不做。
  @discardableResult
  private func showGlossCard(at index: Int) -> Bool {
    guard isChineseMode, inputScheme.writesChinese, !isInLocalMode, visibleEmailSuffixes.isEmpty,
          visibleCandidates.indices.contains(index), index < candidatePageSize else { return false }
    openGlossCard(CandidateGlossCardTarget(
      origin: .strip(index: index),
      word: visibleCandidates[index],
      source: visibleCandidateSources.indices.contains(index) ? visibleCandidateSources[index] : -1,
      offline: visibleCandidateGlosses.indices.contains(index) ? visibleCandidateGlosses[index] : "",
      onCurrentPage: true, composition: visiblePreedit))
    return true
  }

  /// 长按展开网格里的第 `index` 个候选，位置是网格这一代完整列表里的位置。
  private func showPanelGlossCard(at index: Int) {
    guard isChineseMode, inputScheme.writesChinese, !isInLocalMode,
          let snapshot = candidatePanelSnapshot, snapshot.entries.indices.contains(index) else { return }
    let entry = snapshot.entries[index]
    openGlossCard(CandidateGlossCardTarget(
      origin: .panel(generation: snapshot.generation, globalIndex: entry.index, highlighted: entry.highlighted,
                     fixedPosition: entry.fixedPosition),
      word: entry.text, source: entry.source, offline: entry.translation,
      onCurrentPage: session.isOnCurrentPage(generation: snapshot.generation, globalIndex: entry.index),
      composition: visiblePreedit))
  }

  /// 卡片从候选条打开时装进按键区，与其他键区面板一样；从展开网格打开时叠在网格上，关掉卡片回到网格。顶栏上盖一层透明按钮，点卡片外的候选栏就关掉卡片。
  private func openGlossCard(_ target: CandidateGlossCardTarget) {
    closeGlossCard()
    var panel: UIView?
    if case .panel = target.origin { panel = candidatePanel }
    if panel == nil, keyAreaPanel != nil { closeKeyboardPicker() }
    let card = CandidateGlossCardView(
      content: glossCardContent(target), skin: KeyboardTheme.current,
      onCommit: { [weak self] in self?.commitGlossCardTranslation() },
      onCopy: { [weak self] in self?.copyGlossCardTranslation() },
      onClose: { [weak self] in self?.closeGlossCard() })
    card.setMoreMenu(glossCardMenu(target))
    glossCard = card
    glossCardTarget = target
    glossCardDocument = KeyboardHostContext.documentIdentifier(for: textDocumentProxy)
    if let panel {
      card.translatesAutoresizingMaskIntoConstraints = false
      view.addSubview(card)
      NSLayoutConstraint.activate([
        card.topAnchor.constraint(equalTo: panel.topAnchor),
        card.bottomAnchor.constraint(equalTo: panel.bottomAnchor),
        card.leadingAnchor.constraint(equalTo: panel.leadingAnchor),
        card.trailingAnchor.constraint(equalTo: panel.trailingAnchor),
      ])
    } else {
      installPanel(card)
    }
    guard card.superview != nil, let topRow = compositionContainer else {
      closeGlossCard()
      return
    }
    let dismissArea = UIButton(type: .custom)
    dismissArea.accessibilityLabel = "关闭释义"
    dismissArea.accessibilityIdentifier = "glossCardDismissArea"
    dismissArea.addAction(UIAction { [weak self] _ in self?.closeGlossCard() }, for: .primaryActionTriggered)
    dismissArea.translatesAutoresizingMaskIntoConstraints = false
    view.addSubview(dismissArea)
    NSLayoutConstraint.activate([
      dismissArea.topAnchor.constraint(equalTo: topRow.topAnchor),
      dismissArea.bottomAnchor.constraint(equalTo: topRow.bottomAnchor),
      dismissArea.leadingAnchor.constraint(equalTo: topRow.leadingAnchor),
      dismissArea.trailingAnchor.constraint(equalTo: topRow.trailingAnchor),
    ])
    glossCardDismissArea = dismissArea
    requestGlossCardTranslation(target)
    UIAccessibility.post(notification: .layoutChanged, argument: card.initialAccessibilityElement)
  }

  /// 关掉卡片：从候选条打开的恢复按键，从网格打开的露出网格。为它发出的单个翻译请求一并取消。
  private func closeGlossCard() {
    guard let card = glossCard else { return }
    glossCard = nil
    glossCardTarget = nil
    translations.cancelSingle()
    card.removeFromSuperview()
    glossCardDismissArea?.removeFromSuperview()
    glossCardDismissArea = nil
    if keyAreaPanel === card {
      keyAreaPanel = nil
      setKeyRowsCovered(false)
      updateToolbarActiveState()
    }
    UIAccessibility.post(notification: .layoutChanged, argument: candidatePanel ?? candidateStrip.buttons.first)
  }

  /// 释义或译文到了，或者候选换了一代：换上新内容。组字变了（上屏、退格、换了输入框）才关卡片；同一个组字里换代（云候选、AI 候选晚到）按文字重新找到这个候选。`panelSnapshot` 是网格刚读到的完整列表。
  private func refreshGlossCard(panelSnapshot: CandidatePanelSnapshot? = nil) {
    guard let card = glossCard, var target = glossCardTarget else { return }
    guard visiblePreedit == target.composition else {
      closeGlossCard()
      return
    }
    switch target.origin {
    case let .strip(index):
      guard visibleEmailSuffixes.isEmpty, !visibleCandidates.isEmpty else {
        closeGlossCard()
        return
      }
      // 这一页上暂时找不到它时卡片留着，「更多操作」里只剩不经词库的那几项，等它回来。
      if let found = CandidateGlossCardTarget.relocate(
        word: target.word, previous: index, in: Array(visibleCandidates.prefix(candidatePageSize))) {
        target = CandidateGlossCardTarget(
          origin: .strip(index: found), word: target.word, source: target.source,
          offline: visibleCandidateGlosses.indices.contains(found) ? visibleCandidateGlosses[found] : "",
          onCurrentPage: target.onCurrentPage, composition: target.composition)
      }
    case let .panel(_, globalIndex, _, _):
      guard candidatePanel != nil else {
        closeGlossCard()
        return
      }
      // 网格原地换成新的一代时（AI 回答到了，`refreshCandidatePanelAnnotations`）按文字跟过去，原位置上还是它就留在原位。
      if let panelSnapshot {
        let texts = panelSnapshot.entries.map(\.text)
        let previous = panelSnapshot.entries.firstIndex { $0.index == globalIndex } ?? -1
        if let found = CandidateGlossCardTarget.relocate(word: target.word, previous: previous, in: texts) {
          let entry = panelSnapshot.entries[found]
          target = CandidateGlossCardTarget(
            origin: .panel(generation: panelSnapshot.generation, globalIndex: entry.index, highlighted: entry.highlighted,
                           fixedPosition: entry.fixedPosition),
            word: target.word, source: target.source, offline: entry.translation,
            onCurrentPage: target.onCurrentPage, composition: target.composition)
        }
      }
    }
    glossCardTarget = target
    card.update(content: glossCardContent(target), moreMenu: glossCardMenu(target))
  }

  /// 卡片上的内容：每个目标语言一段，用的是候选条下面画的同一条译文（离线释义和在线译文谁优先也一样），不受「仅当前高亮」限制：缓存里已经有的译文都拿出来。
  private func glossCardContent(_ target: CandidateGlossCardTarget) -> CandidateGlossCardContent {
    var languages = [CandidateTranslationPreference.primary]
    if let secondary = CandidateTranslationPreference.secondary { languages.append(secondary) }
    let allowed = CandidateGlossPreference.enabled && !CandidateTranslationStore.sourceGetsNoGloss(target.source)
    return CandidateGlossCardContent(
      candidate: chineseOutput(target.word, source: target.source),
      languages: languages.enumerated().map { position, language in
        (language.title, allowed ? glossEntry(word: target.word, language: language,
                                               offline: position == 0 ? target.offline : "", translated: true) : nil)
      },
      route: translationRoute,
      serviceAvailable: CandidateTranslationPreference.onlineEnabled && translationRoute != .none)
  }

  /// 还没有在线译文时，按候选条请求译文的同一套条件为这一个候选请求一次。只请求当前页上的候选：PRIVACY.md 写的是「当前页的中文候选词」。
  private func requestGlossCardTranslation(_ target: CandidateGlossCardTarget) {
    guard target.onCurrentPage, CandidateGlossPreference.enabled, CandidateTranslationPreference.onlineEnabled,
          translationRoute != .none, hasFullAccess, glossesCandidates, !isInLocalMode,
          translationRoute != .account || translationAccountScope != nil else { return }
    var codes = [CandidateTranslationPreference.primary.code]
    if let secondary = CandidateTranslationPreference.secondary { codes.append(secondary.code) }
    translations.requestSingle(word: target.word, source: target.source, codes: codes)
  }

  /// 原来长按菜单里的全部操作（以词定字、可上屏释义、优先显示、固定排位、删除词条、朗读、加入生词本），收进卡片的「更多操作」。
  private func glossCardMenu(_ target: CandidateGlossCardTarget) -> UIMenu? {
    let elements: [UIMenuElement]
    switch target.origin {
    case let .strip(index):
      // 换代后这一页上暂时没有它：词库操作没有对象，只留朗读和加入生词本。
      elements = visibleCandidates.indices.contains(index) && visibleCandidates[index] == target.word
        ? candidateMenuElements(at: index)
        : personalWordbookElements(
          candidate: target.word, glosses: glossCardContent(target).sections.map { $0.senses.joined(separator: "; ") })
    case let .panel(generation, globalIndex, highlighted, fixedPosition):
      elements = candidateMenuElements(
        generation: generation, globalIndex: globalIndex, candidate: target.word, offlineGloss: target.offline,
        source: target.source, highlighted: highlighted, fixedPosition: fixedPosition)
    }
    guard !elements.isEmpty else { return nil }
    return UIMenu(children: elements.map(closingGlossCard))
  }

  /// 「更多操作」里的一项：先关掉卡片，再做原来长按菜单里的那件事，与菜单选了一项就收起一样。
  private func closingGlossCard(_ element: UIMenuElement) -> UIMenuElement {
    if let menu = element as? UIMenu { return menu.replacingChildren(menu.children.map(closingGlossCard)) }
    guard let action = element as? UIAction else { return element }
    return UIAction(title: action.title, image: action.image, discoverabilityTitle: action.discoverabilityTitle,
                    attributes: action.attributes, state: action.state) { [weak self] _ in
      self?.closeGlossCard()
      action.performWithSender(nil, target: nil)
    }
  }

  /// 卡片打开时的组字还在不在；不在了（上屏、退格、换了输入框）按钮不能再把译文写进文档。候选换代不算：上屏的是译文，用不着候选在哪个位置。
  private func glossCardTargetIsCurrent(_ target: CandidateGlossCardTarget) -> Bool {
    visiblePreedit == target.composition
  }

  /// 「上屏译文」：结束组字，上屏第一目标语言的译文，不是候选原文。与长按菜单里上屏释义的做法相同。
  private func commitGlossCardTranslation() {
    guard let target = glossCardTarget, let text = glossCard?.content.primaryTranslation else { return }
    session.flushPendingCharacters()
    guard glossCardTargetIsCurrent(target) else {
      closeGlossCard()
      return
    }
    playInputClick()
    closeKeyboardPicker()
    insertOwnText(text, source: .local)
    render(session.cancel())
    UIAccessibility.post(notification: .announcement, argument: "已输入 \(text)")
  }

  /// 「复制译文」：写进系统剪贴板。键盘扩展没有完全访问时 iOS 不让它写剪贴板，卡片上说明原因，不静默失败。
  private func copyGlossCardTranslation() {
    guard let card = glossCard, let text = card.content.primaryTranslation else { return }
    guard hasFullAccess else {
      card.showNotice(CandidateGlossCardContent.copyNeedsFullAccess)
      UIAccessibility.post(notification: .announcement, argument: CandidateGlossCardContent.copyNeedsFullAccess)
      return
    }
    playInputClick()
    UIPasteboard.general.string = text
    card.showNotice(CandidateGlossCardContent.copied)
    UIAccessibility.post(notification: .announcement, argument: CandidateGlossCardContent.copied)
  }

  /// What a long press on a candidate's gloss offers. The action is deferred until the menu opens,
  /// so a chip reused for another composition cannot insert a stale translation.
  private func glossMenuElements(
    _ glosses: [String], isCurrent: @escaping () -> Bool
  ) -> [UIMenuElement] {
    glosses
      .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
      .filter { !$0.isEmpty }
      .map { gloss in
        UIAction(title: gloss, image: UIImage(systemName: "character.bubble")) { [weak self] _ in
          guard let self else { return }
          session.flushPendingCharacters()
          guard isCurrent() else { return }
          playInputClick()
          insertOwnText(gloss, source: .local)
          render(session.cancel())
          UIAccessibility.post(notification: .announcement, argument: "已输入 \(gloss)")
        }
      }
  }

  private func glossMenuElements(at index: Int) -> [UIMenuElement] {
    guard visibleCandidates.indices.contains(index) else { return [] }
    let candidate = visibleCandidates[index]
    let revision = candidateRevision
    return glossMenuElements(candidateGlosses(at: index)) { [weak self] in
      guard let self, candidateRevision == revision,
            visibleCandidates.indices.contains(index), visibleCandidates[index] == candidate else {
        return false
      }
      return true
    }
  }

  /// What a long press on a strip candidate offers.
  ///
  /// The expanded panel shares this menu through the overload below. It built its own chips and
  /// gave them none, so the press that managed an entry on the strip did nothing once the list was
  /// expanded -- and the expanded list is exactly where a rarely used entry is reached.
  func candidateMenuElements(at index: Int) -> [UIMenuElement] {
    // 邮箱后缀不是词条，长按没有固定、删除或以词定字可做。
    guard isChineseMode, inputScheme.writesChinese, !isInLocalMode, visibleEmailSuffixes.isEmpty,
          visibleCandidates.indices.contains(index) else { return [] }
    let candidate = visibleCandidates[index]
    let revision = candidateRevision
    let glosses = glossMenuElements(at: index)
    let fixedPosition = visibleCandidateFixedPositions.indices.contains(index) ? visibleCandidateFixedPositions[index] : 0
    let identity = visibleCandidateIdentities.indices.contains(index) ? visibleCandidateIdentities[index] : nil
    // 上屏后联想不是正在输入的编码的候选，固定、删除和以词定字都没有对象，与 Android 一样只留释义、朗读和生词本。
    if visibleCandidatesArePrediction {
      return glosses + personalWordbookElements(candidate: candidate, glosses: candidateGlosses(at: index))
    }
    let management = candidateMenuElements(candidate: candidate, fixedPosition: fixedPosition) { [weak self] operation in
      guard let self, candidateRevision == revision,
            visibleCandidates.indices.contains(index), visibleCandidates[index] == candidate else { return nil }
      guard visibleCandidateEngineIndices.indices.contains(index) else { return nil }
      if let identity {
        return session.editCandidate(generation: identity.generation, globalIndex: identity.index, action: operation)
      }
      return session.editCandidate(at: UInt(visibleCandidateEngineIndices[index]), expectedWord: candidate, action: operation)
    }
    let source = visibleCandidateSources.indices.contains(index) ? visibleCandidateSources[index] : -1
    let edges = wordCharacterMenuElements(candidate: candidate, source: source) { [weak self] last in
      guard let self, candidateRevision == revision,
            visibleCandidates.indices.contains(index), visibleCandidates[index] == candidate else { return nil }
      guard visibleCandidateEngineIndices.indices.contains(index) else { return nil }
      if let identity {
        return session.selectCandidateEdge(generation: identity.generation, globalIndex: identity.index, last: last)
      }
      return session.selectCandidateEdge(at: UInt(visibleCandidateEngineIndices[index]), last: last)
    }
    return edges + glosses + management + personalWordbookElements(candidate: candidate, glosses: candidateGlosses(at: index))
  }

  /// The same menu for a candidate identified the way the expanded panel holds it. Panel positions
  /// index the engine's whole answer, not the visible strip, so they cannot use the visible index.
  func candidateMenuElements(generation: UInt64, globalIndex: UInt64) -> [UIMenuElement] {
    guard isChineseMode, inputScheme.writesChinese, !isInLocalMode, !enginePrediction else { return [] }
    let entry = (try? CandidatePanelSnapshot.decode(session.allCandidates()))
      .flatMap { $0.generation == generation ? $0.entries.first { $0.index == globalIndex } : nil }
    return candidateMenuElements(candidate: entry?.text, fixedPosition: entry?.fixedPosition ?? 0) { [weak self] operation in
      self?.session.editCandidate(generation: generation, globalIndex: globalIndex, action: operation)
    }
  }

  private func candidateMenuElements(
    generation: UInt64, globalIndex: UInt64, candidate: String, offlineGloss: String, source: Int, highlighted: Bool,
    fixedPosition: Int
  ) -> [UIMenuElement] {
    guard isChineseMode, inputScheme.writesChinese, !isInLocalMode else { return [] }
    let glosses = glossMenuElements(glosses(word: candidate, offline: offlineGloss, source: source,
                                            highlighted: highlighted)) { [weak self] in
      guard let self else { return false }
      guard let snapshot = try? session.allCandidates(),
            let current = try? CandidatePanelSnapshot.decode(snapshot),
            current.generation == generation,
            current.entries.contains(where: { $0.index == globalIndex && $0.text == candidate }) else {
        return false
      }
      return true
    }
    let personal = personalWordbookElements(
      candidate: candidate,
      glosses: self.glosses(word: candidate, offline: offlineGloss, source: source, highlighted: highlighted))
    guard !enginePrediction, session.isOnCurrentPage(generation: generation, globalIndex: globalIndex) else { return glosses + personal }
    let management = candidateMenuElements(candidate: candidate, fixedPosition: fixedPosition) { [weak self] operation in
      self?.session.editCandidate(generation: generation, globalIndex: globalIndex, action: operation)
    }
    let edges = wordCharacterMenuElements(candidate: candidate, source: source) { [weak self] last in
      guard let self else { return nil }
      closeKeyboardPicker()
      return session.selectCandidateEdge(generation: generation, globalIndex: globalIndex, last: last)
    }
    return edges + glosses + management + personal
  }

  /// 长按菜单最后一组：「朗读」和「加入生词本」，和 Android、鸿蒙的长按菜单、桌面的候选右键菜单同一个位置。「朗读」在有能读的英文（显示着的英文释义，或候选本身是英文）、又开了完全访问时排在前面：没有完全访问时 iOS 不让键盘扩展播放自己的声音，这一项也就不出。「加入生词本」把候选和它显示着的释义（几种语言各一行）收进背单词的生词本，没有释义时没有这一项。两项都不经过 Engine，组字不变。
  private func personalWordbookElements(candidate: String, glosses: [String]) -> [UIMenuElement] {
    []
  }

  private func showPersonalWordbookNotice(_ notice: String) {
    showDiagnostic(notice)
    renderCandidateStrip()
    UIAccessibility.post(notification: .announcement, argument: notice)
  }

  /// 以词定字: commit just the first or the last Han character of a longer candidate. Desktop hosts bind it to [ ] or - =; a keyboard extension receives no hardware keys, even on an iPad with one attached, so here it lives in the candidate's long-press menu and follows only the on/off half of the shared `word_character` preference.
  private func wordCharacterMenuElements(
    candidate: String, source: Int, select: @escaping (_ last: Bool) -> MetasequoiaInputSnapshot?
  ) -> [UIMenuElement] {
    let stored = session.sharedPreferences?["word_character"] as? [String: Any] ?? [:]
    let han = candidate.filter { $0.unicodeScalars.first?.properties.isUnifiedIdeograph == true }
    guard stored["enabled"] as? Bool ?? true, han.count > 1, let first = han.first, let last = han.last else { return [] }
    func action(_ title: String, _ character: Character, last: Bool) -> UIAction {
      UIAction(title: "\(title)「\(chineseOutput(String(character), source: source))」", image: UIImage(systemName: last ? "text.insert" : "text.append")) { [weak self] _ in
        guard let self, let result = select(last) else { return }
        playInputClick()
        render(result)
        if !result.isHandled { showDiagnostic("当前候选不支持以词定字") }
      }
    }
    return [UIMenu(title: "以词定字", options: .displayInline, children: [
      action("只上屏首字", first, last: false), action("只上屏末字", last, last: true),
    ])]
  }

  /// `fixedPosition` is the slot the word is pinned to, zero when it is not: the menu checks that slot and offers 取消固定 only then. Deleting is not offered for a single character, the same as the Windows candidate menu.
  ///
  /// 没有完全访问、运行时只读准备时整组不提供：这几项都要改词库，只读的会话一律拒绝（#10945），与没有完全访问时不提供「朗读」相同。
  private func candidateMenuElements(
    candidate: String?, fixedPosition: Int,
    edit: @escaping (MetasequoiaCandidateAction) -> MetasequoiaInputSnapshot?
  ) -> [UIMenuElement] {
    guard !session.sharedStateIsReadOnly else { return [] }
    func action(_ title: String, _ symbol: String?, _ operation: MetasequoiaCandidateAction,
                destructive: Bool = false, announcement: String? = nil) -> UIAction {
      UIAction(title: title, image: symbol.flatMap { UIImage(systemName: $0) },
               attributes: destructive ? .destructive : []) { [weak self] _ in
        guard let self, let result = edit(operation) else { return }
        render(result)
        if operation == .remove, result.isHandled { recordDictionaryChange() }
        if !result.isHandled { showDiagnostic("当前候选不支持此操作") }
        else if result.diagnosticText == nil {
          playInputClick()
          UIAccessibility.post(notification: .announcement, argument: announcement ?? "已\(title)")
        }
      }
    }
    // The desktop candidate menu fixes a word at any of the first five slots, not only the first; a submenu keeps the five choices out of the top level, where a phone has room for few rows.
    let positions = (UInt8(1)...5).map { position in
      let item = action("第 \(position) 位", nil, .fix(position: position), announcement: "已固定到第 \(position) 位")
      item.state = Int(position) == fixedPosition ? .on : .off
      return item
    }
    var elements: [UIMenuElement] = [
      action("优先显示", "arrow.up", .promote),
      UIMenu(title: "固定排位", image: UIImage(systemName: "pin"), children: positions),
    ]
    if fixedPosition > 0 { elements.append(action("取消固定", "pin.slash", .clearPosition)) }
    if candidate.map({ $0.unicodeScalars.count != 1 }) ?? true {
      elements.append(UIMenu(title: "删除词条…", image: UIImage(systemName: "trash"), options: .destructive, children: [
        action("确认删除此词条", "trash", .remove, destructive: true),
      ]))
    }
    return elements
  }

  private func makeSymbolKey(
    symbol: String, accessibilityLabel: String, action: (() -> Void)? = nil
  ) -> UIButton {
    makeIconKey(UIImage(systemName: symbol), accessibilityLabel: accessibilityLabel, action: action)
  }

  /// 显示 `image` 的功能键：SF Symbol 或设计稿的某个模板图标，用按键颜色着色。
  private func makeIconKey(
    _ image: UIImage?,
    accessibilityLabel: String,
    symbolConfig: UIImage.SymbolConfiguration? = nil,
    action: (() -> Void)? = nil
  ) -> UIButton {
    let lokeyVisual = usesLokeyKeycapStyle
    var configuration = UIButton.Configuration.plain()
    // 固定圆角模式：避免系统动态字体（如小号 XS/S）把 `background.cornerRadius` 等比缩水，确保键帽圆角与设计/Lokey 精确对齐。
    configuration.cornerStyle = .fixed
    configuration.image = image
    if let symbolConfig {
      configuration.preferredSymbolConfigurationForImage = symbolConfig
    }
    let skin = activeSkin
    configuration.baseForegroundColor = lokeyVisual ? LokeyVisualStyle.foreground : skin.keyForeground
    configuration.background.backgroundColor = lokeyVisual
      ? LokeyVisualStyle.keyFill.resolvedColor(with: traitCollection)
      : skin.functionKeyBackground
    configuration.background.cornerRadius = currentKeyCornerRadius
    let button = KeyboardKeyButton(configuration: configuration)
    button.isFunctionKey = true
    if let action {
      button.addAction(UIAction { _ in action() }, for: .primaryActionTriggered)
    }
    button.accessibilityLabel = accessibilityLabel
    decorateKey(button)
    button.addTarget(self, action: #selector(keyPressFeedback(_:)), for: .touchDown)
    return button
  }

  private func makeKey(
    title: String,
    accessibilityLabel: String,
    emphasized: Bool = false,
    function: Bool = false,
    action: @escaping () -> Void
  ) -> UIButton {
    makeKey(title: title, accessibilityLabel: accessibilityLabel, emphasized: emphasized, function: function,
            primaryAction: UIAction { _ in action() })
  }

  private func makeKey(
    title: String,
    accessibilityLabel: String,
    emphasized: Bool = false,
    function: Bool = false,
    primaryAction: UIAction
  ) -> UIButton {
    let lokeyVisual = usesLokeyKeycapStyle
    var configuration = UIButton.Configuration.plain()
    configuration.cornerStyle = .fixed
    configuration.title = title
    configuration.titleLineBreakMode = .byClipping
    let skin = activeSkin
    configuration.baseForegroundColor = emphasized
      ? (lokeyVisual ? LokeyVisualStyle.actionForeground : skin.actionForeground)
      : (lokeyVisual ? LokeyVisualStyle.foreground : skin.keyForeground)
    configuration.background.backgroundColor =
      emphasized
      ? (lokeyVisual ? LokeyVisualStyle.actionBackground.resolvedColor(with: traitCollection) : skin.actionBackground)
      : lokeyVisual
        ? LokeyVisualStyle.keyFill.resolvedColor(with: traitCollection)
        : (function ? skin.functionKeyBackground : skin.keyBackground)
    configuration.background.cornerRadius = currentKeyCornerRadius
    configuration.titleTextAttributesTransformer = Self.keyLabelTransformer
    let button = KeyboardKeyButton(configuration: configuration, primaryAction: primaryAction)
    button.isFunctionKey = function
    button.accessibilityLabel = accessibilityLabel
    decorateKey(button)
    // 只挂在造按键的这两处，不放进 `decorateKey`：换皮肤时 `applyKeyboardSkin` 会对所有带底色的按钮再调一次 `decorateKey`，候选词块、面板按钮也在其中，它们不该按下就振。
    button.addTarget(self, action: #selector(keyPressFeedback(_:)), for: .touchDown)
    return button
  }

  /// 26 键的字母键和微软双拼的 `;`：与 `makeKey` 相同，但按键记下每次触摸的按下点（`recordsTouchDown`），动作拿到触发它的按键（`UIAction.sender`），好取走那个按下点。`sendActions` 这类没有触摸的激活也传按键，只是它没有按下点。
  private func makeTouchKey(
    title: String, accessibilityLabel: String, action: @escaping (KeyboardKeyButton?) -> Void
  ) -> UIButton {
    let button = makeKey(title: title, accessibilityLabel: accessibilityLabel,
                         primaryAction: UIAction { action($0.sender as? KeyboardKeyButton) })
    (button as? KeyboardKeyButton)?.recordsTouchDown = true
    return button
  }

  /// 当前键盘界面是否处于九键布局（中文九键且未切换到英文或本地功能模式）。
  private var isDisplayingNineKeySkinLayout: Bool {
    isChineseMode && !isInLocalMode && inputScheme.isMandarinNineKey
  }

  /// 当前布局生效的主题：若同一皮肤分别为 26 键和 9 键设置了外观参数，则自动按当前布局解析对应配置。
  private var activeSkin: KeyboardTheme {
    KeyboardTheme.current.resolved(forNineKey: isDisplayingNineKeySkinLayout)
  }

  private func decorateKey(_ button: UIButton) {
    button.addTarget(self, action: #selector(prepareKeyFeedback), for: .touchDown)
    button.layer.cornerCurve = .continuous
    if button.window == nil { keySkinNeedsWindowPass = true }
    let skin = activeSkin
    let lokeyVisual = usesLokeyKeycapStyle
    if let keyButton = button as? KeyboardKeyButton {
      if lokeyVisual {
        if keyButton.pressFeedback == .key { keyButton.pressFeedback = .lokeyKey }
        keyButton.usesLokeyPreviewStyle = true
      } else {
        if keyButton.pressFeedback == .lokeyKey { keyButton.pressFeedback = .key }
        keyButton.usesLokeyPreviewStyle = false
      }
    }
    guard var configuration = button.configuration else { return }
    if let design = skin.design {
      // 已经有按键表面就接着用，只在设计或底色变了时重画；以前每次换装、每次切换 ⇧ 都给按键新建一个表面，丢掉旧的位图重新画。
      let surface = configuration.background.customView as? SkinKeySurfaceView ?? SkinKeySurfaceView()
      if surface.design != design { surface.design = design }
      let fill = configuration.background.backgroundColor ?? skin.keyBackground
      if surface.fillColor != fill { surface.fillColor = fill }
      let stroke = skin.borderColor
      if surface.borderColor != stroke { surface.borderColor = stroke }
      configuration.background.customView = surface
      configuration.background.backgroundColor = .clear
      configuration.background.cornerRadius = 0
      configuration.background.strokeWidth = 0
      button.configuration = configuration
      if let keyButton = button as? KeyboardKeyButton {
        keyButton.setRestingShadow(color: nil, opacity: 0, radius: 0, offset: .zero)
      } else {
        button.layer.shadowOpacity = 0
      }
      return
    }
    configuration.background.customView = nil
    configuration.cornerStyle = .fixed
    configuration.background.cornerRadius = currentKeyCornerRadius
    configuration.background.strokeWidth = lokeyVisual ? 0 : skin.borderWidth
    configuration.background.strokeColor = lokeyVisual ? .clear : skin.borderColor
    button.configuration = configuration
    let shadowColor = skin.shadowColor.resolvedColor(with: button.traitCollection).cgColor
    let shadowOpacity: Float = lokeyVisual ? 0 : (skin.hasShadow ? 1 : 0)
    let shadowRadius: CGFloat = lokeyVisual ? 0 : skin.shadowRadius
    let shadowOffset: CGSize = lokeyVisual ? .zero : CGSize(width: 0, height: skin.shadowOffset)
    if let keyButton = button as? KeyboardKeyButton {
      keyButton.setRestingShadow(color: shadowColor, opacity: shadowOpacity, radius: shadowRadius, offset: shadowOffset)
    } else {
      button.layer.shadowColor = shadowColor
      button.layer.shadowOpacity = shadowOpacity
      button.layer.shadowRadius = shadowRadius
      button.layer.shadowOffset = shadowOffset
    }
  }

  override func viewDidLayoutSubviews() {
    super.viewDidLayoutSubviews()
    // 键盘调整的外框按视图宽度算：第一次有了宽度、旋转、浮动与停靠切换，以及单手模式或分离式键盘让收窄失效时，在这里重新放一次（没变时什么也不做）。下面单手和缩进的计算读的是放好之后的宽度。
    applyKeyboardPlacement()
    let column = candidateColumnWidth()
    if abs(column - appliedCandidateColumnWidth) > 0.5 {
      appliedCandidateColumnWidth = column
      if !visibleCandidates.isEmpty { renderCandidateStrip() }
    }
    // iPad 单手的块宽和侧边数字键盘的宽度按键盘宽度算：第一次有了宽度、旋转和台前调度改窗口大小时在这里重排（排法没变时什么也不做）。
    applyOneHanded()
    updateLetterRowInsets()
    if let globe = actionGlobeButton, globe.isHidden != !needsInputModeSwitchKey {
      updateKeyboardLayout()
    }
    updateSplitKeyboardIfNeeded()
    // 转屏或尺寸变化时同步更新数字行显隐、手机左右内边距、横竖屏行距与底行占比。
    if actionRow != nil, let applied = appliedLayoutInputs,
       (keyLayoutStyle.numberRow && applied.numberRowFits != numberRowFits)
       || applied.landscape != isLandscape || applied.largeScreen != phonePaddingLargeScreen
       || applied.lokeyProfile != currentLokeyProfile {
      updateKeyboardLayoutIfNeeded()
    }
    // 单手或分离在上面变了，收窄随之生效或失效。
    applyKeyboardPlacement()
    applyKeyboardMetrics()
    syncTopRowAndSpellingHeights()
    syncTopBarCompactChrome()
    updatePreferredKeyboardHeight()
    topBandCoordinator?.handleViewDidLayoutSubviews()
    updateKeyboardAdjustOverlay()
  }

  override func viewSafeAreaInsetsDidChange() {
    super.viewSafeAreaInsetsDidChange()
    applyKeyboardMetrics()
    syncTopRowAndSpellingHeights()
    syncTopBarCompactChrome()
    updatePreferredKeyboardHeight()
  }

  private var showsPhoneLetterRows: Bool {
    formFactor == .phone && letterRowViews.first?.isHidden == false
  }

  /// 当前输入模式（不看数字/符号层开关）在手机字母层是否采用 26 键排布（45pt 紧凑键高）。
  private var usesPhoneLetterBaseLayout: Bool {
    guard isChineseMode, !isInLocalMode else { return true }
    if typesLetterGrid { return false }
    return !inputScheme.isMandarinNineKey
      && !inputScheme.isStroke
      && inputScheme != .handwriting
      && inputScheme != .japaneseNineKey
      && !inputScheme.isZhuyin
  }

  /// 手机竖屏当前是否使用 45pt 紧凑键高：26 键字母排本身，以及从它进入的数字九宫格（`123`）和符号层（`#+=`），使切层前后高度一致不跳动。
  private var usesPhoneCompactKeyHeight: Bool {
    formFactor == .phone && (letterRowViews.first?.isHidden == false || (showsSymbols && usesPhoneLetterBaseLayout))
  }

  /// 当前样式与设备下实际生效的水平键距：皮肤显式覆盖优先，其次 Lokey 分档键距或全局键距。
  private var effectiveKeySpacing: CGFloat {
    if let override = activeSkin.design?.keySpacing {
      return CGFloat(override)
    }
    let stored = KeyboardLayoutPreference.keySpacing
    if lokeyStyleActive && abs(stored - 6.0) < 0.05 {
      return currentLokeyMetrics.horizontalGap
    }
    return CGFloat(stored)
  }

  /// 当前设备形态与方向下生效的排距：皮肤显式覆盖优先，其次 Lokey 分档排距或全局排距。
  private var keyRowSpacing: CGFloat {
    if let override = activeSkin.design?.rowSpacing {
      return CGFloat(KeyboardLayoutPreference.effectiveRowSpacing(rowSpacing: override, tablet: formFactor == .tablet, landscape: isLandscape))
    }
    let stored = KeyboardLayoutPreference.rowSpacing
    if lokeyStyleActive && abs(stored - KeyboardLayoutPreference.defaultRowSpacing) < 0.05 {
      return currentLokeyMetrics.verticalGap
    }
    return CGFloat(KeyboardLayoutPreference.effectiveRowSpacing(rowSpacing: stored, tablet: formFactor == .tablet, landscape: isLandscape))
  }

  /// 按键列使用用户设置的排距。
  private var keyColumnSpacing: CGFloat {
    keyRowSpacing
  }

  /// 当前是否正显示手机竖屏下的九键「iOS 原生」十键样式（实测外边距 7.5pt、行距 7pt、单行键高 49pt、圆角 10pt）。
  private var iosNativeNineKeyActive: Bool {
    formFactor == .phone && !isLandscape && iosNativeNineKeyView?.isHidden == false
  }

  /// 手机竖屏九键「iOS 原生」及其 `123` 数字层共用同一键区高度，避免点 `123` / `返回` 时整块键盘上下跳动 21 pt。
  private var iosNativeNineKeyHeightActive: Bool {
    iosNativeNineKeyActive
      || (formFactor == .phone && !isLandscape && isChineseMode && !isInLocalMode && showsSymbols
        && inputScheme == .nineKey && activeKeyLayoutStyle.nineKey == .iosNative)
  }

  /// 九键「iOS 原生」视图在皮肤指定行距时优先跟随皮肤，否则在手机竖屏且用户未改排距默认值时采用实测原生 7 pt 行距。
  private var effectiveIOSNativeNineKeyRowSpacing: CGFloat {
    if let override = activeSkin.design?.rowSpacing {
      return CGFloat(override)
    }
    let stored = KeyboardLayoutPreference.rowSpacing
    if formFactor == .phone && !isLandscape && abs(stored - KeyboardLayoutPreference.defaultRowSpacing) < 0.05 {
      return IOSNativeNineKeyView.nativeRowSpacing
    }
    return keyRowSpacing
  }

  /// 当前键帽圆角：自定义设计皮肤优先，否则 iOS 原生九键 10pt、iOS 原生 26 键 9pt（折叠屏 10.5–11.5pt）连续曲率圆角，其余跟随主题默认圆角。
  private var currentKeyCornerRadius: CGFloat {
    let skin = activeSkin
    if let design = skin.design { return CGFloat(design.cornerRadius) }
    if iosNativeNineKeyActive { return IOSNativeNineKeyView.nativeCornerRadius }
    if lokeyStyleActive { return currentLokeyMetrics.cornerRadius }
    return skin.cornerRadius
  }

  /// 当前设备形态与样式下的键盘四周内边距与顶栏下间距。
  private var currentKeyboardPadding: NSDirectionalEdgeInsets {
    if lokeyStyleActive {
      let m = currentLokeyMetrics
      return NSDirectionalEdgeInsets(top: 0, leading: m.horizontalMargin, bottom: m.bottomInset, trailing: m.horizontalMargin)
    }
    if iosNativeNineKeyActive {
      let margin = IOSNativeNineKeyView.nativeHorizontalMargin(largeScreen: isLargeScreen)
      let topInset: CGFloat = measuredHostTopPadding > 0 ? 0 : 2
      return NSDirectionalEdgeInsets(top: topInset, leading: margin, bottom: 4, trailing: margin)
    }
    var insets = formFactor.padding(landscape: isLandscape, largeScreen: phonePaddingLargeScreen)
    if measuredHostTopPadding > 0 { insets.top = 0 }
    return insets
  }

  private var currentTopRowGap: CGFloat {
    lokeyStyleActive ? currentLokeyMetrics.topGap : formFactor.topRowGap
  }

  /// 可用行宽（视图尚未给出尺寸时回退屏幕宽度，供 Lokey 像素级约束首帧计算）。
  private var effectiveKeyRowWidth: CGFloat {
    if keyRowWidth > 120 { return keyRowWidth }
    let padding = currentKeyboardPadding
    return max(0, UIScreen.main.bounds.width - padding.leading - padding.trailing)
  }

  /// 26 键收紧键帽后保留上下对齐留白，排间距只使用一份额外间距。
  private func applyPhoneLetterVerticalPadding() {
    let spacing = keyColumnSpacing
    if keyColumn.spacing != spacing { keyColumn.spacing = spacing }
    let inset = phoneLetterVerticalInset
    let margins = UIEdgeInsets(top: inset, left: 0, bottom: inset, right: 0)
    if keyColumn.layoutMargins != margins || keyColumn.isLayoutMarginsRelativeArrangement != (inset > 0) {
      keyColumn.isLayoutMarginsRelativeArrangement = inset > 0
      keyColumn.layoutMargins = margins
    }
  }

  /// 用户调整之前的键盘高度：按指定 `hostTopPadding` 计算（`0` 为未扣减完整高度，`17` 为带顶部系统带时的实际高度）。
  private func preferredKeyboardHeight(forHostTopPadding hostTopPadding: CGFloat) -> CGFloat {
    let baseTop = currentTopRowHeight
    let standardTop = Self.topRowHeight(glossLines: 0)
    let topPinyin = reservesTopPinyinRow ? Self.nativeNineKeyTopSpellingRowHeight(barScale: candidateBarScale) : 0
    if lokeyStyleActive && usesPhoneCompactKeyHeight {
      let rows = formFactor.keyRows(
        numberRow: showsKeyboardNumberRow, handwriting: false,
        landscape: isLandscape, phoneNumberRow: showsPhoneNumberRow)
      return LokeyLayoutMetrics.keyboardHeight(
        topRow: baseTop,
        standardTopRow: standardTop,
        rows: rows,
        metrics: currentLokeyMetrics,
        hostTopPadding: hostTopPadding,
        rowSpacing: keyRowSpacing,
        topPinyinRowHeight: topPinyin
      )
    }
    let defaultTopInset = formFactor.padding(landscape: isLandscape, largeScreen: phonePaddingLargeScreen).top
    let savedTopInset: CGFloat = hostTopPadding > 0
      ? (iosNativeNineKeyHeightActive ? 2 : (lokeyStyleActive ? 0 : defaultTopInset))
      : 0
    let resolvedTopRow = LokeyLayoutMetrics.compactGeneralTopRowHeight(
      baseTopRow: baseTop,
      standardTopRow: standardTop,
      hostTopPadding: hostTopPadding,
      savedTopInset: savedTopInset,
      topPinyinRowHeight: topPinyin
    )
    if iosNativeNineKeyHeightActive {
      let rowSpacing = effectiveIOSNativeNineKeyRowSpacing
      let keyBlock = KeyboardHeightPercent.keyBlockHeight(
        keyHeight: IOSNativeNineKeyView.nativeRowHeight,
        rows: 4,
        rowSpacing: rowSpacing)
      let topInset: CGFloat = hostTopPadding > 0 ? 0 : 2
      return max(120, topInset + resolvedTopRow
        + (resolvedTopRow > 0 ? currentTopRowGap : 0)
        + keyBlock + 4)
    }
    let baseHeight = formFactor.keyboardHeight(
      topRow: resolvedTopRow, rowSpacing: keyRowSpacing,
      landscape: isLandscape, handwriting: isHandwritingVisible, numberRow: showsKeyboardNumberRow,
      letterKeys: usesPhoneCompactKeyHeight, phoneNumberRow: showsPhoneNumberRow, largeScreen: isLargeScreen)
    let effectiveTopInset: CGFloat = hostTopPadding > 0 ? 0 : (lokeyStyleActive ? 0 : defaultTopInset)
    let resolvedSavedTopInset = max(0, defaultTopInset - effectiveTopInset)
    return max(120, baseHeight - resolvedSavedTopInset)
  }

  /// 用户调整之前的键盘高度：Lokey 26 键样式按 7 档分档总高并扣减 iOS 26/27 `hostTopPadding`，其余由内边距、顶栏与各排按键累加而成。
  private var preferredKeyboardHeight: CGFloat {
    preferredKeyboardHeight(forHostTopPadding: measuredHostTopPadding)
  }

  /// 手机上画着「按键布局」的顶部数字行，或者数字和符号页上替它占位的补充行：键盘多一排高。
  private var showsPhoneNumberRow: Bool {
    formFactor == .phone && (numberRowView?.isHidden == false || symbolExtraRowView?.isHidden == false)
  }

  /// 是否显示第五排按键：iPad 数字行、数字符号页补充行或大千各排。
  private var showsKeyboardNumberRow: Bool {
    numberRowView?.isHidden == false || symbolExtraRowView?.isHidden == false
      || zhuyinRowViews.first?.isHidden == false
  }

  /// 实际生效的键盘高度微调：当前皮肤定义了独立高度覆盖时优先采用，切回无覆盖皮肤时自动还原全局高度。
  private var effectiveKeyboardHeightAdjustment: CGFloat {
    if let override = activeSkin.design?.heightAdjustment {
      return CGFloat(override)
    }
    return sharedKeyboardHeightAdjustment
  }

  /// 计算键盘根视图的目标高度（扣除当前设备形态的上下内边距），确保多余宿主高度不会把按钮撑大。
  private func expectedKeyboardRootHeight(for visiblePreferred: CGFloat) -> CGFloat {
    let padding = currentKeyboardPadding
    return max(120, visiblePreferred + effectiveKeyboardHeightAdjustment - padding.top - padding.bottom)
  }

  /// 键盘视图的高度：键盘本身（默认高度加用户的高度调整），再加键盘调整的底部抬高与兜底 `heightNudge`，
  /// 同步刷新 `preferredContentSize`、`KeyboardInputView.targetKeyboardHeight` 与 `skinBackdrop` 负偏移裁切量。
  private func updatePreferredKeyboardHeight() {
    let visiblePreferred = preferredKeyboardHeight
    let expectedRootHeight = expectedKeyboardRootHeight(for: visiblePreferred)
    let nudge = topBandCoordinator?.heightGuard.heightNudge ?? 0
    let adjustedHeight = visiblePreferred + effectiveKeyboardHeightAdjustment + keyboardFrame.bottomLift + nudge
    if keyboardHeightConstraint?.constant != adjustedHeight { keyboardHeightConstraint?.constant = adjustedHeight }
    if let maxRootHeight = keyboardRootMaxHeightConstraint, abs(maxRootHeight.constant - expectedRootHeight) > 0.01 {
      maxRootHeight.constant = expectedRootHeight
    }
    if let rootInputView = viewIfLoaded as? KeyboardInputView {
      rootInputView.targetKeyboardHeight = adjustedHeight
    }
    let targetPreferredSize = CGSize(width: 0, height: adjustedHeight)
    if abs(preferredContentSize.height - targetPreferredSize.height) > 0.01
      || abs(preferredContentSize.width - targetPreferredSize.width) > 0.01 {
      preferredContentSize = targetPreferredSize
    }
    let uncompensatedHeight = preferredKeyboardHeight(forHostTopPadding: 0)
    let topCut = max(0, uncompensatedHeight - visiblePreferred)
    if let backdropTop = skinBackdropTopConstraint, abs(backdropTop.constant - (-topCut)) > 0.01 {
      backdropTop.constant = -topCut
    }
  }

  /// 同步刷新指标、顶栏/拼音行高度与首帧目标高度，供 `topBandCoordinator` 的状态变更与 `hostReady` 共用。
  private func applyTopBandMetricsAndHeight() {
    guard isViewLoaded else { return }
    applyKeyboardMetrics()
    syncTopRowAndSpellingHeights()
    syncTopBarCompactChrome()
    updatePreferredKeyboardHeight()
  }

  /// 构造并接线 iOS 26/27 顶部系统带与 ViewService 高度协调器（幂等，支持 `hostReady` 先于 `viewDidLoad` 触发）。
  private func configureTopBandCoordinator() {
    guard topBandCoordinator == nil else { return }
    let coordinator = KeyboardTopBandCoordinator(controller: self)
    coordinator.isPortraitPhone = { [weak self] in
      guard let self else { return false }
      return self.formFactor == .phone && !self.isLandscape
    }
    coordinator.isPresented = { [weak self] in
      self?.isPresented == true
    }
    coordinator.isAdjustOverlayOpen = { [weak self] in
      self?.adjustOverlay != nil
    }
    coordinator.isSecureInputField = { [weak self] in
      self?.textDocumentProxy.isSecureTextEntry == true
    }
    coordinator.currentHostTopPadding = { [weak self] in
      self?.measuredHostTopPadding ?? 0
    }
    coordinator.currentRequestedHeight = { [weak self] in
      self?.keyboardHeightConstraint?.constant ?? 0
    }
    coordinator.expectedHeightsForEarlyCheck = { [weak self] in
      guard let self else { return [] }
      let extra = self.effectiveKeyboardHeightAdjustment + self.keyboardFrame.bottomLift
      return [
        self.preferredKeyboardHeight + extra,
        self.preferredKeyboardHeight(forHostTopPadding: 0) + extra,
        self.preferredKeyboardHeight(forHostTopPadding: KeyboardTopBandClassifier.systemStripHeight) + extra
      ]
    }
    coordinator.onStripHeightChanged = { [weak self] in
      self?.applyTopBandMetricsAndHeight()
    }
    coordinator.onEnsurePreferredHeightApplied = { [weak self] in
      self?.applyTopBandMetricsAndHeight()
    }
    coordinator.onApplyHeightNudge = { [weak self] _ in
      guard let self, self.isViewLoaded else { return }
      self.updatePreferredKeyboardHeight()
      self.view.setNeedsUpdateConstraints()
      self.view.setNeedsLayout()
    }
    coordinator.onDismissForLeave = { [weak self] in
      self?.dismissKeyboard()
    }
    coordinator.currentLayoutGeometry = { [weak self] in
      guard let self, self.isViewLoaded else { return (-1, -1, -1, -1) }
      let rootRect = self.keyboardRoot.map { $0.convert($0.bounds, to: self.view) }
      let barRect = self.compositionContainer.map { $0.convert($0.bounds, to: self.view) }
      return (rootRect?.minY ?? -1, rootRect?.height ?? -1, barRect?.minY ?? -1, barRect?.height ?? -1)
    }
    topBandCoordinator = coordinator
    coordinator.prepareOnViewDidLoad()
  }

  /// ViewService 宿主通道就绪回调：若早于 `viewDidLoad` 到达先拉起视图装载与诊断配置，再于首帧呈现前推高。
  func handleViewServiceHostReady() {
    loadViewIfNeeded()
    topBandCoordinator?.handleViewServiceHostReady()
  }

  /// 此刻键盘调整的哪些项生效（`KeyboardAdjustCapabilities`）：iPhone 横屏和 iPad 上的手机形态不抬高、不收窄；单手模式和分离式键盘不收窄。
  private var adjustCapabilities: KeyboardAdjustCapabilities {
    let formFactor = formFactor
    return KeyboardAdjustCapabilities.resolve(
      idiom: traitCollection.userInterfaceIdiom, formFactor: formFactor, landscape: isLandscape,
      oneHanded: KeyboardOneHandLayout.effective(oneHandedMode, formFactor: formFactor, split: splitKeyboardShown) != .off,
      split: splitKeyboardShown)
  }

  /// 键盘外框此刻在视图里的横向位置和底部抬高，按视图宽度和生效的项算出。
  private var keyboardFrame: KeyboardAdjustFrame {
    KeyboardAdjustLayout.frame(containerWidth: view.bounds.width, placement: keyboardPlacement, capabilities: adjustCapabilities)
  }

  /// 仅真实大屏手机本体才把左右外边距收紧到 3pt；iPad 浮动/窄屏键盘虽然沿用手机布局，仍保留 6pt 竖屏外边距。
  private var phonePaddingLargeScreen: Bool {
    formFactor == .phone && traitCollection.userInterfaceIdiom == .phone && isLargeScreen
  }

  /// 按键行可用的宽度：键盘外框减去两侧内边距。单手模式的块宽、中间一排的缩进和 iPhone 横屏能不能分离都按它算，所以键盘调整收窄之后它们跟着整块键盘走，而不是按整个视图宽度。
  private var keyRowWidth: CGFloat {
    let padding = currentKeyboardPadding
    return keyboardFrame.width - padding.leading - padding.trailing
  }

  /// 把键盘外框放到 `keyboardFrame` 的位置：左右离视图边各空出多少、底边抬高多少。值没变时不碰约束，所以在 `viewDidLayoutSubviews` 里每次调用也不会引起多余的布局。
  private func applyKeyboardPlacement() {
    guard keyboardFrameConstraints.count == 4 else { return }
    let frame = keyboardFrame
    let trailing = -max(0, view.bounds.width - frame.leading - frame.width)
    if keyboardFrameConstraints[1].constant != frame.leading { keyboardFrameConstraints[1].constant = frame.leading }
    if keyboardFrameConstraints[2].constant != trailing { keyboardFrameConstraints[2].constant = trailing }
    if keyboardFrameConstraints[3].constant != -frame.bottomLift { keyboardFrameConstraints[3].constant = -frame.bottomLift }
  }

  /// 当前设备形态下键盘四周的内边距和顶栏下的间距（dc.html `kbPad`、`kbGap`；Lokey 样式下按 7 档表取 `6.5pt` 左右边距与 `4.5pt` 顶距）。
  private func applyKeyboardMetrics() {
    guard let root = keyboardRoot, let topRow = compositionContainer, keyboardPaddingConstraints.count == 4 else { return }
    let padding = currentKeyboardPadding
    keyboardPaddingConstraints[0].constant = padding.top
    keyboardPaddingConstraints[1].constant = padding.leading
    keyboardPaddingConstraints[2].constant = -padding.trailing
    keyboardPaddingConstraints[3].constant = -padding.bottom
    keyboardBottomBoundConstraint?.constant = -padding.bottom
    let expectedRootHeight = expectedKeyboardRootHeight(for: preferredKeyboardHeight)
    if let maxRootHeight = keyboardRootMaxHeightConstraint, abs(maxRootHeight.constant - expectedRootHeight) > 0.01 {
      maxRootHeight.constant = expectedRootHeight
    }
    (root as? KeyAreaStackView)?.outerHitInsets = UIEdgeInsets(top: 0, left: padding.leading, bottom: padding.bottom, right: padding.trailing)
    root.setCustomSpacing(currentTopRowGap, after: topRow)
  }

  /// 为 iOS 原生（Lokey 几何）对称底行生成像素级等宽约束（无地球键时 `123 + hGap + 中/英 == 换行`；有地球键时左三键均等 `keyW`），空格自然填充剩余宽度。
  private func buildLokeyActionWidths(_ row: [TouchBottomRowLayout.Key]) -> [(slot: TouchBottomRowLayout.Slot, constraint: NSLayoutConstraint)] {
    let keysWidth = KeyboardOneHandLayout.keysWidth(
      available: effectiveKeyRowWidth, mode: appliedOneHanded ?? .off, formFactor: formFactor)
    let widths = LokeyLayoutMetrics.bottomRowWidths(
      keysWidth: keysWidth, keySpacing: effectiveKeySpacing,
      globe: row.contains { $0.slot == .globe }, profile: currentLokeyProfile)
    var built: [(slot: TouchBottomRowLayout.Slot, constraint: NSLayoutConstraint)] = []
    for key in row where key.slot != .space {
      guard let view = actionRowKey(key.slot) else { continue }
      let constant: CGFloat
      switch key.slot {
      case .layer: constant = widths.layerWidth
      case .globe: constant = widths.globeWidth
      case .emoji, .language: constant = widths.languageWidth
      case .returnKey: constant = widths.returnWidth
      default: continue
      }
      let constraint = view.widthAnchor.constraint(equalToConstant: constant)
      // 表里只有此刻可见的键（切层前已先停用旧约束），所有定宽约束必须保持 required（1000）：
      // 分离式键盘隐藏的 `splitSpace` 带有 `999` 优先级的 `splitSpace.width == space.width`，
      // 若把 `language`/`globe` 降为 999，会与 `space.width == 0 @ 999` 打平导致中/英键吃掉整行、空格被压扁。
      built.append((key.slot, constraint))
    }
    return built
  }

  /// 视图宽度或单手模式变化后同步刷新底行各键的像素宽度常量。
  private func updateLokeyActionWidthConstants() {
    guard !lokeyActionWidthConstraints.isEmpty else { return }
    let keysWidth = KeyboardOneHandLayout.keysWidth(
      available: effectiveKeyRowWidth, mode: appliedOneHanded ?? .off, formFactor: formFactor)
    guard keysWidth > 0 else { return }
    let hasGlobe = lokeyActionWidthConstraints.contains { $0.slot == .globe }
    let widths = LokeyLayoutMetrics.bottomRowWidths(
      keysWidth: keysWidth, keySpacing: effectiveKeySpacing,
      globe: hasGlobe, profile: currentLokeyProfile)
    for (slot, constraint) in lokeyActionWidthConstraints {
      let target: CGFloat
      switch slot {
      case .layer: target = widths.layerWidth
      case .globe: target = widths.globeWidth
      case .emoji, .language: target = widths.languageWidth
      case .returnKey: target = widths.returnWidth
      default: continue
      }
      if abs(constraint.constant - target) > 0.01 { constraint.constant = target }
    }
  }

  /// 在 Lokey（7pt、无阴影纯白/透底）与其他样式（9pt）之间切换时同步刷新已建键帽圆角与视觉皮肤。
  private func updateLokeyKeyCornerRadiusIfNeeded() {
    guard activeSkin.design == nil else {
      appliedKeyCornerRadius = nil
      return
    }
    if appliedLokeyKeycapStyle != nil && appliedLokeyKeycapStyle != usesLokeyKeycapStyle {
      appliedKeyCornerRadius = currentKeyCornerRadius
      applyKeyboardSkin(onlyIfChanged: false)
      return
    }
    let target = currentKeyCornerRadius
    guard appliedKeyCornerRadius != target else { return }
    appliedKeyCornerRadius = target
    func update(in root: UIView) {
      for subview in root.subviews {
        if let button = subview as? KeyboardKeyButton, var config = button.configuration, config.background.customView == nil {
          if config.cornerStyle != .fixed || abs(config.background.cornerRadius - target) > 0.01 {
            config.cornerStyle = .fixed
            config.background.cornerRadius = target
            button.configuration = config
          }
        } else {
          update(in: subview)
        }
      }
    }
    update(in: keyColumn)
  }

  /// 绑定 Lokey 触控热区路由器：在 Lokey 26 键字母页激活顶排防吞直通与组字态/空闲态边缘防误触重映射。
  private func configureLokeyTouchRouter(on root: KeyAreaStackView, topBar: UIView) {
    let byLetter = Dictionary(uniqueKeysWithValues: letterButtons.map { ($0.lowercase, $0.button) })
    let topKeys = "qwertyuiop".compactMap { byLetter[String($0)] }
    let bottomKeys = "zxcvbnm".compactMap { byLetter[String($0)] }
    let keyA = byLetter["a"]
    let keyL = byLetter["l"]
    lokeyTouchRouter.topBarView = topBar
    lokeyTouchRouter.candidateScrollView = candidateScrollView
    lokeyTouchRouter.isActive = { [weak self] in
      guard let self else { return false }
      return self.lokeyStyleActive && self.showsPhoneLetterRows && !self.splitKeyboardShown
    }
    lokeyTouchRouter.isComposing = { [weak self] in self?.hasComposition ?? false }
    lokeyTouchRouter.topRowKeys = { topKeys }
    lokeyTouchRouter.edgeKeys = { [weak self] in
      (keyA: keyA, keyL: keyL, keyShift: self?.shiftButton, keyDelete: self?.letterDeleteKey, bottomLetters: bottomKeys)
    }
    lokeyTouchRouter.bottomRowSlot = { [weak self] control in
      guard let self else { return nil }
      if control === self.layoutToggleButton { return .layer }
      if control === self.actionGlobeButton { return .globe }
      if control === self.bottomLanguageButton { return .language }
      if control === self.layerEmojiButton { return .emoji }
      if control === self.spaceButton { return .space }
      if control === self.enterButton { return .returnKey }
      if control === self.quickPunctuationButton { return .comma }
      if control === self.periodKey { return .period }
      return nil
    }
    root.lokeyTouchRouter = lokeyTouchRouter
  }

  /// 假名面板的四排：按存储行距排列的手机竖屏按键区高度，所以竖屏时假名键盘与字母键盘一样高。面板自己决定按键尺寸，在所有设备形态上都保持这个高度。
  static var japaneseKeyBlockHeight: CGFloat {
    KeyboardHeightPercent.portraitKeyBlockHeight(
      tablet: false, numberRow: false, rowSpacing: CGFloat(KeyboardLayoutPreference.rowSpacing))
  }

  private func showClipboardHistory() {
    closeKeyboardService()
    closeKeyboardPicker()
    let panel = KeyboardClipboardView(
      hasFullAccess: hasFullAccess, cloud: nil,
      capturesHistory: { [weak self] in self?.privacyGate.allows(.clipboardHistory) ?? false },
      showsHeader: false, onInsert: { [weak self] text in
      guard let self else { return }
      render(session.finishComposition())
      insertOwnText(text)
      closeKeyboardPicker()
    }, onClose: { [weak self] in self?.closeKeyboardPicker() })
    clipboardPanel = panel
    installPanel(panel)
  }

  /// 空闲态回点重选：英文模式光标回到单词末尾时自动刷新纠错/补全；中文模式框选 1–4 字汉字时通过只读同音预览提供就地替换候选。
  private func refreshReconversionCandidates() {
    guard !hasComposition, !isInLocalMode, !isCredentialField,
          visibleEmailSuffixes.isEmpty, nineKeyQuickSymbols.isEmpty else {
      reconversionTarget = nil
      return
    }
    if !isChineseMode {
      reconversionTarget = nil
      if englishCorrectionsEnabled {
        refreshEnglishSuggestions()
      }
      return
    }
    guard inputScheme == .quanpin || inputScheme == .nineKey else {
      reconversionTarget = nil
      return
    }
    let document = KeyboardHostContext.documentIdentifier(for: textDocumentProxy)
    guard let selected = ReconversionPolicy.selectedHanziToReconvert(textDocumentProxy.selectedText),
          let pinyin = ReconversionPolicy.mandarinPinyin(for: selected),
          let request = GlideTyping.request(
            frames: ReconversionPolicy.synthetic26Frames,
            samples: ReconversionPolicy.syntheticSamples,
            bilingual: false,
            readings: [pinyin],
            preview: true,
            landscape: isLandscape,
            posture: currentTouchPosture
          ) else {
      if reconversionTarget != nil {
        reconversionTarget = nil
        reconversionGeneration &+= 1
        updateCandidateStrip(preedit: "", candidates: [])
      }
      return
    }
    reconversionGeneration &+= 1
    let generation = reconversionGeneration
    session.previewGlideAsync(request, maxCandidates: 9) { [weak self] preview in
      guard let self,
            generation == self.reconversionGeneration,
            !self.hasComposition,
            self.isChineseMode,
            document == KeyboardHostContext.documentIdentifier(for: self.textDocumentProxy),
            self.textDocumentProxy.selectedText == selected else { return }
      let alternatives = ReconversionPolicy.filterHomophones(
        candidates: preview?.candidates ?? [],
        original: selected
      )
      guard !alternatives.isEmpty else {
        self.reconversionTarget = nil
        return
      }
      self.reconversionTarget = (original: selected, document: document)
      self.updateCandidateStrip(preedit: "", candidates: alternatives)
    }
  }

  /// 打开原生文本编辑面板（方向键、行首/行尾、粘贴、退格与撤销删除）。
  private func showTextEditPanel() {
    closeKeyboardService()
    closeKeyboardPicker()
    let panel = KeyboardTextEditPanelView(
      skin: KeyboardTheme.current,
      canUndoDelete: undoDeleteRecord != nil
    ) { [weak self] action in
      self?.handleTextEditAction(action)
    }
    textEditPanel = panel
    installPanel(panel)
  }

  private func handleTextEditAction(_ action: KeyboardTextEditPanelView.Action) {
    playInputClick()
    switch action {
    case .moveLeft:
      moveCursor(by: -1)
    case .moveRight:
      moveCursor(by: 1)
    case .moveUp:
      moveCursorVertically(byLines: -1)
    case .moveDown:
      moveCursorVertically(byLines: 1)
    case .lineStart:
      let offset = TextCursorEditingPolicy.lineStartOffset(
        beforeCursor: textDocumentProxy.documentContextBeforeInput ?? "")
      moveCursor(by: offset)
    case .lineEnd:
      let offset = TextCursorEditingPolicy.lineEndOffset(
        afterCursor: textDocumentProxy.documentContextAfterInput ?? "")
      moveCursor(by: offset)
    case .backspace:
      handleBackspace()
      textEditPanel?.updateUndoAvailable(undoDeleteRecord != nil)
    case .paste:
      if let text = UIPasteboard.general.string, !text.isEmpty {
        insertDirectText(text)
      }
    case .undoDelete:
      performUndoDelete()
      textEditPanel?.updateUndoAvailable(undoDeleteRecord != nil)
    case .close:
      closeKeyboardPicker()
    }
  }

  /// 常用语：已存储的短语，每次打开面板时在主线程之外读取，再显示在键区。点一条会在已组的内容之后发出它；「添加常用语」打开 app 的常用语页面，因为键盘只列出已存储的内容。
  private func showPhrasesPanel() {
    closeKeyboardService()
    closeKeyboardPicker()
    let request = UUID()
    phrasesRequest = request
    DispatchQueue.global(qos: .userInitiated).async { [weak self] in
      let loaded = Result { try CommonPhrasesBridge.load() }
      DispatchQueue.main.async { [weak self] in
        guard let self, phrasesRequest == request else { return }
        phrasesRequest = nil
        presentPhrases(loaded)
      }
    }
  }

  private func presentPhrases(_ loaded: Result<[CommonPhrasesBridge.Phrase], Error>) {
    let phrases = (try? loaded.get()) ?? []
    var failed = false
    if case .failure(let error) = loaded {
      failed = true
      DiagnosticLog.shared.write("common_phrases_failed \(error)")
    }
    let panel = KeyboardPhrasesView(phrases: phrases, skin: KeyboardTheme.current, loadFailed: failed,
      onInsert: { [weak self] text in
        guard let self else { return }
        render(session.finishComposition())
        insertOwnText(text)
        closeKeyboardPicker()
      },
      onAddPhrase: { [weak self] in self?.openApp(KeyboardAppLauncher.phrasesURL) })
    phrasesPanel = panel
    installPanel(panel)
  }

  /// 在键区显示 `panel`：位于顶栏之下、按键之上，面板打开期间按键隐藏，透明面板就不会透出它们。工具栏留在上方且可操作，因为关面板靠的就是它的按钮。
  /// `keepsKeyTouches` 为真时键区只是看不见，按着的手指（按住空格说话）照常收到松开和移动；新的触摸落在面板上。
  private func installPanel(_ panel: UIView, keepsKeyTouches: Bool = false, animated: Bool = false) {
    candidatePanelTransitionController.cancelActiveClose()
    guard let root = keyboardRoot, let topRow = compositionContainer else { return }
    // 面板替换回复面板的方式与替换按键相同。
    if replyKeyboardShown { closeReplyKeyboard() }
    keyAreaPanel = panel
    // 面板展示期间放开最大高度上限以铺满宿主给定容器，避免把功能面板缩成小块。
    keyboardRootMaxHeightConstraint?.isActive = false
    panel.accessibilityViewIsModal = false
    panel.translatesAutoresizingMaskIntoConstraints = false
    view.addSubview(panel)
    NSLayoutConstraint.activate([
      panel.topAnchor.constraint(equalTo: topRow.bottomAnchor),
      panel.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -phoneLetterVerticalInset),
      panel.leadingAnchor.constraint(equalTo: root.leadingAnchor),
      panel.trailingAnchor.constraint(equalTo: root.trailingAnchor),
    ])
    setKeyRowsCovered(true, keepsTouches: keepsKeyTouches, hidesImmediately: !animated)
    updateToolbarActiveState()
    UIAccessibility.post(notification: .layoutChanged, argument: panel)
  }

  /// 26 键收紧键帽后键区上下的留白。键区面板也要停在实际按键的底边，不能盖住它。
  private var phoneLetterVerticalInset: CGFloat {
    guard showsPhoneLetterRows && !isLandscape,
          !TouchKeyLayoutOffering.nineKeySchemes.contains(inputScheme) else { return 0 }
    return KeyboardFormFactor.phoneLetterVerticalPadding(
      rows: formFactor.keyRows(numberRow: false, phoneNumberRow: showsPhoneNumberRow))
  }

  private func coveredKeyRowViews() -> [UIView] {
    keyColumn.arrangedSubviews + [oneHandGutter, oneHandSidePad] + [tallReturnKey].compactMap { $0 }
  }

  private func setKeyRowsAlpha(_ alpha: CGFloat) {
    for row in coveredKeyRowViews() {
      row.alpha = alpha
    }
  }

  /// 打开或收起面板时，让键区各行带轻微下沉与缩放的退场/复位动画。
  private func setKeyRowsExitState(hidden: Bool) {
    setKeyRowsInteractiveExpandProgress(hidden ? 1 : 0)
  }

  /// 按 `0...1` 交互下拉进度同步键区各行的透明度与原地缩放景深（对齐 Y 键盘 `0.97` 缩放）。
  private func setKeyRowsInteractiveExpandProgress(_ progress: CGFloat) {
    let clamped = min(1, max(0, progress))
    let transform = KeyboardCandidatePanelView.coveredKeyRowsTransform(
      progress: clamped,
      reduceMotion: UIAccessibility.isReduceMotionEnabled
    )
    for row in coveredKeyRowViews() {
      row.alpha = 1 - clamped
      row.transform = transform
    }
  }

  /// 隐藏或恢复顶栏下面的所有行，以及它们旁边的单手模式侧栏和 iPad 单手的侧边数字键盘。这些行保留布局，键盘高度不变；它们只是不再绘制、不再接收触摸。
  private func setKeyRowsCovered(_ covered: Bool, keepsTouches: Bool = false, hidesImmediately: Bool = true) {
    // 「右侧大回车」的回车和数字层右列的空格叠在按键列上、不在任何一行里，跟着这些行一起盖住；侧边数字键盘和侧栏一样在按键列旁边，也一起盖住。
    for row in coveredKeyRowViews() {
      if hidesImmediately {
        row.layer.removeAllAnimations()
        row.alpha = covered ? 0 : 1
        row.transform = .identity
      }
      row.isUserInteractionEnabled = !covered || keepsTouches
      row.accessibilityElementsHidden = covered
    }
  }

  // The drags report on every gesture frame; the shared document is written once the value has
  // settled, so a single adjustment does not take a file lock a hundred times.
  private func commitTouchKeyboardGeometry() {
    let saved = session.persistTouchKeyboardGeometry(
      keySpacing: KeyboardLayoutPreference.keySpacing,
      rowSpacing: KeyboardLayoutPreference.rowSpacing,
      heightAdjustment: KeyboardLayoutPreference.heightAdjustment)
    guard !saved else { return }
    // 共享文档没写成（多半是和设置 App 同时写、比较交换输了）。原先不声不响：App Group 和这个键盘用着新值，文档里还是旧值，下次键盘出现时被文档盖回去，看起来就是「调的高度自己变回去了」。现在记一笔日志，并按文档把 App Group 和键盘对齐，用户当场看到的就是实际留下的值。
    DiagnosticLog.shared.write("touch_geometry_not_persisted")
    guard let document = MetasequoiaInputSessionBridge.loadSharedPreferences() else { return }
    KeyboardLayoutPreference.mirrorGeometry(document)
    sharedKeyboardHeightAdjustment = CGFloat(KeyboardLayoutPreference.heightAdjustment)
    applyLayoutPreferences()
    // 文档里的键距可能与键盘刚才用的不同。applyLayoutPreferences 只改各行的 spacing，九键「右侧大回车」中列的宽度约束在常数里扣的是建约束时的键距，要重排底行才会换成新键距的那一组；几何是 layoutInputs 的一部分，键距变了这里就会重排，没变什么也不做。
    updateKeyboardLayoutIfNeeded()
    updatePreferredKeyboardHeight()
  }

  /// 品牌键：关掉盖住按键的任何东西（面板、候选网格、回复面板或菜单本身），否则在第一页打开菜单。
  private func toggleMorePicker() {
    if keyAreaPanel != nil || phrasesRequest != nil {
      closeKeyboardPicker()
      return
    }
    if replyKeyboardShown {
      closeReplyKeyboard()
      return
    }
    showMorePicker()
  }

  /// 收起键：面板、候选网格或回复面板盖住按键时先回到键盘，与 Android 一致；没有盖住时收起整个键盘。
  private func dismissOrReturnToKeys() {
    if keyAreaPanel != nil || phrasesRequest != nil {
      closeKeyboardPicker()
      return
    }
    if replyKeyboardShown {
      closeReplyKeyboard()
      return
    }
    dismissKeyboard()
  }

  private func showMorePicker() {
    closeKeyboardService()
    closeKeyboardPicker()
    moreToolsPage = .root
    let picker = KeyboardMorePickerView(tools: makeTools(), formFactor: formFactor, landscape: isLandscape)
    pickerLandscape = isLandscape
    morePicker = picker
    installPanel(picker)
    picker.resetToFirstPage()
  }

  /// 默认高度下按键区的高度：`rows` 排高为 `keyHeight` 的按键加上排间距。手机竖屏为 189pt。公式取自 `KeyboardHeightPercent`，app 的键盘页面也用它。
  static func keyBlockHeight(keyHeight: CGFloat, rows: Int, rowSpacing: CGFloat) -> CGFloat {
    KeyboardHeightPercent.keyBlockHeight(keyHeight: keyHeight, rows: rows, rowSpacing: rowSpacing)
  }

  /// 把存储的高度调整值（单位为点）换算成按键区百分比：键盘调整的上沿柄朗读它，App 的「键盘」页显示同一个数。
  static func heightPercent(adjustment: CGFloat, keyBlock: CGFloat) -> Int {
    KeyboardHeightPercent.percent(adjustment: adjustment, keyBlock: keyBlock)
  }

  /// 把按键区百分比换回以整点存储的调整值，限制在共用的 -12…48 范围内。
  static func heightAdjustment(percent: Int, keyBlock: CGFloat) -> CGFloat {
    KeyboardHeightPercent.adjustment(percent: percent, keyBlock: keyBlock)
  }

  private var currentKeyBlockHeight: CGFloat {
    Self.keyBlockHeight(
      keyHeight: formFactor.keyHeight(landscape: isLandscape, handwriting: false, largeScreen: isLargeScreen),
      rows: formFactor.keyRows(numberRow: showsKeyboardNumberRow, phoneNumberRow: showsPhoneNumberRow),
      rowSpacing: CGFloat(KeyboardLayoutPreference.rowSpacing))
  }

  /// 键盘调整：整块键盘上盖一层遮罩（`KeyboardAdjustOverlay`），四个柄分别改高度、底部抬高和左右两边，「移动」整块平移和抬高。打开期间下面的键盘照常按预览画出来，但所有触摸都落在遮罩上。高度仍以点为单位存储，读屏按按键区高度的百分比报。
  private func showKeyboardAdjust() {
    closeKeyboardService()
    closeKeyboardPicker()
    // 已经开着时保留它和正在预览的值，不再叠一层。
    guard adjustOverlay == nil else { return }
    let overlay = KeyboardAdjustOverlay()
    overlay.translatesAutoresizingMaskIntoConstraints = false
    view.addSubview(overlay)
    NSLayoutConstraint.activate([
      overlay.leadingAnchor.constraint(equalTo: view.leadingAnchor),
      overlay.trailingAnchor.constraint(equalTo: view.trailingAnchor),
      overlay.topAnchor.constraint(equalTo: view.topAnchor),
      overlay.bottomAnchor.constraint(equalTo: view.bottomAnchor),
    ])
    overlay.onDrag = { [weak self] part, phase, dx, rise in self?.dragKeyboardAdjust(part, phase: phase, dx: dx, rise: rise) }
    overlay.onStep = { [weak self] part, increment in self?.changeKeyboardAdjust { $0.step(part, increment: increment) } }
    overlay.onStepPosition = { [weak self] right in self?.changeKeyboardAdjust { $0.stepPosition(right: right) } }
    overlay.onReset = { [weak self] in self?.changeKeyboardAdjust { $0.reset() } }
    overlay.onConfirm = { [weak self] in self?.closeKeyboardAdjust() }
    adjustOverlay = overlay
    adjustDocument = KeyboardHostContext.documentIdentifier(for: textDocumentProxy)
    adjustSession = KeyboardAdjustSession(
      state: KeyboardAdjustState(heightAdjustment: Int(sharedKeyboardHeightAdjustment.rounded()), placement: keyboardPlacement),
      capabilities: adjustCapabilities, containerWidth: view.bounds.width, keyBlock: currentKeyBlockHeight)
    updateKeyboardAdjustOverlay()
    UIAccessibility.post(notification: .screenChanged, argument: overlay)
  }

  private func dragKeyboardAdjust(_ part: KeyboardAdjustSession.Part, phase: UIGestureRecognizer.State, dx: CGFloat, rise: CGFloat) {
    switch phase {
    case .began: adjustSession?.beginDrag()
    case .changed: changeKeyboardAdjust { $0.drag(part, dx: dx, rise: rise) }
    case .ended: changeKeyboardAdjust { $0.drag(part, dx: dx, rise: rise); $0.endDrag() }
    default: adjustSession?.endDrag()
    }
  }

  /// 改预览并当场画出来：高度和摆放交给键盘，外框和高度约束跟着变。只预览，不保存。
  private func changeKeyboardAdjust(_ change: (inout KeyboardAdjustSession) -> Void) {
    guard var session = adjustSession else { return }
    change(&session)
    adjustSession = session
    sharedKeyboardHeightAdjustment = CGFloat(session.state.heightAdjustment)
    keyboardPlacement = session.state.placement
    applyKeyboardPlacement()
    updatePreferredKeyboardHeight()
    updateKeyboardAdjustOverlay()
  }

  /// 把遮罩对齐此刻的外框、能力和读屏数值。转屏、浮动与停靠切换之后会话里的视图宽度、按键区高度和能力也在这里跟上，不生效的柄随之藏起或回来。
  private func updateKeyboardAdjustOverlay() {
    guard let overlay = adjustOverlay, var session = adjustSession else { return }
    session.capabilities = adjustCapabilities
    session.containerWidth = view.bounds.width
    session.keyBlock = currentKeyBlockHeight
    adjustSession = session
    overlay.capabilities = session.capabilities
    overlay.keyboardFrame = keyboardFrameGuide.layoutFrame
    overlay.topGripStrip = toolbarIconInset
    let state = session.state
    let lift = "抬高 \(state.placement.bottomLift) 点"
    overlay.setAccessibilityValues(
      height: "\(Self.heightPercent(adjustment: CGFloat(state.heightAdjustment), keyBlock: session.keyBlock))%",
      bottom: lift,
      width: "\(state.placement.widthPercent)%",
      move: session.capabilities.width ? "\(lift)，水平位置 \(state.placement.positionX / 10)%" : lift)
  }

  /// 键盘外框上沿到工具栏图标上沿的距离：图标在顶栏里上下居中，跟着顶栏行高等比缩小（`KeyboardToolbarButton.contentScale`）。键盘调整的上沿把手画在这一条里，与 Android 一样在图标之上，收窄时也不压住图标。
  private var toolbarIconInset: CGFloat {
    guard let topRow = compositionContainer else { return 0 }
    let row = topRow.convert(topRow.bounds, to: view)
    let icon = KeyboardToolbarButton.iconSide * KeyboardToolbarButton.contentScale(rowHeight: row.height)
    return max(0, row.minY - keyboardFrameGuide.layoutFrame.minY + (row.height - icon) / 2)
  }

  /// 离开键盘调整：「确认」、收起键盘、换输入框和切到别的应用都走这里，一律把预览的四项存下，没有取消。高度写 App Group 和共享文档（与设置 App 的「键盘高度」同一份），抬高、宽度和水平位置只写本机 App Group。
  private func closeKeyboardAdjust() {
    guard let overlay = adjustOverlay else { return }
    overlay.removeFromSuperview()
    adjustOverlay = nil
    adjustSession = nil
    adjustDocument = nil
    KeyboardLayoutPreference.placement = keyboardPlacement
    KeyboardLayoutPreference.heightAdjustment = Double(sharedKeyboardHeightAdjustment)
    commitTouchKeyboardGeometry()
    UIAccessibility.post(notification: .screenChanged, argument: moreShortcut)
  }

  @objc private func saveKeyboardAdjustOnResign() {
    topBandCoordinator?.handleHostWillResignActive()
    closeKeyboardAdjust()
  }

  @objc private func handleHostDidBecomeActiveNotification() {
    topBandCoordinator?.handleHostDidBecomeActive()
  }

  /// 粤拼和粤语双拼的词库是繁体：在这两个方案下，简繁按钮切换的是粤拼自己的输出字形（`cantonese_simplified_output`，繁转简在 Engine 里做），全局简繁开关不动，切回普通话方案时仍是原来的字形。
  private var characterSetFollowsCantonese: Bool { isChineseMode && inputScheme.isCantonese }

  /// 简繁按钮和功能菜单「繁体」显示的字形：粤拼下看粤拼自己的选择，其他方案看全局开关。
  private var showsTraditionalCharacterSet: Bool {
    characterSetFollowsCantonese ? !session.cantoneseSimplifiedOutput : usesTraditionalOutput
  }

  /// 不写汉字或自带字形的方案（日文、韩文、注音、笔画等）下简繁按钮不可用；粤拼例外。
  private var characterSetSwitchApplies: Bool {
    characterSetFollowsCantonese || !(isChineseMode && !inputScheme.writesChinese)
  }

  private func toggleCharacterSet() {
    guard characterSetFollowsCantonese else {
      selectTraditionalOutput(!usesTraditionalOutput)
      return
    }
    _ = session.setCantoneseSimplifiedOutput(!session.cantoneseSimplifiedOutput)
    closeCandidatePanel()
    render(session.currentSnapshot())
    updateShortcutButtons()
  }

  @objc private func noteSessionInBackground() {
    DiagnosticLog.shared.write("host_background session_held=\(session.holdsSession ? 1 : 0) presented=\(isPresented ? 1 : 0)")
    topBandCoordinator?.handleHostDidEnterBackground()
  }

  private func selectTraditionalOutput(_ traditional: Bool) {
    usesTraditionalOutput = traditional
    ChineseOutputPreference.usesTraditional = traditional
    _ = session.setTraditionalChineseOutput(traditional)
    closeCandidatePanel()
    render(session.currentSnapshot())
    updateShortcutButtons()
  }

  private func showEmojiPicker() {
    closeKeyboardService()
    closeKeyboardPicker()
    guard let resources = session.candidateGlossResources(), !resources.isEmpty else {
      showDiagnostic("表情目录尚未就绪")
      return
    }
    // Browsing is a separate input surface. Finish any pinyin first so selecting an Emoji cannot
    // reorder it ahead of text that was already composed.
    render(session.finishComposition())
    let picker = KeyboardEmojiPickerView(
      resources: resources,
      showsHeader: false,
      onInsert: { [weak self] emoji in self?.insertOwnText(emoji, source: .local) },
      onDelete: { [weak self] in
        self?.countKeyPress(TypingKeyID.backspace)
        self?.deleteOwnBackward()
      },
      onClose: { [weak self] in self?.closeKeyboardPicker() },
      onABC: { [weak self] in self?.closeKeyboardPicker() },
      // iBoard 不挂载水杉娘贴纸包，打开表情面板直接展示原生 Emoji 与颜文字分类。
      onSticker: nil,
      pluginKaomoji: [])
    applyEmojiPickerAppearance(picker)
    emojiPicker = picker
    installPanel(picker)
  }

  /// 插件目录：会话的状态目录（App Group 里与设置 App 共用的那一个）下的 `plugins`，符号集插件从这里读。会话没准备好时为 nil。
  private var pluginsDirectory: String? {
    session.stateDirectory.map { ($0 as NSString).appendingPathComponent("plugins") }
  }

  /// 键盘扩展没有把图片插进输入框的接口，表情包转成 PNG 放进系统剪贴板，由用户长按输入框粘贴。没有完全访问时写剪贴板会被系统静默丢弃，所以先提示去打开。
  private func copySticker(_ sticker: KeyboardStickerCatalog.Sticker) {
    playInputClick()
    guard hasFullAccess else {
      showDiagnostic(KeyboardStickerCatalog.needsFullAccessMessage)
      renderCandidateStrip()
      return
    }
    DispatchQueue.global(qos: .userInitiated).async {
      let png = KeyboardStickerCatalog.pngData(sticker)
      DispatchQueue.main.async { [weak self] in
        guard let self else { return }
        if let png {
          UIPasteboard.general.setData(png, forPasteboardType: KeyboardStickerCatalog.pasteboardType)
          showDiagnostic(KeyboardStickerCatalog.copiedMessage(sticker))
        } else {
          showDiagnostic(KeyboardStickerCatalog.copyFailedMessage)
        }
        renderCandidateStrip()
      }
    }
  }

  /// 按键区里的表情面板与键盘明暗一致时透出键盘背景；表情面板单独设成另一种明暗时铺上自己的皮肤底色，否则按键和颜文字会按面板的明暗着色、却画在键盘明暗的背景上。
  private func applyEmojiPickerAppearance(_ picker: KeyboardEmojiPickerView) {
    let style = KeyboardAppearancePreference.style(KeyboardAppearancePreference.emojiKey, in: session.sharedPreferences)
    picker.overrideUserInterfaceStyle = style
    let showsKeyboard = Self.emojiPanelShowsKeyboardBackground(panel: style, keyboard: view.traitCollection.userInterfaceStyle)
    picker.backgroundColor = showsKeyboard ? .clear : KeyboardTheme.current.background
  }

  /// 表情面板是否透出键盘背景：面板跟随键盘（`.unspecified`）或与键盘明暗相同时透出，否则铺自己的底色。不是 private：测试会固定它。
  static func emojiPanelShowsKeyboardBackground(panel: UIUserInterfaceStyle, keyboard: UIUserInterfaceStyle) -> Bool {
    panel == .unspecified || panel == keyboard
  }

  /// 长按字母层的 123（见 `makeActionRow`）：直接打开符号面板。
  @objc private func handleLayoutToggleHold(_ gesture: UILongPressGestureRecognizer) {
    guard gesture.state == .began else { return }
    if numberPadShown && (inputContext.keyboardType == .decimalPad || inputContext.keyboardType == .phonePad) {
      countKeyPress(TypingKeyID.layer)
      toggleLayout()
      return
    }
    guard !showsSymbols else { return }
    openSymbolPanelFromLayoutToggle()
  }

  /// 从 123 打开符号面板，记一次「符」键，与点 #+= 层的「符」相同。
  private func openSymbolPanelFromLayoutToggle() {
    countKeyPress(TypingKeyID.symbol)
    showSymbolPanel()
  }

  /// Replace the keyboard with the categorized symbol surface, finishing any active composition
  /// before direct local insertion can occur.
  private func showSymbolPanel() {
    closeKeyboardService()
    closeKeyboardPicker()
    playInputClick()
    render(session.finishComposition())
    // Without staged resources the phone categories still work; only the Engine catalog's categories are missing.
    let plugins = pluginsDirectory
    let catalog = session.candidateGlossResources().flatMap {
      $0.isEmpty ? nil : KeyboardSymbolPanelView.Catalog.engine(resources: $0, plugins: plugins)
    }
    let panel = KeyboardSymbolPanelView(catalog: catalog, recents: KeyboardSymbolRecents.stored, onInsert: { [weak self] symbol in
      self?.countKeyPress(TypingKeyID.character(symbol))
      self?.playInputClick()
      self?.insertOwnText(symbol, source: .local)
      KeyboardSymbolRecents.record(symbol)
    }, onDelete: { [weak self] in
      self?.countKeyPress(TypingKeyID.backspace)
      self?.deleteOwnBackward()
    }, onClose: { [weak self] in self?.closeKeyboardPicker() })
    panel.accessibilityViewIsModal = true
    panel.translatesAutoresizingMaskIntoConstraints = false
    view.addSubview(panel)
    NSLayoutConstraint.activate([
      panel.leadingAnchor.constraint(equalTo: keyboardFrameGuide.leadingAnchor),
      panel.trailingAnchor.constraint(equalTo: keyboardFrameGuide.trailingAnchor),
      panel.topAnchor.constraint(equalTo: keyboardFrameGuide.topAnchor),
      panel.bottomAnchor.constraint(equalTo: keyboardFrameGuide.bottomAnchor),
    ])
    // 把背景交给系统底板的皮肤（原生皮肤、经典兜底）面板是透明的，与主键盘透出同一块系统底板（iOS 26 起是 Liquid Glass），而不是铺一块量出来的不透明色；面板整块盖住键盘，所以下面的工具栏和按键先藏起来，关面板时再放出来。
    if KeyboardTheme.current.drawsNativeBackground { keyboardRoot?.alpha = 0 }
    symbolPanel = panel
    UIAccessibility.post(notification: .screenChanged, argument: panel)
  }

  private func showSchemePicker() {
    closeKeyboardService()
    closeKeyboardPicker()
    pickerLandscape = isLandscape
    let picker = KeyboardSchemePickerView(
      selected: inputScheme, isChineseMode: isChineseMode, showsHeader: false, formFactor: formFactor, landscape: isLandscape,
      shuangpinProfile: session.sharedPreferences?["shuangpin_profile"] as? String,
      onSelect: { [weak self] scheme in
        guard let self else { return }
        closeKeyboardPicker()
        if !isChineseMode { toggleInputMode() }
        selectInputScheme(scheme)
      }, onSelectEnglish: { [weak self] in
        guard let self else { return }
        closeKeyboardPicker()
        if isChineseMode { toggleInputMode() }
      }, onSettings: { [weak self] in
        self?.showMorePicker()
      }, onAddLanguage: nil, onClose: { [weak self] in self?.closeKeyboardPicker() })
    schemePicker = picker
    installPanel(picker)
  }

  private func showSkinPicker() {
    guard skinPicker == nil else { return }
    closeKeyboardService()
    closeKeyboardPicker()
    let picker = KeyboardSkinPickerView(
      selected: KeyboardTheme.current.id, document: session.sharedPreferences, dark: drawsDark, showsHeader: false,
      formFactor: formFactor,
      onSelect: { [weak self] id in
        self?.selectTheme(GlobalThemePreference.selecting(id), statisticsID: id)
      }, onSelectDesign: { [weak self] design in
        guard let mapping = GlobalThemePreference.applyingDesign(design) else { return }
        // 与 Android 的皮肤面板一样，任何设计都算作 `custom`。
        self?.selectTheme(mapping, statisticsID: GlobalThemeCatalog.customId)
      }, onClose: { [weak self] in self?.closeKeyboardPicker() })
    skinPicker = picker
    installPanel(picker)
  }

  /// 把在键盘里选的主题写进共享文档，再画出来。App Group 里的副本跟着文档走，与 App 写入选择时一样。文档接受的选择以 `statisticsID` 计入「换装达人」，隐私模式和凭据输入框里除外（`KeyboardPrivacyGate` 的 `typing`），与 Android 的 `recordSkinStatistics` 一致；没有完全访问权限时键盘访问不到统计存储。
  private func selectTheme(_ mapping: @escaping (inout [String: Any]) -> Void, statisticsID: String) {
    if session.updateTheme(mapping) {
      if let document = session.sharedPreferences { GlobalThemePreference.mirror(document) }
    }
    KeyboardTheme.reload(session.sharedPreferences, dark: drawsDark)
    closeKeyboardPicker()
    applyKeyboardAppearance()
    applyKeyboardSkin()
    playInputClick()
  }

  private func closeKeyboardPicker(animateCandidatePanel: Bool = true) {
    closeGlossCard()
    dismissNineKeyHoldOptions()
    phrasesRequest = nil
    if let panel = phrasesPanel {
      panel.removeFromSuperview()
      phrasesPanel = nil
      UIAccessibility.post(notification: .layoutChanged, argument: phrasesShortcut)
    }
    closeCandidatePanel(animated: animateCandidatePanel)
    // 键区面板不是模态的，所以焦点只回到打开它们的工具栏按钮上。
    if let picker = morePicker {
      picker.removeFromSuperview()
      morePicker = nil
      moreToolsPage = .root
      UIAccessibility.post(notification: .layoutChanged, argument: moreShortcut)
    }
    if let picker = schemePicker {
      picker.removeFromSuperview()
      schemePicker = nil
      UIAccessibility.post(notification: .layoutChanged, argument: schemeButton)
    }
    if let panel = clipboardPanel {
      panel.removeFromSuperview()
      clipboardPanel = nil
      UIAccessibility.post(notification: .layoutChanged, argument: clipboardShortcut.isHidden ? moreShortcut : clipboardShortcut)
    }
    if let panel = textEditPanel {
      panel.removeFromSuperview()
      textEditPanel = nil
      UIAccessibility.post(notification: .layoutChanged, argument: moreShortcut)
    }
    if let picker = emojiPicker {
      picker.removeFromSuperview()
      emojiPicker = nil
      UIAccessibility.post(notification: .layoutChanged, argument: emojiShortcut.isHidden ? moreShortcut : emojiShortcut)
    }
    if let panel = symbolPanel {
      panel.removeFromSuperview()
      symbolPanel = nil
      keyboardRoot?.alpha = 1
      UIAccessibility.post(notification: .screenChanged, argument: nineKeySymbolsButton)
    }
    if let picker = skinPicker {
      picker.removeFromSuperview()
      skinPicker = nil
      UIAccessibility.post(notification: .layoutChanged, argument: skinShortcut.isHidden ? moreShortcut : skinShortcut)
    }
    if let panel = voicePanel {
      panel.removeFromSuperview()
      voicePanel = nil
      UIAccessibility.post(notification: .layoutChanged, argument: spaceButton)
    }
    // 听写还没结束时面板被关掉（点面板、上滑取消、键盘收起、换出别的面板）就取消它。
    if let dictation = voiceDictation {
      voiceDictation = nil
      voiceDictationContext = nil
      voiceHoldOriginY = nil
      dictation.cancel()
    }
    if keyAreaPanel != nil {
      keyAreaPanel = nil
      keyboardRootMaxHeightConstraint?.isActive = true
      let fadeKeysIn = animateCandidatePanel && candidatePanelTransitionController.isClosingPanel
      setKeyRowsCovered(false, hidesImmediately: !fadeKeysIn)
    }
    updateToolbarActiveState()
  }

  /// The top row's fill for what it shows now. With nothing to show it is the toolbar, part of the keyboard, so it takes the keyboard's own fill: the candidate palette's surface there put keyboard-coloured icons on, say, a white skin card over a dark keyboard, where they all but vanished. While a canvas panel is still decoding or failed to, the same holds.
  private func currentStripBackground(_ skin: KeyboardTheme) -> UIColor {
    guard stripShowsCandidates else { return Self.stripBackground(skin, palette: nil) }
    return candidateCanvasSkin?.panelLoaded == true ? .clear : Self.stripBackground(skin, palette: candidatePalette)
  }

  /// 将皮肤自带的候选栏样式覆盖合并到全局候选标识配置上。
  private func resolvedCandidateSelectionConfig(for skin: KeyboardTheme) -> CandidateSelectionConfiguration {
    let base = CandidateSelectionPreference.current
    guard let design = skin.design else { return base }
    return design.applyingCandidateOverrides(to: base)
  }

  /// The top row sits straight on the keyboard in the design (dc.html `mobCands`, the 48px row); the desktop palette brings its own surface, and a keyboard design keeps a veil of its key fill so the candidates stay legible over a photo or pattern.
  static func stripBackground(_ skin: KeyboardTheme, palette: CandidatePalette?) -> UIColor {
    if let palette { return palette.surface }
    if let opacity = skin.design?.candidateBarOpacity {
      if opacity > 0.01 {
        return skin.opaqueKeyBackground.withAlphaComponent(CGFloat(opacity))
      }
      return skin.drawsNativeBackground ? skin.nativeBackgroundFill : .clear
    }
    // 把背景交给系统底板的皮肤（「原生」、「跟随系统」及启用系统透底的自定义模板）始终优先返回几乎透明的
    // `nativeBackgroundFill`，避免被自定义设计分支盖上一层 0.6 透明度的色条；同时留 1% 填充维持触摸命中（#10173）。
    if skin.drawsNativeBackground { return skin.nativeBackgroundFill }
    if skin.design != nil { return skin.keyBackground.withAlphaComponent(0.6) }
    return .clear
  }

  /// 给键盘换上 `KeyboardTheme.current`。`onlyIfChanged` 时（每次出现由 `viewWillAppear` 调用），皮肤和 trait 都与上一次换装相同、也没有按键在窗口外建过，就跳过重画背景、重走整棵按键树重设每个按键的配置这些重活；按键状态相关的更新（回车、方案键、工具栏、候选条）照常做。视图不在窗口里时只看皮肤：trait 还没定，在窗口外走的一遍也只会留下标记让 `viewIsAppearing` 再走一遍，这两项交给它判断。`recolorBuiltKeys` 为 false 时（仅 `viewDidLoad` 刚建完按键调用）跳过对刚建按键的重复重涂，避免冷启动首帧前整棵树走两遍。
  private func applyKeyboardSkin(onlyIfChanged: Bool = false, recolorBuiltKeys: Bool = true) {
    isApplyingKeyboardSkin = true
    defer { isApplyingKeyboardSkin = false }
    let skin = activeSkin
    let lokeyVisual = usesLokeyKeycapStyle
    let reskinsKeys = !onlyIfChanged || appliedKeySkin != skin || appliedLokeyKeycapStyle != lokeyVisual
      || (view.window != nil && (keySkinNeedsWindowPass || appliedKeySkinTraits != traitCollection))
    let latestSelectionConfig = resolvedCandidateSelectionConfig(for: skin)
    if latestSelectionConfig != candidateSelectionConfig {
      candidateSelectionConfig = latestSelectionConfig
    }
    if reskinsKeys {
      handwritingView?.canvas.setNeedsDisplay()
      replyModel.objectWillChange.send()
    }
    candidatePalette = currentCandidatePalette()
    refreshCandidatePalette()
    candidateButtonStyleRevision &+= 1
    if reskinsKeys {
      recolorKeys(skin, recolorTree: recolorBuiltKeys)
      applyLayoutPreferences()
      applyCandidateGlossLayout()
      updatePreferredKeyboardHeight()
    }
    styleReturnKey()
    styleShiftKeys()
    updateLanguageModeButton()
    updateSchemeButton()
    updateShortcutButtons()
    renderCandidateStrip()
    updateSpellingStrip()
    updateSpaceKeyTitle()
    exitLocalModeButton.configuration?.baseForegroundColor = candidatePalette?.accent ?? skin.accent
    preeditButton.configuration?.baseForegroundColor = candidatePalette?.preeditText ?? candidatePalette?.secondary ?? skin.secondary
    expandCandidatesButton.configuration?.baseForegroundColor = candidatePalette?.secondary ?? skin.secondary
    closePredictionButton.configuration?.baseForegroundColor = candidatePalette?.secondary ?? skin.secondary
    expandDivider.backgroundColor = skin.hairline
    adjustOverlay?.apply(skin: skin)
    oneHandGutter.apply(skin: skin)
    voicePanel?.apply(skin: skin)
    for (_, _, hint, corner) in letterButtons {
      hint.textColor = skin.accent
      corner.textColor = skin.secondary
    }
    view.tintColor = skin.accent
    applyCandidateAppearance()
  }

  /// 换装里的重活：键盘背景、整棵按键树和回车键的配置。每个按键重设一遍配置，设计皮肤还要重画每个按键表面，键盘图片或花纹的背景整块重画。
  private func recolorKeys(_ skin: KeyboardTheme, recolorTree: Bool = true) {
    let lokeyVisual = usesLokeyKeycapStyle
    // 把背景交给系统底板时不是完全透明，而是铺一层几乎看不出的 `nativeBackgroundFill`，按键之间的空白也带内容（#10173）。只铺这一层不够：#7682 里背后不透明的根视图没让透明按钮收到触摸，所以面板、网格、格子和候选栏各自也铺一层，见 `nativeBackgroundFill`。
    view.backgroundColor = skin.drawsNativeBackground ? .clear : skin.background
    skinBackdrop.skin = skin
    // 只在这里改，不改 KeyboardSkinBackgroundView：App 里的皮肤预览背后没有系统底板。底板关了交互，它这一层对系统命中是否有用不确定，铺上只是多一层保险，也是键盘自己的底色。
    if skin.drawsNativeBackground { skinBackdrop.backgroundColor = skin.nativeBackgroundFill }
    // 候选在这个滚动视图里左右滑；原生皮肤下它自己也带一层内容，从候选之间的空白起手的滑动才有收触摸的视图。
    candidateScrollView.backgroundColor = .clear
    if recolorTree {
      let lokeyFill = lokeyVisual ? LokeyVisualStyle.keyFill.resolvedColor(with: traitCollection) : nil
      func recolor(_ node: UIView) {
        // 原生九键按钮由下方 `iosNativeNineKeyView?.applyTheme(skin)` 统一单层绘制，跳过此处避免叠加 `SkinKeySurfaceView` 产生双层边缘重影。
        if let nativeNineKey = iosNativeNineKeyView, node === nativeNineKey { return }
        if let button = node as? UIButton, var configuration = button.configuration {
          if configuration.background.customView is SkinKeySurfaceView || (configuration.background.backgroundColor?.cgColor.alpha ?? 0) > 0 {
            if let lokeyFill {
              configuration.background.backgroundColor = lokeyFill
              configuration.baseForegroundColor = LokeyVisualStyle.foreground
            } else {
              configuration.background.backgroundColor = (button as? KeyboardKeyButton)?.isFunctionKey == true
                ? skin.functionKeyBackground.resolvedColor(with: traitCollection) : skin.keyBackground.resolvedColor(with: traitCollection)
              configuration.baseForegroundColor = skin.keyForeground
            }
          }
          // 只有真正画出来的描边才换成强调色。iOS 27 起每个按钮配置默认带一条透明的 1pt 描边，只看宽度会给拼写和展开箭头加上描边，而设计稿里这两者都不带边框。
          if !lokeyVisual, configuration.background.strokeWidth > 0, (configuration.background.strokeColor?.cgColor.alpha ?? 0) > 0 {
            configuration.background.strokeColor = skin.accent.withAlphaComponent(0.3)
          }
          button.configuration = configuration
          if let color = configuration.background.backgroundColor, color.cgColor.alpha > 0 { decorateKey(button) }
        }
        if node.accessibilityIdentifier == "nineKeySidebar" || node.accessibilityIdentifier == "candidateStrip" {
          node.backgroundColor = node.accessibilityIdentifier == "candidateStrip"
            ? currentStripBackground(skin)
            : skin.opaqueKeyBackground.withAlphaComponent(0.6)
        }
        if let label = node as? UILabel, label.accessibilityIdentifier == "keyNumberHint" { label.textColor = skin.secondary }
        node.subviews.forEach { recolor($0) }
      }
      recolor(view)
    } else {
      compositionContainer?.backgroundColor = currentStripBackground(skin)
      nineKeySidebarView?.backgroundColor = skin.opaqueKeyBackground.withAlphaComponent(0.6)
    }
    iosNativeNineKeyView?.applyTheme(skin)
    if skin.design != nil {
      for enter in returnKeys {
        // 原生九键回车已由上方 `iosNativeNineKeyView?.applyTheme(skin)` 统一单层渲染，避免叠加 `SkinKeySurfaceView`。
        if enter === iosNativeNineKeyView?.returnButton { continue }
        guard var configuration = enter.configuration else { continue }
        configuration.background.backgroundColor = skin.actionBackground
        configuration.baseForegroundColor = skin.actionForeground
        enter.configuration = configuration
        decorateKey(enter)
      }
    } else {
      styleReturnKey()
      for enter in returnKeys {
        if enter === iosNativeNineKeyView?.returnButton { continue }
        decorateKey(enter)
      }
    }
    appliedKeySkin = skin
    appliedKeySkinTraits = traitCollection
    appliedLokeyKeycapStyle = lokeyVisual
    // 在窗口外走完的这一遍，阴影色仍按默认外观解析，下一次出现还要再走。
    keySkinNeedsWindowPass = view.window == nil
    // 在设备上确认出现时重走按键树的次数：皮肤没变时再出现应当一行都没有。
    DiagnosticLog.shared.write("keys_reskinned in_window=\(keySkinNeedsWindowPass ? 0 : 1)")
  }

  /// 键盘画在深色下：「键盘明暗」设成深色，或者跟随时宿主是深色。
  private var drawsDark: Bool { traitCollection.userInterfaceStyle == .dark }

  /// Draw the keyboard and its panels in the light or dark form the shared themes ask for (see KeyboardAppearancePreference). A changed style reaches `traitCollectionDidChange`, which redraws the skin.
  private func applyKeyboardAppearance() {
    let preferences = session.sharedPreferences
    // 明暗只由「键盘明暗」决定，主题不再把键盘拉到自己的明暗：属于另一种明暗的主题在这里按跟随系统画（`KeyboardTheme.reload(_:dark:)`），所以 `traitCollection` 始终是键盘真正的明暗。
    let keyboard = KeyboardAppearancePreference.style(KeyboardAppearancePreference.keyboardKey, in: preferences)
    if overrideUserInterfaceStyle != keyboard { overrideUserInterfaceStyle = keyboard }
    // 第一次出现时把键盘的明暗告诉 `KeyboardTheme`，之后的变化由 `traitCollectionDidChange` 跟上。明暗没变时不在这里重新解析，免得抢在 `synchronizeSharedTouchPreferences` 前面，让它以为皮肤没变而漏掉重画。
    if KeyboardTheme.mode != drawsDark { KeyboardTheme.reload(preferences, dark: drawsDark) }
    handwritingView?.overrideUserInterfaceStyle = KeyboardAppearancePreference.style(KeyboardAppearancePreference.handwritingKey, in: preferences)
    if let emojiPicker { applyEmojiPickerAppearance(emojiPicker) }
  }

  /// 默认从 App Group 读取；测试可在创建视图前注入独立的合成皮肤目录。
  var candidateSkinsRoot: URL? = ExternalCandidateSkin.defaultRoot

  private func currentCandidatePalette() -> CandidatePalette? {
    CandidatePalette.active(in: session.sharedPreferences, systemDark: drawsDark,
                            skinsRoot: candidateSkinsRoot, canvasPanelDrawn: candidateCanvasSkin?.panelLoaded == true)
  }

  /// 候选主题独立决定明暗；资源只在主题、模式或清单变化时重载，异步旧结果不能覆盖新选择。
  private func refreshCandidatePalette() {
    let preferences = session.sharedPreferences
    let dark = CandidatePalette.isDark(candidateTheme: preferences?["candidate_theme"] as? String,
                                       appMode: preferences?["theme"] as? String, systemDark: drawsDark)
    let resolved = CandidatePalette.followsDesktop ? CandidatePalette.resolveTheme(preferences, systemDark: drawsDark, skinsRoot: candidateSkinsRoot) : nil
    let id = resolved?.candidateSkin
    let root = candidateSkinsRoot
    var custom = GlobalThemePreference.customTheme(in: preferences)
    custom.removeValue(forKey: "keyboard")
    var request: [String: Any] = ["enabled": CandidatePalette.followsDesktop, "dark": dark,
      "theme": GlobalThemePreference.theme(in: preferences), "custom": custom]
    if let root { request["skins_root"] = root.path }
    if let id, let root {
      let manifest = root.appendingPathComponent(id).appendingPathComponent("skin.toml")
      let attributes = try? FileManager.default.attributesOfItem(atPath: manifest.path)
      request["manifest_time"] = (attributes?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
      request["manifest_size"] = attributes?[.size] as? NSNumber ?? 0
    }
    let key = try? JSONSerialization.data(withJSONObject: request, options: .sortedKeys)
    if key != candidateCanvasRequestKey {
      candidateCanvasEpoch &+= 1
      let epoch = candidateCanvasEpoch
      candidateCanvasRequestKey = key
      candidateCanvasSkin = nil
      if let id, let root {
        Self.candidateCanvasQueue.async { [weak self] in
          let assets = autoreleasepool { ExternalCandidateSkin.canvas(id, dark: dark, root: root) }
          DispatchQueue.main.async { [weak self] in
            guard let self, candidateCanvasEpoch == epoch, CandidatePalette.followsDesktop else { return }
            candidateCanvasSkin = assets
            candidatePalette = currentCandidatePalette()
            applyCandidateAppearance()
          }
        }
      }
    }
    let palette = currentCandidatePalette()
    guard palette != candidatePalette || compositionContainer?.canvas != candidateCanvasSkin else { return }
    candidatePalette = palette
    applyCandidateAppearance()
  }

  private func applyCandidateAppearance() {
    candidateButtonStyleRevision &+= 1
    candidateStack.spacing = candidatePalette?.layout?.horizontalGap(fontSize: Self.candidateChipFontSize * candidateFontScale) ?? 6
    let skin = activeSkin
    compositionContainer?.canvas = candidateCanvasSkin
    updateCandidateCanvasMetrics()
    compositionContainer?.backgroundColor = currentStripBackground(skin)
    candidatePanel?.applyAppearance(palette: candidatePalette, canvas: candidateCanvasSkin)
    candidatePanel?.canvasVisible = candidateCanvasActive
    exitLocalModeButton.configuration?.baseForegroundColor = candidatePalette?.accent ?? skin.accent
    preeditButton.configuration?.baseForegroundColor = candidatePalette?.preeditText ?? candidatePalette?.secondary ?? skin.secondary
    expandCandidatesButton.configuration?.baseForegroundColor = candidatePalette?.secondary ?? skin.secondary
    closePredictionButton.configuration?.baseForegroundColor = candidatePalette?.secondary ?? skin.secondary
    renderCandidateStrip()
  }

  private func updateCandidateCanvasMetrics() {
    let readingHeight = Self.readingRowHeight(preeditScale: preeditFontScale, barScale: candidateBarScale)
    // 皮肤只占原行高里可让出的 10pt；内容区同时保留缩放后的触控下限和可见按钮的实际行高，避免双行文字或字体回退撑出首选高亮。
    let textHeight = max(candidateStrip.naturalContentHeight, Self.candidateChipMinimumSize.height * candidateBarScale,
      Self.candidateRowHeight(candidateScale: candidateFontScale, glossed: glossLineCount > 0, barScale: candidateBarScale)
      + Self.glossHeight(lines: glossLineCount - 1, barScale: candidateBarScale) - 10 * candidateBarScale)
    let gap = separateReadingRow ? min(candidateCanvasSkin?.lineGap ?? 0, max(0, shownTopRowHeight - readingHeight - textHeight)) : 0
    compositionContainer?.minimumContentHeight = textHeight + (separateReadingRow ? readingHeight + gap : 0)
    candidatePreeditGapConstraint?.constant = gap
    readingRow.hitBottomExtension = gap
    compositionContainer?.setNeedsLayout()
  }

  private func refreshTraits(_ previousTraitCollection: UITraitCollection) {
    if isViewLoaded, actionRow != nil,
       previousTraitCollection.userInterfaceStyle != traitCollection.userInterfaceStyle {
      // 明暗变了，实际生效的主题可能跟着变：所选主题属于另一种明暗时换成跟随系统，切回来时换回所选主题。
      KeyboardTheme.reload(session.sharedPreferences, dark: drawsDark, force: true)
      applyKeyboardSkin(onlyIfChanged: false)
      view.setNeedsDisplay()
      // 键盘的明暗变了，表情面板是否与它一致也要重新判断。
      if let emojiPicker { applyEmojiPickerAppearance(emojiPicker) }
    }
    // iPad 键盘停靠状态变化会改变宽度类别，需要重新计算布局。
    if isViewLoaded, actionRow != nil,
       previousTraitCollection.horizontalSizeClass != traitCollection.horizontalSizeClass {
      updateKeyboardLayoutIfNeeded()
      // 设备形态也决定同步的候选字号上限。
      applyCandidateGlossLayout()
    }
  }

  /// iPad 旋转时 size class 不变，trait 观察器不会被叫到；转完再核对一次分离式键盘（viewDidLayoutSubviews 通常已经处理过）。
  override func viewWillTransition(to size: CGSize, with coordinator: UIViewControllerTransitionCoordinator) {
    super.viewWillTransition(to: size, with: coordinator)
    topBandCoordinator?.isTransitioningSize = true
    coordinator.animate(alongsideTransition: nil) { [weak self] _ in
      guard let self else { return }
      self.topBandCoordinator?.isTransitioningSize = false
      updateKeyboardLayoutIfNeeded()
      updateSplitKeyboardIfNeeded()
      closePickerBuiltForOtherOrientation()
    }
  }

  /// 输入方式和功能面板按打开时的横竖屏定首选行数（`KeyboardPagedGridView.pickerRows`）。网格按真实高度缩放、转屏后也不会溢出，但横屏打开的两行面板转回竖屏仍只排两行，所以转屏后首选行数不再相同时关掉面板，再打开就按新方向排。
  private func closePickerBuiltForOtherOrientation() {
    guard morePicker != nil || schemePicker != nil else { return }
    let rows = { KeyboardPagedGridView.pickerRows(formFactor: self.formFactor, landscape: $0) }
    if rows(pickerLandscape) != rows(isLandscape) { closeKeyboardPicker() }
  }

  /// 按当前的按键音开关、完全访问和共享偏好（`plugins.key_sound.pack`）决定要加载哪个音效包。同一个包不会重新加载，所以键盘每次出现、偏好每次重读之后都调用。
  private func synchronizeKeySoundPack() {
    let preferences = session.sharedPreferences
    wantedKeySoundPack = KeySoundPackPolicy.wantedPack(
      soundEnabled: KeyboardFeedbackPreference.soundEnabled, fullAccess: hasFullAccess, preferences: preferences)
    keySounds.want(wantedKeySoundPack)
  }

  @objc private func prepareKeyFeedback() {
    lastKeyTouchTime = ProcessInfo.processInfo.systemUptime
    if hapticsEnabled { keyFeedback.prepare() }
  }

  /// 键盘按键（`makeKey`、`makeIconKey` 造的键）按下的那一刻就出按键音、振动，与系统键盘一样（#10768）；原来要等松手时的动作才发，开着振动打字会觉得按下去有延迟。按键记下这次已经反馈过，松手时动作里的 `playInputClick` 就不再重复。在滚得动的容器里的键按下可能是在开始滚动，仍由松手时的动作反馈。`prepareKeyFeedback` 不改：候选词块和候选栏的几个按钮也挂着它，它们按下时只预热，候选栏一滑就振不对。
  @objc private func keyPressFeedback(_ sender: UIButton) {
    guard let key = sender as? KeyboardKeyButton, key.beginPressFeedback() else { return }
    emitKeyFeedback(key.pressSoundClass)
  }

  /// 动作里的按键反馈。这一下所属的按下已经反馈过（`KeyboardKeyButton.releasing`）时不出声，没有经过按下的激活（候选、面板、`sendActions`、读屏）照常出声。
  private func playInputClick(_ keyClass: KeySoundClass = .standard) {
    guard !KeyboardKeyButton.releasingPressThatFedBack else { return }
    emitKeyFeedback(keyClass)
  }

  /// 按键音按 `KeySoundPackPolicy.playback` 出声：有完全访问、选中的包已经加载好时播包里这一类按键的样本（旋律包按音序逐音变调），密码框里一律统一普通键且不推进旋律；否则退回系统按键声。开着振动时同时振一下。
  private func emitKeyFeedback(_ keyClass: KeySoundClass) {
    if let wantedKeySoundPack, keySounds.loaded == nil {
      keySounds.want(wantedKeySoundPack)
    }
    // 普通键在非旋律包时密码框里外播同一个样本；空格/回车/退格与旋律包需检查密码框防泄密。
    let secure = (keyClass != .standard || keySounds.loaded?.isMelody == true) && isCredentialField
    let playback = KeySoundPackPolicy.playback(
      soundEnabled: soundEnabled, wanted: wantedKeySoundPack, loaded: keySounds.loaded,
      keyClass: keyClass, secure: secure)
    switch playback {
    case .silent: break
    case .system: UIDevice.current.playInputClick()
    case .sample:
      if !keySounds.play(keyClass: keyClass, secure: secure, tuning: keySoundTuning) {
        UIDevice.current.playInputClick()
      }
    }
    if hapticsEnabled {
      let profile = hapticProfile
      if !hapticsEngine.play(profile: profile, event: .key(keyClass)) {
        triggerFallbackImpact(profile: profile)
      }
    }
  }
}

