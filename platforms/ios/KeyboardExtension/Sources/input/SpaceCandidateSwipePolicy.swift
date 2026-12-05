import CoreGraphics
import Foundation

/// 空格键切候选词与九键「选拼音」键切候选拼音共用的横向步进累加器。
/// 独立封装位移累加、反向抵消与异常跳点保护，避免向巨型视图控制器堆叠手势计算逻辑。
struct SpaceCandidateSwipeStepper {
  let baseStepDistance: CGFloat
  let minimumStepDistance: CGFloat
  let maximumStepDistance: CGFloat

  private var previous: CGFloat = 0
  private var remainder: CGFloat = 0
  private var stepDistance: CGFloat
  private(set) var isActive = false
  private(set) var didStep = false

  init(
    baseStepDistance: CGFloat = SpaceCandidateSwipePolicy.candidateStepDistance,
    minimumStepDistance: CGFloat = 16,
    maximumStepDistance: CGFloat = 36
  ) {
    self.baseStepDistance = baseStepDistance
    self.minimumStepDistance = minimumStepDistance
    self.maximumStepDistance = maximumStepDistance
    self.stepDistance = baseStepDistance
  }

  /// 按用户「光标滑动灵敏度」（`0.6x–1.8x`）换算单步切换距离。
  func resolvedStepDistance(forSensitivity sensitivity: Double) -> CGFloat {
    let clamped: Double
    if sensitivity.isFinite {
      clamped = min(
        KeyboardLayoutPreference.spaceCursorSensitivityRange.upperBound,
        max(KeyboardLayoutPreference.spaceCursorSensitivityRange.lowerBound, sensitivity)
      )
    } else {
      clamped = 1.0
    }
    return min(maximumStepDistance, max(minimumStepDistance, baseStepDistance / CGFloat(clamped)))
  }

  mutating func begin(at translation: CGFloat, sensitivity: Double = 1.0) {
    guard translation.isFinite else {
      cancel()
      return
    }
    isActive = true
    didStep = false
    previous = translation
    remainder = 0
    stepDistance = resolvedStepDistance(forSensitivity: sensitivity)
  }

  mutating func advance(to translation: CGFloat) -> Int {
    guard isActive, translation.isFinite else {
      cancel()
      return 0
    }
    let delta = translation - previous
    guard abs(delta) <= 4096 else {
      cancel()
      return 0
    }
    // 反向拖动时立即清零此前残留的反方向余量，避免滑过头往回微调时出现额外的死区延迟。
    if (delta > 0 && remainder < 0) || (delta < 0 && remainder > 0) {
      remainder = 0
    }
    remainder += delta
    previous = translation
    let steps = Int(remainder / stepDistance)
    remainder -= CGFloat(steps) * stepDistance
    if steps != 0 {
      didStep = true
    }
    return steps
  }

  mutating func cancel() {
    isActive = false
    didStep = false
    previous = 0
    remainder = 0
    stepDistance = baseStepDistance
  }
}

/// 26 键/九键左右滑空格切候选词与九键左右滑「选拼音」切候选拼音的纯规则。
enum SpaceCandidateSwipePolicy {
  /// 空格切候选词基准步距（`1.0x` 灵敏度下每 `24pt` 切换一个候选）。
  static let candidateStepDistance: CGFloat = 24
  /// 九键「选拼音」切候选拼音基准步距（`1.0x` 灵敏度下每 `22pt` 切换一个拼音）。
  static let spellingStepDistance: CGFloat = 22

  /// 判定当前空格横滑是否应进入「切换候选词」而非「移动光标」模式。
  static func canSwipeSpaceCandidates(
    enabled: Bool,
    supportsLayout: Bool,
    panelOpen: Bool,
    candidateCount: Int
  ) -> Bool {
    enabled && supportsLayout && !panelOpen && candidateCount >= 2
  }

  /// 按横向步进计算新的候选词高亮下标（两端夹紧在 `0 ..< count`，不越界也不意外回绕）。
  static func steppedCandidateIndex(current: Int?, delta: Int, count: Int) -> Int? {
    guard count > 0, delta != 0 else { return nil }
    let base = min(count - 1, max(0, current ?? 0))
    return min(count - 1, max(0, base + delta))
  }

  /// 按横向步进计算新的九键候选拼音展示下标：
  /// - 尚未选中任何拼音（`current == nil`）时，右滑第 1 步落到第 0 项、继续右滑顺移；左滑安全落到第 0 项；
  /// - 已选中某项时，在 `0 ..< count` 内随左右方向平滑加减并两端夹紧。
  static func steppedSpellingIndex(current: Int?, delta: Int, count: Int) -> Int? {
    guard count > 0, delta != 0 else { return nil }
    guard let current else {
      if delta > 0 {
        return min(count - 1, delta - 1)
      }
      return 0
    }
    let clampedCurrent = min(count - 1, max(0, current))
    return min(count - 1, max(0, clampedCurrent + delta))
  }

  /// 判定九键点击「选拼音」键时是否应确认并锁定当前候选拼音以进入下一音节：
  /// - 仅在未锁定数字位数大于目标拼音占用位数（多音节，确认后仍有剩余按键待选）时返回目标项；
  /// - 若已滑选高亮某项（`currentDisplayed`），优先确认该项；否则优先匹配 `reading` 当前未锁定的首段音节，找不到时回退列表首项；
  /// - 单音节（确认后无剩余按键）返回 `nil`，避免点击误锁并收起拼音条。
  static func confirmMultiSyllableSpellingTarget(
    in displayedItems: [NineKeySpellingCyclePolicy.DisplayedItem],
    currentDisplayed: Int?,
    unlockedDigits: Int,
    lockedSegmentCount: Int,
    reading: String
  ) -> NineKeySpellingCyclePolicy.DisplayedItem? {
    guard !displayedItems.isEmpty, unlockedDigits > 1 else { return nil }
    let target: NineKeySpellingCyclePolicy.DisplayedItem?
    if let currentDisplayed, displayedItems.indices.contains(currentDisplayed) {
      target = displayedItems[currentDisplayed]
    } else {
      let readingSegments = reading
        .split(separator: "'", omittingEmptySubsequences: true)
        .map { $0.lowercased() }
      let leadingUnlocked: String? = lockedSegmentCount < readingSegments.count
        ? readingSegments[lockedSegmentCount]
        : nil
      if let leadingUnlocked,
         let matched = displayedItems.first(where: {
           $0.raw.lowercased() == leadingUnlocked || $0.title.lowercased() == leadingUnlocked
         }) {
        target = matched
      } else {
        target = displayedItems.first
      }
    }
    guard let target else { return nil }
    guard unlockedDigits > target.raw.utf8.count else { return nil }
    return target
  }
}
