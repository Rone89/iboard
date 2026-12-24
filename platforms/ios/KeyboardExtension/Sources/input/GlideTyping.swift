import CoreGraphics
import Foundation

/// 滑行输入（#5347）里与 UIKit 无关的那部分：一次触摸什么时候算滑行，以及抬手时交给 `msime_client_glide` 的请求怎么拼。
///
/// 所有坐标都在同一个键区坐标系里（键盘用 `KeyAreaStackView` 的坐标），`frames` 是 a..z 二十六个字母键按字母顺序排列的布局矩形。判断是不是滑行完全由宿主决定，Engine 只负责把这一笔解码成全拼字母；Android 和 HarmonyOS 用的是同一套规则。
enum GlideTyping {
  /// 一个触摸采样：键区坐标里的位置，以及从按下那一刻起经过的毫秒数。Engine 用时间认出手指在某个键上的停留。
  struct Sample: Equatable {
    var x: CGFloat
    var y: CGFloat
    var milliseconds: Double
  }

  static let letters = Array("abcdefghijklmnopqrstuvwxyz")
  /// 预计算的 `a..z` ASCII 码点数组，避免每次 85ms 实时预览与抬手解码重复分配。
  static let letterCodes: [UInt32] = letters.compactMap(\.asciiValue).map(UInt32.init)
  /// 九键 2–9 数字键对应的 `a..z` 下标分组：复用 26 槽 `GlideKeyboard` 协议，无需修改 FFI。
  static let nineKeyLetterGroups: [(digit: Int, indices: [Int])] = [
    (2, [0, 1, 2]),
    (3, [3, 4, 5]),
    (4, [6, 7, 8]),
    (5, [9, 10, 11]),
    (6, [12, 13, 14]),
    (7, [15, 16, 17, 18]),
    (8, [19, 20, 21]),
    (9, [22, 23, 24, 25]),
  ]

  /// 九键数字键 `2...9` 在 26 槽字母数组里的代表下标（每个分组的首字母下标，与 `keyIndex(at:in:)` 命中一致）。
  static func nineKeyRepresentativeIndex(forDigit digit: Int) -> Int? {
    nineKeyLetterGroups.first { $0.digit == digit }?.indices.first
  }

  /// 由 26 槽下标反查对应的九键数字（2–9）。
  static func nineKeyDigit(forIndex index: Int) -> Int? {
    nineKeyLetterGroups.first { $0.indices.contains(index) }?.digit
  }

  /// 判断 26 槽布局矩形是否来自九键 2–9 展开（同一 T9 分组内的字母共享相同矩形）。
  static func isNineKeyFrames(_ frames: [CGRect]) -> Bool {
    guard frames.count == letters.count else { return false }
    for group in nineKeyLetterGroups {
      guard let first = group.indices.first, !frames[first].isEmpty else { return false }
      let ref = frames[first]
      for idx in group.indices.dropFirst() {
        let rect = frames[idx]
        if abs(rect.midX - ref.midX) > 0.5 || abs(rect.midY - ref.midY) > 0.5 {
          return false
        }
      }
    }
    return true
  }

  /// 把九键 2–9 八个数字键的布局矩形按 T9 字母归属展开成 26 槽矩形数组；缺任一键或为空时返回空数组。
  static func nineKeyFrames(from digitFrames: [Int: CGRect]) -> [CGRect] {
    var result = Array(repeating: CGRect.zero, count: letters.count)
    for group in nineKeyLetterGroups {
      guard let rect = digitFrames[group.digit], !rect.isEmpty else { return [] }
      for index in group.indices {
        result[index] = rect
      }
    }
    return result
  }
  /// `msime_client_glide` 一次最多接受的采样点数。
  static let pointLimit = 1_024
  /// 120Hz/240Hz 高刷新率屏幕单笔滑行经保形降采样后的线协议点数目标上限：
  /// 实测在 358 笔真机轨迹上，220 点配合「均匀时序骨架 + 紧容差 RDP 拐点 + 起止回环与停留锚点」可把 300–488 点长滑压半以上，同时保持 98.9% Top-1 / 99.4% Top-3 一致率。
  static let wirePointLimit = 220
  /// 手指尚未跨到另一枚键时也限制内存；抬手时还会再抽稀到 `pointLimit`。
  static let sampleBufferLimit = 4_096
  /// `msime_client_glide` 接受的请求最大字节数。
  static let requestByteLimit = 65_536
  /// 九键滑行常态起滑比例（按 `min(键宽, 键高)` 算，约 20.6pt），保障宽扁键位短距竖滑流畅。
  static let horizontalThreshold: CGFloat = 0.42
  /// 九键主动快滑（速度 >= `nineKeyFastVelocity` 且非连打/非键缝）时的即时起滑比例（约 17.6pt）。
  static let nineKeyFastStartThreshold: CGFloat = 0.36
  /// 判定九键主动快滑的最小初速度阈值（pt/s）。
  static let nineKeyFastVelocity: CGFloat = 320
  /// 九键在 2–9 数字键区键缝/行缝中逃逸起滑的最小位移（按 `min(键宽, 键高)` 算，约 31.8pt），
  /// 避免斜向快滑穿行 6–7pt 键缝时连续数帧被拒启（真机曾因此滞后 150–200ms / 156pt）。
  static let nineKeyGapEscapeThreshold: CGFloat = 0.65
  /// 九键起手落在键缝吸附时的起滑比例（约 27pt），防止键缝点按回正误起滑行。
  static let nineKeyGapStartThreshold: CGFloat = 0.55
  /// 九键连续点按节律（240ms 内刚敲过数字键）下的起滑比例（约 30.4pt），防止快打蹭边抢走普通点按。
  static let nineKeyRapidTypingThreshold: CGFloat = 0.62
  /// 26 键正常起滑距离（键宽倍数，iPhone 上约 25–27pt，显著高于普通点按拇指滚滑幅度，仍远小于相邻键中心距 ~1.18 倍键宽）。
  static let twentySixKeyStartThreshold: CGFloat = 0.72
  /// 26 键主动快滑（速度 >= `twentySixKeyFastVelocity` 且非连打/非键缝/无同向角标冲突）时的即时起滑距离（键宽倍数），让蓄意滑行与原生 iOS QuickPath 一样零迟滞出轨迹。
  static let twentySixKeyFastStartThreshold: CGFloat = 0.56
  /// 判定 26 键主动快滑的最小初速度阈值（pt/s）。
  static let twentySixKeyFastVelocity: CGFloat = 360
  /// 26 键起手落在键缝吸附时的起滑距离（键宽倍数），防止键缝点按回正到目标键时误起滑行。
  static let twentySixKeyGapStartThreshold: CGFloat = 0.85
  /// 26 键连续点按节律（240ms 内刚敲过字母）下的起滑距离（键宽倍数），避免快打轻微蹭边抢走普通点按。
  static let twentySixKeyRapidTypingThreshold: CGFloat = 0.95
  /// 26 键开启同向角标纵滑时，逃逸为横向滑行所需的最小横向键宽倍数。
  static let twentySixKeyCornerGuardHorizontalThreshold: CGFloat = 0.78
  /// 26 键在字母区键缝/行缝中逃逸起滑的最小位移（键宽倍数）：覆盖约 11pt 行缝与 6pt 纵缝连续落点，且远高于点按指腹滚滑幅度。
  static let twentySixKeyGapEscapeThreshold: CGFloat = 0.85
  /// 26 键起手键缝吸附容差（pt）：仅覆盖相邻字母键 6pt 键缝的一半，不越界吸附空格/功能行边缘。
  static let twentySixKeyGapPadding: CGFloat = 4
  /// 26 键连续点按节律保护窗口（秒）。
  static let rapidTypingWindow: TimeInterval = 0.24
  /// 平滑衰减起滑曲线（`.smoothDecay`）的点按后保护窗口（秒）：350ms 内从连打峰值余弦回落至常态阈值。
  static let smoothDecayWindow: TimeInterval = 0.35
  /// 平滑衰减曲线九键在紧接点按时刻（`t = 0`）的最小按住防抖时长（秒），随衰减因子回落至 0。
  static let smoothDecayPeakMinElapsed: TimeInterval = 0.022
  /// 平滑衰减曲线 26 键的防蹭键最小按住时长底线与连打峰值（秒）：
  /// 41ms 底线严格低于 120Hz 5 帧（41.67ms）与全部合法短滑（>=60ms，真机最短 187.5ms），
  /// 同时全拦截 26–40ms 点按蹭键、快速扫键与双指早滚打误起滑（且不因 1.15W 短扫豁免）。
  static let twentySixKeySmoothDecayFloorMinElapsed: TimeInterval = 0.041
  static let twentySixKeySmoothDecayPeakMinElapsed: TimeInterval = 0.055
  /// 时长闸曲线（`.gatedDecay`）的衰减窗口（秒）：最短按住时长与起滑距离都从手开始移动起在这段时间内线性回落。
  static let gatedDecayWindow: TimeInterval = 0.35
  /// 时长闸曲线判定“紧跟点按”的窗口（秒）：按下时距上一次字母点按不足这么久，这一笔就从峰值起算。
  /// 实测 Gboard 的窗口比静态分析读出的 2 秒短（1 秒后再滑已不受闸），按几百毫秒取 0.5 做 A/B 起点。
  static let gatedDecayAfterTapWindow: TimeInterval = 0.5
  /// 时长闸曲线的最短按住时长峰值与底线（秒）：底线对不紧跟点按的每一笔同样生效。
  static let gatedDecayPeakMinElapsed: TimeInterval = 0.25
  static let gatedDecayFloorMinElapsed: TimeInterval = 0.02
  /// 时长闸曲线的起滑距离峰值与稳态值（键宽倍数）。稳态值低于 `twentySixKeyStartThreshold`：点按后的保护改由时长闸承担，平时可以让慢划更早出轨迹。
  static let gatedDecayPeakStartThreshold: CGFloat = 4.0
  static let gatedDecaySteadyStartThreshold: CGFloat = 0.45
  /// 相邻两次移动事件间的速度超过它（键宽/秒）即认为手开始移动。门槛很低，作用是找到移动的起点，不是筛速度。
  static let gatedDecayFastMoveRate: CGFloat = 1.5
  /// Gboard 研究规格曲线（`.gboardSpec`，见 SPEC 第 4 节）的独立常数：仅作用于 26 键，默认不启用。
  static let gboardDecayWindowMs: Int64 = 350
  static let gboardAfterTapWindowMs: Double = 250.0
  static let gboardPeakMinElapsedMs: Int64 = 250
  static let gboardFloorMinElapsedMs: Int64 = 20
  static let gboardPeakStartThreshold: CGFloat = 5.0
  static let gboardSteadyStartThreshold: CGFloat = 0.35
  /// 快速移动速度阈值（最常见键宽 W 的倍数 / ms）：`1.5 * W / 1000.0`。
  static let gboardFastMoveSpeedPerMs: CGFloat = 1.5 / 1000.0
  /// 上滑保护时的横向最大容差（W 倍数）与纵向最小阈值（pt）。
  static let gboardSlideUpMaxDistanceX: CGFloat = 2.0
  static let gboardSlideUpMinDistanceY: CGFloat = 20.0

  /// 点按后的起滑阈值曲线策略。接口参数默认 `.discrete`，键盘实际用哪条只在 `installGlideTyping` 里指定一处。
  enum StartThresholdCurve: String, Equatable, CaseIterable {
    /// 阶跃策略：240ms 连打窗口内阶跃切换至连打起滑距离。
    case discrete
    /// 平滑衰减策略：点按后 350ms 内按余弦曲线连续降低起滑距离与最小按住时长，消除窗口边界跳变。
    case smoothDecay
    /// 时长闸策略：最短按住时长与起滑距离联立，都从手开始移动起线性回落；点按后 2 秒内的每一笔都从峰值起算。
    /// 仅作用于 26 键，九键沿用 `.smoothDecay`。
    case gatedDecay
    /// Gboard 研究规格实验策略（SPEC 第 4 节）：点按后 250ms 窗内，自首次快速移动检测点 `p_last` 起
    /// 在 350ms 内线性回落（`5.0W → 0.35W`、`250ms → 20ms`），时间和距离均采用严格大于 `>`。
    /// 仅作用于 26 键，九键沿用 `.smoothDecay`。
    case gboardSpec
  }

  /// 单次触摸移动时评估出的起滑阈值规格（纯值类型，便于单测和 A/B 对比）。
  struct StartThresholdSpec: Equatable {
    let distanceRatio: CGFloat
    let minimumElapsed: TimeInterval
    let fastDeliberateSwipe: Bool
    /// 最短按住时长是否只拦短距位移：`.discrete` 与 `.smoothDecay` 走够 1.15 倍键宽（九键 0.85 倍短边）就豁免，时长闸策略对任何位移都不豁免。
    let exemptsFarMovesFromMinimumElapsed: Bool
  }

  /// 按所选曲线计算本次触摸的起滑距离比例、最小按住时长及是否允许快滑直出。
  /// `elapsedSinceMove` 是自手开始移动起经过的秒数，只有时长闸策略使用；没给时退回 `elapsedSinceDown`。
  static func startThresholdSpec(
    isNineKey: Bool,
    curve: StartThresholdCurve = .discrete,
    rapidTyping: Bool = false,
    timeSinceLastTap: TimeInterval? = nil,
    startedInGap: Bool = false,
    allowsVerticalGlide: Bool = true,
    velocity: CGFloat = 0,
    elapsedSinceDown: TimeInterval? = nil,
    elapsedSinceMove: TimeInterval? = nil
  ) -> StartThresholdSpec {
    // 九键靠短距跨排起滑（如 7→4），不套时长闸或研究规格曲线。
    let selected: StartThresholdCurve = (curve == .gatedDecay || curve == .gboardSpec) && isNineKey ? .smoothDecay : curve
    let normalRatio = isNineKey ? horizontalThreshold : twentySixKeyStartThreshold
    let rapidRatio = isNineKey ? nineKeyRapidTypingThreshold : twentySixKeyRapidTypingThreshold
    let gapRatio = isNineKey ? nineKeyGapStartThreshold : twentySixKeyGapStartThreshold
    let fastRatio = isNineKey ? nineKeyFastStartThreshold : twentySixKeyFastStartThreshold
    let fastVelocity = isNineKey ? nineKeyFastVelocity : twentySixKeyFastVelocity
    let hasFastVelocity = allowsVerticalGlide && velocity.isFinite && velocity >= fastVelocity

    switch selected {
    case .discrete:
      let fastSwipe = !rapidTyping && !startedInGap && hasFastVelocity
      let ratio: CGFloat
      if rapidTyping {
        ratio = rapidRatio
      } else if startedInGap {
        ratio = gapRatio
      } else if fastSwipe {
        ratio = fastRatio
      } else {
        ratio = normalRatio
      }
      return StartThresholdSpec(
        distanceRatio: ratio,
        minimumElapsed: 0,
        fastDeliberateSwipe: fastSwipe,
        exemptsFarMovesFromMinimumElapsed: true
      )

    case .smoothDecay:
      let decay: Double
      if let elapsed = timeSinceLastTap, elapsed.isFinite, elapsed >= 0 {
        let progress = min(max(elapsed / smoothDecayWindow, 0), 1)
        decay = 0.5 * (1 + cos(.pi * progress))
      } else {
        decay = rapidTyping ? 1 : 0
      }
      let decayedRatio = normalRatio + (rapidRatio - normalRatio) * CGFloat(decay)
      let fastSwipe = !startedInGap && decay < 0.25 && hasFastVelocity
      let ratio: CGFloat
      if startedInGap {
        ratio = max(gapRatio, decayedRatio)
      } else if fastSwipe {
        // `decay` 落在 `[0, 0.25)` 时从快滑阈值平滑过渡到常态阈值，避免快滑门槛突跳。
        let fastBlend = CGFloat(decay / 0.25)
        ratio = fastRatio + (decayedRatio - fastRatio) * fastBlend
      } else {
        ratio = decayedRatio
      }
      let minimumElapsed: TimeInterval
      if isNineKey {
        minimumElapsed = smoothDecayPeakMinElapsed * decay
      } else {
        minimumElapsed = twentySixKeySmoothDecayFloorMinElapsed
          + (twentySixKeySmoothDecayPeakMinElapsed - twentySixKeySmoothDecayFloorMinElapsed) * decay
      }
      return StartThresholdSpec(
        distanceRatio: ratio,
        minimumElapsed: minimumElapsed,
        fastDeliberateSwipe: fastSwipe,
        exemptsFarMovesFromMinimumElapsed: isNineKey
      )

    case .gatedDecay:
      let progress = gatedDecayProgress(elapsedSinceMove ?? elapsedSinceDown)
      let sinceTap = timeSinceLastTap ?? .infinity
      let afterTap = rapidTyping || (sinceTap.isFinite && sinceTap >= 0 && sinceTap < gatedDecayAfterTapWindow)
      // 线性回落：两道闸同用一条进度，紧跟点按时都要先满足各自的峰值，再一起降到稳态值。
      let remaining = CGFloat(1 - progress)
      let ratio = gatedDecaySteadyStartThreshold
        + (gatedDecayPeakStartThreshold - gatedDecaySteadyStartThreshold) * (afterTap ? remaining : 0)
      let minimumElapsed = gatedDecayFloorMinElapsed
        + (gatedDecayPeakMinElapsed - gatedDecayFloorMinElapsed) * (afterTap ? remaining : 0)
      return StartThresholdSpec(
        distanceRatio: startedInGap ? max(twentySixKeyGapStartThreshold, ratio) : ratio,
        minimumElapsed: minimumElapsed,
        fastDeliberateSwipe: false,
        exemptsFarMovesFromMinimumElapsed: false
      )

    case .gboardSpec:
      let rawElapsedMs = (elapsedSinceMove ?? elapsedSinceDown).map { $0.isFinite ? gboardTruncatedMs($0 * 1000) : 0 } ?? 0
      let afterTap = gboardIsAfterTapping(timeSinceLastTap: timeSinceLastTap, rapidTyping: rapidTyping)
      let ratio = gboardDynamicDistanceRatio(elapsedMs: rawElapsedMs, afterTap: afterTap)
      let timeThMs = gboardDynamicTimeThresholdMs(elapsedMs: rawElapsedMs, afterTap: afterTap)
      return StartThresholdSpec(
        distanceRatio: ratio,
        minimumElapsed: TimeInterval(timeThMs) / 1000.0,
        fastDeliberateSwipe: false,
        exemptsFarMovesFromMinimumElapsed: false
      )
    }
  }

  /// 计算布局中最常见的正有限键宽 `W`（按 `0.01` 分桶计数，同频取更小宽度），避免 `l` 等加宽键拉偏阈值。
  static func mostCommonKeyWidth(in frames: [CGRect]) -> CGFloat {
    var counts: [Int: (count: Int, width: CGFloat)] = [:]
    for frame in frames where !frame.isEmpty && frame.width.isFinite && frame.width > 0 {
      let bucket = Int((frame.width * 100).rounded())
      if var existing = counts[bucket] {
        existing.count += 1
        counts[bucket] = existing
      } else {
        counts[bucket] = (1, frame.width)
      }
    }
    guard let best = counts.max(by: { lhs, rhs in
      if lhs.value.count != rhs.value.count { return lhs.value.count < rhs.value.count }
      return lhs.key > rhs.key
    }) else {
      return 0
    }
    return best.value.width
  }

  /// 将毫秒数按整数截断（向零取整），并为非负数补偿 `1e-9` 浮点相减误差（如 `349.99999999999994 → 350`）。
  static func gboardTruncatedMs(_ milliseconds: Double) -> Int64 {
    guard milliseconds.isFinite else { return -1 }
    if milliseconds < -1e-9 {
      return Int64(milliseconds.rounded(.towardZero))
    }
    let adjusted = milliseconds < 0 ? 0 : milliseconds + 1e-9
    return Int64(adjusted.rounded(.towardZero))
  }

  /// SPEC 第 4.5.1 节：按下距上次点按严格小于 250 ms 视为点按后输入；未传时间间隔时回退 `rapidTyping`。
  static func gboardIsAfterTapping(timeSinceLastTap: TimeInterval?, rapidTyping: Bool) -> Bool {
    if let elapsed = timeSinceLastTap, elapsed.isFinite, elapsed >= 0 {
      return elapsed * 1000.0 + 1e-9 < gboardAfterTapWindowMs
    }
    return rapidTyping
  }

  /// SPEC 第 4.2 节动态距离阈值比例：`elapsedMs > 349` 或非点按后时返回稳态 `0.35`，否则在 350 ms 窗内自 `5.0` 线性回落。
  static func gboardDynamicDistanceRatio(elapsedMs: Int64, afterTap: Bool) -> CGFloat {
    guard afterTap, elapsedMs <= gboardDecayWindowMs - 1 else {
      return gboardSteadyStartThreshold
    }
    let clamped = max(0, elapsedMs)
    let t = CGFloat(clamped) / -CGFloat(gboardDecayWindowMs)
    return gboardPeakStartThreshold + t * (gboardPeakStartThreshold - gboardSteadyStartThreshold)
  }

  /// SPEC 第 4.3 节动态时间阈值（ms）：`elapsedMs <= 349` 且为点按后时按 `trunc((elapsedMs / -350) * 230 + 250)` 计算，否则返回 `20`。
  static func gboardDynamicTimeThresholdMs(elapsedMs: Int64, afterTap: Bool) -> Int64 {
    guard afterTap, elapsedMs <= gboardDecayWindowMs - 1 else {
      return gboardFloorMinElapsedMs
    }
    let clamped = max(0, elapsedMs)
    let raw = (Double(clamped) / -Double(gboardDecayWindowMs)) * 230.0 + Double(gboardPeakMinElapsedMs)
    return Int64(raw.rounded(.towardZero))
  }

  /// SPEC 第 4.4 节快速移动检测：整数毫秒差 `dt >= 1` 且步长严格大于 `1.5 * W / 1000 * dt` 时返回 true。
  static func gboardDetectsFastMovement(
    from previous: CGPoint,
    prevMs: Double,
    to current: CGPoint,
    currentMs: Double,
    keyWidth: CGFloat
  ) -> Bool {
    guard keyWidth.isFinite, keyWidth > 0, prevMs.isFinite, currentMs.isFinite else { return false }
    let dtMs = gboardTruncatedMs(currentMs) - gboardTruncatedMs(prevMs)
    guard dtMs >= 1 else { return false }
    let dist = hypot(current.x - previous.x, current.y - previous.y)
    return dist > gboardFastMoveSpeedPerMs * keyWidth * CGFloat(dtMs)
  }

  /// 时长闸曲线的回落进度（0 为刚起手，1 为衰减完毕）：没有可用的时间信息时按刚起手算。
  private static func gatedDecayProgress(_ elapsed: TimeInterval?) -> CGFloat {
    guard let elapsed, elapsed.isFinite, elapsed > 0 else { return 0 }
    return CGFloat(min(elapsed / gatedDecayWindow, 1))
  }

  /// 相邻两次移动事件之间手是否开始移动（时长闸策略据此把移动前的参照点锁存为起滑距离与回落时间的原点，避免清零首步位移与耗时）。
  /// 时间差为 0 或不是有限数时不判定，首帧同一时刻的重复回调不会误锁存。
  static func beginsMoving(from previous: CGPoint, to current: CGPoint, deltaTime: TimeInterval, keySpan: CGFloat) -> Bool {
    guard deltaTime.isFinite, deltaTime > 0, keySpan.isFinite, keySpan > 0 else { return false }
    return hypot(current.x - previous.x, current.y - previous.y) > gatedDecayFastMoveRate * keySpan * CGFloat(deltaTime)
  }

  /// `point` 落在哪个字母键的布局矩形里；落在键距里或键区外时为 nil。空矩形（隐藏的键）不参与。
  static func keyIndex(at point: CGPoint, in frames: [CGRect]) -> Int? {
    frames.firstIndex { !$0.isEmpty && $0.contains(point) }
  }

  /// 拇指起手偶尔落在两枚字母键之间的键缝时，在 `maxGapPadding` 容差内吸附到中心最近的字母键，减少起滑断触。
  /// 若点已经严格落在某枚键内，直接返回该键；若超出键缝容差（如点到空格/底部功能区），返回 nil。
  static func nearestKeyIndex(at point: CGPoint, in frames: [CGRect], maxGapPadding: CGFloat = 10) -> Int? {
    if let exact = keyIndex(at: point, in: frames) { return exact }
    var bestIndex: Int?
    var bestDistanceSquared = CGFloat.greatestFiniteMagnitude
    for (index, frame) in frames.enumerated() where !frame.isEmpty {
      guard frame.insetBy(dx: -maxGapPadding, dy: -maxGapPadding).contains(point) else { continue }
      let dx = point.x - frame.midX
      let dy = point.y - frame.midY
      let distSq = dx * dx + dy * dy
      if distSq < bestDistanceSquared {
        bestDistanceSquared = distSq
        bestIndex = index
      }
    }
    return bestIndex
  }

  /// 过滤起手最初 18ms 内拇指指腹压下滚动产生的短距反向初抖，以及抬手最后 24ms（120Hz 3 帧）内拇指离屏产生的反向回勾。
  /// 仅作用于包含有效时间戳且总时长 >= 80ms 的真实手势采样，对正常平滑笔画保持原样，同时惠及 GlideBeam 与内置引擎。
  static func trimmedLiftoffHook(_ samples: [Sample], frames: [CGRect]) -> [Sample] {
    let nineKey = isNineKeyFrames(frames)
    guard samples.count >= 6,
          let first = samples.first, let last = samples.last,
          last.milliseconds - first.milliseconds >= 80,
          let refSpan = frames.filter({ !$0.isEmpty }).map({ nineKey ? min($0.width, $0.height) : $0.width }).min(),
          refSpan > 0 else {
      return samples
    }
    let maxStartHookLength = refSpan * 0.35
    let maxTailHookLength = refSpan * 0.48
    let minAnchorSpan = refSpan * 0.25

    var start = 0
    for _ in 0..<2 {
      guard samples.count - start >= 6 else { break }
      let head = samples[start]
      let next = samples[start + 1]
      guard next.milliseconds - first.milliseconds <= 18,
            next.milliseconds - head.milliseconds <= 18 else { break }
      let hx = next.x - head.x
      let hy = next.y - head.y
      let headLen = hypot(hx, hy)
      guard headLen > 0.5, headLen <= maxStartHookLength else { break }
      var anchor = start + 1
      while anchor + 1 < samples.count
        && hypot(samples[anchor].x - next.x, samples[anchor].y - next.y) < minAnchorSpan {
        anchor += 1
      }
      let dx = samples[anchor].x - next.x
      let dy = samples[anchor].y - next.y
      let depLen = hypot(dx, dy)
      guard depLen > 0.5 else { break }
      let cosAngle = (hx * dx + hy * dy) / (headLen * depLen)
      if cosAngle < -0.45 {
        start += 1
      } else {
        break
      }
    }

    var end = samples.count
    for _ in 0..<3 {
      guard end - start >= 5 else { break }
      let tail = samples[end - 1]
      let prev = samples[end - 2]
      guard last.milliseconds - prev.milliseconds <= 24,
            tail.milliseconds - prev.milliseconds <= 20 else { break }
      let tx = tail.x - prev.x
      let ty = tail.y - prev.y
      let tailLen = hypot(tx, ty)
      guard tailLen > 0.5, tailLen <= maxTailHookLength else { break }
      var anchor = end - 2
      while anchor > start && hypot(prev.x - samples[anchor].x, prev.y - samples[anchor].y) < minAnchorSpan {
        anchor -= 1
      }
      let px = prev.x - samples[anchor].x
      let py = prev.y - samples[anchor].y
      let prevLen = hypot(px, py)
      guard prevLen > 0.5 else { break }
      let cosAngle = (tx * px + ty * py) / (tailLen * prevLen)
      if cosAngle < -0.38 {
        end -= 1
      } else {
        break
      }
    }
    return (start == 0 && end == samples.count) ? samples : Array(samples[start..<end])
  }

  /// 判断 26 键起滑检查时落在键缝/行缝里的点是否仍位于字母区内部且已跨向另一枚字母键一侧。
  /// 严格限制在 26 字母键整体包围盒内，并用约 1/3 键宽（至少 12pt）的容差吸附最近字母键，避免划出字母区外（候选栏、空格或两侧功能键）误起滑。
  private static func isInTwentySixKeyLetterGap(
    _ point: CGPoint,
    downKey: Int,
    downRect: CGRect,
    frames: [CGRect]
  ) -> Bool {
    var minX = CGFloat.greatestFiniteMagnitude
    var maxX = -CGFloat.greatestFiniteMagnitude
    var minY = CGFloat.greatestFiniteMagnitude
    var maxY = -CGFloat.greatestFiniteMagnitude
    var hasValidFrame = false
    for frame in frames where !frame.isEmpty {
      hasValidFrame = true
      minX = min(minX, frame.minX)
      maxX = max(maxX, frame.maxX)
      minY = min(minY, frame.minY)
      maxY = max(maxY, frame.maxY)
    }
    guard hasValidFrame,
          point.x >= minX, point.x <= maxX,
          point.y >= minY, point.y <= maxY else {
      return false
    }
    let gapPadding = max(min(max(downRect.width * 0.35, downRect.height * 0.32), 18), 12)
    guard let nearest = nearestKeyIndex(at: point, in: frames, maxGapPadding: gapPadding) else {
      return false
    }
    return nearest != downKey
  }

  /// 判断九键起滑检查时落在 2–9 行缝/列缝里的点是否仍在数字键区内部且已跨向另一枚数字键一侧。
  /// 严格限制在 2–9 整体包围盒内，并以至多 12pt 的键缝容差吸附最近数字键，避开键 1（`@/.`）、左侧符号栏与底部空格行。
  private static func isInNineKeyLetterGap(
    _ point: CGPoint,
    downRect: CGRect,
    frames: [CGRect]
  ) -> Bool {
    var minX = CGFloat.greatestFiniteMagnitude
    var maxX = -CGFloat.greatestFiniteMagnitude
    var minY = CGFloat.greatestFiniteMagnitude
    var maxY = -CGFloat.greatestFiniteMagnitude
    var hasValidFrame = false
    for frame in frames where !frame.isEmpty {
      hasValidFrame = true
      minX = min(minX, frame.minX)
      maxX = max(maxX, frame.maxX)
      minY = min(minY, frame.minY)
      maxY = max(maxY, frame.maxY)
    }
    guard hasValidFrame,
          point.x >= minX, point.x <= maxX,
          point.y >= minY, point.y <= maxY else {
      return false
    }
    let gapPadding: CGFloat = 12
    guard let nearest = nearestKeyIndex(at: point, in: frames, maxGapPadding: gapPadding) else {
      return false
    }
    return frames[nearest] != downRect
  }

  /// 在 `downKey` 上按下、从 `down` 移到 `current` 的一根手指是否开始滑行：手指此刻在另一个字母键上（或字母区/九键区键缝/行缝中已跨向他键），且满足位移与防误触门槛。
  /// - 九键按 `min(键宽, 键高)` 区分常态（`0.42`）、主动快滑（`0.36`）、键缝起手（`0.55`）与连打节律（`0.62`），并对短距跨键施加轻度目标键内缩过滤 1–4pt 边缘蹭键，兼顾短距竖滑跟手与快打防误触；
  /// - 26 键提高起滑距离（常态 `0.72`、键缝起手 `0.85`、连打节律 `0.95` 倍键宽），短距跨键时要求进入目标键内部（避开贴边 1–3pt 蹭键误触）；若触点沿横排行缝或列间纵缝滑行且仍在字母区包围盒内并偏向他键，满足至少 `0.85` 倍键宽（不低于当前曲线门槛）即可直接起滑；同向角标保护时仍要求横向明显占优，防止斜滑角标被误抢；
  /// - 时长闸策略（`.gatedDecay`）下，距离从 `moveOrigin`（手开始移动前的参照点）量起、回落时间取 `elapsedSinceMove`，并且最短按住时长对任何位移都不豁免：走得再快也要先满足时长。
  static func startsGlide(downKey: Int, down: CGPoint, current: CGPoint, frames: [CGRect],
                          allowsVerticalGlide: Bool = true,
                          rapidTyping: Bool = false,
                          startedInGap: Bool = false,
                          velocity: CGFloat = 0,
                          semicolon: CGRect? = nil,
                          timeSinceLastTap: TimeInterval? = nil,
                          elapsedSinceDown: TimeInterval? = nil,
                          thresholdCurve: StartThresholdCurve = .discrete,
                          moveOrigin: CGPoint? = nil,
                          elapsedSinceMove: TimeInterval? = nil,
                          slideUpGuardCleared: Bool = false) -> Bool {
    guard frames.indices.contains(downKey), !frames[downKey].isEmpty else { return false }
    let rect = frames[downKey]
    let nineKey = isNineKeyFrames(frames)
    let hitKey = keyIndex(at: current, in: frames)
    let targetRect: CGRect?
    let escapedViaGap: Bool
    if let key = hitKey, frames[key] != rect {
      targetRect = frames[key]
      escapedViaGap = false
    } else if let semi = semicolon, !semi.isEmpty, semi.contains(current) {
      // 微软双拼第 27 键 `;`（`ing` 韵母）允许作为滑行经过或收尾目标键（如 `l→;` 打 `ling`）。
      targetRect = semi
      escapedViaGap = false
    } else if nineKey,
              hitKey == nil,
              isInNineKeyLetterGap(current, downRect: rect, frames: frames) {
      targetRect = nil
      escapedViaGap = true
    } else if !nineKey,
              hitKey == nil,
              isInTwentySixKeyLetterGap(current, downKey: downKey, downRect: rect, frames: frames) {
      targetRect = nil
      escapedViaGap = true
    } else {
      return false
    }
    // `.gboardSpec` 仅作用于 26 键，严格按 SPEC 第 4.1–4.5 节判定，不叠加 16% 目标键内缩与 0.85W 键缝下限。
    if thresholdCurve == .gboardSpec && !nineKey {
      guard let origin = moveOrigin, let elapsedSinceMove, elapsedSinceMove.isFinite else {
        return false
      }
      let elapsedMs = gboardTruncatedMs(elapsedSinceMove * 1000.0)
      guard elapsedMs >= 0 else { return false }
      let commonWidth = mostCommonKeyWidth(in: frames)
      let keyWidth = commonWidth > 0 ? commonWidth : rect.width
      guard keyWidth.isFinite, keyWidth > 0 else { return false }
      let afterTap = gboardIsAfterTapping(timeSinceLastTap: timeSinceLastTap, rapidTyping: rapidTyping)
      let distRatio = gboardDynamicDistanceRatio(elapsedMs: elapsedMs, afterTap: afterTap)
      let timeThMs = gboardDynamicTimeThresholdMs(elapsedMs: elapsedMs, afterTap: afterTap)
      guard elapsedMs > timeThMs else { return false }
      if !allowsVerticalGlide && !slideUpGuardCleared {
        let movingBack = (current.y < down.y && current.y > origin.y) || (current.y > down.y && current.y < origin.y)
        if !movingBack {
          let dxDown = abs(current.x - down.x)
          let dyDown = abs(current.y - down.y)
          if dxDown < dyDown && (dyDown <= gboardSlideUpMinDistanceY || dxDown <= gboardSlideUpMaxDistanceX * keyWidth) {
            return false
          }
        }
      }
      let distFromOrigin = hypot(current.x - origin.x, current.y - origin.y)
      return distFromOrigin > distRatio * keyWidth
    }
    // 时长闸只作用于 26 键：九键沿用 `.smoothDecay`，距离与时间照旧从按下点算。
    let gated = thresholdCurve == .gatedDecay && !nineKey
    // 时长闸策略从手开始移动前的参照点量距离，其余曲线从按下点量。
    let origin = gated ? (moveOrigin ?? down) : down
    let dx = abs(current.x - origin.x)
    let dy = abs(current.y - origin.y)
    let distance = hypot(dx, dy)
    let spec = startThresholdSpec(
      isNineKey: nineKey,
      curve: thresholdCurve,
      rapidTyping: rapidTyping,
      timeSinceLastTap: timeSinceLastTap,
      startedInGap: startedInGap,
      allowsVerticalGlide: allowsVerticalGlide,
      velocity: velocity,
      elapsedSinceDown: elapsedSinceDown,
      elapsedSinceMove: elapsedSinceMove
    )
    // 最短按住时长：其余两条曲线只拦短距位移，走够一定距离就放行；时长闸策略不论走多远都要先满足时长，没有时间信息按刚起手算。
    let gateElapsed: TimeInterval? = gated ? (elapsedSinceMove ?? elapsedSinceDown ?? 0) : elapsedSinceDown
    let exemptSpan = nineKey ? min(rect.width, rect.height) * 0.85 : rect.width * 1.15
    if spec.minimumElapsed > 0, let gateElapsed, gateElapsed < spec.minimumElapsed,
       !spec.exemptsFarMovesFromMinimumElapsed || distance < exemptSpan {
      return false
    }
    if nineKey {
      let minSide = min(rect.width, rect.height)
      let effectiveRatio = escapedViaGap
        ? max(spec.distanceRatio, nineKeyGapEscapeThreshold)
        : spec.distanceRatio
      if let targetRect {
        let insetRatioX: CGFloat = spec.fastDeliberateSwipe ? 0.05 : 0.08
        let insetRatioY: CGFloat = spec.fastDeliberateSwipe ? 0.06 : 0.10
        let coreInsetX = min(targetRect.width * insetRatioX, 5)
        let coreInsetY = min(targetRect.height * insetRatioY, 5)
        let enteredTargetCore = distance >= minSide * 0.85
          || targetRect.insetBy(dx: coreInsetX, dy: coreInsetY).contains(current)
        guard enteredTargetCore else { return false }
      }
      if allowsVerticalGlide {
        return distance >= minSide * effectiveRatio
      }
      return dx >= rect.width * effectiveRatio || dy >= rect.height * 1.45
    }
    let effectiveRatio = escapedViaGap
      ? max(spec.distanceRatio, twentySixKeyGapEscapeThreshold)
      : spec.distanceRatio
    let minDistance = rect.width * effectiveRatio
    if let targetRect {
      // 短距跨入邻键时，慢速滚滑要求进入目标键内部（16% 内缩）过滤贴边蹭键；主动快滑放宽至 8% 内缩保证出轨跟手。
      let insetRatioX: CGFloat = spec.fastDeliberateSwipe ? 0.08 : 0.16
      let insetRatioY: CGFloat = spec.fastDeliberateSwipe ? 0.08 : 0.14
      let coreInsetX = min(targetRect.width * insetRatioX, 6)
      let coreInsetY = min(targetRect.height * insetRatioY, 6)
      let enteredTargetCore = distance >= rect.width * 1.05
        || targetRect.insetBy(dx: coreInsetX, dy: coreInsetY).contains(current)
      guard enteredTargetCore else { return false }
    }
    if allowsVerticalGlide {
      return distance >= minDistance
    }
    let guardedHorizontal = max(minDistance, rect.width * twentySixKeyCornerGuardHorizontalThreshold)
    return (dx >= guardedHorizontal && dx >= dy * 0.85) || dy >= rect.height * 1.45
  }

  /// 九键短滑可能直到抬手才到达邻键中心。仅补判已有连续移动证据的快滑，
  /// 禁止键缝起手、贴边结束、折返或只有按下和抬手两个点的触摸。
  static func startsNineKeyAtLift(
    downKey: Int, samples: [Sample], frames: [CGRect], pathLength: CGFloat,
    rapidTyping: Bool, startedInGap: Bool, timeSinceLastTap: TimeInterval?,
    curve: StartThresholdCurve
  ) -> Bool {
    guard !startedInGap, samples.count >= 3, isNineKeyFrames(frames),
          frames.indices.contains(downKey), let first = samples.first, let last = samples.last,
          (14...180).contains(last.milliseconds), frames[downKey].contains(CGPoint(x: first.x, y: first.y))
    else { return false }
    let down = CGPoint(x: first.x, y: first.y)
    let end = CGPoint(x: last.x, y: last.y)
    guard let target = keyIndex(at: end, in: frames), frames[target] != frames[downKey] else { return false }
    let rect = frames[target]
    let span = min(rect.width, rect.height)
    let distance = hypot(end.x - down.x, end.y - down.y)
    let elapsed = last.milliseconds / 1000
    // 宽扁九键（80×49pt）横向内缩收紧至至多 12pt（避免 25% 缩掉 20pt 吞掉横滑），纵向保持 25% 防邻排边缘蹭键。
    let insetX = min(rect.width * 0.16, 12)
    let insetY = rect.height * 0.25
    let visitedDistinctKeys: Int = {
      var visited = Set<Int>()
      for s in samples {
        if let k = keyIndex(at: CGPoint(x: s.x, y: s.y), in: frames),
           let digit = nineKeyDigit(forIndex: k) {
          visited.insert(digit)
        }
      }
      return visited.count
    }()
    let isMultiKeyCurve = visitedDistinctKeys >= 3 && pathLength >= span * 1.35 && distance >= span * 0.65
    guard rect.insetBy(dx: insetX, dy: insetY).contains(end),
          isMultiKeyCurve || (distance >= span * 0.85 && pathLength <= distance * 1.2),
          samples.dropFirst().dropLast().contains(where: {
            $0.milliseconds > 0 && $0.milliseconds < last.milliseconds
              && hypot($0.x - end.x, $0.y - end.y) <= max(distance * 0.65, span * 0.75)
          }) else { return false }
    return startsGlide(
      downKey: downKey, down: down, current: end, frames: frames,
      rapidTyping: rapidTyping, velocity: distance / CGFloat(elapsed),
      timeSinceLastTap: timeSinceLastTap, elapsedSinceDown: elapsed, thresholdCurve: curve)
  }

  /// 抬手前的超短误滑兜底：过滤极短瞬时蹭键，不提交给滑行解码器。
  /// - 26 键：总时长 < 65ms、起止净位移 < 0.85 倍键宽且累计路径 < 1.15 倍键宽；
  /// - 九键（保守阈值，绝不拦正常 `7→4` 56pt 快速竖滑）：总时长 < 55ms、净位移 < 0.55 倍键短边（~27pt）且累计路径 < 0.72 倍键短边（~35pt）。
  static func isAccidentalShortSlip(samples: [Sample], frames: [CGRect], pathLength: CGFloat) -> Bool {
    guard let first = samples.first, let last = samples.last else {
      return false
    }
    let elapsed = last.milliseconds - first.milliseconds
    let netDistance = hypot(last.x - first.x, last.y - first.y)
    if isNineKeyFrames(frames) {
      guard let minSide = frames.filter({ !$0.isEmpty }).map({ min($0.width, $0.height) }).min(),
            minSide > 0, elapsed < 55 else {
        return false
      }
      return netDistance < minSide * 0.55 && pathLength < minSide * 0.72
    }
    guard let minWidth = frames.filter({ !$0.isEmpty }).map(\.width).min(), minWidth > 0,
          elapsed < 65 else {
      return false
    }
    return netDistance < minWidth * 0.85 && pathLength < minWidth * 1.15
  }

  /// 均匀抽取至多 `limit` 个采样，第一个和最后一个总是保留；不超过上限时原样返回。
  static func downsampled<Element>(_ samples: [Element], limit: Int = pointLimit) -> [Element] {
    guard limit >= 2, samples.count > limit else { return samples }
    let last = samples.count - 1
    return (0..<limit).map { samples[$0 * last / (limit - 1)] }
  }

  /// 面向 120Hz/240Hz 高密触摸流的保形保时序降采样：
  /// 在点数不超过 `limit` 时零开销原样返回；超过时严格保留：
  /// 1) 约 3/4 配额的均匀时序骨架，确保 `slow_locations` 与速度曲线的中位速度统计无偏；
  /// 2) 首尾端点与末段 24ms 离屏回勾参考帧；
  /// 3) 按宽边尺度覆盖起止键全半径的局部回环步进点（保住九键 `detect_start_key_repeat` / `detect_end_key_repeat`）；
  /// 4) 静止停留段的入/出边界点（保住 `dwell_locations` 停留时长与中心）；
  /// 5) Ramer-Douglas-Peucker 弦距超紧容差（0.03 倍键短边）的全部拐点与圆角切弯顶点。
  static func downsampledPreservingGeometry(
    _ samples: [Sample],
    frames: [CGRect],
    limit: Int = wirePointLimit
  ) -> [Sample] {
    guard limit >= 2, samples.count > limit else { return samples }
    let width = frames.lazy.filter { !$0.isEmpty && $0.width.isFinite && $0.width > 0 }.map(\.width).min() ?? 36
    let height = frames.lazy.filter { !$0.isEmpty && $0.height.isFinite && $0.height > 0 }.map(\.height).min() ?? 42
    return downsampledPreservingGeometry(samples, keyWidth: width, keyHeight: height, limit: limit)
  }

  static func downsampledPreservingGeometry(
    _ samples: [Sample],
    keyWidth: CGFloat,
    keyHeight: CGFloat,
    limit: Int = wirePointLimit
  ) -> [Sample] {
    let n = samples.count
    guard limit >= 2, n > limit else { return samples }
    let minSpan: CGFloat = {
      let span = min(keyWidth, keyHeight)
      return (span.isFinite && span > 0) ? span : 36
    }()
    let maxSpan: CGFloat = {
      let span = max(keyWidth, keyHeight)
      return (span.isFinite && span > 0) ? span : 42
    }()

    var keep = [Bool](repeating: false, count: n)
    var mandatory = [Bool](repeating: false, count: n)
    keep[0] = true
    keep[n - 1] = true
    mandatory[0] = true
    mandatory[n - 1] = true
    // 保留抬手前 24ms 内的末段相邻帧，保证引擎端离屏回勾裁切与尾键回环判断一致。
    for tailIdx in stride(from: n - 2, through: max(1, n - 3), by: -1) {
      if samples[n - 1].milliseconds - samples[tailIdx].milliseconds <= 24 {
        keep[tailIdx] = true
        mandatory[tailIdx] = true
      }
    }

    // 1) 均匀时序骨架（占约 3/4 配额），防止中段稀疏导致速度中位数偏移。
    let baseSlots = max(2, limit * 3 / 4)
    for k in 0..<baseSlots {
      let idx = k * (n - 1) / (baseSlots - 1)
      keep[idx] = true
    }

    // 2) 起手与收尾回环邻域：按宽边尺度覆盖引擎 0.58–0.65 各向同性半径，保留首尾键局部往复轨迹。
    let first = samples[0]
    let startRadius = maxSpan * 0.65
    let startMinStep = minSpan * 0.09
    var prevStart = first
    for i in 1..<(n - 1) {
      let p = samples[i]
      if hypot(p.x - first.x, p.y - first.y) > startRadius { break }
      if hypot(p.x - prevStart.x, p.y - prevStart.y) >= startMinStep {
        keep[i] = true
        mandatory[i] = true
        prevStart = p
      }
    }
    let last = samples[n - 1]
    let endRadius = maxSpan * 0.68
    let endMinStep = minSpan * 0.11
    var prevEnd = last
    for i in stride(from: n - 2, through: 1, by: -1) {
      let p = samples[i]
      if hypot(p.x - last.x, p.y - last.y) > endRadius { break }
      if hypot(p.x - prevEnd.x, p.y - prevEnd.y) >= endMinStep {
        keep[i] = true
        mandatory[i] = true
        prevEnd = p
      }
    }

    // 3) 静止停留段入/出边界：保留 35ms 以上低位移聚簇的首尾两帧，不破坏停留时长统计。
    let dwellRadius = minSpan * 0.15
    var dStart = 0
    while dStart < n {
      let anchor = samples[dStart]
      var dEnd = dStart
      while dEnd + 1 < n, hypot(samples[dEnd + 1].x - anchor.x, samples[dEnd + 1].y - anchor.y) <= dwellRadius {
        dEnd += 1
      }
      if dEnd > dStart, samples[dEnd].milliseconds - anchor.milliseconds >= 35 {
        keep[dStart] = true
        keep[dEnd] = true
        mandatory[dStart] = true
        mandatory[dEnd] = true
        dStart = dEnd + 1
      } else {
        dStart += 1
      }
    }

    // 4) 迭代式 Ramer-Douglas-Peucker 紧容差拐点与弧线保形提取。
    let chordTolSq = pow(max(minSpan * 0.03, 1.2), 2)
    var stack: [(Int, Int)] = [(0, n - 1)]
    stack.reserveCapacity(64)
    while let (lo, hi) = stack.popLast() {
      guard hi - lo >= 2 else { continue }
      let a = samples[lo]
      let b = samples[hi]
      let dx = b.x - a.x
      let dy = b.y - a.y
      let lenSq = dx * dx + dy * dy
      var bestIdx = -1
      var bestDistSq: CGFloat = chordTolSq
      for i in (lo + 1)..<hi {
        let p = samples[i]
        let distSq: CGFloat
        if lenSq > 1e-6 {
          let t = max(0, min(1, ((p.x - a.x) * dx + (p.y - a.y) * dy) / lenSq))
          let px = a.x + dx * t
          let py = a.y + dy * t
          let ex = p.x - px
          let ey = p.y - py
          distSq = ex * ex + ey * ey
        } else {
          let ex = p.x - a.x
          let ey = p.y - a.y
          distSq = ex * ex + ey * ey
        }
        if distSq > bestDistSq {
          bestDistSq = distSq
          bestIdx = i
        }
      }
      if bestIdx >= 0 {
        keep[bestIdx] = true
        mandatory[bestIdx] = true
        stack.append((lo, bestIdx))
        stack.append((bestIdx, hi))
      }
    }

    var keptIndices: [Int] = []
    keptIndices.reserveCapacity(min(n, limit))
    for i in 0..<n where keep[i] {
      keptIndices.append(i)
    }

    // 5) 若合并后的点数超出 `limit`：优先保留全部结构/拐点锚点，并用均匀抽稀补足剩余槽位；
    // 若仅锚点本身就超过 `limit`（极端高频锯齿），保留首尾并按局部弦偏离度择优截断至 `limit`。
    if keptIndices.count > limit {
      var mandatoryIndices: [Int] = []
      var fillerIndices: [Int] = []
      mandatoryIndices.reserveCapacity(limit)
      fillerIndices.reserveCapacity(keptIndices.count)
      for idx in keptIndices {
        if mandatory[idx] {
          mandatoryIndices.append(idx)
        } else {
          fillerIndices.append(idx)
        }
      }
      if mandatoryIndices.count <= limit {
        let fillerBudget = limit - mandatoryIndices.count
        var merged = mandatoryIndices
        if fillerBudget > 0, !fillerIndices.isEmpty {
          if fillerIndices.count <= fillerBudget {
            merged.append(contentsOf: fillerIndices)
          } else {
            let lastFiller = fillerIndices.count - 1
            for k in 0..<fillerBudget {
              let pos = fillerBudget == 1 ? lastFiller / 2 : k * lastFiller / (fillerBudget - 1)
              merged.append(fillerIndices[pos])
            }
          }
        }
        merged.sort()
        return merged.map { samples[$0] }
      }
      var scored: [(idx: Int, importance: CGFloat)] = []
      scored.reserveCapacity(mandatoryIndices.count - 2)
      for pos in 1..<(mandatoryIndices.count - 1) {
        let prev = samples[mandatoryIndices[pos - 1]]
        let cur = samples[mandatoryIndices[pos]]
        let next = samples[mandatoryIndices[pos + 1]]
        let dx = next.x - prev.x
        let dy = next.y - prev.y
        let lenSq = dx * dx + dy * dy
        let importance: CGFloat
        if lenSq > 1e-6 {
          let cross = abs((cur.x - prev.x) * dy - (cur.y - prev.y) * dx)
          importance = cross / sqrt(lenSq)
        } else {
          importance = hypot(cur.x - prev.x, cur.y - prev.y)
        }
        scored.append((mandatoryIndices[pos], importance))
      }
      scored.sort { a, b in
        if a.importance != b.importance { return a.importance > b.importance }
        return a.idx < b.idx
      }
      var trimmed: [Int] = [0, n - 1]
      trimmed.reserveCapacity(limit)
      for item in scored.prefix(limit - 2) {
        trimmed.append(item.idx)
      }
      trimmed.sort()
      return trimmed.map { samples[$0] }
    }

    return keptIndices.map { samples[$0] }
  }

  /// 追加一个触摸采样，同时限制尚未结束的手势占用的数组大小。
  static func appendBounded(_ sample: Sample, to samples: inout [Sample]) {
    if samples.count >= sampleBufferLimit {
      samples = downsampled(samples, limit: sampleBufferLimit / 2)
    }
    samples.append(sample)
  }

  /// 每笔预览只保存一份布局。分号、姿态、轨迹和候选等动态字段仍由每次请求单独编码。
  final class RequestLayoutCache {
    fileprivate var entry: (frames: [CGRect], prefix: String)?

    func clear() {
      entry = nil
    }
  }

  /// `msime_client_glide` 的请求 JSON：`keys` 是 a..z 各键的中心，`key_width`/`key_height` 是一个字母键的大小（取二十六个键里最小的宽和高），`points` 是至多 `pointLimit` 个 `[x, y, ms]`；
  /// 可选附带 `readings` / `reading_scores`（外部滑行引擎预解出的纯小写拼音候选与真实分数）、`preview`（只读实时预览快速档）、`english_only`（纯英文独立滑行）、`semicolon`（微软双拼第 27 键 `;` 中心）、`landscape`（横竖屏姿态分桶校准）、`turn_arc_trial`（仅显式开启时写入的切角折减实验开关）及 `tail_recovery`（仅显式开启且非预览、非双语、无外部读音时写入的空候选恢复实验开关）。
  static func request(
    frames: [CGRect],
    samples: [Sample],
    bilingual: Bool = false,
    readings: [String] = [],
    readingScores: [Double] = [],
    preview: Bool = false,
    englishOnly: Bool = false,
    semicolon: CGRect? = nil,
    landscape: Bool = false,
    posture: KeyboardPosture? = nil,
    turnArcTrial: Bool = false,
    tailRecovery: Bool = false,
    layoutCache: RequestLayoutCache? = nil
  ) -> Data? {
    guard frames.count == letters.count, samples.count >= 2,
          samples.allSatisfy({ $0.x.isFinite && $0.y.isFinite && $0.milliseconds.isFinite }) else { return nil }
    let encodedSamples = downsampled(samples)
    var payload = String()
    payload.reserveCapacity(512 + encodedSamples.count * 20)
    if let entry = layoutCache?.entry, entry.frames == frames {
      payload.append(entry.prefix)
    } else {
      guard frames.allSatisfy({ !$0.isEmpty && $0.minX.isFinite && $0.minY.isFinite && $0.width.isFinite && $0.height.isFinite }),
            let width = frames.map(\.width).min(), let height = frames.map(\.height).min(),
            width > 0, height > 0 else { return nil }
      payload.append("{\"keys\":[")
      for (index, frame) in frames.enumerated() {
        if index > 0 { payload.append(",") }
        payload.append("[")
        appendRoundedTenth(frame.midX, to: &payload)
        payload.append(",")
        appendRoundedTenth(frame.midY, to: &payload)
        payload.append("]")
      }
      payload.append("],\"key_width\":")
      appendRoundedTenth(width, to: &payload)
      payload.append(",\"key_height\":")
      appendRoundedTenth(height, to: &payload)
      layoutCache?.entry = (frames, payload)
    }
    payload.append(",\"points\":[")
    for (index, sample) in encodedSamples.enumerated() {
      if index > 0 { payload.append(",") }
      payload.append("[")
      appendRoundedTenth(sample.x, to: &payload)
      payload.append(",")
      appendRoundedTenth(sample.y, to: &payload)
      payload.append(",")
      payload.append(String(milliseconds(sample.milliseconds)))
      payload.append("]")
    }
    payload.append("]")
    if bilingual {
      payload.append(",\"bilingual\":true")
    }
    if preview {
      payload.append(",\"preview\":true")
    }
    if englishOnly {
      payload.append(",\"english_only\":true")
    }
    if turnArcTrial {
      payload.append(",\"turn_arc_trial\":true")
    }
    // 空候选恢复实验只在非预览、非双语、无外部读音的显式请求里写开关；其余情况保持原 payload。
    if tailRecovery, !preview, !bilingual, !englishOnly, readings.isEmpty {
      payload.append(",\"tail_recovery\":true")
    }
    if let semicolon, !semicolon.isEmpty, semicolon.midX.isFinite, semicolon.midY.isFinite {
      payload.append(",\"semicolon\":[")
      appendRoundedTenth(semicolon.midX, to: &payload)
      payload.append(",")
      appendRoundedTenth(semicolon.midY, to: &payload)
      payload.append("]")
    }
    if landscape {
      payload.append(",\"landscape\":true")
    }
    if let posture {
      payload.append(",\"posture\":\"")
      payload.append(posture.glideWireValue)
      payload.append("\"")
    }
    let hasAlignedScores = !readingScores.isEmpty && readingScores.count == readings.count
    var validReadings: [String] = []
    var validScores: [Double] = []
    for (index, reading) in readings.enumerated() {
      guard !reading.isEmpty && reading.count <= 30 && reading.utf8.allSatisfy({ (97...122).contains($0) }) else {
        continue
      }
      validReadings.append(reading)
      if hasAlignedScores {
        validScores.append(readingScores[index])
      }
      if validReadings.count >= 16 { break }
    }
    if !validReadings.isEmpty {
      payload.append(",\"readings\":[")
      for (index, reading) in validReadings.enumerated() {
        if index > 0 { payload.append(",") }
        payload.append("\"")
        payload.append(reading)
        payload.append("\"")
      }
      payload.append("]")
      if hasAlignedScores && validScores.count == validReadings.count && validScores.allSatisfy(\.isFinite) {
        payload.append(",\"reading_scores\":[")
        for (index, score) in validScores.enumerated() {
          if index > 0 { payload.append(",") }
          appendRoundedTenThousandth(score, to: &payload)
        }
        payload.append("]")
      }
    }
    payload.append("}")
    let data = Data(payload.utf8)
    return data.count <= requestByteLimit ? data : nil
  }

  /// 滑行抬手瞬间拇指离屏断触或指腹边缘回弹产生的同末键微触防抖守卫：
  /// 仅吸收抬手后极短窗口（按下距滑行结束 <= 115ms、抬起距滑行结束 <= 180ms）内落在同一枚收尾键上的真实短按，
  /// 不延迟也不拦截点击其他按键、候选词、空格/功能键或从该键继续发起的下一笔滑行。
  struct PostGlideEndKeyBounceGuard: Equatable {
    static let maxTouchDownDelay: TimeInterval = 0.115
    static let maxReleaseDelay: TimeInterval = 0.180
    static let maxTwentySixKeyDistance: CGFloat = 30

    let endedAtUptime: TimeInterval
    let endNineKeyDigit: Int?
    let endLetter: String?
    let endPoint: CGPoint

    static func make(
      samples: [Sample],
      frames: [CGRect],
      endedAtUptime: TimeInterval
    ) -> PostGlideEndKeyBounceGuard? {
      guard endedAtUptime > 0,
            frames.count == letters.count,
            let last = samples.last else {
        return nil
      }
      let endPoint = CGPoint(x: last.x, y: last.y)
      if isNineKeyFrames(frames) {
        guard let index = nearestKeyIndex(at: endPoint, in: frames, maxGapPadding: 14),
              let digit = nineKeyDigit(forIndex: index) else {
          return nil
        }
        return PostGlideEndKeyBounceGuard(
          endedAtUptime: endedAtUptime,
          endNineKeyDigit: digit,
          endLetter: nil,
          endPoint: endPoint
        )
      }
      guard let index = nearestKeyIndex(at: endPoint, in: frames, maxGapPadding: 10),
            letters.indices.contains(index) else {
        return nil
      }
      return PostGlideEndKeyBounceGuard(
        endedAtUptime: endedAtUptime,
        endNineKeyDigit: nil,
        endLetter: String(letters[index]),
        endPoint: endPoint
      )
    }

    func shouldSuppressNineKeyDigitTap(
      digit: Int,
      isRealTouch: Bool,
      touchDownUptime: TimeInterval?,
      releaseUptime: TimeInterval
    ) -> Bool {
      guard isRealTouch, let endNineKeyDigit, digit == endNineKeyDigit else { return false }
      let sinceEndToRelease = releaseUptime - endedAtUptime
      guard sinceEndToRelease >= -0.02, sinceEndToRelease <= Self.maxReleaseDelay else { return false }
      if let down = touchDownUptime, down > 0 {
        let sinceEndToDown = down - endedAtUptime
        return sinceEndToDown >= -0.02 && sinceEndToDown <= Self.maxTouchDownDelay
      }
      return sinceEndToRelease <= Self.maxTouchDownDelay
    }

    func shouldSuppressLetterTap(
      letter: String,
      isRealTouch: Bool,
      touchDownPoint: CGPoint?,
      touchDownUptime: TimeInterval?,
      releaseUptime: TimeInterval
    ) -> Bool {
      guard isRealTouch, let endLetter, letter.lowercased() == endLetter else { return false }
      let sinceEndToRelease = releaseUptime - endedAtUptime
      guard sinceEndToRelease >= -0.02, sinceEndToRelease <= Self.maxReleaseDelay else { return false }
      if let point = touchDownPoint {
        let dist = hypot(point.x - endPoint.x, point.y - endPoint.y)
        guard dist <= Self.maxTwentySixKeyDistance else { return false }
      }
      if let down = touchDownUptime, down > 0 {
        let sinceEndToDown = down - endedAtUptime
        return sinceEndToDown >= -0.02 && sinceEndToDown <= Self.maxTouchDownDelay
      }
      return sinceEndToRelease <= Self.maxTouchDownDelay
    }

    func shouldSuppressTouchDownFeedback(at uptime: TimeInterval) -> Bool {
      let elapsed = uptime - endedAtUptime
      return elapsed >= -0.02 && elapsed <= Self.maxTouchDownDelay
    }
  }

  /// 以纯整数定点缩放写入 1 位小数（替代高频 `String(format: "%.1f", ...)` 消除 Foundation 格式化与桥接开销）。
  private static func appendRoundedTenth(_ value: CGFloat, to out: inout String) {
    let d = Double(value)
    guard abs(d) < 1e15 else {
      out.append(String(format: "%.1f", d))
      return
    }
    let scaled = Int64((d * 10.0).rounded())
    if scaled < 0 {
      out.append("-")
      let absScaled = UInt64(-scaled)
      out.append(String(absScaled / 10))
      out.append(".")
      out.append(String(absScaled % 10))
    } else {
      let absScaled = UInt64(scaled)
      out.append(String(absScaled / 10))
      out.append(".")
      out.append(String(absScaled % 10))
    }
  }

  /// 以纯整数定点缩放写入 4 位小数（供外部引擎读音分数 `reading_scores` 使用）。
  private static func appendRoundedTenThousandth(_ value: Double, to out: inout String) {
    guard abs(value) < 1e12 else {
      out.append(String(format: "%.4f", value))
      return
    }
    let scaled = Int64((value * 10_000.0).rounded())
    let absScaled: UInt64
    if scaled < 0 {
      out.append("-")
      absScaled = UInt64(-scaled)
    } else {
      absScaled = UInt64(scaled)
    }
    out.append(String(absScaled / 10_000))
    out.append(".")
    let frac = absScaled % 10_000
    if frac < 1_000 { out.append("0") }
    if frac < 100 { out.append("0") }
    if frac < 10 { out.append("0") }
    out.append(String(frac))
  }

  private static func milliseconds(_ value: Double) -> UInt32 {
    UInt32(min(max(value, 0), Double(UInt32.max)).rounded())
  }
}
