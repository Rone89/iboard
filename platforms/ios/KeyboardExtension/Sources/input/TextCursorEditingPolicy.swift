import CoreGraphics
import Foundation

/// 文本编辑模式与空格 2D 光标控制使用的纯函数偏移算法：
/// 面向 `UITextDocumentProxy.adjustTextPosition(byCharacterOffset:)`，支持显式换行精确列对齐与无换行长段视觉步进。
enum TextCursorEditingPolicy {
  /// 文本无显式 `\n` 换行时，上下方向键回退的估算视觉行宽（按常见中文/混排单行字数取保守值）。
  static let defaultFallbackLineWidth = 22

  /// 计算跳到当前行首所需的负字符偏移（已在行首时返回 `0`）。
  static func lineStartOffset(beforeCursor: String) -> Int {
    guard !beforeCursor.isEmpty else { return 0 }
    if let newline = beforeCursor.lastIndex(of: "\n") {
      let afterNewline = beforeCursor.index(after: newline)
      let distance = beforeCursor[afterNewline...].count
      return -distance
    }
    return -beforeCursor.count
  }

  /// 计算跳到当前行尾所需的正字符偏移（已在行尾时返回 `0`）。
  static func lineEndOffset(afterCursor: String) -> Int {
    guard !afterCursor.isEmpty else { return 0 }
    if let newline = afterCursor.firstIndex(of: "\n") {
      return afterCursor[..<newline].count
    }
    return afterCursor.count
  }

  /// 计算光标上移一行所需的负字符偏移；存在 `\n` 时按当前列号精确对齐上一行，无换行时按视觉行宽回退。
  static func moveUpOffset(beforeCursor: String, fallbackLineWidth: Int = defaultFallbackLineWidth) -> Int {
    guard !beforeCursor.isEmpty else { return 0 }
    guard let lastNewline = beforeCursor.lastIndex(of: "\n") else {
      let step = max(1, fallbackLineWidth)
      return -min(beforeCursor.count, step)
    }
    let afterLastNewline = beforeCursor.index(after: lastNewline)
    let currentColumn = beforeCursor[afterLastNewline...].count
    let beforeLastNewline = beforeCursor[..<lastNewline]
    let prevLineStart: String.Index
    if let prevNewline = beforeLastNewline.lastIndex(of: "\n") {
      prevLineStart = beforeLastNewline.index(after: prevNewline)
    } else {
      prevLineStart = beforeLastNewline.startIndex
    }
    let prevLineLength = beforeLastNewline[prevLineStart...].count
    let targetColumn = min(currentColumn, prevLineLength)
    return -(currentColumn + 1 + (prevLineLength - targetColumn))
  }

  /// 计算光标下移一行所需的正字符偏移；存在 `\n` 时按当前列号精确对齐下一行，无换行时按视觉行宽前进。
  static func moveDownOffset(
    beforeCursor: String,
    afterCursor: String,
    fallbackLineWidth: Int = defaultFallbackLineWidth
  ) -> Int {
    guard !afterCursor.isEmpty else { return 0 }
    let currentColumn: Int
    if let lastNewline = beforeCursor.lastIndex(of: "\n") {
      currentColumn = beforeCursor[beforeCursor.index(after: lastNewline)...].count
    } else {
      currentColumn = beforeCursor.count
    }
    guard let nextNewline = afterCursor.firstIndex(of: "\n") else {
      let step = max(1, fallbackLineWidth)
      return min(afterCursor.count, step)
    }
    let remainingInCurrentLine = afterCursor[..<nextNewline].count
    let nextLineStart = afterCursor.index(after: nextNewline)
    let nextLineRest = afterCursor[nextLineStart...]
    let nextLineLength: Int
    if let followingNewline = nextLineRest.firstIndex(of: "\n") {
      nextLineLength = nextLineRest[..<followingNewline].count
    } else {
      nextLineLength = nextLineRest.count
    }
    let targetColumn = min(currentColumn, nextLineLength)
    return remainingInCurrentLine + 1 + targetColumn
  }
}

/// 空格键二维光标垂直步进器：配合水平 `SpaceCursorMovement` 工作。
/// 只有纵向位移超过防抖门限（默认 `28pt`）后才解除纵向锁定，避免水平横滑时拇指轻微上下抖动导致误跳行。
struct SpaceCursorVerticalStepper {
  static let activationThreshold: CGFloat = 28
  static let baseStepDistance: CGFloat = 26
  static let minimumStepDistance: CGFloat = 18
  static let maximumStepDistance: CGFloat = 36

  private var originY: CGFloat = 0
  private var previousY: CGFloat = 0
  private var remainderY: CGFloat = 0
  private var stepDistance: CGFloat = SpaceCursorVerticalStepper.baseStepDistance
  private var unlocked = false
  private var document: UUID?

  var isActive: Bool { document != nil }

  static func stepDistance(forSensitivity sensitivity: Double) -> CGFloat {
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

  mutating func begin(at y: CGFloat, document: UUID, sensitivity: Double = 1.0) {
    guard y.isFinite else { cancel(); return }
    self.document = document
    originY = y
    previousY = y
    remainderY = 0
    unlocked = false
    stepDistance = Self.stepDistance(forSensitivity: sensitivity)
  }

  /// 返回本次需要上下移动的行数（负数向上，正数向下）。
  mutating func advance(to y: CGFloat, document: UUID) -> Int {
    guard self.document == document, y.isFinite else { cancel(); return 0 }
    guard abs(y - previousY) <= 4096 else { cancel(); return 0 }
    if !unlocked {
      let totalDY = y - originY
      guard abs(totalDY) >= Self.activationThreshold else {
        previousY = y
        return 0
      }
      unlocked = true
      // 跨过防抖门限时立即给出首步方向反馈，再从当前位置继续累积。
      previousY = y
      remainderY = 0
      return totalDY < 0 ? -1 : 1
    }
    remainderY += y - previousY
    previousY = y
    let steps = Int(remainderY / stepDistance)
    remainderY -= CGFloat(steps) * stepDistance
    return steps
  }

  mutating func cancel() {
    document = nil
    originY = 0
    previousY = 0
    remainderY = 0
    unlocked = false
    stepDistance = Self.baseStepDistance
  }
}
