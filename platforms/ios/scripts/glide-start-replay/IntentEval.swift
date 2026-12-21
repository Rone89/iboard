import CoreGraphics
import Foundation

/// P0/P1 合成意图样本回放评测入口：加载自包含 JSON 夹具，按多条起滑曲线逐笔评测并输出：
/// 1) 各类意图（基线 112 条滑行、短跨键、点按、蹭键、键缝起手、长按、双指快打、取消、九键）汇总表；
/// 2) 固定 112 条 26 键基线在不同 `sinceTap` 间隔（idle / 20 / 249 / 250 / 251 / 500 ms）下的扫描表；
/// 3) 相对基准曲线（默认 `smoothDecay`）的配对得失与成功起滑时间 P50/P95；
/// 4) 可选 `--details` / `--csv` 输出逐笔 ID、预期、起滑时间、实际结局和失败原因。
@main
enum IntentEval {
  static func main() {
    run(args: Array(CommandLine.arguments.dropFirst()))
  }
  struct RawCase: Decodable {
    let id: String
    let layout: String
    let category: String
    let intent: String
    let expected_fate: String
    let down_key: String
    let since_tap_ms: Double?
    let rapid_typing: Bool
    let started_in_gap: Bool
    let outcome: String
    let events: [[Double]]
    let end: [Double]?
    let path: Double?
    let lift_host_ready: Bool?
    let lift_allow_vertical: Bool?
    let note: String?
  }

  struct Fixture: Decodable {
    let schema: Int
    let layouts: [String: [String: [Double]]]
    let baseline_gap_sweep_ms: [Double?]
    let cases: [RawCase]
  }

  struct EvalRow {
    let id: String
    let category: String
    let intent: String
    let expectedFate: String
    let sinceTapLabel: String
    let curve: GlideTyping.StartThresholdCurve
    let startKind: String
    let startMs: Double?
    let startW: Double?
    let actualFate: String
    let passed: Bool
    let failureReason: String
  }

  static func makeFrames(layoutName: String, raw: [String: [Double]]) -> (frames: [CGRect], isNineKey: Bool) {
    if layoutName == "ninekey_iphone" {
      var dict: [Int: CGRect] = [:]
      for digit in 2...9 {
        if let v = raw[String(digit)], v.count == 4 {
          dict[digit] = CGRect(x: v[0], y: v[1], width: v[2], height: v[3])
        }
      }
      return (GlideTyping.nineKeyFrames(from: dict), true)
    }
    let frames = GlideTyping.letters.map { ch -> CGRect in
      let v = raw[String(ch)]!
      return CGRect(x: v[0], y: v[1], width: v[2], height: v[3])
    }
    return (frames, false)
  }

  static func downKeyIndex(code: String, isNineKey: Bool) -> Int {
    if isNineKey, let digit = Int(code), let idx = GlideTyping.nineKeyRepresentativeIndex(forDigit: digit) {
      return idx
    }
    return GlideTyping.letters.firstIndex(of: code.first!)!
  }

  static func makeTouch(_ c: RawCase, fixture: Fixture, curve: GlideTyping.StartThresholdCurve,
                        overrideSinceTapMs: Double?? = nil) -> GlideStartReplay.Touch {
    let (frames, isNineKey) = makeFrames(layoutName: c.layout, raw: fixture.layouts[c.layout]!)
    let downKey = downKeyIndex(code: c.down_key, isNineKey: isNineKey)
    let events = c.events.map { v in
      GlideStartReplay.Event(point: CGPoint(x: v[0], y: v[1]), milliseconds: v[2], allowVertical: v[3] != 0)
    }
    let end = c.end.map { v in
      GlideStartReplay.Event(point: CGPoint(x: v[0], y: v[1]), milliseconds: v[2], allowVertical: true)
    }
    let sinceTap = overrideSinceTapMs ?? c.since_tap_ms
    let rapid = overrideSinceTapMs != nil
      ? ((sinceTap ?? .infinity) < GlideTyping.rapidTypingWindow * 1000)
      : c.rapid_typing
    let outcome = GlideStartReplay.Outcome(rawValue: c.outcome) ?? .tap
    return GlideStartReplay.Touch(
      curve: curve,
      downKey: downKey,
      down: events[0].point,
      sinceTap: sinceTap,
      rapidTyping: rapid,
      startedInGap: c.started_in_gap,
      frames: frames,
      semicolon: nil,
      events: events,
      began: nil,
      beganKind: nil,
      liftAllowVertical: c.lift_allow_vertical,
      liftHostReady: c.lift_host_ready,
      outcome: outcome,
      end: end,
      path: c.path.map { CGFloat($0) },
      truncated: false
    )
  }

  static func evaluate(_ c: RawCase, fixture: Fixture, curve: GlideTyping.StartThresholdCurve,
                       overrideSinceTapMs: Double?? = nil) -> EvalRow {
    let touch = makeTouch(c, fixture: fixture, curve: curve, overrideSinceTapMs: overrideSinceTapMs)
    let decision = GlideStartReplay.decision(of: touch, curve: curve)
    let fate = GlideStartReplay.fate(of: touch, curve: curve)
    let start: GlideStartReplay.Start?
    let startKind: String
    switch decision {
    case .move(let s): start = s; startKind = "move"
    case .lift(let s): start = s; startKind = "lift"
    case .neverStarted: start = nil; startKind = "none"
    case .undecidable: start = nil; startKind = "undecidable"
    }
    let rawFate = fate.rawValue
    // `GlideStartReplay.fate` 只模拟起滑与短误滑兜底；对已进入起滑态的系统取消样本，标为 `cancelled_after_start` 以区分于实际提交。
    let actualFate = (c.outcome == "cancelled" && rawFate == "glide") ? "cancelled_after_start" : rawFate
    let passed: Bool
    let reason: String
    switch c.expected_fate {
    case "glide":
      if fate == .glide {
        passed = true; reason = ""
      } else if fate == .shortSlip {
        passed = false; reason = "起滑后被短误滑兜底丢弃"
      } else if fate == .neverStarted {
        passed = false; reason = "未起滑（漏判）"
      } else {
        passed = false; reason = "异常结局：\(actualFate)"
      }
    case "never_started":
      if fate == .neverStarted {
        passed = true; reason = ""
      } else if fate == .shortSlip {
        passed = false; reason = "误起滑后被兜底丢弃（会吞点按）"
      } else if fate == .glide {
        passed = false; reason = "误起滑成滑行"
      } else if fate == .startedWithoutEnd {
        passed = false; reason = "打断前已误起滑"
      } else {
        passed = false; reason = "异常结局：\(actualFate)"
      }
    case "no_commit":
      // 取消类跨键样本：识别器在 touchesCancelled 会走 onCancelled 而非 onEnded，故不计作提交。
      if c.outcome == "cancelled" || c.outcome == "reset" || c.outcome == "aborted" {
        passed = true; reason = ""
      } else if fate == .glide {
        passed = false; reason = "取消样本误成滑行提交"
      } else {
        passed = true; reason = ""
      }
    default:
      passed = false; reason = "未知预期：\(c.expected_fate)"
    }
    let sinceTap = overrideSinceTapMs ?? c.since_tap_ms
    let sinceLabel = sinceTap.map { String(Int($0.rounded())) } ?? "idle"
    return EvalRow(
      id: c.id,
      category: c.category,
      intent: c.intent,
      expectedFate: c.expected_fate,
      sinceTapLabel: sinceLabel,
      curve: curve,
      startKind: startKind,
      startMs: start?.milliseconds,
      startW: start?.distance,
      actualFate: actualFate,
      passed: passed,
      failureReason: reason
    )
  }

  static func percentile(_ values: [Double], _ fraction: Double) -> String {
    guard !values.isEmpty else { return "—" }
    let sorted = values.sorted()
    let rank = max(1, Int((fraction * Double(sorted.count)).rounded(.up)))
    return String(format: "%.1f", sorted[rank - 1])
  }

  static func csvEscape(_ s: String) -> String {
    if s.contains(",") || s.contains("\"") || s.contains("\n") {
      return "\"" + s.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }
    return s
  }

  static func run(args: [String]) {
    var fixturePath = ""
    var curveNames = ["smoothDecay", "discrete", "gatedDecay", "gboardSpec"]
    var csvPath: String?
    var showDetails = false
    var baselineCurve = GlideTyping.StartThresholdCurve.smoothDecay
    var i = 0
    while i < args.count {
      defer { i += 1 }
      switch args[i] {
      case "--fixture":
        i += 1; fixturePath = args[i]
      case "--curves":
        i += 1; curveNames = args[i].split(separator: ",").map(String.init)
      case "--csv":
        i += 1; csvPath = args[i]
      case "--details":
        showDetails = true
      case "--baseline":
        i += 1
        if let c = GlideTyping.StartThresholdCurve(rawValue: args[i]) { baselineCurve = c }
      case "-h", "--help":
        print("用法：intent-eval --fixture <cases.json> [--curves smoothDecay,discrete,gatedDecay,gboardSpec] [--baseline smoothDecay] [--details] [--csv <path>]")
        exit(0)
      default:
        if fixturePath.isEmpty { fixturePath = args[i] }
      }
    }
    guard !fixturePath.isEmpty,
          let data = FileManager.default.contents(atPath: fixturePath),
          let fixture = try? JSONDecoder().decode(Fixture.self, from: data) else {
      FileHandle.standardError.write(Data("无法读取意图夹具：\(fixturePath)\n".utf8))
      exit(2)
    }
    let curves = curveNames.compactMap(GlideTyping.StartThresholdCurve.init(rawValue:))
    guard !curves.isEmpty else {
      FileHandle.standardError.write(Data("没有认识的曲线名。\n".utf8))
      exit(2)
    }

    var allRows: [EvalRow] = []
    var byCurveAndId: [String: EvalRow] = [:]
    for curve in curves {
      for c in fixture.cases {
        let row = evaluate(c, fixture: fixture, curve: curve)
        allRows.append(row)
        byCurveAndId["\(curve.rawValue)|\(c.id)"] = row
      }
    }

    print("# P0/P1 起滑意图离线对照评测")
    print()
    let glideCases = fixture.cases.filter { $0.intent == "glide" }
    let tapCases = fixture.cases.filter { $0.intent == "tap" }
    let cancelCases = fixture.cases.filter { $0.intent == "cancel" }
    print("- 夹具样本总数：\(fixture.cases.count)（意图滑行 \(glideCases.count)，意图点按/非滑行 \(tapCases.count)，取消/打断 \(cancelCases.count)）")
    print("- 基准曲线：\(baselineCurve.rawValue)")
    print()

    print("## 总体汇总（滑行与点按分列计数）")
    print()
    print("| 曲线 | 滑行命中 | 滑行漏判率 | 点按误起滑(成滑行) | 点按误起滑(被丢弃) | 点按总误触发率 | 取消误提交 | 滑行起滑 ms P50 / P95 | 较 \(baselineCurve.rawValue) 滑行得/失 | 较 \(baselineCurve.rawValue) 点按误触发变化 |")
    print("|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|")
    for curve in curves {
      let rows = allRows.filter { $0.curve == curve }
      let gRows = rows.filter { $0.intent == "glide" }
      let tRows = rows.filter { $0.intent == "tap" }
      let cRows = rows.filter { $0.intent == "cancel" }
      let gHit = gRows.filter { $0.actualFate == "glide" }.count
      let gMiss = gRows.count - gHit
      let gMissRate = gRows.isEmpty ? 0 : Double(gMiss) * 100.0 / Double(gRows.count)
      let tGlide = tRows.filter { $0.actualFate == "glide" }.count
      let tSlip = tRows.filter { $0.actualFate == "short_slip" || $0.actualFate == "no_end" }.count
      let tFalse = tGlide + tSlip
      let tFalseRate = tRows.isEmpty ? 0 : Double(tFalse) * 100.0 / Double(tRows.count)
      let cCommit = cRows.filter { !$0.passed }.count
      let startTimes = gRows.filter { $0.actualFate == "glide" }.compactMap(\.startMs)
      var gained = 0, lost = 0, tapDiff = 0
      if curve != baselineCurve {
        for c in glideCases {
          let baseOk = byCurveAndId["\(baselineCurve.rawValue)|\(c.id)"]?.passed ?? false
          let curOk = byCurveAndId["\(curve.rawValue)|\(c.id)"]?.passed ?? false
          if !baseOk && curOk { gained += 1 }
          if baseOk && !curOk { lost += 1 }
        }
        for c in tapCases {
          let baseFalse = !(byCurveAndId["\(baselineCurve.rawValue)|\(c.id)"]?.passed ?? true)
          let curFalse = !(byCurveAndId["\(curve.rawValue)|\(c.id)"]?.passed ?? true)
          if curFalse && !baseFalse { tapDiff += 1 }
          if !curFalse && baseFalse { tapDiff -= 1 }
        }
      }
      let pairText = curve == baselineCurve ? "—" : "+\(gained) / -\(lost)"
      let tapDeltaText = curve == baselineCurve ? "—" : (tapDiff > 0 ? "+\(tapDiff)" : "\(tapDiff)")
      print(String(
        format: "| %@ | %d/%d | %.1f%% | %d/%d | %d/%d | %.1f%% | %d/%d | %@ / %@ | %@ | %@ |",
        curve.rawValue, gHit, gRows.count, gMissRate,
        tGlide, tRows.count, tSlip, tRows.count, tFalseRate,
        cCommit, cRows.count,
        percentile(startTimes, 0.5), percentile(startTimes, 0.95),
        pairText, tapDeltaText
      ))
    }
    print()

    let categories = ["baseline_glide", "short_cross_key", "ninekey_glide", "tap", "ninekey_tap", "graze", "gap_start", "long_press", "two_finger", "cancel"]
    print("## 分类通过情况")
    print()
    print("| 分类 | " + curves.map(\.rawValue).joined(separator: " | ") + " |")
    print("|---|" + curves.map { _ in "---:" }.joined(separator: "|") + "|")
    for cat in categories {
      let ids = fixture.cases.filter { $0.category == cat }.map(\.id)
      guard !ids.isEmpty else { continue }
      let cells = curves.map { curve -> String in
        let pass = ids.filter { byCurveAndId["\(curve.rawValue)|\($0)"]?.passed ?? false }.count
        return "\(pass)/\(ids.count)"
      }
      print("| \(cat) | " + cells.joined(separator: " | ") + " |")
    }
    print()

    // 固定 112 条基线滑行的点按间隔扫描
    let base112 = fixture.cases.filter { $0.category == "baseline_glide" }
    print("## 固定 \(base112.count) 条 26 键基线在不同点按间隔下的起滑对照")
    print()
    print("| 曲线 | 点按间隔 | 起滑/总数 | 成滑行 | 短误滑丢弃 | 起滑时间 P50 / P95 ms | 未起滑示例 |")
    print("|---|---|---:|---:|---:|---:|---|")
    var sweepRows: [EvalRow] = []
    for curve in curves {
      for gap in fixture.baseline_gap_sweep_ms {
        let label = gap.map { "\(Int($0)) ms" } ?? "idle"
        var starts: [Double] = []
        var glides = 0
        var slips = 0
        var misses: [String] = []
        for c in base112 {
          let row = evaluate(c, fixture: fixture, curve: curve, overrideSinceTapMs: .some(gap))
          sweepRows.append(row)
          if let ms = row.startMs {
            starts.append(ms)
          } else {
            misses.append(c.id)
          }
          if row.actualFate == "glide" { glides += 1 }
          if row.actualFate == "short_slip" { slips += 1 }
        }
        let sample = misses.prefix(3).joined(separator: ", ")
        print("| \(curve.rawValue) | \(label) | \(starts.count)/\(base112.count) | \(glides) | \(slips) | \(percentile(starts, 0.5)) / \(percentile(starts, 0.95)) | \(sample.isEmpty ? "—" : sample) |")
      }
    }
    print()

    // 配对失败详情（只打印未通过项，或 --details 时全量打印）
    let interesting = showDetails ? allRows : allRows.filter { !$0.passed }
    print("## \(showDetails ? "逐笔全量结果" : "未通过样本明细")（\(interesting.count) 行）")
    print()
    if !interesting.isEmpty {
      print("| ID | 分类 | 曲线 | 点按间隔 | 预期 | 起滑 ms | 实际结局 | 结果 | 失败原因 |")
      print("|---|---|---|---|---|---:|---|---|---|")
      for r in interesting {
        let ms = r.startMs.map { String(format: "%.1f", $0) } ?? "—"
        print("| \(r.id) | \(r.category) | \(r.curve.rawValue) | \(r.sinceTapLabel) | \(r.expectedFate) | \(ms) | \(r.actualFate) | \(r.passed ? "PASS" : "FAIL") | \(r.failureReason) |")
      }
      print()
    }

    if let csvPath {
      var lines = ["id,category,intent,since_tap_ms,curve,expected_fate,start_kind,start_ms,start_w,actual_fate,passed,failure_reason"]
      for r in allRows + sweepRows.map({ row in
        EvalRow(id: "\(row.id)@gap_\(row.sinceTapLabel)", category: "baseline_gap_sweep", intent: row.intent,
                expectedFate: row.expectedFate, sinceTapLabel: row.sinceTapLabel, curve: row.curve,
                startKind: row.startKind, startMs: row.startMs, startW: row.startW, actualFate: row.actualFate,
                passed: row.passed, failureReason: row.failureReason)
      }) {
        lines.append([
          r.id, r.category, r.intent, r.sinceTapLabel, r.curve.rawValue, r.expectedFate,
          r.startKind,
          r.startMs.map { String(format: "%.2f", $0) } ?? "",
          r.startW.map { String(format: "%.3f", $0) } ?? "",
          r.actualFate, r.passed ? "1" : "0", csvEscape(r.failureReason),
        ].joined(separator: ","))
      }
      do {
        try lines.joined(separator: "\n").data(using: .utf8)!.write(to: URL(fileURLWithPath: csvPath))
        print("逐笔 CSV 已写出：\(csvPath)")
      } catch {
        FileHandle.standardError.write(Data("写 CSV 失败：\(error)\n".utf8))
        exit(1)
      }
    }
  }
}
