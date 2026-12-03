import QuartzCore
import SwiftUI
import UIKit
import UIKit.UIGestureRecognizerSubclass

/// 二维震动手感调节板：纵向控制强度（5%–100%）、横向控制锐度（0%–100%），按 5% 步长量化并以 80ms 节流实时试震。
/// 底部附带多角色试震胶囊（字母 / 空格 / 退格 / 光标 / 滑删），方便直观对比「分键层次」与「段落双脉冲」的真实马达手感。
struct KeyboardHapticPadView: View {
  let profile: KeyboardHapticProfile
  let accentColor: Color
  let onDragFeel: (_ intensity: Double, _ sharpness: Double) -> Void
  let onCommitFeel: (_ intensity: Double, _ sharpness: Double) -> Void
  let onPreviewRole: (_ event: KeyboardHapticsEngine.EventKind) -> Void
  let onResetToPreset: () -> Void

  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @State private var isDragging = false
  @State private var lastPreviewTime: TimeInterval = -.infinity
  @State private var lastPreviewBucket: (intensity: Int, sharpness: Int)?

  /// 拖动时的实时试震最小间隔（80ms），兼顾跟手反馈与马达清晰度。
  static let previewThrottleInterval: TimeInterval = 0.08
  private static let padInset: CGFloat = 18

  private static let roleDemos: [(title: String, event: KeyboardHapticsEngine.EventKind, id: String)] = [
    ("字母", .key(.standard), "hapticRolePreview.standard"),
    ("空格", .key(.space), "hapticRolePreview.space"),
    ("退格", .key(.backspace), "hapticRolePreview.backspace"),
    ("光标", .cursorTick, "hapticRolePreview.cursor"),
    ("滑删", .swipeDelete, "hapticRolePreview.swipeDelete"),
  ]

  /// 将板内触摸点映射到 5% 量化的 `(intensity, sharpness)`：向右更脆（锐度增），向上更强（强度增）。
  static func feel(at location: CGPoint, in size: CGSize) -> (intensity: Double, sharpness: Double) {
    let usableWidth = max(1, size.width - padInset * 2)
    let usableHeight = max(1, size.height - padInset * 2)
    let normX = Double((location.x - padInset) / usableWidth)
    let normY = 1.0 - Double((location.y - padInset) / usableHeight)
    let sharpness = KeyboardHapticProfile.quantize(
      normX,
      min: KeyboardHapticProfile.minCustomSharpness,
      max: KeyboardHapticProfile.maxCustomSharpness
    )
    let intensity = KeyboardHapticProfile.quantize(
      normY,
      min: KeyboardHapticProfile.minCustomIntensity,
      max: KeyboardHapticProfile.maxCustomIntensity
    )
    return (intensity, sharpness)
  }

  /// 将 `(intensity, sharpness)` 反映射为板内绘制坐标。
  static func point(intensity: Double, sharpness: Double, in size: CGSize) -> CGPoint {
    let usableWidth = max(1, size.width - padInset * 2)
    let usableHeight = max(1, size.height - padInset * 2)
    let clampedS = min(1.0, max(0.0, sharpness))
    let clampedI = min(1.0, max(0.0, intensity))
    return CGPoint(
      x: padInset + CGFloat(clampedS) * usableWidth,
      y: padInset + CGFloat(1.0 - clampedI) * usableHeight
    )
  }

  /// 节流门控：桶位变化且距上次试震满 80ms（或首次按下）才触发试震。
  static func shouldTriggerLivePreview(
    bucket: (intensity: Int, sharpness: Int),
    lastBucket: (intensity: Int, sharpness: Int)?,
    now: TimeInterval,
    lastTime: TimeInterval,
    isInitialTouch: Bool
  ) -> Bool {
    if isInitialTouch { return true }
    if let lastBucket, lastBucket == bucket { return false }
    return now - lastTime >= previewThrottleInterval
  }

  private var intensityPercent: Int { Int((profile.effectiveIntensity * 100).rounded()) }
  private var sharpnessPercent: Int { Int((profile.effectiveSharpness * 100).rounded()) }

  private var statusSummary: String {
    if !profile.usesCoreHaptics {
      return "跟随系统 · 拖动即可自定义"
    }
    let mode = profile.customEnabled ? "自定义" : "预设「\(profile.strength.title)」"
    return "\(mode) · 强度 \(intensityPercent)% · 锐度 \(sharpnessPercent)%"
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      HStack(alignment: .firstTextBaseline, spacing: 8) {
        Text("手感调节板")
          .font(.system(size: 15, weight: .medium))
          .foregroundStyle(.primary)
        Spacer(minLength: 4)
        Text(statusSummary)
          .font(.system(size: 12, weight: .medium).monospacedDigit())
          .foregroundStyle(profile.usesCoreHaptics ? accentColor : MetasequoiaTheme.sub)
          .lineLimit(1)
          .minimumScaleFactor(0.85)
          .accessibilityIdentifier("keyboardHapticPadSummary")
        if profile.customEnabled {
          Button("还原预设") {
            onResetToPreset()
          }
          .font(.system(size: 12, weight: .medium))
          .foregroundStyle(MetasequoiaTheme.sub)
          .buttonStyle(.borderless)
          .accessibilityIdentifier("keyboardHapticPadReset")
        }
      }

      GeometryReader { proxy in
        let size = proxy.size
        let thumbPoint = Self.point(
          intensity: profile.effectiveIntensity,
          sharpness: profile.effectiveSharpness,
          in: size
        )
        ZStack {
          padSurface(size: size, thumbPoint: thumbPoint)
          HapticPadTouchOverlay(
            onBegan: { handleTouch(at: $0, in: size, phase: .began) },
            onChanged: { handleTouch(at: $0, in: size, phase: .changed) },
            onEnded: { handleTouch(at: $0, in: size, phase: .ended) }
          )
        }
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
          RoundedRectangle(cornerRadius: 16, style: .continuous)
            .strokeBorder(
              isDragging ? accentColor.opacity(0.65) : MetasequoiaTheme.hair,
              lineWidth: isDragging ? 1.25 : 0.75
            )
        )
      }
      .frame(height: 172)
      .accessibilityElement(children: .ignore)
      .accessibilityLabel("震动手感调节板")
      .accessibilityValue("强度 \(intensityPercent)%，锐度 \(sharpnessPercent)%")
      .accessibilityHint("上下滑动调节强度，左右滑动调节锐度")
      .accessibilityIdentifier("keyboardHapticPad")

      HStack(spacing: 6) {
        Text("试手感")
          .font(.system(size: 12))
          .foregroundStyle(MetasequoiaTheme.sub)
        ForEach(Self.roleDemos, id: \.id) { demo in
          Button {
            onPreviewRole(demo.event)
          } label: {
            Text(demo.title)
              .font(.system(size: 12, weight: .medium))
              .foregroundStyle(.primary)
              .frame(maxWidth: .infinity)
              .padding(.vertical, 6)
              .background(MetasequoiaTheme.accentSoft, in: Capsule())
          }
          .buttonStyle(.plain)
          .accessibilityIdentifier(demo.id)
        }
      }
    }
    .padding(.horizontal, 20)
    .padding(.vertical, 12)
  }

  private func padSurface(size: CGSize, thumbPoint: CGPoint) -> some View {
    ZStack {
      LinearGradient(
        colors: [
          MetasequoiaTheme.accentSoft.opacity(profile.usesCoreHaptics ? 0.55 : 0.25),
          MetasequoiaTheme.canvas.opacity(0.65),
        ],
        startPoint: .topTrailing,
        endPoint: .bottomLeading
      )

      // 4x4 细分网格与中心十字参考线。
      Canvas { context, canvasSize in
        let inset = Self.padInset
        let w = max(1, canvasSize.width - inset * 2)
        let h = max(1, canvasSize.height - inset * 2)
        for step in 1...3 {
          let ratio = CGFloat(step) / 4.0
          let x = inset + w * ratio
          let y = inset + h * ratio
          var vLine = Path()
          vLine.move(to: CGPoint(x: x, y: inset))
          vLine.addLine(to: CGPoint(x: x, y: canvasSize.height - inset))
          var hLine = Path()
          hLine.move(to: CGPoint(x: inset, y: y))
          hLine.addLine(to: CGPoint(x: canvasSize.width - inset, y: y))
          let alpha: Double = step == 2 ? 0.24 : 0.11
          context.stroke(vLine, with: .color(.secondary.opacity(alpha)), lineWidth: 0.75)
          context.stroke(hLine, with: .color(.secondary.opacity(alpha)), lineWidth: 0.75)
        }

        // 跟随触点的十字准星线。
        if profile.usesCoreHaptics {
          var crossX = Path()
          crossX.move(to: CGPoint(x: thumbPoint.x, y: inset))
          crossX.addLine(to: CGPoint(x: thumbPoint.x, y: canvasSize.height - inset))
          var crossY = Path()
          crossY.move(to: CGPoint(x: inset, y: thumbPoint.y))
          crossY.addLine(to: CGPoint(x: canvasSize.width - inset, y: thumbPoint.y))
          context.stroke(crossX, with: .color(accentColor.opacity(0.28)), lineWidth: 1)
          context.stroke(crossY, with: .color(accentColor.opacity(0.28)), lineWidth: 1)
        }
      }

      // 随触点移动的柔和光晕，强化手感反馈的空间对应。
      if profile.usesCoreHaptics {
        Circle()
          .fill(
            RadialGradient(
              colors: [
                accentColor.opacity(isDragging ? 0.34 : 0.22),
                accentColor.opacity(0),
              ],
              center: .center,
              startRadius: 2,
              endRadius: 56
            )
          )
          .frame(width: 112, height: 112)
          .position(thumbPoint)
          .allowsHitTesting(false)
      }

      // 轻/中/强预设参考锚点。
      ForEach([KeyboardHapticStrength.light, .medium, .strong], id: \.rawValue) { preset in
        let feel = preset.canonicalFeel
        let pos = Self.point(intensity: feel.intensity, sharpness: feel.sharpness, in: size)
        VStack(spacing: 1) {
          Circle()
            .fill(MetasequoiaTheme.sub.opacity(0.42))
            .frame(width: 5, height: 5)
          Text(preset.title)
            .font(.system(size: 9, weight: .medium))
            .foregroundStyle(MetasequoiaTheme.sub.opacity(0.7))
        }
        .position(x: pos.x, y: pos.y + 6)
        .allowsHitTesting(false)
      }

      // 四角手感象限提示。
      VStack {
        HStack {
          quadrantTag("厚重 · 强闷")
          Spacer()
          quadrantTag("硬朗 · 强脆")
        }
        Spacer()
        HStack {
          quadrantTag("轻闷 · 柔和")
          Spacer()
          quadrantTag("轻脆 · 利落")
        }
      }
      .padding(.horizontal, 10)
      .padding(.vertical, 8)
      .allowsHitTesting(false)

      // 轴向标尺文字。
      VStack {
        Text("↑ 强度")
          .font(.system(size: 10, weight: .medium))
          .foregroundStyle(MetasequoiaTheme.sub.opacity(0.65))
        Spacer()
        Text("← 柔和   锐度   清脆 →")
          .font(.system(size: 10, weight: .medium))
          .foregroundStyle(MetasequoiaTheme.sub.opacity(0.65))
      }
      .padding(.vertical, 6)
      .allowsHitTesting(false)

      // 当前手柄圆点。
      Circle()
        .fill(profile.usesCoreHaptics ? accentColor : MetasequoiaTheme.sub.opacity(0.55))
        .frame(width: isDragging ? 24 : 20, height: isDragging ? 24 : 20)
        .overlay(
          Circle()
            .strokeBorder(Color.white.opacity(0.92), lineWidth: 2.5)
        )
        .shadow(color: accentColor.opacity(isDragging ? 0.42 : 0.24), radius: isDragging ? 8 : 4, y: 2)
        .position(thumbPoint)
        .animation(reduceMotion ? nil : .spring(response: 0.18, dampingFraction: 0.78), value: isDragging)
        .allowsHitTesting(false)
    }
  }

  private func quadrantTag(_ text: String) -> some View {
    Text(text)
      .font(.system(size: 10))
      .foregroundStyle(MetasequoiaTheme.sub.opacity(0.65))
  }

  private enum TouchPhase { case began, changed, ended }

  private func handleTouch(at location: CGPoint, in size: CGSize, phase: TouchPhase) {
    let feel = Self.feel(at: location, in: size)
    let bucket = (
      intensity: KeyboardHapticProfile.quantizedBucket(feel.intensity),
      sharpness: KeyboardHapticProfile.quantizedBucket(feel.sharpness)
    )
    let now = CACurrentMediaTime()

    switch phase {
    case .began:
      isDragging = true
      onDragFeel(feel.intensity, feel.sharpness)
      lastPreviewTime = now
      lastPreviewBucket = bucket
      onPreviewRole(.key(.standard))

    case .changed:
      isDragging = true
      onDragFeel(feel.intensity, feel.sharpness)
      if Self.shouldTriggerLivePreview(
        bucket: bucket,
        lastBucket: lastPreviewBucket,
        now: now,
        lastTime: lastPreviewTime,
        isInitialTouch: false
      ) {
        lastPreviewTime = now
        lastPreviewBucket = bucket
        onPreviewRole(.key(.standard))
      }

    case .ended:
      isDragging = false
      onCommitFeel(feel.intensity, feel.sharpness)
    }
  }
}

/// 在外层 `ScrollView` 内立即独占手感板触摸事件，避免上下拖动调强度时被滚动视图抢走手势。
private struct HapticPadTouchOverlay: UIViewRepresentable {
  let onBegan: (CGPoint) -> Void
  let onChanged: (CGPoint) -> Void
  let onEnded: (CGPoint) -> Void

  func makeUIView(context: Context) -> TouchPadView {
    let view = TouchPadView()
    view.backgroundColor = .clear
    let recognizer = ImmediateClaimGestureRecognizer(
      target: context.coordinator,
      action: #selector(Coordinator.handle(_:))
    )
    recognizer.cancelsTouchesInView = true
    recognizer.delaysTouchesBegan = false
    recognizer.delaysTouchesEnded = false
    view.addGestureRecognizer(recognizer)
    return view
  }

  func updateUIView(_ uiView: TouchPadView, context: Context) {
    context.coordinator.onBegan = onBegan
    context.coordinator.onChanged = onChanged
    context.coordinator.onEnded = onEnded
  }

  func makeCoordinator() -> Coordinator {
    Coordinator(onBegan: onBegan, onChanged: onChanged, onEnded: onEnded)
  }

  final class TouchPadView: UIView {}

  final class Coordinator: NSObject {
    var onBegan: (CGPoint) -> Void
    var onChanged: (CGPoint) -> Void
    var onEnded: (CGPoint) -> Void

    init(
      onBegan: @escaping (CGPoint) -> Void,
      onChanged: @escaping (CGPoint) -> Void,
      onEnded: @escaping (CGPoint) -> Void
    ) {
      self.onBegan = onBegan
      self.onChanged = onChanged
      self.onEnded = onEnded
    }

    @objc func handle(_ recognizer: ImmediateClaimGestureRecognizer) {
      guard let view = recognizer.view else { return }
      let point = recognizer.location(in: view)
      switch recognizer.state {
      case .began:
        onBegan(point)
      case .changed:
        onChanged(point)
      case .ended, .cancelled, .failed:
        onEnded(point)
      default:
        break
      }
    }
  }
}

/// 落指瞬间即进入 `.began` 态的手势识别器，使父级 `UIScrollView` 立即让出纵向拖动控制权。
private final class ImmediateClaimGestureRecognizer: UIGestureRecognizer {
  override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
    super.touchesBegan(touches, with: event)
    if state == .possible { state = .began }
  }

  override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
    super.touchesMoved(touches, with: event)
    if state == .began || state == .changed { state = .changed }
  }

  override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
    super.touchesEnded(touches, with: event)
    if state == .began || state == .changed { state = .ended }
  }

  override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
    super.touchesCancelled(touches, with: event)
    state = .cancelled
  }

  override func canPrevent(_ preventedGestureRecognizer: UIGestureRecognizer) -> Bool {
    true
  }
}
