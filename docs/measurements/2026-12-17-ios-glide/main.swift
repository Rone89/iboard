// iBoard 的合成九键回放。只调用项目已有的 Swift 纯函数，不运行 Gboard 或 UIKit。
// 与 GlideTyping.swift、glide-start-replay/HostStubs.swift 一起编译，详见上级文档 ios-glide-development-plan.md。
import Foundation

let rects = Dictionary(
  uniqueKeysWithValues: (2...9).map { digit -> (Int, CGRect) in
    let x = Double([130, 216, 302][(digit - 1) % 3])
    let y = Double([28, 84, 140][(digit - 1) / 3])
    return (digit, CGRect(x: x - 40, y: y - 24.5, width: 80, height: 49))
  })
let frames = GlideTyping.nineKeyFrames(from: rects)
let start = rects[7]!
let end = rects[4]!
let index7 = GlideTyping.nineKeyRepresentativeIndex(forDigit: 7)!

// 轨迹由 7 的中心竖直移向 4。控制变量为移动回调时刻及上次点按距本次按下的时间。
// 假定未触发长按、双指、键缝和功能键。按当前默认 smoothDecay 策略测试。
func trigger(at ms: Double, duration: Double, sinceTap: Double, travel: Double) -> Bool {
  let p = CGPoint(x: start.midX, y: start.midY)
  let q = CGPoint(x: p.x, y: p.y - travel * ms / duration)
  let velocity = ms >= 14 ? hypot(q.x - p.x, q.y - p.y) * 1000 / ms : 0
  return GlideTyping.startsGlide(
    downKey: index7, down: p, current: q, frames: frames, allowsVerticalGlide: true,
    rapidTyping: sinceTap < GlideTyping.rapidTypingWindow, startedInGap: false,
    velocity: velocity, semicolon: nil, timeSinceLastTap: sinceTap,
    elapsedSinceDown: ms / 1000, thresholdCurve: .smoothDecay)
}

print("path,travel_pt,since_tap_ms,duration_ms,moves_hz,phases,no_start_before_up,no_start_after_up")
for (kind, travel) in [("7-4", start.midY - end.midY), ("within-7", 20.0), ("edge-4", 33.0)] {
  for since in [0.05, 1.0] {
    for duration in [40.0, 60, 80, 100] {
      for rate in [60.0, 120] {
        let step = 1000 / rate
        var before = 0
        var after = 0
        for phase in 1...100 {
          let moves = Array(stride(from: Double(phase) * step / 100, to: duration - 0.00001, by: step))
          if moves.contains(where: { trigger(at: $0, duration: duration, sinceTap: since, travel: travel) }) { continue }
          before += 1
          let samples: [GlideTyping.Sample] = ([0.0] + moves + [duration]).map { ms in
            GlideTyping.Sample(x: start.midX, y: start.midY - travel * ms / duration, milliseconds: ms)
          }
          let recovered = GlideTyping.startsNineKeyAtLift(
            downKey: index7, samples: samples, frames: frames, pathLength: travel,
            rapidTyping: since < GlideTyping.rapidTypingWindow, startedInGap: false,
            timeSinceLastTap: since, curve: .smoothDecay)
          if !recovered { after += 1 }
        }
        print("\(kind),\(Int(travel)),\(Int(since*1000)),\(Int(duration)),\(Int(rate)),100,\(before),\(after)")
        precondition(kind == "7-4" ? after == 0 : (before == 100 && after == 100))
      }
    }
  }
}
