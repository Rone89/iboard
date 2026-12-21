import CoreGraphics
import Foundation

func usage() -> Never {
  FileHandle.standardError.write(Data("""
  用法：glide-start-replay <touches.jsonl> [更多文件 …] [--curves smoothDecay,gatedDecay,discrete,gboardSpec] [--csv <路径>]

  读键盘「录制滑行起滑触摸」导出的 JSONL，把每一笔按各条起滑曲线重放，输出对比表（Markdown）。
  曲线按给定的顺序各出一行；默认四条都有。--csv 另存逐笔结果。

  """.utf8))
  exit(2)
}

var files: [String] = []
var curveNames = ["smoothDecay", "gatedDecay", "discrete", "gboardSpec"]
var csvPath: String?
var arguments = Array(CommandLine.arguments.dropFirst())
while !arguments.isEmpty {
  defer { arguments.removeFirst() }
  switch arguments[0] {
  case "--curves":
    guard arguments.count > 1 else { usage() }
    curveNames = arguments[1].split(separator: ",").map(String.init)
    arguments.removeFirst()
  case "--csv":
    guard arguments.count > 1 else { usage() }
    csvPath = arguments[1]
    arguments.removeFirst()
  case "-h", "--help": usage()
  default: files.append(arguments[0])
  }
}
guard !files.isEmpty else { usage() }
let curves = curveNames.compactMap(GlideTyping.StartThresholdCurve.init(rawValue:))
guard !curves.isEmpty else {
  FileHandle.standardError.write(Data("没有认识的曲线名。\n".utf8))
  exit(2)
}

struct Entry {
  var source: Int
  var line: Int
  var touch: GlideStartReplay.Touch
}

var entries: [Entry] = []
var unreadable = 0
var truncated = 0
for (source, path) in files.enumerated() {
  guard let data = FileManager.default.contents(atPath: path) else {
    FileHandle.standardError.write(Data("读不了文件：\(path)\n".utf8))
    exit(1)
  }
  for (line, raw) in String(decoding: data, as: UTF8.self).components(separatedBy: "\n").enumerated() where !raw.isEmpty {
    guard let object = (try? JSONSerialization.jsonObject(with: Data(raw.utf8))) as? [String: Any],
          let touch = try? GlideStartReplay.decode(object) else {
      unreadable += 1
      continue
    }
    if touch.truncated {
      truncated += 1
      continue
    }
    entries.append(Entry(source: source, line: line + 1, touch: touch))
  }
}

let recordedOrder = ["smoothDecay", "gatedDecay", "discrete", "gboardSpec"]
var recorded: [GlideTyping.StartThresholdCurve: Int] = [:]
for entry in entries { recorded[entry.touch.curve, default: 0] += 1 }
// 录制时用的那条曲线排第一，其余照给定顺序。
let orderedCurves = curves.sorted { left, right in
  if (recorded[left] ?? 0) != (recorded[right] ?? 0) { return (recorded[left] ?? 0) > (recorded[right] ?? 0) }
  guard let i = recordedOrder.firstIndex(of: left.rawValue), let j = recordedOrder.firstIndex(of: right.rawValue) else { return false }
  return i < j
}
let unfaithful = entries.filter { !GlideStartReplay.isFaithful($0.touch) }.count

func percentile(_ values: [Double], _ fraction: Double) -> String {
  guard !values.isEmpty else { return "—" }
  let sorted = values.sorted()
  let rank = max(1, Int((fraction * Double(sorted.count)).rounded(.up)))
  return String(Int(sorted[rank - 1].rounded()))
}

func paired(_ values: [Double], _ fraction: Double) -> String {
  guard !values.isEmpty else { return "—" }
  let sorted = values.sorted()
  let rank = max(1, Int((fraction * Double(sorted.count)).rounded(.up)))
  let value = Int(sorted[rank - 1].rounded())
  return value > 0 ? "+\(value)" : "\(value)"
}

struct Bucket {
  var total = 0
  var fates: [GlideStartReplay.Fate: Int] = [:]
  var moveCount = 0
  var liftCount = 0
  var startMilliseconds: [Double] = []
  var distances: [Double] = []
  var deltaMilliseconds: [Double] = []
  var deltaDistances: [Double] = []
}
var buckets: [String: Bucket] = [:]
func bucketKey(_ intent: GlideStartReplay.Intent, _ followsTap: Bool, _ curve: GlideTyping.StartThresholdCurve) -> String {
  "\(intent.rawValue)|\(followsTap ? "tap" : "no")|\(curve.rawValue)"
}

var csvLines = ["file,line,recorded_curve,outcome,intent,after_tap,curve,fate,began_index,began_ms,began_distance_w,recorded_began_ms"]
for entry in entries {
  let touch = entry.touch
  let intent = GlideStartReplay.intent(of: touch)
  let recordedMilliseconds = touch.began.map { touch.events[$0].milliseconds }
  for curve in orderedCurves {
    let decision = GlideStartReplay.decision(of: touch, curve: curve)
    let fate = GlideStartReplay.fate(of: touch, curve: curve)
    let start: GlideStartReplay.Start? = switch decision {
    case .move(let s), .lift(let s): s
    case .neverStarted, .undecidable: nil
    }
    let key = bucketKey(intent, touch.followsTap, curve)
    var bucket = buckets[key] ?? Bucket()
    bucket.total += 1
    bucket.fates[fate, default: 0] += 1
    switch decision {
    case .move: bucket.moveCount += 1
    case .lift: bucket.liftCount += 1
    case .neverStarted, .undecidable: break
    }
    if let start {
      bucket.startMilliseconds.append(start.milliseconds)
      bucket.distances.append(start.distance)
      if let recordedMilliseconds {
        bucket.deltaMilliseconds.append(start.milliseconds - recordedMilliseconds)
        if let recordedIndex = touch.began {
          let recordedDistance = hypot(touch.events[recordedIndex].point.x - touch.down.x, touch.events[recordedIndex].point.y - touch.down.y)
          bucket.deltaDistances.append(start.distance - Double(recordedDistance / touch.frames[touch.downKey].width))
        }
      }
    }
    buckets[key] = bucket
    csvLines.append([
      "\(entry.source + 1)", "\(entry.line)", touch.curve.rawValue, touch.outcome.rawValue, intent.rawValue,
      touch.followsTap ? "1" : "0", curve.rawValue, fate.rawValue,
      start.map { "\($0.index)" } ?? "",
      start.map { String(format: "%.2f", $0.milliseconds) } ?? "",
      start.map { String(format: "%.3f", $0.distance) } ?? "",
      recordedMilliseconds.map { String(format: "%.2f", $0) } ?? "",
    ].joined(separator: ","))
  }
}

let intentTitles: [(GlideStartReplay.Intent, String)] = [
  (.glide, "滑行（起滑并走到了抬手）"),
  (.droppedSlip, "起滑后被兜底丢弃"),
  (.tap, "点按（没离开按下的键）"),
  (.crossedTap, "跨键但没起滑"),
  (.other, "其他（打断、双指、系统取消）"),
]

print("# 滑行起滑回放")
print()
print("- 触摸 \(entries.count) 笔，来自 \(files.count) 个文件；读不了 \(unreadable) 行，事件被截断 \(truncated) 笔（不计入）。")
let recordedText = recordedOrder.compactMap { name in recorded[GlideTyping.StartThresholdCurve(rawValue: name)!].map { "\($0) 笔 \(name)" } }
print("- 录制时用的曲线：\(recordedText.joined(separator: "，"))。")
if unfaithful == 0 {
  print("- 保真自检通过：按录制时的曲线重放，\(entries.count) 笔的起滑点与键盘当时的一致。")
} else {
  print("- ⚠ 保真自检没过：\(unfaithful) / \(entries.count) 笔按录制时的曲线重放，起滑点和键盘当时的不一样，下面的数字不可信。")
}
print()
print("「点按后」指按下时距上一次字母点按不到 \(GlideTyping.gatedDecayAfterTapWindow) 秒，连续打字时几乎每笔都是。时间自按下起算；「晚」是同一笔在两条曲线上起滑时刻的差，只统计两条曲线都起滑的笔。")
print()

for (intent, title) in intentTitles {
  for followsTap in [true, false] where orderedCurves.contains(where: { (buckets[bucketKey(intent, followsTap, $0)]?.total ?? 0) > 0 }) {
    print("## \(title)：\(followsTap ? "点按后" : "不紧跟点按")")
    print()
    print("| 曲线 | 笔数 | 不起滑 | 移动起滑 | 抬手补判 | 不可判定 | 起滑后被兜底丢弃 | 起滑成滑行 | 起滑但没终点 | 按下→起滑 ms p50 / p95 | 起滑时距按下点 p50（键宽） | 比录制曲线：晚 ms p50 / p95，多划键宽 p50 |")
    print("|---|---|---|---|---|---|---|---|---|---|---|---|")
    for curve in orderedCurves {
      guard let bucket = buckets[bucketKey(intent, followsTap, curve)] else { continue }
      let never = bucket.fates[.neverStarted] ?? 0
      let undecidable = bucket.fates[.undecidable] ?? 0
      let slip = bucket.fates[.shortSlip] ?? 0
      let glide = bucket.fates[.glide] ?? 0
      let noEnd = bucket.fates[.startedWithoutEnd] ?? 0
      let isRecorded = recorded.keys.count == 1 && recorded[curve] != nil
      let delta = isRecorded ? "—" : "\(paired(bucket.deltaMilliseconds, 0.5)) / \(paired(bucket.deltaMilliseconds, 0.95))，\(percentile(bucket.deltaDistances, 0.5))"
      let started = bucket.moveCount + bucket.liftCount
      print("| \(curve.rawValue)\(isRecorded ? "（录制用）" : "") | \(bucket.total) | \(never) | \(bucket.moveCount) | \(bucket.liftCount) | \(undecidable) | \(slip) | \(glide) | \(noEnd) | "
            + "\(started > 0 ? "\(percentile(bucket.startMilliseconds, 0.5)) / \(percentile(bucket.startMilliseconds, 0.95))" : "—") | "
            + "\(percentile(bucket.distances, 0.5)) | \(delta) |")
    }
    print()
  }
}

if let csvPath {
  do {
    try csvLines.joined(separator: "\n").data(using: .utf8)!.write(to: URL(fileURLWithPath: csvPath))
    print("逐笔结果已写到 \(csvPath)。")
  } catch {
    FileHandle.standardError.write(Data("写不了 \(csvPath)：\(error)\n".utf8))
    exit(1)
  }
}
