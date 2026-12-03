import CoreGraphics
import Foundation

struct SpaceCursorMovement {
  static let baseStepDistance: CGFloat = 12
  static let minimumStepDistance: CGFloat = 6.5
  static let maximumStepDistance: CGFloat = 20

  private var previous: CGFloat = 0
  private var remainder: CGFloat = 0
  private var stepDistance: CGFloat = SpaceCursorMovement.baseStepDistance
  private var document: UUID?
  var isActive: Bool { document != nil }

  /// 根据用户设置的灵敏度倍率（`0.6x–1.8x`）换算单字符光标步距（默认 `1.0x → 12pt`）。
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

  mutating func begin(at translation: CGFloat, document: UUID, sensitivity: Double = 1.0) {
    guard translation.isFinite else { cancel(); return }
    self.document = document
    previous = translation
    remainder = 0
    stepDistance = Self.stepDistance(forSensitivity: sensitivity)
  }

  mutating func advance(to translation: CGFloat, document: UUID) -> Int {
    guard self.document == document, translation.isFinite else { cancel(); return 0 }
    // Ignore impossible jumps instead of converting unbounded input to an integer offset.
    guard abs(translation - previous) <= 4096 else { cancel(); return 0 }
    remainder += translation - previous
    previous = translation
    let steps = Int(remainder / stepDistance)
    remainder -= CGFloat(steps) * stepDistance
    return steps
  }

  /// A quick flick through the spelling jumps a syllable per step, as Ctrl+← / → does in the Windows composition; a slow drag still walks letter by letter, which is what fixing one mistyped letter needs.
  static let segmentVelocity: CGFloat = 900

  static func movesBySegment(velocity: CGFloat) -> Bool {
    velocity.isFinite && abs(velocity) >= segmentVelocity
  }

  mutating func cancel() {
    document = nil
    previous = 0
    remainder = 0
    stepDistance = Self.baseStepDistance
  }
}

/// 键盘区快速下滑收起键盘手势裁决策略（参考 Y 键盘 `boardSwipeDown`）：
/// 仅在无组字、非滑行、非光标拖动且向下速度/距离显著占优时触发，避免误抢下滑角标符号或垂直滑行轨迹。
enum BoardSwipeDismissPolicy {
  static let standardTriggerDistance: CGFloat = 56
  static let downwardSymbolGuardDistance: CGFloat = 80
  static let minimumDownwardVelocity: CGFloat = 520
  static let verticalDominanceRatio: CGFloat = 1.8

  static func shouldBegin(
    velocity: CGPoint,
    enabled: Bool,
    hasComposition: Bool,
    isGliding: Bool,
    isMovingCursor: Bool,
    isInLocalMode: Bool,
    hasHandwritingInk: Bool
  ) -> Bool {
    guard enabled, !hasComposition, !isGliding, !isMovingCursor, !isInLocalMode, !hasHandwritingInk else {
      return false
    }
    guard velocity.x.isFinite, velocity.y.isFinite, velocity.y >= minimumDownwardVelocity else {
      return false
    }
    return velocity.y >= abs(velocity.x) * verticalDominanceRatio
  }

  static func shouldDismiss(
    translation: CGPoint,
    velocity: CGPoint,
    downwardCornerSwipeActive: Bool
  ) -> Bool {
    guard translation.x.isFinite, translation.y.isFinite,
          velocity.x.isFinite, velocity.y.isFinite else { return false }
    let requiredDistance = downwardCornerSwipeActive ? downwardSymbolGuardDistance : standardTriggerDistance
    guard translation.y >= requiredDistance else { return false }
    guard translation.y >= abs(translation.x) * verticalDominanceRatio else { return false }
    return velocity.y >= minimumDownwardVelocity * 0.65 || translation.y >= requiredDistance + 24
  }
}
