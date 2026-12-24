import CoreGraphics
import Foundation

/// 参照精确的滑行轨迹几何，1:1 复刻 Y 键盘的 `SwipeTrailView`（ZhiME 0.0.1）。
/// 本文件自 GlideKeyboard（MIT，Copyright (c) 2026 GlideKeyboard contributors）
/// 移植进 iBoard（GPLv3）；常量与构造步骤逐字来自对成品二进制的逆向转录，
/// 证据地址见 GlideKeyboard 的 docs/GLIDE_TRAIL_REFERENCE_AND_PLAN.md §1。
/// （2026-11-11 修正：边缘法线用**中心差分** p[next] − p[prev]，对应参照
/// `max(0, i-1)` 的索引掩码 0x1004847e8——最早的转录误读成前向差分，会把
/// 笔尖塌掉、弯道掏空；见该文档 §10。）
///
/// 纯显示用途，与 GlideTrailRenderer 一样不喂解码器：交给 Rust GlideBeam 的
/// 采样点仍是手势记录的那一份，本结构不参与。
///
/// 保留的参照特征：
/// - 尺寸是绝对点值，从不按键宽缩放；
/// - 不做曲线平滑：保留的采样点之间是直线段；
/// - 线性弧长收窄：尾端是尖（s = 0），到笔尖达到满宽 W，笔尖以半径 W/2 的
///   半圆帽封口；
/// - 少于两个点时不画（没有单点圆盘）。
struct SwipeTrailGeometry {
  /// 满生长时的带宽，单位点。参照：`fmov d1, #22`。
  static let maxWidth: CGFloat = 22
  /// 色带从 0 长到 `maxWidth` 经过的路径长度。
  static let growthLength: CGFloat = 40
  /// 弧长只保留最近的这一段。
  static let windowLength: CGFloat = 150
  /// 距上一个保留点小于该值的采样被丢弃。
  static let minSpacing: CGFloat = 2
  /// 法线分母的下限，守住退化的笔尖。
  static let normalEpsilon: CGFloat = 0.001
  /// 预测触点相对最后真实采样点的最大视觉超前距离（pt），避免急停或折返时笔尖过冲回弹。
  static let maxPredictedLead: CGFloat = 18
  /// 预测步进方向与真实移动方向的最小余弦（约 70°），过滤急转弯时的错误外推。
  static let predictedDirectionCosineThreshold: CGFloat = 0.35
  /// 允许输出预测超前的最小近期真实位移（pt），手指停驻时不外推。
  static let predictedMinimumMotionLength: CGFloat = 3
  /// 最后一步位移低于该值视为手指正在停驻，跳过预测超前。
  static let predictedStationaryStepThreshold: CGFloat = 0.5

  private(set) var points: [CGPoint] = []

  var isEmpty: Bool { points.isEmpty }
  var count: Int { points.count }

  mutating func reset() {
    points.removeAll(keepingCapacity: true)
  }

  /// 追加一个采样。参照丢弃与上一个保留点距离严格小于 `minSpacing` 的采样
  /// （恰好 2 会保留），然后裁剪弧长窗口。
  mutating func append(_ point: CGPoint) {
    guard point.x.isFinite, point.y.isFinite else { return }
    if let last = points.last {
      let distance = hypot(point.x - last.x, point.y - last.y)
      guard distance >= Self.minSpacing else { return }
    }
    points.append(point)
    trim()
  }

  /// 批量替换并仅在末尾裁剪一次弧长窗口，避免 120Hz 重画时逐点 `append` 引发的 O(K²) 头部搬移。
  mutating func replace(with incoming: [CGPoint]) {
    points.removeAll(keepingCapacity: true)
    let minSpacingSq = Self.minSpacing * Self.minSpacing
    for point in incoming {
      guard point.x.isFinite, point.y.isFinite else { continue }
      if let last = points.last {
        let dx = point.x - last.x
        let dy = point.y - last.y
        guard dx * dx + dy * dy >= minSpacingSq else { continue }
      }
      points.append(point)
    }
    trim()
  }

  /// 参照裁剪（0x1004845e4）：从最新点向前走、累加段长；第一个累计长度超过
  /// `windowLength` 的索引成为新起点。保留的路径因此不超过窗口；恰好等于
  /// 窗口的路径整体保留。
  private mutating func trim() {
    guard points.count >= 2 else { return }
    var cumulative: CGFloat = 0
    var index = points.count - 1
    while index >= 1 {
      let previous = points[index - 1]
      let current = points[index]
      cumulative += hypot(current.x - previous.x, current.y - previous.y)
      if cumulative > Self.windowLength {
        points.removeSubrange(0..<index)
        return
      }
      index -= 1
    }
  }

  /// 保留点的总弧长 L。
  var totalLength: CGFloat {
    guard points.count >= 2 else { return 0 }
    var length: CGFloat = 0
    for index in 1..<points.count {
      let previous = points[index - 1]
      let current = points[index]
      length += hypot(current.x - previous.x, current.y - previous.y)
    }
    return length
  }

  /// 当前带宽 W = min(L / 40, 1) × 22：随笔画生长，路径满 40pt 后稳定在
  /// 22pt。不随速度变化。
  var bandWidth: CGFloat {
    min(totalLength / Self.growthLength, 1) * Self.maxWidth
  }

  /// 每个保留点的累计弧位 s[i]，s[0] = 0。
  func arcPositions() -> [CGFloat] {
    var positions: [CGFloat] = []
    positions.reserveCapacity(points.count)
    var cumulative: CGFloat = 0
    for index in points.indices {
      if index > 0 {
        let previous = points[index - 1]
        let current = points[index]
        cumulative += hypot(current.x - previous.x, current.y - previous.y)
      }
      positions.append(cumulative)
    }
    return positions
  }

  /// 色带左右边缘。每点的半宽是 W × s[i] / L × 0.5（参照的运算次序）：从
  /// 尖尾（s = 0）到笔尖满宽的线性收窄。法线用中心差分
  /// p[min(i+1, n-1)] − p[max(0, i-1)]（参照 `0x1004847e8` 的索引掩码），
  /// 笔尖因此保持最后一段的方向、色带在该处达到满宽——下面的圆弧在那段
  /// 满宽上叠加圆形笔头。
  func edges() -> (left: [CGPoint], right: [CGPoint]) {
    let length = totalLength
    return edges(totalLength: length, width: min(length / Self.growthLength, 1) * Self.maxWidth)
  }

  private func edges(totalLength length: CGFloat, width: CGFloat) -> (left: [CGPoint], right: [CGPoint]) {
    let n = points.count
    guard n >= 2, length > 0 else { return ([], []) }
    var left: [CGPoint] = []
    var right: [CGPoint] = []
    left.reserveCapacity(n)
    right.reserveCapacity(n)
    var arc: CGFloat = 0
    for index in 0..<n {
      let current = points[index]
      if index > 0 {
        let previous = points[index - 1]
        arc += hypot(current.x - previous.x, current.y - previous.y)
      }
      let previous = points[max(0, index - 1)]
      let next = points[min(index + 1, n - 1)]
      let dx = next.x - previous.x
      let dy = next.y - previous.y
      let divisor = max(hypot(dx, dy), Self.normalEpsilon)
      let nx = -dy / divisor
      let ny = dx / divisor
      let half = width * arc / length * 0.5
      left.append(CGPoint(x: current.x + nx * half, y: current.y + ny * half))
      right.append(CGPoint(x: current.x - nx * half, y: current.y - ny * half))
    }
    return (left, right)
  }

  /// Chaikin 拐角平滑：保留首尾端点不变，将折线尖角切圆以消除急转弯棱角，供屏幕轨迹渲染使用。
  static func smoothed(_ points: [CGPoint], iterations: Int = 1) -> [CGPoint] {
    guard points.count >= 3, iterations > 0 else { return points }
    var current = points
    for _ in 0..<iterations {
      guard current.count >= 3 else { break }
      var next: [CGPoint] = [current[0]]
      next.reserveCapacity(current.count * 2)
      for index in 0..<(current.count - 1) {
        let a = current[index]
        let b = current[index + 1]
        if index > 0 {
          next.append(CGPoint(x: a.x * 0.75 + b.x * 0.25, y: a.y * 0.75 + b.y * 0.25))
        }
        if index < current.count - 2 {
          next.append(CGPoint(x: a.x * 0.25 + b.x * 0.75, y: a.y * 0.25 + b.y * 0.75))
        }
      }
      next.append(current[current.count - 1])
      current = next
    }
    return current
  }

  /// 对系统预测触点做距离上限裁剪与方向一致性过滤：
  /// - 保留顺畅滑行时 1–2 帧的视觉跟手超前（总计不超过 `maxDistance`）；
  /// - 手指停驻或最后一步几乎静止时不外推，消除急刹过冲；
  /// - 预测方向相对真实末端切向偏折超过约 70°（`cos < 0.35`）时截断，避免折返拐角冒出回勾尖刺。
  static func clampedPredictedPoints(
    _ predicted: [CGPoint],
    after realPoints: [CGPoint],
    maxDistance: CGFloat = maxPredictedLead
  ) -> [CGPoint] {
    guard !predicted.isEmpty, realPoints.count >= 2, maxDistance > 0 else { return [] }
    let anchor = realPoints[realPoints.count - 1]
    guard anchor.x.isFinite, anchor.y.isFinite else { return [] }

    let immediatePrev = realPoints[realPoints.count - 2]
    let immediateStep = hypot(anchor.x - immediatePrev.x, anchor.y - immediatePrev.y)
    guard immediateStep.isFinite, immediateStep >= Self.predictedStationaryStepThreshold else { return [] }

    var refIndex = realPoints.count - 2
    var vx = anchor.x - realPoints[refIndex].x
    var vy = anchor.y - realPoints[refIndex].y
    var vLen = hypot(vx, vy)
    while refIndex > 0, vLen < Self.predictedMinimumMotionLength {
      refIndex -= 1
      vx = anchor.x - realPoints[refIndex].x
      vy = anchor.y - realPoints[refIndex].y
      vLen = hypot(vx, vy)
    }
    guard vLen.isFinite, vLen >= Self.predictedMinimumMotionLength else { return [] }
    let headingX = vx / vLen
    let headingY = vy / vLen

    var result: [CGPoint] = []
    result.reserveCapacity(predicted.count)
    var cursor = anchor
    var remaining = maxDistance

    for candidate in predicted {
      guard candidate.x.isFinite, candidate.y.isFinite else { continue }
      let dx = candidate.x - cursor.x
      let dy = candidate.y - cursor.y
      let stepLen = hypot(dx, dy)
      guard stepLen >= 1.0 else { continue }
      let alignment = (dx * headingX + dy * headingY) / stepLen
      guard alignment >= Self.predictedDirectionCosineThreshold else { break }

      if stepLen <= remaining {
        result.append(candidate)
        cursor = candidate
        remaining -= stepLen
        if remaining < 1.0 { break }
      } else {
        let ratio = remaining / stepLen
        result.append(CGPoint(x: cursor.x + dx * ratio, y: cursor.y + dy * ratio))
        break
      }
    }
    return result
  }

  /// 填充的色带路径，构造步骤与参照的重画完全一致（0x1004846cc）：左边缘
  /// 尾→头、半圆笔帽、右边缘 头→尾、闭合。少于两个点（或零长度）时参照
  /// 不画，这里同样。
  func path() -> CGPath {
    let n = points.count
    guard n >= 2 else { return CGMutablePath() }
    let length = totalLength
    guard length > 0 else { return CGMutablePath() }
    let width = min(length / Self.growthLength, 1) * Self.maxWidth
    let (left, right) = edges(totalLength: length, width: width)
    let tip = points[n - 1]
    // θ 指向左边缘（中心差分法线 × W/2），θ+π 指向右边缘；圆弧在两者之间
    // 扫出圆形笔头。边缘已是满宽时弧的起止与边缘端点重合——没有连接弦。
    let theta = atan2(left[n - 1].y - tip.y, left[n - 1].x - tip.x)
    let path = CGMutablePath()
    path.addLines(between: left)
    path.addArc(center: tip, radius: width / 2,
                startAngle: theta, endAngle: theta + .pi, clockwise: true)
    // 直接倒序逐点写路径，避免每帧分配 `Array(right.reversed())`。
    for point in right.reversed() {
      path.addLine(to: point)
    }
    path.closeSubpath()
    return path
  }

  /// 生成供抬手淡出动画插值使用的「向笔尖收束」目标路径：
  /// 保持与 `path()` 完全相同的顶点个数与子路径拓扑（左边缘 `n` 点 + 笔尖半圆弧 + 右边缘 `n` 点），
  /// 将每个历史采样点向笔尖末尾按 `tailRetention` 比例平滑聚拢并收细带宽，使 `CABasicAnimation(keyPath: "path")` 能无跳变地画出彗星尾迹向落点收束消散的效果。
  func retractedPath(tailRetention: CGFloat = 0.28, widthScale: CGFloat = 0.45) -> CGPath {
    let n = points.count
    guard n >= 2 else { return CGMutablePath() }
    let fullLength = totalLength
    guard fullLength > 0 else { return CGMutablePath() }
    let clampedRetention = min(max(tailRetention, 0.08), 1.0)
    let tip = points[n - 1]
    var contracted = SwipeTrailGeometry()
    contracted.points = points.enumerated().map { index, point in
      let progress = CGFloat(index) / CGFloat(n - 1)
      let factor = 1.0 - clampedRetention * (1.0 - progress)
      return CGPoint(
        x: point.x + (tip.x - point.x) * factor,
        y: point.y + (tip.y - point.y) * factor
      )
    }
    let contractedLength = max(contracted.totalLength, Self.normalEpsilon)
    let baseWidth = min(fullLength / Self.growthLength, 1) * Self.maxWidth
    let width = max(baseWidth * min(max(widthScale, 0.15), 1.0), 2.0)
    let (left, right) = contracted.edges(totalLength: contractedLength, width: width)
    guard left.count == n, right.count == n else { return path() }
    let theta = atan2(left[n - 1].y - tip.y, left[n - 1].x - tip.x)
    let result = CGMutablePath()
    result.addLines(between: left)
    result.addArc(center: tip, radius: width / 2,
                  startAngle: theta, endAngle: theta + .pi, clockwise: true)
    for point in right.reversed() {
      result.addLine(to: point)
    }
    result.closeSubpath()
    return result
  }

  // MARK: - 120Hz ProMotion 液态丝带渲染管线（纯显示用途，绝不修改解码采样）

  /// 带硬件时间戳的显示采样点。
  struct TimedPoint: Equatable {
    let point: CGPoint
    let milliseconds: Double
  }

  /// 顺滑丝带的视觉与物理参数（对标 iOS 原生 QuickPath 120Hz 圆润饱满质感）。
  struct SmoothRibbonStyle: Equatable {
    /// 笔尖满宽（pt）：22pt 饱满圆润，贴合指腹视觉比例。
    var maxWidth: CGFloat = 22
    /// 尾端最小圆角半径（pt）：保持柔和圆润收尾，避免尖刺感。
    var tailMinRadius: CGFloat = 1.6
    /// 丝带从 0 长到满宽所需的路径弧长（pt）：更早达到饱满宽度。
    var growthLength: CGFloat = 34
    /// 丝带保留的最大弧长窗口（pt）。
    var maxArcLength: CGFloat = 175
    /// 轨迹点最大存活时长（ms）：降速或拐角驻留时，尾端沿原曲线顺滑追向笔尖。
    var lifetimeMs: Double = 210
    /// 中心线均匀弧长重采样步长（pt）。
    var resampleSpacing: CGFloat = 3.5
    /// 宽度收窄指数（<1 呈饱满圆润水滴状，中段更厚实顺滑）。
    var taperExponent: CGFloat = 0.85
    /// 抬手沿曲线收尾淡出总时长（秒）。
    var fadeDuration: CFTimeInterval = 0.18

    static let `default` = SmoothRibbonStyle()
  }

  /// 平滑 Hermite 插值 `smoothstep(edge0, edge1, x)`，避免硬阈值跳变。
  private static func smoothstep(_ edge0: CGFloat, _ edge1: CGFloat, _ x: CGFloat) -> CGFloat {
    guard edge1 > edge0 else { return x >= edge1 ? 1 : 0 }
    let t = min(max((x - edge0) / (edge1 - edge0), 0), 1)
    return t * t * (3 - 2 * t)
  }

  /// 从带时间戳的采样中按「弧长上限 + 存活时长」双重窗口截取连续尾迹，
  /// 并在截断处做精确子像素线性插值，彻底消除高速滑行时的尾部整点跳变。
  static func continuousWindow(
    from samples: [TimedPoint],
    nowMs: Double,
    maxArcLength: CGFloat = SmoothRibbonStyle.default.maxArcLength,
    maxAgeMs: Double = SmoothRibbonStyle.default.lifetimeMs
  ) -> [CGPoint] {
    guard samples.count >= 2, maxArcLength > 0, maxAgeMs > 0 else { return [] }
    guard let last = samples.last, last.point.x.isFinite, last.point.y.isFinite else { return [] }
    let cutoffMs = nowMs - maxAgeMs
    // 整条轨迹已超过存活时间：直接收净，避免驻留停手后残留死轨迹。
    if last.milliseconds <= cutoffMs { return [] }

    var reversed: [CGPoint] = [last.point]
    reversed.reserveCapacity(min(samples.count, 48))
    var accumulatedArc: CGFloat = 0
    var nextSample = last

    var index = samples.count - 2
    while index >= 0 {
      let prevSample = samples[index]
      guard prevSample.point.x.isFinite, prevSample.point.y.isFinite else {
        index -= 1
        continue
      }
      let dx = nextSample.point.x - prevSample.point.x
      let dy = nextSample.point.y - prevSample.point.y
      let segLen = hypot(dx, dy)

      let exceedsArc = accumulatedArc + segLen > maxArcLength
      let exceedsAge = prevSample.milliseconds < cutoffMs

      if exceedsArc || exceedsAge {
        // 在 prev -> next 线段上计算两个截断比例 t ∈ [0, 1]（越大越靠近 next），取更靠笔尖的一侧。
        var t: CGFloat = 0
        if exceedsArc, segLen > normalEpsilon {
          let arcT = (accumulatedArc + segLen - maxArcLength) / segLen
          t = max(t, min(max(arcT, 0), 1))
        }
        if exceedsAge {
          let dt = nextSample.milliseconds - prevSample.milliseconds
          if dt > 1e-6 {
            let ageT = CGFloat((cutoffMs - prevSample.milliseconds) / dt)
            t = max(t, min(max(ageT, 0), 1))
          } else {
            t = 1
          }
        }
        let clipped = CGPoint(
          x: prevSample.point.x + dx * t,
          y: prevSample.point.y + dy * t
        )
        if hypot(clipped.x - nextSample.point.x, clipped.y - nextSample.point.y) > 0.05 {
          reversed.append(clipped)
        }
        break
      }

      if segLen > 0.05 {
        reversed.append(prevSample.point)
        accumulatedArc += segLen
      }
      nextSample = prevSample
      index -= 1
    }

    guard reversed.count >= 2 else { return [] }
    reversed.reverse()
    return reversed
  }

  /// 沿既有曲线从笔尖向回按比例保留尾迹（`retainedFraction ∈ [0, 1]`），并在新尾端做子像素插值。
  /// 供抬手淡出时让尾端沿原路径顺滑追入落点，避免横向压缩变形。
  static func sliceFromTip(_ points: [CGPoint], retainedFraction: CGFloat) -> [CGPoint] {
    guard points.count >= 2 else { return [] }
    let clamped = min(max(retainedFraction, 0), 1)
    if clamped <= 0.001 { return [] }
    if clamped >= 0.999 { return points }

    var total: CGFloat = 0
    for index in 1..<points.count {
      total += hypot(points[index].x - points[index - 1].x, points[index].y - points[index - 1].y)
    }
    let targetArc = total * clamped
    guard targetArc >= 0.5 else { return [] }

    var reversed: [CGPoint] = [points[points.count - 1]]
    reversed.reserveCapacity(points.count)
    var accumulated: CGFloat = 0
    var index = points.count - 2
    while index >= 0 {
      let prev = points[index]
      let next = points[index + 1]
      let dx = next.x - prev.x
      let dy = next.y - prev.y
      let segLen = hypot(dx, dy)
      if accumulated + segLen >= targetArc {
        if segLen > normalEpsilon {
          let t = min(max((accumulated + segLen - targetArc) / segLen, 0), 1)
          let tail = CGPoint(x: prev.x + dx * t, y: prev.y + dy * t)
          if hypot(tail.x - next.x, tail.y - next.y) > 0.05 {
            reversed.append(tail)
          }
        }
        break
      }
      if segLen > 0.05 {
        reversed.append(prev)
        accumulated += segLen
      }
      index -= 1
    }
    guard reversed.count >= 2 else { return [] }
    reversed.reverse()
    return reversed
  }

  /// 连续平滑加权的系统预测触点过滤：
  /// 相比硬阈值开关，按末步速度与方向余弦连续渐变缩放最大超前距离，
  /// 既保持高速滑行 0 延迟跟手，又彻底消除减速/拐角瞬间预测点突然撤回造成的笔尖回跳。
  static func smoothPredictedPoints(
    _ predicted: [CGPoint],
    after realPoints: [CGPoint],
    maxDistance: CGFloat = maxPredictedLead
  ) -> [CGPoint] {
    guard !predicted.isEmpty, realPoints.count >= 2, maxDistance > 0 else { return [] }
    let anchor = realPoints[realPoints.count - 1]
    guard anchor.x.isFinite, anchor.y.isFinite else { return [] }

    let immediatePrev = realPoints[realPoints.count - 2]
    let immediateStep = hypot(anchor.x - immediatePrev.x, anchor.y - immediatePrev.y)
    let speedWeight = smoothstep(0.6, 4.0, immediateStep)
    guard speedWeight > 0.02 else { return [] }

    var refIndex = realPoints.count - 2
    var vx = anchor.x - realPoints[refIndex].x
    var vy = anchor.y - realPoints[refIndex].y
    var vLen = hypot(vx, vy)
    while refIndex > 0, vLen < 6.0 {
      refIndex -= 1
      vx = anchor.x - realPoints[refIndex].x
      vy = anchor.y - realPoints[refIndex].y
      vLen = hypot(vx, vy)
    }
    guard vLen.isFinite, vLen >= predictedMinimumMotionLength else { return [] }
    let headingX = vx / vLen
    let headingY = vy / vLen

    var result: [CGPoint] = []
    result.reserveCapacity(predicted.count)
    var cursor = anchor
    var remaining = maxDistance * speedWeight

    for candidate in predicted {
      guard candidate.x.isFinite, candidate.y.isFinite else { continue }
      let dx = candidate.x - cursor.x
      let dy = candidate.y - cursor.y
      let stepLen = hypot(dx, dy)
      guard stepLen >= 0.75 else { continue }
      let alignment = (dx * headingX + dy * headingY) / stepLen
      let alignWeight = smoothstep(0.42, 0.88, alignment)
      guard alignWeight > 0.02 else { break }

      let allowed = min(remaining, maxDistance * speedWeight * alignWeight)
      guard allowed >= 0.75 else { break }

      if stepLen <= allowed {
        result.append(candidate)
        cursor = candidate
        remaining -= stepLen
        if remaining < 0.75 { break }
      } else {
        let ratio = allowed / stepLen
        result.append(CGPoint(x: cursor.x + dx * ratio, y: cursor.y + dy * ratio))
        break
      }
    }
    return result
  }

  /// Centripetal Catmull-Rom 样条单点求值（α = 0.5，数学保证无尖点、无过冲自环）。
  private static func centripetalCatmullRom(
    _ p0: CGPoint, _ p1: CGPoint, _ p2: CGPoint, _ p3: CGPoint, u: CGFloat
  ) -> CGPoint {
    let d01 = max(pow(Double(hypot(p1.x - p0.x, p1.y - p0.y)), 0.5), 1e-4)
    let d12 = max(pow(Double(hypot(p2.x - p1.x, p2.y - p1.y)), 0.5), 1e-4)
    let d23 = max(pow(Double(hypot(p3.x - p2.x, p3.y - p2.y)), 0.5), 1e-4)

    let t0 = 0.0
    let t1 = t0 + d01
    let t2 = t1 + d12
    let t3 = t2 + d23
    let t = t1 + Double(min(max(u, 0), 1)) * (t2 - t1)

    func lerpPoint(_ a: CGPoint, _ b: CGPoint, _ ta: Double, _ tb: Double) -> CGPoint {
      let denom = max(tb - ta, 1e-6)
      let wa = CGFloat((tb - t) / denom)
      let wb = CGFloat((t - ta) / denom)
      return CGPoint(x: a.x * wa + b.x * wb, y: a.y * wa + b.y * wb)
    }

    let a1 = lerpPoint(p0, p1, t0, t1)
    let a2 = lerpPoint(p1, p2, t1, t2)
    let a3 = lerpPoint(p2, p3, t2, t3)
    let b1 = lerpPoint(a1, a2, t0, t2)
    let b2 = lerpPoint(a2, a3, t1, t3)
    return lerpPoint(b1, b2, t1, t2)
  }

  /// 对中心线执行「微抖聚簇抽稀 + Centripetal Catmull-Rom 圆润样条 + 均匀重采样 + 4 轮高斯光顺」，
  /// 彻底抹除 120Hz/240Hz 手指微颤与键间折角，同时精确锁住首尾端点实现零延迟跟手。
  static func smoothCenterline(
    _ rawPoints: [CGPoint],
    resampleSpacing: CGFloat = SmoothRibbonStyle.default.resampleSpacing
  ) -> [CGPoint] {
    guard rawPoints.count >= 2 else { return rawPoints }

    // 1. 过滤非有限点并对内部微抖聚簇做 5pt 抽稀（精确保留首尾端点）。
    var simplified: [CGPoint] = []
    simplified.reserveCapacity(rawPoints.count)
    for point in rawPoints {
      guard point.x.isFinite, point.y.isFinite else { continue }
      if simplified.isEmpty {
        simplified.append(point)
      } else if hypot(point.x - simplified[simplified.count - 1].x, point.y - simplified[simplified.count - 1].y) >= 5.0 {
        simplified.append(point)
      }
    }
    if let lastRaw = rawPoints.last, lastRaw.x.isFinite, lastRaw.y.isFinite {
      if simplified.isEmpty {
        simplified.append(lastRaw)
      } else if simplified.count == 1 {
        if hypot(lastRaw.x - simplified[0].x, lastRaw.y - simplified[0].y) >= 0.5 {
          simplified.append(lastRaw)
        }
      } else {
        // 若倒数第二点距精确笔尖过近（<2.5pt），直接替换避免末端残存短抖动段。
        let distToLast = hypot(lastRaw.x - simplified[simplified.count - 1].x, lastRaw.y - simplified[simplified.count - 1].y)
        if distToLast < 2.5 {
          simplified[simplified.count - 1] = lastRaw
        } else {
          simplified.append(lastRaw)
        }
      }
    }
    guard simplified.count >= 2 else { return [] }

    // 2. Centripetal Catmull-Rom 样条插值，把键间折点自然融成大弧度圆润曲线。
    let splined: [CGPoint]
    if simplified.count >= 3 {
      var curve: [CGPoint] = [simplified[0]]
      curve.reserveCapacity(simplified.count * 4)
      let count = simplified.count
      for i in 0..<(count - 1) {
        let p1 = simplified[i]
        let p2 = simplified[i + 1]
        let p0 = i > 0 ? simplified[i - 1] : CGPoint(x: 2 * p1.x - p2.x, y: 2 * p1.y - p2.y)
        let p3 = i + 2 < count ? simplified[i + 2] : CGPoint(x: 2 * p2.x - p1.x, y: 2 * p2.y - p1.y)
        let chord = hypot(p2.x - p1.x, p2.y - p1.y)
        let subdivisions = max(2, min(10, Int(ceil(chord / max(resampleSpacing, 2.0)))))
        for step in 1...subdivisions {
          let u = CGFloat(step) / CGFloat(subdivisions)
          curve.append(centripetalCatmullRom(p0, p1, p2, p3, u: u))
        }
      }
      splined = curve
    } else {
      splined = simplified
    }

    // 3. 均匀弧长重采样（控制顶点数在 3..52 之间，兼顾极致圆润与每帧低耗时）。
    var cumulative: [CGFloat] = [0]
    cumulative.reserveCapacity(splined.count)
    var total: CGFloat = 0
    for index in 1..<splined.count {
      total += hypot(splined[index].x - splined[index - 1].x, splined[index].y - splined[index - 1].y)
      cumulative.append(total)
    }
    guard total >= 0.5 else { return [] }

    let step = max(resampleSpacing, total / 50.0)
    let segmentCount = max(2, min(50, Int(ceil(total / step))))
    let actualStep = total / CGFloat(segmentCount)

    var resampled: [CGPoint] = [splined[0]]
    resampled.reserveCapacity(segmentCount + 1)
    var srcIndex = 1
    for stepIdx in 1..<segmentCount {
      let target = actualStep * CGFloat(stepIdx)
      while srcIndex < cumulative.count - 1 && cumulative[srcIndex] < target {
        srcIndex += 1
      }
      let prevArc = cumulative[srcIndex - 1]
      let nextArc = cumulative[srcIndex]
      let span = max(nextArc - prevArc, normalEpsilon)
      let frac = min(max((target - prevArc) / span, 0), 1)
      let a = splined[srcIndex - 1]
      let b = splined[srcIndex]
      resampled.append(CGPoint(x: a.x + (b.x - a.x) * frac, y: a.y + (b.y - a.y) * frac))
    }
    resampled.append(splined[splined.count - 1])

    // 4. 在均匀弧长点上执行 4 轮端点固定高斯光顺 [0.25, 0.5, 0.25]，获得苹果原生级圆润弯道。
    guard resampled.count >= 4 else { return resampled }
    var current = resampled
    var buffer = resampled
    for _ in 0..<4 {
      buffer[0] = current[0]
      buffer[current.count - 1] = current[current.count - 1]
      for i in 1..<(current.count - 1) {
        let p0 = current[i - 1]
        let p1 = current[i]
        let p2 = current[i + 1]
        buffer[i] = CGPoint(
          x: p0.x * 0.25 + p1.x * 0.50 + p2.x * 0.25,
          y: p0.y * 0.25 + p1.y * 0.50 + p2.y * 0.25
        )
      }
      swap(&current, &buffer)
    }
    return current
  }

  /// 向单一路径追加一个严格同绕向（CG 顺时针）的双圆外公切胶囊子路径：
  /// 在 `CAShapeLayer.fillRule = .nonZero` 下，所有相邻胶囊自动求数学精确并集，
  /// 零叠色接缝、零弯道折痕、零蝴蝶结自交，任何急弯与 180° 回环皆保持饱满圆润。
  private static func appendTaperedCapsule(
    to path: CGMutablePath,
    from p0: CGPoint,
    r0: CGFloat,
    to p1: CGPoint,
    r1: CGFloat
  ) {
    let dx = p1.x - p0.x
    let dy = p1.y - p0.y
    let d = hypot(dx, dy)
    let dr = r1 - r0

    if d <= abs(dr) + 1e-3 {
      let center = r1 >= r0 ? p1 : p0
      let radius = max(r0, r1)
      guard radius > normalEpsilon else { return }
      path.move(to: CGPoint(x: center.x + radius, y: center.y))
      path.addArc(center: center, radius: radius, startAngle: 0, endAngle: -2 * .pi, clockwise: true)
      path.closeSubpath()
      return
    }

    let theta = atan2(dy, dx)
    let sinAlpha = min(max(dr / d, -0.9999), 0.9999)
    let alpha = asin(sinAlpha)
    let phiL = theta + .pi * 0.5 + alpha
    let phiR = theta - .pi * 0.5 - alpha

    let cosL = cos(phiL)
    let sinL = sin(phiL)
    let cosR = cos(phiR)
    let sinR = sin(phiR)

    let q0L = CGPoint(x: p0.x + r0 * cosL, y: p0.y + r0 * sinL)
    let q1L = CGPoint(x: p1.x + r1 * cosL, y: p1.y + r1 * sinL)
    let q0R = CGPoint(x: p0.x + r0 * cosR, y: p0.y + r0 * sinR)

    path.move(to: q0L)
    path.addLine(to: q1L)
    path.addArc(center: p1, radius: r1, startAngle: phiL, endAngle: phiR, clockwise: true)
    path.addLine(to: q0R)
    path.addArc(center: p0, radius: r0, startAngle: phiR, endAngle: phiL, clockwise: true)
    path.closeSubpath()
  }

  /// 构建圆润饱满的圆盘包络丝带路径：
  /// - Centripetal Catmull-Rom + 4 轮高斯光顺消除微颤与尖角；
  /// - 饱满水滴渐宽（`u^0.85`）+ 柔和圆尾帽 + 22pt 饱满笔尖；
  /// - 严格同绕向双圆外公切胶囊并集（配合 `fillRule = .nonZero` 一次光栅化，无叠色、无内缘凹陷、无折弯尖刺）。
  static func smoothRibbonPath(
    points rawPoints: [CGPoint],
    style: SmoothRibbonStyle = .default,
    widthScale: CGFloat = 1.0
  ) -> CGPath {
    let centerline = smoothCenterline(rawPoints, resampleSpacing: style.resampleSpacing)
    let n = centerline.count
    guard n >= 2 else { return CGMutablePath() }

    var arcs: [CGFloat] = [0]
    arcs.reserveCapacity(n)
    var total: CGFloat = 0
    for i in 1..<n {
      total += hypot(centerline[i].x - centerline[i - 1].x, centerline[i].y - centerline[i - 1].y)
      arcs.append(total)
    }
    guard total >= 0.5 else { return CGMutablePath() }

    let growth = min(total / max(style.growthLength, normalEpsilon), 1)
    let smoothGrowth = growth * (2 - growth)
    let clampedScale = min(max(widthScale, 0.15), 1.0)
    let tipRadius = style.maxWidth * 0.5 * clampedScale * min(smoothGrowth, 1)
    guard tipRadius >= 0.4 else { return CGMutablePath() }

    let tailRadius = min(style.tailMinRadius * clampedScale * min(smoothGrowth, 1), tipRadius * 0.45)

    var radii: [CGFloat] = []
    radii.reserveCapacity(n)
    for i in 0..<n {
      let u = min(max(arcs[i] / total, 0), 1)
      let taper = CGFloat(pow(Double(u), Double(style.taperExponent)))
      radii.append(tailRadius + (tipRadius - tailRadius) * taper)
    }

    let path = CGMutablePath()
    for i in 0..<(n - 1) {
      appendTaperedCapsule(
        to: path,
        from: centerline[i],
        r0: radii[i],
        to: centerline[i + 1],
        r1: radii[i + 1]
      )
    }
    return path
  }
}
