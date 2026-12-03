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
}
